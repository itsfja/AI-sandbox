#!/usr/bin/env bash
# ============================================================================
# ai-sandbox.sh — single-use, rebuild-on-demand LXC sandboxes for AI coding
#                 agents on Proxmox VE (Mistral Vibe, Claude Code, Gemini CLI,
#                 Claude Code on DeepSeek, Mistral Vibe on DeepSeek, and any
#                 other agent as a drop-in profile)
#
# Usage:  ai-sandbox.sh <command> [agent]        (or AGENT=<agent> in env)
#
#   up      <agent>  rebuild + start + provision + print SSH line
#   down    <agent>  clobber disk + park a fresh stopped stub (GUI Start-able)
#   purge   <agent>  destroy completely — no stub, gone from the tree
#   reset   <agent>  down then up (fresh rebuild mid-work)
#   status  [agent]  one sandbox, or every ai-sandbox CT when no agent given
#   ssh     <agent> [cmd]  ssh in with the managed key (or run cmd)
#   shell   <agent>  root shell inside the CT (pct enter)
#   ip      <agent>  current IP (empty if not running)
#   sshinfo <agent>  IP, SSH host key and sandbox public key, for desktop
#                    scripts that pin the host key (KEY=value lines)
#   export  <agent>  desktop bundle: keypair + ssh-config (after 'up')
#   agents           list the agent profiles this script knows
#   bake             build a golden template (every agent CLI) in a free slot;
#                    sessions then start as linked clones of it (MODE)
#   timer [on|off]   weekly `bake` via a systemd timer (BAKE_SCHEDULE); no
#                    argument shows its schedule, next run and last result
#   refresh-stub     INTERNAL — re-park a pristine stub onto the new golden
#   update           install main's copy now (previous copy kept as .bak)
#   hook             INTERNAL — called by the PVE hookscript shim (vmid, phase)
#   park-deferred    INTERNAL — run by systemd after a GUI Stop (agent, vmid)
#
# Each agent is its own INSTANCE: own CTID, hostname (ai-sandbox-<agent>),
# MAC, credentials and lock, so several sandboxes can run side by side.
# One SSH keypair serves them all.
#
# Host state lives under $STATE_DIR (default /root/.ai-sandbox):
#   ssh/ai-sandbox[.pub]     sandbox keypair (generated on first build)
#   config.env               optional settings for every instance
#   <agent>/config.env       optional settings for one instance
#   <agent>/secrets.env      the agent's credential (mode 600, never committed)
#   <agent>/mac              retained MAC (generated on first build)
#   <agent>/pristine-stub    "the stopped CT has never booted" (GUI Start gate)
#   <agent>/provisioned      "the running CT finished provisioning" (status)
#   golden/current           CTID of the current golden template (after `bake`)
#   golden/stamp             when it was baked, for which agents, CLI versions
# config.env files hold plain KEY=value lines (never executed). Precedence:
# command-line env > <agent>/config.env > config.env > built-in default.
# Put lasting overrides there: GUI Start/Stop hooks run WITHOUT your shell
# environment, so only the config files reach them.
#
# Design invariants (carried over from mistral-sandbox; README has detail):
#   SINGLE USE      nothing persists between sessions; `up` never resumes
#   GUI-TRAPPED     PVE hookscript: Stop = clobber + fresh stub (a systemd
#                   job, once the Stop task has released the CT), Start =
#                   boot that never-booted stub and provision it. Restart
#                   is unsupported: use Stop, then Start
#   GUARDED         destroy/clobber only CTs carrying our hostname AND tag
#   WORK-GUARDED    teardown refuses to lose unpushed git work; approved
#                   teardowns are rescue-archived with vzdump first
#   HARDENED        default-deny agent config (connectors/MCP/auto-approve)
#                   plus a host-side PVE egress firewall (lan-block)
#   SELF-CHECKING   up/bake sha256-check against main and report drift;
#                   installing it is opt-in (AUTO_UPDATE=on) or `update`
#
# Optional: a `provision.sh` beside this script, or <agent>/provision.sh
# under $STATE_DIR, runs INSIDE the fresh CT after base provisioning.
# ============================================================================

set -euo pipefail

# --------------------------- agent & instance --------------------------------
STATE_DIR="${STATE_DIR:-/root/.ai-sandbox}"
PROFILES_DIR="${STATE_DIR}/profiles"   # drop-in agent profiles: <agent>.sh

die() { echo "error: $*" >&2; exit 1; }

# Files this script reads (config.env) or sources (drop-in profiles) run with
# root's authority, so only root may be able to change them.
is_root_safe() {   # $1 = path; rc 0 when not a symlink, root-owned, and not group/other-writable
  local uid mode
  [ -e "$1" ] && [ ! -L "$1" ] || return 1
  uid="$(stat -c %u "$1" 2>/dev/null)" || return 1
  mode="$(stat -c %a "$1" 2>/dev/null)" || return 1
  [ "$uid" = "0" ] && [[ "$mode" =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 ))
}

require_root_safe() {   # $1 = path
  local mode
  [ ! -L "$1" ] || die "refusing $1: a symlink"
  [ "$(stat -c %u "$1")" = "0" ] || die "refusing $1: not owned by root"
  mode="$(stat -c %a "$1")"
  [[ "$mode" =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 )) \
    || die "refusing $1: group/other-writable"
}

# The value in a KEY=value line: what one pair of quotes holds, or else the
# text up to a comment (a # after a space), without the spaces around it.
# Never expanded. ai-sandbox-remote.sh has the same function: keep them alike.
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

# Read KEY=value lines from a config file WITHOUT executing it. A key already
# set in the environment wins, so command-line overrides beat the file; the
# first file loaded wins over later ones (load the most specific first). A
# script-wide default (script_default, below) counts as unset here.
load_config_file() {   # $1 = path
  local file="$1" line key val REPLY
  [ -e "$file" ] || [ -L "$file" ] || return 0
  [ ! -L "$file" ] || die "refusing $file: a symlink"
  [ -f "$file" ] || die "refusing $file: not a regular file"
  require_root_safe "$file"
  require_root_safe "$(dirname "$file")"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z][A-Z0-9_]*)=(.*)$ ]] \
      || die "bad line in $file: $line"
    key="${BASH_REMATCH[2]}"
    val="${BASH_REMATCH[3]}"
    case "$key" in
      AGENT|STATE_DIR) die "$key cannot be set in $file" ;;
    esac
    config_line_value "$val"
    val="$REPLY"
    # plain assignment, NOT export: pct exec passes the host environment
    # into the CT, and config values have no business leaking in there
    if [[ "${SCRIPT_DEFAULTED:-}" == *" $key "* ]]; then
      printf -v "$key" '%s' "$val"
      SCRIPT_DEFAULTED="${SCRIPT_DEFAULTED/ $key / }"
    elif [ -z "${!key+x}" ]; then
      printf -v "$key" '%s' "$val"
    fi
  done < "$file"
}

valid_agent_name() { [[ "${1:-}" =~ ^[a-z][a-z0-9]{0,15}$ ]]; }
# "golden" is reserved: the baked template is CT hostname ai-sandbox-golden
profile_exists()   { valid_agent_name "$1" && [ "$1" != golden ] && declare -F "profile_${1}_meta" >/dev/null; }

# Resolve AGENT, load its profile metadata and config files, then derive the
# instance defaults. Called once per run, before any instance operation.
select_agent() {   # $1 = agent (may be empty: falls back to $AGENT)
  AGENT="${1:-${AGENT:-}}"
  [ -n "$AGENT" ] || die "no agent given - usage: $0 <command> <agent>; known agents: $(list_profiles)"
  profile_exists "$AGENT" || die "unknown agent '$AGENT'; known agents: $(list_profiles)"
  load_config_file "${STATE_DIR}/${AGENT}/config.env"
  load_config_file "${STATE_DIR}/config.env"
  "profile_${AGENT}_meta"
  apply_defaults
}

list_profiles() {
  declare -F | awk '{print $3}' | sed -n 's/^profile_\([a-z][a-z0-9]*\)_meta$/\1/p' | paste -sd' ' -
}

# --------------------------- drop-in profiles (#12) --------------------------
# $PROFILES_DIR/<agent>.sh adds an agent without editing this script. It is
# SOURCED as root on every run (hooks included), so it is held to more than
# config.env:
#   before source: directory and file root-owned and not group/other-writable,
#     no symlinks, valid unused agent name, valid bash syntax (bash -n).
#   after source (fail closed): it may only ADD functions named
#     profile_<agent>_*, must not redefine any existing function (a built-in
#     profile's, or the script's own, e.g. guard_ct), must not change the
#     script's guarded settings, must provide every required part, and must
#     use a unique CTID >= 100.
# Because post-source checks run after top-level code executes, treat every
# drop-in file as trusted host-root code (which is why REMOTE_PROFILES is off
# by default).
DROPIN_GUARDED_VARS=(
  STATE_DIR PROFILES_DIR FW_DIR PVE_HOST_FW PVE_LXC_DIR SYSTEMD_UNIT_DIR SANDBOX_TAG
  HOOK_VOL_ID HOOK_SNIPPET_DIR STORAGE_CFG LOCK_DIR SHARED_LOCK RAW_URL
  AUTO_UPDATE SSH_KEY_FILE SSH_KEY_SCOPE SSH_PUBKEY FIREWALL FIREWALL_REQUIRE_HOST
  AGENT_HARDEN EGRESS_POLICY EGRESS_ALLOW EGRESS_DENY EGRESS_DNS INGRESS_SSH_ALLOW
  PIDS_MAX SANDBOX_USER SCRIPT_DEFAULTED BUILTIN_PROFILES PATH
  FORCE RESCUE CLOBBER HOOK CT_ENV FW_MARKER
)
PROFILE_PARTS=(meta install verify credentials policy credential_paths)
# Agents that shipped as example drop-ins and are now built in. A leftover
# copy in $PROFILES_DIR is skipped with a warning (never sourced) instead of
# stopping every run, so updating the script does not break a host that
# installed the example.
PROMOTED_DROPINS=" deepseek "

dropin_guarded_snapshot() {
  local v all
  for v in "${DROPIN_GUARDED_VARS[@]}"; do
    all="${v}[*]"   # every element: CT_ENV is an array
    printf '%s=%s:%s\n' "$v" "${!v+set}" "${!all-}"
  done
}

load_dropin_profiles() {
  local dir="$PROFILES_DIR" f name dump_before="" hash_before="" hash_after vars_before fn part bad=""
  local -a fns=() new_fns=()
  # the symlink first: -e follows it, so one that leads nowhere looked like no profiles at all
  [ ! -L "$dir" ] || die "refusing drop-in profiles: $dir is a symlink"
  [ -e "$dir" ] || return 0
  [ -d "$dir" ] || die "refusing drop-in profiles: $dir is not a directory"
  require_root_safe "$dir"
  for f in "$dir"/*.sh; do
    [ -e "$f" ] || continue
    name="${f##*/}"
    name="${name%.sh}"
    if [[ "$PROMOTED_DROPINS" == *" $name "* ]]; then
      echo "warning: ignoring drop-in profile $f: '$name' is built in now; remove the file (rm $f)" >&2
      continue
    fi
    [ ! -L "$f" ] || die "refusing drop-in profile $f: a symlink"
    [ -f "$f" ] || die "refusing drop-in profile $f: not a regular file"
    require_root_safe "$f"
    { valid_agent_name "$name" && [ "$name" != golden ]; } \
      || die "refusing drop-in profile $f: '$name' is not a valid agent name (a lowercase letter, then up to 15 lowercase letters or digits; 'golden' is reserved)"
    ! declare -F "profile_${name}_meta" >/dev/null \
      || die "refusing drop-in profile $f: agent '$name' already exists (built-in)"
    bash -n "$f" 2>/dev/null \
      || die "refusing drop-in profile $f: bash syntax error"
    # Initialize the function baseline lazily once across all drop-ins so
    # multiple drop-ins do not re-dump the entire script twice per file.
    if [ -z "$hash_before" ]; then
      read -r -a fns <<<"$(declare -F | awk '{print $3}' | paste -sd' ' -)"
      dump_before="$(declare -f "${fns[@]}")"
      hash_before="$(printf '%s\n' "$dump_before" | sha256sum | cut -d' ' -f1)"
    fi
    vars_before="$(dropin_guarded_snapshot)"
    # shellcheck source=/dev/null
    source "$f"
    hash_after="$(declare -f "${fns[@]}" | sha256sum | cut -d' ' -f1)"
    if [ "$hash_after" != "$hash_before" ]; then
      # Each function's old text runs from its header to the next header:
      # a heredoc inside a body (deepseek's JSON) can hold a bare "}" line,
      # so the first "}" is not where a function ends.
      for fn in "${fns[@]}"; do
        [ "$(declare -f "$fn")" = "$(awk -v h="$fn () " '/^[^ ]+ \(\) $/ { p = ($0 == h) } p' <<<"$dump_before")" ] || bad="$bad $fn"
      done
      die "refusing drop-in profile $f: it redefines existing function(s):${bad:- (unknown)}"
    fi
    [ "$(dropin_guarded_snapshot)" = "$vars_before" ] \
      || die "refusing drop-in profile $f: it changes the script's own settings (one of ${DROPIN_GUARDED_VARS[*]})"
    new_fns=()
    for fn in $(declare -F | awk '{print $3}'); do
      [[ " ${fns[*]} " == *" $fn "* ]] && continue
      [[ "$fn" == "profile_${name}_"* ]] \
        || die "refusing drop-in profile $f: it defines '$fn'; a drop-in may only define profile_${name}_* functions"
      new_fns+=("$fn")
    done
    for part in "${PROFILE_PARTS[@]}"; do
      declare -F "profile_${name}_${part}" >/dev/null \
        || die "refusing drop-in profile $f: no profile_${name}_${part} (required: ${PROFILE_PARTS[*]})"
    done
    if [ "${#new_fns[@]}" -gt 0 ]; then
      fns+=("${new_fns[@]}")
      dump_before="${dump_before}"$'\n'"$(declare -f "${new_fns[@]}")"
      hash_before="$(printf '%s\n' "$dump_before" | sha256sum | cut -d' ' -f1)"
    fi
  done
  check_profile_ctids
}

# Two agents on one CTID would fight over a container; refuse up front.
check_profile_ctids() {
  local a id seen=" " owner
  for a in $(list_profiles); do
    id="$( "profile_${a}_meta"; echo "${PROFILE_CTID:-}" )"
    [[ "$id" =~ ^[0-9]+$ ]] && [ "$id" -ge 100 ] \
      || die "profile '$a': PROFILE_CTID '${id}' is not a CT ID (100 or more)"
    owner="$(sed -n "s/.* $id=\([a-z0-9]*\) .*/\1/p" <<<"$seen")"
    [ -z "$owner" ] || die "profiles '$owner' and '$a' both use CT $id; give one a different PROFILE_CTID"
    seen="$seen$id=$a "
  done
}

# --------------------------- configuration ---------------------------------
# Instance-independent settings first; per-instance ones in apply_defaults.
# These get their defaults now, before any config.env is read, so that no
# command ever sees one unset. script_default notes each default it fills
# in, and load_config_file replaces a noted default with the file's value,
# so a config.env sets these like any other setting. A value from the
# environment is never noted, so it still beats every file.
SCRIPT_DEFAULTED=" "
script_default() {   # $1 = variable, $2 = its default
  [ -n "${!1:-}" ] && return 0
  printf -v "$1" '%s' "$2"
  SCRIPT_DEFAULTED+="$1 "
}
script_default SANDBOX_TAG ai-sandbox   # ownership tag; guard_ct() enforces it
HOOK_VOL_ID="local:snippets/ai-sandbox-hook.sh"
script_default HOOK_SNIPPET_DIR /var/lib/vz/snippets
script_default AUTO_UPDATE check        # check = up/bake report when main differs; on = also install it; off = never check
script_default RAW_URL https://raw.githubusercontent.com/itsfja/AI-sandbox/main/ai-sandbox.sh
script_default LOCK_DIR /run/ai-sandbox
SHARED_LOCK="${SHARED_LOCK:-}"   # derived in resolve_lock_paths() after config.env loads
script_default STORAGE_CFG /etc/pve/storage.cfg   # storage definitions (content/path lookup)
script_default FW_DIR /etc/pve/firewall           # Proxmox firewall config dir (contains cluster.fw & <CTID>.fw)
PVE_HOST_FW="${PVE_HOST_FW:-}"                    # optional override for node host.fw path
script_default PVE_LXC_DIR /etc/pve/lxc           # this node's CT configs (read directly; see ct_conf)
script_default SYSTEMD_UNIT_DIR /etc/systemd/system   # where `timer on` writes its units
BAKE_UNIT="ai-sandbox-bake"
UNIT_MARKER="# Managed by ai-sandbox.sh (timer on/off) - edits are overwritten"

resolve_lock_paths() {
  SHARED_LOCK="${SHARED_LOCK:-${LOCK_DIR}/ai-sandbox.shared.lock}"
}

apply_defaults() {
  CTID="${CTID:-$PROFILE_CTID}"        # fixed ID per agent = one sandbox per agent
  CTHOST="ai-sandbox-${AGENT}"         # derived, not configurable: the hook maps it back to the agent
  CORES="${CORES:-4}"
  RAM_MB="${RAM_MB:-4096}"
  SWAP_MB="${SWAP_MB:-2048}"
  DISK_GB="${DISK_GB:-40}"
  STORAGE="${STORAGE:-local-lvm}"      # storage for rootfs
  BRIDGE="${BRIDGE:-vmbr0}"
  TEMPLATE="${TEMPLATE:-}"             # empty = auto-pick newest Debian 12 template
  SSH_PUBKEY="${SSH_PUBKEY:-}"         # optional override; empty = managed keypair
  SSH_KEY_SCOPE="${SSH_KEY_SCOPE:-shared}"   # shared | per-agent
  case "$SSH_KEY_SCOPE" in
    shared)    SSH_KEY_FILE="${SSH_KEY_FILE:-${STATE_DIR}/ssh/ai-sandbox}" ;;
    per-agent)
      if [ "$AGENT" = golden ]; then
        SSH_KEY_FILE="${SSH_KEY_FILE:-${STATE_DIR}/ssh/ai-sandbox}"
      else
        SSH_KEY_FILE="${SSH_KEY_FILE:-${STATE_DIR}/${AGENT}/ssh/ai-sandbox}"
      fi ;;
    *) die "invalid SSH_KEY_SCOPE='$SSH_KEY_SCOPE' (expected 'shared' or 'per-agent')" ;;
  esac
  PIDS_MAX="${PIDS_MAX:-512}"          # cgroup2 pids.max per CT (32..65535 or off)
  SANDBOX_USER="${SANDBOX_USER:-root}" # root (default) or an unprivileged Linux user inside the CT (e.g. agent)
  INSTANCE_DIR="${STATE_DIR}/${AGENT}"
  MAC_FILE="${MAC_FILE:-${INSTANCE_DIR}/mac}"
  CT_MAC="${CT_MAC:-}"                 # optional override; empty = managed MAC
  SECRETS_FILE="${SECRETS_FILE:-${INSTANCE_DIR}/secrets.env}"
  HOOK="${HOOK:-on}"                   # on = attach PVE hookscript (GUI trap)
  CLOBBER="${CLOBBER:-discard}"        # discard | zero | off - post-stop rootfs wipe
  EXPORT_DIR="${EXPORT_DIR:-/root/ai-sandbox-export/${AGENT}}"
  resolve_lock_paths
  LOCK_FILE="${LOCK_DIR}/ai-sandbox.${AGENT}.lock"
  GUARD_STAMP="${LOCK_DIR}/ai-sandbox.${AGENT}.workguard-ok"
  STUB_MARKER="${INSTANCE_DIR}/pristine-stub"   # "this stopped CT has never booted"
  PROVISIONED_MARKER="${INSTANCE_DIR}/provisioned"  # "this running CT finished provisioning"
  PARK_UNIT="ai-sandbox-park-${AGENT}-${CTID}"  # transient systemd unit that parks after a GUI Stop
  FORCE="${FORCE:-0}"                  # 1 = skip the work-loss guard prompt (still rescue-archives)
  RESCUE="${RESCUE:-1}"                # 1 = vzdump before an approved guarded teardown
  RESCUE_STORAGE="${RESCUE_STORAGE:-auto}"   # ordered storage IDs; "auto" = first with backup content
  RESCUE_KEEP="${RESCUE_KEEP:-2}"      # rescue archives (made by this script) of this CT to keep; min 1
  AGENT_HARDEN="${AGENT_HARDEN:-on}"   # on = inject the profile's default-deny config
  AGENT_CONNECTORS="${AGENT_CONNECTORS:-off}"     # account/app connectors
  AGENT_MCP="${AGENT_MCP:-off}"                   # MCP servers
  AGENT_AUTO_APPROVE="${AGENT_AUTO_APPROVE:-off}" # auto-approve / YOLO / bypass modes
  FIREWALL="${FIREWALL:-on}"           # on = attach PVE firewall=1 and write per-CT rules
  FIREWALL_REQUIRE_HOST="${FIREWALL_REQUIRE_HOST:-on}"  # on = fail closed if Datacenter/node/pve-firewall is inactive
  EGRESS_POLICY="${EGRESS_POLICY:-lan-block}"     # lan-block | strict | off
  EGRESS_ALLOW="${EGRESS_ALLOW:-}"     # optional comma-separated IP[/CIDR][:PORT[/udp]] allowed outbound
  EGRESS_DENY="${EGRESS_DENY:-}"       # extra CIDRs lan-block drops: your site's PUBLIC IPv6 range(s)
  EGRESS_DNS="${EGRESS_DNS:-}"         # resolver IP(s) that alone get port 53; empty = any address
  INGRESS_SSH_ALLOW="${INGRESS_SSH_ALLOW:-}"      # optional comma-separated IP[/CIDR] allowed inbound to SSH (22)
  MODE="${MODE:-auto}"                 # auto | clone | rebuild - how sessions are built (see spawn_mode)
  TOPUP="${TOPUP:-off}"                # on = re-run the agent's CLI installer on a clone at spawn
  DEEPSEEK_KEY_CHECK="${DEEPSEEK_KEY_CHECK:-on}"  # on = ask DeepSeek at spawn whether it accepts DEEPSEEK_API_KEY
  PROVISION_HOOKS=("$(dirname "$(readlink -f "$0")")/provision.sh" "${INSTANCE_DIR}/provision.sh")
  [[ "$CTID" =~ ^[0-9]+$ ]] && [ "$CTID" -ge 100 ] || die "invalid CTID '$CTID'"
}

# --------------------------- agent profiles ----------------------------------
# A profile is six functions named profile_<agent>_<part> (plus optional
# credentials_hint):
#   meta          set PROFILE_CTID, PROFILE_LABEL, PROFILE_VSCODE_EXT
#   install       print a bash snippet that installs the CLI (runs in the CT
#                 as root, after the base toolchain; /root/.local/bin is on PATH)
#   verify        print the command that proves the CLI works (e.g. --version)
#   credentials   push $SECRETS_FILE into the CT in the agent's native form
#   policy        inject the default-deny config from AGENT_CONNECTORS,
#                 AGENT_MCP and AGENT_AUTO_APPROVE (only when AGENT_HARDEN=on)
#   credential_paths   print the in-CT paths the credential lands at, one per
#                 line; `bake` fails if any of them exists in the golden image
#   credentials_hint   (optional) how to create $SECRETS_FILE, shown when absent
# Helpers for profiles: ct_push_file <src> <dest> <mode>,
# ct_push_stdin <dest> <mode>, bool_word on|off, require_api_key <VAR>,
# install_node22_snippet, json_object <member...>.

# ---- mistral: Mistral Vibe CLI ----------------------------------------------
profile_mistral_meta() {
  PROFILE_CTID=1051
  PROFILE_LABEL="Mistral Vibe CLI"
  PROFILE_VSCODE_EXT="mistralai.mistral-vibe-code"
  PROFILE_SECRET_VAR="MISTRAL_API_KEY"
}

profile_mistral_install() {
  cat <<'EOF'
# current Vibe CLI, fetched at build time into a shared prefix so both root
# and an unprivileged SANDBOX_USER can execute vibe without traversing /root
export UV_INSTALL_DIR=/usr/local/bin
export UV_TOOL_DIR=/opt/uv/tools
export UV_TOOL_BIN_DIR=/usr/local/bin
export UV_PYTHON_INSTALL_DIR=/opt/uv/python
mkdir -p /opt/uv/tools /opt/uv/python
curl -LsSf --proto '=https' --proto-redir '=https' --tlsv1.2 https://mistral.ai/vibe/install.sh | bash
chmod -R a+rX /opt/uv 2>/dev/null || true
# fallback symlinks if upstream installer ignored UV_TOOL_BIN_DIR
[ -x /usr/local/bin/vibe ]     || ln -sf /root/.local/bin/vibe     /usr/local/bin/vibe     2>/dev/null || true
[ -x /usr/local/bin/vibe-acp ] || ln -sf /root/.local/bin/vibe-acp /usr/local/bin/vibe-acp 2>/dev/null || true
EOF
}

