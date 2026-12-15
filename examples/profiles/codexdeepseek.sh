# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: OpenAI Codex CLI on DeepSeek (agent "codexdeepseek", CT 1058).
#
# The Codex CLI and its VS Code extension with DeepSeek as the model
# provider, set up the way DeepSeek's own guide does it
# (api-docs.deepseek.com, "Integrate with Codex"). Codex talks the OpenAI
# Responses API, which DeepSeek serves natively, so no ChatGPT account and
# no OpenAI key are involved: only a DeepSeek Platform key. It sits beside
# the `codex` example (Codex on OpenAI), in a sandbox of its own.
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/codexdeepseek.sh /root/.ai-sandbox/profiles/codexdeepseek.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go; or copy the
# built-in deepseek agent's secrets.env):
#   install -d -m 700 /root/.ai-sandbox/codexdeepseek
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/codexdeepseek/secrets.env
#   chmod 600 /root/.ai-sandbox/codexdeepseek/secrets.env
#   /root/ai-sandbox.sh up codexdeepseek
#
# Models: deepseek-v4-pro (default) and deepseek-flash; switch inside Codex
# with /model, or pick the default in /root/.ai-sandbox/codexdeepseek/config.env:
#   CODEX_MODEL=deepseek-flash
# Web search is off: DeepSeek bills each search and page fetch on top of
# tokens.
#
# Tried end to end in a sandbox in December 2026 (Codex CLI 0.177.4,
# deepseek-v4-pro): a task that writes a file and runs a shell command
# works, with or without DeepSeek's model catalog (see below); without it,
# Codex warns that it falls back to generic model settings.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_codexdeepseek_meta() {
  PROFILE_CTID=1058
  PROFILE_LABEL="OpenAI Codex CLI on DeepSeek"
  PROFILE_VSCODE_EXT="openai.chatgpt"
  PROFILE_SECRET_VAR="DEEPSEEK_API_KEY"
}

# The same installer as the codex example, word for word, so a golden
# template that bakes both installs Codex once. Node 20+ comes from
# NodeSource when the CT has none (Debian 12 ships 18). bubblewrap is what
# Codex fences the commands it runs with; without it Codex warns and uses a
# bundled copy.
profile_codexdeepseek_install() {
  install_node22_snippet
  cat <<'EOF'
command -v bwrap >/dev/null 2>&1 || apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 bubblewrap
npm install -g --no-fund --no-audit @openai/codex
EOF
}

profile_codexdeepseek_verify() { echo "codex --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). It goes in
# /root/.codex/config.toml (mode 600) as the provider's bearer token, as in
# DeepSeek's guide: the CLI and the VS Code extension share that file, and
# the extension's background process would not see a shell's environment.
#
# DeepSeek's model catalog (/root/.codex/models.json: context window,
# reasoning levels, tool formats) is published only inside DeepSeek's Codex
# setup script, so at every spawn the host downloads that script and copies
# the catalog out of it; the script itself is never run. If that fails,
# config.toml leaves the catalog out and Codex uses generic settings.
profile_codexdeepseek_credentials() {
  local key model catalog=""
  key="$(require_api_key DEEPSEEK_API_KEY)" || return 1
  model="${CODEX_MODEL:-deepseek-v4-pro}"
  # a plain model id, so a config value can never break out of the TOML string
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid CODEX_MODEL '$model' (expected a model id such as deepseek-flash)"
  if profile_codexdeepseek_catalog; then
    if [ "${SANDBOX_USER:-root}" = root ]; then
      catalog=/root/.codex/models.json
    else
      catalog="/home/${SANDBOX_USER}/.codex/models.json"
    fi
  fi
  {
    echo "# ai-sandbox: managed by ai-sandbox.sh (codexdeepseek drop-in profile); rewritten at every spawn"
    printf 'model = "%s"\n' "$model"
    echo 'model_provider = "deepseek"'
    echo 'forced_login_method = "api"'
    echo 'model_reasoning_effort = "high"'
    echo 'suppress_unstable_features_warning = true'
    echo 'web_search = "disabled"'
    [ -z "$catalog" ] || printf 'model_catalog_json = "%s"\n' "$catalog"
    echo
    echo '[model_providers.deepseek]'
    echo 'name = "DeepSeek"'
    echo 'base_url = "https://api.deepseek.com/"'
    echo 'wire_api = "responses"'
    printf 'experimental_bearer_token = "%s"\n' "$key"
  } | ct_push_stdin /root/.codex/config.toml 600 || return 1
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.codex/config.toml; $model via the DeepSeek Responses API${catalog:+, with the DeepSeek model catalog})"
  # say now if DeepSeek refuses the key (skipped on an ai-sandbox.sh older
  # than its key check)
  if declare -F deepseek_key_check >/dev/null; then deepseek_key_check "$key"; fi
}

