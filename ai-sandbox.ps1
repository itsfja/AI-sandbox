# ai-sandbox.ps1: drive ai-sandbox.sh on the Proxmox host from a Windows
# desktop. Companion to ai-sandbox.sh and ai-sandbox-remote.sh
# (https://github.com/itsfja/AI-sandbox).
#
# The desktop never gets a root shell on the host: `init` installs a
# dedicated key that the host pins to ai-sandbox-remote.sh, which only
# accepts the verbs below (README: "Driving it from your desktop").
#
# Usage (Windows 10+, PowerShell; ssh/scp/ssh-keygen are built in):
#   .\ai-sandbox.ps1 init -PveHost root@192.168.3.188   once: key + host side
#                    [-PveScript /root/AI-sandbox/ai-sandbox.sh]  the host's script, if
#                                                       init should not find it itself
#   .\ai-sandbox.ps1 agents                             list agent profiles
#   .\ai-sandbox.ps1 status [agent]
#   .\ai-sandbox.ps1 up <agent> [-Code]                 build; -Code opens VS Code
#   .\ai-sandbox.ps1 down <agent>
#   .\ai-sandbox.ps1 reset <agent> [-Code]
#   .\ai-sandbox.ps1 secret <agent> [-Name VAR]         set the agent's key (pasted hidden,
#                    [-FromClipboard]                   or read from the clipboard)
#   .\ai-sandbox.ps1 profile <file.sh>                  upload a drop-in profile
#                                                       (host must allow it: REMOTE_PROFILES=on)
#   .\ai-sandbox.ps1 connect <agent> [folder]           VS Code into the sandbox
#   .\ai-sandbox.ps1 ssh <agent> [cmd...]               terminal (or command) in the sandbox
#
# connect and ssh (and up/reset, once you have connected before) pin the
# sandbox's SSH host key, as the host reads it from inside the container,
# in ~\.ssh\ai-sandbox-<agent>.known_hosts: ssh and VS Code then refuse
# anything else that answers at the sandbox's address.
#
# Settings: %USERPROFILE%\.ai-sandbox\desktop.env (written by init), plain
# KEY=value lines. PVE_HOST: -PveHost, then desktop.env, then $env:PVE_HOST.
#   PVE_HOST   root@<proxmox address>
#   PVE_KEY    desktop key pinned to ai-sandbox-remote.sh (default ~\.ssh\ai-sandbox-pve)
#   PVE_DIR    where ai-sandbox.sh lives on the host (default /root)

$ErrorActionPreference = 'Stop'

function Die([string]$msg) { Write-Host "ai-sandbox: $msg" -ForegroundColor Red; exit 1 }
function Note([string]$msg) { Write-Host "ai-sandbox: $msg" }

# Parse $args manually rather than via [CmdletBinding()] so `ssh <agent> [cmd...]`
# never has PowerShell bind CommonParameters (-d, -v, -p) or script flags (-c,
# -f, -n) intended for the remote command.
$Command = 'help'
$Target = ''
$Folder = ''
$PveHost = ''
$PveScript = ''
$Name = ''
$Code = $false
$FromClipboard = $false
$SshCmd = @()

