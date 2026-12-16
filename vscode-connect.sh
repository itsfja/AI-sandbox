#!/usr/bin/env bash
# vscode-connect.sh: open VS Code straight into an ai-sandbox agent
# instance, refreshing the desktop ssh entry first, so no manual export
# fetching after rebuilds. Companion to ai-sandbox.sh
# (https://github.com/itsfja/AI-sandbox).
#
# Usage (Linux/macOS):
#   PVE_HOST=root@192.168.3.188 bash vscode-connect.sh mistral             # opens /root
#   PVE_HOST=root@192.168.3.188 bash vscode-connect.sh mistral /root/work  # other folder
#   (or AGENT=mistral in the environment instead of the first argument)
#
# Required env var:
#   PVE_HOST    Proxmox host to reach over ssh, e.g. root@192.168.3.188
#               (needs an account that can read the sandbox key there,
#               root by default, and the host reachable from your LAN)
# Optional env overrides:
#   PVE_SCRIPT  path of ai-sandbox.sh on the host (default /root/ai-sandbox.sh)
#   PVE_KEY     path of the managed sandbox private key on the host
#               (default /root/.ai-sandbox/ssh/ai-sandbox — one key for every agent)
#   SSH_ALIAS   desktop ssh alias for the sandbox (default ai-sandbox-<agent>)
#
# Per run:
#   1. Fast path: try the ssh alias as-is. If it works (DHCP reservation
#      holding, or nothing rebuilt), no host contact at all.
#   2. Stale path (a rebuild changed the IP or the host key): ask the PVE
#      host for the sandbox's IP and SSH host key ('ai-sandbox.sh sshinfo';
#      the host reads the key from inside the container), pin that key in
#      ~/.ssh/<alias>.known_hosts, rewrite ONLY this script's marked block
#      in ~/.ssh/config (a previous manual 'Host <alias>' block is replaced,
#      other hosts — and other agents' blocks — untouched), fetch the
#      private key if it is missing or no longer matches the host's, and
#      wait for ssh to come good. The fast path is taken only once the
#      block pins a host key, so an older unpinned block is replaced.
#   3. Open VS Code in the remote: code --folder-uri
#      vscode-remote://ssh-remote+ai-sandbox-<agent>/<workspace>
# Extension push: list the agent's extension in "remote.SSH.defaultExtensions"
#   in desktop settings.json and Remote-SSH installs it into the sandbox on
#   every connect (the code CLI has no switch for the remote slot);
#   '/root/ai-sandbox.sh export <agent>' prints the extension ID.

set -euo pipefail

die() { echo "vscode-connect: $*" >&2; exit 1; }
note() { echo "vscode-connect: $*"; }

AGENT="${1:-${AGENT:-}}"
[[ "$AGENT" =~ ^[a-z][a-z0-9]{0,15}$ ]] && [ "$AGENT" != golden ] \
  || die "usage: bash vscode-connect.sh <agent> [folder]  (e.g. mistral; '/root/ai-sandbox.sh agents' on the host lists them)"
PVE_HOST="${PVE_HOST:-}"
PVE_SCRIPT="${PVE_SCRIPT:-/root/ai-sandbox.sh}"
PVE_KEY_EXPLICIT="${PVE_KEY:+1}"
PVE_KEY="${PVE_KEY:-/root/.ai-sandbox/ssh/ai-sandbox}"
SSH_ALIAS="${SSH_ALIAS:-ai-sandbox-$AGENT}"
WORKSPACE="${2:-}"
SSH_DIR="$HOME/.ssh"
KEY_FILE="$SSH_DIR/ai-sandbox"
CONFIG_FILE="$SSH_DIR/config"
MARK_BEGIN="# BEGIN $SSH_ALIAS (managed by vscode-connect.sh; do not edit between markers)"
MARK_END="# END $SSH_ALIAS"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5)

uri_encode_path() {
  local s="$1"
  s="${s//%/%25}"
  s="${s// /%20}"
  s="${s//\?/%3F}"
  s="${s//#/%23}"
  printf '%s' "$s"
}

