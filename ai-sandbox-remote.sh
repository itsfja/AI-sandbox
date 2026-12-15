#!/usr/bin/env bash
# ============================================================================
# ai-sandbox-remote.sh: the restricted SSH entry point that lets a desktop
# drive ai-sandbox.sh on the Proxmox host without holding a root shell there.
#
# Lives beside ai-sandbox.sh on the host. A desktop key is installed in
# root's authorized_keys as
#
#   restrict,pty,command="/root/ai-sandbox-remote.sh --remote" ssh-ed25519 AAAA... ai-sandbox-remote
#
# so sshd runs THIS script for every connection with that key, whatever the
# client asked for. The client's words arrive in $SSH_ORIGINAL_COMMAND; they
# are split into words (never evaluated by a shell), checked against the
# verb list below, and only then handed to ai-sandbox.sh as plain argv.
# `restrict` turns off port/agent/X11 forwarding; `pty` is re-enabled so
# the work guard's "rescue-archive first? [y/N]" prompt still reaches you.
#
# Remote verbs (what `ssh -i <desktop key> root@pve <verb> ...` may run):
#   agents                    list agent profiles
#   status [agent]            one agent, or every ai-sandbox CT
#   ip     <agent>            current sandbox IP
#   sshinfo <agent>           IP, SSH host key (read from the container, for
#                             the desktop to pin) and sandbox public key
#   up|down|reset <agent>     the ai-sandbox.sh lifecycle (work guard intact)
#   key [agent]               print the sandbox SSH private key (the one that
#                             opens every sandbox, and nothing else)
#   secret <agent> <NAME>     set NAME=<one line on stdin> in the agent's
#                             secrets.env (mode 600); the value is never
#                             echoed, logged or put on a command line
#   profile <agent>           install a drop-in profile (base64 on stdin);
#                             OFF unless REMOTE_PROFILES=on in config.env,
#                             because a profile runs as root on this host
#   help                      this list
#
# Local use, in a root shell on the host:
#   ai-sandbox-remote.sh install-key [file]   add a desktop public key
#                                             (file, or one line on stdin)
#   ai-sandbox-remote.sh list-keys            show the restricted keys
#   ai-sandbox-remote.sh remove-keys          remove every restricted key
#   ai-sandbox-remote.sh install-script <copy> [path]
#       make ai-sandbox.sh beside this script the copy you already run:
#       link to [path] if given; else keep an existing one; else link to
#       the script the PVE GUI hook shim runs, or to the one git clone of
#       this repo in this directory; else install <copy>. When that
#       ai-sandbox.sh is in a git clone, this script becomes a link to the
#       clone's own copy, so git pull there updates both. (Run by init.)
#
# Every remote call is logged to syslog (tag ai-sandbox-remote) with the
# client address and verb; secret values and profile bodies never are.
# ============================================================================

set -euo pipefail

SELF="$(readlink -f "$0")"
# The overrides below exist for tests (which run non-root). In --remote mode
# as root, ignore environment overrides even if sshd AcceptEnv/PermitUserEnvironment
# were misconfigured.
if [ "${1:-}" = "--remote" ] && [ "$EUID" -eq 0 ]; then
  SCRIPT="$(dirname "$SELF")/ai-sandbox.sh"
  STATE_DIR="/root/.ai-sandbox"
  AUTH_KEYS="/root/.ssh/authorized_keys"
else
  SCRIPT="${AI_SANDBOX_SCRIPT:-$(dirname "$SELF")/ai-sandbox.sh}"
  STATE_DIR="${STATE_DIR:-/root/.ai-sandbox}"
  AUTH_KEYS="${AUTHORIZED_KEYS:-${HOME:-/root}/.ssh/authorized_keys}"
fi
KEY_TAG="ai-sandbox-remote"
MAX_PROFILE_BYTES=65536
MAX_SECRET_BYTES=4096
MAX_SECRETS_FILE_BYTES=65536

die()  { echo "ai-sandbox-remote: $*" >&2; exit 1; }
log()  { logger -t "$KEY_TAG" -- "$*" 2>/dev/null || true; }
valid_agent() { [[ "${1:-}" =~ ^[a-z][a-z0-9]{0,15}$ ]] && [ "$1" != golden ]; }