$rawArgs = @($args)
$idx = 0
if ($rawArgs.Count -gt 0) {
  $Command = "$($rawArgs[0])"
  $idx = 1
}
$pos = @()
while ($idx -lt $rawArgs.Count) {
  $tok = "$($rawArgs[$idx])"
  if ($Command -ceq 'ssh' -and $pos.Count -ge 1) {
    if ($tok -ceq '--') { $idx++ }
    if ($idx -lt $rawArgs.Count) {
      $SshCmd = @($rawArgs[$idx..($rawArgs.Count - 1)] | ForEach-Object { "$_" })
    }
    break
  }
  switch -Regex ($tok) {
    '^-PveHost$' {
      if ($idx + 1 -ge $rawArgs.Count) { Die "-PveHost requires a value" }
      $PveHost = "$($rawArgs[$idx + 1])"; $idx += 2; continue
    }
    '^-PveScript$' {
      if ($idx + 1 -ge $rawArgs.Count) { Die "-PveScript requires a value" }
      $PveScript = "$($rawArgs[$idx + 1])"; $idx += 2; continue
    }
    '^-Name$' {
      if ($idx + 1 -ge $rawArgs.Count) { Die "-Name requires a value" }
      $Name = "$($rawArgs[$idx + 1])"; $idx += 2; continue
    }
    '^-Target$' {
      if ($idx + 1 -ge $rawArgs.Count) { Die "-Target requires a value" }
      $Target = "$($rawArgs[$idx + 1])"; $idx += 2; continue
    }
    '^-Folder$' {
      if ($idx + 1 -ge $rawArgs.Count) { Die "-Folder requires a value" }
      $Folder = "$($rawArgs[$idx + 1])"; $idx += 2; continue
    }
    '^-Code$'          { $Code = $true; $idx++; continue }
    '^-FromClipboard$' { $FromClipboard = $true; $idx++; continue }
    '^--$' {
      $idx++
      if ($Command -ceq 'ssh' -and $idx -lt $rawArgs.Count -and $pos.Count -eq 0) {
        $pos += "$($rawArgs[$idx])"; $idx++
        if ($idx -lt $rawArgs.Count) {
          $SshCmd = @($rawArgs[$idx..($rawArgs.Count - 1)] | ForEach-Object { "$_" })
        }
        break
      }
      while ($idx -lt $rawArgs.Count) { $pos += "$($rawArgs[$idx])"; $idx++ }
      break
    }
    default { $pos += $tok; $idx++ }
  }
}
if (-not $Target -and $pos.Count -gt 0) { $Target = $pos[0] }
if ($Command -cne 'ssh' -and $pos.Count -gt 1) { $Folder = $pos[1] }

$CfgDir  = Join-Path $env:USERPROFILE '.ai-sandbox'
$CfgFile = Join-Path $CfgDir 'desktop.env'
$SshDir  = Join-Path $env:USERPROFILE '.ssh'
$SshConfig  = Join-Path $SshDir 'config'
$Utf8NoBom  = New-Object Text.UTF8Encoding $false

# Fallback secret variable names only when talking to an older host copy
# that predates `agents --meta` (new hosts report PROFILE_SECRET_VAR directly).
$LegacySecretNames = @{
  mistral      = 'MISTRAL_API_KEY'
  claude       = 'ANTHROPIC_API_KEY'
  gemini       = 'GEMINI_API_KEY'
  deepseek     = 'DEEPSEEK_API_KEY'
  vibedeepseek = 'DEEPSEEK_API_KEY'
}

function Read-Settings {
  # -PveHost > desktop.env (what init saved) > $env:PVE_HOST (shared with
  # vscode-connect.ps1) > nothing
  $s = @{ PVE_HOST = ''; PVE_KEY = (Join-Path $SshDir 'ai-sandbox-pve'); PVE_DIR = '/root' }
  if ($env:PVE_HOST) { $s.PVE_HOST = $env:PVE_HOST }
  if (Test-Path $CfgFile) {
    foreach ($line in [IO.File]::ReadAllLines($CfgFile, $Utf8NoBom)) {
      if ($line -match '^\s*([A-Z_]+)\s*=\s*(.*?)\s*\z') { $s[$Matches[1]] = $Matches[2] }
    }
  }
  if ($PveHost) { $s.PVE_HOST = $PveHost }
  return $s
}

function Save-Settings($s) {
  New-Item -ItemType Directory -Force -Path $CfgDir | Out-Null
  $text = "PVE_HOST=$($s.PVE_HOST)`r`nPVE_KEY=$($s.PVE_KEY)`r`nPVE_DIR=$($s.PVE_DIR)`r`n"
  # UTF-8 without BOM so non-ASCII %USERPROFILE% paths survive intact
  [IO.File]::WriteAllText($CfgFile, $text, $Utf8NoBom)
  Lock-KeyFile $CfgFile
}

function Assert-Agent([string]$a) {
  if ($a -cnotmatch '^[a-z][a-z0-9]{0,15}\z' -or $a -ceq 'golden') {
    Die "give an agent name, e.g. '.\ai-sandbox.ps1 $Command deepseek' ('.\ai-sandbox.ps1 agents' lists them)"
  }
}

