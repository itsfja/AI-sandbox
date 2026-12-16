# vscode-connect.ps1: open VS Code straight into an ai-sandbox agent
# instance, refreshing the desktop ssh entry first, so no manual export
# fetching after rebuilds. Companion to ai-sandbox.sh
# (https://github.com/itsfja/AI-sandbox).
#
# Usage (Windows 10+, PowerShell; ssh and scp are built in):
#   $env:PVE_HOST = 'root@192.168.3.188'
#   .\vscode-connect.ps1 mistral              # opens /root
#   .\vscode-connect.ps1 mistral /root/work   # other folder
#   (or $env:AGENT = 'mistral' instead of the first argument)
#
# Required env var:
#   PVE_HOST    Proxmox host to reach over ssh, e.g. root@192.168.3.188
#               (needs an account that can read the sandbox key there,
#               root by default, and the host reachable from your LAN)
# Optional env overrides (set before running):
#   PVE_SCRIPT  path of ai-sandbox.sh on the host (default /root/ai-sandbox.sh)
#   PVE_KEY     path of the managed sandbox private key on the host
#               (default /root/.ai-sandbox/ssh/ai-sandbox — one key for every agent)
#   SSH_ALIAS   desktop ssh alias for the sandbox (default ai-sandbox-<agent>)
#
# Per run: same flow as vscode-connect.sh. See that script's header or the
# README section 'Coding from the sandbox in VS Code (Remote-SSH)'. The
# sandbox's SSH host key is pinned (as the host reads it from inside the
# container) in ~\.ssh\<alias>.known_hosts, so ssh and VS Code refuse
# anything else that answers at the sandbox's address.

$ErrorActionPreference = 'Stop'

function Die([string]$msg) { Write-Host "vscode-connect: $msg" -ForegroundColor Red; exit 1 }
function Note([string]$msg) { Write-Host "vscode-connect: $msg" }

$Agent     = if ($args.Count -gt 0 -and $args[0]) { "$($args[0])" } elseif ($env:AGENT) { $env:AGENT } else { '' }
if ($Agent -cnotmatch '^[a-z][a-z0-9]{0,15}\z' -or $Agent -ceq 'golden') {
  Die "usage: .\vscode-connect.ps1 <agent> [folder]  (e.g. mistral; '/root/ai-sandbox.sh agents' on the host lists them)"
}
$PveHost   = "$(if ($env:PVE_HOST)   { $env:PVE_HOST }   else { '' })"
$PveScript = "$(if ($env:PVE_SCRIPT) { $env:PVE_SCRIPT } else { '/root/ai-sandbox.sh' })"
$PveKey    = "$(if ($env:PVE_KEY)    { $env:PVE_KEY }    else { '/root/.ai-sandbox/ssh/ai-sandbox' })"
$SshAlias  = "$(if ($env:SSH_ALIAS)  { $env:SSH_ALIAS }  else { "ai-sandbox-$Agent" })"
$Workspace = if ($args.Count -gt 1 -and $args[1]) { "$($args[1])" } else { '' }
if ($Workspace -and -not $Workspace.StartsWith('/')) { $Workspace = '/' + $Workspace }

$SshDir     = Join-Path $env:USERPROFILE '.ssh'
$KeyFile    = Join-Path $SshDir 'ai-sandbox'
$ConfigFile = Join-Path $SshDir 'config'
$KnownFile  = Join-Path $SshDir "$SshAlias.known_hosts"
$MarkBegin  = "# BEGIN $SshAlias (managed by vscode-connect.ps1; do not edit between markers)"
$MarkEnd    = "# END $SshAlias"
$Utf8NoBom  = New-Object Text.UTF8Encoding $false

function Lock-KeyFile([string]$path) {
  if ($IsLinux -or $IsMacOS) {
    $ErrorActionPreference = 'Continue'
    & chmod 600 -- $path 2>$null
    if ($LASTEXITCODE -ne 0) { Die "could not lock permissions on ${path}" }
    return
  }
  try {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object Security.AccessControl.FileSystemAccessRule(
      $sid,
      [Security.AccessControl.FileSystemRights]::FullControl,
      [Security.AccessControl.AccessControlType]::Allow
    )
    $acl.AddAccessRule($rule)
    # only .NET Framework (Windows PowerShell 5.1) has this on IO.File; PowerShell 7 has it here
    if ([IO.File].GetMethod('SetAccessControl')) { [IO.File]::SetAccessControl($path, $acl) }
    else { [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]$path, $acl) }
  } catch {
    Die "could not lock permissions on ${path}: $($_.Exception.Message)"
  }
}

