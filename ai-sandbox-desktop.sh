#!/usr/bin/env bash
# ai-sandbox-desktop.sh: drive ai-sandbox.sh on the Proxmox host from a
# Linux or macOS desktop. Companion to ai-sandbox.sh and ai-sandbox-remote.sh
# (https://github.com/itsfja/AI-sandbox), with feature parity to ai-sandbox.ps1.
#
# The desktop never gets a root shell on the host: `init` installs a
# dedicated key that the host pins to ai-sandbox-remote.sh, which only
# accepts the verbs below (README: "Driving it from your desktop").
#
# Usage (Linux/macOS):
#   ./ai-sandbox-desktop.sh init --pve-host root@192.168.3.188   once: key + host side
#                           [--pve-script /root/AI-sandbox/ai-sandbox.sh]
#   ./ai-sandbox-desktop.sh agents [--meta]                      list agent profiles
#   ./ai-sandbox-desktop.sh status [agent]
#   ./ai-sandbox-desktop.sh up <agent> [--code] [folder]         build; --code opens VS Code
#   ./ai-sandbox-desktop.sh down <agent>
#   ./ai-sandbox-desktop.sh reset <agent> [--code] [folder]
#   ./ai-sandbox-desktop.sh secret <agent> [--name VAR]          set the agent's key (hidden
#                           [--from-clipboard | --stdin]         prompt, clipboard, or stdin)
#   ./ai-sandbox-desktop.sh profile <file.sh>                    upload a drop-in profile
#                                                                (host must allow REMOTE_PROFILES=on)
#   ./ai-sandbox-desktop.sh connect <agent> [folder]             VS Code into the sandbox
#   ./ai-sandbox-desktop.sh ssh <agent> [cmd...]                 terminal (or command) in sandbox
#
# connect and ssh (and up/reset, once you have connected before) pin the
# sandbox's SSH host key, as the host reads it from inside the container,
# in ~/.ssh/ai-sandbox-<agent>.known_hosts: ssh and VS Code then refuse
# anything else that answers at the sandbox's address.
#
# Settings: ~/.ai-sandbox/desktop.env (written by init), plain KEY=value lines.
# PVE_HOST precedence: --pve-host, then desktop.env, then $PVE_HOST.
#   PVE_HOST   root@<proxmox address>
#   PVE_KEY    desktop key pinned to ai-sandbox-remote.sh (default ~/.ssh/ai-sandbox-pve)
#   PVE_DIR    where ai-sandbox.sh lives on the host (default /root)

set -euo pipefail