function Assert-PveHost([string]$h) {
  if ($h -notmatch '^[A-Za-z0-9._][A-Za-z0-9._-]*@[A-Za-z0-9.:_-]+\z') { Die "PVE_HOST must look like root@192.168.3.188" }
}

function Test-CleanAbsPath([string]$p) {
  return ($p -match '^/[A-Za-z0-9._/-]+\z') -and ("/$p/" -notlike '*/../*')
}

function Assert-Ready($s) {
  if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
    Die "ssh not found; Settings > Apps > Optional Features > OpenSSH Client, then reopen the terminal"
  }
  if (-not $s.PVE_HOST) { Die "no Proxmox host set; run '.\ai-sandbox.ps1 init -PveHost root@<address>' first" }
  Assert-PveHost $s.PVE_HOST
  if (-not (Test-Path $s.PVE_KEY)) { Die "desktop key $($s.PVE_KEY) not found; run '.\ai-sandbox.ps1 init' first" }
  if (Test-KeyInAgent $s) {
    Write-Host ("ai-sandbox: warning: $($s.PVE_KEY) is loaded in ssh-agent. A plain 'ssh $($s.PVE_HOST)' may then log in " +
      "with it and reach only the sandbox commands, not a shell. Remove it: ssh-add -d `"$($s.PVE_KEY)`"") -ForegroundColor Yellow
  }
}

# $true when the desktop's restricted key is held by ssh-agent. Runs with
# 'Continue': see Test-SandboxSsh.
function Test-KeyInAgent($s) {
  $pub = "$($s.PVE_KEY).pub"
  if (-not (Test-Path $pub)) { return $false }
  $parts = @(([IO.File]::ReadAllLines($pub, $Utf8NoBom) | Select-Object -First 1) -split '\s+')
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

function PveArgs($s, [switch]$Tty) {
  $a = @('-i', $s.PVE_KEY, '-o', 'IdentitiesOnly=yes', '-o', 'ConnectTimeout=10')
  if ($Tty) { $a += '-t' }
  return $a + @('--', $s.PVE_HOST)
}

# Verbs run through ai-sandbox-remote.sh on the host. Interactive calls
# are made inline at script scope (not inside a function) so ssh writes
# straight to the console: a function would capture its output, and the
# work guard's "[y/N]" prompt would never show. Use -t for those.
function Get-PveOutput($s, [string]$verb, [switch]$Soft) {
  $a = PveArgs $s
  $out = & ssh @a $verb
  if ($LASTEXITCODE -ne 0) {
    if ($Soft) { return $null }
    Die "'$verb' failed on $($s.PVE_HOST) (exit $LASTEXITCODE)"
  }
  return $out
}

function Get-AgentSecretVar($s, [string]$agent) {
  # Runs with 'Continue' so Windows PowerShell 5.1 does not turn ssh stderr
  # (e.g. an older host rejecting `agents --meta`) into a terminating error.
  $ErrorActionPreference = 'Continue'
  $a = PveArgs $s
  $meta = @(& ssh @a 'agents --meta' 2>$null)
  if ($LASTEXITCODE -eq 0) {
    foreach ($line in $meta) {
      $cols = "$line" -split "`t"
      if ($cols.Count -ge 4 -and $cols[0] -ceq $agent -and $cols[3] -and $cols[3] -ne '-') {
        return $cols[3]
      }
    }
    return ''
  }
  return $LegacySecretNames[$agent]
}

