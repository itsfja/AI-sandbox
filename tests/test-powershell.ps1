#!/usr/bin/env pwsh
# Runtime tests for ai-sandbox.ps1 and vscode-connect.ps1, on Windows
# (PowerShell 5.1 and 7) and on Linux (pwsh). ssh, scp and code are stand-ins
# and the home folder is a temporary one, so your ~\.ssh stays as it is.
# Usage: powershell -ExecutionPolicy Bypass -File tests\test-powershell.ps1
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

  # The commands that the scripts run are stand-ins, described in
  # mock/desktop-commands. That is a script, and Windows starts only programs:
  # there it is the same in C#, for the compiler that comes with Windows.
  $onWindows = $env:OS -ceq 'Windows_NT'
  $env:KEYGEN = (Get-Command ssh-keygen).Source
  if (-not $onWindows) {
    foreach ($c in 'ssh', 'scp', 'ssh-keygen', 'ssh-add', 'code') {
      & ln -s (Join-Path $PSScriptRoot 'mock/desktop-commands') (Join-Path $binDir $c)
    }
  } else {
    [IO.File]::WriteAllText((Join-Path $tmpRoot 'mock.cs'), @'
using System; using System.Diagnostics; using System.IO; using System.Text.RegularExpressions;
static class Mock {
  static string W;
  static int Answer(string what, Stream to) {
    string f = Path.Combine(W, "answers", Regex.Replace(what, "[^a-z0-9]", "_"));
    if (File.Exists(f)) { byte[] b = File.ReadAllBytes(f); to.Write(b, 0, b.Length); to.Flush(); }
    if (!File.Exists(f + ".rc")) return 0;
    Console.Error.WriteLine("mock: failing on purpose: " + what);
    return int.Parse(File.ReadAllText(f + ".rc"));
  }
  static int Main(string[] a) {
    string exe = Process.GetCurrentProcess().MainModule.FileName, name = Path.GetFileNameWithoutExtension(exe);
    W = Path.GetDirectoryName(Path.GetDirectoryName(exe));
    File.AppendAllText(Path.Combine(W, name + ".log"), String.Join(" ", a) + "\n");
    if (name == "ssh") {
      int i = Array.IndexOf(a, "--");
      string to = a[i + 1], what = String.Join(" ", a, i + 2, a.Length - i - 2);
      if (to.Contains("@")) {
        if (what == "bash -s" || what.StartsWith("secret ") || what.StartsWith("profile "))
          using (FileStream f = File.Create(Path.Combine(W, "stdin"))) Console.OpenStandardInput().CopyTo(f);
        Console.Error.WriteLine("Warning: Permanently added the host to the list of known hosts.");
        return Answer(what, Console.OpenStandardOutput());
      }
      string key = Regex.Match(File.ReadAllText(Path.Combine(W, "answers", "sshinfo_claude")), "(?m)^hostkey=(.*)$").Groups[1].Value;
      string known = Path.Combine(W, "home", ".ssh", to + ".known_hosts");
      if (File.Exists(known) && File.ReadAllText(known) == to + " " + key + "\n") return 0;
      Console.Error.WriteLine("Host key verification failed.");
      return 255;
    }
    if (name == "scp") using (FileStream f = File.Create(a[a.Length - 1])) return Answer("scp", f);
    if (name == "ssh-add") return File.Exists(Path.Combine(W, "answers", "agent")) ? Answer("agent", Console.OpenStandardOutput()) : 1;
    string args = Array.IndexOf(a, "-t") < 0 ? "" : "-q -N \"\"";   // ssh-keygen
    foreach (string x in a) args += " \"" + x + "\"";
    ProcessStartInfo real = new ProcessStartInfo(Environment.GetEnvironmentVariable("KEYGEN"), args);
    real.UseShellExecute = false;
    using (Process p = Process.Start(real)) { p.WaitForExit(); return p.ExitCode; }
  }
}
'@)
    $csc = @(Get-ChildItem (Join-Path $env:WINDIR 'Microsoft.NET\Framework*\v4.*\csc.exe'))[0].FullName
    $said = & $csc -nologo "-out:$(Join-Path $binDir 'ssh.exe')" (Join-Path $tmpRoot 'mock.cs')
    if ($LASTEXITCODE -ne 0) { throw "could not compile the stand-ins: $said" }
    foreach ($c in 'scp', 'ssh-keygen', 'ssh-add') { Copy-Item (Join-Path $binDir 'ssh.exe') (Join-Path $binDir "$c.exe") }
    [IO.File]::WriteAllText((Join-Path $binDir 'code.cmd'), "@>>`"%~dp0..\code.log`" echo %*`r`n")   # VS Code's is a batch file too
  }

  $answers = Join-Path $tmpRoot 'answers'
  New-Item -ItemType Directory -Path $answers | Out-Null
  function Set-Answer([string]$what, [string]$text, [int]$rc = 0) {   # what the host prints for a command, and its exit code
    $f = Join-Path $answers ($what -creplace '[^a-z0-9]', '_')
    [IO.File]::WriteAllText($f, $text)
    if ($rc) { [IO.File]::WriteAllText("$f.rc", "$rc") } elseif (Test-Path "$f.rc") { Remove-Item "$f.rc" }
  }
  function Set-Sandbox([string]$ip, [string]$hostKey, [string]$userKey, [string]$more) {   # the claude sandbox, as the host sees it
    foreach ($what in 'sshinfo claude', '/root/ai-sandbox.sh sshinfo claude') { Set-Answer $what "ip=$ip`nhostkey=$hostKey`nuserkey=$userKey`n$more" }
  }
  Set-Sandbox '192.168.3.77' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeHostKeyForPsTests0000000000000000000' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeUserKeyForPsTests0000000000000000000' "user=agent`nkeyscope=per-agent`n"
  Set-Answer 'key claude' "-----BEGIN OPENSSH PRIVATE KEY-----`nfake-sandbox-key`n-----END OPENSSH PRIVATE KEY-----`n"
  Set-Answer 'agents --meta' "claude`t1052`tbuiltin`tANTHROPIC_API_KEY`tClaude Code`n"

  $shell = (Get-Process -Id $PID).Path   # the PowerShell that runs this, so that each is tested on itself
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
      $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $scriptPath @scriptArgs 2>&1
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

  # --- from here on with real keys, so that ssh-keygen can read them, and each part from a clean home
  $pveKey = Join-Path $sshDir 'ai-sandbox-pve'
  $pve = "-i $pveKey -o IdentitiesOnly=yes -o ConnectTimeout=10"   # how every call but init's login starts
  foreach ($k in 'desktop', 'sandbox', 'newsandbox', 'host', 'newhost') {
    & (Join-Path $binDir 'ssh-keygen') -t ed25519 -C $k -f (Join-Path $tmpRoot $k)
  }
  function Get-Pub([string]$k) { (([IO.File]::ReadAllText((Join-Path $tmpRoot "$k.pub"))) -split ' ')[0, 1] -join ' ' }
  function Get-Log([string]$command) {
    $f = Join-Path $tmpRoot "$command.log"
    if (Test-Path $f) { ,@([IO.File]::ReadAllLines($f)) } else { ,@() }
  }
  function Get-Sent {   # what the host got on stdin, a character for each byte; $null for nothing
    $f = Join-Path $tmpRoot 'stdin'
    if (Test-Path $f) { [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($f)) }
  }
  function Clear-Calls { foreach ($f in 'ssh.log', 'scp.log', 'code.log', 'stdin') { $f = Join-Path $tmpRoot $f; if (Test-Path $f) { Remove-Item $f } } }
  function Reset-Desktop {   # as init leaves it
    Remove-Item -Recurse -Force $homeDir
    New-Item -ItemType Directory -Force -Path $sshDir, $cfgDir | Out-Null
    foreach ($ext in '', '.pub') { Copy-Item (Join-Path $tmpRoot "desktop$ext") "$pveKey$ext" }
    [IO.File]::WriteAllText((Join-Path $cfgDir 'desktop.env'), "PVE_HOST=root@192.168.3.188`nPVE_KEY=$pveKey`nPVE_DIR=/root`n")
    Clear-Calls
  }
  function Test-Same([string]$f, [string]$g) { (Test-Path $f) -and [IO.File]::ReadAllText($f) -ceq [IO.File]::ReadAllText($g) }
  function Test-Pinned([string]$alias, [string]$ip, [string]$k) {   # in front of the rest, with that address and host key
    $known = Join-Path $sshDir "$alias.known_hosts"
    $conf = [IO.File]::ReadAllText((Join-Path $sshDir 'config'))
    $block = $conf.Substring(0, $conf.IndexOf("# END $alias"))
    return $block.StartsWith("# BEGIN $alias ") -and $block.Contains("HostName $ip") -and $block.Contains('StrictHostKeyChecking yes') -and
      [IO.File]::ReadAllText($known) -ceq "$alias $(Get-Pub $k)`n"
  }
  function Test-Private([string]$f) {   # for this user alone: one rule, inherited from nowhere; mode 600 on Linux
    if (-not $onWindows) { return "$(& stat -c %a $f)" -ceq '600' }
    $acl = Get-Acl -LiteralPath $f
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    return $acl.AreAccessRulesProtected -and $rules.Count -eq 1 -and
      $rules[0].IdentityReference.Value -ceq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  }
  # `secret` takes the key from the clipboard or from a hidden prompt: this
  # runs a script with $env:PASTE in both, on a UTF-8 console
  $paste = Join-Path $tmpRoot 'paste.ps1'
  [IO.File]::WriteAllText($paste, @'
function Get-Clipboard { $env:PASTE }
function Read-Host { $s = New-Object Security.SecureString; foreach ($c in $env:PASTE.ToCharArray()) { $s.AppendChar($c) }; $s }
try { $was = [Console]::InputEncoding; [Console]::InputEncoding = New-Object Text.UTF8Encoding $true } catch { $was = $null }
& $env:SCRIPT @args
if ($was) { [Console]::InputEncoding = $was }
exit $LASTEXITCODE
'@)
  function Invoke-Paste([string]$text, [string[]]$scriptArgs) { Invoke-Ps $paste $scriptArgs @{ PASTE = $text; SCRIPT = $DesktopPs1 } }

  # 7. connect and ssh
  Reset-Desktop
  Set-Sandbox '192.168.3.77' (Get-Pub 'host') (Get-Pub 'sandbox')
  Set-Answer 'key claude' ([IO.File]::ReadAllText((Join-Path $tmpRoot 'sandbox')))
  $r = Invoke-Ps $DesktopPs1 @('connect', 'claude')
  Check "connect saves the sandbox key as the host sends it, for this user only (#99)" (
    $r.Code -eq 0 -and (Test-Same (Join-Path $sshDir 'ai-sandbox') (Join-Path $tmpRoot 'sandbox')) -and (Test-Private (Join-Path $sshDir 'ai-sandbox'))
  )
  Clear-Calls
  $r = Invoke-Ps $DesktopPs1 @('ssh', 'claude')
  Check "  ...and does not fetch a key that is still right (#99)" (
    $r.Code -eq 0 -and (Get-Log 'ssh') -ccontains "$pve -- root@192.168.3.188 sshinfo claude" -and (Get-Log 'ssh') -cnotcontains "$pve -- root@192.168.3.188 key claude"
  )

  # 8. up, down, reset, status, agents
  Set-Sandbox '192.168.3.78' (Get-Pub 'newhost') (Get-Pub 'newsandbox')
  Set-Answer 'key claude' ([IO.File]::ReadAllText((Join-Path $tmpRoot 'newsandbox')))
  Clear-Calls
  $r = Invoke-Ps $DesktopPs1 @('up', 'claude')
  Check "up builds through the restricted key, with a terminal for the questions it may ask (#99)" (
    $r.Code -eq 0 -and (Get-Log 'ssh')[0] -ceq "$pve -t -- root@192.168.3.188 up claude"
  )
  Check "  ...and pins the new sandbox's address, host key and key, if you have connected before (#99)" (
    (Test-Pinned 'ai-sandbox-claude' '192.168.3.78' 'newhost') -and (Test-Same (Join-Path $sshDir 'ai-sandbox') (Join-Path $tmpRoot 'newsandbox')) -and
    (Test-Private (Join-Path $sshDir 'ai-sandbox')) -and (Get-Log 'code').Count -eq 0
  )
  Set-Answer 'sshinfo claude' '' 1
  $r = Invoke-Ps $DesktopPs1 @('reset', 'claude')
  Check "reset that can do all but the pinning says so, and does not fail (#99)" (
    $r.Code -eq 0 -and (Get-Log 'ssh') -ccontains "$pve -t -- root@192.168.3.188 reset claude" -and $r.Out -match "could not pin the rebuilt sandbox's new SSH host key"
  )
  Set-Sandbox '192.168.3.78' (Get-Pub 'newhost') (Get-Pub 'newsandbox')
  Clear-Calls
  foreach ($verb in @('down', 'claude'), @('status'), @('status', 'claude'), @('agents')) { $r = Invoke-Ps $DesktopPs1 $verb }
  Check "down, status and agents reach the host as they are, and ask it nothing else (#99)" (
    ((Get-Log 'ssh') -join '|') -ceq (@("$pve -t -- root@192.168.3.188 down claude", "$pve -- root@192.168.3.188 status", "$pve -- root@192.168.3.188 status claude", "$pve -- root@192.168.3.188 agents") -join '|')
  )
  $r = Invoke-Ps $DesktopPs1 @('up', 'claude', '-Code')
  Check "up -Code opens VS Code (#99)" ($r.Code -eq 0 -and ((Get-Log 'code') -join '') -match 'vscode-remote://ssh-remote\+ai-sandbox-claude/root')
  Set-Answer 'up claude' '' 3
  Clear-Calls
  $r = Invoke-Ps $DesktopPs1 @('up', 'claude', '-Code')
  Check "  ...but not after a build that failed, whose exit code it passes on (#99)" ($r.Code -eq 3 -and (Get-Log 'code').Count -eq 0)

  # 9. secret: exactly the key and a line feed on stdin, and the key nowhere else
  Reset-Desktop
  $r = Invoke-Paste "  sk-clip_test.12345 `r`n" @('secret', 'claude', '-FromClipboard')
  Check "secret -FromClipboard sends the key alone: no spaces, line ends or byte-order mark (#99)" (
    $r.Code -eq 0 -and (Get-Sent) -ceq "sk-clip_test.12345`n" -and (Get-Log 'ssh')[-1] -ceq "$pve -- root@192.168.3.188 secret claude ANTHROPIC_API_KEY"
  )
  Check "  ...and puts it in no command line and not on the screen (#99)" (-not ((Get-Log 'ssh') -match 'sk-clip') -and $r.Out -notmatch 'sk-clip')
  $r = Invoke-Paste 'sk-ant-oat01-token-12345' @('secret', 'claude')
  Check "a pasted Claude subscription token is saved under its own name (#99)" (
    $r.Code -eq 0 -and (Get-Sent) -ceq "sk-ant-oat01-token-12345`n" -and (Get-Log 'ssh')[-1] -ceq "$pve -- root@192.168.3.188 secret claude CLAUDE_CODE_OAUTH_TOKEN"
  )
  Clear-Calls
  $r = Invoke-Paste 'oops!' @('secret', 'claude')
  Check "a paste that went wrong is refused here, and nothing is sent (#99)" ($r.Code -ne 0 -and $r.Out -match 'that is not a key \(5 character' -and $r.Out -notmatch 'oops!' -and $null -eq (Get-Sent))
  Set-Answer 'agents --meta' '' 1
  $r = Invoke-Paste 'sk-old-host-12345' @('secret', 'mistral')
  Check "a host too old to tell the name: the built-in agents still work (#99)" ($r.Code -eq 0 -and (Get-Log 'ssh')[-1] -ceq "$pve -- root@192.168.3.188 secret mistral MISTRAL_API_KEY")
  Set-Answer 'secret claude MY_KEY' '' 4
  $r = Invoke-Paste 'sk-named-12345' @('secret', 'claude', '-Name', 'MY_KEY')
  Check "secret -Name, and the host's refusal as the exit code (#99)" ($r.Code -eq 4 -and (Get-Sent) -ceq "sk-named-12345`n")

  # 10. profile
  $demo = Join-Path $tmpRoot 'demo.sh'
  $utf8 = New-Object Text.UTF8Encoding $false
  [IO.File]::WriteAllText($demo, "profile_demo_meta() { PROFILE_CTID=1070; }`r`n# $([char]0xE9)`r`n", $utf8)
  Clear-Calls
  $r = Invoke-Ps $DesktopPs1 @('profile', $demo)
  Check "profile sends the file, with Unix line ends, as one line of base64 (#99)" (
    $r.Code -eq 0 -and (Get-Log 'ssh')[-1] -ceq "$pve -- root@192.168.3.188 profile demo" -and (Get-Sent) -cmatch '\A[A-Za-z0-9+/=]+\n\z' -and
    $utf8.GetString([Convert]::FromBase64String((Get-Sent))) -ceq "profile_demo_meta() { PROFILE_CTID=1070; }`n# $([char]0xE9)`n"
  )
  Clear-Calls
  $r = Invoke-Ps $DesktopPs1 @('profile', $DesktopPs1)
  Check "  ...and only a .sh file (#99)" ($r.Code -ne 0 -and $r.Out -match 'usage: .*profile' -and (Get-Log 'ssh').Count -eq 0)

  # 11. init
  Reset-Desktop
  $cfg = Join-Path $cfgDir 'desktop.env'
  $hostDir = if ($onWindows) { '/root' } else { Join-Path $tmpRoot 'pve' }
  Remove-Item $pveKey, "$pveKey.pub"
  [IO.File]::WriteAllText($cfg, "PVE_DIR=$hostDir`n")
  $r = Invoke-Ps $DesktopPs1 @('init', '-PveHost', 'root@192.168.3.188')
  Check "init makes the desktop key, saves the settings and tries the restricted key (#99)" (
    $r.Code -eq 0 -and (Test-Path "$pveKey.pub") -and ((Get-Log 'ssh') -join '|') -ceq "-o ConnectTimeout=10 -- root@192.168.3.188 bash -s|$pve -- root@192.168.3.188 agents" -and
    [IO.File]::ReadAllText($cfg) -ceq "PVE_HOST=root@192.168.3.188`r`nPVE_KEY=$pveKey`r`nPVE_DIR=$hostDir`r`n" -and $r.Out -match 'ai-sandbox: ready'
  )
  Check "  ...settings for this user only (#99)" (Test-Private $cfg)
  $sent = Get-Sent
  $files = @([regex]::Matches($sent, "(?s)<<'B64'\n(.*?)\nB64\n") | ForEach-Object { $utf8.GetString([Convert]::FromBase64String($_.Groups[1].Value)) })
  Check "  ...and sends the host a Unix script with both scripts in it, as they are here (#99)" (
    $sent -cmatch '\Aset -euo pipefail\n' -and -not $sent.Contains("`r") -and $files.Count -eq 2 -and
    $files[0] -ceq ([IO.File]::ReadAllText((Join-Path $Repo 'ai-sandbox-remote.sh')) -replace "`r`n", "`n") -and
    $files[1] -ceq ([IO.File]::ReadAllText((Join-Path $Repo 'ai-sandbox.sh')) -replace "`r`n", "`n")
  )
  if (-not $onWindows) {   # the host's half, for real
    $env:AI_SANDBOX_SCRIPT = "$hostDir/ai-sandbox.sh"; $env:HOOK_SNIPPET_DIR = "$tmpRoot/snip"; $env:AUTHORIZED_KEYS = "$hostDir/authorized_keys"
    $said = & bash (Join-Path $tmpRoot 'stdin') 2>&1
    $rc = $LASTEXITCODE
    Remove-Item Env:AI_SANDBOX_SCRIPT, Env:HOOK_SNIPPET_DIR, Env:AUTHORIZED_KEYS
    $keys = if (Test-Path "$hostDir/authorized_keys") { [IO.File]::ReadAllText("$hostDir/authorized_keys") } else { '' }
    $pub = (([IO.File]::ReadAllText("$pveKey.pub")) -split ' ')[0, 1] -join ' '
    Check "  ...which installs them there, and lets this key in for the sandbox commands alone (#99)" (
      $rc -eq 0 -and (Test-Same "$hostDir/ai-sandbox.sh" (Join-Path $Repo 'ai-sandbox.sh')) -and (Test-Same "$hostDir/ai-sandbox-remote.sh" (Join-Path $Repo 'ai-sandbox-remote.sh')) -and
      $keys -cmatch ('\Arestrict,pty,command="[^"]* --remote" ' + [regex]::Escape($pub) + ' ai-sandbox-remote\n\z')
    )
    if ($rc -ne 0) { $said | Select-Object -Last 5 }
  }
  Copy-Item "$pveKey.pub" (Join-Path $answers 'agent')
  Clear-Calls
  $r = Invoke-Ps $DesktopPs1 @('init')
  Check "init again keeps the key and, with that key in ssh-agent, does not log in with it (#99)" (
    $r.Code -eq 0 -and (Test-Same "$pveKey.pub" (Join-Path $answers 'agent')) -and (Get-Log 'ssh')[0] -ceq '-o IdentitiesOnly=yes -o ConnectTimeout=10 -- root@192.168.3.188 bash -s'
  )
  $r = Invoke-Ps $DesktopPs1 @('status')
  Check "  ...which every command warns about, with the way out (#99)" ($r.Out.Contains("ssh-add -d `"$pveKey`""))
  Remove-Item $cfg, (Join-Path $answers 'agent')
  Set-Answer 'bash -s' '' 255
  $r = Invoke-Ps $DesktopPs1 @('init', '-PveHost', 'root@192.168.3.188')
  Check "init that cannot log in says so and saves no settings (#99)" ($r.Code -ne 0 -and $r.Out -match 'host setup failed' -and -not (Test-Path $cfg))

  # 12. vscode-connect.ps1 when it has to ask the host
  Reset-Desktop
  $onHost = @{ PVE_HOST = 'root@192.168.3.188' }
  $key = Join-Path $sshDir 'ai-sandbox-claude'
  Set-Sandbox '192.168.3.88' (Get-Pub 'host') (Get-Pub 'sandbox') "user=agent`nkeyscope=per-agent`n"
  Set-Answer 'scp' ([IO.File]::ReadAllText((Join-Path $tmpRoot 'sandbox')))
  $r = Invoke-Ps $VscodePs1 @('claude') $onHost
  Check "vscode-connect.ps1, first run: fetches the agent's own key, for this user only, and pins the host key (#99)" (
    $r.Code -eq 0 -and (Get-Log 'scp')[0].StartsWith('-q -- root@192.168.3.188:/root/.ai-sandbox/claude/ssh/ai-sandbox ') -and
    (Test-Same $key (Join-Path $tmpRoot 'sandbox')) -and (Test-Private $key) -and (Test-Pinned 'ai-sandbox-claude' '192.168.3.88' 'host')
  )
  Check "  ...and opens that user's home (#99)" (((Get-Log 'code') -join '') -match 'vscode-remote://ssh-remote\+ai-sandbox-claude/home/agent\s*$')
  Set-Sandbox '192.168.3.89' (Get-Pub 'newhost') (Get-Pub 'sandbox') "user=agent`nkeyscope=per-agent`n"
  Clear-Calls
  $r = Invoke-Ps $VscodePs1 @('claude') $onHost
  Check "  ...pins the new host key after a rebuild, with the key it has (#99)" (
    $r.Code -eq 0 -and (Test-Pinned 'ai-sandbox-claude' '192.168.3.89' 'newhost') -and (Get-Log 'scp').Count -eq 0 -and (Get-Log 'code').Count -eq 1
  )
  Set-Sandbox '192.168.3.89' (Get-Pub 'host') (Get-Pub 'newsandbox') "user=agent`nkeyscope=per-agent`n"
  Set-Answer 'scp' 'half a k' 1
  Clear-Calls
  $r = Invoke-Ps $VscodePs1 @('claude') $onHost
  Check "  ...and keeps the key it has when the new one cannot be fetched whole (#99)" (
    $r.Code -ne 0 -and $r.Out -match 'could not fetch the sandbox key' -and (Test-Same $key (Join-Path $tmpRoot 'sandbox')) -and
    @(Get-ChildItem -Force $sshDir | Where-Object { $_.Name.StartsWith('.') }).Count -eq 0 -and (Get-Log 'code').Count -eq 0
  )
  Set-Answer '/root/ai-sandbox.sh sshinfo claude' '' 1
  $r = Invoke-Ps $VscodePs1 @('claude') $onHost
  Check "  ...and says how to start a sandbox that is not running (#99)" ($r.Code -ne 0 -and $r.Out -match "Not running\? Run '/root/ai-sandbox\.sh up claude'")

  Write-Output ""
  Write-Output "passed: $pass  failed: $fail"
  exit [int]($fail -ne 0)
} finally {
  if (Test-Path $tmpRoot) { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $tmpRoot }
}