resolve_self() {
  local p="$1" d
  while [ -L "$p" ]; do
    d="$(cd -P "$(dirname "$p")" && pwd)"
    p="$(readlink "$p")"
    case "$p" in /*) ;; *) p="$d/$p" ;; esac
  done
  cd -P "$(dirname "$p")" && pwd
}

SCRIPT_DIR="$(resolve_self "$0")"
CFG_DIR="${HOME}/.ai-sandbox"
CFG_FILE="${CFG_DIR}/desktop.env"
SSH_DIR="${HOME}/.ssh"
SSH_CONFIG="${SSH_DIR}/config"

die()  { echo "ai-sandbox: $*" >&2; exit 1; }
note() { echo "ai-sandbox: $*"; }

usage() {
  awk 'NR == 1 {next} /^set -/ {exit} /^#/ {sub(/^# ?/, ""); print}' "$0"
}

valid_agent() {
  [[ "${1:-}" =~ ^[a-z][a-z0-9]{0,15}$ ]] && [ "$1" != golden ]
}

assert_agent() {
  valid_agent "${1:-}" \
    || die "give an agent name, e.g. './ai-sandbox-desktop.sh ${CMD:-up} deepseek' ('./ai-sandbox-desktop.sh agents' lists them)"
}

assert_pve_host() {
  [[ "${1:-}" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*@[A-Za-z0-9.:_-]+$ ]] \
    || die "PVE_HOST must look like root@192.168.3.188"
}

valid_abs_path() {
  [[ "${1:-}" =~ ^/[A-Za-z0-9._/-]+$ ]] && [[ "/$1/" != */../* ]]
}

# Settings: --pve-host > desktop.env > $PVE_HOST > defaults. Never sourced.
PVE_HOST_CLI=""
PVE_SCRIPT_CLI=""
CFG_PVE_HOST=""
CFG_PVE_KEY=""
CFG_PVE_DIR=""

read_settings() {
  local line k v
  CFG_PVE_HOST="${PVE_HOST:-}"
  CFG_PVE_KEY="${SSH_DIR}/ai-sandbox-pve"
  CFG_PVE_DIR="/root"
  if [ -f "$CFG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      [[ "$line" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
      k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
      # Trim trailing whitespace (POSIX ERE has no non-greedy quantifier)
      v="${v%"${v##*[![:space:]]}"}"
      case "$k" in
        PVE_HOST) CFG_PVE_HOST="$v" ;;
        PVE_KEY)  CFG_PVE_KEY="$v" ;;
        PVE_DIR)  CFG_PVE_DIR="$v" ;;
      esac
    done < "$CFG_FILE"
  fi
  [ -z "$PVE_HOST_CLI" ] || CFG_PVE_HOST="$PVE_HOST_CLI"
}

save_settings() {
  install -d -m 700 "$CFG_DIR"
  local tmp
  tmp="$(umask 077 && mktemp "${CFG_DIR}/.desktop.XXXXXX")"
  printf 'PVE_HOST=%s\nPVE_KEY=%s\nPVE_DIR=%s\n' "$CFG_PVE_HOST" "$CFG_PVE_KEY" "$CFG_PVE_DIR" > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$CFG_FILE"
}

key_blob_of_file() {   # $1 = private or public key file
  local line=""
  if [[ "$1" == *.pub ]]; then
    [ -f "$1" ] || return 0
    IFS= read -r line < "$1" || true
  else
    [ -f "$1" ] || return 0
    line="$(ssh-keygen -y -f "$1" 2>/dev/null | head -n 1)" || true
  fi
  awk '{print $2}' <<<"$line"
}

key_in_agent() {
  local pub="${CFG_PVE_KEY}.pub" blob
  if [ -f "$pub" ]; then
    blob="$(key_blob_of_file "$pub")"
  else
    blob="$(key_blob_of_file "$CFG_PVE_KEY")"
  fi
  [ -n "$blob" ] || return 1
  command -v ssh-add >/dev/null 2>&1 || return 1
  ssh-add -L 2>/dev/null | awk '{print $2}' | grep -qxF -- "$blob"
}

assert_ready() {
  command -v ssh >/dev/null 2>&1 || die "ssh not found (install openssh-client)"
  [ -n "$CFG_PVE_HOST" ] || die "no Proxmox host set; run './ai-sandbox-desktop.sh init --pve-host root@<address>' first"
  assert_pve_host "$CFG_PVE_HOST"
  [ -f "$CFG_PVE_KEY" ] || die "desktop key $CFG_PVE_KEY not found; run './ai-sandbox-desktop.sh init' first"
  if key_in_agent; then
    echo "ai-sandbox: warning: $CFG_PVE_KEY is loaded in ssh-agent. A plain 'ssh $CFG_PVE_HOST' may then log in with it and reach only the sandbox commands, not a shell. Remove it: ssh-add -d \"$CFG_PVE_KEY\"" >&2
  fi
}

# Avoid empty array expansion under Bash 3.2 (stock macOS) with set -u.
pve_ssh() {   # [--tty] <remote-command>
  if [ "${1:-}" = "--tty" ]; then
    shift
    ssh -i "$CFG_PVE_KEY" -o IdentitiesOnly=yes -o ConnectTimeout=10 -t -- "$CFG_PVE_HOST" "$@"
  else
    ssh -i "$CFG_PVE_KEY" -o IdentitiesOnly=yes -o ConnectTimeout=10 -- "$CFG_PVE_HOST" "$@"
  fi
}

base64_lf() {   # $1 = file; single-line base64 of LF-normalized file (GNU & BSD compatible)
  tr -d '\r' < "$1" | base64 | tr -d '\r\n'
}

read_clipboard() {
  if command -v pbpaste >/dev/null 2>&1; then pbpaste
  elif command -v wl-paste >/dev/null 2>&1; then wl-paste --no-newline
  elif command -v xclip >/dev/null 2>&1; then xclip -o -selection clipboard
  elif command -v xsel >/dev/null 2>&1; then xsel --clipboard --output
  else die "no clipboard tool found (install pbpaste, wl-paste, xclip, or xsel, or use --stdin)"
  fi
}

legacy_secret_var() {
  case "$1" in
    mistral) echo MISTRAL_API_KEY ;;
    claude)  echo ANTHROPIC_API_KEY ;;
    gemini)  echo GEMINI_API_KEY ;;
    deepseek|vibedeepseek) echo DEEPSEEK_API_KEY ;;
  esac
}

lookup_secret_var() {   # $1 = agent
  local agent="$1" meta var=""
  if meta="$(pve_ssh "agents --meta" 2>/dev/null)"; then
    var="$(awk -F'\t' -v a="$agent" '$1 == a && $4 != "" && $4 != "-" { print $4; exit }' <<<"$meta")"
  else
    var="$(legacy_secret_var "$agent")"
  fi
  printf '%s' "$var"
}

has_sandbox_entry() {   # $1 = agent
  [ -f "$SSH_CONFIG" ] || return 1
  grep -qF "# BEGIN ai-sandbox-$1 (managed by" "$SSH_CONFIG"
}

uri_encode_path() {   # $1 = POSIX path; percent-encode URI-breaking characters
  local s="$1"
  s="${s//%/%25}"
  s="${s// /%20}"
  s="${s//\?/%3F}"
  s="${s//#/%23}"
  printf '%s' "$s"
}

# Pin Host ai-sandbox-<agent> at the TOP of ~/.ssh/config (OpenSSH first-match-wins,
# so an earlier Host * cannot override host-key pinning) and in
# ~/.ssh/ai-sandbox-<agent>.known_hosts. Prints the alias on stdout.
update_sandbox_entry() {   # $1 = agent, [$2 = soft]
  local agent="$1" soft="${2:-}" alias="ai-sandbox-$1" info ip hostkey userkey ssh_user keyscope
  local fetch=0 have_blob want_blob key key_name key_path known_hosts begin end tmp rest errf
  local hostkey_re='^ssh-ed25519 [A-Za-z0-9+/]+=*$'
  errf="$(umask 077 && mktemp)"
  if ! info="$(pve_ssh "sshinfo $agent" 2>"$errf")"; then
    if [ "$soft" = soft ]; then rm -f "$errf"; return 1; fi
    [ ! -s "$errf" ] || cat "$errf" >&2
    rm -f "$errf"
    die "host command 'sshinfo $agent' failed (is the $agent sandbox running?)"
  fi
  rm -f "$errf"
  ip="$(sed -n 's/^ip=//p' <<<"$info" | head -n 1)"
  hostkey="$(sed -n 's/^hostkey=//p' <<<"$info" | head -n 1)"
  userkey="$(sed -n 's/^userkey=//p' <<<"$info" | head -n 1)"
  ssh_user="$(sed -n 's/^user=//p' <<<"$info" | head -n 1)"
  keyscope="$(sed -n 's/^keyscope=//p' <<<"$info" | head -n 1)"
  if [ -z "$ip" ] || ! [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || ! [[ "$hostkey" =~ $hostkey_re ]]; then
    [ "$soft" = soft ] && return 1
    die "unexpected sshinfo for $agent (is the sandbox running?)"
  fi
  if [ -n "$ssh_user" ] && ! [[ "$ssh_user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    [ "$soft" = soft ] && return 1
    die "invalid SSH user in sshinfo for $agent: $ssh_user"
  fi
  if [ -n "$keyscope" ] && ! [[ "$keyscope" =~ ^(shared|per-agent)$ ]]; then
    [ "$soft" = soft ] && return 1
    die "invalid SSH keyscope in sshinfo for $agent: $keyscope"
  fi
  : "${ssh_user:=root}"
  if [ "$keyscope" = per-agent ]; then
    key_name="ai-sandbox-${agent}"
  else
    key_name="ai-sandbox"
  fi
  key_path="${SSH_DIR}/${key_name}"
  install -d -m 700 "$SSH_DIR"
  if [ ! -f "$key_path" ]; then
    fetch=1
  elif [ -n "$userkey" ]; then
    have_blob="$(key_blob_of_file "$key_path")"
    want_blob="$(awk '{print $2}' <<<"$userkey")"
    if [ "$have_blob" != "$want_blob" ]; then
      note "the sandbox key at $key_path does not match the host's any more; fetching the current one" >&2
      fetch=1
    fi
  fi
  if [ "$fetch" -eq 1 ]; then
    # Keep stderr separate so SSH banners/warnings never corrupt the private key file.
    errf="$(umask 077 && mktemp)"
    if ! key="$(pve_ssh "key $agent" 2>"$errf")"; then
      if [ "$soft" = soft ]; then rm -f "$errf"; return 1; fi
      [ ! -s "$errf" ] || cat "$errf" >&2
      rm -f "$errf"
      die "could not fetch the sandbox private key from the host"
    fi
    rm -f "$errf"
    grep -q 'PRIVATE KEY' <<<"$key" || { [ "$soft" = soft ] && return 1; die "the host did not return a private key"; }
    tmp="$(umask 077 && mktemp "${SSH_DIR}/.ai-sandbox-key.XXXXXX")"
    printf '%s\n' "$key" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$key_path"
    note "sandbox key saved at $key_path (rebuilds reuse it)" >&2
  fi
  known_hosts="${SSH_DIR}/${alias}.known_hosts"
  tmp="$(umask 077 && mktemp "${SSH_DIR}/.known_hosts.XXXXXX")"
  printf '%s %s\n' "$alias" "$hostkey" > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$known_hosts"

  begin="# BEGIN $alias (managed by ai-sandbox-desktop.sh; do not edit between markers)"
  end="# END $alias"
  rest="$(umask 077 && mktemp "${SSH_DIR}/.config-rest.XXXXXX")"
  if [ -f "$SSH_CONFIG" ]; then
    # Only strip a managed block if its matching # END marker exists.
    if grep -qxF -- "$end" "$SSH_CONFIG"; then
      awk -v b="# BEGIN $alias (managed by " -v e="$end" -v a="$alias" '
        index($0, b) == 1 { inb = 1; next }
        $0 == e { inb = 0; next }
        inb { next }
        inh && tolower($1) ~ /^(host|match)$/ { inh = 0 }
        tolower($1) == "host" && $2 == a && NF == 2 { inh = 1; next }
        inh { next }
        { print }
      ' "$SSH_CONFIG" > "$rest"
    else
      awk -v a="$alias" '
        inh && tolower($1) ~ /^(host|match)$/ { inh = 0 }
        tolower($1) == "host" && $2 == a && NF == 2 { inh = 1; next }
        inh { next }
        { print }
      ' "$SSH_CONFIG" > "$rest"
    fi
  fi
  tmp="$(umask 077 && mktemp "${SSH_DIR}/.config.XXXXXX")"
  {
    echo "$begin"
    echo "Host $alias"
    echo "    HostName $ip"
    echo "    User $ssh_user"
    echo "    IdentityFile ~/.ssh/${key_name}"
    echo "    IdentitiesOnly yes"
    echo "    HostKeyAlias $alias"
    echo "    UserKnownHostsFile ~/.ssh/${alias}.known_hosts"
    echo "    StrictHostKeyChecking yes"
    echo "$end"
    if [ -s "$rest" ]; then
      echo
      awk 'NF { p = 1 } p' "$rest"
    fi
  } > "$tmp"
  rm -f "$rest"
  chmod 600 "$tmp"
  mv -f "$tmp" "$SSH_CONFIG"
  printf '%s' "$alias"
}

wait_sandbox_ssh() {   # $1 = alias, $2 = agent
  local alias="$1" agent="$2"
  for _ in $(seq 1 12); do
    if ssh -o BatchMode=yes -o ConnectTimeout=5 -- "$alias" true >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  die "ssh to $alias did not come up; try './ai-sandbox-desktop.sh status $agent'"
}

managed_ssh_user() {   # $1 = alias; prints User from its managed ~/.ssh/config block (default root)
  local alias="$1" u=""
  if [ -f "$SSH_CONFIG" ]; then
    u="$(awk -v b="# BEGIN $alias (managed by " -v e="# END $alias" '
      index($0, b) == 1 { inb = 1; next }
      $0 == e { inb = 0 }
      inb && tolower($1) == "user" { print $2; exit }
    ' "$SSH_CONFIG")"
  fi
  printf '%s' "${u:-root}"
}

open_code() {   # $1 = agent, [$2 = folder]
  local agent="$1" folder="${2:-}" alias ssh_user encoded
  command -v code >/dev/null 2>&1 \
    || die "'code' CLI not found (in VS Code: Command Palette > 'Shell Command: Install code command in PATH')"
  alias="$(update_sandbox_entry "$agent")"
  wait_sandbox_ssh "$alias" "$agent"
  if [ -z "$folder" ]; then
    ssh_user="$(managed_ssh_user "$alias")"
    if [ "$ssh_user" != root ]; then folder="/home/$ssh_user"; else folder="/root"; fi
  fi
  case "$folder" in /*) ;; *) folder="/$folder" ;; esac
  encoded="$(uri_encode_path "$folder")"
  note "opening VS Code in ssh-remote+${alias}${folder} ..."
  exec code --folder-uri "vscode-remote://ssh-remote+${alias}${encoded}"
}

# --------------------------- dispatch ---------------------------------------
CMD="${1:-help}"
[ $# -gt 0 ] && shift

case "$CMD" in
  help|-h|--help)
    usage
    exit 0 ;;
  init)
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host)   [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        --pve-script) [ $# -ge 2 ] || die "--pve-script requires a value"; PVE_SCRIPT_CLI="$2"; shift 2 ;;
        *) die "unknown option for init: '$1'" ;;
      esac
    done
    read_settings
    [ -n "$CFG_PVE_HOST" ] || die "usage: ./ai-sandbox-desktop.sh init --pve-host root@<proxmox address>"
    assert_pve_host "$CFG_PVE_HOST"
    valid_abs_path "$CFG_PVE_DIR" || die "PVE_DIR must be a clean absolute path like /root"
    [ -z "$PVE_SCRIPT_CLI" ] || valid_abs_path "$PVE_SCRIPT_CLI" \
      || die "--pve-script must be a clean absolute path on the host, like /root/AI-sandbox/ai-sandbox.sh"
    for tool in ssh ssh-keygen base64; do
      command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
    done
    remote="${SCRIPT_DIR}/ai-sandbox-remote.sh"
    main="${SCRIPT_DIR}/ai-sandbox.sh"
    [ -f "$remote" ] && [ -f "$main" ] \
      || die "run this from a checkout of the repo (ai-sandbox-remote.sh and ai-sandbox.sh beside it)"
    install -d -m 700 "$SSH_DIR"
    if [ ! -f "$CFG_PVE_KEY" ]; then
      note "creating the desktop key $CFG_PVE_KEY (a passphrase is recommended)"
      ssh-keygen -t ed25519 -f "$CFG_PVE_KEY" -C "ai-sandbox-remote"
    fi
    if [ -f "${CFG_PVE_KEY}.pub" ]; then
      pub_raw="$(head -n 1 "${CFG_PVE_KEY}.pub" | tr -d '\r')"
    else
      pub_raw="$(ssh-keygen -y -f "$CFG_PVE_KEY" | head -n 1 | tr -d '\r')"
    fi
    # Normalize to "<type> <blob> ai-sandbox-remote" so comments with spaces/parens never fail.
    pub_type="$(awk '{print $1}' <<<"$pub_raw")"
    pub_blob="$(awk '{print $2}' <<<"$pub_raw")"
    pub="${pub_type} ${pub_blob} ai-sandbox-remote"
    pub_re='^[a-z0-9@.-]+ [A-Za-z0-9+/]+=* ai-sandbox-remote$'
    [[ "$pub" =~ $pub_re ]] \
      || die "unexpected public key format in ${CFG_PVE_KEY}.pub"
    note "setting up $CFG_PVE_HOST with your normal login (this once only)"
    login_args=(-o ConnectTimeout=10 -- "$CFG_PVE_HOST" "bash -s")
    if key_in_agent; then
      note "the desktop key is in ssh-agent; logging in with your identity files or password instead"
      login_args=(-o IdentitiesOnly=yes "${login_args[@]}")
    fi
    {
      echo "set -euo pipefail"
      printf "d='%s'\n" "$CFG_PVE_DIR"
      echo 't="$(mktemp -d)"; trap '\''rm -rf "$t"'\'' EXIT'
      echo 'install -d -m 755 "$d"'
      echo 'base64 -d > "$t/remote" <<'\''B64'\'''
      base64_lf "$remote"
      echo
      echo 'B64'
      echo 'base64 -d > "$t/main" <<'\''B64'\'''
      base64_lf "$main"
      echo
      echo 'B64'
      echo 'chmod 755 "$t/remote"'
      printf "printf '%%s\\n' '%s' | \"\$t/remote\" install-key\n" "$pub"
      echo 'install -m 755 "$t/remote" "$d/ai-sandbox-remote.sh"'
      printf "\"\$d/ai-sandbox-remote.sh\" install-script \"\$t/main\" '%s'\n" "$PVE_SCRIPT_CLI"
    } | ssh "${login_args[@]}" || die "host setup failed (output above)"
    save_settings
    note "settings saved to $CFG_FILE; checking the restricted key ..."
    pve_ssh agents || die "the restricted key does not work yet (output above)"
    note "ready. Next: ./ai-sandbox-desktop.sh secret <agent>, then ./ai-sandbox-desktop.sh up <agent> --code"
    ;;
  agents)
    meta_flag=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host) [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        --meta) meta_flag=" --meta"; shift ;;
        *) die "usage: ./ai-sandbox-desktop.sh agents [--meta]" ;;
      esac
    done
    read_settings; assert_ready
    exec ssh -i "$CFG_PVE_KEY" -o IdentitiesOnly=yes -o ConnectTimeout=10 -- "$CFG_PVE_HOST" "agents${meta_flag}"
    ;;
  status)
    target=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host) [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        -*) die "unknown option for status: '$1'" ;;
        *) [ -z "$target" ] || die "usage: ./ai-sandbox-desktop.sh status [agent]"; target="$1"; shift ;;
      esac
    done
    read_settings; assert_ready
    verb="status"
    if [ -n "$target" ]; then assert_agent "$target"; verb="status $target"; fi
    exec ssh -i "$CFG_PVE_KEY" -o IdentitiesOnly=yes -o ConnectTimeout=10 -- "$CFG_PVE_HOST" "$verb"
    ;;
  up|down|reset)
    target="" code_flag=0 folder="" folder_set=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host) [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        --code) [ "$CMD" != down ] || die "--code is not valid with down"; code_flag=1; shift ;;
        -*) die "unknown option for $CMD: '$1'" ;;
        *)
          if [ -z "$target" ]; then target="$1"
          elif [ "$CMD" != down ] && [ "$folder_set" -eq 0 ]; then folder="$1"; folder_set=1
          else die "usage: ./ai-sandbox-desktop.sh $CMD <agent> [--code] [folder]"
          fi
          shift ;;
      esac
    done
    read_settings; assert_ready; assert_agent "$target"
    pve_ssh --tty "$CMD $target"
    if [ "$CMD" != down ]; then
      if [ "$code_flag" -eq 1 ]; then
        open_code "$target" "$folder"
      elif has_sandbox_entry "$target"; then
        if ! update_sandbox_entry "$target" soft >/dev/null; then
          note "could not pin the rebuilt sandbox's new SSH host key; run './ai-sandbox-desktop.sh connect $target' before reopening VS Code"
        fi
      fi
    fi
    ;;
  secret)
    target="" var_name="" from_clip=0 from_stdin=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host)       [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        --name)           [ $# -ge 2 ] || die "--name requires a value"; var_name="$2"; shift 2 ;;
        --from-clipboard) from_clip=1; shift ;;
        --stdin)          from_stdin=1; shift ;;
        -*) die "unknown option for secret: '$1'" ;;
        *) [ -z "$target" ] || die "usage: ./ai-sandbox-desktop.sh secret <agent> [--name VAR] [--from-clipboard | --stdin]"; target="$1"; shift ;;
      esac
    done
    [ $((from_clip + from_stdin)) -le 1 ] || die "use either --from-clipboard or --stdin, not both"
    read_settings; assert_ready; assert_agent "$target"
    explicit_name="$var_name"
    if [ -z "$var_name" ]; then
      var_name="$(lookup_secret_var "$target")"
    fi
    [ -n "$var_name" ] || die "no default secret name for '$target'; pass --name VAR_NAME"
    [[ "$var_name" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]] || die "invalid --name '$var_name'"
    prompt="$var_name"
    [ "$target" = claude ] && [ -z "$explicit_name" ] && prompt="ANTHROPIC_API_KEY or subscription token"
    plain=""
    if [ "$from_clip" -eq 1 ]; then
      plain="$(read_clipboard)"
    elif [ "$from_stdin" -eq 1 ]; then
      IFS= read -r plain || true
    else
      note "paste the key and press Enter; nothing is shown."
      printf '%s for %s: ' "$prompt" "$target" >&2
      IFS= read -rs plain || true
      echo >&2
    fi
    # Strip trailing CR, UTF-8 BOM, and outer horizontal whitespace; reject multi-line pastes.
    plain="${plain%$'\r'}"
    plain="${plain#$'\xEF\xBB\xBF'}"
    plain="${plain#"${plain%%[![:space:]]*}"}"
    plain="${plain%"${plain##*[![:space:]]}"}"
    [ -n "$plain" ] || die "nothing entered; nothing changed"
    if [[ "$plain" == *$'\n'* ]] || ! [[ "$plain" =~ ^[A-Za-z0-9_.+/=-]+$ ]] || [ "${#plain}" -lt 8 ]; then
      die "that is not a key (${#plain} character(s), or characters a key never contains); nothing changed."
    fi
    if [ "$target" = claude ] && [ -z "$explicit_name" ] && [[ "$plain" == sk-ant-oat* ]]; then
      var_name="CLAUDE_CODE_OAUTH_TOKEN"
      note "that is a subscription token: setting CLAUDE_CODE_OAUTH_TOKEN (and dropping ANTHROPIC_API_KEY)"
    fi
    printf '%s\n' "$plain" | pve_ssh "secret $target $var_name"
    ;;
  profile)
    target=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host) [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        -*) die "unknown option for profile: '$1'" ;;
        *) [ -z "$target" ] || die "usage: ./ai-sandbox-desktop.sh profile <path/to/agent.sh>"; target="$1"; shift ;;
      esac
    done
    read_settings; assert_ready
    [ -n "$target" ] && [ -f "$target" ] || die "usage: ./ai-sandbox-desktop.sh profile <path/to/agent.sh>"
    agent="$(basename "$target" .sh)"
    assert_agent "$agent"
    base64_lf "$target" | pve_ssh "profile $agent"
    ;;
  connect)
    target="" folder="" folder_set=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host) [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        -*) die "unknown option for connect: '$1'" ;;
        *)
          if [ -z "$target" ]; then target="$1"
          elif [ "$folder_set" -eq 0 ]; then folder="$1"; folder_set=1
          else die "usage: ./ai-sandbox-desktop.sh connect <agent> [folder]"
          fi
          shift ;;
      esac
    done
    read_settings; assert_ready; assert_agent "$target"
    open_code "$target" "$folder"
    ;;
  ssh)
    target=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --pve-host) [ $# -ge 2 ] || die "--pve-host requires a value"; PVE_HOST_CLI="$2"; shift 2 ;;
        --) shift; break ;;
        *) break ;;
      esac
    done
    [ $# -gt 0 ] && { target="$1"; shift; }
    [ "${1:-}" = "--" ] && shift
    read_settings; assert_ready; assert_agent "$target"
    alias="$(update_sandbox_entry "$target")"
    wait_sandbox_ssh "$alias" "$target"
    exec ssh -- "$alias" ${1+"$@"}
    ;;
  *)
    usage >&2
    exit 1 ;;
esac