managed_ssh_user() {
  local u=""
  if [ -f "$CONFIG_FILE" ]; then
    u="$(awk -v b="# BEGIN $SSH_ALIAS (managed by " -v e="$MARK_END" '
      index($0, b) == 1 { inb = 1; next }
      $0 == e { inb = 0 }
      inb && tolower($1) == "user" { print $2; exit }
    ' "$CONFIG_FILE")"
  fi
  printf '%s' "${u:-root}"
}

launch() {
  local ws="$WORKSPACE" u encoded
  if [ -z "$ws" ]; then
    u="$(managed_ssh_user)"
    if [ "$u" != root ]; then ws="/home/$u"; else ws="/root"; fi
  fi
  case "$ws" in /*) ;; *) ws="/$ws" ;; esac
  encoded="$(uri_encode_path "$ws")"
  note "opening VS Code in ssh-remote+${SSH_ALIAS}${ws} ..."
  note "first connect after a rebuild downloads vscode-server; the agent's extension reinstalls itself when listed in remote.SSH.defaultExtensions (README: VS Code setup), else one 'Install in SSH: $SSH_ALIAS' click."
  exec code --folder-uri "vscode-remote://ssh-remote+${SSH_ALIAS}${encoded}"
}

command -v ssh  >/dev/null 2>&1 || die "ssh not found (install openssh-client)"
command -v code >/dev/null 2>&1 || die "'code' CLI not found (in VS Code: Command Palette > 'Shell Command: Install code command in PATH')"
[ -n "$PVE_HOST" ] || die "PVE_HOST is not set, e.g. PVE_HOST=root@192.168.3.188 bash vscode-connect.sh $AGENT (transient: that shell only)
  or make it permanent: add 'export PVE_HOST=root@192.168.3.188' to ~/.bashrc (macOS: ~/.zshrc)"
[[ "$PVE_HOST" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*@[A-Za-z0-9.:_-]+$ ]] || die "invalid PVE_HOST '$PVE_HOST'"
[[ "$PVE_SCRIPT" =~ ^/[A-Za-z0-9._/-]+$ && "/$PVE_SCRIPT/" != */../* ]] || die "invalid PVE_SCRIPT '$PVE_SCRIPT'"
[[ "$PVE_KEY" =~ ^/[A-Za-z0-9._/-]+$ && "/$PVE_KEY/" != */../* ]] || die "invalid PVE_KEY '$PVE_KEY'"
[[ "$SSH_ALIAS" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ && "$SSH_ALIAS" != *..* ]] || die "invalid SSH_ALIAS '$SSH_ALIAS'"
[ -z "$WORKSPACE" ] || case "$WORKSPACE" in /*) ;; *) WORKSPACE="/$WORKSPACE" ;; esac

probe() { ssh "${SSH_OPTS[@]}" -- "$SSH_ALIAS" true >/dev/null 2>&1; }

# the managed block for this alias pins a host key (StrictHostKeyChecking
# yes + HostKeyAlias + UserKnownHostsFile): only then is a working probe proof
# of the sandbox
pinned_entry() {
  [ -f "$CONFIG_FILE" ] && [ -s "$SSH_DIR/$SSH_ALIAS.known_hosts" ] || return 1
  local block
  block="$(awk -v b="# BEGIN $SSH_ALIAS (managed by " -v e="$MARK_END" \
    'index($0, b) == 1 { inb = 1; next } $0 == e { inb = 0 } inb' "$CONFIG_FILE")"
  grep -qE "^[[:space:]]*HostKeyAlias[[:space:]]+${SSH_ALIAS}[[:space:]]*$" <<<"$block" \
    && grep -qE '^[[:space:]]*StrictHostKeyChecking[[:space:]]+yes[[:space:]]*$' <<<"$block" \
    && grep -qE '^[[:space:]]*UserKnownHostsFile[[:space:]]+' <<<"$block"
}

# --- fast path: alias already works, with a pinned host key --------------
if pinned_entry && probe; then
  launch
fi

# --- stale path: refresh from the host ---------------------------------
note "refreshing the ssh entry for $SSH_ALIAS from $PVE_HOST (new IP or host key after a rebuild, or a first connect) ..."

# If ai-sandbox-desktop.sh's restricted key is loaded in ssh-agent, ssh would
# offer it first and reach the restricted dispatcher instead of root shell.
pve_ident_opts=()
if [ -f "$SSH_DIR/ai-sandbox-pve.pub" ] && command -v ssh-add >/dev/null 2>&1; then
  pve_blob="$(awk '{print $2}' "$SSH_DIR/ai-sandbox-pve.pub" | head -n 1)"
  if [ -n "$pve_blob" ] && ssh-add -L 2>/dev/null | awk '{print $2}' | grep -qxF -- "$pve_blob"; then
    pve_ident_opts=(-o IdentitiesOnly=yes)
  fi
fi

info="$(ssh ${pve_ident_opts[@]+"${pve_ident_opts[@]}"} -- "$PVE_HOST" "$PVE_SCRIPT sshinfo $AGENT")" \
  || die "could not get the $AGENT sandbox's address and host key from $PVE_HOST (output above). Not running? Run '$PVE_SCRIPT up $AGENT' on the Proxmox host. A host script older than 'sshinfo'? Update it there (git pull)."
new_ip="$(sed -n 's/^ip=//p' <<<"$info" | head -n 1)"
host_key="$(sed -n 's/^hostkey=//p' <<<"$info" | head -n 1)"
user_key="$(sed -n 's/^userkey=//p' <<<"$info" | head -n 1)"
ssh_user="$(sed -n 's/^user=//p' <<<"$info" | head -n 1)"
key_scope="$(sed -n 's/^keyscope=//p' <<<"$info" | head -n 1)"
[ -n "$new_ip" ] || die "the $AGENT sandbox is not running (no IP). Run '$PVE_SCRIPT up $AGENT' on the Proxmox host first."
[[ "$new_ip" =~ ^[0-9A-Fa-f:.]+$ ]] || die "unexpected IP from '$PVE_SCRIPT sshinfo $AGENT': $new_ip"
key_re='^ssh-ed25519 [A-Za-z0-9+/]+=*$'
[[ "$host_key" =~ $key_re ]] || die "the host returned no valid SSH host key for the $AGENT sandbox"
if [ -n "$ssh_user" ] && ! [[ "$ssh_user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
  die "the host returned an invalid SSH user for the $AGENT sandbox: $ssh_user"
fi
if [ -n "$key_scope" ] && ! [[ "$key_scope" =~ ^(shared|per-agent)$ ]]; then
  die "the host returned an invalid SSH key scope for the $AGENT sandbox: $key_scope"
fi
: "${ssh_user:=root}"
if [ "$key_scope" = per-agent ]; then
  key_name="ai-sandbox-${AGENT}"
  [ -n "$PVE_KEY_EXPLICIT" ] || PVE_KEY="/root/.ai-sandbox/${AGENT}/ssh/ai-sandbox"
else
  key_name="ai-sandbox"
fi
KEY_FILE="$SSH_DIR/$key_name"
note "current sandbox IP: $new_ip"

install -d -m 700 "$SSH_DIR"
TMP_CLEAN=()
trap 'rm -f ${TMP_CLEAN[@]+"${TMP_CLEAN[@]}"}' EXIT

fetch=0
[ -f "$KEY_FILE" ] || fetch=1
if [ "$fetch" = 0 ] && [ -n "$user_key" ] \
   && [ "$(ssh-keygen -y -f "$KEY_FILE" 2>/dev/null | head -n 1 | awk '{print $2}')" != "$(awk '{print $2}' <<<"$user_key")" ]; then
  note "the sandbox key at $KEY_FILE does not match the host's any more; fetching the current one"
  fetch=1
fi
if [ "$fetch" = 1 ]; then
  command -v scp >/dev/null 2>&1 || die "scp not found (install openssh-client)"
  ktmp="$(umask 077 && mktemp "$SSH_DIR/.ai-sandbox-key.XXXXXX")"
  TMP_CLEAN+=("$ktmp")
  chmod 600 "$ktmp"
  scp -q ${pve_ident_opts[@]+"${pve_ident_opts[@]}"} -- "$PVE_HOST:$PVE_KEY" "$ktmp" \
    || die "could not fetch the sandbox key from $PVE_HOST:$PVE_KEY"
  chmod 600 "$ktmp"
  mv -f "$ktmp" "$KEY_FILE"
  note "sandbox key saved at $KEY_FILE (rebuilds reuse it)."
fi
# the host key the Proxmox host read from the container, for this alias only
khtmp="$(umask 077 && mktemp "$SSH_DIR/.known_hosts.XXXXXX")"
TMP_CLEAN+=("$khtmp")
printf '%s %s\n' "$SSH_ALIAS" "$host_key" > "$khtmp"
chmod 600 "$khtmp"
mv -f "$khtmp" "$SSH_DIR/$SSH_ALIAS.known_hosts"

# Rewrite ONLY the managed block: drop any previous managed block for this
# alias (written by this script or another) and any legacy unmarked
# 'Host <alias>' block left by the manual export flow, keep every other
# host entry untouched, then PREPEND a fresh marked block (OpenSSH uses
# first-match-wins, so an earlier Host * cannot disable host-key pinning).
rest="$(umask 077 && mktemp "$SSH_DIR/.config-rest.XXXXXX")"
TMP_CLEAN+=("$rest")
if [ -f "$CONFIG_FILE" ]; then
  if grep -qxF -- "$MARK_END" "$CONFIG_FILE"; then
    awk -v begin="# BEGIN $SSH_ALIAS (managed by " -v end="$MARK_END" -v a="$SSH_ALIAS" '
      index($0, begin) == 1 { inm = 1; next }
      $0 == end { inm = 0; next }
      inm { next }
      inl && tolower($1) ~ /^(host|match)$/ { inl = 0 }
      tolower($1) == "host" && $2 == a && NF == 2 { inl = 1; next }
      inl { next }
      { print }
    ' "$CONFIG_FILE" > "$rest"
  else
    awk -v a="$SSH_ALIAS" '
      inl && tolower($1) ~ /^(host|match)$/ { inl = 0 }
      tolower($1) == "host" && $2 == a && NF == 2 { inl = 1; next }
      inl { next }
      { print }
    ' "$CONFIG_FILE" > "$rest"
  fi
fi
tmp="$(umask 077 && mktemp "$SSH_DIR/.config.XXXXXX")"
TMP_CLEAN+=("$tmp")
{
  printf '%s\n' "$MARK_BEGIN"
  printf 'Host %s\n' "$SSH_ALIAS"
  printf '    HostName %s\n' "$new_ip"
  printf '    User %s\n' "$ssh_user"
  printf '    IdentityFile ~/.ssh/%s\n' "$key_name"
  printf '    IdentitiesOnly yes\n'
  printf '    # host key pinned: the one the Proxmox host read from the container on\n'
  printf '    # the last refresh; a rebuild%ss new key is pinned the same way\n' "'"
  printf '    HostKeyAlias %s\n' "$SSH_ALIAS"
  printf '    UserKnownHostsFile ~/.ssh/%s.known_hosts\n' "$SSH_ALIAS"
  printf '    StrictHostKeyChecking yes\n'
  printf '%s\n' "$MARK_END"
  if [ -s "$rest" ]; then
    echo
    awk 'NF { p = 1 } p' "$rest"
  fi
} > "$tmp"
rm -f "$rest"   # not left to the trap: launch ends in exec, which skips it
chmod 600 "$tmp"
mv -f "$tmp" "$CONFIG_FILE"
note "ssh config updated: Host $SSH_ALIAS -> $new_ip, host key pinned (only the managed block was touched)."

# A just-started sandbox may still be finishing provisioning; wait a bit.
ok=0
for _ in $(seq 1 15); do
  probe && { ok=1; break; }
  sleep 2
done
[ "$ok" = 1 ] || die "ssh $SSH_ALIAS still fails after refresh. Check the network/DHCP, or run '$PVE_SCRIPT status $AGENT' on the Proxmox host."
launch
