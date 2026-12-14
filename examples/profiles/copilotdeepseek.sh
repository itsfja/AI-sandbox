# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: GitHub Copilot CLI on DeepSeek (agent "copilotdeepseek", CT 1060).
#
# GitHub's Copilot CLI with DeepSeek as a "bring your own key" (BYOK)
# model provider. With your own provider, Copilot needs no GitHub account
# and no Copilot subscription: only a DeepSeek Platform key. The Copilot
# extension for VS Code does not use these settings (it needs a GitHub
# sign-in): run `copilot` in a terminal (in VS Code's, over Remote-SSH, or
# with `ssh`).
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/copilotdeepseek.sh /root/.ai-sandbox/profiles/copilotdeepseek.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go; or copy the
# built-in deepseek agent's secrets.env):
#   install -d -m 700 /root/.ai-sandbox/copilotdeepseek
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/copilotdeepseek/secrets.env
#   chmod 600 /root/.ai-sandbox/copilotdeepseek/secrets.env
#   /root/ai-sandbox.sh up copilotdeepseek
#
# Models: deepseek-v4-pro (default) and deepseek-flash; switch inside
# Copilot with /model, or pick the default in
# /root/.ai-sandbox/copilotdeepseek/config.env:
#   COPILOT_MODEL=deepseek-flash
# The context window and output limit Copilot plans with come from
# DEEPSEEK_CONTEXT_TOKENS (default 1000000) and DEEPSEEK_MAX_OUTPUT_TOKENS
# (default 128000), as for the built-in deepseek agent.
#
# Tried end to end in a sandbox in December 2026 (Copilot CLI 1.0.125,
# deepseek-v4-pro, offline mode): a task that writes a file and runs a
# shell command works, with DeepSeek's thinking on. The npm package is a
# small loader; its first run (the verify step below, so at bake time)
# downloads Copilot's runtime, about 360 MB, into /root/.cache/copilot.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_copilotdeepseek_meta() {
  PROFILE_CTID=1060
  PROFILE_LABEL="GitHub Copilot CLI on DeepSeek"
  PROFILE_VSCODE_EXT=""   # the Copilot extension needs a GitHub sign-in; use the terminal
}

# Node 20+ comes from NodeSource when the CT has none (Debian 12 ships 18),
# the same step as the other npm-based profiles.
profile_copilotdeepseek_install() {
  cat <<'EOF'
if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 nodejs
fi
npm install -g --no-fund --no-audit @github/copilot
EOF
}

profile_copilotdeepseek_verify() { echo "copilot --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). It goes in
# /root/.copilot/providers.json (mode 600), Copilot's own file for BYOK
# providers, which treats every value literally. DeepSeek is added as an
# OpenAI-compatible provider (chat completions) with its two models, and
# /root/.copilot/settings.json makes the chosen one the default.
profile_copilotdeepseek_credentials() {
  local key model ctx out tmp id ids=() i
  key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  [ -n "$key" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE"
  [[ "$key" =~ ^[A-Za-z0-9_.-]+$ ]] || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
  model="${COPILOT_MODEL:-deepseek-v4-pro}"
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid COPILOT_MODEL '$model' (expected a model id such as deepseek-flash)"
  ctx="${DEEPSEEK_CONTEXT_TOKENS:-1000000}"
  out="${DEEPSEEK_MAX_OUTPUT_TOKENS:-128000}"
  [[ "$ctx" =~ ^[0-9]{1,9}$ && "$out" =~ ^[0-9]{1,9}$ ]] \
    || die "DEEPSEEK_CONTEXT_TOKENS / DEEPSEEK_MAX_OUTPUT_TOKENS must be plain token counts"
  [ "$out" -lt "$ctx" ] || die "DEEPSEEK_MAX_OUTPUT_TOKENS ($out) must be below DEEPSEEK_CONTEXT_TOKENS ($ctx)"
  ids=(deepseek-v4-pro deepseek-flash)
  case " ${ids[*]} " in *" $model "*) ;; *) ids+=("$model") ;; esac
  tmp="$(mktemp)"
  {
    echo "{"
    echo '  "providers": ['
    printf '    { "name": "deepseek", "type": "openai", "baseUrl": "https://api.deepseek.com/v1", "apiKey": "%s" }\n' "$key"
    echo '  ],'
    echo '  "models": ['
    for i in "${!ids[@]}"; do
      id="${ids[$i]}"
      printf '    { "id": "%s", "provider": "deepseek", "maxContextWindowTokens": %s, "maxPromptTokens": %s, "maxOutputTokens": %s,\n' \
        "$id" "$ctx" "$((ctx - out))" "$out"
      printf '      "capabilities": { "supports": { "toolCalls": true, "streaming": true } } }%s\n' \
        "$([ "$i" -lt $((${#ids[@]} - 1)) ] && echo ,)"
    done
    echo '  ]'
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /root/.copilot/providers.json 600 || { rm -f "$tmp"; return 1; }
  printf '{\n  "model": "deepseek/%s"\n}\n' "$model" > "$tmp"
  ct_push_file "$tmp" /root/.copilot/settings.json 600 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.copilot/providers.json; deepseek/$model via DeepSeek's OpenAI-compatible API)"
  if declare -F deepseek_key_check >/dev/null; then deepseek_key_check "$key"; fi
}

profile_copilotdeepseek_credential_paths() { echo /root/.copilot/providers.json; }

profile_copilotdeepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys (or copy the deepseek agent's secrets.env), then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# /etc/github-copilot/managed-settings.json: Copilot's managed (admin)
# settings, which user and repository settings cannot loosen.
#   AGENT_AUTO_APPROVE  permissions.disableBypassPermissionsMode: no
#                       --allow-all / --yolo, nor the per-tool allow-all
#                       flags (Copilot warns and asks instead)
#   AGENT_MCP           an empty allowedMcpServers: no MCP server loads
#                       (Copilot's own built-in servers are exempt)
#   AGENT_CONNECTORS    remoteControl off, and COPILOT_OFFLINE=true in
#                       /etc/environment for every SSH session: no GitHub
#                       sign-in, GitHub MCP server, cloud agent, sharing,
#                       auto-update or telemetry, and no web tools. Copilot
#                       still sends usage data to GitHub without it, even
#                       with your own provider and no sign-in.
profile_copilotdeepseek_policy() {
  local tmp parts=() i
  [ "$AGENT_AUTO_APPROVE" = on ] || parts+=('"permissions": { "disableBypassPermissionsMode": true }')
  [ "$AGENT_MCP" = on ] || parts+=('"allowedMcpServers": []')
  [ "$AGENT_CONNECTORS" = on ] || parts+=('"remoteControl": { "mode": "disabled" }')
  tmp="$(mktemp)"
  {
    echo "{"
    for i in "${!parts[@]}"; do
      printf '  %s%s\n' "${parts[$i]}" "$([ "$i" -lt $((${#parts[@]} - 1)) ] && echo ,)"
    done
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /etc/github-copilot/managed-settings.json 444 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  if [ "$AGENT_CONNECTORS" != on ]; then
    ct_run bash -c 'grep -qx COPILOT_OFFLINE=true /etc/environment 2>/dev/null || echo COPILOT_OFFLINE=true >> /etc/environment' \
      || return 1
  fi
  echo "hardening: injected /etc/github-copilot/managed-settings.json$([ "$AGENT_CONNECTORS" = on ] || echo ', COPILOT_OFFLINE=true in /etc/environment')"
}