profile_mistral_verify() { echo "vibe --version"; }

# secrets.env holds MISTRAL_API_KEY=<key> (a *Vibe* key from chat.mistral.ai,
# Code > Vibe CLI — a Studio key lacks the Vibe Code entitlement) and, for
# DeepSeek's models in Vibe, DEEPSEEK_API_KEY=<key>: either or both (see
# profile_mistral_config). The CLI reads /root/.vibe/.env on startup.
profile_mistral_credentials() {
  local mk ds
  mk="$(secrets_get MISTRAL_API_KEY "$SECRETS_FILE")"
  ds="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  [ -n "$mk" ] || [ -n "$ds" ] \
    || die "no MISTRAL_API_KEY or DEEPSEEK_API_KEY line in $SECRETS_FILE"
  [ -z "$mk" ] || [[ "$mk" =~ ^[A-Za-z0-9_.+/=-]+$ ]] \
    || die "MISTRAL_API_KEY in $SECRETS_FILE has characters a key never contains"
  [ -z "$ds" ] || [[ "$ds" =~ ^[A-Za-z0-9_.+/=-]+$ ]] \
    || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
  {
    [ -z "$mk" ] || printf 'MISTRAL_API_KEY=%s\n' "$mk"
    [ -z "$ds" ] || printf 'DEEPSEEK_API_KEY=%s\n' "$ds"
  } | ct_push_stdin /root/.vibe/.env 600 || return 1
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.vibe/.env)"
  [ -z "$ds" ] || deepseek_key_check "$ds" "DeepSeek's models in Vibe"
  # the DeepSeek models are config.toml settings, which the policy step
  # writes; with AGENT_HARDEN=off it never runs, so they are written here
  [ "$AGENT_HARDEN" = on ] || profile_mistral_config
}

profile_mistral_credential_paths() { echo /root/.vibe/.env; }

profile_mistral_credentials_hint() {
  echo "  create a Vibe key at chat.mistral.ai (Code > Vibe CLI), then run:"
  echo "    printf 'MISTRAL_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
  echo "  (for DeepSeek's models in Vibe, add a DEEPSEEK_API_KEY=<key> line, with or without the Mistral key,"
  echo "   or use the vibedeepseek agent, which starts on DeepSeek)"
}

profile_mistral_policy() {
  profile_mistral_config || return 1
  echo "hardening: injected /root/.vibe/config.toml"
}

# Vibe's /root/.vibe/config.toml: the default-deny settings (AGENT_HARDEN=on)
# and, when secrets.env holds DEEPSEEK_API_KEY, DeepSeek as a second provider
# beside Mistral's own, through DeepSeek's OpenAI-compatible API; /model then
# lists deepseek-v4-pro and deepseek-flash. Vibe reads the key from
# /root/.vibe/.env by the name in api_key_env_var, so it never lands in the
# TOML. Vibe needs usage in streamed replies (DeepSeek sends it) and a context
# size for a model it does not know (DeepSeek's 1M). Vibe starts on VIBE_MODEL
# (config.env) when set; else on deepseek-v4-pro when there is a DeepSeek key
# but no Mistral one, since Vibe asks for a Mistral sign-in only when it starts
# on a Mistral model; else on its own default. With $1 = deepseek (the
# vibedeepseek agent), a DeepSeek key means deepseek-v4-pro, Mistral key or
# not. Nothing to set writes no file.
profile_mistral_config() {   # [$1 = deepseek]
  local ds="" model="${VIBE_MODEL:-}" tmp
  [ -z "$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")" ] || ds=1
  if [ -z "$model" ] && [ -n "$ds" ] \
     && { [ "${1:-}" = deepseek ] || [ -z "$(secrets_get MISTRAL_API_KEY "$SECRETS_FILE")" ]; }; then
    model=deepseek-v4-pro
  fi
  # the TOML string holds a model alias, never anything that could end it
  [ -z "$model" ] || [[ "$model" =~ ^[A-Za-z0-9_.:/-]{1,128}$ ]] \
    || die "invalid VIBE_MODEL '$model' (a Vibe model alias such as deepseek-flash)"
  [ "$AGENT_HARDEN" = on ] || [ -n "$ds$model" ] || return 0
  tmp="$(mktemp)"
  {
    if [ "$AGENT_HARDEN" = on ]; then
      cat <<EOF
# Managed by ai-sandbox.sh — override at build time via AGENT_CONNECTORS /
# AGENT_MCP / AGENT_AUTO_APPROVE, or AGENT_HARDEN=off to skip.
enable_connectors = $(bool_word "$AGENT_CONNECTORS")
enable_mcp = $(bool_word "$AGENT_MCP")
enable_auto_approve = $(bool_word "$AGENT_AUTO_APPROVE")
EOF
    fi
    # top-level keys go before the first [[table]], or TOML files them under it
    [ -z "$model" ] || printf 'active_model = "%s"\n' "$model"
    [ -z "$ds" ] || cat <<'EOF'

# DeepSeek, added by ai-sandbox.sh because secrets.env holds DEEPSEEK_API_KEY
[[providers]]
name = "deepseek"
api_base = "https://api.deepseek.com/v1"
api_key_env_var = "DEEPSEEK_API_KEY"
api_style = "openai"
backend = "generic"

[[models]]
name = "deepseek-v4-pro"
provider = "deepseek"
alias = "deepseek-v4-pro"
max_context_length = 1000000

[[models]]
name = "deepseek-flash"
provider = "deepseek"
alias = "deepseek-flash"
max_context_length = 1000000
EOF
  } > "$tmp"
  ct_push_file "$tmp" /root/.vibe/config.toml 400 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  [ -z "$ds" ] || echo "deepseek: Vibe lists deepseek-v4-pro and deepseek-flash under /model${model:+; it starts on $model}"
  [ -n "$ds" ] || [ -z "$model" ] || echo "vibe: starts on $model"
}

# ---- claude: Claude Code ------------------------------------------------------
profile_claude_meta() {
  PROFILE_CTID=1052
  PROFILE_LABEL="Claude Code"
  PROFILE_VSCODE_EXT="anthropic.claude-code"
  PROFILE_SECRET_VAR="ANTHROPIC_API_KEY"
}

# Native installer: one binary, no Node; the launcher is ~/.local/bin/claude.
# Native installs also update themselves in the background, so a clone's
# Claude Code is at least as new as the bake, usually newer.
profile_claude_install() {
  cat <<'EOF'
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://claude.ai/install.sh | bash
# Install the resolved standalone native binary into /usr/local/bin so both
# root and an unprivileged SANDBOX_USER can execute claude without traversing /root.
if [ -e /root/.local/bin/claude ]; then
  real_claude="$(readlink -f /root/.local/bin/claude 2>/dev/null || true)"
  if [ -f "$real_claude" ]; then
    install -m 755 "$real_claude" /usr/local/bin/claude
  else
    ln -sf /root/.local/bin/claude /usr/local/bin/claude 2>/dev/null || true
  fi
fi
EOF
}

profile_claude_verify() { echo "claude --version"; }

# secrets.env holds ONE of (parsed here, never executed):
#   ANTHROPIC_API_KEY=sk-ant-api...       a Claude Console API key
#   CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat... a subscription token from `claude
#                                         setup-token` (Pro/Max/Team/Enterprise,
#                                         valid one year, model requests only)
# It reaches Claude Code through the `env` block of the user settings file,
# which the CLI and the VS Code extension both read.
profile_claude_credentials() {
  local api oauth key val
  api="$(secrets_get ANTHROPIC_API_KEY "$SECRETS_FILE")"
  oauth="$(secrets_get CLAUDE_CODE_OAUTH_TOKEN "$SECRETS_FILE")"
  [ -n "$api" ] || [ -n "$oauth" ] \
    || die "no ANTHROPIC_API_KEY or CLAUDE_CODE_OAUTH_TOKEN line in $SECRETS_FILE"
  if [ -n "$api" ] && [ -n "$oauth" ]; then
    echo "warning: $SECRETS_FILE sets both; Claude Code uses ANTHROPIC_API_KEY first" >&2
  fi
  for key in ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN; do
    val="$(secrets_get "$key" "$SECRETS_FILE")"
    [ -z "$val" ] || [[ "$val" =~ ^[A-Za-z0-9_.+/=-]+$ ]] \
      || die "$key in $SECRETS_FILE has characters a key or token never contains"
  done
  {
    printf '{\n  "env": {'
    [ -n "$api" ] && printf '\n    "ANTHROPIC_API_KEY": "%s"%s' "$api" "$([ -n "$oauth" ] && echo ,)"
    [ -n "$oauth" ] && printf '\n    "CLAUDE_CODE_OAUTH_TOKEN": "%s"' "$oauth"
    printf '\n  }\n}\n'
  } | ct_push_stdin /root/.claude/settings.json 600 || return 1
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.claude/settings.json env)"
}

profile_claude_credential_paths() { echo /root/.claude/settings.json; }

profile_claude_credentials_hint() {
  echo "  either a Claude Console API key:"
  echo "    printf 'ANTHROPIC_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
  echo "  or your subscription: run 'claude setup-token' anywhere with a browser, then:"
  echo "    printf 'CLAUDE_CODE_OAUTH_TOKEN=<token>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# Managed settings outrank every user/project/--settings value in the CT.
profile_claude_policy() {
  local parts=()
  [ "$AGENT_AUTO_APPROVE" = on ] || parts+=('"permissions": { "disableBypassPermissionsMode": "disable" }' '"disableAutoMode": "disable"')
  [ "$AGENT_CONNECTORS" = on ] || parts+=('"disableClaudeAiConnectors": true')
  [ "$AGENT_MCP" = on ] || parts+=('"allowedMcpServers": []' '"enableAllProjectMcpServers": false')
  json_object "${parts[@]}" | ct_push_stdin /etc/claude-code/managed-settings.json 444 || return 1
  echo "hardening: injected /etc/claude-code/managed-settings.json"
}

# ---- gemini: Gemini CLI --------------------------------------------------------
profile_gemini_meta() {
  PROFILE_CTID=1053
  PROFILE_LABEL="Gemini CLI"
  PROFILE_VSCODE_EXT="google.gemini-cli-vscode-ide-companion"
  PROFILE_SECRET_VAR="GEMINI_API_KEY"
}

# Gemini CLI is an npm package needing Node.js >= 20; Debian 12 ships 18,
# so Node 22 LTS comes from NodeSource (same trust model as the other
# agents' curl | bash installers). It lands in the golden for every agent.
profile_gemini_install() {
  install_node22_snippet
  cat <<'EOF'
npm install -g --no-fund --no-audit @google/gemini-cli
# Gemini CLI loads no .env file in a folder it does not trust, not even
# ~/.gemini/.env (seen on pve1: "must specify GEMINI_API_KEY"). Folder
# trust stays on; this launcher, first on PATH, reads the sandbox's own key
# file, never a project's, then runs the real CLI.
real="$(command -v gemini)"
if [ "$real" != /usr/local/bin/gemini ]; then
  printf '%s\n' '#!/bin/sh' \
    '# ai-sandbox: GEMINI_API_KEY from ~/.gemini/.env, also in untrusted folders' \
    'if [ -r "${HOME:-/root}/.gemini/.env" ]; then' \
    '  if [ -z "${GEMINI_API_KEY:-}" ]; then' \
    '    GEMINI_API_KEY="$(sed -n "s/^GEMINI_API_KEY=//p" "${HOME:-/root}/.gemini/.env" | tail -n 1)"' \
    '    [ -z "$GEMINI_API_KEY" ] || export GEMINI_API_KEY' \
    '  fi' \
    '  if [ -z "${GOOGLE_GEMINI_BASE_URL:-}" ]; then' \
    '    GOOGLE_GEMINI_BASE_URL="$(sed -n "s/^GOOGLE_GEMINI_BASE_URL=//p" "${HOME:-/root}/.gemini/.env" | tail -n 1)"' \
    '    [ -z "$GOOGLE_GEMINI_BASE_URL" ] || export GOOGLE_GEMINI_BASE_URL' \
    '  fi' \
    'fi' \
    "exec $real \"\$@\"" > /usr/local/bin/gemini
  chmod 755 /usr/local/bin/gemini
fi
EOF
}

profile_gemini_verify() { echo "gemini --version"; }

# secrets.env holds GEMINI_API_KEY=<key> (Google AI Studio). It is parsed,
# never executed, and written to ~/.gemini/.env, which the CLI loads unless
# a project has its own .env (the first .env found wins). The user settings
# select API-key auth so the first run does not ask how to sign in.
profile_gemini_credentials() {
  local key
  key="$(require_api_key GEMINI_API_KEY)" || return 1
  printf 'GEMINI_API_KEY=%s\n' "$key" \
    | ct_push_stdin /root/.gemini/.env 600 || return 1
  printf '{\n  "security": { "auth": { "selectedType": "gemini-api-key" } }\n}\n' \
    | ct_push_stdin /root/.gemini/settings.json 600 || return 1
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.gemini/.env)"
}

profile_gemini_credential_paths() { echo /root/.gemini/.env; }

profile_gemini_credentials_hint() {
  echo "  create a key at aistudio.google.com (Get API key), then run:"
  echo "    printf 'GEMINI_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# The system settings file overrides user and project settings.
#   AGENT_AUTO_APPROVE  YOLO mode and "Always allow" (security.* and the
#                       admin secure mode)
#   AGENT_MCP           MCP servers (empty allowlist + admin switch)
#   AGENT_CONNECTORS    extensions, Gemini's add-on mechanism (they can
#                       bundle MCP servers and tools)
profile_gemini_policy() {
  local sec=() adm=() top=() all=()
  if [ "$AGENT_AUTO_APPROVE" != on ]; then
    sec+=('"disableYoloMode": true' '"disableAlwaysAllow": true')
    adm+=('"secureModeEnabled": true')
  fi
  if [ "$AGENT_MCP" != on ]; then
    top+=('"mcp": { "allowed": [] }')
    adm+=('"mcp": { "enabled": false }')
  fi
  if [ "$AGENT_CONNECTORS" != on ]; then
    sec+=('"blockGitExtensions": true')
    adm+=('"extensions": { "enabled": false }')
  fi
  [ "${#sec[@]}" -gt 0 ] && all+=("\"security\": { $(IFS=,; echo "${sec[*]}" | sed 's/,/, /g') }")
  [ "${#adm[@]}" -gt 0 ] && all+=("\"admin\": { $(IFS=,; echo "${adm[*]}" | sed 's/,/, /g') }")
  all+=("${top[@]}")
  json_object "${all[@]}" | ct_push_stdin /etc/gemini-cli/settings.json 444 || return 1
  echo "hardening: injected /etc/gemini-cli/settings.json"
}

# ---- deepseek: Claude Code on DeepSeek ----------------------------------------
# The same Claude Code CLI, policy and VS Code extension as `claude`, in its
# own CT, pointed at DeepSeek's Anthropic-compatible API
# (https://api.deepseek.com/anthropic) with a DeepSeek Platform key; no
# Anthropic account or key is involved. Shipped as the example drop-in
# examples/profiles/deepseek.sh until it became built in.
#
# Models: DeepSeek accepts deepseek-v4-pro and deepseek-flash (and maps
# claude-opus* to the first, other claude* names to the second). By default
# the main model and Claude Code's Opus and Sonnet slots use deepseek-v4-pro,
# the Haiku slot and subagents deepseek-flash. Override them in
# $STATE_DIR/deepseek/config.env:
#   DEEPSEEK_MODEL=deepseek-flash[1m]     # [1m] = Claude Code's 1M-context mode
#   DEEPSEEK_SMALL_MODEL=deepseek-flash
#   DEEPSEEK_CONTEXT_TOKENS / DEEPSEEK_MAX_OUTPUT_TOKENS (plain token counts)
#
# Limits are DeepSeek's, not the sandbox's: prompt caching is ignored (long
# sessions cost more than the token count suggests), MCP fields are ignored
# (MCP is off here anyway), image support depends on the model, and web
# search runs through DeepSeek's own tool, billed as extra tokens. Settings
# follow DeepSeek's docs ("Integrate with Claude Code").
profile_deepseek_meta() {
  PROFILE_CTID=1055
  PROFILE_LABEL="Claude Code on DeepSeek"
  PROFILE_VSCODE_EXT="anthropic.claude-code"
  PROFILE_SECRET_VAR="DEEPSEEK_API_KEY"
}

# Install, verify, policy and the credential path are the built-in claude
# profile's: the native installer, `claude --version`, the managed-settings
# default-deny, and /root/.claude/settings.json. A bake that includes both
# installs Claude Code once.
profile_deepseek_install()          { profile_claude_install; }
profile_deepseek_verify()           { profile_claude_verify; }
profile_deepseek_policy()           { profile_claude_policy; }
profile_deepseek_credential_paths() { profile_claude_credential_paths; }

# secrets.env holds DEEPSEEK_API_KEY=sk-... Parsed, never executed; written
# with the endpoint and model names as the `env` block of the user settings,
# as the claude profile does with an Anthropic key.
profile_deepseek_credentials() {
  local base="https://api.deepseek.com/anthropic" key model small v
  key="$(require_api_key DEEPSEEK_API_KEY)" || return 1
  model="${DEEPSEEK_MODEL:-deepseek-v4-pro}"
  small="${DEEPSEEK_SMALL_MODEL:-deepseek-flash}"
  # Claude Code has no metadata for a non-Anthropic model ID, so it warns that
  # it "assumes a context window of 1m" and defaults max output to 32k. Both
  # are wrong to leave implicit: DeepSeek documents 1M context and 384K output
  # (api-docs.deepseek.com/quick_start/pricing), and Claude Code caps an
  # unresolved ID at 128000 output tokens whatever it is told. Declaring both
  # silences the warning and lifts output 4x.
  ctx="${DEEPSEEK_CONTEXT_TOKENS:-1000000}"
  out="${DEEPSEEK_MAX_OUTPUT_TOKENS:-128000}"
  for v in "$model" "$small"; do
    # names only, so a config value can never break out of the JSON string
    [[ "$v" =~ ^[A-Za-z0-9_.:/-]+(\[1m\])?$ ]] || die "invalid DeepSeek model name '$v'"
  done
  for v in "$ctx" "$out"; do
    [[ "$v" =~ ^[1-9][0-9]{0,8}$ ]] || die "DEEPSEEK_CONTEXT_TOKENS / DEEPSEEK_MAX_OUTPUT_TOKENS must be plain token counts"
  done
  ct_push_stdin /root/.claude/settings.json 600 <<EOF || return 1
{
  "env": {
    "ANTHROPIC_BASE_URL": "$base",
    "ANTHROPIC_AUTH_TOKEN": "$key",
    "ANTHROPIC_MODEL": "$model",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "$model",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "$model",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "$small",
    "CLAUDE_CODE_SUBAGENT_MODEL": "$small",
    "CLAUDE_CODE_MAX_CONTEXT_TOKENS": "$ctx",
    "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "$out"
  }
}
EOF
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.claude/settings.json env; $model / $small via $base)"
  deepseek_key_check "$key"
}

profile_deepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys, then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# ---- DeepSeek key check -------------------------------------------------------
# A key DeepSeek refuses would otherwise show only inside the sandbox, as an
# error in the agent's own window once the build is done. While the
# credentials go in, one read-only call from this host (GET /user/balance,
# which costs nothing) asks DeepSeek: 401 means the key is refused, and
# is_available false means the account's balance can no longer pay for
# requests. Either becomes a warning in the build output, said again after
# "sandbox ready". It never fails the build: an offline host or a DeepSeek
# outage only gets a note. The key reaches curl as a header on stdin, never on
# its command line. DEEPSEEK_KEY_CHECK=off in config.env skips the check.
KEY_WARNINGS=()
key_warning() {   # $1 = message: said now, and again after "sandbox ready"
  KEY_WARNINGS+=("$1")
  printf 'warning: %s\n' "$1"
}
repeat_key_warnings() {
  local w
  for w in "${KEY_WARNINGS[@]}"; do printf 'warning: %s\n' "$w"; done
}
deepseek_key_check() {   # $1 = key, $2 = what fails without it (default: this agent)
  local key="${1%$'\r'}" what="${2:-$PROFILE_LABEL}" out code
  local broke='"is_available"[[:space:]]*:[[:space:]]*false'
  [ "${DEEPSEEK_KEY_CHECK:-on}" != off ] || return 0
  out="$(printf 'Authorization: Bearer %s\n' "$key" \
    | curl -sS --connect-timeout 5 -m 10 -H @- -w '\n%{http_code}' https://api.deepseek.com/user/balance 2>/dev/null)" || true
  code="${out##*$'\n'}"
  case "$code" in
    200)
      if [[ "${out%$'\n'*}" =~ $broke ]]; then
        key_warning "DeepSeek accepts DEEPSEEK_API_KEY, but says its balance cannot pay for requests, so $what will not work until it is topped up at platform.deepseek.com"
      else
        echo "key check: DeepSeek accepts DEEPSEEK_API_KEY"
      fi ;;
    401|403)
      key_warning "DeepSeek rejected DEEPSEEK_API_KEY (HTTP $code), so $what will not work until it is replaced:
  .\\ai-sandbox.ps1 secret $AGENT -Name DEEPSEEK_API_KEY on the desktop (or edit $SECRETS_FILE here), then up again" ;;
    ''|000) echo "note: could not check DEEPSEEK_API_KEY: no answer from api.deepseek.com; the build goes on" ;;
    *)      echo "note: could not check DEEPSEEK_API_KEY: api.deepseek.com answered HTTP $code; the build goes on" ;;
  esac
  return 0
}

# ---- vibedeepseek: Mistral Vibe on DeepSeek -----------------------------------
# The same Vibe CLI, policy and VS Code extension as `mistral`, in its own CT,
# starting on DeepSeek's models through DeepSeek's OpenAI-compatible API with a
# DeepSeek Platform key; no Mistral account or key is involved. /model lists
# deepseek-v4-pro (where Vibe starts) and deepseek-flash; VIBE_MODEL in
# $STATE_DIR/vibedeepseek/config.env picks the start model. Mistral's own
# models are listed too, usable only with a MISTRAL_API_KEY line as well. The
# DeepSeek provider and models are profile_mistral_config's, so the two agents
# always offer the same ones.
profile_vibedeepseek_meta() {
  PROFILE_CTID=1057
  PROFILE_LABEL="Mistral Vibe on DeepSeek"
  PROFILE_VSCODE_EXT="mistralai.mistral-vibe-code"
  PROFILE_SECRET_VAR="DEEPSEEK_API_KEY"
}

# Install, verify and the credential path are the mistral profile's, so a
# bake that includes both installs Vibe once.
profile_vibedeepseek_install()          { profile_mistral_install; }
profile_vibedeepseek_verify()           { profile_mistral_verify; }
profile_vibedeepseek_credential_paths() { profile_mistral_credential_paths; }

# secrets.env holds DEEPSEEK_API_KEY=sk-... (plus optional MISTRAL_API_KEY);
# synthesized from validated keys into /root/.vibe/.env. Without that key Vibe
# would start on Mistral and ask for a Mistral sign-in, so its absence is an error.
profile_vibedeepseek_credentials() {
  local ds mk
  ds="$(require_api_key DEEPSEEK_API_KEY)" || return 1
  mk="$(secrets_get MISTRAL_API_KEY "$SECRETS_FILE")"
  [ -z "$mk" ] || [[ "$mk" =~ ^[A-Za-z0-9_.+/=-]+$ ]] \
    || die "MISTRAL_API_KEY in $SECRETS_FILE has characters a key never contains"
  {
    printf 'DEEPSEEK_API_KEY=%s\n' "$ds"
    [ -z "$mk" ] || printf 'MISTRAL_API_KEY=%s\n' "$mk"
  } | ct_push_stdin /root/.vibe/.env 600 || return 1
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.vibe/.env)"
  deepseek_key_check "$ds"
  # the models are config.toml settings, which the policy step writes; with
  # AGENT_HARDEN=off it never runs, so they are written here
  [ "$AGENT_HARDEN" = on ] || profile_mistral_config deepseek
}

profile_vibedeepseek_policy() {
  profile_mistral_config deepseek || return 1
  echo "hardening: injected /root/.vibe/config.toml"
}

