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

$Agent     = if ($args.Count -gt 0 -and $args[0]) { "$($args[0])" } elseif ($env:AGENT) { $env:AGENT } else { '' }
if ($Agent -cnotmatch '^[a-z][a-z0-9]{0,15}$') {
  Write-Host "vscode-connect: usage: .\vscode-connect.ps1 <agent> [folder]  (e.g. mistral; '/root/ai-sandbox.sh agents' on the host lists them)" -ForegroundColor Red
  exit 1
}
$PveHost   = "$(if ($env:PVE_HOST)   { $env:PVE_HOST }   else { '' })"
$PveScript = "$(if ($env:PVE_SCRIPT) { $env:PVE_SCRIPT } else { '/root/ai-sandbox.sh' })"
$PveKey    = "$(if ($env:PVE_KEY)    { $env:PVE_KEY }    else { '/root/.ai-sandbox/ssh/ai-sandbox' })"
$SshAlias  = "$(if ($env:SSH_ALIAS)  { $env:SSH_ALIAS }  else { "ai-sandbox-$Agent" })"
$Workspace = if ($args.Count -gt 1 -and $args[1]) { "$($args[1])" } else { '/root' }
if (-not $Workspace.StartsWith('/')) { $Workspace = '/' + $Workspace }

$SshDir     = Join-Path $env:USERPROFILE '.ssh'
$KeyFile    = Join-Path $SshDir 'ai-sandbox'
$ConfigFile = Join-Path $SshDir 'config'
$MarkBegin  = "# BEGIN $SshAlias (managed by vscode-connect.ps1; do not edit between markers)"
$MarkEnd    = "# END $SshAlias"

function Die([string]$msg) { Write-Host "vscode-connect: $msg" -ForegroundColor Red; exit 1 }
function Note([string]$msg) { Write-Host "vscode-connect: $msg" }

function Probe {
  ssh -o BatchMode=yes -o ConnectTimeout=5 $SshAlias true 2>$null | Out-Null
  return ($LASTEXITCODE -eq 0)
}

# The managed block for this alias pins a host key (StrictHostKeyChecking
# yes + HostKeyAlias): only then is a working probe proof of the sandbox.
function Test-PinnedEntry {
  if (-not (Test-Path $ConfigFile)) { return $false }
  $m = [regex]::Match([IO.File]::ReadAllText($ConfigFile), '(?s)# BEGIN ' + [regex]::Escape($SshAlias) + ' \(managed by [^)]*\)(.*?)' + [regex]::Escape($MarkEnd))
  if (-not $m.Success) { return $false }
  $body = $m.Groups[1].Value
  return (($body -match ('(?m)^\s*HostKeyAlias\s+' + [regex]::Escape($SshAlias) + '\s*$')) -and ($body -match '(?m)^\s*StrictHostKeyChecking\s+yes\s*$'))
}

