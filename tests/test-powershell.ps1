#!/usr/bin/env pwsh
# Runtime tests for ai-sandbox.ps1 and vscode-connect.ps1 (runs on Linux pwsh
# in CI and on Windows PowerShell / pwsh locally with mocked ssh/scp/code).
$ErrorActionPreference = 'Stop'

$Repo = Split-Path -Parent $PSScriptRoot
$DesktopPs1 = Join-Path $Repo 'ai-sandbox.ps1'
$VscodePs1  = Join-Path $Repo 'vscode-connect.ps1'

$pass = 0
$fail = 0
function Check([string]$desc, [bool]$cond) {
  if ($cond) {
    Write-Output "  PASS $desc"
    $script:pass++
  } else {
    Write-Output "  FAIL $desc"
    $script:fail++
  }
}

$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ("ai-sandbox-ps-test-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null

try {
  $homeDir = Join-Path $tmpRoot 'home'
  $binDir  = Join-Path $tmpRoot 'bin'
  $sshDir  = Join-Path $homeDir '.ssh'
  $cfgDir  = Join-Path $homeDir '.ai-sandbox'
  New-Item -ItemType Directory -Force -Path $sshDir, $cfgDir, $binDir | Out-Null

  # Minimal settings and fake desktop key
  [IO.File]::WriteAllText((Join-Path $cfgDir 'desktop.env'), "PVE_HOST=root@192.168.3.188`nPVE_KEY=$(Join-Path $sshDir 'ai-sandbox-pve')`nPVE_DIR=/root`n")
  [IO.File]::WriteAllText((Join-Path $sshDir 'ai-sandbox-pve'), "-----BEGIN OPENSSH PRIVATE KEY-----`nfake-pve-key`n-----END OPENSSH PRIVATE KEY-----`n")
  # Pre-existing ~/.ssh/config with a permissive Host * stanza to verify prepend
  [IO.File]::WriteAllText((Join-Path $sshDir 'config'), "Host *`n    StrictHostKeyChecking no`n")

  $sshLog  = Join-Path $tmpRoot 'ssh.log'
  $codeLog = Join-Path $tmpRoot 'code.log'

  # Mock ssh, scp, code executables for Linux/macOS pwsh CI
  $sshMock = @"
#!/usr/bin/env bash
printf '%s\n' "`$*" >> "$sshLog"
args=("`$@")
for ((i=0; i<`${#args[@]}; i++)); do
  if [ "`${args[`$i]}" = "--" ]; then
    target="`${args[`$((i+1))]:-}"
    cmd="`${args[`$((i+2))]:-}"
    case "`$target" in
      ai-sandbox-*) exit 0 ;;
      root@192.168.3.188)
        case "`$cmd" in
          "sshinfo claude")
            printf 'ip=192.168.3.77\nhostkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeHostKeyForPsTests0000000000000000000\nuserkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeUserKeyForPsTests0000000000000000000\nuser=agent\nkeyscope=per-agent\n'
            exit 0 ;;
          "key claude")
            printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfake-sandbox-key\n-----END OPENSSH PRIVATE KEY-----\n'
            exit 0 ;;
          "agents --meta")
            echo "warning: non-fatal stderr noise" >&2
            printf 'claude\t1052\tbuiltin\tANTHROPIC_API_KEY\tClaude Code\n'
            exit 0 ;;
          *) exit 0 ;;
        esac ;;
    esac
  fi
done
exit 0
"@
  $codeMock = @"
#!/usr/bin/env bash
printf '%s\n' "`$*" >> "$codeLog"
exit 0
"@
  [IO.File]::WriteAllText((Join-Path $binDir 'ssh'), $sshMock)
  [IO.File]::WriteAllText((Join-Path $binDir 'code'), $codeMock)
  if ($IsLinux -or $IsMacOS) {
    & chmod 755 (Join-Path $binDir 'ssh') (Join-Path $binDir 'code')
  }

  function Invoke-Ps([string]$scriptPath, [string[]]$scriptArgs, [hashtable]$envOverrides = @{}) {
    $prevHome = $env:USERPROFILE
    $prevPath = $env:PATH
    $prevEap  = $ErrorActionPreference
    $savedEnv = @{}
    foreach ($k in $envOverrides.Keys) {
      $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k)
      [Environment]::SetEnvironmentVariable($k, $envOverrides[$k])
    }
    $env:USERPROFILE = $homeDir
    $env:PATH = "$binDir$([IO.Path]::PathSeparator)$prevPath"
    $ErrorActionPreference = 'Continue'
    try {
      $out = & pwsh -NoProfile -File $scriptPath @scriptArgs 2>&1
      $rc = $LASTEXITCODE
    } finally {
      $env:USERPROFILE = $prevHome
      $env:PATH = $prevPath
      $ErrorActionPreference = $prevEap
      foreach ($k in $savedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($k, $savedEnv[$k])
      }
    }
    return @{ Code = $rc; Out = ($out -join "`n") }
  }

  Write-Output "== PowerShell runtime tests (#75/#77/#84/#86)"

  # 1. connect prepends managed block ahead of Host *, pins hostkey, sets User & per-agent IdentityFile, and encodes spaces
  $r = Invoke-Ps $DesktopPs1 @('connect', 'claude', '/root/my work')
  $cfgText = if (Test-Path (Join-Path $sshDir 'config')) { Get-Content -Raw (Join-Path $sshDir 'config') } else { '' }
  $khText  = if (Test-Path (Join-Path $sshDir 'ai-sandbox-claude.known_hosts')) { Get-Content -Raw (Join-Path $sshDir 'ai-sandbox-claude.known_hosts') } else { '' }
  $codeText = if (Test-Path $codeLog) { Get-Content -Raw $codeLog } else { '' }
  Check "ai-sandbox.ps1 connect prepends block before Host *, pins hostkey, uses sshinfo user=/keyscope=, and encodes folder URI" (
    $r.Code -eq 0 -and
    $cfgText.StartsWith('# BEGIN ai-sandbox-claude') -and
    $cfgText -match 'User agent' -and
    $cfgText -match 'IdentityFile ~/\.ssh/ai-sandbox-claude' -and
    (Test-Path (Join-Path $sshDir 'ai-sandbox-claude')) -and
    $khText -match '^ai-sandbox-claude ssh-ed25519 ' -and
    $codeText -match 'vscode-remote://ssh-remote\+ai-sandbox-claude/root/my%20work'
  )

  # 1b. a key that no longer matches the host's is replaced whole: staged beside it, moved into place, nothing left behind (#98)
  $keyFile = Join-Path $sshDir 'ai-sandbox-claude'
  [IO.File]::WriteAllText($keyFile, 'stale key')
  $oldFile = Join-Path $tmpRoot 'old-key'   # a second name for the old file: it changes if that is written over
  New-Item -ItemType HardLink -Path $oldFile -Target $keyFile | Out-Null
  $r = Invoke-Ps $DesktopPs1 @('connect', 'claude')
  Check "ai-sandbox.ps1 replaces a stale sandbox key whole and leaves no temp file (#98)" (
    $r.Code -eq 0 -and
    ([IO.File]::ReadAllText($oldFile)) -ceq 'stale key' -and
    ([IO.File]::ReadAllText($keyFile)) -ceq "-----BEGIN OPENSSH PRIVATE KEY-----`nfake-sandbox-key`n-----END OPENSSH PRIVATE KEY-----`n" -and
    @(Get-ChildItem -Force -LiteralPath $sshDir -Filter '.ai-sandbox-key.*').Count -eq 0
  )

  # 2. ssh forwards PowerShell common/flag names (-v, -d, -c, -n) verbatim after --
  if (Test-Path $sshLog) { Remove-Item -Force $sshLog }
  $r = Invoke-Ps $DesktopPs1 @('ssh', 'claude', 'bash', '-c', 'echo', '-v', '-d', '-n')
  $sshText = if (Test-Path $sshLog) { Get-Content -Raw $sshLog } else { '' }
  Check "ai-sandbox.ps1 ssh forwards -c/-v/-d/-n flags verbatim without CmdletBinding hijacking (#77)" (
    $r.Code -eq 0 -and
    $sshText -match '-- ai-sandbox-claude bash -c echo -v -d -n'
  )

  # 3. Invalid agent ('golden') and invalid PveHost rejected
  $r = Invoke-Ps $DesktopPs1 @('up', 'golden')
  Check "ai-sandbox.ps1 rejects reserved 'golden' agent" ($r.Code -ne 0 -and $r.Out -match 'give an agent name')
  $r = Invoke-Ps $DesktopPs1 @('status', '-PveHost', '-oProxyCommand=evil')
  Check "ai-sandbox.ps1 rejects leading-dash PveHost" ($r.Code -ne 0 -and $r.Out -match 'PVE_HOST must look like')

  # 4. vscode-connect.ps1 validation guards (#75)
  $r = Invoke-Ps $VscodePs1 @('golden') @{ PVE_HOST = 'root@192.168.3.188' }
  Check "vscode-connect.ps1 rejects reserved 'golden' agent (#75)" ($r.Code -ne 0 -and $r.Out -match 'usage:')
  $r = Invoke-Ps $VscodePs1 @('claude') @{ PVE_HOST = 'root@192.168.3.188'; SSH_ALIAS = '../evil' }
  Check "vscode-connect.ps1 rejects path-traversal SSH_ALIAS (#75)" ($r.Code -ne 0 -and $r.Out -match 'invalid SSH_ALIAS')
  $r = Invoke-Ps $VscodePs1 @('claude') @{ PVE_HOST = 'root@192.168.3.188'; PVE_SCRIPT = '/root/ai-sandbox.sh;id' }
  Check "vscode-connect.ps1 rejects shell metacharacters in PVE_SCRIPT (#75)" ($r.Code -ne 0 -and $r.Out -match 'invalid PVE_SCRIPT')
  $r = Invoke-Ps $VscodePs1 @('claude') @{ PVE_HOST = 'root@192.168.3.188'; PVE_KEY = '/root/k$(id)' }
  Check "vscode-connect.ps1 rejects shell metacharacters in PVE_KEY (#75)" ($r.Code -ne 0 -and $r.Out -match 'invalid PVE_KEY')

  # 5. vscode-connect.ps1 fast path succeeds against the pinned entry created above, skips host query, and encodes spaces
  if (Test-Path $sshLog) { Remove-Item -Force $sshLog }
  if (Test-Path $codeLog) { Remove-Item -Force $codeLog }
  $r = Invoke-Ps $VscodePs1 @('claude', '/root/my work') @{ PVE_HOST = 'root@192.168.3.188' }
  $sshText = if (Test-Path $sshLog) { Get-Content -Raw $sshLog } else { '' }
  $codeText = if (Test-Path $codeLog) { Get-Content -Raw $codeLog } else { '' }
  Check "vscode-connect.ps1 fast path trusts pinned entry, skips host query, and encodes folder URI (#84)" (
    $r.Code -eq 0 -and
    $sshText -notmatch '192\.168\.3\.188' -and
    $codeText -match 'vscode-remote://ssh-remote\+ai-sandbox-claude/root/my%20work'
  )

  # 6. Both PowerShell wrappers default folder to /home/agent when omitted and managed block has User agent (#94)
  if (Test-Path $codeLog) { Remove-Item -Force $codeLog }
  $r = Invoke-Ps $DesktopPs1 @('connect', 'claude')
  $codeText = if (Test-Path $codeLog) { Get-Content -Raw $codeLog } else { '' }
  Check "ai-sandbox.ps1 connect without explicit folder defaults to /home/agent when User is agent (#94)" (
    $r.Code -eq 0 -and
    $codeText -match 'vscode-remote://ssh-remote\+ai-sandbox-claude/home/agent(\r?\n|$)'
  )
  if (Test-Path $codeLog) { Remove-Item -Force $codeLog }
  $r = Invoke-Ps $VscodePs1 @('claude') @{ PVE_HOST = 'root@192.168.3.188' }
  $codeText = if (Test-Path $codeLog) { Get-Content -Raw $codeLog } else { '' }
  Check "vscode-connect.ps1 without explicit folder defaults to /home/agent when User is agent (#94)" (
    $r.Code -eq 0 -and
    $codeText -match 'vscode-remote://ssh-remote\+ai-sandbox-claude/home/agent(\r?\n|$)'
  )

  Write-Output ""
  Write-Output "passed: $pass  failed: $fail"
  if ($fail -ne 0) { exit 1 }
} finally {
  if (Test-Path $tmpRoot) { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $tmpRoot }
}
