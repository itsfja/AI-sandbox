# shellcheck shell=bash disable=SC2034  # sourced by ai-sandbox.sh; it reads the PROFILE_* vars
# Drop-in agent profile: Crush on DeepSeek (agent "crushdeepseek", CT 1059).
#
# Crush, Charm's terminal coding agent, with DeepSeek as its model
# provider. DeepSeek is one of Crush's built-in providers, so this profile
# only hands it the key and picks the models. Crush has no VS Code
# extension: run `crush` in a terminal (in VS Code's, over Remote-SSH, or
# with `ssh`).
#
# Install it on the Proxmox host with:
#   install -D -o root -g root -m 644 examples/profiles/crushdeepseek.sh /root/.ai-sandbox/profiles/crushdeepseek.sh
# then (key from platform.deepseek.com/api_keys, pay-as-you-go; or copy the
# built-in deepseek agent's secrets.env):
#   install -d -m 700 /root/.ai-sandbox/crushdeepseek
#   printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/crushdeepseek/secrets.env
#   chmod 600 /root/.ai-sandbox/crushdeepseek/secrets.env
#   /root/ai-sandbox.sh up crushdeepseek
#
# Models: deepseek-v4-pro (default) for the work, deepseek-flash for
# Crush's small background jobs (session titles, summaries); switch inside
# Crush with ctrl+l, or pick the default in
# /root/.ai-sandbox/crushdeepseek/config.env:
#   CRUSH_MODEL=deepseek-flash
#
# Tried end to end in a sandbox in December 2026 (Crush 1.0.0,
# deepseek-v4-pro, with `crush run`): a task that writes a file and runs a
# shell command works. Crush keeps each project's sessions in a .crush
# folder there, which ignores itself in git.
#
# A drop-in is sourced as root on every run, so ai-sandbox.sh refuses it
# unless it is root-owned and not group/other-writable, and it may only
# define profile_<agent>_* functions (see README, "Writing a profile").

profile_crushdeepseek_meta() {
  PROFILE_CTID=1059
  PROFILE_LABEL="Crush on DeepSeek"
  PROFILE_VSCODE_EXT=""   # Crush has no VS Code extension; use the terminal
}

# Crush ships on npm as @charmland/crush (its install step fetches Crush's
# own binary). Node 20+ comes from NodeSource when the CT has none (Debian
# 12 ships 18), the same step as the other npm-based profiles.
profile_crushdeepseek_install() {
  cat <<'EOF'
if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 nodejs
fi
npm install -g --no-fund --no-audit @charmland/crush
EOF
}

profile_crushdeepseek_verify() { echo "crush --version"; }

# secrets.env: DEEPSEEK_API_KEY=sk-..., parsed (never executed). It goes in
# Crush's user config, /root/.config/crush/crush.json (mode 600), as the
# built-in deepseek provider's api_key. There it never reaches the shell
# commands Crush runs, as an environment variable would. Crush expands $VAR
# and $(...) in config values, so the key and the model id are checked
# first to hold neither.
profile_crushdeepseek_credentials() {
  local key model tmp
  key="$(secrets_get DEEPSEEK_API_KEY "$SECRETS_FILE")"
  [ -n "$key" ] || die "no DEEPSEEK_API_KEY line in $SECRETS_FILE"
  [[ "$key" =~ ^[A-Za-z0-9_.-]+$ ]] || die "DEEPSEEK_API_KEY in $SECRETS_FILE has characters a key never contains"
  model="${CRUSH_MODEL:-deepseek-v4-pro}"
  [[ "$model" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid CRUSH_MODEL '$model' (expected a model id such as deepseek-flash)"
  tmp="$(mktemp)"
  {
    echo "{"
    echo '  "$schema": "https://charm.land/crush.json",'
    printf '  "providers": { "deepseek": { "api_key": "%s" } },\n' "$key"
    echo '  "models": {'
    printf '    "large": { "provider": "deepseek", "model": "%s" },\n' "$model"
    echo '    "small": { "provider": "deepseek", "model": "deepseek-flash" }'
    echo '  }'
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /root/.config/crush/crush.json 600 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "credentials injected (host: $SECRETS_FILE -> CT: /root/.config/crush/crush.json; $model via the built-in DeepSeek provider)"
  if declare -F deepseek_key_check >/dev/null; then deepseek_key_check "$key"; fi
}

profile_crushdeepseek_credential_paths() { echo /root/.config/crush/crush.json; }

profile_crushdeepseek_credentials_hint() {
  echo "  create a key at platform.deepseek.com/api_keys (or copy the deepseek agent's secrets.env), then run:"
  echo "    printf 'DEEPSEEK_API_KEY=<key>\\n' > $SECRETS_FILE && chmod 600 $SECRETS_FILE"
}

# /etc/crush/crush.json: Crush's system-wide config. Unlike the other
# profiles' policy files these are defaults, not locks: Crush reads this
# file first, so a project's own crush.json or crushrc can change any of it,
# and `crush --yolo` always works.
#   always              no usage metrics sent to Charm
#   AGENT_AUTO_APPROVE  on: start in yolo mode (no permission prompts;
#                       Crush still blocks commands it rates as dangerous).
#                       off: Crush's default, asking before each change.
#   AGENT_CONNECTORS    off: Hyper, Charm's own sign-in model service, is
#                       turned off
#   AGENT_MCP           Crush runs no MCP server unless one is configured,
#                       and it has no setting that forbids one; no-op
profile_crushdeepseek_policy() {
  local tmp opts='"disable_metrics": true'
  if [ "$AGENT_AUTO_APPROVE" = on ]; then opts+=', "default_mode": "yolo"'; fi
  tmp="$(mktemp)"
  {
    echo "{"
    echo '  "$schema": "https://charm.land/crush.json",'
    if [ "$AGENT_CONNECTORS" = on ]; then
      printf '  "options": { %s }\n' "$opts"
    else
      printf '  "options": { %s },\n' "$opts"
      echo '  "providers": { "hyper": { "disable": true } }'
    fi
    echo "}"
  } > "$tmp"
  ct_push_file "$tmp" /etc/crush/crush.json 444 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  echo "hardening: injected /etc/crush/crush.json (defaults a project can change)"
}
