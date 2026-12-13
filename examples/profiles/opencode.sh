# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: OpenCode on DeepSeek (agent "opencode", CT 1056).
#
# OpenCode (opencode.ai, npm @opencode/cli) is an open-source terminal
# coding agent that talks to any OpenAI-compatible API. This profile points
# it at DeepSeek's OpenAI-compatible endpoint with a DeepSeek Platform key,
# the same key the built-in `deepseek` agent uses.
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/opencode.sh /root/.ai-sandbox/profiles/opencode.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go):
#   install -d -m 700 /root/.ai-sandbox/opencode
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/opencode/secrets.env
#   chmod 600 /root/.ai-sandbox/opencode/secrets.env
#   /root/ai-sandbox.sh up opencode
#
# Models: deepseek-v4-pro (default) and deepseek-flash, offered as
# deepseek/deepseek-v4-pro and deepseek/deepseek-flash. Pick the default in
# /root/.ai-sandbox/opencode/config.env:
#   OPENCODE_MODEL=deepseek/deepseek-flash
# and switch inside a session with /models. A local llama-server can be
# added as a free, offline model: see LOCAL_LLM_URL below.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").
# Written against the OpenCode V2 docs (config, providers, permissions,
# policies, enterprise); treat it as an example to adapt, and test it on
# your host.

profile_opencode_meta() {
  PROFILE_CTID=1056
  PROFILE_LABEL="OpenCode on DeepSeek"
  PROFILE_VSCODE_EXT=""   # the OpenCode docs name no extension ID; use the terminal
}

# OpenCode ships as an npm package whose postinstall picks the native
# binary. Node 20+ comes from NodeSource when the CT has none (Debian 12
# ships 18); in a golden template that also bakes Gemini or Codex, Node is
# already there and this step is skipped.
profile_opencode_install() {
  cat <<'EOF'
if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 nodejs
fi
npm install -g --no-fund --no-audit @opencode/cli
EOF
}