has_dotdot() {   # $1 = path; rc 0 if it contains a '..' path segment
  case "/$1/" in
    */../*) return 0 ;;
  esac
  return 1
}

is_owner_safe() {   # $1 = path; rc 0 when not a symlink, owned by current user, not group/other-writable
  local uid mode
  [ -e "$1" ] && [ ! -L "$1" ] || return 1
  uid="$(stat -c %u "$1" 2>/dev/null)" || return 1
  mode="$(stat -c %a "$1" 2>/dev/null)" || return 1
  [ "$uid" = "$(id -u)" ] && [[ "$mode" =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 ))
}

require_owner_safe() {   # $1 = path
  local uid mode
  [ ! -L "$1" ] || die "refusing $1: a symlink"
  uid="$(stat -c %u "$1")" || die "refusing $1: cannot stat"
  [ "$uid" = "$(id -u)" ] || die "refusing $1: not owned by $(id -un)"
  mode="$(stat -c %a "$1")" || die "refusing $1: cannot stat mode"
  [[ "$mode" =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 )) \
    || die "refusing $1: group/other-writable"
}

usage_remote() {
  cat <<'EOF'
ai-sandbox-remote verbs:
  agents [--meta] | status [agent] | ip <agent> | sshinfo <agent> | up <agent> | down <agent> | reset <agent>
  key [agent] | secret <agent> <NAME> (value on stdin) | profile <agent> (base64 on stdin) | help
EOF
}

known_agent() {   # $1 = agent; rc 0 when ai-sandbox.sh lists it
  valid_agent "$1" || return 1
  "$SCRIPT" agents 2>/dev/null | awk '{print $1}' | grep -qx -- "$1"
}

is_builtin_agent() {   # $1 = agent; rc 0 when ai-sandbox.sh marks it built-in
  local meta
  if meta="$("$SCRIPT" agents --meta 2>/dev/null)" && grep -q $'\tbuiltin\t' <<<"$meta"; then
    awk -F'\t' -v a="$1" '$1 == a && $3 == "builtin" { found = 1 } END { exit !found }' <<<"$meta"
    return $?
  fi
  # Fallback for older ai-sandbox.sh copies without `agents --meta`
  grep -qE "^profile_${1}_meta\(\)" "$SCRIPT" 2>/dev/null
}

need_agent() {   # $1 = agent
  known_agent "$1" || die "unknown agent '${1:-}'; run 'agents' to list them"
}

# grep, but only "no line matched" (rc 1) is fine: a read or write error
# (rc 2, e.g. a full /tmp) must never pass for an empty result, because the
# callers write that result over a real file.
grep_ok() {
  local rc=0
  grep "$@" || rc=$?
  [ "$rc" -le 1 ]
}

# The value in a KEY=value line: what one pair of quotes holds, or else the
# text up to a comment (a # after a space), without the spaces around it.
# Never expanded. ai-sandbox.sh has the same function: keep them alike.
config_line_value() {   # $1 = everything after the first "="; sets REPLY
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  if [[ "$v" =~ ^\"([^\"]*)\"([[:space:]]+#.*)?$ || "$v" =~ ^\'([^\']*)\'([[:space:]]+#.*)?$ ||
        "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]]; then
    REPLY="${BASH_REMATCH[1]}"
    return 0
  fi
  v="${1%%[[:space:]]#*}"
  v="${v#"${v%%[![:space:]]*}"}"
  REPLY="${v%"${v##*[![:space:]]}"}"
}

# Read one setting the way ai-sandbox.sh's load_config_file does: from
# <agent>/config.env first, then config.env; within a file the first line
# wins; nothing is executed. A config file only root (the user this runs as)
# can change is required, as there: an untrusted one stops the run instead
# of being ignored.
config_value() {   # $1 = KEY, $2 = optional agent; prints the value (may be empty)
  local key="$1" agent="${2:-}" f line REPLY
  for f in ${agent:+"${STATE_DIR}/${agent}/config.env"} "${STATE_DIR}/config.env"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ ! -L "$f" ] || die "refusing $f: a symlink"
    [ -f "$f" ] || die "refusing $f: not a regular file"
    require_owner_safe "$f"
    require_owner_safe "$(dirname "$f")"
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?${key}=(.*)$ ]] || continue
      config_line_value "${BASH_REMATCH[2]}"
      printf '%s' "$REPLY"
      return 0
    done < "$f"
  done
  return 0
}

config_on() {   # $1 = KEY; rc 0 when config.env sets KEY=on
  [ "$(config_value "$1")" = on ]
}

# --------------------------- remote verbs -----------------------------------

# The private key that opens the agent's sandbox: SSH_KEY_FILE as
# ai-sandbox.sh resolves it. With SSH_PUBKEY set, sandboxes trust a key this
# host does not manage, so there is nothing to hand out. Restricted to live
# inside $STATE_DIR so a misconfigured config.env can never read arbitrary files.
remote_key() {   # $1 = optional agent (its config.env is read first)
  local agent="${1:-}" k scope state_real k_real
  [ -z "$agent" ] || need_agent "$agent"
  [ -z "$(config_value SSH_PUBKEY "$agent")" ] \
    || die "this host sets SSH_PUBKEY: sandboxes trust your own key, not a managed one. Put its private half at ~/.ssh/ai-sandbox on the desktop yourself"
  k="$(config_value SSH_KEY_FILE "$agent")"
  if [ -z "$k" ]; then
    scope="$(config_value SSH_KEY_SCOPE "$agent")"
    case "${scope:-shared}" in
      shared)    k="${STATE_DIR}/ssh/ai-sandbox" ;;
      per-agent)
        [ -n "$agent" ] || die "SSH_KEY_SCOPE=per-agent requires an agent name: key <agent>"
        k="${STATE_DIR}/${agent}/ssh/ai-sandbox" ;;
      *) die "invalid SSH_KEY_SCOPE='$scope' in config.env (expected 'shared' or 'per-agent')" ;;
    esac
  fi
  ! has_dotdot "$k" || die "refusing $k: path traversal not allowed"
  [ ! -L "$k" ] || die "refusing $k: a symlink"
  [ -f "$k" ] || die "no sandbox keypair yet at $k; run 'up <agent>' once first"
  require_owner_safe "$k"
  require_owner_safe "$(dirname "$k")"
  [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] || die "refusing $STATE_DIR: invalid STATE_DIR"
  state_real="$(readlink -f "$STATE_DIR")"
  k_real="$(readlink -f "$k")"
  case "$k_real" in
    "${state_real}/"*) ;;
    *) die "refusing $k: SSH_KEY_FILE must stay inside $STATE_DIR" ;;
  esac
  cat "$k"
}

# secrets.env for an agent: SECRETS_FILE as ai-sandbox.sh resolves it
secrets_file_for() {   # $1 = agent
  local f
  f="$(config_value SECRETS_FILE "$1")"
  if [ -n "$f" ]; then
    [[ "$f" =~ ^/[A-Za-z0-9._/-]+$ ]] && ! has_dotdot "$f" \
      || die "SECRETS_FILE '$f' in config.env is not a plain absolute path"
    [ ! -L "$(dirname "$f")" ] && [ -d "$(dirname "$f")" ] \
      || die "SECRETS_FILE's folder $(dirname "$f") does not exist; nothing changed"
    printf '%s' "$f"
  else
    printf '%s' "${STATE_DIR}/$1/secrets.env"
  fi
}

# Names an agent reads as alternatives, so setting one must drop the other:
# the claude profile uses ANTHROPIC_API_KEY first when both are present,
# which would silently keep an old API key after a switch to a token.
exclusive_names() {   # $1 = agent, $2 = NAME
  case "$1:$2" in
    claude:ANTHROPIC_API_KEY) echo CLAUDE_CODE_OAUTH_TOKEN ;;
    claude:CLAUDE_CODE_OAUTH_TOKEN) echo ANTHROPIC_API_KEY ;;
  esac
}

remote_secret() {   # $1 = agent, $2 = NAME; value = first line of stdin
  local agent="$1" name="$2" val="" dir file tmp lock other drop
  need_agent "$agent"
  [[ "$name" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]] || die "invalid secret name '$name' (A-Z, 0-9, _)"
  # Bound stdin read so a malicious client cannot OOM the host before length validation
  IFS= read -r -n $((MAX_SECRET_BYTES + 16)) val || [ -n "$val" ] || die "no value on stdin"
  # a Windows pipe may add a CR, or a UTF-8 byte-order mark in front
  val="${val%$'\r'}"
  val="${val#$'\xEF\xBB\xBF'}"
  [ -n "$val" ] || die "empty value; nothing changed"
  [ "${#val}" -le "$MAX_SECRET_BYTES" ] || die "value longer than $MAX_SECRET_BYTES bytes; nothing changed"
  # credentials are tokens: refuse anything that could break a KEY=value
  # line, JSON/TOML/YAML config, or smuggle shell syntax into a profile
  [[ "$val" =~ ^[A-Za-z0-9_.+/=-]+$ ]] || die "value has characters a key never contains; nothing changed"
  file="$(secrets_file_for "$agent")"
  dir="$(dirname "$file")"
  umask 077
  [ -e "$STATE_DIR" ] || [ -L "$STATE_DIR" ] || install -d -m 700 "$STATE_DIR"
  require_owner_safe "$STATE_DIR"
  [ -e "$dir" ] || [ -L "$dir" ] || install -d -m 700 "$dir"
  require_owner_safe "$dir"
  [ ! -L "$file" ] || die "refusing $file: a symlink; nothing changed"
  if [ -e "$file" ]; then
    [ -f "$file" ] || die "refusing $file: not a regular file; nothing changed"
    require_owner_safe "$file"
  fi
  lock="${STATE_DIR}/.remote-secret.lock"
  [ ! -L "$lock" ] || die "refusing $lock: a symlink"
  exec 9<>"$lock"
  flock -w 30 9 || die "timed out waiting for secret update lock"
  other="$(exclusive_names "$agent" "$name")"
  drop="$name${other:+|$other}"
  tmp="$(mktemp "${dir}/.secrets.XXXXXX")"
  # the temp file sits beside secrets.env, so the mv is an atomic rename; a
  # failed read or write leaves secrets.env exactly as it was
  if [ -f "$file" ]; then
    grep_ok -v -E "^[[:space:]]*(export[[:space:]]+)?(${drop})=" "$file" > "$tmp" \
      || { rm -f "$tmp"; die "could not read or copy $file; nothing changed"; }
  fi
  printf '%s=%s\n' "$name" "$val" >> "$tmp" || { rm -f "$tmp"; die "could not write beside $file; nothing changed"; }
  if [ "$(wc -c < "$tmp")" -gt "$MAX_SECRETS_FILE_BYTES" ]; then
    rm -f "$tmp"
    die "secrets file would exceed $MAX_SECRETS_FILE_BYTES bytes; nothing changed"
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$file"
  flock -u 9
  exec 9>&-
  echo "set $name for $agent in $file (mode 600); it reaches the sandbox on the next 'up $agent'"
  [ -z "$other" ] || echo "($other removed if it was set: $agent uses one or the other)"
}

REMOTE_PROFILE_TMP=""
REMOTE_PROFILE_BAK=""
REMOTE_PROFILE_DEST=""
REMOTE_PROFILE_NEED_ROLLBACK=0

remote_profile_cleanup() {
  if [ "$REMOTE_PROFILE_NEED_ROLLBACK" -eq 1 ] && [ -n "$REMOTE_PROFILE_DEST" ]; then
    if [ -n "$REMOTE_PROFILE_BAK" ] && [ -f "$REMOTE_PROFILE_BAK" ]; then
      mv -f "$REMOTE_PROFILE_BAK" "$REMOTE_PROFILE_DEST" 2>/dev/null || true
    else
      rm -f "$REMOTE_PROFILE_DEST" 2>/dev/null || true
    fi
  fi
  [ -z "$REMOTE_PROFILE_TMP" ] || rm -f "$REMOTE_PROFILE_TMP" 2>/dev/null || true
  [ -z "$REMOTE_PROFILE_BAK" ] || rm -f "$REMOTE_PROFILE_BAK" 2>/dev/null || true
}

remote_profile() {   # $1 = agent; base64 profile body on stdin
  local agent="$1" dir dest lock out
  valid_agent "$agent" || die "invalid agent name '$agent'"
  ! is_builtin_agent "$agent" || die "'$agent' is a built-in agent; a drop-in cannot replace it"
  config_on REMOTE_PROFILES \
    || die "profile upload is off: a drop-in runs as root on the host, so it is opt-in. Set REMOTE_PROFILES=on in ${STATE_DIR}/config.env on the host to allow it"
  dir="${STATE_DIR}/profiles"
  dest="${dir}/${agent}.sh"
  [ -e "$STATE_DIR" ] || [ -L "$STATE_DIR" ] || install -d -m 700 "$STATE_DIR"
  require_owner_safe "$STATE_DIR"
  [ -e "$dir" ] || [ -L "$dir" ] || install -d -m 755 "$dir"
  require_owner_safe "$dir"
  lock="${STATE_DIR}/.remote-profile.lock"
  [ ! -L "$lock" ] || die "refusing $lock: a symlink"
  exec 9<>"$lock"
  flock -w 60 9 || die "timed out waiting for profile update lock"
  [ ! -L "$dest" ] || die "refusing $dest: a symlink; nothing changed"
  if [ -e "$dest" ]; then
    [ -f "$dest" ] || die "refusing $dest: not a regular file; nothing changed"
    require_owner_safe "$dest"
  fi
  REMOTE_PROFILE_DEST="$dest"
  REMOTE_PROFILE_TMP="$(mktemp "${dir}/.${agent}.sh.XXXXXX")"
  REMOTE_PROFILE_BAK=""
  REMOTE_PROFILE_NEED_ROLLBACK=0
  trap remote_profile_cleanup EXIT HUP INT TERM
  # base64 keeps the bytes exact across Windows PowerShell's pipe encoding;
  # drop line breaks and a byte-order mark's bytes (none are base64 bytes)
  if ! head -c $((MAX_PROFILE_BYTES * 2)) | tr -d '\r\n \357\273\277' | base64 -d > "$REMOTE_PROFILE_TMP" 2>/dev/null; then
    die "stdin is not valid base64; nothing changed"
  fi
  [ -s "$REMOTE_PROFILE_TMP" ] || die "empty profile; nothing changed"
  [ "$(wc -c < "$REMOTE_PROFILE_TMP")" -le "$MAX_PROFILE_BYTES" ] || die "profile larger than $MAX_PROFILE_BYTES bytes; nothing changed"
  bash -n "$REMOTE_PROFILE_TMP" 2>/dev/null || die "profile has a bash syntax error; nothing changed"
  if [ -e "$dest" ]; then
    REMOTE_PROFILE_BAK="$(mktemp "${dir}/.${agent}.bak.XXXXXX")"
    cp -p "$dest" "$REMOTE_PROFILE_BAK"
  fi
  chmod 644 "$REMOTE_PROFILE_TMP"
  REMOTE_PROFILE_NEED_ROLLBACK=1
  mv -f "$REMOTE_PROFILE_TMP" "$dest"
  REMOTE_PROFILE_TMP=""
  # ai-sandbox.sh checks every drop-in before it sources it; a refusal
  # there stops every command, so roll back rather than leave it in place
  if ! out="$("$SCRIPT" agents 2>&1)" || ! grep -q "^${agent} " <<<"$out"; then
    echo "$out" >&2
    die "ai-sandbox.sh refused the profile (output above); the previous state is restored"
  fi
  REMOTE_PROFILE_NEED_ROLLBACK=0
  trap - EXIT HUP INT TERM
  [ -z "$REMOTE_PROFILE_BAK" ] || rm -f "$REMOTE_PROFILE_BAK"
  REMOTE_PROFILE_BAK=""
  flock -u 9
  exec 9>&-
  echo "installed $dest"
  grep "^${agent} " <<<"$out"
}

run_remote() {
  local -a w=()
  [ -n "${SSH_ORIGINAL_COMMAND:-}" ] || { usage_remote; exit 0; }
  # split only: read -a does no globbing, expansion or quote processing
  read -r -a w <<<"$SSH_ORIGINAL_COMMAND"
  local verb="${w[0]:-}" n="${#w[@]}" client="${SSH_CLIENT:-local}" log_verb log_agent="${w[1]:-}"
  # The verb and the agent only, and only when they are one: whatever else
  # was typed there could be a key in the wrong place, or text made to look
  # like another log line.
  case "$verb" in
    help | agents | status | ip | sshinfo | up | down | reset | key | secret | profile) log_verb="$verb" ;;
    *) log_verb="(invalid)" ;;
  esac
  case "$verb $log_agent" in
    "agents --meta") ;;
    *) [ -z "$log_agent" ] || valid_agent "$log_agent" || log_agent="(invalid)" ;;
  esac
  log "client=${client%% *} verb=${log_verb} agent=${log_agent}"
  case "$verb" in
    help) usage_remote ;;
    agents)
      if [ "$n" -eq 1 ]; then exec "$SCRIPT" agents; fi
      if [ "$n" -eq 2 ] && [ "${w[1]}" = "--meta" ]; then exec "$SCRIPT" agents --meta; fi
      die "usage: agents [--meta]" ;;
    status)
      [ "$n" -le 2 ] || die "usage: status [agent]"
      if [ "$n" -eq 2 ]; then need_agent "${w[1]}"; exec "$SCRIPT" status "${w[1]}"; fi
      exec "$SCRIPT" status ;;
    ip | sshinfo | up | down | reset)
      [ "$n" -eq 2 ] || die "usage: $verb <agent>"
      need_agent "${w[1]}"
      exec "$SCRIPT" "$verb" "${w[1]}" ;;
    key)
      [ "$n" -le 2 ] || die "usage: key [agent]"
      remote_key "${w[1]:-}" ;;
    secret)
      [ "$n" -eq 3 ] || die "usage: secret <agent> <NAME>  (value on stdin)"
      remote_secret "${w[1]}" "${w[2]}" ;;
    profile)
      [ "$n" -eq 2 ] || die "usage: profile <agent>  (base64 body on stdin)"
      remote_profile "${w[1]}" ;;
    *)
      die "'${verb}' is not allowed over this key; run 'help'" ;;
  esac
}

# --------------------------- local key management ---------------------------

local_guard() {
  [ "$EUID" -eq 0 ] || [ -n "${AUTHORIZED_KEYS:-}" ] || die "run as root on the Proxmox host"
  [ -z "${SSH_ORIGINAL_COMMAND:-}" ] || die "key management is local only"
}

# On Proxmox VE, /root/.ssh/authorized_keys is usually a symlink to
# /etc/pve/priv/authorized_keys (the cluster filesystem, which syncs it to
# every node and does not support chmod). So never replace the file: create
# it only when it is missing, and rewrite its content in place, through the
# symlink.
ensure_auth_keys() {
  [ -e "$AUTH_KEYS" ] && return 0
  [ -d "$(dirname "$AUTH_KEYS")" ] || install -d -m 700 "$(dirname "$AUTH_KEYS")"
  ( umask 077; : > "$AUTH_KEYS" )
}

# An authorized_keys line this script manages: the forced-command option
# pointing at an ai-sandbox-remote.sh --remote, a key, and the tag. Matching
# the option (not the comment alone) keeps a full-root line that merely has
# the same comment from being treated as restricted.
restricted_re() {   # $1 = optional key blob (default: any)
  local b='[A-Za-z0-9+/]+=*'
  [ -z "${1:-}" ] || b="${1//+/\\+}"
  printf '^restrict,pty,command="/[A-Za-z0-9_./-]*ai-sandbox-remote\\.sh --remote" [^ ]+ %s %s$' "$b" "$KEY_TAG"
}

count_lines() {   # $1 = file; counts a last line without a newline too
  local n
  n="$(grep -c '' "$1")" || [ "$n" = 0 ] || return 1
  printf '%s' "$n"
}

AUTH_KEYS_SNAP=""
AUTH_KEYS_NEW=""
AUTH_KEYS_KEEP_SNAP=0

rewrite_auth_keys_cleanup() {
  [ -z "$AUTH_KEYS_NEW" ] || rm -f "$AUTH_KEYS_NEW" 2>/dev/null || true
  if [ "$AUTH_KEYS_KEEP_SNAP" -eq 0 ] && [ -n "$AUTH_KEYS_SNAP" ]; then
    rm -f "$AUTH_KEYS_SNAP" 2>/dev/null || true
  fi
}

# Rewrite authorized_keys without ever leaving it shorter than intended.
# Everything is computed from a snapshot copy first under an exclusive flock;
# the new content must have exactly the expected number of lines (so a full
# /tmp or a read error can never pass for "fewer keys"), and if writing the
# real file fails the snapshot is written back and kept.
rewrite_auth_keys() {   # $1 = ERE of lines to drop, $2 = optional line to append
  local re="$1" add="${2:-}" lock_dir lock old drop want got
  lock_dir="$(dirname "$AUTH_KEYS")"
  [ -d "$lock_dir" ] || install -d -m 700 "$lock_dir"
  lock="${lock_dir}/.ai-sandbox-auth-keys.lock"
  [ ! -L "$lock" ] || die "refusing $lock: a symlink"
  exec 9<>"$lock"
  flock -w 30 9 || die "timed out waiting for authorized_keys lock; $AUTH_KEYS unchanged"
  AUTH_KEYS_KEEP_SNAP=0
  AUTH_KEYS_SNAP="$(mktemp)" && AUTH_KEYS_NEW="$(mktemp)" || die "mktemp failed; $AUTH_KEYS unchanged"
  trap rewrite_auth_keys_cleanup EXIT HUP INT TERM
  if ! cat "$AUTH_KEYS" > "$AUTH_KEYS_SNAP"; then die "could not copy $AUTH_KEYS; it is unchanged"; fi
  old="$(count_lines "$AUTH_KEYS_SNAP")" && drop="$(grep -cE -- "$re" "$AUTH_KEYS_SNAP" || [ $? -eq 1 ])" \
    || die "could not read the copy of $AUTH_KEYS; it is unchanged"
  drop="${drop:-0}"
  grep_ok -vE -- "$re" "$AUTH_KEYS_SNAP" > "$AUTH_KEYS_NEW" || die "could not filter $AUTH_KEYS; it is unchanged"
  if [ -n "$add" ]; then
    printf '%s\n' "$add" >> "$AUTH_KEYS_NEW" || die "could not write a temp file; $AUTH_KEYS unchanged"
  fi
  want=$((old - drop + (${#add} > 0 ? 1 : 0)))
  got="$(count_lines "$AUTH_KEYS_NEW")" || got=-1
  if [ "$got" != "$want" ]; then
    die "the new $AUTH_KEYS would have $got lines, expected $want; it is unchanged"
  fi
  if ! cat "$AUTH_KEYS_NEW" > "$AUTH_KEYS"; then
    AUTH_KEYS_KEEP_SNAP=1
    cat "$AUTH_KEYS_SNAP" > "$AUTH_KEYS" 2>/dev/null || true
    die "could not write $AUTH_KEYS; the previous content was written back and is also kept at $AUTH_KEYS_SNAP"
  fi
  trap - EXIT HUP INT TERM
  rm -f "$AUTH_KEYS_SNAP" "$AUTH_KEYS_NEW"
  AUTH_KEYS_SNAP=""
  AUTH_KEYS_NEW=""
  flock -u 9
  exec 9>&-
}

install_key() {   # $1 = optional file holding the public key; else stdin
  local line type blob blob_re entry others
  if [ -n "${1:-}" ]; then IFS= read -r line < "$1" || true; else IFS= read -r line || true; fi
  line="${line%$'\r'}"
  [[ "$line" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+([A-Za-z0-9+/]+=*)([[:space:]].*)?$ ]] \
    || die "not an OpenSSH public key line (expected e.g. 'ssh-ed25519 AAAA... comment')"
  type="${BASH_REMATCH[1]}"; blob="${BASH_REMATCH[2]}"
  blob_re="${blob//+/\\+}"
  [[ "$SELF" =~ ^[A-Za-z0-9_./-]+$ ]] || die "refusing: this script's path ($SELF) has characters unsafe in authorized_keys"
  ensure_auth_keys
  # a line for this key that is not our restricted entry lets it log in
  # some other way (a full root shell, or other options); restricting it
  # here would silently cut that access off
  others="$(grep_ok -E -- "[[:space:]]${blob_re}([[:space:]]|\$)" "$AUTH_KEYS")" || die "could not read $AUTH_KEYS"
  if [ -n "$others" ] && grep -vqE -- "$(restricted_re "$blob")" <<<"$others"; then
    die "this key already has other access in $AUTH_KEYS (e.g. a full root login); generate a dedicated key for the desktop (ai-sandbox.ps1 init does)"
  fi
  entry="restrict,pty,command=\"${SELF} --remote\" ${type} ${blob} ${KEY_TAG}"
  rewrite_auth_keys "$(restricted_re "$blob")" "$entry"
  echo "restricted key installed in $AUTH_KEYS (${type}, verbs only via $SELF)"
}

list_keys() {
  local out
  [ -f "$AUTH_KEYS" ] || { echo "(no authorized_keys)"; return 0; }
  out="$(grep_ok -E -- "$(restricted_re)" "$AUTH_KEYS")" || die "could not read $AUTH_KEYS"
  if [ -n "$out" ]; then echo "$out"; else echo "(no restricted keys)"; fi
}

remove_keys() {
  local n
  [ -f "$AUTH_KEYS" ] || { echo "(no authorized_keys)"; return 0; }
  n="$(grep -cE -- "$(restricted_re)" "$AUTH_KEYS" || [ $? -eq 1 ])" || die "could not read $AUTH_KEYS"
  rewrite_auth_keys "$(restricted_re)"
  echo "removed ${n:-0} restricted key(s) from $AUTH_KEYS"
}

# --------------------------- which ai-sandbox.sh ----------------------------
# The verbs run $SCRIPT (ai-sandbox.sh beside this file). It must be the
# copy the host already uses: a second, curl-style copy would drift from
# your git clone and, on its next build, point the PVE GUI hook shim at
# itself instead of at the clone. So link to the existing one when there is
# one; ai-sandbox.sh resolves the link (readlink -f) for every path it uses.

hook_target() {   # the script the PVE hook shim execs, if it still exists and is owner-safe
  local f="${HOOK_SNIPPET_DIR:-/var/lib/vz/snippets}/ai-sandbox-hook.sh" p real
  [ -f "$f" ] && is_owner_safe "$f" || return 0
  p="$(sed -n 's/^exec \([^ ]*\) hook .*/\1/p' "$f" | head -n 1)"
  [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ ]] && ! has_dotdot "$p" || return 0
  [ -f "$p" ] || return 0
  real="$(readlink -f "$p")"
  is_owner_safe "$real" && is_owner_safe "$(dirname "$real")" && echo "$p"
  return 0
}