function Launch {
  Note "opening VS Code in ssh-remote+$SshAlias$Workspace ..."
  Note "first connect after a rebuild downloads vscode-server; the agent's extension reinstalls itself when listed in remote.SSH.defaultExtensions (README: VS Code setup), else one 'Install in SSH: $SshAlias' click."
  code --folder-uri "vscode-remote://ssh-remote+$SshAlias$Workspace"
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
if ($PveHost -match '^-' -or $PveHost -match '\s') { Die "invalid PVE_HOST '$PveHost'" }

# --- fast path: alias already works, with a pinned host key -------------
if ((Test-PinnedEntry) -and (Probe)) { Launch }

# --- stale path: refresh from the host ---------------------------------
Note "refreshing the ssh entry for $SshAlias from $PveHost (new IP or host key after a rebuild, or a first connect) ..."

# ai-sandbox.ps1's desktop key (~\.ssh\ai-sandbox-pve) is pinned to the
# host's restricted dispatcher. If it is loaded in ssh-agent, ssh would offer
# it first and this root login would land in the dispatcher, so then use
# only identity files (or a password) for the host.
$PveOpts = @()
$pinnedPub = Join-Path $SshDir 'ai-sandbox-pve.pub'
if (Test-Path $pinnedPub) {
  $blob = ((Get-Content $pinnedPub | Select-Object -First 1) -split ' ')[1]
  $loaded = ssh-add -L 2>$null
  if ($blob -and ($loaded | Where-Object { $_ -like "* $blob*" })) { $PveOpts = @('-o', 'IdentitiesOnly=yes') }
}

# one call: the sandbox's IP, the SSH host key the host read from inside
# the container, and the public half of the sandbox key
$lines = ssh @PveOpts -- $PveHost "$PveScript sshinfo $Agent"
if ($LASTEXITCODE -ne 0) { Die "could not get the $Agent sandbox's address and host key from $PveHost (output above). Not running? Run '$PveScript up $Agent' on the Proxmox host. A host script older than 'sshinfo'? Update it there (git pull)." }
$info = @{}
foreach ($line in $lines) {
  if ("$line" -match '^(ip|hostkey|userkey)=(.*)$') { $info[$Matches[1]] = $Matches[2].Trim() }
}
$newIp = $info['ip']
if (-not $newIp) { Die "the $Agent sandbox is not running (no IP). Run '$PveScript up $Agent' on the Proxmox host first." }
if ($newIp -notmatch '^[0-9A-Fa-f:.]+$') { Die "unexpected IP from '$PveScript sshinfo $Agent': $newIp" }
if ($info['hostkey'] -cnotmatch '^ssh-ed25519 [A-Za-z0-9+/]+=*$') { Die "the host returned no valid SSH host key for the $Agent sandbox" }
Note "current sandbox IP: $newIp"

New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
$fetch = -not (Test-Path $KeyFile)
if (-not $fetch -and $info['userkey']) {
  $have = @(ssh-keygen -y -f $KeyFile 2>$null)
  $haveBlob = if ($have.Count -gt 0) { @("$($have[0])".Trim() -split '\s+')[1] } else { '' }
  if ($haveBlob -cne (($info['userkey'] -split ' ')[1])) {
    Note "the sandbox key at $KeyFile does not match the host's any more; fetching the current one"
    $fetch = $true
  }
}
if ($fetch) {
  # pre-create and lock ACLs before scp writes the private key
  if (-not (Test-Path $KeyFile)) { [IO.File]::WriteAllText($KeyFile, '') }
  $aclOut = icacls $KeyFile /inheritance:r /grant:r "$($env:USERNAME):F" 2>&1
  if ($LASTEXITCODE -ne 0) { Die "could not lock permissions on ${KeyFile}: $aclOut" }
  scp -q @PveOpts -- "${PveHost}:$PveKey" $KeyFile
  if ($LASTEXITCODE -ne 0) { Die "could not fetch the sandbox key from ${PveHost}:$PveKey" }
  Note "sandbox key saved at $KeyFile (rebuilds reuse it)."
}
# the host key the Proxmox host read from the container, for this alias only
[IO.File]::WriteAllText((Join-Path $SshDir "$SshAlias.known_hosts"), "$SshAlias $($info['hostkey'])`n", (New-Object Text.UTF8Encoding $false))

# Rewrite ONLY the managed block: drop the previous managed block and any
# legacy unmarked 'Host <alias>' block left by the manual export flow,
# keep every other host entry untouched, then append a fresh marked block.
$block = @"
$MarkBegin
Host $SshAlias
    HostName $newIp
    User root
    IdentityFile ~/.ssh/ai-sandbox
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
$conf = [regex]::Replace($conf, '(?ms)^Host ' + [regex]::Escape($SshAlias) + '[ \t]*\r?\n.*?(?=^(?:Host|Match)[ \t]|\z)', '')
if ([string]::IsNullOrWhiteSpace($conf)) { $conf = $block } else { $conf = $conf.TrimEnd("`r", "`n") + "`r`n" + $block }
# UTF-8 without a BOM: other entries keep every character (ASCII would turn them into '?')
[IO.File]::WriteAllText($ConfigFile, $conf, (New-Object Text.UTF8Encoding $false))
Note "ssh config updated: Host $SshAlias -> $newIp, host key pinned (only the managed block was touched)."

# A just-started sandbox may still be finishing provisioning; wait a bit.
$ok = $false
foreach ($i in 1..15) {
  if (Probe) { $ok = $true; break }
  Start-Sleep -Seconds 2
}
if (-not $ok) { Die "ssh $SshAlias still fails after refresh. Check the network/DHCP, or run '$PveScript status $Agent' on the Proxmox host." }
Launch