function Probe {
  $ErrorActionPreference = 'Continue'
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR -- $SshAlias true 2>$null | Out-Null
  return ($LASTEXITCODE -eq 0)
}

function Get-KeyBlob([string]$path) {
  $ErrorActionPreference = 'Continue'
  $have = @(ssh-keygen -y -f $path 2>$null)
  if ($LASTEXITCODE -ne 0 -or $have.Count -eq 0) { return '' }
  $fields = @("$($have[0])".Trim() -split '\s+')
  if ($fields.Count -lt 2) { return '' }
  return $fields[1]
}

function Test-PinnedKeyInAgent([string]$pubPath) {
  if (-not (Test-Path $pubPath)) { return $false }
  $parts = @(([IO.File]::ReadAllLines($pubPath, $Utf8NoBom) | Select-Object -First 1) -split '\s+')
  $blob = if ($parts.Count -ge 2) { $parts[1] } else { '' }
  if (-not $blob) { return $false }
  $ErrorActionPreference = 'Continue'
  $loaded = @(ssh-add -L 2>$null)
  if ($LASTEXITCODE -ne 0) { return $false }
  foreach ($line in $loaded) {
    $fields = @("$line".Trim() -split '\s+')
    if ($fields.Count -ge 2 -and $fields[1] -ceq $blob) { return $true }
  }
  return $false
}

# The managed block for this alias pins a host key (StrictHostKeyChecking
# yes + HostKeyAlias + UserKnownHostsFile + non-empty known_hosts): only then
# is a working probe proof of the sandbox.
function Test-PinnedEntry {
  if (-not (Test-Path $ConfigFile) -or -not (Test-Path $KnownFile)) { return $false }
  if ((Get-Item $KnownFile).Length -eq 0) { return $false }
  $m = [regex]::Match([IO.File]::ReadAllText($ConfigFile), '(?s)# BEGIN ' + [regex]::Escape($SshAlias) + ' \(managed by [^)]*\)(.*?)' + [regex]::Escape($MarkEnd))
  if (-not $m.Success) { return $false }
  $body = $m.Groups[1].Value
  return (
    ($body -match ('(?m)^\s*HostKeyAlias\s+' + [regex]::Escape($SshAlias) + '\s*$')) -and
    ($body -match '(?m)^\s*StrictHostKeyChecking\s+yes\s*$') -and
    ($body -match '(?m)^\s*UserKnownHostsFile\s+\S+')
  )
}

function Get-ManagedUser {
  if (-not (Test-Path $ConfigFile)) { return 'root' }
  $m = [regex]::Match([IO.File]::ReadAllText($ConfigFile), '(?s)# BEGIN ' + [regex]::Escape($SshAlias) + ' \(managed by [^)]*\)(.*?)' + [regex]::Escape($MarkEnd))
  if ($m.Success -and ($m.Groups[1].Value -match '(?im)^\s*User\s+(\S+)\s*$')) {
    return $Matches[1]
  }
  return 'root'
}

function Launch {
  $ws = $Workspace
  if (-not $ws) {
    $u = Get-ManagedUser
    $ws = if ($u -cne 'root') { "/home/$u" } else { '/root' }
  }
  if (-not $ws.StartsWith('/')) { $ws = '/' + $ws }
  $encoded = ($ws -replace '%', '%25' -replace ' ', '%20' -replace '\?', '%3F' -replace '#', '%23')
  Note "opening VS Code in ssh-remote+$SshAlias$ws ..."
  Note "first connect after a rebuild downloads vscode-server; the agent's extension reinstalls itself when listed in remote.SSH.defaultExtensions (README: VS Code setup), else one 'Install in SSH: $SshAlias' click."
  code --folder-uri "vscode-remote://ssh-remote+$SshAlias$encoded"
  exit $LASTEXITCODE
}