# Copy DeepSeek's Codex model catalog into the CT: the JSON between
# <<'CODEX_MODELS_JSON' and CODEX_MODELS_JSON in DeepSeek's setup script.
# rc 1, with a note, when it cannot (no answer, the markers moved, or jq in
# the CT does not read it as a catalog), so the caller leaves it out.
profile_codexdeepseek_catalog() {
  local url=https://cdn.deepseek.com/api-docs/codex-deepseek-setup-en.sh script tmp
  script="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 --max-filesize 1048576 --connect-timeout 5 -m 30 "$url" 2>/dev/null)" || script=""
  tmp="$(mktemp)"
  awk '/<<'"'"'CODEX_MODELS_JSON'"'"'$/ { on = 1; next } on && /^CODEX_MODELS_JSON$/ { exit } on' <<<"$script" > "$tmp"
  if grep -q '"slug"' "$tmp"; then
    if command -v jq >/dev/null 2>&1; then
      if jq -e '.models | type == "array" and length > 0' "$tmp" >/dev/null 2>&1 \
         && ct_push_file "$tmp" /root/.codex/models.json 644; then
        rm -f "$tmp"
        return 0
      fi
    elif ct_push_file "$tmp" /root/.codex/.models.json.tmp 644 \
         && ct_run jq -e '.models | type == "array" and length > 0' /root/.codex/.models.json.tmp >/dev/null 2>&1 \
         && ct_run mv -f /root/.codex/.models.json.tmp /root/.codex/models.json >/dev/null 2>&1; then
      rm -f "$tmp"
      return 0
    fi
  fi
  rm -f "$tmp"
  ct_run rm -f /root/.codex/.models.json.tmp /root/.codex/models.json >/dev/null 2>&1 || true
  echo "note: could not copy DeepSeek's model catalog for Codex from $url; Codex uses generic model settings (it works, with a warning)"
  return 1
}

profile_codexdeepseek_credential_paths() { echo /root/.codex/config.toml; }

profile_codexdeepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys (or copy the deepseek agent's secrets.env), then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# /etc/codex/requirements.toml: admin-enforced requirements users cannot
# override, as in the codex example.
#   AGENT_AUTO_APPROVE  no `--ask-for-approval never`, no danger-full-access
#                       sandbox (which also rules out --yolo)
#   AGENT_MCP           an mcp_servers table that is present but empty
#                       disables every MCP server
#   AGENT_CONNECTORS    Codex has no equivalent in requirements.toml; no-op
profile_codexdeepseek_policy() {
  local tmp
  tmp="$(mktemp)"
  {
    echo "# ai-sandbox: managed by ai-sandbox.sh (codexdeepseek drop-in profile)"
    if [ "$AGENT_AUTO_APPROVE" != on ]; then
      echo 'allowed_approval_policies = ["untrusted", "on-request"]'
      echo 'allowed_sandbox_modes = ["read-only", "workspace-write"]'
    fi
    if [ "$AGENT_MCP" != on ]; then
      echo
      echo "[mcp_servers]"
    fi
  } > "$tmp"
  ct_push_file "$tmp" /etc/codex/requirements.toml 444 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "hardening: injected /etc/codex/requirements.toml"
}
