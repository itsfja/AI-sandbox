# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: Cline CLI on DeepSeek (agent "clinedeepseek", CT 1062).
#
# The Cline CLI, the terminal version of the Cline coding agent, with
# DeepSeek, one of its built-in providers. No Cline account is involved:
# only a DeepSeek Platform key. Run `cline` in a terminal (in VS Code's,
# over Remote-SSH, or with `ssh`); Cline's VS Code extension keeps its key
# in VS Code's own secret store, which this profile cannot fill.
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/clinedeepseek.sh /root/.ai-sandbox/profiles/clinedeepseek.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go; or copy the
# built-in deepseek agent's secrets.env):
#   install -d -m 700 /root/.ai-sandbox/clinedeepseek
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/clinedeepseek/secrets.env
#   chmod 600 /root/.ai-sandbox/clinedeepseek/secrets.env
#   /root/ai-sandbox.sh up clinedeepseek
#
# Model: deepseek-v4-pro by default; pick another in
# /root/.ai-sandbox/clinedeepseek/config.env:
#   CLINE_MODEL=deepseek-flash
#
# Tried end to end in a sandbox in December 2026 (Cline CLI 3.0.76,
# deepseek-v4-pro): a task that writes a file and runs a shell command
# works, with the exact files this profile writes.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_clinedeepseek_meta() {
  PROFILE_CTID=1062
  PROFILE_LABEL="Cline CLI on DeepSeek"
  PROFILE_VSCODE_EXT=""   # the extension keeps its key in VS Code; use the terminal
}

# The npm package carries a ready-built Cline program (about 400 MB with
# its dependencies), so a golden template that bakes it grows by that much.
profile_clinedeepseek_install() {
  cat <<'EOF'
if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 nodejs
fi
npm install -g --no-fund --no-audit cline
EOF
}

profile_clinedeepseek_verify() { echo "cline --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). It goes in
# Cline's provider settings, /root/.cline/data/settings/providers.json
# (mode 600), as the file `cline auth deepseek` writes, so it is never in
# an environment variable the shell commands Cline runs could read. Cline
# ignores a provider entry without updatedAt and falls back to asking for
# a Cline account, so the entry carries the time it was written.
profile_clinedeepseek_credentials() {
  local key model tmp now
  key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  [ -n "$key" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE"
  [[ "$key" =~ ^[A-Za-z0-9_.-]+$ ]] || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
  model="${CLINE_MODEL:-deepseek-v4-pro}"
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid CLINE_MODEL '$model' (expected a model id such as deepseek-flash)"
  now="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
  tmp="$(mktemp)"
  cat > "$tmp" <<JSON
{
  "version": 1,
  "lastUsedProvider": "deepseek",
  "modes": {},
  "providers": {
    "deepseek": {
      "settings": {
        "provider": "deepseek",
        "apiKey": "$key",
        "model": "$model"
      },
      "updatedAt": "$now",
      "tokenSource": "manual"
    }
  }
}
JSON
  ct_push_file "$tmp" /root/.cline/data/settings/providers.json 600 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.cline/data/settings/providers.json; $model via the built-in DeepSeek provider)"
  if declare -F deepseek_key_check >/dev/null; then deepseek_key_check "$key"; fi
}

profile_clinedeepseek_credential_paths() { echo /root/.cline/data/settings/providers.json; }

profile_clinedeepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys (or copy the deepseek agent's secrets.env), then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# /root/.cline/data/settings/global-settings.json (mode 600). Cline has no
# settings a user cannot change, so these are defaults, not locks.
#   always              no telemetry (telemetryOptOut) and no self-update
#                       (autoUpdateEnabled false; a rebuild installs the
#                       Cline of the day)
#   AGENT_AUTO_APPROVE  toolAutoApprove false: Cline asks before it edits a
#                       file or runs a command, even for `cline "<prompt>"`,
#                       which otherwise approves its own actions. `cline
#                       --yolo` still can. On: true.
#   AGENT_MCP, AGENT_CONNECTORS  nothing to turn off: Cline has no MCP
#                       allow list, and its cloud features need a Cline
#                       account.
profile_clinedeepseek_policy() {
  local tmp approve=false
  [ "$AGENT_AUTO_APPROVE" = on ] && approve=true
  tmp="$(mktemp)"
  printf '{\n  "telemetryOptOut": true,\n  "autoUpdateEnabled": false,\n  "toolAutoApprove": %s\n}\n' "$approve" > "$tmp"
  ct_push_file "$tmp" /root/.cline/data/settings/global-settings.json 600 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "hardening: injected /root/.cline/data/settings/global-settings.json (defaults a user can change)"
}
