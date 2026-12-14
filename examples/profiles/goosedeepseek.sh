# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: Goose on DeepSeek (agent "goosedeepseek", CT 1064).
#
# Goose, the open-source agent first built at Block (now at
# github.com/aaif-goose/goose), with DeepSeek as a custom provider over
# DeepSeek's OpenAI-compatible API: Goose has no built-in DeepSeek
# provider. No Goose account is involved, only a DeepSeek Platform key.
# Run `goose session` in a terminal (in VS Code's, over Remote-SSH, or
# with `ssh`).
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/goosedeepseek.sh /root/.ai-sandbox/profiles/goosedeepseek.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go; or copy the
# built-in deepseek agent's secrets.env):
#   install -d -m 700 /root/.ai-sandbox/goosedeepseek
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/goosedeepseek/secrets.env
#   chmod 600 /root/.ai-sandbox/goosedeepseek/secrets.env
#   /root/ai-sandbox.sh up goosedeepseek
#
# Models: deepseek-v4-pro (default) and deepseek-flash, with
# DEEPSEEK_CONTEXT_TOKENS (default 1000000) as their context size. Pick the
# default in /root/.ai-sandbox/goosedeepseek/config.env:
#   GOOSE_MODEL=deepseek-flash
#
# Tried end to end in a sandbox in December 2026 (Goose 1.63.0,
# deepseek-v4-pro): a task that writes a file and runs a shell command
# works with DeepSeek's thinking on.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_goosedeepseek_meta() {
  PROFILE_CTID=1064
  PROFILE_LABEL="Goose on DeepSeek"
  PROFILE_VSCODE_EXT=""   # Goose has no VS Code extension; use the terminal
}

# Goose's own install script puts its single program (about 200 MB) in
# /usr/local/bin. The Linux release is a .tar.bz2.
profile_goosedeepseek_install() {
  cat <<'EOF'
command -v bzip2 >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 bzip2; }
curl -fsSL https://github.com/aaif-goose/goose/releases/download/stable/download_cli.sh | GOOSE_BIN_DIR=/usr/local/bin CONFIGURE=false bash
EOF
}

profile_goosedeepseek_verify() { echo "goose --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). It goes in
# Goose's file-based secret store, /root/.config/goose/secrets.yaml (mode
# 600; the sandbox has no system keyring), so it is never in an
# environment variable the shell commands Goose runs could read. The
# custom provider, custom_providers/deepseek.json, names DeepSeek's API and
# models and says which secret holds the key.
profile_goosedeepseek_credentials() {
  local key model ctx id ids=() i
  key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  [ -n "$key" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE"
  [[ "$key" =~ ^[A-Za-z0-9_.+/=-]+$ ]] || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
  model="${GOOSE_MODEL:-deepseek-v4-pro}"
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid GOOSE_MODEL '$model' (expected a model id such as deepseek-flash)"
  ctx="${DEEPSEEK_CONTEXT_TOKENS:-1000000}"
  [[ "$ctx" =~ ^[0-9]{1,9}$ ]] && [ "$ctx" -gt 0 ] || die "invalid DEEPSEEK_CONTEXT_TOKENS '$ctx' (expected a token count)"
  ids=(deepseek-v4-pro deepseek-flash)
  case " ${ids[*]} " in *" $model "*) ;; *) ids+=("$model") ;; esac
  printf 'DEEPSEEK_API_KEY: %s\n' "$key" \
    | ct_push_stdin /root/.config/goose/secrets.yaml 600 || return 1
  {
    echo "{"
    echo '  "name": "deepseek",'
    echo '  "engine": "openai",'
    echo '  "display_name": "DeepSeek",'
    echo '  "description": "DeepSeek'"'"'s OpenAI-compatible API",'
    echo '  "api_key_env": "DEEPSEEK_API_KEY",'
    echo '  "base_url": "https://api.deepseek.com",'
    echo '  "models": ['
    for i in "${!ids[@]}"; do
      id="${ids[$i]}"
      printf '    { "name": "%s", "context_limit": %s }%s\n' "$id" "$ctx" "$([ "$i" -lt $((${#ids[@]} - 1)) ] && echo ,)"
    done
    echo '  ],'
    echo '  "supports_streaming": true,'
    echo '  "preserves_thinking": true'
    echo "}"
  } | ct_push_stdin /root/.config/goose/custom_providers/deepseek.json 644 || return 1
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.config/goose/secrets.yaml; $model via a DeepSeek custom provider)"
  if declare -F deepseek_key_check >/dev/null; then deepseek_key_check "$key"; fi
  # GOOSE_PROVIDER / GOOSE_DISABLE_KEYRING live in config.yaml, which the
  # policy step writes; with AGENT_HARDEN=off it never runs, so write the
  # functional settings here (same pattern as profile_mistral_config).
  [ "$AGENT_HARDEN" = on ] || profile_goosedeepseek_config
}

profile_goosedeepseek_credential_paths() { echo /root/.config/goose/secrets.yaml; }

profile_goosedeepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys (or copy the deepseek agent's secrets.env), then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# /root/.config/goose/config.yaml (mode 600): DeepSeek as the provider, the
# file-based secret store, and (when AGENT_HARDEN=on) the defaults below.
# Goose has no settings a user cannot change, so these are defaults, not locks.
#   always (hardened)   no telemetry
#   AGENT_AUTO_APPROVE  GOOSE_MODE smart_approve: in a session Goose asks
#                       before actions that change things, and a one-off
#                       `goose run` refuses them (Goose needs a terminal to
#                       ask). On: auto, Goose's own default.
#   AGENT_MCP           the extension manager off, so the agent cannot find
#                       and turn on extensions (MCP servers) by itself;
#                       Goose's other default extensions stay as they are
#   AGENT_CONNECTORS    nothing to turn off: Goose's gateways to chat
#                       platforms need setting up by hand
profile_goosedeepseek_config() {
  local model mode=smart_approve
  model="${GOOSE_MODEL:-deepseek-v4-pro}"
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid GOOSE_MODEL '$model' (expected a model id such as deepseek-flash)"
  [ "$AGENT_AUTO_APPROVE" = on ] && mode=auto
  {
    echo "GOOSE_PROVIDER: deepseek"
    echo "GOOSE_MODEL: $model"
    echo "GOOSE_DISABLE_KEYRING: true"
    if [ "$AGENT_HARDEN" = on ]; then
      echo "GOOSE_TELEMETRY_ENABLED: false"
      echo "GOOSE_MODE: $mode"
      if [ "$AGENT_MCP" != on ]; then
        echo "extensions:"
        echo "  extensionmanager:"
        echo "    enabled: false"
        echo "    type: platform"
        echo "    name: extensionmanager"
      fi
    fi
  } | ct_push_stdin /root/.config/goose/config.yaml 600 || return 1
}

profile_goosedeepseek_policy() {
  profile_goosedeepseek_config || return 1
  echo "hardening: injected /root/.config/goose/config.yaml (defaults a user can change)"
}
