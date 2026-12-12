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
# and switch inside a session with /models.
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
# OpenAI-compatible "deepseek" provider holding the key, and the default
# model. DeepSeek is not a built-in OpenCode provider, so it is declared
# here. The key goes in the file, not the environment: OpenCode's shared
# background service does not inherit a shell's variables.
profile_opencode_credentials() {
  local key model tmp
  key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  [ -n "$key" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE"
  [[ "$key" =~ ^[A-Za-z0-9_.-]+$ ]] || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
  model="${OPENCODE_MODEL:-deepseek/deepseek-v4-pro}"
  # provider/model only, so a config value can never break out of the JSON string
  [[ "$model" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.:/-]+$ ]] || die "invalid OPENCODE_MODEL '$model' (expected provider/model)"
  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
{
  "\$schema": "https://opencode.ai/config.json",
  "providers": {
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
  },
  "model": "$model"
}
EOF
  ct_push_file "$tmp" /root/.config/opencode/opencode.json 600 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.config/opencode/opencode.json; default $model)"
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