profile_vibedeepseek_credentials_hint() { profile_deepseek_credentials_hint; }

# One KEY=value from a secrets file, parsed like the config files (never
# executed; one pair of surrounding quotes stripped). Empty if absent.
secrets_get() {   # $1 = key, $2 = file
  local line val
  [ -f "$2" ] || return 0
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" "$2" | tail -n1)" || return 0
  val="${line#*=}"
  val="${val%$'\r'}"
  if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
    val="${BASH_REMATCH[1]}"
  fi
  printf '%s' "$val"
}

# Read and validate a required API key from $SECRETS_FILE (or $2).
require_api_key() {   # $1 = VAR_NAME, [$2 = file]
  local var="$1" file="${2:-$SECRETS_FILE}" key
  key="$(secrets_get "$var" "$file")"
  [ -n "$key" ] || die "no $var line in $file"
  [[ "$key" =~ ^[A-Za-z0-9_.+/=-]+$ ]] \
    || die "$var in $file has characters a key never contains"
  printf '%s' "$key"
}

# Emit the shared Node.js 22 LTS install snippet for npm-based profiles.
# shellcheck disable=SC2120  # drop-in profiles (e.g. qwencodedeepseek) pass a minimum major version
install_node22_snippet() {   # [$1 = minimum major version, default 20]
  local min="${1:-20}"
  cat <<EOF
if ! command -v node >/dev/null 2>&1 || [ "\$(node -p 'process.versions.node.split(".")[0]')" -lt $min ]; then
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 nodejs
fi
EOF
}

# Emit a JSON object from pre-formatted `"key": value` member strings.
json_object() {   # "$@" = JSON member strings
  local i n=$#
  echo "{"
  for ((i = 1; i <= n; i++)); do
    printf '  %s%s\n' "${!i}" "$([ "$i" -lt "$n" ] && echo ,)"
  done
  echo "}"
}

# Shared profile helper: rc 0 if $1 refers to the sandbox itself (case-insensitive,
# stripping a trailing DNS root dot).
is_loopback_host() {   # $1 = hostname or IP
  local h="${1,,}"
  h="${h%.}"
  case "$h" in
    localhost|*.localhost|127.*|0.0.0.0|::1|::) return 0 ;;
  esac
  return 1
}

