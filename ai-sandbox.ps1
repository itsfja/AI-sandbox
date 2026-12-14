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

[CmdletBinding()]
param(
  [Parameter(Position = 0)][string]$Command = 'help',
  [Parameter(Position = 1)][string]$Target = '',
  [Parameter(Position = 2)][string]$Folder = '/root',
  [string]$PveHost = '',
  [string]$PveScript = '',
  [string]$Name = '',
  [switch]$Code,
  [switch]$FromClipboard,
  [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

$ErrorActionPreference = 'Stop'
$CfgDir  = Join-Path $env:USERPROFILE '.ai-sandbox'
$CfgFile = Join-Path $CfgDir 'desktop.env'
$SshDir  = Join-Path $env:USERPROFILE '.ssh'
$SandboxKey = Join-Path $SshDir 'ai-sandbox'
$SshConfig  = Join-Path $SshDir 'config'

# Fallback secret variable names only when talking to an older host copy
# that predates `agents --meta` (new hosts report PROFILE_SECRET_VAR directly).
$LegacySecretNames = @{
  mistral      = 'MISTRAL_API_KEY'
  claude       = 'ANTHROPIC_API_KEY'
  gemini       = 'GEMINI_API_KEY'
  deepseek     = 'DEEPSEEK_API_KEY'
  vibedeepseek = 'DEEPSEEK_API_KEY'
}

function Die([string]$msg) { Write-Host "ai-sandbox: $msg" -ForegroundColor Red; exit 1 }
function Note([string]$msg) { Write-Host "ai-sandbox: $msg" }

function Read-Settings {
  # -PveHost > desktop.env (what init saved) > $env:PVE_HOST (shared with
  # vscode-connect.ps1) > nothing
  $s = @{ PVE_HOST = ''; PVE_KEY = (Join-Path $SshDir 'ai-sandbox-pve'); PVE_DIR = '/root' }
  if ($env:PVE_HOST) { $s.PVE_HOST = $env:PVE_HOST }
  if (Test-Path $CfgFile) {
    foreach ($line in Get-Content $CfgFile) {
      if ($line -match '^\s*([A-Z_]+)\s*=\s*(.*?)\s*$') { $s[$Matches[1]] = $Matches[2] }
    }
  }
  if ($PveHost) { $s.PVE_HOST = $PveHost }
  return $s
}

function Save-Settings($s) {
  New-Item -ItemType Directory -Force -Path $CfgDir | Out-Null
  $text = "PVE_HOST=$($s.PVE_HOST)`r`nPVE_KEY=$($s.PVE_KEY)`r`nPVE_DIR=$($s.PVE_DIR)`r`n"
  Set-Content -Path $CfgFile -Value $text -Encoding Ascii -NoNewline
}

function Assert-Agent([string]$a) {
  if ($a -cnotmatch '^[a-z][a-z0-9]{0,15}$') { Die "give an agent name, e.g. '.\ai-sandbox.ps1 $Command deepseek' ('.\ai-sandbox.ps1 agents' lists them)" }
}

function Assert-PveHost([string]$h) {
  if ($h -notmatch '^[A-Za-z0-9._][A-Za-z0-9._-]*@[A-Za-z0-9.:_-]+$') { Die "PVE_HOST must look like root@192.168.3.188" }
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

# The desktop key is pinned to the dispatcher on the host. ssh offers
# ssh-agent's keys before its default identity files, so with this key in
# the agent a plain `ssh root@<host>` (or vscode-connect.ps1, or init) can
# log in with it and land in the dispatcher instead of a shell. This script
# always names the key itself (-i, IdentitiesOnly), so it never needs the
# agent: $true when it is there (callers warn, or avoid the agent).
function Test-KeyInAgent($s) {
  $pubFile = "$($s.PVE_KEY).pub"
  if (-not (Test-Path $pubFile)) { return $false }
  $blob = ((Get-Content $pubFile | Select-Object -First 1) -split ' ')[1]
  if (-not $blob) { return $false }
  $ErrorActionPreference = 'Continue'
  $loaded = ssh-add -L 2>$null
  return [bool]($LASTEXITCODE -eq 0 -and ($loaded | Where-Object { $_ -like "* $blob*" }))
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
function Get-PveOutput($s, [string]$verb) {
  $a = PveArgs $s
  $out = & ssh @a $verb
  if ($LASTEXITCODE -ne 0) { Die "'$verb' failed on $($s.PVE_HOST) (exit $LASTEXITCODE)" }
  return $out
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
  $psi.Arguments = ($sshArgs | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }) -join ' '
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $prev = $null
  try { $prev = [Console]::InputEncoding; [Console]::InputEncoding = [Text.Encoding]::ASCII } catch { $prev = $null }
  try { $p = [Diagnostics.Process]::Start($psi) }
  finally { if ($prev) { try { [Console]::InputEncoding = $prev } catch { } } }
  $bytes = [Text.Encoding]::ASCII.GetBytes($text + "`n")
  $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
  $p.StandardInput.Close()
  $p.WaitForExit()
  return $p.ExitCode
}

function Lock-KeyFile([string]$path) {
  # private key readable by this user only (Windows OpenSSH checks ACLs)
  $out = icacls $path /inheritance:r /grant:r "$($env:USERNAME):F" 2>&1
  if ($LASTEXITCODE -ne 0) { Die "could not lock permissions on ${path}: $out" }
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
# key. Returns them as a hashtable (ip, hostkey, userkey); with -Soft, a
# failed call returns $null instead of stopping the script.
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
    if ("$line" -match '^(ip|hostkey|userkey)=(.*)$') { $info[$Matches[1]] = $Matches[2].Trim() }
  }
  if (-not $info['ip']) { Die "the $agent sandbox is not running (no IP); run '.\ai-sandbox.ps1 up $agent' first" }
  if ($info['ip'] -notmatch '^[0-9A-Fa-f:.]+$') { Die "unexpected answer for the $agent IP: $($info['ip'])" }
  if ($info['hostkey'] -cnotmatch '^ssh-ed25519 [A-Za-z0-9+/]+=*$') { Die "the host returned no valid SSH host key for the $agent sandbox" }
  return $info
}

# $true when ~\.ssh\config has a managed block for this agent (either script's).
function Test-SandboxEntry([string]$agent) {
  if (-not (Test-Path $SshConfig)) { return $false }
  return ([IO.File]::ReadAllText($SshConfig) -match ('# BEGIN ' + [regex]::Escape("ai-sandbox-$agent") + ' \(managed by'))
}

# Point Host ai-sandbox-<agent> in ~\.ssh\config at the sandbox's current
# IP, pinned to the host key the Proxmox host read from the container (in
# a known_hosts file for this alias alone), so ssh and VS Code refuse
# anything else that answers at that address. Every rebuild mints a new
# host key, so this runs on every connect and ssh, and after up/reset.
# Fetches the sandbox key when it is missing or no longer matches the
# host's. Rewrites only its own marked block (the same block
# vscode-connect.ps1 manages). Returns the alias; with -Soft, $null when
# the host call fails, leaving the entry as it was.
function Update-SandboxEntry($s, [string]$agent, [switch]$Soft) {
  $alias = "ai-sandbox-$agent"
  $info = Get-SandboxInfo $s $agent -Soft:$Soft
  if ($null -eq $info) { return $null }
  $ip = $info['ip']
  New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
  $fetch = -not (Test-Path $SandboxKey)
  if (-not $fetch -and $info['userkey'] -and ((Get-KeyBlob $SandboxKey) -cne ($info['userkey'] -split ' ')[1])) {
    Note "the sandbox key at $SandboxKey does not match the host's any more; fetching the current one"
    $fetch = $true
  }
  if ($fetch) {
    $key = (Get-PveOutput $s "key $agent") -join "`n"
    if ($key -notmatch 'PRIVATE KEY') { Die "the host did not return a private key" }
    if (-not (Test-Path $SandboxKey)) { [IO.File]::WriteAllText($SandboxKey, '') }
    Lock-KeyFile $SandboxKey
    [IO.File]::WriteAllText($SandboxKey, $key + "`n")
    Note "sandbox key saved at $SandboxKey (rebuilds reuse it)"
  }
  $knownHosts = Join-Path $SshDir "$alias.known_hosts"
  [IO.File]::WriteAllText($knownHosts, "$alias $($info['hostkey'])`n", (New-Object Text.UTF8Encoding $false))
  $begin = "# BEGIN $alias (managed by ai-sandbox.ps1; do not edit between markers)"
  $end = "# END $alias"
  $block = @"
$begin
Host $alias
    HostName $ip
    User root
    IdentityFile ~/.ssh/ai-sandbox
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
  $conf = [regex]::Replace($conf, '(?ms)^Host ' + [regex]::Escape($alias) + '[ \t]*\r?\n.*?(?=^(?:Host|Match)[ \t]|\z)', '')
  if ([string]::IsNullOrWhiteSpace($conf)) { $conf = $block } else { $conf = $conf.TrimEnd("`r", "`n") + "`r`n" + $block }
  # UTF-8 without a BOM, so entries outside the managed block keep every character
  [IO.File]::WriteAllText($SshConfig, $conf, (New-Object Text.UTF8Encoding $false))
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
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR $alias true 2>$null | Out-Null
  return ($LASTEXITCODE -eq 0)
}

function Open-Code($s, [string]$agent, [string]$folder) {
  if (-not (Get-Command code -ErrorAction SilentlyContinue)) {
    Die "'code' CLI not found; in VS Code: Command Palette > 'Shell Command: Install code command in PATH'"
  }
  $alias = Update-SandboxEntry $s $agent
  Wait-SandboxSsh $alias $agent
  if (-not $folder.StartsWith('/')) { $folder = '/' + $folder }
  Note "opening VS Code in ssh-remote+$alias$folder ..."
  code --folder-uri "vscode-remote://ssh-remote+$alias$folder"
}

# Base64 of a text file with LF line endings: a Windows checkout may have
# CRLF, and base64 survives PowerShell's pipe encoding byte for byte.
function ConvertTo-LfBase64([string]$path) {
  $text = ([IO.File]::ReadAllText((Resolve-Path $path))) -replace "`r`n", "`n"
  return [Convert]::ToBase64String((New-Object Text.UTF8Encoding $false).GetBytes($text))
}

# ----------------------------------------------------------------------------
$s = Read-Settings
switch ($Command) {
  'init' {
    if (-not $s.PVE_HOST) { Die "usage: .\ai-sandbox.ps1 init -PveHost root@<proxmox address>" }
    Assert-PveHost $s.PVE_HOST
    if ($s.PVE_DIR -notmatch '^/[A-Za-z0-9._/-]*$') { Die "PVE_DIR must be an absolute path like /root" }
    if ($PveScript -and $PveScript -notmatch '^/[A-Za-z0-9._/-]+$') { Die "-PveScript must be an absolute path on the host, like /root/AI-sandbox/ai-sandbox.sh" }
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
    $pub = (Get-Content "$($s.PVE_KEY).pub" | Select-Object -First 1)
    if ($pub -notmatch '^[a-z0-9@.-]+ [A-Za-z0-9+/]+=* ?[A-Za-z0-9@._-]*$') { Die "unexpected public key format in $($s.PVE_KEY).pub" }
    # One login does it all: a script on stdin carries both files (base64)
    # and the public key. It installs the dispatcher and pins the key to it
    # (the forced command names $d/ai-sandbox-remote.sh), then points it at
    # the ai-sandbox.sh the host already runs (-PveScript, an existing copy,
    # the GUI hooks' script or a git clone; a fresh copy only when there is
    # none). With a git clone, the dispatcher then becomes a link to the
    # clone's own, so git pull there updates both.
    $d = $s.PVE_DIR
    $nl = "`n"
    $setup = @(
      'set -euo pipefail',
      "d='$d'",
      't="$(mktemp -d)"; trap ''rm -rf "$t"'' EXIT',
      'base64 -d > "$t/remote" <<''B64''', (ConvertTo-LfBase64 $remote), 'B64',
      'base64 -d > "$t/main" <<''B64''', (ConvertTo-LfBase64 $main), 'B64',
      'install -m 755 "$t/remote" "$d/ai-sandbox-remote.sh"',
      "printf '%s\n' '$pub' | `"`$d/ai-sandbox-remote.sh`" install-key",
      "`"`$d/ai-sandbox-remote.sh`" install-script `"`$t/main`" '$PveScript'",
      '# end'
    ) -join $nl
    Note "setting up $($s.PVE_HOST) with your normal login (this once only)"
    # This login needs a shell. If the desktop key (already pinned to the
    # dispatcher by an earlier init) is in ssh-agent, ssh would offer it
    # first, so then use only your identity files or a password.
    $loginArgs = @('--', $s.PVE_HOST, 'bash -s')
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
    if (-not $var) {
      $a = PveArgs $s
      $meta = @(& ssh @a 'agents --meta' 2>$null)
      if ($LASTEXITCODE -eq 0) {
        foreach ($line in $meta) {
          $cols = "$line" -split "`t"
          if ($cols.Count -ge 4 -and $cols[0] -ceq $Target -and $cols[3] -and $cols[3] -ne '-') {
            $var = $cols[3]
            break
          }
        }
      } else {
        $var = $LegacySecretNames[$Target]
      }
    }
    if (-not $var) { Die "no default secret name for '$Target'; pass -Name VAR_NAME" }
    if ($var -cnotmatch '^[A-Z][A-Z0-9_]{0,63}$') { Die "invalid -Name '$var'" }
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
    if ($plain -cnotmatch '^[A-Za-z0-9_.+/=-]+$' -or $plain.Length -lt 8) {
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
    if (-not $Target -or -not (Test-Path $Target)) { Die "usage: .\ai-sandbox.ps1 profile <path\to\agent.sh>" }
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
    $remoteCmd = @()
    if ($PSBoundParameters.ContainsKey('Folder')) { $remoteCmd += $Folder }
    if ($Rest.Count -gt 0) { $remoteCmd += $Rest }
    if ($remoteCmd.Count -gt 0) {
      & ssh -- $alias @remoteCmd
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