find_clone() {   # the one owner-safe git clone of this repo directly beside $SCRIPT
  local c found="" n=0
  for c in "$(dirname "$SCRIPT")"/*/ai-sandbox.sh; do
    [ -f "$c" ] && [ ! -L "$c" ] && [ -e "$(dirname "$c")/.git" ] || continue
    is_owner_safe "$c" && is_owner_safe "$(dirname "$c")" || continue
    found="$c"; n=$((n + 1))
  done
  if [ "$n" -gt 1 ]; then
    echo "note: several git clones of AI-sandbox beside $SCRIPT; not guessing (init -PveScript <path> picks one)" >&2
    return 0
  fi
  [ -z "$found" ] || echo "$found"
}

link_script() {   # $1 = the ai-sandbox.sh to use
  local real
  real="$(readlink -f "$1")"
  [ -f "$real" ] || die "no ai-sandbox.sh at $1"
  require_owner_safe "$real"
  require_owner_safe "$(dirname "$real")"
  require_owner_safe "$(dirname "$SCRIPT")"
  [ "$real" != "$(readlink -f "$SCRIPT" 2>/dev/null || true)" ] || { echo "keeping $SCRIPT (already $real)"; return 0; }
  # ai-sandbox.sh runs the provision.sh beside its resolved path on every
  # build. Relinking moves that place, so a provision.sh the current copy
  # uses would silently stop running: refuse until it is where it will be read.
  local old_hook new_hook
  if [ -e "$SCRIPT" ]; then
    old_hook="$(dirname "$(readlink -f "$SCRIPT")")/provision.sh"
    new_hook="$(dirname "$real")/provision.sh"
    if [ -f "$old_hook" ] && ! cmp -s "$old_hook" "$new_hook"; then
      die "refusing to relink: $old_hook runs on every build today, but after linking ai-sandbox.sh would read $new_hook instead. Copy it there first (cp $old_hook $new_hook), then run this again"
    fi
  fi
  if [ -f "$SCRIPT" ] && [ ! -L "$SCRIPT" ]; then
    [ ! -L "${SCRIPT}.bak" ] || die "refusing ${SCRIPT}.bak: a symlink"
    mv -f "$SCRIPT" "${SCRIPT}.bak"
    echo "moved the standalone copy aside: ${SCRIPT}.bak"
  fi
  ln -sfn "$real" "$SCRIPT"
  echo "linked $SCRIPT -> $real (the copy you already run; nothing replaced it)"
}

pick_script() {   # $1 = copy to install when none exists; $2 = optional path to use
  local copy="${1:-}" want="${2:-}" t
  if [ -n "$want" ]; then
    [[ "$want" =~ ^/[A-Za-z0-9._/-]+$ ]] && ! has_dotdot "$want" || die "invalid path '$want'"
    [ -f "$want" ] || die "no ai-sandbox.sh at $want"
    link_script "$want"
    return 0
  fi
  t="$(hook_target)"
  if [ -e "$SCRIPT" ]; then
    echo "keeping the existing $SCRIPT"
    if [ -n "$t" ] && [ "$(readlink -f "$t")" != "$(readlink -f "$SCRIPT")" ]; then
      echo "warning: the Proxmox GUI hooks run $t, but the desktop would run $SCRIPT." >&2
      echo "  make them one copy: init -PveScript $t (or: ln -sfn $t $SCRIPT)" >&2
    fi
    return 0
  fi
  [ -n "$t" ] || t="$(find_clone)"
  if [ -n "$t" ]; then link_script "$t"; return 0; fi
  [ -f "$copy" ] || die "usage: install-script <copy-of-ai-sandbox.sh> [path]"
  [ ! -L "$copy" ] || die "refusing $copy: a symlink"
  require_owner_safe "$copy"
  require_owner_safe "$(dirname "$SCRIPT")"
  bash -n "$copy" 2>/dev/null || die "refusing $copy: bash syntax error"
  install -m 755 "$copy" "$SCRIPT"
  echo "installed $SCRIPT (no existing ai-sandbox.sh found; '$SCRIPT update' brings it up to date with main)"
}

# This dispatcher must come from the same checkout as the ai-sandbox.sh it
# runs. A copy beside a git clone is never updated by git pull there, so it
# drifts until the desktop meets a verb it refuses ("'sshinfo' is not
# allowed over this key"). init installs the desktop's copy first, as there
# may be no clone; once ai-sandbox.sh is settled, an installed copy beside
# it becomes a link to the clone's own dispatcher.
link_dispatcher() {
  local main dir mine
  main="$(readlink -f "$SCRIPT" 2>/dev/null)" || return 0
  dir="$(dirname "$main")"
  [ -e "$dir/.git" ] && [ -f "$dir/ai-sandbox-remote.sh" ] && [ ! -L "$dir/ai-sandbox-remote.sh" ] || return 0
  is_owner_safe "$dir" && is_owner_safe "$dir/ai-sandbox-remote.sh" || return 0
  mine="$(dirname "$SCRIPT")/ai-sandbox-remote.sh"
  [ -e "$mine" ] || return 0
  is_owner_safe "$(dirname "$mine")" || return 0
  [ "$(readlink -f "$mine")" != "$(readlink -f "$dir/ai-sandbox-remote.sh")" ] || return 0
  ln -sfn "$dir/ai-sandbox-remote.sh" "$mine"
  echo "linked $mine -> $dir/ai-sandbox-remote.sh (git pull in $dir updates it)"
}

install_script() {   # $1 = copy to install when none exists; $2 = optional path to use
  pick_script "$@"
  link_dispatcher
}

# --------------------------- dispatch ---------------------------------------
case "${1:-}" in
  --remote)    run_remote ;;
  install-key) local_guard; install_key "${2:-}" ;;
  list-keys)   local_guard; list_keys ;;
  remove-keys) local_guard; remove_keys ;;
  install-script) local_guard; install_script "${2:-}" "${3:-}" ;;
  *) awk 'NR == 1 || /^# ====/ {next} /^set -/ {exit} /^#/ {sub(/^# ?/, ""); print}' "$0"; exit 1 ;;
esac