function Format-WinArg([string]$arg) {
  if ($arg -eq '') { return '""' }
  if ($arg -notmatch '[\s"]') { return $arg }
  return '"' + ($arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

# Run ssh with $text (ASCII: base64, a token, the init script) as its
# stdin, exactly, plus one LF. Piping a string into a native command would
# let Windows PowerShell 5.1 add CRLF and, on a UTF-8 console, a byte-order
# mark; .NET Framework's Process writes that mark too, from the console's
# input encoding, so that is set to ASCII just while ssh starts. ssh's
# stdout and stderr stay on the console. Returns ssh's exit code.
function Invoke-SshWithInput([string[]]$sshArgs, [string]$text) {
  if ($text -match '[^\x00-\x7F]') { Die "internal: non-ASCII input for ssh" }
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = (Get-Command ssh).Source
  $psi.Arguments = ($sshArgs | ForEach-Object { Format-WinArg $_ }) -join ' '
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $prev = $null
  try { $prev = [Console]::InputEncoding; [Console]::InputEncoding = [Text.Encoding]::ASCII } catch { $prev = $null }
  try { $p = [Diagnostics.Process]::Start($psi) }
  finally { if ($prev) { try { [Console]::InputEncoding = $prev } catch { } } }
  try {
    $bytes = [Text.Encoding]::ASCII.GetBytes($text + "`n")
    try {
      $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
      $p.StandardInput.Close()
    } catch [IO.IOException] {
      # ssh exited before draining stdin (e.g. auth/host failure); exit code reports why
    }
    $p.WaitForExit()
    return $p.ExitCode
  } finally {
    $p.Dispose()
  }
}

function Lock-KeyFile([string]$path) {
  if ($IsLinux -or $IsMacOS) {
    $ErrorActionPreference = 'Continue'
    & chmod 600 -- $path 2>$null
    if ($LASTEXITCODE -ne 0) { Die "could not lock permissions on ${path}" }
    return
  }
  # Restrict to the current user's SID only (works on local, AD domain, and
  # Entra ID accounts, and removes both inherited and pre-existing explicit ACEs).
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

# Blob (second field) of the public half of a private key file; '' when
# ssh-keygen cannot read it. Runs with 'Continue': see Test-SandboxSsh.
function Get-KeyBlob([string]$path) {
  $ErrorActionPreference = 'Continue'
  $pub = @(ssh-keygen -y -f $path 2>$null)
  if ($LASTEXITCODE -ne 0 -or $pub.Count -eq 0) { return '' }
  $f = @("$($pub[0])".Trim() -split '\s+')
  if ($f.Count -lt 2) { return '' }
  return $f[1]
}

# One host call (sshinfo) returns the sandbox's IP, the SSH host key the
# host read from inside the container, and the public half of the sandbox
# key (plus optional user and keyscope). Returns them as a hashtable; with
# -Soft, a failed call returns $null instead of stopping the script.
function Get-SandboxInfo($s, [string]$agent, [switch]$Soft) {
  $a = PveArgs $s
  $lines = & ssh @a "sshinfo $agent"
  if ($LASTEXITCODE -ne 0) {
    if ($Soft) { return $null }
    Die ("could not get the $agent sandbox's address and host key from $($s.PVE_HOST) (output above).`n" +
      "  Not running? .\ai-sandbox.ps1 up $agent`n" +
      "  'sshinfo' not allowed? The host's dispatcher is older than this script. On the host, git pull in`n" +
      "  your AI-sandbox clone; if $($s.PVE_DIR)/ai-sandbox-remote.sh is a copy rather than a link to the`n" +
      "  clone's, link it: ln -sfn <clone>/ai-sandbox-remote.sh $($s.PVE_DIR)/ai-sandbox-remote.sh")
  }
  $info = @{}
  foreach ($line in $lines) {
    if ("$line" -match '^(ip|hostkey|userkey|user|keyscope)=(.*)\z') { $info[$Matches[1]] = $Matches[2].Trim() }
  }
  if (-not $info['ip']) {
    if ($Soft) { return $null }
    Die "the $agent sandbox is not running (no IP); run '.\ai-sandbox.ps1 up $agent' first"
  }
  if ($info['ip'] -notmatch '^[0-9A-Fa-f:.]+\z') {
    if ($Soft) { return $null }
    Die "unexpected answer for the $agent IP: $($info['ip'])"
  }
  if ($info['hostkey'] -cnotmatch '^ssh-ed25519 [A-Za-z0-9+/]+=*\z') {
    if ($Soft) { return $null }
    Die "the host returned no valid SSH host key for the $agent sandbox"
  }
  if ($info['user'] -and $info['user'] -cnotmatch '^[a-z_][a-z0-9_-]{0,31}\z') {
    if ($Soft) { return $null }
    Die "the host returned an invalid SSH user for the $agent sandbox: $($info['user'])"
  }
  if ($info['keyscope'] -and $info['keyscope'] -cnotmatch '^(shared|per-agent)\z') {
    if ($Soft) { return $null }
    Die "the host returned an invalid SSH key scope for the $agent sandbox: $($info['keyscope'])"
  }
  return $info
}

# $true when ~\.ssh\config has a managed block for this agent (either script's).
function Test-SandboxEntry([string]$agent) {
  if (-not (Test-Path $SshConfig)) { return $false }
  return ([IO.File]::ReadAllText($SshConfig) -match ('# BEGIN ' + [regex]::Escape("ai-sandbox-$agent") + ' \(managed by'))
}

# Point Host ai-sandbox-<agent> at the TOP of ~\.ssh\config (OpenSSH uses
# first-match-wins, so an earlier Host * cannot override host-key pinning),
# pinned to the host key the Proxmox host read from the container (in a
# known_hosts file for this alias alone). Returns the alias; with -Soft,
# $null when the host call fails, leaving the entry as it was.
function Update-SandboxEntry($s, [string]$agent, [switch]$Soft) {
  $alias = "ai-sandbox-$agent"
  $info = Get-SandboxInfo $s $agent -Soft:$Soft
  if ($null -eq $info) { return $null }
  $ip = $info['ip']
  $sshUser = if ($info['user']) { $info['user'] } else { 'root' }
  $keyName = if ($info['keyscope'] -ceq 'per-agent') { "ai-sandbox-$agent" } else { 'ai-sandbox' }
  $keyPath = Join-Path $SshDir $keyName
  New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
  $fetch = -not (Test-Path $keyPath)
  if (-not $fetch -and $info['userkey'] -and ((Get-KeyBlob $keyPath) -cne ($info['userkey'] -split ' ')[1])) {
    Note "the sandbox key at $keyPath does not match the host's any more; fetching the current one"
    $fetch = $true
  }
  if ($fetch) {
    $keyLines = Get-PveOutput $s "key $agent" -Soft:$Soft
    if ($null -eq $keyLines) { return $null }
    $key = $keyLines -join "`n"
    if ($key -notmatch 'PRIVATE KEY') {
      if ($Soft) { return $null }
      Die "the host did not return a private key"
    }
    # Written whole to a locked file beside it, then moved into place: an
    # interrupted write never leaves half a key where ssh looks for one.
    $tmpKey = Join-Path $SshDir (".ai-sandbox-key." + [Guid]::NewGuid().ToString('N'))
    try {
      [IO.File]::WriteAllText($tmpKey, '')
      Lock-KeyFile $tmpKey
      [IO.File]::WriteAllText($tmpKey, $key + "`n", $Utf8NoBom)
      Move-Item -Force -LiteralPath $tmpKey -Destination $keyPath
    } finally {
      if (Test-Path -LiteralPath $tmpKey) { Remove-Item -Force -LiteralPath $tmpKey -ErrorAction SilentlyContinue }
    }
    Note "sandbox key saved at $keyPath (rebuilds reuse it)"
  }
  $knownHosts = Join-Path $SshDir "$alias.known_hosts"
  [IO.File]::WriteAllText($knownHosts, "$alias $($info['hostkey'])`n", $Utf8NoBom)
  $begin = "# BEGIN $alias (managed by ai-sandbox.ps1; do not edit between markers)"
  $end = "# END $alias"
  $block = @"
$begin
Host $alias
    HostName $ip
    User $sshUser
    IdentityFile ~/.ssh/$keyName
    IdentitiesOnly yes
    # host key pinned: the one the Proxmox host read from the container on the
    # last connect, ssh or up; a rebuild's new key is pinned the same way
    HostKeyAlias $alias
    UserKnownHostsFile ~/.ssh/$alias.known_hosts
    StrictHostKeyChecking yes
$end
"@
  $conf = ''
  if (Test-Path $SshConfig) { $conf = [IO.File]::ReadAllText($SshConfig) }
  if ($null -eq $conf) { $conf = '' }
  # drop any managed block for this alias (either script's), and a legacy
  # unmarked 'Host <alias>' block from the manual export flow
  $conf = [regex]::Replace($conf, '(?s)# BEGIN ' + [regex]::Escape($alias) + ' \(managed by [^)]*\).*?# END ' + [regex]::Escape($alias) + '\r?\n?', '')
  $conf = [regex]::Replace($conf, '(?ims)^Host[ \t]+' + [regex]::Escape($alias) + '[ \t]*\r?\n.*?(?=^(?:Host|Match)[ \t]|\z)', '')
  if ([string]::IsNullOrWhiteSpace($conf)) {
    $conf = $block + "`r`n"
  } else {
    $conf = $block + "`r`n`r`n" + $conf.TrimStart("`r", "`n")
  }
  # UTF-8 without a BOM, so entries outside the managed block keep every character
  [IO.File]::WriteAllText($SshConfig, $conf, $Utf8NoBom)
  Note "ssh config: Host $alias -> $ip (host key pinned)"
  return $alias
}

function Wait-SandboxSsh([string]$alias, [string]$agent) {
  foreach ($i in 1..15) {
    if (Test-SandboxSsh $alias) { return }
    Start-Sleep -Seconds 2
  }
  Die "ssh $alias does not answer; check '.\ai-sandbox.ps1 status $agent'"
}

# rc 0 from "ssh <alias> true". Under $ErrorActionPreference = 'Stop',
# Windows PowerShell turns a redirected stderr line from a native command
# (even ssh's "Permanently added ... to known hosts") into a terminating
# error, so this probe runs with 'Continue' and ssh logs errors only.
function Test-SandboxSsh([string]$alias) {
  $ErrorActionPreference = 'Continue'
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR -- $alias true 2>$null | Out-Null
  return ($LASTEXITCODE -eq 0)
}

function Get-ManagedUser([string]$alias) {
  if (-not (Test-Path $SshConfig)) { return 'root' }
  $m = [regex]::Match([IO.File]::ReadAllText($SshConfig), '(?s)# BEGIN ' + [regex]::Escape($alias) + ' \(managed by [^)]*\)(.*?)# END ' + [regex]::Escape($alias))
  if ($m.Success -and ($m.Groups[1].Value -match '(?im)^\s*User\s+(\S+)\s*$')) {
    return $Matches[1]
  }
  return 'root'
}

function Open-Code($s, [string]$agent, [string]$folder) {
  if (-not (Get-Command code -ErrorAction SilentlyContinue)) {
    Die "'code' CLI not found; in VS Code: Command Palette > 'Shell Command: Install code command in PATH'"
  }
  $alias = Update-SandboxEntry $s $agent
  Wait-SandboxSsh $alias $agent
  if (-not $folder) {
    $u = Get-ManagedUser $alias
    $folder = if ($u -cne 'root') { "/home/$u" } else { '/root' }
  }
  if (-not $folder.StartsWith('/')) { $folder = '/' + $folder }
  $encoded = ($folder -replace '%', '%25' -replace ' ', '%20' -replace '\?', '%3F' -replace '#', '%23')
  Note "opening VS Code in ssh-remote+$alias$folder ..."
  code --folder-uri "vscode-remote://ssh-remote+$alias$encoded"
}

# Base64 of a text file with LF line endings: a Windows checkout may have
# CRLF, and base64 survives PowerShell's pipe encoding byte for byte.
function ConvertTo-LfBase64([string]$path) {
  $text = ([IO.File]::ReadAllText((Resolve-Path $path))) -replace "`r`n", "`n"
  return [Convert]::ToBase64String($Utf8NoBom.GetBytes($text))
}

# ----------------------------------------------------------------------------
$s = Read-Settings
switch ($Command) {
  'init' {
    if (-not $s.PVE_HOST) { Die "usage: .\ai-sandbox.ps1 init -PveHost root@<proxmox address>" }
    Assert-PveHost $s.PVE_HOST
    if (-not (Test-CleanAbsPath $s.PVE_DIR)) { Die "PVE_DIR must be a clean absolute path like /root" }
    if ($PveScript -and -not (Test-CleanAbsPath $PveScript)) { Die "-PveScript must be a clean absolute path on the host, like /root/AI-sandbox/ai-sandbox.sh" }
    foreach ($tool in 'ssh', 'ssh-keygen') {
      if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Die "$tool not found; Settings > Apps > Optional Features > OpenSSH Client" }
    }
    $remote = Join-Path $PSScriptRoot 'ai-sandbox-remote.sh'
    $main = Join-Path $PSScriptRoot 'ai-sandbox.sh'
    if (-not (Test-Path $remote) -or -not (Test-Path $main)) { Die "run this from a checkout of the repo (ai-sandbox-remote.sh and ai-sandbox.sh beside it)" }
    New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
    if (-not (Test-Path $s.PVE_KEY)) {
      Note "creating the desktop key $($s.PVE_KEY) (a passphrase is recommended)"
      ssh-keygen -t ed25519 -f $s.PVE_KEY -C 'ai-sandbox-remote'
      if ($LASTEXITCODE -ne 0) { Die "ssh-keygen failed" }
    }
    $pubRaw = if (Test-Path "$($s.PVE_KEY).pub") {
      ([IO.File]::ReadAllLines("$($s.PVE_KEY).pub", $Utf8NoBom) | Select-Object -First 1)
    } else {
      $b = Get-KeyBlob $s.PVE_KEY
      if ($b) { "ssh-ed25519 $b ai-sandbox-remote" } else { '' }
    }
    $pubFields = @("$pubRaw".Trim() -split '\s+')
    $pub = if ($pubFields.Count -ge 2) { "$($pubFields[0]) $($pubFields[1]) ai-sandbox-remote" } else { '' }
    if ($pub -cnotmatch '^[a-z0-9@.-]+ [A-Za-z0-9+/]+=* ai-sandbox-remote\z') {
      Die "unexpected public key format in $($s.PVE_KEY).pub"
    }
    # One login does it all: a script on stdin carries both files (base64)
    # and the public key. It pins the key before replacing any existing
    # dispatcher copy/symlink, then points it at the ai-sandbox.sh the host
    # already runs.
    $d = $s.PVE_DIR
    $nl = "`n"
    $setup = @(
      'set -euo pipefail',
      "d='$d'",
      't="$(mktemp -d)"; trap ''rm -rf "$t"'' EXIT',
      'install -d -m 755 "$d"',
      'base64 -d > "$t/remote" <<''B64''', (ConvertTo-LfBase64 $remote), 'B64',
      'base64 -d > "$t/main" <<''B64''', (ConvertTo-LfBase64 $main), 'B64',
      'chmod 755 "$t/remote"',
      "printf '%s\n' '$pub' | `"`$t/remote`" install-key",
      'install -m 755 "$t/remote" "$d/ai-sandbox-remote.sh"',
      "`"`$d/ai-sandbox-remote.sh`" install-script `"`$t/main`" '$PveScript'",
      '# end'
    ) -join $nl
    Note "setting up $($s.PVE_HOST) with your normal login (this once only)"
    # This login needs a shell. If the desktop key (already pinned to the
    # dispatcher by an earlier init) is in ssh-agent, ssh would offer it
    # first, so then use only your identity files or a password.
    $loginArgs = @('-o', 'ConnectTimeout=10', '--', $s.PVE_HOST, 'bash -s')
    if (Test-KeyInAgent $s) {
      Note "the desktop key is in ssh-agent; logging in with your identity files or password instead"
      $loginArgs = @('-o', 'IdentitiesOnly=yes') + $loginArgs
    }
    $rc = Invoke-SshWithInput $loginArgs $setup
    if ($rc -ne 0) { Die "host setup failed (output above)" }
    Save-Settings $s
    Note "settings saved to $CfgFile; checking the restricted key ..."
    $a = PveArgs $s
    & ssh @a agents
    if ($LASTEXITCODE -ne 0) { Die "the restricted key does not work yet (output above)" }
    Note "ready. Next: .\ai-sandbox.ps1 secret <agent>, then .\ai-sandbox.ps1 up <agent> -Code"
  }
  'agents' {
    Assert-Ready $s
    $a = PveArgs $s
    & ssh @a agents
    exit $LASTEXITCODE
  }
  'status' {
    Assert-Ready $s
    $verb = 'status'
    if ($Target) { Assert-Agent $Target; $verb = "status $Target" }
    $a = PveArgs $s
    & ssh @a $verb
    exit $LASTEXITCODE
  }
  { $_ -in 'up', 'down', 'reset' } {
    Assert-Ready $s; Assert-Agent $Target
    $a = PveArgs $s -Tty
    & ssh @a "$Command $Target"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    if ($Command -ne 'down') {
      if ($Code) { Open-Code $s $Target $Folder }
      elseif (Test-SandboxEntry $Target) {
        # the rebuild minted a new host key: pin it now, so an open VS Code
        # window or a plain 'ssh ai-sandbox-<agent>' reconnects
        if ($null -eq (Update-SandboxEntry $s $Target -Soft)) {
          Note "could not pin the rebuilt sandbox's new SSH host key; run '.\ai-sandbox.ps1 connect $Target' before reopening VS Code"
        }
      }
    }
  }
  'secret' {
    Assert-Ready $s; Assert-Agent $Target
    $var = $Name
    if (-not $var) { $var = Get-AgentSecretVar $s $Target }
    if (-not $var) { Die "no default secret name for '$Target'; pass -Name VAR_NAME" }
    if ($var -cnotmatch '^[A-Z][A-Z0-9_]{0,63}\z') { Die "invalid -Name '$var'" }
    $prompt = $var
    if ($Target -eq 'claude' -and -not $Name) { $prompt = 'ANTHROPIC_API_KEY or subscription token' }
    if ($FromClipboard) {
      $plain = Get-Clipboard -Raw
    } else {
      Note "paste the key and press Enter; nothing is shown. In the classic PowerShell window, paste with a right-click (Ctrl+V may not paste into a hidden prompt)."
      $sec = Read-Host -AsSecureString "$prompt for $Target"
      $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
      try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
      finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
    }
    if ($plain) { $plain = $plain.Trim() }
    if (-not $plain) { Die "nothing entered; nothing changed" }
    # the host's rule, checked here too so a failed paste gets a useful message
    if ($plain -cnotmatch '^[A-Za-z0-9_.+/=-]+\z' -or $plain.Length -lt 8) {
      $n = $plain.Length
      $plain = $null
      Die ("that is not a key ($n character(s), or characters a key never contains); nothing changed.`n" +
        "  The paste probably did not go through. Paste with a right-click, or copy the key and run:`n" +
        "  .\ai-sandbox.ps1 secret $Target -FromClipboard")
    }
    # a Claude subscription token (claude setup-token) is not an API key
    if ($Target -eq 'claude' -and -not $Name -and $plain.StartsWith('sk-ant-oat')) {
      $var = 'CLAUDE_CODE_OAUTH_TOKEN'
      Note "that is a subscription token: setting CLAUDE_CODE_OAUTH_TOKEN (and dropping ANTHROPIC_API_KEY)"
    }
    # stdin, never argv: the value stays out of process lists and logs
    $a = PveArgs $s
    $rc = Invoke-SshWithInput ($a + @("secret $Target $var")) $plain
    $plain = $null
    exit $rc
  }
  'profile' {
    Assert-Ready $s
    if (-not $Target -or -not (Test-Path $Target) -or ([IO.Path]::GetExtension($Target) -cne '.sh')) {
      Die "usage: .\ai-sandbox.ps1 profile <path\to\agent.sh>"
    }
    $agent = [IO.Path]::GetFileNameWithoutExtension($Target)
    Assert-Agent $agent
    $a = PveArgs $s
    exit (Invoke-SshWithInput ($a + @("profile $agent")) (ConvertTo-LfBase64 $Target))
  }
  'connect' {
    Assert-Ready $s; Assert-Agent $Target
    Open-Code $s $Target $Folder
  }
  'ssh' {
    Assert-Ready $s; Assert-Agent $Target
    $alias = Update-SandboxEntry $s $Target
    Wait-SandboxSsh $alias $Target
    if ($SshCmd.Count -gt 0) {
      & ssh -- $alias @SshCmd
    } else {
      & ssh -- $alias
    }
    exit $LASTEXITCODE
  }
  default {
    foreach ($line in Get-Content $PSCommandPath) {
      if ($line -notmatch '^#') { break }
      $line -replace '^# ?', ''
    }
    if ($Command -ne 'help') { exit 1 }
  }
}