# Shared profile helper: warn when the sandbox firewall will drop traffic to a
# profile's upstream host:port. Base-10 (10#) safe against leading-zero octets.
profile_egress_note() {   # $1 = host, $2 = port, $3 = URL var name, $4 = agent label, [$5 = hostname-note-on-lan-block (0|1)]
  local h="$1" port="$2" url_var="${3:-UPSTREAM_URL}" label="${4:-$AGENT}" host_note="${5:-0}"
  local o1 o2 o3 o4 a e bits n1 n2 n3 n4 b mask private=0
  firewall_active || return 0
  if [[ ! "$h" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    if [ "$EGRESS_POLICY" = strict ]; then
      echo "note: EGRESS_POLICY=strict drops traffic to $h unless its address and port are listed in EGRESS_ALLOW" >&2
    elif [ "$host_note" = 1 ]; then
      echo "note: $url_var uses a name ($h); if it resolves to a LAN address, the sandbox firewall drops it unless EGRESS_ALLOW lists that address and port (ADDRESS:$port)" >&2
    fi
    return 0
  fi
  o1=$((10#${BASH_REMATCH[1]})); o2=$((10#${BASH_REMATCH[2]}))
  o3=$((10#${BASH_REMATCH[3]})); o4=$((10#${BASH_REMATCH[4]}))
  if [ "$o1" -gt 255 ] || [ "$o2" -gt 255 ] || [ "$o3" -gt 255 ] || [ "$o4" -gt 255 ]; then
    return 0
  fi
  a=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
  if [ "$o1" -eq 10 ] || { [ "$o1" -eq 172 ] && [ "$o2" -ge 16 ] && [ "$o2" -le 31 ]; } \
     || { [ "$o1" -eq 192 ] && [ "$o2" -eq 168 ]; } || { [ "$o1" -eq 169 ] && [ "$o2" -eq 254 ]; } \
     || { [ "$o1" -eq 100 ] && [ "$o2" -ge 64 ] && [ "$o2" -le 127 ]; } \
     || [ "$o1" -eq 0 ] || [ "$o1" -ge 224 ]; then
    private=1
  fi
  [ "$EGRESS_POLICY" = strict ] || [ "$private" -eq 1 ] || return 0
  while IFS= read -r e; do
    [[ "$e" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?(:([0-9]{1,5})(/(tcp|udp))?)?$ ]] || continue
    n1=$((10#${BASH_REMATCH[1]})); n2=$((10#${BASH_REMATCH[2]}))
    n3=$((10#${BASH_REMATCH[3]})); n4=$((10#${BASH_REMATCH[4]}))
    bits=$((10#${BASH_REMATCH[6]:-32}))
    if [ "$n1" -gt 255 ] || [ "$n2" -gt 255 ] || [ "$n3" -gt 255 ] || [ "$n4" -gt 255 ] || [ "$bits" -gt 32 ]; then
      continue
    fi
    if [ -n "${BASH_REMATCH[8]}" ]; then
      [ "$((10#${BASH_REMATCH[8]}))" -eq "$port" ] && [ "${BASH_REMATCH[10]:-tcp}" = tcp ] || continue
    fi
    b=$(( (n1 << 24) | (n2 << 16) | (n3 << 8) | n4 ))
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
    [ $(( a & mask )) -eq $(( b & mask )) ] && return 0
  done < <(csv_entries "${EGRESS_ALLOW:-}")
  echo "warning: EGRESS_POLICY=$EGRESS_POLICY drops traffic to $h port $port, so $label cannot reach $url_var." >&2
  echo "  to allow just that port, add EGRESS_ALLOW=$h:$port to ${STATE_DIR}/${AGENT}/config.env, then run: up $AGENT" >&2
}

# --------------------------- helpers ---------------------------------------

ensure_lock_dir() {
  if [ ! -e "$LOCK_DIR" ] && [ ! -L "$LOCK_DIR" ]; then
    install -d -m 700 "$LOCK_DIR" || die "cannot create LOCK_DIR $LOCK_DIR"
  fi
  [ ! -L "$LOCK_DIR" ] || die "refusing LOCK_DIR $LOCK_DIR: a symlink"
  [ -d "$LOCK_DIR" ] || die "refusing LOCK_DIR $LOCK_DIR: not a directory"
  require_root_safe "$LOCK_DIR"
}

pid_is_ancestor() {   # $1 = candidate ancestor PID, [$2 = starting PID (default $$)]
  local target="$1" cur="${2:-$$}" s ppid depth=0
  local -a stat_fields=()
  [[ "$target" =~ ^[0-9]+$ && "$cur" =~ ^[0-9]+$ ]] || return 1
  while [ "$cur" -gt 1 ] && [ "$depth" -lt 64 ]; do
    [ "$cur" = "$target" ] && return 0
    s="$(cat "/proc/$cur/stat" 2>/dev/null)" || return 1
    s="${s##*) }"
    read -r -a stat_fields <<<"$s"
    ppid="${stat_fields[1]:-}"
    [[ "$ppid" =~ ^[0-9]+$ ]] && [ "$ppid" != "$cur" ] || return 1
    cur="$ppid"
    depth=$((depth + 1))
  done
  [ "$cur" = "$target" ]
}

lock_write_holder() {   # $1 = operation/phase; caller holds exclusive flock on fd 9
  local start
  start="$(proc_start "$$")" || start="0"
  printf '%s %s %s\n' "$$" "$start" "${1:-op}" > "$LOCK_FILE"
}

lock_or_die() {   # [$1 = op name]
  ensure_lock_dir
  [ ! -L "$LOCK_FILE" ] || die "refusing $LOCK_FILE: a symlink"
  exec 9<>"$LOCK_FILE"
  if flock -n 9; then
    lock_write_holder "${1:-op}"
    return 0
  fi
  park_job_active && die "the $AGENT sandbox is still being parked after a GUI Stop (unit $PARK_UNIT); wait a minute and retry. Progress: journalctl -u $PARK_UNIT"
  die "another ai-sandbox operation is running on the $AGENT sandbox (serial per agent)"
}

# Hook phases fire from INSIDE the pct call of the operation that already
# holds the serial lock: `up` runs `pct start` (pre-start and post-start
# fire under up's lock), `down`/`purge` run `pct stop` (post-stop fires
# under theirs), a GUI Start/Stop runs under nobody's.
# For pre-start/post-start, require the lock holder to be a verified live
# ANCESTOR of this hook running a lifecycle operation. For post-stop,
# Proxmox runs lxc-pve-poststop-hook from lxc-start under PID 1
# (pve-container@<CTID>.service), not as a child of `pct stop`, so allow
# passthrough whenever a live, start-time-verified lifecycle operation
# already owns teardown/parking. An unrelated lock holder (e.g. `export`)
# must NEVER bypass pre-start checks or skip post-stop parking.
hook_lock() {   # $1 = phase; rc 0 = lock acquired (do the work), rc 1 = passthrough
  local phase="$1" hpid="" hstart="" hop="" now=""
  ensure_lock_dir
  [ ! -L "$LOCK_FILE" ] || die "refusing $LOCK_FILE: a symlink"
  exec 9<>"$LOCK_FILE"
  if flock -n 9; then
    lock_write_holder "hook-${phase}"
    return 0
  fi
  read -r hpid hstart hop < "$LOCK_FILE" 2>/dev/null || true
  if [[ "$hpid" =~ ^[0-9]+$ && "$hstart" =~ ^[0-9]+$ ]]; then
    now="$(proc_start "$hpid" 2>/dev/null)" || now=""
    case "$hop" in
      up|down|purge|park|bake|refresh-stub)
        if [ "$now" = "$hstart" ] && { [ "$phase" = post-stop ] || pid_is_ancestor "$hpid" "$$"; }; then
          echo "ai-sandbox: $AGENT operation in progress - $phase hook passthrough" >&2
          return 1
        fi ;;
    esac
  fi
  if [ "$phase" = pre-start ]; then
    die "pre-start: another ai-sandbox operation (${hop:-unknown}, pid ${hpid:-?}) holds the $AGENT lock; retry once it finishes"
  fi
  flock -w 300 9 || die "$phase: timed out waiting for the $AGENT lock (held by ${hop:-unknown}, pid ${hpid:-?})"
  lock_write_holder "hook-${phase}"
  return 0
}

# Self-check: the script is installed by hand (curl one-liner), so local
# copies drift silently — bugs fixed on main keep biting a stale host
# copy (that is literally how #10 went undetected). Design:
#   * `up` and `bake` compare the running script's sha256 with main's
#     (RAW_URL); status/ip/shell and every GUI hook stay network-free.
#   * AUTO_UPDATE=check (default): a difference is reported, and nothing
#     is installed. Installing is your decision: an automatic install
#     would run whatever reaches main (a bad merge, a stolen token) as
#     root on every host at its next build, unreviewed.
#   * AUTO_UPDATE=on (opt-in): install the current copy (bash -n
#     validated, previous copy kept as $0.bak, atomic mv: a concurrently
#     running instance keeps executing the old inode undisturbed) and
#     re-exec ONCE (AI_SANDBOX_SELF_UPDATED guard), so the build that
#     noticed the drift runs current code. Hand edits are overwritten
#     (they land in the .bak). Even then, the GUI pre-start hook never
#     fetches or installs anything.
#   * the check never blocks: an unreachable URL, a timeout, or a
#     fetched file that fails bash -n all degrade to a warning and the
#     current script proceeds.
#   * AUTO_UPDATE=off: no check at all. The `update` subcommand installs
#     main's copy on demand, whatever AUTO_UPDATE says.

fetch_current_script() {   # $1 = dest path, $2 = curl timeout (s)
  [[ "$RAW_URL" == https://* ]] || return 1
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 --max-filesize 2097152 -m "${2:-15}" "$RAW_URL" > "$1" 2>/dev/null \
    && [ -s "$1" ] && bash -n "$1"
}

install_current_script() {   # $1 = temp file holding the new script (in dirname $self); echoes backup path
  local self new mode
  self="$(readlink -f "$0")"
  new="$1"
  resolve_lock_paths
  ensure_lock_dir
  [ ! -L "$SHARED_LOCK" ] || die "refusing $SHARED_LOCK: a symlink"
  exec 8<>"$SHARED_LOCK"
  flock -w 120 8 || die "timed out waiting for shared lock $SHARED_LOCK"
  if [ -L "${self}.bak" ]; then
    flock -u 8; exec 8>&-
    die "refusing ${self}.bak: a symlink"
  fi
  mode="$(stat -c %a "$self")"
  cp -a --remove-destination "$self" "${self}.bak"
  chmod "$mode" "$new"
  mv -f "$new" "$self"
  flock -u 8
  exec 8>&-
  echo "${self}.bak"
}

# A copy inside a git checkout is updated with `git pull`: self-update
# would rewrite a tracked file and leave a .bak beside it, so a later pull
# conflicts. Detected by a .git entry in the script's directory or above
# (no dependency on git being installed on the host).
script_git_checkout() {   # echoes the checkout root, rc 0 when inside one
  local d
  d="$(dirname "$(readlink -f "$0")")"
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    [ -e "$d/.git" ] && { echo "$d"; return 0; }
    d="$(dirname "$d")"
  done
  return 1
}

self_check() {   # "$@" = full original argv; reports drift, or (AUTO_UPDATE=on) installs + re-execs once
  case "$AUTO_UPDATE" in
    check|on) ;;
    off) return 0 ;;
    *) echo "warning: AUTO_UPDATE='$AUTO_UPDATE' is not check, on or off; treating it as off" >&2; return 0 ;;
  esac
  [ -z "${AI_SANDBOX_SELF_UPDATED:-}" ] || return 0
  local repo
  if repo="$(script_git_checkout)"; then
    echo "self-check: skipped - running from the git checkout at $repo (update it with git pull)"
    return 0
  fi
  local self self_dir tmp bak
  self="$(readlink -f "$0")"
  self_dir="$(dirname "$self")"
  tmp="$(mktemp "${self_dir}/.ai-sandbox.update.XXXXXX" 2>/dev/null)" || { echo "self-check: mktemp failed - skipping" >&2; return 0; }
  if ! fetch_current_script "$tmp" 15; then
    rm -f "$tmp"
    echo "self-check: could not fetch/validate $RAW_URL - continuing with the current script" >&2
    return 0
  fi
  if [ "$(sha256sum "$self" | awk '{print $1}')" = "$(sha256sum "$tmp" | awk '{print $1}')" ]; then
    rm -f "$tmp"
    return 0
  fi
  if [ "$AUTO_UPDATE" != "on" ]; then
    rm -f "$tmp"
    echo "self-check: this copy differs from main ($RAW_URL); nothing was installed." >&2
    echo "  review what changed on main, then run: $0 update   (AUTO_UPDATE=off silences this check)" >&2
    return 0
  fi
  bak="$(install_current_script "$tmp")" || { rm -f "$tmp"; return 1; }
  echo "self-update: local script was stale - installed the current copy from main"
  echo "  (previous copy: $bak); re-running on the new script"
  export AI_SANDBOX_SELF_UPDATED=1
  exec "$self" "$@"
}

# Permanent, script-managed SSH keypair, retained on the HOST across
# rebuilds (same pattern as the credential store). Generated once on the
# first `up`; the public half is injected into every fresh CT. The private
# key never leaves the host and never enters any repository.
# With SSH_PUBKEY set, the override is used and no key is generated.
ensure_ssh_key() {
  if [ -n "$SSH_PUBKEY" ]; then
    [ -f "$SSH_PUBKEY" ] || die "no SSH public key at $SSH_PUBKEY (set SSH_PUBKEY)"
    SSH_KEY_FILE=""
    return 0
  fi
  if [ ! -f "$SSH_KEY_FILE" ]; then
    mkdir -p "$(dirname "$SSH_KEY_FILE")"
    chmod 700 "$(dirname "$SSH_KEY_FILE")"
    ssh-keygen -t ed25519 -N "" -C "ai-sandbox" -f "$SSH_KEY_FILE" >/dev/null
    echo "generated sandbox keypair (retained on host): $SSH_KEY_FILE"
  fi
  chmod 600 "$SSH_KEY_FILE"
  SSH_PUBKEY="${SSH_KEY_FILE}.pub"
}

# Permanent, script-managed MAC, retained on the HOST across rebuilds
# (same pattern as the keypair). Without a pinned hwaddr, every recreate
# would get a fresh random MAC from PVE, which silently breaks DHCP
# reservations. Generated once on the first build; pinned on every
# recreate. With CT_MAC set, the override is used and none is generated.
ensure_mac() {
  [ -n "$CT_MAC" ] && return 0
  if [ -s "$MAC_FILE" ]; then
    CT_MAC="$(cat "$MAC_FILE")"
  else
    # locally administered unicast (02:xx:xx:xx:xx:xx), otherwise random
    CT_MAC="02:$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n' | sed 's/../&:/g;s/:$//')"
    mkdir -p "$(dirname "$MAC_FILE")"
    printf '%s\n' "$CT_MAC" > "$MAC_FILE"
    chmod 600 "$MAC_FILE"
    echo "generated sandbox MAC (retained on host): $CT_MAC"
  fi
  echo "$CT_MAC" | grep -Eq '^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$' \
    || die "invalid MAC '$CT_MAC' in $MAC_FILE - delete the file or set CT_MAC"
}

# Auto-deploy the PVE hookscript shim (idempotent). The shim only forwards
# (vmid, phase) to this script's internal `hook` subcommand.
ensure_hook_snippet() {
  [ "$HOOK" = "on" ] || return 0
  local self dest tmp
  self="$(readlink -f "$0")"
  mkdir -p "$HOOK_SNIPPET_DIR"
  dest="${HOOK_SNIPPET_DIR}/ai-sandbox-hook.sh"
  [ ! -L "$dest" ] || die "refusing $dest: a symlink"
  tmp="$(mktemp "${HOOK_SNIPPET_DIR}/.ai-sandbox-hook.XXXXXX")"
  if ! printf '#!/usr/bin/env bash\n# ai-sandbox PVE hookscript shim - auto-generated, safe to overwrite\n# one shim serves every agent instance; the script maps vmid -> agent\nvmid="$1"; phase="$2"\nexec %q hook "$vmid" "$phase"\n' \
    "$self" > "$tmp"; then
    rm -f "$tmp"
    die "failed to write hook snippet $dest"
  fi
  chmod 755 "$tmp"
  mv -f "$tmp" "$dest"
}

# Setup shared by every instance (keypair, template download, hook shim),
# serialised across instances with a SHORT blocking lock: per-agent locks
# let two agents build in parallel, but they must not race the first-ever
# keypair generation or the same template download. Holds no pct calls,
# so a hook phase can never wait on it from inside its own operation.
shared_setup() {
  resolve_lock_paths
  ensure_lock_dir
  [ ! -L "$SHARED_LOCK" ] || die "refusing $SHARED_LOCK: a symlink"
  exec 8<>"$SHARED_LOCK"
  flock -w 900 8 || die "timed out waiting for shared setup lock $SHARED_LOCK"
  ensure_ssh_key
  ensure_hook_snippet
  flock -u 8
  exec 8>&-
}

# Run a command inside the CT with a fixed, clean root environment.
# `pct exec` (lxc-attach) passes the CALLER's environment into the CT:
# from a shell that is your HOME/LANG/exported overrides, from a PVE
# hookscript it is almost nothing (no HOME - the Vibe installer dies on
# that under set -u). Either way builds would differ by how they were
# started; env -i makes CLI `up` and GUI Start provision identically.
CT_ENV=(env -i HOME=/root USER=root LOGNAME=root SHELL=/bin/bash TERM=dumb
  LANG=C.UTF-8 PATH=/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin)
ct_run() { ct_attach "$CTID" "${CT_ENV[@]}" "$@"; }

# Text from inside a sandbox on its way to your terminal: tabs, newlines and
# printable ASCII; every other byte becomes "?". That includes all of UTF-8:
# U+009B (bytes c2 9b) starts an escape sequence just as ESC [ does.
printable() { LC_ALL=C tr -c '\11\12\40-\176' '?'; }

# Stream stdin into a file inside the CT as root:root with the given mode,
# creating the destination directory. Streams through `lxc-attach` (stdin)
# rather than `pct push`: push takes the CT's config lock, which Proxmox
# holds for the whole Start task — post-start hook included — so a push
# from GUI-Start provisioning times out. Parent directories use 0755 when
# the target file grants group/other read or execute bits outside /root and
# /home (so _geminiproxy and non-root SANDBOX_USER can traverse /usr/local/lib
# and /etc/<agent>), and 0700 for private files. The file itself is always
# created under umask 077 before chmod so secrets are never briefly readable.
ct_push_stdin() {   # $1 = CT dest path, $2 = octal mode (content on stdin)
  ct_run sh -c '
    d="$(dirname "$1")"
    case "$2" in
      *[14567]|*[14567]?)
        case "$1" in
          /root/*|/home/*) ( umask 077 && mkdir -p "$d" ) ;;
          *) ( umask 022 && mkdir -p "$d" ) ;;
        esac ;;
      *) ( umask 077 && mkdir -p "$d" ) ;;
    esac
    umask 077 && cat > "$1" && chown root:root "$1" && chmod "$2" "$1"
  ' sh "$1" "$2"
}

ct_push_file() {   # $1 = host src, $2 = CT dest path, $3 = octal mode
  ct_push_stdin "$2" "$3" < "$1"
}

template_auto() {
  pveam update >/dev/null 2>&1 || true
  local t
  t="$(pveam available --section system 2>/dev/null \
       | awk '/debian-12-standard/ {print $2}' | tail -n1)"
  [ -n "$t" ] || die "no debian-12 template found; set TEMPLATE manually"
  # download if not already present. The >&2 is load-bearing: this function
  # is consumed via TEMPLATE="$(template_auto)", and pveam download prints
  # its whole verbose progress (downloading/wget/checksum) to stdout —
  # without the redirect that log is captured into TEMPLATE and pct create
  # rejects the oversized ostemplate ("value may only be 255 characters
  # long"). stderr passes through $(...) to the terminal, so the progress
  # stays visible live.
  pveam list local 2>/dev/null | grep -q "${t##*/}" || pveam download local "$t" >&2 \
    || die "could not download the Debian template $t (output above); try again, or set TEMPLATE"
  echo "local:vztmpl/${t##*/}"
}

# Read-only queries go around `pct`: every pct call loads Proxmox's Perl
# libraries, about 2.5 s each on pve1 (an `up` made ~25 of them). Reads use
# what pct itself uses underneath: the config file, lxc-info, lxc-attach.
# Anything that CHANGES a CT (create/clone/set/start/stop/destroy/template)
# still goes through pct, for Proxmox's locking and bookkeeping.
ct_conf() {   # $1 = CTID; prints its current config (no snapshot/pending sections); rc 1 if absent
  local f="${PVE_LXC_DIR}/${1}.conf"
  [ -f "$f" ] || return 1
  awk '/^\[/ {exit} {print}' "$f"
}

ct_list() {   # CTIDs configured on this node
  local f
  for f in "$PVE_LXC_DIR"/*.conf; do
    [ -e "$f" ] || continue
    f="${f##*/}"; f="${f%.conf}"
    [[ "$f" =~ ^[0-9]+$ ]] && echo "$f"
  done
  return 0
}

ct_id_running() {   # $1 = CTID; lxc's view, as pct status uses (mid-Stop it still runs)
  case "$(lxc-info -n "$1" -sH 2>/dev/null)" in
    ''|STOPPED) return 1 ;;
  esac
  return 0
}

ct_attach() {   # $1 = CTID, then the command; like `pct exec`, minus the Perl start-up
  local id="$1"
  shift
  lxc-attach -n "$id" --clear-env -- "$@"
}

ct_exists()  { [ -f "${PVE_LXC_DIR}/${CTID}.conf" ]; }
ct_running() { ct_id_running "$CTID"; }

ct_net0() {   # $1 = CTID, $2 = key (hwaddr, bridge); that setting of its net0
  ct_conf "$1" | awk -v key="$2=" '
    /^net0:/ {
      sub(/^net0: */, "")
      n = split($0, part, ",")
      for (i = 1; i <= n; i++) if (index(part[i], key) == 1) { print substr(part[i], length(key) + 1); exit }
    }'
}

# The sandbox's address, as the host sees it: lxc-info reads the kernel's
# list, and nothing inside the container is run. But the sandbox's root
# decides what is in that list, so it could name another machine's address
# (and copy that machine's public SSH host key) to have you log in there
# instead. So an address is used only if a sandbox could be reached at it,
# it is not this host's own, and the bridge does not already know it as
# another machine's, going by the MAC pinned on the CT. One the host has not
# talked to yet is in no table, and is taken as reported.
sandbox_ip_for() {   # $1 = vmid; prints the address, or nothing
  local ip mac bridge
  mac="$(ct_net0 "$1" hwaddr)" || true
  bridge="$(ct_net0 "$1" bridge)" || true
  while IFS= read -r ip; do
    ip="${ip%$'\r'}"
    [[ "$ip" != */* ]] && validate_cidr_or_ip "$ip" && is_routable_ip "$ip" || continue
    ip_belongs_to_ct "$1" "$ip" "${mac,,}" "$bridge" || continue
    printf '%s' "$ip"
    return 0
  done < <(lxc-info -n "$1" -iH 2>/dev/null | head -n 16)
  return 0
}

# rc 1 for loopback, unspecified, link-local, multicast and reserved
# addresses. An IPv6 address whose first group is 0 is loopback,
# unspecified, or an IPv4 address in disguise (::ffff:127.0.0.1).
is_routable_ip() {   # $1 = a bare IP that validate_cidr_or_ip accepted
  local g
  if [[ "$1" == *:* ]]; then
    g=$((16#0${1%%:*}))
    (( g != 0 && (g & 0xffc0) != 0xfe80 && (g & 0xff00) != 0xff00 )) || return 1
    return 0
  fi
  case "$1" in 0.*|127.*|169.254.*|22[4-9].*|2[345][0-9].*) return 1 ;; esac
}

ip_belongs_to_ct() {   # $1 = vmid, $2 = IP, $3 = its MAC, $4 = its bridge; says why not
  local seen try
  if [[ "$(ip route get "$2" 2>/dev/null)" == local\ * ]]; then
    echo "warning: CT $1 reports $2, which is this host's own address: not using it" >&2
    return 1
  fi
  [ -n "$3" ] && [ -n "$4" ] || return 0
  for try in 1 2; do
    seen="$(ip neigh show to "$2" dev "$4" 2>/dev/null \
      | awk '{for (i = 1; i < NF; i++) if ($i == "lladdr") {print tolower($(i + 1)); exit}}')" || true
    [ -n "$seen" ] && [ "$seen" != "$3" ] || return 0
    # perhaps an old entry, from when the address was another machine's: a
    # packet makes the kernel ask again (within about ten seconds)
    [ "$try" = 2 ] || ping -c 1 -W 1 "$2" >/dev/null 2>&1 || true
  done
  echo "warning: CT $1 reports $2, but on $4 that address answers from $seen, not from the sandbox ($3): not using it. If the address has only just moved to the sandbox, try again in ten seconds" >&2
  return 1
}

sandbox_ip() { sandbox_ip_for "$CTID"; }

# Block device of a volume: lvm/lvmthin from storage.cfg's vgname (instant),
# anything else through pvesm (Perl, slow).
volid_dev() {   # $1 = <storage>:<volume>
  local store="${1%%:*}" vol="${1#*:}" vg
  case "$(storage_type "$store")" in
    lvm|lvmthin)
      vg="$(storage_cfg_value "$store" vgname)"
      [ -n "$vg" ] && { echo "/dev/${vg}/${vol}"; return 0; } ;;
  esac
  pvesm path "$1" 2>/dev/null
}

# The Debian template is only needed for a full build (rebuild, bake);
# looking it up costs several pveam (Perl) calls and a network refresh.
ensure_template() {
  [ -n "$TEMPLATE" ] && return 0
  resolve_lock_paths
  ensure_lock_dir
  [ ! -L "$SHARED_LOCK" ] || die "refusing $SHARED_LOCK: a symlink"
  exec 8<>"$SHARED_LOCK"
  flock -w 900 8 || die "timed out waiting for shared setup lock $SHARED_LOCK"
  TEMPLATE="$(template_auto)"
  flock -u 8
  exec 8>&-
}

wait_for_ip() {
  local ip=""
  for _ in $(seq 1 45); do
    ip="$(sandbox_ip 2>/dev/null)"
    [ -n "$ip" ] && { echo "$ip"; return 0; }
    sleep 2
  done
  sandbox_ip >/dev/null   # an address it would not use: say why, once
  return 1
}

# --------------------------- work-loss guard ----------------------------------
# "Disposable" must never silently mean "destroys your unpushed commits".
# Every teardown that kills a RUNNING sandbox (up / down / purge, GUI Stop
# or Restart via the hookscript) first scans it for git repos holding work
# that exists nowhere outside the CT: modified or staged files, meaningful
# new files, or commits not on any remote. Findings abort the teardown —
# interactive default-No confirm, fail-closed when unattended — unless
# FORCE=1. A pass is stamped in $LOCK_DIR: the hookscript's pre-stop runs as a
# separate PVE process WITHOUT the caller's environment, so the stamp is
# the only way it can know the guard already checked (or got a yes) for
# the operation whose own pct stop / vzdump fired it. The stamp names that
# operation's PID and counts only while that process is alive: once the
# operation ends (or dies), the next teardown checks again, so a pass made
# by `up` against the OLD container never waves through a `down` of the
# new one. destroy_sandbox also removes it once the container is gone.

# Tool caches are never work, so repos under node_modules, .cache or .tmp
# are skipped: the Codex VS Code extension, for one, keeps a local-only
# plugin repo in ~/.codex/.tmp/plugins, which would stop every rebuild.
# Git refuses a repo another user owns ("detected dubious ownership")
# unless safe.directory allows it: with that error discarded, such a repo
# looked clean. Git honours -c safe.directory from 2.38 (Debian 12 has 2.39).
# Comparing files can run commands the repo's own config names (a clean
# filter), and under /home that config may be an unprivileged agent's
# (SANDBOX_USER). So there git runs as whoever owns that home directory,
# which only root can change, and as root only in /root: this goes by what
# the CT looks like, because a GUI Stop does not know the SANDBOX_USER you
# gave `up`. Hooks, fsmonitor, pagers and external protocols are off, no
# global or system git config is read, each call is bounded by a timeout,
# and a repo or a scan that could not be checked is a finding, not a pass.
sandbox_work_findings() {   # echoes findings for a running CT; empty = clean
  ct_running || return 0
  local out rc=0
  out="$(ct_run bash -c '
    command -v git >/dev/null 2>&1 || exit 0
    root_home="$1" homes="$2" limit=()
    command -v timeout >/dev/null 2>&1 && limit=(timeout -k 5 10)
    git_safe() {
      "${limit[@]}" "${run_as[@]}" \
        env HOME="$home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        git --no-optional-locks \
          -c safe.directory="*" \
          -c core.fsmonitor=false \
          -c core.hooksPath=/dev/null \
          -c core.pager=cat \
          -c core.sshCommand=false \
          -c protocol.ext.allow=never \
          "$@"
    }
    find "$root_home" "$homes" -maxdepth 4 \( -name node_modules -o -name .cache -o -name .tmp \) -prune \
      -o \( -type d -o -type f \) -name .git -print0 2>/dev/null |
    while IFS= read -r -d "" g; do
      repo="${g%/.git}" home="$root_home" owner="0 0" run_as=()
      safe_repo="$(printf "%s" "$repo" | LC_ALL=C tr -c "[:print:]" "?")"
      if [[ "$repo" == "$homes"/* ]]; then
        home="${repo#"$homes"/}"
        home="$homes/${home%%/*}"
        owner="$(stat -c "%u %g" "$home" 2>/dev/null)"
        [ "${owner%% *}" != 0 ] || owner="$(stat -c "%u %g" "$g" 2>/dev/null)"
      fi
      case "$owner" in
        "0 "*) ;;
        [1-9]*" "[0-9]*) run_as=(setpriv --reuid="${owner% *}" --regid="${owner#* }" --clear-groups --no-new-privs --) ;;
        *) printf "  %s: cannot tell whose it is, so it was not checked\n" "$safe_repo"; continue ;;
      esac
      cd "$repo" 2>/dev/null || { printf "  %s: cannot enter directory, so it was not checked\n" "$safe_repo"; continue; }
      if ! status_out="$(git_safe status --porcelain 2>/dev/null)"; then
        printf "  %s: git cannot read it, so it was not checked\n" "$safe_repo"
        continue
      fi
      dirty="$(printf "%s\n" "$status_out" | grep -cvE "^(\?\?|$)")" || true
      new="$(printf "%s\n" "$status_out" | grep "^??" |
        grep -cvE "(\.pytest_cache|__pycache__|node_modules|\.venv|\.mypy_cache|\.ruff_cache|/dist/|/build/|\.DS_Store)")" || true
      # --all is every ref, the stash and a detached HEAD; 0 when there is no commit yet
      if ! unpushed="$(git_safe rev-list --count --all --not --remotes 2>/dev/null)"; then
        printf "  %s: git cannot count its commits, so it was not checked\n" "$safe_repo"
        continue
      fi
      [ "${dirty:-0}" -gt 0 ] || [ "${new:-0}" -gt 0 ] ||
        [ "${unpushed:-0}" -gt 0 ] || continue
      printf "  %s: %s modified, %s new, %s unpushed\n" \
        "$safe_repo" "${dirty:-0}" "${new:-0}" "${unpushed:-0}"
    done
  ' work-scan /root /home </dev/null 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '  CT %s: work-guard scan failed (exit %s); refusing to assume clean\n' "$CTID" "$rc"
    return 0
  fi
  [ -n "$out" ] && printf '%s\n' "$out" | printable
  return 0
}

storage_cfg_value() {   # $1 = storage name, $2 = key (content|path) from $STORAGE_CFG
  awk -v s="$1" -v key="$2" '
    /^[A-Za-z0-9]+: / { sec = ($2 == s) }
    sec && $1 == key { print $2; exit }
  ' "$STORAGE_CFG" 2>/dev/null
}

rescue_storage_autodetect() {   # first non-local storage with backup content; local fallback
  # Detection happens in $STORAGE_CFG: pvesm status prints no Content
  # column, so it cannot tell which storages accept backups. Prefer the
  # first non-local storage with backup content; fall back to local
  # (archives share the host boot disk) with the caveat logged.
  local pick
  pick="$(awk '
    /^[A-Za-z0-9]+: / { name = $2 }
    name && $1 == "content" && $2 ~ /(^|,)backup(,|$)/ {
      if (name != "local" && !printed) { print name; printed = 1 }
      if (name == "local") fallback = 1
    }
    END { if (!printed && fallback) print "local" }
  ' "$STORAGE_CFG" 2>/dev/null)"
  if [ -z "$pick" ]; then
    return 1
  fi
  if [ "$pick" = "local" ]; then
    echo "rescue: only 'local' has backup content; archives share the host boot disk" >&2
  fi
  echo "$pick"
}

rescue_storage() {   # rescue backup storage: ordered preference list of IDs / "auto"
  local list="${RESCUE_STORAGE:-auto}" candidate contents pick
  local -a candidates=()
  IFS=',' read -r -a candidates <<<"$list"
  for candidate in "${candidates[@]}"; do
    candidate="$(printf '%s' "$candidate" | tr -d ' \t')"
    [ -n "$candidate" ] || continue
    if [ "$candidate" = "auto" ]; then
      pick="$(rescue_storage_autodetect)"
      if [ -n "$pick" ]; then
        echo "$pick"
        return 0
      fi
      echo "rescue: 'auto' found no storage with backup content in $STORAGE_CFG" >&2
      continue
    fi
    contents="$(storage_cfg_value "$candidate" content)"
    case ",${contents}," in
      *",backup,"*)
        echo "$candidate"
        return 0
        ;;
    esac
    echo "rescue: '$candidate' has no backup content ($STORAGE_CFG says '${contents:-nothing}'), skipping" >&2
  done
  echo "rescue: no usable storage in RESCUE_STORAGE='$list'; use an ordered list of storage IDs with backup content, or add 'auto'" >&2
  return 1
}

rescue_archive() {   # vzdump the CT to rescue storage before an approved teardown
  [ "$RESCUE" = "1" ] || {
    echo "rescue: RESCUE=0 - proceeding without an archive" >&2
    return 0
  }
  ct_exists || return 0
  local storage out archive p home homes
  local -a exclude_args=()
  # Root's credential files can have a copy in any home directory the CT has,
  # whatever SANDBOX_USER says now: a GUI Stop, or a later `down`, does not
  # know the value that `up` was given. They are excluded by name, because
  # in vzdump's patterns a * matches "/" too: /home/*/.npmrc would also keep
  # a project's own .npmrc out of the archive. The * is for when the CT does
  # not answer with a few plain user names.
  homes="$(ct_run find /home -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null)" || homes=""
  if grep -qvE '^[a-z_][a-z0-9_-]{0,31}$' <<<"$homes" || [ "$(wc -l <<<"$homes")" -gt 20 ]; then
    homes='*'
  fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    exclude_args+=(--exclude-path "$p")
    [[ "$p" == /root/* ]] || continue
    while IFS= read -r home; do
      exclude_args+=(--exclude-path "/home/${home}/${p#/root/}")
    done <<<"$homes"
  done < <(
    printf '%s\n' /root/.ssh/authorized_keys '/etc/ssh/ssh_host_*' \
      /root/.netrc /root/.git-credentials /root/.npmrc
    if declare -F "profile_${AGENT}_credential_paths" >/dev/null 2>&1; then
      "profile_${AGENT}_credential_paths"
    fi
  )
  storage="$(rescue_storage)" || return 1
  echo "rescue: archiving CT $CTID to '$storage' before teardown (credentials excluded) ..."
  if ! out="$(vzdump "$CTID" --mode stop --storage "$storage" --compress zstd "${exclude_args[@]}" 2>&1)"; then
    echo "$out" >&2
    echo "rescue: vzdump failed - nothing was destroyed" >&2
    return 1
  fi
  archive="$(printf '%s\n' "$out" | sed -n "s/.*creating vzdump archive '\([^']*\)'.*/\1/p" | head -n 1)"
  echo "rescue: archive created${archive:+: $archive}"
  # retention: only archives this rescue made count, never another backup
  # of the CT (yours share the vzdump-lxc-<CTID>-* names). PBS storage
  # (no archive file) manages its own retention.
  [ -n "$archive" ] && [ -f "$archive" ] || return 0
  rescue_prune "$archive"
}

# Rescue archives are listed, oldest first, in $INSTANCE_DIR/rescue-archives;
# keep the newest RESCUE_KEEP (at least the one just made) and delete older
# ones with their .log and .notes. A listed archive that is gone or that you
# protected in the GUI (.protected) leaves the list and is never deleted;
# a line that is not a vzdump archive of this CT is dropped unread.
RESCUE_LIST_NAME="rescue-archives"
rescue_prune() {   # $1 = the archive just made
  local list="${INSTANCE_DIR}/${RESCUE_LIST_NAME}" keep="$RESCUE_KEEP" f drop
  local -a live=() kept=()
  [[ "$keep" =~ ^[0-9]+$ ]] && [ "$keep" -ge 1 ] || keep=1
  rescue_listed "$1" || return 0
  mkdir -p "$INSTANCE_DIR"
  printf '%s\n' "$1" >> "$list"
  while IFS= read -r f; do
    rescue_listed "$f" && [ -f "$f" ] && [ ! -e "$f.protected" ] || continue
    live+=("$f")
  done < <(awk 'NF && !seen[$0]++' "$list")
  drop=$(( ${#live[@]} - keep ))
  for f in "${live[@]}"; do
    if [ "$drop" -gt 0 ]; then
      rm -f "$f" "${f%.tar.*}.log" "$f.notes"
      echo "rescue: pruned old rescue archive $(basename "$f")"
      drop=$((drop - 1))
    else
      kept+=("$f")
    fi
  done
  printf '%s\n' "${kept[@]}" > "$list.tmp" && mv -f "$list.tmp" "$list"
}
rescue_listed() {   # $1 = path; a vzdump archive of this CT, in a dump directory
  case "$1" in
    */dump/vzdump-lxc-"$CTID"-*.tar.*) [[ "$1" != *..* ]] && [[ "$1" != *$'\n'* ]] ;;
    *) return 1 ;;
  esac
}

# A pass counts only for the operation that made it, and for as long as
# that operation runs: a rescue backup to slow storage can take far longer
# than any fixed window, and the teardown's own stop comes after it. The
# stamp names the process by its PID ($$: the script's own PID, also inside
# subshells) and its start time, so a later process that is given the same
# PID never matches. destroy_sandbox removes it once the CT is gone.
proc_start() {   # $1 = PID; that process's start time (field 22 of /proc/<PID>/stat)
  local s
  local -a stat_fields
  s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
  s="${s##*) }"   # field 2, the command name, may contain spaces: count from its ")"
  read -r -a stat_fields <<<"$s"
  [[ "${stat_fields[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "${stat_fields[19]}"
}
guard_stamp_write() {
  local start tmp
  is_root_safe "$LOCK_DIR" || ensure_lock_dir
  [ ! -L "$GUARD_STAMP" ] || die "refusing $GUARD_STAMP: a symlink"
  start="$(proc_start "$$")" || start=""
  tmp="$(mktemp "${LOCK_DIR}/.workguard.XXXXXX" 2>/dev/null)" || return 0
  chmod 600 "$tmp" 2>/dev/null || true
  if printf '%s %s\n' "$$" "$start" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$GUARD_STAMP" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
}
clear_guard_stamp() { [ ! -L "$GUARD_STAMP" ] && rm -f "$GUARD_STAMP" 2>/dev/null || true; }

guard_stamp_ok() {   # true while the process that passed the guard still runs
  local pid="" start="" now
  is_root_safe "$LOCK_DIR" || return 1
  [ -f "$GUARD_STAMP" ] && is_root_safe "$GUARD_STAMP" || return 1
  read -r pid start 2>/dev/null < "$GUARD_STAMP" || return 1
  [[ "$pid" =~ ^[0-9]+$ && "$start" =~ ^[0-9]+$ ]] || return 1
  now="$(proc_start "$pid")" || return 1
  [ "$now" = "$start" ]
}

work_guard() {   # $1 = teardown label (up|down|purge|pre-stop); fail-closed
  local findings ans label="${1:-teardown}"
  if guard_stamp_ok; then
    return 0
  fi
  findings="$(sandbox_work_findings)"
  if [ -z "$findings" ]; then
    guard_stamp_write
    return 0
  fi
  echo "work guard ($label): the sandbox holds work that exists nowhere else:" >&2
  echo "$findings" >&2
  if [ "$FORCE" = "1" ]; then
    echo "work guard ($label): FORCE=1 - rescue-archiving, then proceeding" >&2
  elif [ -t 0 ] && [ -t 1 ]; then
    read -r -p "tearing it down loses it. Rescue-archive it first, then proceed? [y/N] " ans
    case "$ans" in
      y | Y | yes | Yes | YES) ;;
      *)
        echo "aborted: push or extract the work, or re-run with FORCE=1" >&2
        return 1
        ;;
    esac
  else
    echo "no terminal attached: aborting $label (push/extract, or FORCE=1)" >&2
    return 1
  fi
  # Approval given. Stamp BEFORE vzdump: its stop-mode stop triggers the
  # pre-stop hook, which must see this operation's pass to let the backup's
  # stop through, and so must the teardown's own stop once the backup is done.
  guard_stamp_write
  if ! rescue_archive; then
    clear_guard_stamp
    die "work guard: rescue archive failed - nothing was destroyed. Fix backup storage (RESCUE_STORAGE), or RESCUE=0 to destroy without an archive"
  fi
  return 0
}

# Ownership interlock: EVERY destructive operation must pass this gate.
# The sandbox is identified by BOTH the sandbox hostname AND the ownership
# tag on the CT config. A same-ID collision — some other system squatting
# on $CTID by design or by operator error — aborts loudly instead of being
# destroyed. Pre-tagging sandboxes are recognized (and healed) only when
# they also carry this script's managed hookscript.
# Proxmox separates CT tags with semicolons (and accepts commas or spaces).
# Exact literal match: grep -w treats '-' as a word boundary, so a tag like
# 'not-ai-sandbox' or 'ai-sandbox-prod' would wrongly match 'ai-sandbox'.
ct_has_tag() {   # $1 = tags string, $2 = exact tag
  [[ ";${1//[,[:space:]]/;};" == *";${2};"* ]]
}

# read-only is for the hook phases: Proxmox holds the CT's config lock there,
# so a `pct set` would wait for that lock until it timed out.
guard_ct() {   # [$1 = read-only: never write the missing tag]
  ct_exists || return 0
  local cfg hostname tags
  cfg="$(ct_conf "$CTID")"
  hostname="$(awk '/^hostname:/ {print $2}' <<<"$cfg")"
  tags="$(sed -n 's/^tags:[[:space:]]*//p' <<<"$cfg")"   # all of it: spaces separate tags too
  if [ "$hostname" = "$CTHOST" ] && ct_has_tag "$tags" "$SANDBOX_TAG"; then
    return 0
  fi
  # legacy sandbox from before tagging: our hostname AND our hookscript
  if [ "$hostname" = "$CTHOST" ] && grep -q "^hookscript: ${HOOK_VOL_ID}$" <<<"$cfg"; then
    if [ "${1:-}" = read-only ]; then
      echo "guard: untagged legacy sandbox found - the next '$0 up $AGENT' or 'down $AGENT' tags CT $CTID as '$SANDBOX_TAG'"
      return 0
    fi
    echo "guard: untagged legacy sandbox found - tagging CT $CTID as '$SANDBOX_TAG'"
    pct set "$CTID" --tags "${tags:+${tags};}${SANDBOX_TAG}"
    return 0
  fi
  die "refusing to touch CT $CTID: it is not this script's sandbox (hostname '$hostname', tags '${tags:-none}'; expected hostname '$CTHOST' with tag '$SANDBOX_TAG'). If that CT is something else, move it or set CTID to a free ID; only if you are CERTAIN it is an old sandbox, tag it manually: pct set $CTID --tags $SANDBOX_TAG"
}

destroy_sandbox() {
  guard_ct   # ownership interlock: never destroy a CT that is not ours
  work_guard destroy || die "work guard: refusing to destroy CT $CTID"
  clear_stub_marker   # whatever comes next is not the parked stub
  clear_provisioned
  if ct_exists; then
    ct_running && pct stop "$CTID"
    clobber_disk
    pct destroy "$CTID" --purge
    echo "destroyed CT $CTID"
  fi
  clear_guard_stamp   # the pass was for the CT just destroyed; a new one gets its own check
}

# --------------------------- connector & egress hardening --------------------
# Isolating compute/filesystem does not contain information flow if outbound
# connectors are enabled or if the CT can probe/reach internal LAN services.
# Layer 1 (in-CT guardrail): the agent profile's default-deny config,
# disabling connectors, MCP servers, and auto-approve by default.
# Layer 2 (host boundary): Proxmox per-CT firewall ruleset enforced on the
# hypervisor bridge — outside container root control.

FW_MARKER="# ai-sandbox managed firewall"

validate_on_off() {   # $1 = var name, $2 = value
  case "$2" in
    on|off) return 0 ;;
    *) die "invalid $1='$2' (expected 'on' or 'off')" ;;
  esac
}

validate_cidr_or_ip() {   # $1 = token; strict IPv4/IPv6 or CIDR validation (blocks .fw rule injection)
  local token="$1" addr prefix o left right g count=0
  local -a groups=()
  # Full-string regex (rejects newlines, whitespace, comments, and metacharacters)
  [[ "$token" =~ ^[0-9A-Fa-f.:/]+$ ]] || return 1
  if [[ "$token" == *.* ]]; then
    # IPv4 or IPv4/prefix
    if [[ "$token" == */* ]]; then
      addr="${token%%/*}"
      prefix="${token#*/}"
      [[ "$prefix" =~ ^(0|[1-9][0-9]?)$ ]] && [ "$prefix" -le 32 ] || return 1
    else
      addr="$token"
    fi
    [[ "$addr" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
      [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] && [ "$o" -le 255 ] || return 1
    done
    return 0
  elif [[ "$token" == *:* ]]; then
    # IPv6 or IPv6/prefix
    if [[ "$token" == */* ]]; then
      addr="${token%%/*}"
      prefix="${token#*/}"
      [[ "$prefix" =~ ^(0|[1-9][0-9]{0,2})$ ]] && [ "$prefix" -le 128 ] || return 1
    else
      addr="$token"
    fi
    # Require valid hex groups (1-4 hex digits), no :::, at most one ::,
    # no leading/trailing single ':', and exact group bounds (8 without ::, <=7 with ::)
    [[ "$addr" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$addr" != *:::* ]] || return 1
    [[ ! "$addr" =~ ^:([^:]|$) ]] || return 1
    [[ ! "$addr" =~ (^|[^:]):$ ]] || return 1
    if [[ "$addr" == *::* ]]; then
      left="${addr%%::*}"
      right="${addr#*::}"
      [[ "$right" != *::* ]] || return 1
      for o in "$left" "$right"; do
        [ -n "$o" ] || continue
        IFS=':' read -r -a groups <<<"$o"
        for g in "${groups[@]}"; do
          [[ "$g" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
          count=$((count + 1))
        done
      done
      [ "$count" -le 7 ] || return 1
    else
      IFS=':' read -r -a groups <<<"$addr"
      [ "${#groups[@]}" -eq 8 ] || return 1
      for g in "${groups[@]}"; do
        [[ "$g" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
      done
    fi
    return 0
  fi
  return 1
}

# An EGRESS_ALLOW entry: an address or CIDR (every port), or one narrowed
# to a single port: IPv4 ADDR[/PREFIX]:PORT[/tcp|/udp], IPv6 in brackets,
# [ADDR[/PREFIX]]:PORT[/tcp|/udp]. An unbracketed IPv6 entry is always an
# address. Prints "ADDR PORT PROTO" (PORT and PROTO empty for every port);
# fails on anything else, so nothing but a validated token reaches a .fw.
parse_allow_entry() {   # $1 = entry
  local e="$1" addr port="" proto=""
  if [[ "$e" =~ ^\[([0-9A-Fa-f:/]+)\]:([0-9]{1,5})(/(tcp|udp))?$ ]]; then
    addr="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"; proto="${BASH_REMATCH[4]:-tcp}"
    [[ "$addr" == *:* ]] || return 1   # brackets hold an IPv6 address
  elif [[ "$e" =~ ^([0-9./]+):([0-9]{1,5})(/(tcp|udp))?$ ]]; then
    addr="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"; proto="${BASH_REMATCH[4]:-tcp}"
    [[ "$addr" == *.* ]] || return 1
  else
    addr="$e"
  fi
  validate_cidr_or_ip "$addr" || return 1
  if [ -n "$port" ]; then
    port="$((10#$port))"
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
  fi
  printf '%s %s %s\n' "$addr" "$port" "$proto"
}

validate_hardening_config() {
  validate_on_off AGENT_HARDEN "$AGENT_HARDEN"
  validate_on_off AGENT_CONNECTORS "$AGENT_CONNECTORS"
  validate_on_off AGENT_MCP "$AGENT_MCP"
  validate_on_off AGENT_AUTO_APPROVE "$AGENT_AUTO_APPROVE"
  validate_on_off FIREWALL "$FIREWALL"
  validate_on_off FIREWALL_REQUIRE_HOST "$FIREWALL_REQUIRE_HOST"
  case "$EGRESS_POLICY" in
    lan-block|strict|off) ;;
    *) die "invalid EGRESS_POLICY='$EGRESS_POLICY' (expected 'lan-block', 'strict', or 'off')" ;;
  esac
  local var entry
  local -a entries=()
  for var in EGRESS_ALLOW EGRESS_DENY INGRESS_SSH_ALLOW; do
    [ -n "${!var}" ] || continue
    [[ "${!var}" != *$'\n'* ]] || die "invalid newline in $var"
    IFS=',' read -r -a entries <<<"${!var}"
    for entry in "${entries[@]}"; do
      entry="$(printf '%s' "$entry" | tr -d ' \t')"
      [ -n "$entry" ] || continue
      if [ "$var" = EGRESS_ALLOW ]; then
        parse_allow_entry "$entry" >/dev/null \
          || die "invalid entry '$entry' in EGRESS_ALLOW (expected IP or IP/CIDR, optionally with :PORT or :PORT/udp; IPv6 with a port in brackets, e.g. [2001:db8::5]:8080)"
      else
        validate_cidr_or_ip "$entry" || die "invalid IP/CIDR '$entry' in $var"
      fi
    done
  done
  [[ "$EGRESS_DNS" != *$'\n'* ]] || die "invalid newline in EGRESS_DNS"
  while IFS= read -r entry; do
    [[ "$entry" != */* ]] && validate_cidr_or_ip "$entry" \
      || die "invalid entry '$entry' in EGRESS_DNS (expected a resolver's IP address, e.g. 192.168.3.1)"
  done < <(csv_entries "$EGRESS_DNS")
  case "$SSH_KEY_SCOPE" in
    shared|per-agent) ;;
    *) die "invalid SSH_KEY_SCOPE='$SSH_KEY_SCOPE' (expected 'shared' or 'per-agent')" ;;
  esac
  if [ "$PIDS_MAX" != off ]; then
    [[ "$PIDS_MAX" =~ ^[1-9][0-9]{1,4}$ ]] && [ "$PIDS_MAX" -ge 32 ] && [ "$PIDS_MAX" -le 65535 ] \
      || die "invalid PIDS_MAX='$PIDS_MAX' (expected 'off' or an integer from 32 to 65535)"
  fi
  case "$CLOBBER" in
    discard|zero|off) ;;
    *) die "invalid CLOBBER='$CLOBBER' (expected 'discard', 'zero', or 'off')" ;;
  esac
  if [ "$SANDBOX_USER" != root ]; then
    [[ "$SANDBOX_USER" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] && [ "$SANDBOX_USER" != nobody ] \
      || die "invalid SANDBOX_USER='$SANDBOX_USER' (expected 'root' or a lowercase Linux username like 'agent')"
  fi
}

csv_entries() {   # $1 = comma-separated list; prints one trimmed entry per line (never globs)
  local entry
  local -a parts=()
  [ -n "${1:-}" ] || return 0
  IFS=',' read -r -a parts <<<"$1"
  for entry in "${parts[@]}"; do
    entry="$(printf '%s' "$entry" | tr -d ' \t')"
    [ -n "$entry" ] && printf '%s\n' "$entry"
  done
}

bool_word() {   # on|off -> true|false (valid in TOML and JSON alike)
  [ "$1" = "on" ] && echo "true" || echo "false"
}

firewall_active() {
  [ "$FIREWALL" = "on" ] && [ "$EGRESS_POLICY" != "off" ]
}

datacenter_firewall_enabled() {
  local cluster_fw="${FW_DIR}/cluster.fw"
  [ -f "$cluster_fw" ] || return 1
  awk '
    /^\[/ { in_opt = ($0 ~ /^\[OPTIONS\][[:space:]]*$/); next }
    in_opt && /^[[:space:]]*enable:[[:space:]]*1([[:space:]]*(#.*)?)?$/ { found = 1; exit }
    END { exit(found ? 0 : 1) }
  ' "$cluster_fw" 2>/dev/null
}

node_host_fw_path() {
  if [ -n "${PVE_HOST_FW:-}" ]; then
    printf '%s\n' "$PVE_HOST_FW"
  elif [ "$FW_DIR" = "/etc/pve/firewall" ]; then
    printf '/etc/pve/nodes/%s/host.fw\n' "$(hostname -s 2>/dev/null || hostname)"
  else
    printf '%s/host.fw\n' "$FW_DIR"
  fi
}

# In Proxmox VE, the node firewall defaults to enabled unless host.fw sets enable: 0.
node_firewall_enabled() {
  local host_fw
  host_fw="$(node_host_fw_path)"
  [ -f "$host_fw" ] || return 0
  ! awk '
    /^\[/ { in_opt = ($0 ~ /^\[OPTIONS\][[:space:]]*$/); next }
    in_opt && /^[[:space:]]*enable:[[:space:]]*0([[:space:]]*(#.*)?)?$/ { disabled = 1; exit }
    END { exit(disabled ? 0 : 1) }
  ' "$host_fw" 2>/dev/null
}

pve_firewall_service_name() {
  if systemctl is-active --quiet pve-firewall.service 2>/dev/null; then
    echo "pve-firewall.service"
  elif systemctl is-active --quiet proxmox-firewall.service 2>/dev/null; then
    echo "proxmox-firewall.service"
  fi
}

pve_firewall_service_active() {
  [ -n "$(pve_firewall_service_name)" ]
}

# lan-block's built-in ranges are all private; a sandbox holding a PUBLIC
# IPv6 address can reach your LAN devices' public IPv6 addresses unless
# EGRESS_DENY lists your site's range. Warn when that gap is open.
warn_public_ipv6() {
  [ "$FIREWALL" = "on" ] && [ "$EGRESS_POLICY" = "lan-block" ] || return 0
  [ -z "$EGRESS_DENY" ] || return 0
  local addrs first suggest=""
  addrs="$(ct_run ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | sort -u)"
  [ -n "$addrs" ] || return 0
  first="$(head -n1 <<<"$addrs")"
  [[ "$first" =~ ^([0-9a-fA-F]{1,4}:[0-9a-fA-F]{1,4}:[0-9a-fA-F]{1,4}): ]] && suggest="${BASH_REMATCH[1]}::/48"
  echo "warning: the $AGENT sandbox has public IPv6 address(es):"
  sed 's/^/    /' <<<"$addrs"
  echo "  lan-block only drops private ranges, so your LAN devices' public IPv6 addresses are reachable."
  echo "  set your site's delegated prefix in ${STATE_DIR}/config.env, e.g.:"
  echo "    EGRESS_DENY=${suggest:-<your ISP-delegated IPv6 prefix>}"
}

# DNS is port 53, TCP and UDP. Without EGRESS_DNS it is open to every
# address: under strict, a way out for more than lookups; under lan-block,
# port 53 remains open to every LAN address. With EGRESS_DNS, a sandbox whose
# resolv.conf names another resolver can look nothing up, so say so before
# provisioning needs it. Both are said again after "sandbox ready".
egress_dns_unlisted() {   # echoes the sandbox's resolvers EGRESS_DNS does not list
  local ns
  while read -r ns; do
    case "$ns" in 127.*|::1) continue ;; esac   # a local stub forwards elsewhere
    grep -qixF -- "$ns" <<<"$(csv_entries "$EGRESS_DNS")" || printf ' %s' "$ns"
  done < <(ct_run cat /etc/resolv.conf 2>/dev/null | awk '$1 == "nameserver" {print $2}')
}
warn_egress_dns() {
  firewall_active || return 0
  if [ -z "$EGRESS_DNS" ]; then
    if [ "$EGRESS_POLICY" = strict ]; then
      key_warning "EGRESS_POLICY=strict still lets the $AGENT sandbox reach port 53 (TCP and UDP) on ANY address, a way out for more than DNS lookups: set EGRESS_DNS to your resolver(s) in ${STATE_DIR}/config.env"
    elif [ "$EGRESS_POLICY" = lan-block ]; then
      key_warning "EGRESS_POLICY=lan-block without EGRESS_DNS lets the $AGENT sandbox reach port 53 (TCP and UDP) on every LAN address: set EGRESS_DNS to your resolver(s) in ${STATE_DIR}/config.env"
    fi
    return 0
  fi
  local missing
  missing="$(egress_dns_unlisted)"
  # DHCP may still be writing resolv.conf just after the address came up
  [ -z "$missing" ] || { sleep 3; missing="$(egress_dns_unlisted)"; }
  [ -z "$missing" ] || key_warning "the $AGENT sandbox looks names up through${missing}, which EGRESS_DNS (${EGRESS_DNS}) does not list, so the firewall drops those lookups: add the address(es) to EGRESS_DNS in ${STATE_DIR}/config.env"
}

warn_datacenter_firewall() {
  firewall_active || return 0
  if ! datacenter_firewall_enabled; then
    echo "warning: Proxmox Datacenter firewall is disabled (${FW_DIR}/cluster.fw) - per-CT egress rules in ${FW_DIR}/${CTID}.fw are NOT enforced yet." >&2
    echo "  to enable safely: ensure host SSH (22) & PVE UI (8006) access, then set Datacenter > Firewall > Options > Firewall: Yes." >&2
  fi
  if ! node_firewall_enabled; then
    echo "warning: Proxmox node firewall is disabled ($(node_host_fw_path)) - per-CT egress rules in ${FW_DIR}/${CTID}.fw are NOT enforced." >&2
  fi
  if ! pve_firewall_service_active; then
    echo "warning: pve-firewall.service is not active - per-CT egress rules in ${FW_DIR}/${CTID}.fw are NOT enforced." >&2
  fi
}

render_firewall_rules() {
  local policy_out="ACCEPT"
  [ "$EGRESS_POLICY" = "strict" ] && policy_out="DROP"
  cat <<EOF
${FW_MARKER} (CT ${CTID}, EGRESS_POLICY=${EGRESS_POLICY})
[OPTIONS]
enable: 1
dhcp: 1
ndp: 1
policy_in: DROP
policy_out: ${policy_out}

[RULES]
EOF
  local src
  if [ -n "$INGRESS_SSH_ALLOW" ]; then
    while IFS= read -r src; do
      validate_cidr_or_ip "$src" || continue
      printf 'IN ACCEPT -source %s -p tcp -dport 22 -log nolog # sandbox SSH (INGRESS_SSH_ALLOW)\n' "$src"
    done < <(csv_entries "$INGRESS_SSH_ALLOW")
  else
    echo 'IN ACCEPT -p tcp -dport 22 -log nolog # sandbox SSH'
  fi
  local dns
  if [ -n "$EGRESS_DNS" ]; then
    while IFS= read -r dns; do
      validate_cidr_or_ip "$dns" || continue   # validated already; never pass anything else
      printf 'OUT ACCEPT -dest %s -p udp -dport 53 -log nolog # DNS (UDP), EGRESS_DNS\n' "$dns"
      printf 'OUT ACCEPT -dest %s -p tcp -dport 53 -log nolog # DNS (TCP), EGRESS_DNS\n' "$dns"
    done < <(csv_entries "$EGRESS_DNS")
  else
    echo 'OUT ACCEPT -p udp -dport 53 -log nolog # DNS (UDP)'
    echo 'OUT ACCEPT -p tcp -dport 53 -log nolog # DNS (TCP)'
  fi
  local allow a p pr
  while IFS= read -r allow; do
    read -r a p pr < <(parse_allow_entry "$allow") || continue   # validated already; never pass anything else
    if [ -n "$p" ]; then
      printf 'OUT ACCEPT -dest %s -p %s -dport %s -log nolog # EGRESS_ALLOW\n' "$a" "$pr" "$p"
    else
      printf 'OUT ACCEPT -dest %s -log nolog # EGRESS_ALLOW (every port)\n' "$a"
    fi
  done < <(csv_entries "$EGRESS_ALLOW")
  if [ "$EGRESS_POLICY" = "lan-block" ]; then
    # Your LAN is not only RFC1918: with native IPv6, every device also has
    # a PUBLIC address in the ISP-delegated prefix, which no private-range
    # rule matches. EGRESS_DENY carries that range (e.g. your /48).
    local entry
    while IFS= read -r entry; do
      printf 'OUT DROP -dest %s -log nolog # EGRESS_DENY (site range)\n' "$entry"
    done < <(csv_entries "$EGRESS_DENY")
    cat <<'EOF'
OUT DROP -dest 0.0.0.0/8 -log nolog # block unspecified / this-network
OUT DROP -dest 10.0.0.0/8 -log nolog # block RFC1918 LAN
OUT DROP -dest 172.16.0.0/12 -log nolog # block RFC1918 LAN
OUT DROP -dest 192.168.0.0/16 -log nolog # block RFC1918 LAN
OUT DROP -dest 169.254.0.0/16 -log nolog # block link-local / metadata
OUT DROP -dest 100.64.0.0/10 -log nolog # block CGNAT
OUT DROP -dest 198.18.0.0/15 -log nolog # block RFC 2544 benchmark range (some LANs and VPNs use it)
OUT DROP -dest 224.0.0.0/4 -log nolog # block LAN multicast (mDNS, SSDP, LLMNR)
OUT DROP -dest 240.0.0.0/4 -log nolog # block reserved IPv4 range
OUT DROP -dest 255.255.255.255 -log nolog # block LAN broadcast (dhcp: 1 allows DHCP)
OUT DROP -dest fc00::/7 -log nolog # block IPv6 ULA
OUT DROP -dest fe80::/10 -log nolog # block IPv6 link-local
OUT DROP -dest fec0::/10 -log nolog # block IPv6 site-local (deprecated, still private)
OUT DROP -dest 2002::/16 -log nolog # block 6to4 (an IPv4 address inside an IPv6 one)
OUT DROP -dest 2001::/32 -log nolog # block Teredo (the same)
OUT DROP -dest 64:ff9b::/96 -log nolog # block NAT64 well-known prefix
OUT DROP -dest 64:ff9b:1::/48 -log nolog # block NAT64 local-use prefix
OUT DROP -dest ::ffff:0:0/96 -log nolog # block IPv4-mapped IPv6
OUT DROP -dest ff00::/8 -log nolog # block IPv6 multicast (ndp: 1 allows neighbour discovery)
EOF
  fi
}

configure_firewall() {
  validate_hardening_config
  local fw_file="${FW_DIR}/${CTID}.fw" tmp_file
  if ! firewall_active; then
    if [ -f "$fw_file" ] && grep -qF "$FW_MARKER" "$fw_file" 2>/dev/null; then
      rm -f "$fw_file"
      echo "firewall: disabled (removed managed ruleset $fw_file)"
    fi
    return 0
  fi
  if [ -f "$fw_file" ] && ! grep -qF "$FW_MARKER" "$fw_file" 2>/dev/null; then
    die "refusing to overwrite unmanaged firewall ruleset at $fw_file - remove it or set FIREWALL=off"
  fi
  mkdir -p "$FW_DIR"
  # Atomic same-directory rename avoids partial writes on pmxcfs (/etc/pve)
  tmp_file="${FW_DIR}/.${CTID}.fw.tmp.$$"
  if ! render_firewall_rules > "$tmp_file"; then
    rm -f "$tmp_file"
    die "failed to write firewall ruleset temp file $tmp_file"
  fi
  mv -f "$tmp_file" "$fw_file"
  echo "firewall: wrote host-enforced ruleset $fw_file (EGRESS_POLICY=$EGRESS_POLICY)"
}

remove_firewall() {
  local fw_file="${FW_DIR}/${CTID}.fw"
  if [ -f "$fw_file" ] && grep -qF "$FW_MARKER" "$fw_file" 2>/dev/null; then
    rm -f "$fw_file"
    echo "firewall: removed managed ruleset $fw_file"
  fi
}

# Layer 1 dispatch: the agent profile renders and pushes its own
# default-deny config. A failed push aborts the build (fail closed).
inject_agent_policy() {
  if [ "$AGENT_HARDEN" != "on" ]; then
    echo "hardening: AGENT_HARDEN=off - skipping the $PROFILE_LABEL policy config"
    return 0
  fi
  "profile_${AGENT}_policy" || die "hardening: failed to inject the $PROFILE_LABEL policy config"
}

print_hardening_summary() {
  local fw_state="off" agent_state="off"
  if firewall_active && ! grep -qsF "$FW_MARKER" "${FW_DIR}/${CTID}.fw"; then
    fw_state="${EGRESS_POLICY} (RULESET MISSING: ${FW_DIR}/${CTID}.fw)"
  elif firewall_active; then
    if ! datacenter_firewall_enabled; then
      fw_state="${EGRESS_POLICY} (pending Datacenter firewall)"
    elif ! node_firewall_enabled; then
      fw_state="${EGRESS_POLICY} (node host.fw disabled)"
    elif ! pve_firewall_service_active; then
      fw_state="${EGRESS_POLICY} (pve-firewall.service inactive)"
    else
      fw_state="${EGRESS_POLICY} (active)"
    fi
  fi
  if [ "$AGENT_HARDEN" = "on" ]; then
    agent_state="connectors=${AGENT_CONNECTORS}, mcp=${AGENT_MCP}, auto_approve=${AGENT_AUTO_APPROVE}"
  fi
  echo "hardening: firewall=${fw_state}; ${AGENT}=(${agent_state})"
}

# Apply host-side cgroup2 resource limits (pids.max) to the CT config before
# boot so a fork bomb inside the sandbox cannot exhaust host PIDs. The line
# belongs to the current config, so it goes before the first [section] (a
# snapshot, or pending changes), and those are left alone. The new file is
# written whole beside the old one and renamed over it, which is how Proxmox
# itself writes there: if anything fails, the config is as it was.
apply_ct_limits() {
  local conf="${PVE_LXC_DIR}/${CTID}.conf" tmp limit=""
  [ -f "$conf" ] || return 0
  [ "$PIDS_MAX" = off ] || limit="lxc.cgroup2.pids.max: ${PIDS_MAX}"
  tmp="${conf}.tmp.$$"
  if ! awk -v limit="$limit" '
      /^\[/ && !section { section = 1; if (limit != "") print limit }
      !section && /^lxc\.cgroup2\.pids\.max:/ { next }
      { print }
      END { if (!section && limit != "") print limit }
    ' "$conf" > "$tmp" || [ ! -s "$tmp" ] || ! mv -f "$tmp" "$conf"; then
    rm -f "$tmp"
    die "could not write the process limit (PIDS_MAX=$PIDS_MAX) to $conf; that file is unchanged"
  fi
}

# Create the sandbox CT. $1 = start | stopped. The hookscript is attached
# whenever HOOK=on so the GUI trap works on every incarnation, stub included.
# The ownership tag is set here; guard_ct() enforces it before any destroy.
# The retained MAC is pinned via hwaddr so DHCP reservations survive rebuilds.
# When firewall_active, the host-side PVE ruleset is written BEFORE pct create
# and net0 carries firewall=1 so there is no unfiltered boot window.
create_sandbox() {
  local hookargs=() net0_opts golden mode="${1:-start}"
  validate_hardening_config
  ensure_mac
  configure_firewall
  net0_opts="name=eth0,bridge=${BRIDGE},ip=dhcp${CT_MAC:+,hwaddr=$CT_MAC}"
  firewall_active && net0_opts="${net0_opts},firewall=1"
  [ "$HOOK" = "on" ] && hookargs=(--hookscript "$HOOK_VOL_ID")
  golden="$(spawn_mode)"
  if [ -n "$golden" ]; then
    clone_sandbox "$golden" "$mode" "$net0_opts" "${hookargs[@]}"
    return 0
  fi
  ensure_template
  if [ "$mode" = "start" ]; then
    assert_firewall_in_place preflight
  else
    assert_firewall_in_place stopped
  fi
  echo "full build from $TEMPLATE ..."
  pct create "$CTID" "$TEMPLATE" \
    --hostname "$CTHOST" \
    --cores "$CORES" --memory "$RAM_MB" --swap "$SWAP_MB" \
    --rootfs "${STORAGE}:${DISK_GB}" \
    --net0 "$net0_opts" \
    --unprivileged 1 \
    --features nesting=1 \
    --ssh-public-keys "$SSH_PUBKEY" \
    --tags "$SANDBOX_TAG" \
    --onboot 0 \
    "${hookargs[@]}"
  apply_ct_limits
  assert_firewall_in_place "$mode"
  [ "$mode" = "start" ] && pct start "$CTID"
  return 0
}

# --------------------------- spawn from the golden (#9, part 2) ----------------
# MODE decides how a session is built:
#   auto     linked clone of the current golden when one exists and has this
#            agent baked in; otherwise a full rebuild (with a note)
#   clone    linked clone, or refuse (no silent minutes-long rebuild)
#   rebuild  always the full build from the Debian template (pre-bake path)
# A clone inherits the golden's baseline and CLIs; spawn provisioning only
# gives it what is per-session: fresh SSH host keys, root's authorized key,
# the credential, the policy, user hooks (and the CLI again with TOPUP=on).
# Which provisioning runs is decided by what the CT IS (its rootfs is a
# linked clone or not), so the GUI post-start hook, which has no shell
# environment, always matches how the CT was built.

validate_spawn_config() {
  case "$MODE" in auto|clone|rebuild) ;; *) die "invalid MODE='$MODE' (expected 'auto', 'clone' or 'rebuild')" ;; esac
  validate_on_off TOPUP "$TOPUP"
  validate_on_off DEEPSEEK_KEY_CHECK "$DEEPSEEK_KEY_CHECK"
}

golden_usable() {   # $1 = golden CTID; rc 0 when it is a template with $AGENT baked in
  local cfg agents
  cfg="$(ct_conf "$1")" || return 1
  grep -q '^hostname: ai-sandbox-golden$' <<<"$cfg" && grep -q '^template: 1$' <<<"$cfg" || return 1
  agents="$(sed -n 's/.* agents=\([^ ]*\).*/\1/p' "${STATE_DIR}/golden/stamp" 2>/dev/null | head -n1)"
  [[ ",${agents}," == *",${AGENT},"* ]]
}

spawn_mode() {   # echoes the golden CTID to clone from; empty = full rebuild
  validate_spawn_config
  [ "$MODE" = rebuild ] && return 0
  local golden
  golden="$(golden_current)"
  if [ -n "$golden" ] && golden_usable "$golden"; then
    echo "$golden"
    return 0
  fi
  local why="no golden template yet (run '$0 bake')"
  [ -n "$golden" ] && why="golden CT $golden is missing, not a template, or was baked without $AGENT (run '$0 bake')"
  [ "$MODE" = clone ] && die "MODE=clone: $why; or set MODE=rebuild"
  echo "MODE=auto: $why - full rebuild instead" >&2
}

# Linked clone of the golden, then this instance's own settings on top.
clone_sandbox() {   # $1 = golden CTID, $2 = start|stopped, $3 = net0, "${@:4}" = hookscript args
  local golden="$1" mode="$2" net0="$3" size
  shift 3
  echo "cloning CT $CTID from golden CT $golden (linked clone) ..."
  pct clone "$golden" "$CTID" --hostname "$CTHOST" --full 0
  # pct clone replaces the target's firewall file with the source's (it
  # deletes ours, and the golden has none): write this CT's ruleset again
  configure_firewall
  pct set "$CTID" \
    --cores "$CORES" --memory "$RAM_MB" --swap "$SWAP_MB" \
    --net0 "$net0" \
    --tags "$SANDBOX_TAG" \
    --onboot 0 \
    "$@"
  # the clone has the golden's disk size; grow it if this agent wants more
  size="$(ct_conf "$CTID" | sed -n 's/^rootfs: .*size=\([0-9]*\)G.*/\1/p')"
  if [ -n "$size" ] && [ "$DISK_GB" -gt "$size" ]; then
    pct resize "$CTID" rootfs "${DISK_GB}G"
  elif [ -n "$size" ] && [ "$DISK_GB" -lt "$size" ]; then
    echo "note: DISK_GB=$DISK_GB is below the golden's ${size}G; a clone cannot shrink, keeping ${size}G" >&2
  fi
  apply_ct_limits
  assert_firewall_in_place "$mode"
  [ "$mode" = start ] && pct start "$CTID"
  return 0
}

# Which template a CT's rootfs is a linked clone of. The volume ID alone
# does not say on every storage: zfspool/rbd name a clone
# "base-<id>-disk-N/<own volume>", but lvmthin names it plainly
# "vm-<ctid>-disk-N" (seen on pve1); only its LVM origin is the base.
ct_golden_base() {   # $1 = CTID (default $CTID); echoes the template CTID, if any
  local id="${1:-$CTID}" volid dev origin
  volid="$(ct_conf "$id" | sed -n 's/^rootfs: \([^,]*\).*/\1/p' | head -n1)"
  [ -n "$volid" ] || return 0
  if [[ "$volid" =~ :base-([0-9]+)-disk-[0-9]+/ ]]; then
    echo "${BASH_REMATCH[1]}"
    return 0
  fi
  dev="$(volid_dev "$volid")" || return 0
  [[ "$dev" == /dev/* ]] || return 0
  origin="$(lvs --noheadings -o origin "$dev" 2>/dev/null | tr -d ' ')"
  [[ "$origin" =~ ^base-([0-9]+)-disk-[0-9]+$ ]] && echo "${BASH_REMATCH[1]}"
  return 0
}

# Fail closed: never start a sandbox whose host-side ruleset or host firewall
# enforcement is missing (set FIREWALL_REQUIRE_HOST=off to allow booting while
# Datacenter/node/pve-firewall is disabled). Reloads the active Proxmox
# firewall service (pve-firewall or proxmox-firewall) AFTER CT creation so
# freshly written rules take effect immediately without the ~10s poll window.
assert_firewall_in_place() {   # [$1 = start|preflight|stopped, default start]
  firewall_active || return 0
  local mode="${1:-start}" fw="${FW_DIR}/${CTID}.fw" svc=""
  [ -f "$fw" ] && grep -qF "$FW_MARKER" "$fw" \
    || die "firewall: managed ruleset $fw is missing - refusing to start an unfiltered sandbox"
  [ "$mode" = start ] || [ "$mode" = preflight ] || return 0
  if [ "$FIREWALL_REQUIRE_HOST" = on ]; then
    datacenter_firewall_enabled \
      || die "firewall: Proxmox Datacenter firewall is disabled (${FW_DIR}/cluster.fw) - refusing to start an unfiltered sandbox (enable Datacenter > Firewall > Options > Firewall: Yes, or set FIREWALL_REQUIRE_HOST=off)"
    node_firewall_enabled \
      || die "firewall: Proxmox node firewall is disabled ($(node_host_fw_path)) - refusing to start an unfiltered sandbox (enable host.fw or set FIREWALL_REQUIRE_HOST=off)"
    pve_firewall_service_active \
      || die "firewall: pve-firewall.service is inactive (and proxmox-firewall.service is inactive) - refusing to start an unfiltered sandbox (start pve-firewall.service or set FIREWALL_REQUIRE_HOST=off)"
  fi
  [ "$mode" = start ] || return 0
  svc="$(pve_firewall_service_name)"
  if [ -n "$svc" ]; then
    systemctl reload "$svc" >/dev/null 2>&1 || true
  fi
}

# Per-session provisioning of a clone (everything else is baked in).
spawn_provision() {
  echo "spawn: fresh SSH host keys, authorized key, credential and policy for $PROFILE_LABEL ..."
  # The golden has no host keys, so on a clone's first boot sshd fails its
  # pre-start check until systemd's start-rate limit trips (seen on pve1:
  # once spawn got fast, the restart came within that window and was
  # refused, silently). Clear the limit, restart, and insist it runs.
  ct_run bash -c 'set -e
ssh-keygen -A >/dev/null
systemctl reset-failed ssh >/dev/null 2>&1 || true
systemctl restart ssh
systemctl is-active --quiet ssh' \
    || die "spawn: sshd did not start in CT $CTID (lxc-attach -n $CTID -- systemctl status ssh)"
  # hooks never run shared_setup, so fall back to the managed key's .pub
  local pub="${SSH_PUBKEY:-${SSH_KEY_FILE}.pub}"
  [ -f "$pub" ] || die "spawn: no SSH public key at $pub (run '$0 up $AGENT' once to generate the keypair)"
  ct_push_file "$pub" /root/.ssh/authorized_keys 600
  if [ "$TOPUP" = on ]; then
    echo "spawn: TOPUP=on - re-running the $PROFILE_LABEL installer for the latest release ..."
    local t
    t="$(mktemp)"
    {
      printf '#!/usr/bin/env bash\nset -euo pipefail\nexport LC_ALL=C PATH="/root/.local/bin:$PATH"\n'
      "profile_${AGENT}_install"
      "profile_${AGENT}_verify"
    } > "$t"
    ct_push_file "$t" /root/topup.sh 700
    rm -f "$t"
    ct_run bash /root/topup.sh
  fi
}

# INTERNAL (run by `bake`): a pristine stub still on an older golden, or on
# a full build, is re-parked onto the new golden: a stub holds nothing, and
# moving it frees the old golden slot for the next bake.
cmd_refresh_stub() {
  [ "$MODE" != rebuild ] || return 0
  ensure_lock_dir
  [ ! -L "$LOCK_FILE" ] || die "refusing $LOCK_FILE: a symlink"
  exec 9<>"$LOCK_FILE"
  flock -n 9 || { echo "refresh: $AGENT is busy - its stub moves at its next park"; return 0; }
  lock_write_holder refresh-stub
  stub_is_pristine || return 0
  local cur base
  cur="$(golden_current)"
  base="$(ct_golden_base)"
  [ -n "$cur" ] && [ "$base" != "$cur" ] || return 0
  golden_usable "$cur" || return 0
  validate_hardening_config
  echo "refresh: re-parking the $AGENT stub (CT $CTID) onto golden CT $cur ..."
  park_sandbox
}

# Wipe the rootfs of the STOPPED CT (keep the disk object, destroy the data).
clobber_disk() {
  [ "$CLOBBER" = "off" ] && return 0
  guard_ct   # ownership interlock: never wipe a CT that is not ours
  local cfg line volid dev
  cfg="$(ct_conf "$CTID")" || return 0
  # templates have read-only base volumes; never discard them
  ! grep -q '^template: 1$' <<<"$cfg" || return 0
  line="$(awk '/^rootfs:/' <<<"$cfg")" || true
  volid="$(echo "$line" | cut -d' ' -f2 | cut -d, -f1)"
  [ -n "$volid" ] || { echo "clobber: no rootfs volid found, skipping"; return 0; }
  dev="$(volid_dev "$volid" || true)"
  case "$dev" in
    /dev/*) ;;
    *) echo "clobber: $volid is not /dev-backed ($dev) - skipping wipe" >&2; return 0 ;;
  esac
  # Stopped lvmthin volumes can be inactive; activate before wiping so a
  # missing block node never causes dd to create a regular file on devtmpfs.
  if [ ! -b "$dev" ] && [[ "$dev" =~ ^/dev/([^/]+)/([^/]+)$ ]] && command -v lvchange >/dev/null 2>&1; then
    lvchange -ay "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}" >/dev/null 2>&1 || true
  fi
  if [ "$CLOBBER" = "zero" ]; then
    if [ ! -b "$dev" ]; then
      echo "clobber: $dev is not a block device - refusing to zero-fill" >&2
      return 0
    fi
    echo "clobber: zero-filling $dev ..."
    dd if=/dev/zero of="$dev" bs=1M status=none || true
  else
    # -f is required: util-linux >= 2.36 refuses a device that still holds
    # a filesystem signature (the rootfs always does) whenever stdin is a
    # terminal, so an interactive `down` would silently skip the wipe.
    local err
    err="$(blkdiscard -f "$dev" 2>&1)" \
      || echo "clobber: blkdiscard failed on $dev: ${err:-unknown error} - set CLOBBER=zero to overwrite instead" >&2
  fi
}

# Stop-then-park: stop, clobber the disk (inside destroy_sandbox), destroy the
# CT, and recreate a pristine stopped stub (Start-able in the GUI, hook attached).
park_sandbox() {
  guard_ct
  ct_running && pct stop "$CTID"
  destroy_sandbox
  shared_setup
  create_sandbox stopped
  mark_stub_pristine
}

# GUI Stop cannot park in its own post-stop hook either: Proxmox keeps the
# CT's config lock for the whole Stop task, the task does not end until the
# post-stop hook has returned, and `pct status` still says "running"
# meanwhile. Any pct stop/destroy/create from the hook times out on that
# lock (seen on pve1 as a second "CT <id> - Stop" task failing). So
# post-stop only hands the park to a transient systemd unit ($PARK_UNIT,
# one per agent instance) and returns; the unit waits until PVE has
# finished the Stop (pve-container@<CTID> inactive, lock released), takes
# the agent's serial lock, re-checks, then parks. systemd-run, not
# `cmd &`: a background child of the hook sits in the container's cgroup
# and is killed with it.
# "activating" counts: post-stop schedules with --no-block, and a GUI
# Restart's pre-start can arrive before the unit is fully up.
park_job_active() {
  case "$(systemctl is-active "$PARK_UNIT" 2>/dev/null)" in
    active|activating|reloading) return 0 ;;
  esac
  return 1
}

schedule_park() {
  if park_job_active; then
    echo "post-stop: a park job ($PARK_UNIT) is already running"
    return 0
  fi
  systemd-run --unit "$PARK_UNIT" --collect --no-block --quiet \
    --description "ai-sandbox: park the $AGENT sandbox (CT $CTID) after GUI Stop" \
    "$(readlink -f "$0")" park-deferred "$AGENT" "$CTID" \
    || die "post-stop: could not schedule the park job (systemd-run). On the host, run: $0 down $AGENT"
}

# INTERNAL: body of $PARK_UNIT (run by systemd, outside any PVE task, with
# no shell environment: settings come from the config files, as in hooks).
cmd_park_deferred() {
  ensure_lock_dir
  [ ! -L "$LOCK_FILE" ] || die "refusing $LOCK_FILE: a symlink"
  exec 9<>"$LOCK_FILE"
  flock -w 600 9 || die "park: timed out waiting for the $AGENT serial lock"
  lock_write_holder park
  local waited=0
  while systemctl is-active --quiet "pve-container@${CTID}" 2>/dev/null; do
    [ "$waited" -lt 180 ] || die "park: CT $CTID still not fully stopped after 3 minutes. On the host, run: $0 down $AGENT"
    sleep 2; waited=$((waited + 2))
  done
  ct_exists || { echo "park: CT $CTID is gone - nothing to park"; return 0; }
  ct_running && { echo "park: CT $CTID was started again meanwhile - not parking it"; return 0; }
  stub_is_pristine && { echo "park: CT $CTID is already a fresh stub"; return 0; }
  validate_hardening_config
  park_sandbox
  echo "park: $AGENT sandbox (CT $CTID) clobbered and parked as a fresh stub - ready for GUI Start"
}

# Pristine-stub marker. GUI Start cannot rebuild the CT: Proxmox holds the
# CT's config lock (/run/lock/lxc/pve-config-<CTID>.lock) for the whole
# Start task, pre-start hook included, so any pct destroy/create from the
# hook waits on its own task and times out. Instead, every park (down, GUI
# Stop) leaves a freshly created, never-booted stub and records that here;
# pre-start only lets a stub carrying this mark boot. The mark lives under
# STATE_DIR (survives a host reboot) and is cleared by any destroy and by
# pre-start itself, so a disk that has ever booted never counts as fresh.
mark_stub_pristine() {
  mkdir -p "$(dirname "$STUB_MARKER")"
  printf '%s\n' "$CTID" > "$STUB_MARKER"
}

clear_stub_marker() { rm -f "$STUB_MARKER"; }

# Provisioned marker (#15). Proxmox ignores a failing post-start hook and
# still ends the Start task "TASK OK", so the green tick proves nothing.
# provision_and_report clears this mark first and writes it only as its
# very last step; destroy and pre-start clear it too. `status` reads it:
# a running CT without it was never (fully) provisioned.
mark_provisioned() {
  mkdir -p "$(dirname "$PROVISIONED_MARKER")"
  printf '%s\n' "$CTID" > "$PROVISIONED_MARKER"
}

clear_provisioned() { rm -f "$PROVISIONED_MARKER"; }

is_provisioned() {
  [ -f "$PROVISIONED_MARKER" ] && [ "$(cat "$PROVISIONED_MARKER" 2>/dev/null)" = "$CTID" ]
}

# Make a failed build say so in plain words at the end of its output (the
# PVE task log, or the terminal): set -e failures otherwise end on whatever
# the failing command printed, e.g. `vibe: command not found`.
# Cleared with `trap - EXIT` once provisioning has succeeded.
trap_provision_failure() {   # $1 = label (up | post-start)
  PROVISION_LABEL="$1"
  trap report_provision_failure EXIT
}

report_provision_failure() {
  local rc=$?
  [ "$rc" -eq 0 ] && return 0
  echo "$PROVISION_LABEL: provisioning FAILED (exit $rc) - the $AGENT sandbox is NOT ready (Proxmox may still mark the task OK). Read the output above, then on the host run: $0 up $AGENT"
}

stub_is_pristine() {
  [ -f "$STUB_MARKER" ] && [ "$(cat "$STUB_MARKER" 2>/dev/null)" = "$CTID" ] \
    && ct_exists && ! ct_running
}

# The stub's net0 firewall flag was fixed when it was parked; if FIREWALL or
# EGRESS_POLICY changed since, the CT config would need editing, which
# pre-start cannot do under Proxmox's lock.
stub_firewall_consistent() {
  local net0
  net0="$(ct_conf "$CTID" | awk '/^net0:/ {print $2}')"
  if firewall_active; then
    [[ ",${net0}," == *",firewall=1,"* ]]
  else
    [[ ",${net0}," != *",firewall=1,"* ]]
  fi
}

# The same for its process limit (apply_ct_limits).
stub_pids_max() {   # prints the limit the CT's config carries, or off
  local have
  have="$(ct_conf "$CTID" | sed -n 's/^lxc\.cgroup2\.pids\.max:[[:space:]]*//p' | tail -n 1)"
  printf '%s' "${have:-off}"
}

# Provisioning script, executed INSIDE the fresh CT on every build: an
# agent-neutral baseline, then the profile's install snippet (current CLI
# release at build time — no pinning, by design), then its verify command.
# Anything beyond this, the agent installs itself at runtime.
provision_script() {   # "$@" = agents to install (default: $AGENT)
  local a agents=("$@")
  [ "${#agents[@]}" -gt 0 ] || agents=("$AGENT")
  cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# runs under ct_run's clean environment (HOME=/root, LANG=C.UTF-8, PATH
# with /root/.local/bin first, where uv-style installers put CLIs);
# C locale keeps apt/perl quiet in a fresh CT
export LC_ALL=C
export PATH="/root/.local/bin:$PATH"

# general-purpose baseline: the agent extends this at runtime as needed.
# A failed install stops the build (set -e): a sandbox without git or
# curl fails later and confusingly, and without git the work guard has
# nothing to scan with. Retries ride out a flaky mirror.
apt-get update -qq -o Acquire::Retries=3
apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 -o Acquire::Retries=3 \
  ca-certificates curl wget git build-essential \
  python3 python3-pip python3-venv \
  unzip zip jq ripgrep man-db sudo locales


# root access is by the injected keypair ONLY: the template ships root's
# password locked and the script never sets one; pin key-only root login
# explicitly (the Debian default, made unconditional here) so a template
# change can never quietly enable password auth. Needs the template's
# Include of sshd_config.d (Debian ships it).
mkdir -p /etc/ssh/sshd_config.d
printf 'PermitRootLogin prohibit-password\n' > /etc/ssh/sshd_config.d/10-ai-sandbox-root-key-only.conf
sshd -t && systemctl reload ssh >/dev/null 2>&1 || true
EOF
  local snippet sum seen=" "
  for a in "${agents[@]}"; do
    echo
    echo "# ---- agent profile: $a install ----"
    # profiles that share a CLI (claude and a drop-in built on it) install
    # it once per image
    snippet="$("profile_${a}_install")"
    sum="$(printf '%s' "$snippet" | sha256sum | cut -c1-64)"
    if [[ "$seen" == *" $sum "* ]]; then
      echo "# (same installer as an agent above)"
    else
      printf '%s\n' "$snippet"
      seen+="$sum "
    fi
    echo
    echo "# ---- agent profile: $a verify ----"
    "profile_${a}_verify"
  done
}

# Re-inject the agent's permanent credential store into the fresh CT, in
# whatever form its profile wants (env file, settings, token file...).
inject_credentials() {
  [ ! -L "$SECRETS_FILE" ] || die "refusing $SECRETS_FILE: a symlink"
  if [ ! -e "$SECRETS_FILE" ]; then
    echo "warning: no credential store at $SECRETS_FILE - $PROFILE_LABEL will need its own sign-in" >&2
    if declare -F "profile_${AGENT}_credentials_hint" >/dev/null; then
      "profile_${AGENT}_credentials_hint" >&2
    fi
    return 0
  fi
  [ -f "$SECRETS_FILE" ] || die "refusing $SECRETS_FILE: not a regular file"
  require_root_safe "$SECRETS_FILE"
  [ "$(stat -c %a "$SECRETS_FILE")" = "600" ] || chmod 600 "$SECRETS_FILE"
  "profile_${AGENT}_credentials" || die "failed to inject credentials for $PROFILE_LABEL"
}

# Optional least-privilege in-CT user (SANDBOX_USER != root, e.g. agent):
# creates the unprivileged user with no sudo access (before pushing SSH keys
# so /etc/skel populates .bashrc/.profile), relocates per-user config and
# credentials from /root/ to /home/$SANDBOX_USER/, installs 05-ai-sandbox-user.conf
# (lexically before 10-ai-sandbox-root-key-only.conf so OpenSSH first-match-wins
# enforces PermitRootLogin no), and leaves /etc/* managed policies (mode 444 in
# 0755 dirs) and root/service-owned secrets tamper-resistant.
setup_sandbox_user() {
  [ "$SANDBOX_USER" != root ] || return 0
  local u="$SANDBOX_USER" pub="${SSH_PUBKEY:-${SSH_KEY_FILE}.pub}" p
  local -a move_rel=(.vibe .claude .claude.json .gemini .codex .config .copilot .cline .qwen .cache/copilot)
  if declare -F "profile_${AGENT}_credential_paths" >/dev/null 2>&1; then
    while IFS= read -r p; do
      [[ "$p" == /root/* ]] && move_rel+=("${p#/root/}")
    done < <("profile_${AGENT}_credential_paths")
  fi
  echo "sandbox user: isolating agent session under unprivileged user '$u' (PermitRootLogin no) ..."
  [ -f "$pub" ] || die "sandbox user: no SSH public key at $pub"
  # Create the unprivileged user BEFORE pushing authorized_keys so useradd -m
  # populates /etc/skel, and refuse pre-existing system accounts (UID < 1000).
  ct_run bash -c '
    set -euo pipefail
    u="$1"
    if id -u "$u" >/dev/null 2>&1; then
      uid="$(id -u "$u")"
      home_actual="$(getent passwd "$u" | cut -d: -f6)"
      [ "$uid" -ge 1000 ] || { echo "error: SANDBOX_USER=$u is a system account (uid=$uid)" >&2; exit 1; }
      [ "$home_actual" = "/home/${u}" ] || { echo "error: SANDBOX_USER=$u home ($home_actual) is not /home/${u}" >&2; exit 1; }
    else
      useradd -m -s /bin/bash "$u"
    fi
  ' bash "$u" || die "sandbox user: refused to configure SANDBOX_USER='$u'"
  ct_push_file "$pub" "/home/${u}/.ssh/authorized_keys" 600
  ct_push_stdin /etc/ssh/sshd_config.d/05-ai-sandbox-user.conf 644 <<EOF
PermitRootLogin no
AllowUsers ${u}
EOF
  ct_run bash -c '
    set -euo pipefail
    u="$1"; shift
    home_dir="/home/${u}"
    rm -f /root/.ssh/authorized_keys /etc/ssh/sshd_config.d/20-ai-sandbox-user.conf
    for rel in "$@"; do
      src="/root/${rel}"
      dst="${home_dir}/${rel}"
      [ -e "$src" ] || continue
      mkdir -p "$(dirname "$dst")"
      if [ -d "$src" ]; then
        mkdir -p "$dst"
        cp -a "$src/." "$dst/"
        rm -rf "$src"
      else
        cp -a "$src" "$dst"
        rm -f "$src"
      fi
    done
    for rc in "${home_dir}/.profile" "${home_dir}/.bashrc"; do
      touch "$rc"
      grep -qF ".local/bin" "$rc" || printf "\nexport PATH=\"\$HOME/.local/bin:\$PATH\"\n" >> "$rc"
    done
    chown -R "${u}:${u}" "$home_dir"
    chmod 700 "${home_dir}/.ssh"
    [ ! -f "${home_dir}/.ssh/authorized_keys" ] || chmod 600 "${home_dir}/.ssh/authorized_keys"
    chmod u-s /usr/bin/sudo 2>/dev/null || true
    sshd -t
    if systemctl is-active --quiet ssh; then
      systemctl reload ssh
    fi
  ' bash "$u" "${move_rel[@]}" || die "sandbox user: failed to finalize isolation for '$u'"
}

# Shared post-build provisioning: baseline + agent CLI + credentials +
# policy + optional non-root user isolation + optional user hooks.
provision_and_report() {
  clear_provisioned
  local prov hook
  if [ -n "$(ct_golden_base)" ]; then
    validate_spawn_config
    spawn_provision
  else
    echo "provisioning base toolchain and $PROFILE_LABEL ..."
    prov="$(mktemp)"
    provision_script > "$prov"
    ct_push_file "$prov" /root/provision-base.sh 700
    ct_run bash /root/provision-base.sh
    rm -f "$prov"
  fi

  # permanent credential store -> fresh CT, every build
  inject_credentials

  # default-deny agent config (connectors, MCP, auto-approve)
  inject_agent_policy

  # optional least-privilege in-CT user (keeps /etc/* policies root-owned 444)
  setup_sandbox_user

  # user hooks (deterministic per-use extras), if present
  for hook in "${PROVISION_HOOKS[@]}"; do
    [ -e "$hook" ] || [ -L "$hook" ] || continue
    [ ! -L "$hook" ] || die "refusing user provisioning hook $hook: a symlink"
    [ -f "$hook" ] || die "refusing user provisioning hook $hook: not a regular file"
    require_root_safe "$hook"
    require_root_safe "$(dirname "$hook")"
    echo "running user provisioning hook $hook ..."
    ct_push_file "$hook" /root/provision.sh 700
    ct_run bash /root/provision.sh
  done

  mark_provisioned   # last step: only a complete provisioning sets it
}

print_ssh_line() {
  local ip="${1:-$(sandbox_ip)}"
  if [ -n "$SSH_KEY_FILE" ]; then
    echo "  ssh -i ${SSH_KEY_FILE} ${SANDBOX_USER}@${ip}"
  else
    echo "  ssh ${SANDBOX_USER}@${ip}"
  fi
  echo "  (or on this host: $(readlink -f "$0") ssh ${AGENT})"
}

# Every rebuild mints a fresh SSH host key, so a stale known_hosts
# entry for the sandbox IP on the HOST makes the ssh line above die
# with REMOTE HOST IDENTIFICATION HAS CHANGED on the second rebuild.
# Purge the stale entry at generation time; strict host-key checking
# stays fully on for every other host.
purge_known_hosts() {   # $1 = sandbox IP
  [ -n "${1:-}" ] || return 0
  [[ "$1" != */* ]] && validate_cidr_or_ip "$1" || return 0
  ssh-keygen -R -- "$1" >/dev/null 2>&1 || true
}

# --------------------------- golden template (bake) --------------------------
# #9: do the expensive build once (`bake`, weekly), then start sessions as
# linked clones of the result. `bake` builds a CT from the Debian template
# with the baseline and EVERY agent's CLI (BAKE_AGENTS), strips what must
# never be shared between sessions (SSH host keys, machine-id, root's
# authorized_keys, the provisioning script, caches), refuses if any
# profile's credential path exists in the image, then `pct template`s it.
#
# Two slots (GOLDEN_CTIDS, default 1048,1049), used alternately: Proxmox
# cannot destroy a template while linked clones still use its base disk,
# so a bake never touches the CURRENT golden. It builds into the other
# slot, destroying the old template there only if no CT's rootfs still
# references it. Running sessions keep their old golden until they are
# rebuilt; a failed bake leaves the current golden untouched (and the
# half-built CT in the other slot for inspection; the next bake replaces it).
#
# The golden is a pseudo-instance named "golden" (hostname
# ai-sandbox-golden, state under $STATE_DIR/golden), so it shares the
# lock, firewall, guard and destroy code with the agent instances. The
# hook ignores it ("golden" is never a profile) and it has no hookscript.
# Needs a rootfs STORAGE that supports linked clones (lvmthin, zfspool, rbd).

GOLDEN_SLOTS=()
BAKE_AGENT_LIST=()

storage_type() {   # $1 = storage ID; echoes its type from $STORAGE_CFG
  awk -v s="$1" '/^[a-z]+: / && $2 == s { sub(/:$/, "", $1); print $1; exit }' "$STORAGE_CFG" 2>/dev/null
}

golden_storage_ok() {
  local t
  t="$(storage_type "$STORAGE")"
  case "$t" in
    lvmthin|zfspool|rbd) return 0 ;;
  esac
  die "bake: storage '$STORAGE' (type '${t:-unknown}' in $STORAGE_CFG) cannot hold linked clones; use an lvmthin, zfspool or rbd storage (STORAGE=...)"
}

golden_current() {   # echoes the current golden CTID, if recorded
  local f="${STATE_DIR}/golden/current" id
  [ -f "$f" ] || return 0
  id="$(cat "$f" 2>/dev/null)"
  [[ "$id" =~ ^[0-9]+$ ]] && echo "$id"
  return 0
}

golden_clones_of() {   # $1 = golden CTID; echoes CTs whose rootfs is a linked clone of it
  local vmid
  for vmid in $(ct_list); do
    [ "$vmid" = "$1" ] && continue
    [ "$(ct_golden_base "$vmid")" = "$1" ] && echo "$vmid"
  done
  return 0
}

# Resolve settings for `bake`: global config only (the golden serves every
# agent), the two slots, the agents to bake in, then the slot to build in.
select_golden() {
  AGENT=golden
  load_config_file "${STATE_DIR}/config.env"
  local s a profile_ids
  GOLDEN_CTIDS="${GOLDEN_CTIDS:-1048,1049}"
  mapfile -t GOLDEN_SLOTS < <(csv_entries "$GOLDEN_CTIDS")
  [ "${#GOLDEN_SLOTS[@]}" -eq 2 ] && [ "${GOLDEN_SLOTS[0]}" != "${GOLDEN_SLOTS[1]}" ] \
    || die "GOLDEN_CTIDS='$GOLDEN_CTIDS' must be two different CT IDs, e.g. 1048,1049"
  profile_ids=" $(for a in $(list_profiles); do ( "profile_${a}_meta"; echo "$PROFILE_CTID" ); done | paste -sd' ' -) "
  for s in "${GOLDEN_SLOTS[@]}"; do
    [[ "$s" =~ ^[0-9]+$ ]] && [ "$s" -ge 100 ] || die "invalid golden CT ID '$s' in GOLDEN_CTIDS"
    [[ "$profile_ids" != *" $s "* ]] || die "golden CT ID $s collides with an agent's CTID; change GOLDEN_CTIDS"
  done
  BAKE_AGENTS="${BAKE_AGENTS:-all}"
  if [ "$BAKE_AGENTS" = all ]; then
    read -r -a BAKE_AGENT_LIST <<<"$(list_profiles)"
  else
    mapfile -t BAKE_AGENT_LIST < <(csv_entries "$BAKE_AGENTS")
  fi
  [ "${#BAKE_AGENT_LIST[@]}" -gt 0 ] || die "BAKE_AGENTS='$BAKE_AGENTS' names no agent"
  for a in "${BAKE_AGENT_LIST[@]}"; do
    profile_exists "$a" || die "unknown agent '$a' in BAKE_AGENTS; known agents: $(list_profiles)"
    declare -F "profile_${a}_credential_paths" >/dev/null \
      || die "profile '$a' has no credential_paths part; bake cannot prove its credential stays out of the image"
  done
  CTID="$(golden_pick_slot)"
  PROFILE_CTID="$CTID"
  PROFILE_LABEL="golden template"
  PROFILE_VSCODE_EXT=""
  apply_defaults
}

golden_pick_slot() {   # echoes the slot to bake into; never the current golden
  local cur s users
  cur="$(golden_current)"
  for s in "${GOLDEN_SLOTS[@]}"; do
    [ "$s" != "$cur" ] && ! ct_conf "$s" >/dev/null && { echo "$s"; return 0; }
  done
  for s in "${GOLDEN_SLOTS[@]}"; do
    [ "$s" = "$cur" ] && continue
    users="$(golden_clones_of "$s" | paste -sd' ' -)"
    [ -z "$users" ] && { echo "$s"; return 0; }
    die "bake: both golden slots are busy - CT $cur is the current golden, and CT $s still backs linked clone(s): $users. Rebuild those sandboxes ('up <agent>', or GUI Stop) so they move to CT $cur, then bake again"
  done
  die "bake: no usable golden slot in GOLDEN_CTIDS='$GOLDEN_CTIDS'"
}

# Everything a session must not inherit from the image. Runs in the build CT
# after provisioning; Debian regenerates machine-id at boot, and spawn
# regenerates SSH host keys and re-injects root's authorized key.
golden_strip_script() {
  cat <<'EOF'
set -e
rm -f /etc/ssh/ssh_host_*
# every clone boots without host keys: let sshd make its own before its
# config test, instead of failing until spawn fixes it
mkdir -p /etc/systemd/system/ssh.service.d
printf '[Service]\nExecStartPre=\nExecStartPre=/usr/bin/ssh-keygen -A\nExecStartPre=/usr/sbin/sshd -t\n' \
  > /etc/systemd/system/ssh.service.d/10-ai-sandbox-hostkeys.conf
: > /etc/machine-id
rm -f /var/lib/dbus/machine-id
rm -f /var/lib/systemd/random-seed /var/lib/dhcp/* /var/lib/dhclient/*
rm -f /root/.ssh/authorized_keys /root/provision-base.sh /root/.bash_history
apt-get clean
find /tmp /var/tmp -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
# Preserve /root/.cache/copilot (~360 MB Copilot CLI runtime baked during verify)
if [ -d /root/.cache ]; then
  find /root/.cache -mindepth 1 -maxdepth 1 ! -name copilot -exec rm -rf -- {} +
fi
journalctl --rotate --vacuum-time=1s >/dev/null 2>&1 || true
EOF
}

# Fail closed if any agent's credential (or common secret/SSH key file or
# symlink) is present in the image, or if the check itself fails to run.
golden_leak_check() {
  local a p out rc=0
  local -a specs=()
  for a in $(list_profiles); do
    declare -F "profile_${a}_credential_paths" >/dev/null || continue
    while IFS= read -r p; do
      [ -n "$p" ] && specs+=("${a}:${p}")
    done < <("profile_${a}_credential_paths")
  done
  for p in /root/.netrc /root/.git-credentials /root/.npmrc /root/.ssh/authorized_keys; do
    specs+=("common:${p}")
  done
  out="$(ct_run bash -c '
    # ai-sandbox-leak-check
    shopt -s nullglob
    for spec in "$@"; do
      a="${spec%%:*}"; p="${spec#*:}"
      if [ -e "$p" ] || [ -L "$p" ]; then
        printf "  %s: %s\n" "$a" "$p"
      fi
    done
    for g in /root/.ssh/id_* /etc/ssh/ssh_host_*; do
      if [ -e "$g" ] || [ -L "$g" ]; then
        printf "  common: %s\n" "$g"
      fi
    done
  ' bash "${specs[@]}")" || rc=$?
  [ "$rc" -eq 0 ] || die "bake: credential leak check failed (exit $rc) - refusing to template CT $CTID"
  [ -z "$out" ] || die "bake: credential path(s) present in the golden image - refusing to template it:"$'\n'"${out}"$'\n'"CT $CTID is left stopped for inspection; the current golden is unchanged"
}

report_bake_failure() {
  local rc=$?
  [ "$rc" -eq 0 ] && return 0
  if ct_exists && ct_running; then
    pct stop "$CTID" >/dev/null 2>&1 || true
  fi
  echo "bake: FAILED (exit $rc) - CT $CTID was not templated; the current golden$(c="$(golden_current)"; [ -n "$c" ] && echo " (CT $c)") is unchanged. Read the output above, then re-run: $0 bake"
}

cmd_bake() {
  [ "$EUID" -eq 0 ] || die "must run as root on the Proxmox host"
  self_check bake
  lock_or_die bake
  validate_hardening_config
  golden_storage_ok
  local prev a v stamp tmp
  prev="$(golden_current)"
  destroy_sandbox   # the old template in this slot, if any (guarded; never the current one)
  shared_setup
  ensure_template
  echo "baking golden template in CT $CTID for: ${BAKE_AGENT_LIST[*]} (from $TEMPLATE) ..."
  trap report_bake_failure EXIT
  configure_firewall
  assert_firewall_in_place preflight
  local net0="name=eth0,bridge=${BRIDGE},ip=dhcp"
  firewall_active && net0="${net0},firewall=1"
  pct create "$CTID" "$TEMPLATE" \
    --hostname "$CTHOST" \
    --cores "$CORES" --memory "$RAM_MB" --swap "$SWAP_MB" \
    --rootfs "${STORAGE}:${DISK_GB}" \
    --net0 "$net0" \
    --unprivileged 1 \
    --features nesting=1 \
    --tags "${SANDBOX_TAG};golden" \
    --onboot 0
  apply_ct_limits
  assert_firewall_in_place start
  pct start "$CTID"
  wait_for_ip >/dev/null || die "bake: CT $CTID started but got no IP (check ${BRIDGE}/DHCP)"

  echo "provisioning base toolchain and ${BAKE_AGENT_LIST[*]} ..."
  tmp="$(mktemp)"
  provision_script "${BAKE_AGENT_LIST[@]}" > "$tmp"
  ct_push_file "$tmp" /root/provision-base.sh 700
  rm -f "$tmp"
  ct_run bash /root/provision-base.sh

  stamp="baked=$(date -u +%Y-%m-%dT%H:%M:%SZ) ctid=$CTID agents=$(IFS=,; echo "${BAKE_AGENT_LIST[*]}")"
  for a in "${BAKE_AGENT_LIST[@]}"; do
    v="$(ct_run bash -c "$("profile_${a}_verify")" 2>&1 | head -n1)" || true
    stamp="${stamp}"$'\n'"${a}: ${v:-unknown}"
  done
  tmp="$(mktemp)"
  printf '%s\n' "$stamp" > "$tmp"
  ct_push_file "$tmp" /etc/ai-sandbox-golden 444
  rm -f "$tmp"

  echo "stripping host keys, machine-id, authorized_keys and caches ..."
  ct_run bash -c "$(golden_strip_script)"
  golden_leak_check

  pct stop "$CTID"
  remove_firewall   # the template never runs; each clone gets its own ruleset
  pct template "$CTID"
  mkdir -p "$INSTANCE_DIR"
  printf '%s\n' "$CTID" > "${INSTANCE_DIR}/current"
  printf '%s\n' "$stamp" > "${INSTANCE_DIR}/stamp"
  trap - EXIT

  echo "golden template ready: CT $CTID"
  sed 's/^/  /' <<<"$stamp"
  [ -n "$prev" ] && echo "previous golden CT $prev is kept while sandboxes still run from it; the next bake reuses its slot"
  # parked, never-booted stubs hold nothing: move them onto the new golden
  for a in $(list_profiles); do
    "$(readlink -f "$0")" refresh-stub "$a" || echo "warning: could not refresh the $a stub; it moves at its next park" >&2
  done
  return 0
}

# --------------------------- weekly bake timer (#9, part 3) --------------------
# `timer on` installs ai-sandbox-bake.service (oneshot: this script's `bake`)
# and ai-sandbox-bake.timer (OnCalendar=$BAKE_SCHEDULE, default Sunday
# 03:00, Persistent so a missed run happens at next boot, up to 30 min
# random delay). Settings come from the config files at run time, as in
# hooks. A bake that cannot run (both golden slots busy) fails the unit
# and leaves everything as it was; `timer` shows the last result.

timer_schedule_ok() {   # $1 = OnCalendar expression; reject anything that could inject unit lines
  [[ "$1" =~ ^[A-Za-z0-9\ :*,./~-]+$ ]] || return 1
  if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze calendar "$1" >/dev/null 2>&1 || return 1
  fi
  return 0
}

timer_unit_write() {   # $1 = path, stdin = content; never overwrite a unit we did not write
  local dest="$1" tmp
  [ ! -L "$dest" ] || die "refusing to overwrite $dest: a symlink"
  if [ -f "$dest" ] && ! grep -qF "$UNIT_MARKER" "$dest"; then
    die "refusing to overwrite $dest: not written by this script"
  fi
  tmp="$(mktemp "$(dirname "$dest")/.ai-sandbox-unit.XXXXXX")"
  if ! cat > "$tmp"; then
    rm -f "$tmp"
    die "failed to write unit $dest"
  fi
  chmod 644 "$tmp"
  mv -f "$tmp" "$dest"
}

unit_word() {   # $1 = text; as one word of a unit's command line, with nothing in it for systemd to expand
  local w="$1"
  [[ "$w" != *[[:cntrl:]]* ]] || die "timer: this script's path has a control character in it"
  w="${w//\\/\\\\}"; w="${w//\"/\\\"}"; w="${w//%/%%}"
  printf '"%s"' "$w"
}

# The unit has its own AUTO_UPDATE, where `on` becomes `check`: a bake that no
# one is watching never installs a newer copy of this script by itself.
cmd_timer() {   # $1 = on | off | (empty: show)
  [ "$EUID" -eq 0 ] || die "must run as root on the Proxmox host"
  local action="${1:-show}" svc="${SYSTEMD_UNIT_DIR}/${BAKE_UNIT}.service" tmr="${SYSTEMD_UNIT_DIR}/${BAKE_UNIT}.timer"
  BAKE_SCHEDULE="${BAKE_SCHEDULE:-Sun *-*-* 03:00:00}"
  case "$action" in
    on)
      timer_schedule_ok "$BAKE_SCHEDULE" || die "invalid BAKE_SCHEDULE='$BAKE_SCHEDULE' (a systemd OnCalendar expression, e.g. 'Sun *-*-* 03:00:00')"
      local word update=off
      word="$(unit_word "$(readlink -f "$0")")" || exit 1
      case "$AUTO_UPDATE" in on|check) update=check ;; esac
      mkdir -p "$SYSTEMD_UNIT_DIR"
      require_root_safe "$SYSTEMD_UNIT_DIR"
      timer_unit_write "$svc" <<EOF
$UNIT_MARKER
[Unit]
Description=ai-sandbox: bake a fresh golden template
Wants=network-online.target
After=network-online.target pve-cluster.service

[Service]
Type=oneshot
Nice=10
Environment=AUTO_UPDATE=$update
ExecStart=$word bake
EOF
      timer_unit_write "$tmr" <<EOF
$UNIT_MARKER
[Unit]
Description=ai-sandbox: weekly golden template bake

[Timer]
OnCalendar=$BAKE_SCHEDULE
Persistent=true
RandomizedDelaySec=30min

[Install]
WantedBy=timers.target
EOF
      systemctl daemon-reload
      systemctl enable --now "${BAKE_UNIT}.timer"
      echo "bake timer: on ($BAKE_SCHEDULE, up to 30 min later; missed runs catch up at boot)"
      echo "  runs: $(readlink -f "$0") bake   - logs: journalctl -u ${BAKE_UNIT}.service"
      ;;
    off)
      systemctl disable --now "${BAKE_UNIT}.timer" >/dev/null 2>&1 || true
      local f
      for f in "$tmr" "$svc"; do
        [ -f "$f" ] || continue
        grep -qF "$UNIT_MARKER" "$f" || die "refusing to remove $f: not written by this script"
        rm -f "$f"
      done
      systemctl daemon-reload
      echo "bake timer: off (run '$0 bake' by hand when you want a fresh golden)"
      ;;
    show)
      if [ ! -f "$tmr" ]; then
        echo "bake timer: off (turn it on with: $0 timer on)"
        return 0
      fi
      echo "bake timer: on ($(sed -n 's/^OnCalendar=//p' "$tmr"))"
      grep -q '^Environment=AUTO_UPDATE=' "$svc" 2>/dev/null \
        || echo "  set up by an older copy of this script: run '$0 timer on' once to bring it up to date"
      systemctl list-timers "${BAKE_UNIT}.timer" --all --no-pager 2>/dev/null | sed -n '1,2p' | sed 's/^/  /'
      # systemd reports Result=success for a unit that never ran: check it started
      local started result
      started="$(systemctl show "${BAKE_UNIT}.service" -p ExecMainStartTimestamp --value 2>/dev/null)"
      result="$(systemctl show "${BAKE_UNIT}.service" -p Result --value 2>/dev/null)"
      if [ -z "$started" ] || [ "$started" = "n/a" ]; then
        echo "  last bake: never run yet (to run one now: systemctl start ${BAKE_UNIT}.service)"
      else
        echo "  last bake: ${result:-unknown} (started $started) - logs: journalctl -u ${BAKE_UNIT}.service"
      fi
      ;;
    *) die "usage: $0 timer [on|off]" ;;
  esac
}

print_golden_summary() {   # one line per golden slot that exists, for `status`
  local cur vmid host role users
  cur="$(golden_current)"
  for vmid in $(ct_list); do
    host="$(ct_conf "$vmid" | awk '/^hostname:/ {print $2}')"
    [ "$host" = "ai-sandbox-golden" ] || continue
    role="previous"; [ "$vmid" = "$cur" ] && role="current"
    users="$(golden_clones_of "$vmid" | paste -sd' ' -)"
    if ct_conf "$vmid" | grep -q '^template: 1'; then
      printf 'golden: CT %s template (%s)%s%s\n' "$vmid" "$role" \
        "$([ "$role" = current ] && [ -f "${STATE_DIR}/golden/stamp" ] && echo ", $(head -n1 "${STATE_DIR}/golden/stamp")")" \
        "${users:+, linked clones: $users}"
    else
      printf 'golden: CT %s NOT a template (failed or interrupted bake; the next bake replaces it)\n' "$vmid"
    fi
  done
  [ -f "${SYSTEMD_UNIT_DIR}/${BAKE_UNIT}.timer" ] \
    && echo "bake timer: on ($(sed -n 's/^OnCalendar=//p' "${SYSTEMD_UNIT_DIR}/${BAKE_UNIT}.timer")) - details: $0 timer"
  return 0
}

# --------------------------- subcommands ------------------------------------
cmd_up() {
  [ "$EUID" -eq 0 ] || die "must run as root on the Proxmox host"
  self_check up "$AGENT"
  lock_or_die up
  validate_hardening_config
  # AUTO REBUILD: never resume — tear down any prior sandbox first
  destroy_sandbox

  shared_setup

  echo "building $AGENT sandbox (CT $CTID, $PROFILE_LABEL) ..."
  trap_provision_failure up
  create_sandbox start

  local ip
  ip="$(wait_for_ip)" || { echo "container started but no IP (check ${BRIDGE}/DHCP)"; exit 1; }

  # fresh host key per rebuild: drop the stale host-side entry now
  purge_known_hosts "$ip"
  warn_egress_dns

  provision_and_report
  trap - EXIT
  print_hardening_summary
  warn_public_ipv6
  warn_datacenter_firewall

  echo "sandbox ready."
  print_ssh_line "$ip"
  repeat_key_warnings
}

cmd_down() {
  [ "$EUID" -eq 0 ] || die "must run as root on the Proxmox host"
  lock_or_die down
  guard_ct
  validate_hardening_config
  work_guard down || die "work guard: refusing to park CT $CTID"
  park_sandbox
  echo "$AGENT sandbox parked: disk clobbered (CLOBBER=$CLOBBER), fresh stub at CT $CTID."
  echo "  right-click Start in the Proxmox GUI, or run '$0 up $AGENT', for the next session."
}

cmd_purge() {
  [ "$EUID" -eq 0 ] || die "must run as root on the Proxmox host"
  lock_or_die purge
  guard_ct
  work_guard purge || die "work guard: refusing to purge CT $CTID"
  ct_running && pct stop "$CTID"
  destroy_sandbox
  remove_firewall
  echo "CT $CTID ($AGENT) removed entirely (no stub left in the tree)."
}

# Desktop bundle: copy the managed keypair + an ssh-config snippet +
# per-OS instructions, so the sandbox can be used from a desktop (Windows
# or Linux) instead of the PVE console. The keypair is permanent. What a
# rebuild changes is the SSH host key, which the bundle pins (so export
# again, or let the desktop scripts pin the new one), and the embedded IP,
# unless a DHCP reservation holds it (the MAC is retained across rebuilds,
# so one reservation holds forever).
# Honest cost: the private key then also exists in $EXPORT_DIR and on the
# desktop — delete the export dir after fetching the tarball.
cmd_export() {
  [ "$EUID" -eq 0 ] || die "must run as root on the Proxmox host"
  lock_or_die export
  ct_running || die "sandbox not running; run 'up' first (export embeds the current IP)"
  guard_ct
  [ -n "$SSH_KEY_FILE" ] || die "export needs the managed keypair; SSH_PUBKEY-override keys live outside this script"
  local ip mac hostip key_name hostkey="" pinned=0 re='^ssh-ed25519 [A-Za-z0-9+/]+=*( .*)?$'
  local -a tar_files=()
  ip="$(sandbox_ip)"
  [ -n "$ip" ] || die "no IP for the sandbox (check ${BRIDGE}/DHCP)"
  mac="$(ct_conf "$CTID" | awk -F'[,=]' '/^net0:/ {for (i=1;i<=NF;i++) if ($i=="hwaddr") print $(i+1)}')"
  hostip="${HOST_IP:-$(hostname -I | awk '{print $1}')}"
  if [ "$SSH_KEY_SCOPE" = per-agent ]; then
    key_name="ai-sandbox-${AGENT}"
  else
    key_name="ai-sandbox"
  fi
  hostkey="$(ct_run cat /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | head -n 1)" || true

  umask 077   # the bundle holds a private key: every file in it, the tarball too, starts out readable by root only
  mkdir -p "$EXPORT_DIR"
  chmod 700 "$EXPORT_DIR"
  cp "$SSH_KEY_FILE" "$EXPORT_DIR/${key_name}"
  cp "${SSH_KEY_FILE}.pub" "$EXPORT_DIR/${key_name}.pub"
  chmod 600 "$EXPORT_DIR/${key_name}"
  chmod 644 "$EXPORT_DIR/${key_name}.pub"
  tar_files=("${key_name}" "${key_name}.pub" ssh-config README.txt)

  if [[ "$hostkey" =~ $re ]]; then
    pinned=1
    printf '%s %s\n' "$CTHOST" "$(cut -d' ' -f1,2 <<<"$hostkey")" > "$EXPORT_DIR/${CTHOST}.known_hosts"
    chmod 600 "$EXPORT_DIR/${CTHOST}.known_hosts"
    tar_files+=("${CTHOST}.known_hosts")
  fi

  {
    printf '# %s — prepend or add to ~/.ssh/config (Linux/macOS)\n' "$CTHOST"
    printf '# or %%USERPROFILE%%\\.ssh\\config (Windows). HostName goes stale after each\n'
    printf '# rebuild UNLESS you set a DHCP reservation for the sandbox MAC (see\n'
    printf '# README.txt) — the MAC is permanent, so the reservation holds forever.\n'
    printf 'Host %s\n' "$CTHOST"
    printf '    HostName %s\n' "$ip"
    printf '    User %s\n' "$SANDBOX_USER"
    printf '    IdentityFile ~/.ssh/%s\n' "$key_name"
    printf '    IdentitiesOnly yes\n'
    if [ "$pinned" -eq 1 ]; then
      printf '    # host key pinned from inside CT %s; re-export (or use\n' "$CTID"
      printf '    # ai-sandbox-desktop.sh / ai-sandbox.ps1) after a rebuild\n'
      printf '    HostKeyAlias %s\n' "$CTHOST"
      printf '    UserKnownHostsFile ~/.ssh/%s.known_hosts\n' "$CTHOST"
      printf '    StrictHostKeyChecking yes\n'
    else
      printf '    # container ed25519 host key was not readable during export;\n'
      printf '    # accept-new trusts on first connect and rejects later changes\n'
      printf '    StrictHostKeyChecking accept-new\n'
    fi
  } > "$EXPORT_DIR/ssh-config"

  cat > "$EXPORT_DIR/README.txt" <<EOF
${CTHOST} desktop bundle (exported $(date '+%Y-%m-%d %H:%M'), CT $CTID)
======================================================================

Use the sandbox from your desktop instead of the Proxmox console.

Contents:
  ${key_name}          private key (copy of the host-managed sandbox keypair)
  ${key_name}.pub      public key
  ssh-config          ssh config snippet -> 'ssh ${CTHOST}'
$( [ "$pinned" -eq 1 ] && printf '  %s.known_hosts  pinned container ed25519 host key\n' "$CTHOST" )  README.txt          this file

FIX THE IP (recommended)
------------------------
  The sandbox MAC is permanent - retained on the host across rebuilds -
  so reserve the IP for it on your DHCP server:
    ${mac:-unknown}
  Current sandbox IP: $ip

Linux / macOS
-------------
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  cp ${key_name} ${key_name}.pub ~/.ssh/
$( [ "$pinned" -eq 1 ] && printf '  cp %s.known_hosts ~/.ssh/ && chmod 600 ~/.ssh/%s.known_hosts\n' "$CTHOST" "$CTHOST" )  chmod 600 ~/.ssh/${key_name}
  cat ssh-config >> ~/.ssh/config
  ssh ${CTHOST}

Windows 10+ (built-in OpenSSH; PowerShell or CMD)
-------------------------------------------------
  if not exist "%USERPROFILE%\.ssh" mkdir "%USERPROFILE%\.ssh"
  copy ${key_name} "%USERPROFILE%\.ssh\\${key_name}"
  copy ${key_name}.pub "%USERPROFILE%\.ssh\\${key_name}.pub"
$( [ "$pinned" -eq 1 ] && printf '  copy %s.known_hosts "%%USERPROFILE%%\\.ssh\\%s.known_hosts"\n' "$CTHOST" "$CTHOST" )  type ssh-config >> "%USERPROFILE%\.ssh\config"
  ssh ${CTHOST}

  (no 'ssh' command? Settings > Apps > Optional features > OpenSSH Client,
  then reopen the terminal)

REBUILDS AND HOST KEYS
----------------------
  Every rebuild mints a fresh SSH host key for the sandbox. When a host
  key was pinned in ${CTHOST}.known_hosts, StrictHostKeyChecking yes
  refuses MITM or stale keys; re-run 'export' (or use ai-sandbox.ps1 /
  ai-sandbox-desktop.sh, which re-pin automatically via sshinfo) after a
  rebuild. From a new export, copy ${CTHOST}.known_hosts over the old one.
  If the IP changed too, replace the old 'Host ${CTHOST}' block in your ssh
  config: ssh uses the first one it finds, so a second one does nothing.
  If you use accept-new instead, recover after a rebuild with:
    ssh-keygen -R $ip

PuTTY instead of OpenSSH
------------------------
  puttygen "%USERPROFILE%\.ssh\\${key_name}" -o ${key_name}.ppk
  Host Name: $ip   Port: 22   User: ${SANDBOX_USER}
  (load ${key_name}.ppk under Connection > SSH > Auth > Credentials)
  (each rebuild mints a fresh host key - accept it when PuTTY asks)

Security
--------
  The private key now also lives on this desktop (scope: ${SSH_KEY_SCOPE}).
  It is a dedicated sandbox keypair, not a Proxmox host key. After fetching
  the tarball, delete the host-side copy so the key lives only on host and
  desktop:
    rm -rf $EXPORT_DIR
EOF

  tar -czf "$EXPORT_DIR/ai-sandbox-${AGENT}-desktop.tar.gz" \
      -C "$EXPORT_DIR" "${tar_files[@]}"
  chmod 600 "$EXPORT_DIR/ai-sandbox-${AGENT}-desktop.tar.gz"

  echo "desktop bundle written to $EXPORT_DIR"
  echo "  fetch from your desktop (host SSH must be reachable from your LAN):"
  echo "    scp root@${hostip}:$EXPORT_DIR/ai-sandbox-${AGENT}-desktop.tar.gz ."
  if [ "$(hostname -I | wc -w)" -gt 1 ]; then
    echo "  note: this host is multi-homed ($(hostname -I | awk '{$1=$1};1')) -"
    echo "  if $hostip is not reachable from your desktop, rerun with:"
    echo "    HOST_IP=<reachable-address> $0 export $AGENT"
  fi
  echo "  then follow the README.txt inside; connect with: ssh ${CTHOST}"
  echo "recommended: set a DHCP reservation for the sandbox MAC ${mac:-unknown} -"
  echo "  it is retained across rebuilds, so the IP stays stable forever"
  if [ "$pinned" -eq 1 ]; then
    echo "note: the bundle pins the sandbox's SSH host key, and every rebuild mints a new one. After a rebuild,"
    echo "  re-run 'export' and copy ${CTHOST}.known_hosts again (without a reservation, the IP in ssh-config"
    echo "  can change too), or use ai-sandbox.ps1 / ai-sandbox-desktop.sh, which do this by themselves."
    echo "  The sandbox keypair is permanent."
  else
    echo "warning: could not read the sandbox's SSH host key, so the bundle does not pin it: ssh trusts the key it" >&2
    echo "  meets on the first connect (accept-new) and refuses the new one after a rebuild. Re-run 'export' then." >&2
  fi
  if [ -n "${PROFILE_VSCODE_EXT:-}" ]; then
    echo "VS Code Remote-SSH: add the $PROFILE_LABEL extension to your desktop settings.json"
    echo "  so it installs itself on every connect: \"remote.SSH.defaultExtensions\": [\"$PROFILE_VSCODE_EXT\"]"
  fi
}

# Map a hookscript vmid back to its agent instance. The hook shim is shared
# by every instance and PVE runs it WITHOUT the caller's environment, so the
# CT's own hostname (ai-sandbox-<agent>) is the source of truth; settings
# come from the config files. Not ours -> empty, and the hook does nothing.
hook_agent_for() {   # $1 = vmid; echoes agent or nothing
  local host agent
  host="$(ct_conf "$1" | awk '/^hostname:/ {print $2}')" || return 0
  agent="${host#ai-sandbox-}"
  [ "$agent" != "$host" ] && profile_exists "$agent" && echo "$agent"
  return 0
}

# INTERNAL: entry point for the PVE hookscript shim. PVE calls the shim with
# (vmid, phase); the shim execs this. Phases:
#   pre-start  — allow the boot only if the CT is a pristine stub (see
#                mark_stub_pristine); otherwise abort the Start
#   post-start — wait for IP, provision, log the ssh line
#   pre-stop   — work guard: refuse stops that would lose unextracted work
#   post-stop  — schedule the park ($PARK_UNIT: clobber + fresh stub), which
#                runs once PVE has released the CT (see schedule_park)
# All destructive phases go through guard_ct(): if the CT at $CTID is not
# provably ours, the hook ABORTS the GUI task instead of touching it.
# Hook phases lock with hook_lock(), never lock_or_die: a phase can fire
# from inside `up`'s or `down`'s own pct call, which already holds that
# agent's lock. Lock free -> standalone/GUI task, this hook does the
# phase's work; lock held -> the holder is the triggering operation and
# does the work itself, this hook passes through with exit 0. Locks are
# per agent, so another agent's build never makes this one pass through.
cmd_hook() {
  local vmid="${1:-}" phase="${2:-}" agent
  # One stream for the PVE task log: it reads stdout and stderr separately,
  # so warnings otherwise land out of order (after "ready via GUI").
  exec 2>&1
  [[ "$vmid" =~ ^[0-9]+$ ]] || exit 0
  agent="$(hook_agent_for "$vmid")"
  [ -n "$agent" ] || exit 0
  CTID="$vmid"
  select_agent "$agent"
  case "$phase" in
    pre-start)
      # Runs INSIDE Proxmox's Start task, under the CT's config lock: no
      # pct destroy/create/set on this CT from here (they would time out
      # on that lock). Boot only a pristine stub left by down / GUI Stop;
      # anything else aborts the Start (non-zero exit) with directions.
      # No self-check here: a Start must never fetch, let alone run, code.
      # checked before hook_lock: the park job holds the serial lock, and a
      # lock holder would otherwise make this phase pass through and boot
      # a CT that was never checked (this is also what refuses GUI Restart)
      ! park_job_active || die "pre-start: CT $CTID is still being parked after the last Stop (unit $PARK_UNIT). Wait a minute, then Start again (GUI Restart always hits this: use Stop, then Start). Progress: journalctl -u $PARK_UNIT"
      hook_lock "$phase" || exit 0
      validate_hardening_config
      guard_ct read-only
      stub_is_pristine || die "pre-start: CT $CTID is not a fresh stub (it has booted since it was built, or was not parked by 'down' / GUI Stop). GUI Start cannot rebuild it, because Proxmox holds the CT's lock during Start. On the host, run: $0 up $AGENT"
      stub_firewall_consistent || die "pre-start: firewall settings changed since CT $CTID was parked (FIREWALL=$FIREWALL, EGRESS_POLICY=$EGRESS_POLICY). On the host, run: $0 up $AGENT"
      [ "$(stub_pids_max)" = "$PIDS_MAX" ] || die "pre-start: CT $CTID was parked with PIDS_MAX=$(stub_pids_max), and config.env now says PIDS_MAX=$PIDS_MAX (an older copy of this script set no limit). On the host, run: $0 up $AGENT"
      configure_firewall   # refresh the host-side ruleset (a file under /etc/pve/firewall, not the CT config)
      assert_firewall_in_place start
      clear_stub_marker    # booting now: from here on this is a used disk
      clear_provisioned
      echo "pre-start: CT $CTID is a fresh, never-booted stub - starting it"
      ;;  # PVE now boots the stub; post-start provisions it
    post-start)
      hook_lock "$phase" || exit 0
      trap_provision_failure post-start
      guard_ct read-only
      local ip
      ip="$(wait_for_ip)" || die "post-start: no IP (check ${BRIDGE}/DHCP)"
      purge_known_hosts "$ip"
      warn_egress_dns
      provision_and_report
      trap - EXIT
      print_hardening_summary
      warn_public_ipv6
      warn_datacenter_firewall
      echo "$AGENT sandbox ready via GUI."
      print_ssh_line "$ip"
      repeat_key_warnings
      ;;
    pre-stop)
      # Last moment the sandbox is alive: GUI Stop/Restart cannot
      # prompt, so findings abort the stop (PVE aborts the action when a
      # hookscript exits non-zero) unless the CLI operation running this
      # stop (up, down, purge, or its rescue vzdump) already passed the
      # guard. Read-only; never blocks a clean sandbox.
      work_guard pre-stop || die "work guard: refusing to stop CT $CTID with unextracted work"
      ;;
    post-stop)
      hook_lock "$phase" || exit 0
      # no guard_ct here: it may `pct set` (legacy tag heal), which needs
      # the lock this task holds; the park job guards before it touches
      # anything (clobber_disk and destroy_sandbox both call guard_ct)
      schedule_park
      echo "post-stop: parking the $AGENT sandbox (CT $CTID) once Proxmox releases it (unit $PARK_UNIT, about a minute);"
      echo "  GUI Start works when it is done. Progress: journalctl -u $PARK_UNIT"
      ;;
    *)
      exit 0 ;;
  esac
}

cmd_status() {
  local fw_file="${FW_DIR}/${CTID}.fw" fw_info="none"
  if [ -f "$fw_file" ]; then
    local pol
    pol="$(sed -n 's/.*EGRESS_POLICY=\([^)]*\)).*/\1/p' "$fw_file" | head -n 1)"
    if ! datacenter_firewall_enabled; then
      fw_info="${pol:-custom} (Datacenter firewall OFF)"
    elif ! node_firewall_enabled; then
      fw_info="${pol:-custom} (node host.fw OFF)"
    elif ! pve_firewall_service_active; then
      fw_info="${pol:-custom} (pve-firewall.service inactive)"
    else
      fw_info="${pol:-custom} (enforced)"
    fi
  fi
  if ! ct_exists; then echo "$AGENT: no sandbox (CT $CTID absent)"; exit 0; fi
  if ct_running; then
    local prov
    if is_provisioned; then
      prov="provisioned"
    elif [ -f "$LOCK_FILE" ] && ! flock -n "$LOCK_FILE" true 2>/dev/null; then
      prov="provisioning in progress"
    else
      prov="NOT provisioned (see the Start task log, or run '$0 up $AGENT')"
    fi
    echo "$AGENT: CT $CTID running, ${prov}, ip: $(sandbox_ip), firewall: ${fw_info}"
  else
    if park_job_active; then
      echo "$AGENT: CT $CTID stopped: being parked after GUI Stop (unit $PARK_UNIT); GUI Start works when done, firewall: ${fw_info}"
    elif stub_is_pristine; then
      echo "$AGENT: CT $CTID stopped: fresh stub, ready for GUI Start, firewall: ${fw_info}"
    else
      echo "$AGENT: CT $CTID stopped: NOT a fresh stub (GUI Start will refuse; run '$0 up $AGENT'), firewall: ${fw_info}"
    fi
  fi
  local base
  base="$(ct_golden_base)"
  if [ -n "$base" ]; then
    echo "  built from: golden CT $base$([ "$base" = "$(golden_current)" ] && echo " (current)" || echo " (previous; the next park or up moves it to the current golden)")"
  else
    echo "  built from: full rebuild"
  fi
}

# Every ai-sandbox CT on this node, whichever agent and CTID.
cmd_status_all() {
  local vmid host state ip ready found=0
  printf '%-17s %-6s %-8s %-15s %s\n' AGENT CTID STATE IP PROVISIONED
  for vmid in $(ct_list); do
    host="$(ct_conf "$vmid" | awk '/^hostname:/ {print $2}')"
    case "$host" in ai-sandbox-golden) continue ;; ai-sandbox-?*) ;; *) continue ;; esac
    found=1
    state="stopped"; ct_id_running "$vmid" && state="running"
    ip=""
    [ "$state" = "running" ] && ip="$(sandbox_ip_for "$vmid")"
    ready="-"
    if [ "$state" = "running" ]; then
      ready="NO"
      [ "$(cat "${STATE_DIR}/${host#ai-sandbox-}/provisioned" 2>/dev/null)" = "$vmid" ] && ready="yes"
    fi
    printf '%-17s %-6s %-8s %-15s %s\n' "${host#ai-sandbox-}" "$vmid" "${state:-?}" "${ip:--}" "$ready"
  done
  [ "$found" = 1 ] || echo "(no ai-sandbox CTs on this node)"
  print_golden_summary
}

cmd_agents() {   # [$1 = --meta]
  local a kind
  case "${1:-}" in
    "")
      for a in $(list_profiles); do
        ( "profile_${a}_meta"; printf '%-17s CT %-6s %s\n' "$a" "$PROFILE_CTID" "$PROFILE_LABEL" )
      done ;;
    --meta)
      for a in $(list_profiles); do
        kind="dropin"
        [[ "$BUILTIN_PROFILES" == *" $a "* ]] && kind="builtin"
        (
          PROFILE_SECRET_VAR=""
          "profile_${a}_meta"
          printf '%s\t%s\t%s\t%s\t%s\n' "$a" "$PROFILE_CTID" "$kind" "${PROFILE_SECRET_VAR:--}" "$PROFILE_LABEL"
        )
      done ;;
    *)
      die "usage: $0 agents [--meta]" ;;
  esac
}

# The sandbox's SSH host key, read from inside the container: every rebuild
# mints a new one, so whoever connects pins this instead of trusting
# whatever answers at the sandbox's address.
sandbox_hostkey() {   # prints "ssh-ed25519 <base64>", without the comment
  local key re='^ssh-ed25519 [A-Za-z0-9+/]+=*( .*)?$'
  key="$(ct_run cat /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | head -n 1)" || true
  [[ "$key" =~ $re ]] \
    || die "could not read the $AGENT sandbox's SSH host key (/etc/ssh/ssh_host_ed25519_key.pub in CT $CTID); rebuild it: $0 up $AGENT"
  cut -d' ' -f1,2 <<<"$key"
}

# ssh into the sandbox with the managed key: `ssh <agent> [command...]`.
# The only host key ssh accepts is the one just read from the container. It
# goes in a file of its own, in the lock directory (gone at the next boot,
# rewritten by every `ssh`): your own known_hosts is neither read nor changed.
cmd_ssh() {   # "$@" = optional remote command
  ct_running || die "$AGENT sandbox not running; run '$0 up $AGENT' first"
  guard_ct
  local ip hostkey known tmp keyargs=()
  ip="$(sandbox_ip)"
  [ -n "$ip" ] || die "no IP for the $AGENT sandbox (check ${BRIDGE}/DHCP)"
  hostkey="$(sandbox_hostkey)" || exit 1
  ensure_lock_dir
  known="${LOCK_DIR}/ai-sandbox.${AGENT}.known_hosts"
  tmp="$(mktemp "${LOCK_DIR}/.known_hosts.XXXXXX")" || die "cannot write to $LOCK_DIR"
  printf '%s %s\n' "$CTHOST" "$hostkey" > "$tmp" && mv -f "$tmp" "$known" \
    || { rm -f "$tmp"; die "cannot write $known"; }
  [ -z "$SSH_PUBKEY" ] && keyargs=(-i "$SSH_KEY_FILE" -o IdentitiesOnly=yes)
  exec ssh "${keyargs[@]}" -o HostKeyAlias="$CTHOST" -o UserKnownHostsFile="$known" \
    -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes -- "${SANDBOX_USER}@${ip}" "$@"
}

cmd_shell() {
  ct_running || die "$AGENT sandbox not running; run '$0 up $AGENT' first"
  guard_ct
  pct enter "$CTID"
}

# What a desktop needs to reach the sandbox safely, in one call, as
# KEY=value lines: its IP; its SSH host key, read straight from the
# container (every rebuild mints a new one), so the desktop can pin it
# instead of trusting whatever answers at that IP; and the public half of
# the managed sandbox key, so the desktop can tell its saved copy is stale.
# userkey is left out with an SSH_PUBKEY override (no managed key).
# Optional user= and keyscope= are emitted when non-default (SANDBOX_USER !=
# root or SSH_KEY_SCOPE != shared).
cmd_sshinfo() {
  ct_running || die "$AGENT sandbox not running; run '$0 up $AGENT' first"
  guard_ct
  local ip hostkey
  ip="$(sandbox_ip)"
  [ -n "$ip" ] || die "no IP for the $AGENT sandbox (check ${BRIDGE}/DHCP)"
  hostkey="$(sandbox_hostkey)" || exit 1
  printf 'ip=%s\n' "$ip"
  printf 'hostkey=%s\n' "$hostkey"
  if [ -z "$SSH_PUBKEY" ] && [ -f "${SSH_KEY_FILE}.pub" ]; then
    printf 'userkey=%s\n' "$(head -n 1 "${SSH_KEY_FILE}.pub" | cut -d' ' -f1,2)"
  fi
  [ "$SANDBOX_USER" = root ] || printf 'user=%s\n' "$SANDBOX_USER"
  [ "$SSH_KEY_SCOPE" = shared ] || printf 'keyscope=%s\n' "$SSH_KEY_SCOPE"
}

# Manual self-update: install main's copy explicitly. Works regardless of
# AUTO_UPDATE; never re-execs. cmp against the current file first so a
# no-op is quiet.
cmd_update() {
  [ "$EUID" -eq 0 ] || die "must run as root on the Proxmox host"
  local self self_dir tmp bak repo
  if repo="$(script_git_checkout)"; then
    die "this copy lives in the git checkout at $repo - update it with: git -C $repo pull"
  fi
  self="$(readlink -f "$0")"
  self_dir="$(dirname "$self")"
  tmp="$(mktemp "${self_dir}/.ai-sandbox.update.XXXXXX")" || die "mktemp failed"
  if ! fetch_current_script "$tmp" 60; then
    rm -f "$tmp"
    die "could not fetch/validate $RAW_URL"
  fi
  if cmp -s "$self" "$tmp"; then
    rm -f "$tmp"
    echo "script already current: $self"
    return 0
  fi
  bak="$(install_current_script "$tmp")" || { rm -f "$tmp"; exit 1; }
  echo "updated $self from main (previous copy: $bak)"
}

# --------------------------- dispatch ---------------------------------------
BUILTIN_PROFILES=" $(list_profiles) "
load_dropin_profiles

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
  up|down|purge|reset|shell|ip|sshinfo|export) select_agent "${1:-}" ;;
  ssh)    # ssh <agent> [command...]; the agent may come from AGENT= instead
    if [ $# -gt 0 ] && profile_exists "$1"; then select_agent "$1"; shift
    else select_agent ""; fi ;;
  status) if [ -n "${1:-${AGENT:-}}" ]; then select_agent "${1:-}"; else load_config_file "${STATE_DIR}/config.env"; resolve_lock_paths; fi ;;
  bake)   select_golden ;;
  refresh-stub) select_agent "${1:-}" ;;
  timer|update) load_config_file "${STATE_DIR}/config.env"; resolve_lock_paths ;;
  park-deferred)   # <agent> <vmid>: the vmid wins over config, as in hooks
    [[ "${2:-}" =~ ^[0-9]+$ ]] || die "park-deferred: usage: $0 park-deferred <agent> <vmid>"
    CTID="$2"; select_agent "${1:-}" ;;
esac
case "$cmd" in
  up)     cmd_up ;;
  down)   cmd_down ;;
  purge)  cmd_purge ;;
  reset)  cmd_down; cmd_up ;;
  status) if [ -n "${AGENT:-}" ]; then cmd_status; else cmd_status_all; fi ;;
  ip)     sandbox_ip ;;
  sshinfo) cmd_sshinfo ;;
  shell)  cmd_shell ;;
  ssh)    cmd_ssh "$@" ;;
  export) cmd_export ;;
  agents) cmd_agents "${1:-}" ;;
  update) cmd_update ;;
  hook)   cmd_hook "$@" ;;
  park-deferred) cmd_park_deferred ;;
  bake)   cmd_bake ;;
  refresh-stub) cmd_refresh_stub ;;
  timer)  cmd_timer "${1:-}" ;;
  *) awk 'NR == 1 || /^# ====/ {next} /^set -/ {exit} /^#/ {sub(/^# ?/, ""); print}' "$0"; exit 1 ;;
esac

# --------------------------- usage patterns (optional) -----------------------
# Rebuild a sandbox on every host boot (even if a stale CT survived a crash):
# save as /etc/cron.d/ai-sandbox
#
#   @reboot root /root/ai-sandbox.sh up mistral >> /var/log/ai-sandbox.log 2>&1
#
# Or an on-demand session (recommended for single-use): `up` before the
# agent starts, `down` after review:
#
#   ai-sandbox.sh up claude && ssh -i /root/.ai-sandbox/ssh/ai-sandbox root@$(ai-sandbox.sh ip claude) ; ai-sandbox.sh down claude
