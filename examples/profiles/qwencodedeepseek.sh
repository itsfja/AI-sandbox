# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: Qwen Code on DeepSeek (agent "qwencodedeepseek", CT 1061).
#
# Qwen Code, the terminal coding agent from Alibaba's Qwen team (a fork of
# Gemini CLI), with DeepSeek as an OpenAI-compatible model provider. No
# Qwen account is involved: only a DeepSeek Platform key. Run `qwen` in a
# terminal (in VS Code's, over Remote-SSH, or with `ssh`).
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/qwencodedeepseek.sh /root/.ai-sandbox/profiles/qwencodedeepseek.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go; or copy the
# built-in deepseek agent's secrets.env):
#   install -d -m 700 /root/.ai-sandbox/qwencodedeepseek
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/qwencodedeepseek/secrets.env
#   chmod 600 /root/.ai-sandbox/qwencodedeepseek/secrets.env
#   /root/ai-sandbox.sh up qwencodedeepseek
#
# Models: deepseek-v4-pro (default) and deepseek-flash; switch inside Qwen
# Code with /model, or pick the default in
# /root/.ai-sandbox/qwencodedeepseek/config.env:
#   QWEN_MODEL=deepseek-flash
#
# Tried end to end in a sandbox in December 2026 (Qwen Code 0.30.0,
# deepseek-v4-pro): a task that writes a file and runs a shell command
# works, with DeepSeek's thinking on, also with this profile's system
# settings in place and with a project that has its own .env.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_qwencodedeepseek_meta() {
  PROFILE_CTID=1061
  PROFILE_LABEL="Qwen Code on DeepSeek"
  PROFILE_VSCODE_EXT=""   # no extension is set up here; use the terminal
}

# Qwen Code needs Node 22+, so unlike the other npm-based profiles this
# step also replaces a Node 20 or 21; NodeSource ships 22.
profile_qwencodedeepseek_install() {
  cat <<'EOF'
if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 22 ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 nodejs
fi
npm install -g --no-fund --no-audit @qwen-code/qwen-code
EOF
}

profile_qwencodedeepseek_verify() { echo "qwen --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). It goes in
# /root/.qwen/.env (mode 600), which Qwen Code loads at start, even in a
# project with its own .env; Qwen's settings name only the variable
# (envKey), never the key. Like any variable Qwen loads, it is also in the
# environment of the shell commands Qwen runs. /root/.qwen/settings.json
# adds DeepSeek's models as OpenAI-compatible providers and picks the
# default.
profile_qwencodedeepseek_credentials() {
  local key model tmp id ids=() i
  key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  [ -n "$key" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE"
  [[ "$key" =~ ^[A-Za-z0-9_.-]+$ ]] || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
  model="${QWEN_MODEL:-deepseek-v4-pro}"
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid QWEN_MODEL '$model' (expected a model id such as deepseek-flash)"
  ids=(deepseek-v4-pro deepseek-flash)
  case " ${ids[*]} " in *" $model "*) ;; *) ids+=("$model") ;; esac
  tmp="$(mktemp)"
  printf 'DEEPSEEK_API_KEY=%s\n' "$key" > "$tmp"
  ct_push_file "$tmp" /root/.qwen/.env 600 || { rm -f "$tmp"; return 1; }
  {
    echo "{"
    echo '  "modelProviders": {'
    echo '    "openai": ['
    for i in "${!ids[@]}"; do
      id="${ids[$i]}"
      printf '      { "id": "%s", "name": "%s", "baseUrl": "https://api.deepseek.com/v1", "envKey": "DEEPSEEK_API_KEY" }%s\n' \
        "$id" "$id" "$([ "$i" -lt $((${#ids[@]} - 1)) ] && echo ,)"
    done
    echo '    ]'
    echo '  },'
    echo '  "security": { "auth": { "selectedType": "openai" } },'
    printf '  "model": { "name": "%s" }\n' "$model"
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /root/.qwen/settings.json 600 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.qwen/.env; $model via DeepSeek's OpenAI-compatible API)"
  if declare -F deepseek_key_check >/dev/null; then deepseek_key_check "$key"; fi
}

profile_qwencodedeepseek_credential_paths() { echo /root/.qwen/.env; }

profile_qwencodedeepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys (or copy the deepseek agent's secrets.env), then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# /etc/qwen-code/settings.json: Qwen Code's system settings, which override
# user and project settings but not command-line flags. Qwen Code has no
# setting that refuses a flag, so the approval mode and the MCP list are
# defaults, not locks.
#   always              no usage statistics sent to the Qwen team
#   AGENT_AUTO_APPROVE  approval mode "default" (ask before changes), which
#                       no settings file can change; `qwen --yolo` still
#                       can. On: "yolo".
#   AGENT_MCP           an empty mcp.allowed list: no MCP server starts,
#                       unless `--allowed-mcp-server-names` names one
#   AGENT_CONNECTORS    sign-in locked to the OpenAI-compatible provider
#                       (security.auth.enforcedType): no Qwen account
#                       sign-in
profile_qwencodedeepseek_policy() {
  local tmp parts=() i mode=default
  [ "$AGENT_AUTO_APPROVE" = on ] && mode=yolo
  parts+=('"privacy": { "usageStatisticsEnabled": false }' "\"tools\": { \"approvalMode\": \"$mode\" }")
  [ "$AGENT_MCP" = on ] || parts+=('"mcp": { "allowed": [] }')
  [ "$AGENT_CONNECTORS" = on ] || parts+=('"security": { "auth": { "enforcedType": "openai" } }')
  tmp="$(mktemp)"
  {
    echo "{"
    for i in "${!parts[@]}"; do
      printf '  %s%s\n' "${parts[$i]}" "$([ "$i" -lt $((${#parts[@]} - 1)) ] && echo ,)"
    done
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /etc/qwen-code/settings.json 444 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "hardening: injected /etc/qwen-code/settings.json"
}