profile_opencode_verify() { echo "opencode --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). Written as
# the user config ~/.config/opencode/opencode.json (mode 600): a custom
# OpenAI-compatible "deepseek" provider holding the key, an optional "local"
# provider (LOCAL_LLM_URL, below), and the default model. DeepSeek is not a
# built-in OpenCode provider, so it is declared here. The key goes in the
# file, not the environment: OpenCode's shared background service does not
# inherit a shell's variables.
#
# Local model (optional), in /root/.ai-sandbox/opencode/config.env:
#   LOCAL_LLM_URL=http://192.168.3.50:8080/v1   # llama-server's OpenAI-compatible API
#   LOCAL_LLM_MODEL=local-model                 # the model id it serves (default local-model)
# adds the provider "local" (local/<model> in /models). With no
# DEEPSEEK_API_KEY in secrets.env (an empty file is enough), the local model
# is the only one and the default. The sandbox firewall drops LAN addresses
# (EGRESS_POLICY=lan-block) or everything not allowed (strict), so the
# llama-server address and port must be in EGRESS_ALLOW (for the example,
# EGRESS_ALLOW=192.168.3.50:8080): a deliberate, narrow hole, which this
# profile names but never opens itself.
profile_opencode_credentials() {
  local key model tmp url lmodel host port providers=() i
  key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  url="${LOCAL_LLM_URL:-}"
  lmodel="${LOCAL_LLM_MODEL:-local-model}"
  [ -n "$key" ] || [ -n "$url" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE (and no LOCAL_LLM_URL in config.env)"
  if [ -n "$key" ]; then
    [[ "$key" =~ ^[A-Za-z0-9_.-]+$ ]] || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
    providers+=("$(cat <<EOF
    "deepseek": {
      "name": "DeepSeek",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "https://api.deepseek.com/v1",
        "apiKey": "$key"
      },
      "models": {
        "deepseek-v4-pro": { "name": "DeepSeek V4 Pro" },
        "deepseek-flash": { "name": "DeepSeek Flash" }
      }
    }
EOF
)")
  fi
  if [ -n "$url" ]; then
    # plain http(s)://host[:port][/path], so it can never break out of the JSON string
    [[ "$url" =~ ^https?://([A-Za-z0-9.-]+)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] \
      || die "invalid LOCAL_LLM_URL '$url' (expected http://<address>:<port>/v1)"
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]#:}"
    [ -n "$port" ] || { [[ "$url" == https:* ]] && port=443 || port=80; }
    [[ "$lmodel" =~ ^[A-Za-z0-9_.:-]+$ ]] || die "invalid LOCAL_LLM_MODEL '$lmodel'"
    case "$host" in
      localhost|127.*|0.0.0.0)
        die "LOCAL_LLM_URL points at the sandbox itself ($host); use the address of the machine that runs llama-server" ;;
    esac
    profile_opencode_egress_note "$host" "$((10#$port))"
    providers+=("$(cat <<EOF
    "local": {
      "name": "Local llama-server",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "$url",
        "apiKey": "sk-no-key-required"
      },
      "models": {
        "$lmodel": { "name": "Local model ($lmodel)" }
      }
    }
EOF
)")
  fi
  if [ -n "$key" ]; then model="${OPENCODE_MODEL:-deepseek/deepseek-v4-pro}"; else model="${OPENCODE_MODEL:-local/$lmodel}"; fi
  # provider/model only, so a config value can never break out of the JSON string
  [[ "$model" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.:/-]+$ ]] || die "invalid OPENCODE_MODEL '$model' (expected provider/model)"
  tmp="$(mktemp)"
  {
    echo "{"
    echo '  "$schema": "https://opencode.ai/config.json",'
    echo '  "providers": {'
    for i in "${!providers[@]}"; do
      printf '%s%s\n' "${providers[$i]}" "$([ "$i" -lt $((${#providers[@]} - 1)) ] && echo ,)"
    done
    echo '  },'
    printf '  "model": "%s"\n' "$model"
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /root/.config/opencode/opencode.json 600 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.config/opencode/opencode.json; default $model${url:+; local model via $url})"
  # say now if DeepSeek refuses the key (an ai-sandbox.sh older than its key
  # check has no deepseek_key_check, and then this is skipped)
  if [ -n "$key" ] && declare -F deepseek_key_check >/dev/null; then
    deepseek_key_check "$key" "DeepSeek's models in OpenCode"
  fi
}