if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
  Die "ssh not found; Settings > Apps > Optional Features > OpenSSH Client, then reopen the terminal"
}
if (-not (Get-Command code -ErrorAction SilentlyContinue)) {
  Die "'code' CLI not found; in VS Code: Command Palette > 'Shell Command: Install code command in PATH'"
}
if (-not $PveHost) {
  Die "PVE_HOST is not set, e.g. `$env:PVE_HOST = 'root@192.168.3.188'; .\vscode-connect.ps1 (transient: this window only)`n  or make it permanent: [Environment]::SetEnvironmentVariable('PVE_HOST', 'root@192.168.3.188', 'User'), then open a new window"
}
if ($PveHost -notmatch '^[A-Za-z0-9._][A-Za-z0-9._-]*@[A-Za-z0-9.:_-]+\z') { Die "invalid PVE_HOST '$PveHost'" }
if ($PveScript -notmatch '^/[A-Za-z0-9._/-]+\z' -or "/$PveScript/" -like '*/../*') { Die "invalid PVE_SCRIPT '$PveScript'" }
if ($PveKey -notmatch '^/[A-Za-z0-9._/-]+\z' -or "/$PveKey/" -like '*/../*') { Die "invalid PVE_KEY '$PveKey'" }
if ($SshAlias -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z' -or $SshAlias -like '*..*') { Die "invalid SSH_ALIAS '$SshAlias'" }

# --- fast path: alias already works, with a pinned host key -------------
if ((Test-PinnedEntry) -and (Probe)) { Launch }

# --- stale path: refresh from the host ---------------------------------
Note "refreshing the ssh entry for $SshAlias from $PveHost (new IP or host key after a rebuild, or a first connect) ..."

# ai-sandbox.ps1's desktop key (~\.ssh\ai-sandbox-pve) is pinned to the
# host's restricted dispatcher. If it is loaded in ssh-agent, ssh would offer
# it first and this root login would land in the dispatcher, so then use
# only identity files (or a password) for the host.
$PveOpts = @()
if (Test-PinnedKeyInAgent (Join-Path $SshDir 'ai-sandbox-pve.pub')) {
  $PveOpts = @('-o', 'IdentitiesOnly=yes')
}

# one call: the sandbox's IP, the SSH host key the host read from inside
# the container, and the public half of the sandbox key (plus optional user/keyscope)
$lines = ssh @PveOpts -- $PveHost "$PveScript sshinfo $Agent"
if ($LASTEXITCODE -ne 0) { Die "could not get the $Agent sandbox's address and host key from $PveHost (output above). Not running? Run '$PveScript up $Agent' on the Proxmox host. A host script older than 'sshinfo'? Update it there (git pull)." }
$info = @{}
foreach ($line in $lines) {
  if ("$line" -match '^(ip|hostkey|userkey|user|keyscope)=(.*)\z') { $info[$Matches[1]] = $Matches[2].Trim() }
}
$newIp = $info['ip']
if (-not $newIp) { Die "the $Agent sandbox is not running (no IP). Run '$PveScript up $Agent' on the Proxmox host first." }
if ($newIp -notmatch '^[0-9A-Fa-f:.]+\z') { Die "unexpected IP from '$PveScript sshinfo $Agent': $newIp" }
if ($info['hostkey'] -cnotmatch '^ssh-ed25519 [A-Za-z0-9+/]+=*\z') { Die "the host returned no valid SSH host key for the $Agent sandbox" }
if ($info['user'] -and $info['user'] -cnotmatch '^[a-z_][a-z0-9_-]{0,31}\z') { Die "the host returned an invalid SSH user for the $Agent sandbox: $($info['user'])" }
if ($info['keyscope'] -and $info['keyscope'] -cnotmatch '^(shared|per-agent)\z') { Die "the host returned an invalid SSH key scope for the $Agent sandbox: $($info['keyscope'])" }
$sshUser = if ($info['user']) { $info['user'] } else { 'root' }
$keyName = if ($info['keyscope'] -ceq 'per-agent') { "ai-sandbox-$Agent" } else { 'ai-sandbox' }
$KeyFile = Join-Path $SshDir $keyName
if ($info['keyscope'] -ceq 'per-agent' -and -not $env:PVE_KEY) {
  $PveKey = "/root/.ai-sandbox/$Agent/ssh/ai-sandbox"
}
Note "current sandbox IP: $newIp"

New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
$fetch = -not (Test-Path $KeyFile)
if (-not $fetch -and $info['userkey']) {
  $haveBlob = Get-KeyBlob $KeyFile
  if ($haveBlob -cne (($info['userkey'] -split ' ')[1])) {
    Note "the sandbox key at $KeyFile does not match the host's any more; fetching the current one"
    $fetch = $true
  }
}
if ($fetch) {
  # Stage into a freshly locked temp file so a failed scp never truncates an existing key.
  $tmpKey = Join-Path $SshDir (".ai-sandbox-key." + [Guid]::NewGuid().ToString('N'))
  try {
    [IO.File]::WriteAllText($tmpKey, '')
    Lock-KeyFile $tmpKey
    scp -q @PveOpts -- "${PveHost}:$PveKey" $tmpKey
    if ($LASTEXITCODE -ne 0) { Die "could not fetch the sandbox key from ${PveHost}:$PveKey" }
    Lock-KeyFile $tmpKey
    Move-Item -Force -Path $tmpKey -Destination $KeyFile
  } finally {
    if (Test-Path $tmpKey) { Remove-Item -Force -ErrorAction SilentlyContinue $tmpKey }
  }
  Note "sandbox key saved at $KeyFile (rebuilds reuse it)."
}
# the host key the Proxmox host read from the container, for this alias only
[IO.File]::WriteAllText($KnownFile, "$SshAlias $($info['hostkey'])`n", $Utf8NoBom)

# Rewrite ONLY the managed block: drop the previous managed block and any
# legacy unmarked 'Host <alias>' block left by the manual export flow,
# keep every other host entry untouched, then PREPEND a fresh marked block
# (OpenSSH uses first-match-wins, so an earlier Host * cannot disable pinning).
$block = @"
$MarkBegin
Host $SshAlias
    HostName $newIp
    User $sshUser
    IdentityFile ~/.ssh/$keyName
    IdentitiesOnly yes
    # host key pinned: the one the Proxmox host read from the container on
    # the last refresh; a rebuild's new key is pinned the same way
    HostKeyAlias $SshAlias
    UserKnownHostsFile ~/.ssh/$SshAlias.known_hosts
    StrictHostKeyChecking yes
$MarkEnd
"@

$conf = ''
if (Test-Path $ConfigFile) { $conf = [IO.File]::ReadAllText($ConfigFile) }
# (any managed block for this alias: ours, or the one ai-sandbox.ps1 writes)
$conf = [regex]::Replace($conf, '(?s)# BEGIN ' + [regex]::Escape($SshAlias) + ' \(managed by [^)]*\).*?' + [regex]::Escape($MarkEnd) + '\r?\n?', '')
$conf = [regex]::Replace($conf, '(?ims)^Host[ \t]+' + [regex]::Escape($SshAlias) + '[ \t]*\r?\n.*?(?=^(?:Host|Match)[ \t]|\z)', '')
if ([string]::IsNullOrWhiteSpace($conf)) {
  $conf = $block + "`r`n"
} else {
  $conf = $block + "`r`n`r`n" + $conf.TrimStart("`r", "`n")
}
# UTF-8 without a BOM: other entries keep every character (ASCII would turn them into '?')
[IO.File]::WriteAllText($ConfigFile, $conf, $Utf8NoBom)
Note "ssh config updated: Host $SshAlias -> $newIp, host key pinned (only the managed block was touched)."

# A just-started sandbox may still be finishing provisioning; wait a bit.
$ok = $false
foreach ($i in 1..15) {
  if (Probe) { $ok = $true; break }
  Start-Sleep -Seconds 2
}
if (-not $ok) { Die "ssh $SshAlias still fails after refresh. Check the network/DHCP, or run '$PveScript status $Agent' on the Proxmox host." }
Launch
