# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: Aider on DeepSeek (agent "aiderdeepseek", CT 1063).
#
# Aider, the terminal pair-programming tool, with DeepSeek, one of its
# built-in providers. Aider applies its edits without asking and commits
# each one to git (`/undo` takes it back); it runs a shell command only
# when it suggests one and you agree. Run `aider` in a project folder in a
# terminal (in VS Code's, over Remote-SSH, or with `ssh`).
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/aiderdeepseek.sh /root/.ai-sandbox/profiles/aiderdeepseek.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go; or copy the
# built-in deepseek agent's secrets.env):
#   install -d -m 700 /root/.ai-sandbox/aiderdeepseek
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/aiderdeepseek/secrets.env
#   chmod 600 /root/.ai-sandbox/aiderdeepseek/secrets.env
#   /root/ai-sandbox.sh up aiderdeepseek
#
# Models: deepseek-v4-pro edits, in Aider's diff format, and
# deepseek-flash writes the commit messages. Pick the main model in
# /root/.ai-sandbox/aiderdeepseek/config.env:
#   AIDER_MODEL=deepseek-flash
#
# Tried end to end in a sandbox in December 2026 (Aider 0.86.2,
# deepseek-v4-pro): creating a file and changing a line in another both
# work, each committed with a message from deepseek-flash.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_aiderdeepseek_meta() {
  PROFILE_CTID=1063
  PROFILE_LABEL="Aider on DeepSeek"
  PROFILE_VSCODE_EXT=""   # Aider has no VS Code extension; use the terminal
  PROFILE_SECRET_VAR="DEEPSEEK_API_KEY"
}

# Aider is a Python program. uv, Astral's installer (the one Aider's own
# install script uses), puts it in an environment of its own with its own
# Python 3.12: about 650 MB, so a golden template that bakes it grows by
# that much.
profile_aiderdeepseek_install() {
  cat <<'EOF'
if ! command -v uv >/dev/null 2>&1; then
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin INSTALLER_NO_MODIFY_PATH=1 sh
fi
UV_TOOL_DIR=/opt/uv/tools UV_TOOL_BIN_DIR=/usr/local/bin UV_PYTHON_INSTALL_DIR=/opt/uv/python uv tool install --no-cache --python 3.12 aider-chat
EOF
}

profile_aiderdeepseek_verify() { echo "aider --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). It goes in
# Aider's settings, /root/.aider.conf.yml (mode 600), with the models and
# the edit format. Aider puts the key in its environment, so the shell
# commands it runs can read it.
profile_aiderdeepseek_credentials() {
  local key model
  key="$(require_api_key DEEPSEEK_API_KEY)" || return 1
  model="${AIDER_MODEL:-deepseek-v4-pro}"
  model="${model#deepseek/}"   # accept Aider's own spelling, deepseek/<model>
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid AIDER_MODEL '$model' (expected a model id such as deepseek-flash)"
  ct_push_stdin /root/.aider.conf.yml 600 <<YAML || return 1
model: deepseek/$model
weak-model: deepseek/deepseek-flash
edit-format: diff
api-key:
  - deepseek=$key
YAML
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.aider.conf.yml; deepseek/$model via the built-in DeepSeek provider)"
  if declare -F deepseek_key_check >/dev/null; then deepseek_key_check "$key"; fi
}

profile_aiderdeepseek_credential_paths() { echo /root/.aider.conf.yml; }

profile_aiderdeepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys (or copy the deepseek agent's secrets.env), then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# Aider has no settings a user cannot change, so these are defaults, not
# locks. They go in /etc/environment, which every SSH session (VS Code's
# terminals included) reads, as Aider's AIDER_* variables.
#   always              no analytics, no update check, and no offer to
#                       install Playwright (a browser, for /web)
#   AGENT_AUTO_APPROVE  on: AIDER_YES_ALWAYS=true, so Aider runs the shell
#                       commands it suggests without asking. Off: it asks.
#   AGENT_MCP, AGENT_CONNECTORS  nothing to turn off: Aider has neither.
profile_aiderdeepseek_policy() {
  local vars=(AIDER_ANALYTICS_DISABLE=true AIDER_CHECK_UPDATE=false AIDER_DISABLE_PLAYWRIGHT=true)
  [ "$AGENT_AUTO_APPROVE" = on ] && vars+=(AIDER_YES_ALWAYS=true)
  # in place of any earlier lines for these, so a setting that is off now is
  # gone; the new file is written whole, then renamed over the old one
  ct_run bash -c '
    set -eu
    f=/etc/environment
    touch "$f"
    { grep -vE "^AIDER_(ANALYTICS_DISABLE|CHECK_UPDATE|DISABLE_PLAYWRIGHT|YES_ALWAYS)=" "$f" || [ $? -eq 1 ]; printf "%s\n" "$@"; } > "$f.tmp"
    chmod 644 "$f.tmp"
    mv "$f.tmp" "$f"
  ' bash "${vars[@]}" || return 1
  echo "hardening: ${vars[*]} in /etc/environment (defaults a user can change)"
}