# Warn when the sandbox firewall will drop traffic to LOCAL_LLM_URL's host
# and port: EGRESS_POLICY=strict drops everything not in EGRESS_ALLOW,
# lan-block drops private, loopback, link-local and CGNAT IPv4 (and names
# that resolve to them, which the host cannot check here). An EGRESS_ALLOW
# entry covers it when its address or CIDR does and it has no port or this
# port (over TCP).
profile_opencode_egress_note() {   # $1 = host from LOCAL_LLM_URL, $2 = its port
  local h="$1" port="$2" o1 o2 o3 o4 a e bits n1 n2 n3 n4 b mask private=0
  [ "${EGRESS_POLICY:-lan-block}" != off ] || return 0
  if [[ ! "$h" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    echo "note: LOCAL_LLM_URL uses a name ($h); if it resolves to a LAN address, the sandbox firewall drops it unless EGRESS_ALLOW lists that address and port (ADDRESS:$port)" >&2
    return 0
  fi
  o1="${BASH_REMATCH[1]}"; o2="${BASH_REMATCH[2]}"; o3="${BASH_REMATCH[3]}"; o4="${BASH_REMATCH[4]}"
  a=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
  if [ "$o1" -eq 10 ] || { [ "$o1" -eq 172 ] && [ "$o2" -ge 16 ] && [ "$o2" -le 31 ]; } \
     || { [ "$o1" -eq 192 ] && [ "$o2" -eq 168 ]; } || { [ "$o1" -eq 169 ] && [ "$o2" -eq 254 ]; } \
     || { [ "$o1" -eq 100 ] && [ "$o2" -ge 64 ] && [ "$o2" -le 127 ]; }; then
    private=1
  fi
  [ "$EGRESS_POLICY" = strict ] || [ "$private" -eq 1 ] || return 0
  while IFS= read -r e; do
    [[ "$e" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?(:([0-9]{1,5})(/(tcp|udp))?)?$ ]] || continue
    n1="${BASH_REMATCH[1]}"; n2="${BASH_REMATCH[2]}"; n3="${BASH_REMATCH[3]}"; n4="${BASH_REMATCH[4]}"
    bits="${BASH_REMATCH[6]:-32}"
    if [ -n "${BASH_REMATCH[8]}" ]; then   # narrowed to one port: this one, over TCP?
      [ "$((10#${BASH_REMATCH[8]}))" -eq "$port" ] && [ "${BASH_REMATCH[10]:-tcp}" = tcp ] || continue
    fi
    b=$(( (n1 << 24) | (n2 << 16) | (n3 << 8) | n4 ))
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
    [ $(( a & mask )) -eq $(( b & mask )) ] && return 0
  done < <(csv_entries "${EGRESS_ALLOW:-}")
  echo "warning: EGRESS_POLICY=$EGRESS_POLICY drops traffic to $h port $port, so OpenCode cannot reach LOCAL_LLM_URL." >&2
  echo "  to allow just that port, add EGRESS_ALLOW=$h:$port to ${STATE_DIR}/${AGENT}/config.env, then run: up $AGENT" >&2
}

profile_opencode_credential_paths() { echo /root/.config/opencode/opencode.json; }

profile_opencode_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys, then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# /etc/opencode/opencode.json is OpenCode's system config: the highest
# layer, which user and project files cannot override. `policies` there only
# ever tighten (a deny cannot be lifted by permissions or a project file).
#   always              no self-update (the CT is rebuilt anyway), no remote
#                       pairing of the background service
#   AGENT_AUTO_APPROVE  shell and edit ask first; approvals cannot be saved
#                       ("always allow") and shell is never auto-approved
#   AGENT_MCP           every MCP server denied, however it was configured
#   AGENT_CONNECTORS    plugins, the OpenCode cloud integration and its
#                       hosted models (provider "opencode") denied
profile_opencode_policy() {
  local tmp pol=() perm=() i
  pol+=('{ "action": "experimental.server.pair", "resource": "*", "effect": "deny" }')
  if [ "$AGENT_AUTO_APPROVE" != on ]; then
    perm+=('{ "action": "shell", "resource": "*", "effect": "ask" }'
           '{ "action": "edit", "resource": "*", "effect": "ask" }')
    pol+=('{ "action": "experimental.permission.save", "resource": "*", "effect": "deny" }'
          '{ "action": "experimental.tool.auto", "resource": "shell:*", "effect": "deny" }')
  fi
  [ "$AGENT_MCP" = on ] || pol+=('{ "action": "mcp.use", "resource": "*", "effect": "deny" }')
  if [ "$AGENT_CONNECTORS" != on ]; then
    pol+=('{ "action": "plugin.use", "resource": "*", "effect": "deny" }'
          '{ "action": "integration.connect", "resource": "opencode", "effect": "deny" }'
          '{ "action": "integration.use", "resource": "opencode", "effect": "deny" }'
          '{ "action": "provider.use", "resource": "opencode", "effect": "deny" }')
  fi
  tmp="$(mktemp)"
  {
    echo "{"
    echo '  "$schema": "https://opencode.ai/config.json",'
    echo '  "update": "disable",'
    if [ "${#perm[@]}" -gt 0 ]; then
      echo '  "permissions": ['
      for i in "${!perm[@]}"; do
        printf '    %s%s\n' "${perm[$i]}" "$([ "$i" -lt $((${#perm[@]} - 1)) ] && echo ,)"
      done
      echo '  ],'
    fi
    echo '  "policies": ['
    for i in "${!pol[@]}"; do
      printf '    %s%s\n' "${pol[$i]}" "$([ "$i" -lt $((${#pol[@]} - 1)) ] && echo ,)"
    done
    echo '  ]'
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /etc/opencode/opencode.json 444 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "hardening: injected /etc/opencode/opencode.json"
}
