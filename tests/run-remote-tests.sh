#!/usr/bin/env bash
# shellcheck disable=SC2034  # out and rc are read inside check_sh's eval'd conditions
# Tests for ai-sandbox-remote.sh, the restricted SSH entry point. Runs as
# any user: ai-sandbox.sh is replaced by a stub that records its argv, and
# STATE_DIR / AUTHORIZED_KEYS point into a temp dir.
# Usage: bash tests/run-remote-tests.sh [path/to/ai-sandbox-remote.sh]
set -uo pipefail
SRC="$(readlink -f "${1:-$(dirname "$0")/../ai-sandbox-remote.sh}")"
pass=0; fail=0
ok()  { echo "  PASS $*"; pass=$((pass+1)); }
bad() { echo "  FAIL $*"; fail=$((fail+1)); }
check_sh() { local d="$1"; shift; if eval "$1"; then ok "$d"; else bad "$d"; fi; }

CLEANUP_DIRS=()
trap 'rm -rf ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}' EXIT

fresh() {
  T="$(mktemp -d)"; CLEANUP_DIRS+=("$T")
  mkdir -p "$T/state/ssh" "$T/home/.ssh"
  # stub ai-sandbox.sh: logs argv; `agents` lists the built-ins plus every
  # drop-in, and refuses (like the real one) a drop-in containing REFUSE
  cat > "$T/ai-sandbox.sh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$T/calls"
if [ "\${1:-}" = agents ]; then
  for f in "$T/state/profiles"/*.sh; do
    [ -e "\$f" ] || continue
    grep -q REFUSE "\$f" && { echo "error: refusing \$f" >&2; exit 1; }
  done
  if [ "\${2:-}" = "--meta" ]; then
    printf '%s\t%s\t%s\t%s\t%s\n' \
      mistral 1051 builtin MISTRAL_API_KEY "Mistral Vibe CLI" \
      claude 1052 builtin ANTHROPIC_API_KEY "Claude Code" \
      gemini 1053 builtin GEMINI_API_KEY "Gemini CLI" \
      deepseek 1055 builtin DEEPSEEK_API_KEY "Claude Code on DeepSeek" \
      vibedeepseek 1057 builtin DEEPSEEK_API_KEY "Mistral Vibe on DeepSeek"
    for f in "$T/state/profiles"/*.sh; do
      [ -e "\$f" ] || continue
      printf '%s\t%s\t%s\t%s\t%s\n' "\$(basename "\$f" .sh)" 1054 dropin OPENAI_API_KEY drop-in
    done
  else
    printf '%-17s CT %-6s %s\n' mistral 1051 "Mistral Vibe CLI" claude 1052 "Claude Code" gemini 1053 "Gemini CLI" deepseek 1055 "Claude Code on DeepSeek" vibedeepseek 1057 "Mistral Vibe on DeepSeek"
    for f in "$T/state/profiles"/*.sh; do [ -e "\$f" ] && printf '%-17s CT %-6s %s\n' "\$(basename "\$f" .sh)" 1054 drop-in; done
  fi
fi
exit 0
EOF
  chmod +x "$T/ai-sandbox.sh"
  : > "$T/calls"
}
R() {   # remote call: R "<ssh command line>" [stdin]
  env -u SSH_ORIGINAL_COMMAND AI_SANDBOX_SCRIPT="$T/ai-sandbox.sh" STATE_DIR="$T/state" \
    AUTHORIZED_KEYS="$T/home/.ssh/authorized_keys" SSH_ORIGINAL_COMMAND="$1" SSH_CLIENT="203.0.113.9 5000 22" \
    bash "$SRC" --remote <<<"${2:-}"
}
L() {   # local call: L <args...> (stdin passes through)
  env -u SSH_ORIGINAL_COMMAND AI_SANDBOX_SCRIPT="$T/ai-sandbox.sh" STATE_DIR="$T/state" \
    AUTHORIZED_KEYS="$T/home/.ssh/authorized_keys" bash "$SRC" "$@"
}
mode_of() { stat -c %a "$1"; }

echo "== allowed verbs reach ai-sandbox.sh as plain argv"
fresh
out="$(R "up claude" 2>&1)"; rc=$?
check_sh "up claude -> ai-sandbox.sh up claude" '[ $rc -eq 0 ] && grep -qx "up claude" "$T/calls"'
R "down mistral" >/dev/null 2>&1; R "reset gemini" >/dev/null 2>&1; R "ip claude" >/dev/null 2>&1
check_sh "down / reset / ip pass through" 'grep -qx "down mistral" "$T/calls" && grep -qx "reset gemini" "$T/calls" && grep -qx "ip claude" "$T/calls"'
out="$(R "sshinfo claude" 2>&1)"; rc=$?
check_sh "sshinfo claude -> ai-sandbox.sh sshinfo claude (the desktop pins the host key from it)" '[ $rc -eq 0 ] && grep -qx "sshinfo claude" "$T/calls"'
out="$(R "sshinfo" 2>&1)"; rc=$?
check_sh "sshinfo needs exactly one agent" '[ $rc -ne 0 ] && grep -q "usage: sshinfo <agent>" <<<"$out"'
out="$(R "sshinfo bogus" 2>&1)"; rc=$?
check_sh "sshinfo refuses an unknown agent" '[ $rc -ne 0 ] && grep -q "unknown agent" <<<"$out" && ! grep -q "sshinfo bogus" "$T/calls"'
R "status" >/dev/null 2>&1; R "status claude" >/dev/null 2>&1
check_sh "status with and without an agent" 'grep -qx "status" "$T/calls" && grep -qx "status claude" "$T/calls"'
out="$(R "agents" 2>&1)"
check_sh "agents lists the profiles" 'grep -q "^claude " <<<"$out"'
out="$(R "" 2>&1)"; rc=$?
check_sh "no command prints the verb list" '[ $rc -eq 0 ] && grep -q "ai-sandbox-remote verbs" <<<"$out"'

echo "== everything else is refused"
fresh
for c in "purge claude" "shell claude" "ssh claude" "bake" "update" "export claude" "bash" "hook 1051 pre-start" "timer off"; do
  out="$(R "$c" 2>&1)"; rc=$?
  check_sh "refused: $c" '[ $rc -ne 0 ] && grep -q "not allowed" <<<"$out"'
done
check_sh "  ...and none reached ai-sandbox.sh" '[ ! -s "$T/calls" ] || ! grep -qvx "agents" "$T/calls"'
fresh
out="$(R "up claude; touch $T/pwned" 2>&1)"; rc=$?
check_sh "shell syntax is never evaluated (extra words refused)" '[ $rc -ne 0 ] && [ ! -e "$T/pwned" ] && ! grep -q "^up" "$T/calls"'
out="$(R 'up $(touch '"$T"'/pwned2)' 2>&1)"; rc=$?
check_sh "command substitution is just a bad agent name" '[ $rc -ne 0 ] && [ ! -e "$T/pwned2" ]'
out="$(R "up nosuchagent" 2>&1)"; rc=$?
check_sh "unknown agent refused" '[ $rc -ne 0 ] && grep -q "unknown agent" <<<"$out" && ! grep -q "^up" "$T/calls"'
out="$(R "up Claude" 2>&1)"; rc=$?
check_sh "invalid agent name refused" '[ $rc -ne 0 ] && ! grep -q "^up" "$T/calls"'
out="$(R "up" 2>&1)"; rc=$?
check_sh "missing agent refused" '[ $rc -ne 0 ] && grep -q "usage: up <agent>" <<<"$out"'
out="$(R "up claude extra" 2>&1)"; rc=$?
check_sh "extra argument refused" '[ $rc -ne 0 ] && ! grep -q "^up" "$T/calls"'

echo "== key"
fresh
out="$(R "key" 2>&1)"; rc=$?
check_sh "key before the first up fails clearly" '[ $rc -ne 0 ] && grep -q "no sandbox keypair yet" <<<"$out"'
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n' > "$T/state/ssh/ai-sandbox"
out="$(R "key" 2>&1)"; rc=$?
check_sh "key prints the sandbox private key" '[ $rc -eq 0 ] && grep -q "BEGIN OPENSSH PRIVATE KEY" <<<"$out"'

echo "== secret"
fresh
out="$(R "secret claude ANTHROPIC_API_KEY" "sk-ant-test_not.real" 2>&1)"; rc=$?
F="$T/state/claude/secrets.env"
check_sh "secret writes NAME=value" '[ $rc -eq 0 ] && grep -qx "ANTHROPIC_API_KEY=sk-ant-test_not.real" "$F"'
check_sh "  ...file mode 600, dir mode 700" '[ "$(mode_of "$F")" = 600 ] && [ "$(mode_of "$T/state/claude")" = 700 ]'
check_sh "  ...and the value is not echoed back" '! grep -q "sk-ant-test" <<<"$out"'
printf 'OTHER=keep\nANTHROPIC_API_KEY=old\n' > "$F"
R "secret claude ANTHROPIC_API_KEY" "sk-new" >/dev/null 2>&1
check_sh "secret replaces only its own line" 'grep -qx "OTHER=keep" "$F" && grep -qx "ANTHROPIC_API_KEY=sk-new" "$F" && [ "$(grep -c ANTHROPIC_API_KEY "$F")" = 1 ]'
R "secret claude ANTHROPIC_API_KEY" $'sk-crlf\r' >/dev/null 2>&1
check_sh "a trailing CR (PowerShell pipe) is stripped" 'grep -qx "ANTHROPIC_API_KEY=sk-crlf" "$F"'
R "secret claude ANTHROPIC_API_KEY" $'\xEF\xBB\xBFsk-bom\r' >/dev/null 2>&1
check_sh "a UTF-8 byte-order mark in front is stripped" 'grep -qx "ANTHROPIC_API_KEY=sk-bom" "$F"'
R "secret claude ANTHROPIC_API_KEY" "sk-crlf" >/dev/null 2>&1
out="$(R "secret claude ANTHROPIC_API_KEY" 'sk-x$(touch '"$T"'/pwned)' 2>&1)"; rc=$?
check_sh "a value with shell syntax is refused, file unchanged" '[ $rc -ne 0 ] && grep -qx "ANTHROPIC_API_KEY=sk-crlf" "$F" && [ ! -e "$T/pwned" ]'
out="$(R "secret claude ANTHROPIC_API_KEY" "" 2>&1)"; rc=$?
check_sh "an empty value is refused" '[ $rc -ne 0 ] && grep -qx "ANTHROPIC_API_KEY=sk-crlf" "$F"'
out="$(R "secret claude bad-name" "x" 2>&1)"; rc=$?
check_sh "an invalid NAME is refused" '[ $rc -ne 0 ] && grep -q "invalid secret name" <<<"$out"'
out="$(R "secret nosuch X_KEY" "x" 2>&1)"; rc=$?
check_sh "secret for an unknown agent is refused" '[ $rc -ne 0 ] && [ ! -e "$T/state/nosuch" ]'
out="$(R "secret ../etc X" "x" 2>&1)"; rc=$?
check_sh "path traversal in the agent name is refused" '[ $rc -ne 0 ] && [ ! -e "$T/etc" ]'

echo "== profile (opt-in)"
fresh
P="$(printf 'profile_codex_meta() { PROFILE_CTID=1054; }\n' | base64 -w0)"
out="$(R "profile codex" "$P" 2>&1)"; rc=$?
check_sh "off by default" '[ $rc -ne 0 ] && grep -q "profile upload is off" <<<"$out" && [ ! -e "$T/state/profiles/codex.sh" ]'
printf 'REMOTE_PROFILES=on\n' > "$T/state/config.env"; chmod 600 "$T/state/config.env"
out="$(R "profile codex" "$P" 2>&1)"; rc=$?
D="$T/state/profiles/codex.sh"
check_sh "REMOTE_PROFILES=on: installed, mode 644" '[ $rc -eq 0 ] && grep -q profile_codex_meta "$D" && [ "$(mode_of "$D")" = 644 ]'
check_sh "  ...and the new agent is reported" 'grep -q "^codex " <<<"$out"'
out="$(R "profile codex" $'\xEF\xBB\xBF'"$P"$'\r' 2>&1)"; rc=$?
check_sh "a byte-order mark and CR around the base64 are ignored" '[ $rc -eq 0 ] && head -c 3 "$D" | grep -q "^pro"'
cp "$D" "$T/before0"
chmod 666 "$T/state/config.env"
out="$(R "profile codex" "$P" 2>&1)"; rc=$?
check_sh "a group/world-writable config.env is refused, not trusted" '[ $rc -ne 0 ] && grep -q "group/other-writable" <<<"$out" && cmp -s "$D" "$T/before0"'
chmod 600 "$T/state/config.env"
cp "$D" "$T/before"
out="$(R "profile codex" "$(printf 'profile_codex_meta() { :; } # REFUSE\n' | base64 -w0)" 2>&1)"; rc=$?
check_sh "a profile ai-sandbox.sh refuses is rolled back to the previous one" '[ $rc -ne 0 ] && grep -q "refused the profile" <<<"$out" && cmp -s "$D" "$T/before"'
out="$(R "profile newone" "$(printf '# REFUSE\nx() { :; }\n' | base64 -w0)" 2>&1)"; rc=$?
check_sh "a refused new profile is removed" '[ $rc -ne 0 ] && [ ! -e "$T/state/profiles/newone.sh" ]'
out="$(R "profile bad" "$(printf 'f() {\n' | base64 -w0)" 2>&1)"; rc=$?
check_sh "a syntax error is refused before install" '[ $rc -ne 0 ] && grep -q "syntax error" <<<"$out" && [ ! -e "$T/state/profiles/bad.sh" ]'
out="$(R "profile claude" "$P" 2>&1)"; rc=$?
check_sh "a built-in agent cannot be replaced" '[ $rc -ne 0 ] && grep -q "built-in agent" <<<"$out"'
out="$(R "profile deepseek" "$P" 2>&1)"; rc=$?
check_sh "  ...deepseek included (built in now)" '[ $rc -ne 0 ] && grep -q "built-in agent" <<<"$out" && [ ! -e "$T/state/profiles/deepseek.sh" ]'
out="$(R "profile vibedeepseek" "$P" 2>&1)"; rc=$?
check_sh "  ...and vibedeepseek" '[ $rc -ne 0 ] && grep -q "built-in agent" <<<"$out" && [ ! -e "$T/state/profiles/vibedeepseek.sh" ]'
out="$(R "profile junk" "not base64 !!" 2>&1)"; rc=$?
check_sh "invalid base64 is refused" '[ $rc -ne 0 ] && [ ! -e "$T/state/profiles/junk.sh" ]'

echo "== local key management"
fresh
K="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyForTestsOnlyNotARealKey0000000000 me@desk"
out="$(L install-key <<<"$K" 2>&1)"; rc=$?
AK="$T/home/.ssh/authorized_keys"
check_sh "install-key writes a restricted, forced-command entry" '[ $rc -eq 0 ] && grep -q "^restrict,pty,command=\"[^\"]*ai-sandbox-remote.sh --remote\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFake[A-Za-z0-9]* ai-sandbox-remote$" "$AK"'
check_sh "  ...authorized_keys mode 600" '[ "$(mode_of "$AK")" = 600 ]'
L install-key <<<"$K" >/dev/null 2>&1
check_sh "install-key is idempotent" '[ "$(grep -c ai-sandbox-remote "$AK")" = 1 ]'
printf 'ssh-ed25519 AAAAFullRootKey0000 admin\n' >> "$AK"
out="$(L install-key <<<"ssh-ed25519 AAAAFullRootKey0000 x" 2>&1)"; rc=$?
check_sh "a key that already has full root access is refused" '[ $rc -ne 0 ] && grep -q "other access" <<<"$out" && grep -qx "ssh-ed25519 AAAAFullRootKey0000 admin" "$AK"'
out="$(L install-key <<<'command="evil" ssh-ed25519 AAAA x' 2>&1)"; rc=$?
check_sh "a line with options is refused" '[ $rc -ne 0 ] && ! grep -q evil "$AK"'
out="$(L list-keys 2>&1)"
check_sh "list-keys shows the restricted key only" 'grep -q ai-sandbox-remote <<<"$out" && ! grep -q FullRootKey <<<"$out"'
out="$(L remove-keys 2>&1)"
check_sh "remove-keys drops restricted keys, keeps others" '! grep -q ai-sandbox-remote "$AK" && grep -q FullRootKey "$AK"'
out="$(env AUTHORIZED_KEYS="$T/other_keys" SSH_ORIGINAL_COMMAND="x" bash "$SRC" install-key <<<"$K" 2>&1)"; rc=$?
check_sh "key management refuses to run over ssh" '[ $rc -ne 0 ] && grep -q "local only" <<<"$out" && [ ! -e "$T/other_keys" ]'
fresh
mkdir -p "$T/pvecfs"; printf 'ssh-rsa AAAAClusterNodeKey root@pve2\n' > "$T/pvecfs/authorized_keys"
ln -s "$T/pvecfs/authorized_keys" "$T/home/.ssh/authorized_keys"
L install-key <<<"$K" >/dev/null 2>&1; L remove-keys >/dev/null 2>&1; L install-key <<<"$K" >/dev/null 2>&1
check_sh "a symlinked authorized_keys (PVE cluster fs) stays a symlink, written through" '[ -L "$T/home/.ssh/authorized_keys" ] && grep -q ai-sandbox-remote "$T/pvecfs/authorized_keys" && grep -q ClusterNodeKey "$T/pvecfs/authorized_keys"'
out="$(L 2>&1)"; rc=$?
check_sh "no arguments prints usage" '[ $rc -ne 0 ] && grep -q "Remote verbs" <<<"$out"'

echo "== install-script (init: use the ai-sandbox.sh the host already runs)"
IS() {   # install-script in a fake /root ($T/root) with a fake snippets dir
  env -u SSH_ORIGINAL_COMMAND AI_SANDBOX_SCRIPT="$T/root/ai-sandbox.sh" HOOK_SNIPPET_DIR="$T/snip" \
    AUTHORIZED_KEYS="$T/home/.ssh/authorized_keys" bash "$SRC" install-script "$@"
}
fresh_root() {
  fresh; mkdir -p "$T/root" "$T/snip"
  printf '#!/usr/bin/env bash\necho fresh-copy\n' > "$T/copy.sh"
}
make_clone() {   # $1 = dir under $T/root
  mkdir -p "$T/root/$1/.git"; printf '#!/usr/bin/env bash\necho %s\n' "$1" > "$T/root/$1/ai-sandbox.sh"
}
fresh_root
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "nothing on the host: installs the copy" '[ $rc -eq 0 ] && [ -f "$T/root/ai-sandbox.sh" ] && [ ! -L "$T/root/ai-sandbox.sh" ] && grep -q fresh-copy "$T/root/ai-sandbox.sh" && grep -q "brings it up to date with main" <<<"$out"'
fresh_root; make_clone AI-sandbox
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "a git clone beside it: links to the clone, no copy" '[ $rc -eq 0 ] && [ -L "$T/root/ai-sandbox.sh" ] && [ "$(readlink -f "$T/root/ai-sandbox.sh")" = "$(readlink -f "$T/root/AI-sandbox/ai-sandbox.sh")" ]'
fresh_root; make_clone AI-sandbox; make_clone other
mkdir -p "$T/elsewhere"; printf '#!/usr/bin/env bash\n' > "$T/elsewhere/ai-sandbox.sh"
printf '#!/usr/bin/env bash\nvmid="$1"; phase="$2"\nexec %s hook "$vmid" "$phase"\n' "$T/elsewhere/ai-sandbox.sh" > "$T/snip/ai-sandbox-hook.sh"
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "the script the GUI hook shim runs wins over clones" '[ $rc -eq 0 ] && [ "$(readlink -f "$T/root/ai-sandbox.sh")" = "$(readlink -f "$T/elsewhere/ai-sandbox.sh")" ]'
fresh_root; make_clone AI-sandbox; make_clone other
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "two clones and no hook: does not guess, installs the copy" '[ $rc -eq 0 ] && [ ! -L "$T/root/ai-sandbox.sh" ] && grep -q "not guessing" <<<"$out"'
fresh_root; make_clone AI-sandbox; cp "$T/copy.sh" "$T/root/ai-sandbox.sh"
printf '#!/usr/bin/env bash\nexec %s hook "$1" "$2"\n' "$T/root/AI-sandbox/ai-sandbox.sh" > "$T/snip/ai-sandbox-hook.sh"
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "an existing copy is kept, with a warning when the GUI hooks run another" '[ $rc -eq 0 ] && [ ! -L "$T/root/ai-sandbox.sh" ] && grep -q "keeping the existing" <<<"$out" && grep -q "GUI hooks run" <<<"$out"'
out="$(IS "$T/copy.sh" "$T/root/AI-sandbox/ai-sandbox.sh" 2>&1)"; rc=$?
check_sh "-PveScript links to that path and keeps the old copy as .bak" '[ $rc -eq 0 ] && [ -L "$T/root/ai-sandbox.sh" ] && [ -f "$T/root/ai-sandbox.sh.bak" ] && grep -q fresh-copy "$T/root/ai-sandbox.sh.bak"'
out="$(IS "$T/copy.sh" "$T/root/AI-sandbox/ai-sandbox.sh" 2>&1)"; rc=$?
check_sh "  ...and is idempotent" '[ $rc -eq 0 ] && grep -q "already" <<<"$out"'
out="$(IS "$T/copy.sh" "$T/root/nope/ai-sandbox.sh" 2>&1)"; rc=$?
check_sh "-PveScript to a missing file is refused" '[ $rc -ne 0 ] && grep -q "no ai-sandbox.sh at" <<<"$out"'
out="$(IS "$T/copy.sh" '/root/x;rm -rf /' 2>&1)"; rc=$?
check_sh "-PveScript with shell characters is refused" '[ $rc -ne 0 ] && grep -q "invalid path" <<<"$out"'
fresh_root; make_clone AI-sandbox
printf '#!/usr/bin/env bash\necho clone-dispatcher\n' > "$T/root/AI-sandbox/ai-sandbox-remote.sh"
printf '#!/usr/bin/env bash\necho old-copy\n' > "$T/root/ai-sandbox-remote.sh"
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "with a clone, the installed dispatcher copy becomes a link to the clone's own" '[ $rc -eq 0 ] && [ -L "$T/root/ai-sandbox-remote.sh" ] && [ "$(readlink -f "$T/root/ai-sandbox-remote.sh")" = "$(readlink -f "$T/root/AI-sandbox/ai-sandbox-remote.sh")" ] && grep -q "git pull in" <<<"$out"'
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "  ...and is idempotent" '[ $rc -eq 0 ] && ! grep -q "git pull in" <<<"$out"'
fresh_root
printf '#!/usr/bin/env bash\necho old-copy\n' > "$T/root/ai-sandbox-remote.sh"
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "without a clone, the installed dispatcher stays a file" '[ $rc -eq 0 ] && [ ! -L "$T/root/ai-sandbox-remote.sh" ] && grep -q old-copy "$T/root/ai-sandbox-remote.sh"'

echo "== review fixes: failures never shrink a file"
# a grep that fails mid-filter (as on a full /tmp): writes part, exits 2
mkdir -p "$T/badbin"
fake_grep() {
  rm -rf "$T/badbin"; mkdir -p "$T/badbin"
  cat > "$T/badbin/grep" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in -v|-vE|-vF) echo "partial"; exit 2 ;; esac; done
exec /usr/bin/env -S PATH=/usr/bin:/bin grep "$@"
EOF
  chmod +x "$T/badbin/grep"
}
fresh; fake_grep
printf 'ssh-ed25519 AAAAAdminKey admin@desk\nssh-rsa AAAANodeKey root@pve2\n' > "$T/home/.ssh/authorized_keys"
cp "$T/home/.ssh/authorized_keys" "$T/ak.before"
out="$(PATH="$T/badbin:$PATH" L install-key <<<"$K" 2>&1)"; rc=$?
check_sh "install-key: a failing grep leaves authorized_keys untouched" '[ $rc -ne 0 ] && cmp -s "$T/home/.ssh/authorized_keys" "$T/ak.before"'
L install-key <<<"$K" >/dev/null 2>&1; cp "$T/home/.ssh/authorized_keys" "$T/ak.before"
out="$(PATH="$T/badbin:$PATH" L remove-keys 2>&1)"; rc=$?
check_sh "remove-keys: a failing grep leaves authorized_keys untouched" '[ $rc -ne 0 ] && cmp -s "$T/home/.ssh/authorized_keys" "$T/ak.before" && grep -q AdminKey "$T/home/.ssh/authorized_keys"'
printf 'OTHER=keep\nANTHROPIC_API_KEY=old\n' > "$T/state/claude.tmp"; mkdir -p "$T/state/claude"; mv "$T/state/claude.tmp" "$T/state/claude/secrets.env"
cp "$T/state/claude/secrets.env" "$T/sec.before"
out="$(PATH="$T/badbin:$PATH" R "secret claude ANTHROPIC_API_KEY" "sk-new-value" 2>&1)"; rc=$?
check_sh "secret: a failing grep leaves secrets.env untouched" '[ $rc -ne 0 ] && cmp -s "$T/state/claude/secrets.env" "$T/sec.before" && grep -q "nothing changed" <<<"$out"'

echo "== review fixes: restricted entries are matched by their forced command"
fresh
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyForTestsOnlyNotARealKey0000000000 ai-sandbox-remote\n' > "$T/home/.ssh/authorized_keys"
out="$(L install-key <<<"$K" 2>&1)"; rc=$?
check_sh "a full-root line with the tag as its comment is refused, not restricted" '[ $rc -ne 0 ] && grep -q "other access" <<<"$out" && ! grep -q "^restrict," "$T/home/.ssh/authorized_keys"'
printf 'ssh-ed25519 AAAAOtherFullRoot ai-sandbox-remote\n' > "$T/home/.ssh/authorized_keys"
L install-key <<<"$K" >/dev/null 2>&1
out="$(L list-keys 2>&1)"
check_sh "list-keys ignores a full-root line with the tag comment" 'grep -q "^restrict," <<<"$out" && ! grep -q OtherFullRoot <<<"$out"'
L remove-keys >/dev/null 2>&1
check_sh "remove-keys keeps a full-root line with the tag comment" 'grep -q OtherFullRoot "$T/home/.ssh/authorized_keys" && ! grep -q "^restrict," "$T/home/.ssh/authorized_keys"'
printf 'ssh-ed25519 AAAAOnlyLine x' > "$T/home/.ssh/authorized_keys"   # no trailing newline
L install-key <<<"$K" >/dev/null 2>&1; rc=$?
check_sh "a last line without a newline is kept" '[ $rc -eq 0 ] && grep -q AAAAOnlyLine "$T/home/.ssh/authorized_keys" && grep -q "^restrict," "$T/home/.ssh/authorized_keys"'

echo "== review fixes: config overrides ai-sandbox.sh honours"
fresh
mkdir -p "$T/custom" "$T/state/claude"
printf 'SECRETS_FILE=%s/custom/claude.env\n' "$T" > "$T/state/claude/config.env"; chmod 600 "$T/state/claude/config.env"
out="$(R "secret claude ANTHROPIC_API_KEY" "sk-custom-path" 2>&1)"; rc=$?
check_sh "secret writes to SECRETS_FILE from <agent>/config.env" '[ $rc -eq 0 ] && grep -qx "ANTHROPIC_API_KEY=sk-custom-path" "$T/custom/claude.env" && [ ! -e "$T/state/claude/secrets.env" ]'
printf 'SECRETS_FILE=relative/x.env\n' > "$T/state/claude/config.env"
out="$(R "secret claude ANTHROPIC_API_KEY" "sk-x-value" 2>&1)"; rc=$?
check_sh "a SECRETS_FILE that is not a plain absolute path is refused" '[ $rc -ne 0 ] && grep -q "not a plain absolute path" <<<"$out"'
rm -f "$T/state/claude/config.env"
mkdir -p "$T/state/custom"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\ncustom\n-----END OPENSSH PRIVATE KEY-----\n' > "$T/state/custom/key"
chmod 600 "$T/state/custom/key"
printf 'SSH_KEY_FILE=%s/state/custom/key\n' "$T" > "$T/state/config.env"; chmod 600 "$T/state/config.env"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "key returns SSH_KEY_FILE from config.env when inside STATE_DIR" '[ $rc -eq 0 ] && grep -q custom <<<"$out"'
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\noutside\n-----END OPENSSH PRIVATE KEY-----\n' > "$T/custom/outside-key"
chmod 600 "$T/custom/outside-key"
printf 'SSH_KEY_FILE=%s/custom/outside-key\n' "$T" > "$T/state/config.env"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "key refuses SSH_KEY_FILE outside STATE_DIR (#80)" '[ $rc -ne 0 ] && grep -q "must stay inside" <<<"$out"'
printf 'SSH_PUBKEY=/root/.ssh/id_ed25519.pub\n' > "$T/state/config.env"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "key refuses under SSH_PUBKEY (no managed key to hand out)" '[ $rc -ne 0 ] && grep -q "sets SSH_PUBKEY" <<<"$out"'
out="$(R "key nosuch" 2>&1)"; rc=$?
check_sh "key for an unknown agent is refused" '[ $rc -ne 0 ] && grep -q "unknown agent" <<<"$out"'
rm -f "$T/state/config.env"

echo "== review fixes: claude's two credential names"
fresh
mkdir -p "$T/state/claude"; printf 'ANTHROPIC_API_KEY=sk-ant-api-old\nOTHER=keep\n' > "$T/state/claude/secrets.env"
R "secret claude CLAUDE_CODE_OAUTH_TOKEN" "sk-ant-oat01-new" >/dev/null 2>&1
F="$T/state/claude/secrets.env"
check_sh "setting the token drops the API key (claude reads one or the other)" 'grep -qx "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-new" "$F" && ! grep -q ANTHROPIC_API_KEY "$F" && grep -qx OTHER=keep "$F"'
R "secret claude ANTHROPIC_API_KEY" "sk-ant-api-new" >/dev/null 2>&1
check_sh "  ...and setting the API key drops the token" 'grep -qx "ANTHROPIC_API_KEY=sk-ant-api-new" "$F" && ! grep -q CLAUDE_CODE_OAUTH_TOKEN "$F"'
mkdir -p "$T/state/gemini"; printf 'GEMINI_API_KEY=a\nOTHER_KEY=b\n' > "$T/state/gemini/secrets.env"
R "secret gemini GEMINI_API_KEY" "new-gemini-key" >/dev/null 2>&1
check_sh "other agents keep their other lines" 'grep -qx OTHER_KEY=b "$T/state/gemini/secrets.env"'

echo "== review fixes: relinking never drops a provision.sh"
fresh_root; make_clone AI-sandbox
cp "$T/copy.sh" "$T/root/ai-sandbox.sh"; printf 'echo my-hook\n' > "$T/root/provision.sh"
out="$(IS "$T/copy.sh" "$T/root/AI-sandbox/ai-sandbox.sh" 2>&1)"; rc=$?
check_sh "-PveScript refuses while a provision.sh beside the old copy would stop running" '[ $rc -ne 0 ] && grep -q "refusing to relink" <<<"$out" && [ ! -L "$T/root/ai-sandbox.sh" ] && [ ! -e "$T/root/ai-sandbox.sh.bak" ]'
cp "$T/root/provision.sh" "$T/root/AI-sandbox/provision.sh"
out="$(IS "$T/copy.sh" "$T/root/AI-sandbox/ai-sandbox.sh" 2>&1)"; rc=$?
check_sh "  ...and links once the same provision.sh is beside the clone" '[ $rc -eq 0 ] && grep -q "^linked" <<<"$out"'

echo "== wave 3: secret character class (#59), tab-delimited authorized_keys & vscode-connect.sh hygiene (#60)"
fresh
F="$T/state/claude/secrets.env"
out="$(R "secret claude ANTHROPIC_API_KEY" "sk-test.key+1/2=" 2>&1)"; rc=$?
check_sh "secret accepts unified base64-style characters (+/=) (#59)" '[ $rc -eq 0 ] && grep -qx "ANTHROPIC_API_KEY=sk-test.key+1/2=" "$F"'
for badval in "sk-bad:key" "sk-bad@key"; do
  out="$(R "secret claude ANTHROPIC_API_KEY" "$badval" 2>&1)"; rc=$?
  check_sh "secret rejects '$badval' (#59)" '[ $rc -ne 0 ] && grep -q "has characters a key never contains" <<<"$out"'
done
printf 'ssh-ed25519\tAAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyForTestsOnlyNotARealKey0000000000\tadmin@desk\n' > "$T/home/.ssh/authorized_keys"
out="$(L install-key <<<"$K" 2>&1)"; rc=$?
check_sh "install-key refuses a tab-delimited existing key in authorized_keys (#60)" '[ $rc -ne 0 ] && grep -q "other access" <<<"$out" && ! grep -q "^restrict," "$T/home/.ssh/authorized_keys"'
VSC="$(dirname "$SRC")/vscode-connect.sh"
if [ -f "$VSC" ]; then
  mkdir -p "$T/vbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/vbin/ssh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/vbin/code"
  chmod +x "$T/vbin/ssh" "$T/vbin/code"
  out="$(PATH="$T/vbin:$PATH" HOME="$T/home" PVE_HOST="-oProxyCommand=evil" bash "$VSC" mistral 2>&1)"; rc=$?
  check_sh "vscode-connect.sh rejects leading-dash PVE_HOST (#60)" '[ $rc -ne 0 ] && grep -q "invalid PVE_HOST" <<<"$out"'
  out="$(PATH="$T/vbin:$PATH" HOME="$T/home" PVE_HOST="root@host extra" bash "$VSC" mistral 2>&1)"; rc=$?
  check_sh "vscode-connect.sh rejects whitespace in PVE_HOST (#60)" '[ $rc -ne 0 ] && grep -q "invalid PVE_HOST" <<<"$out"'
fi

echo "== wave 4: dynamic agents --meta (#62) and ai-sandbox-desktop.sh parity (#63)"
fresh
out="$(R "agents --meta" 2>&1)"; rc=$?
check_sh "agents --meta passes through ai-sandbox-remote.sh (#62)" '[ $rc -eq 0 ] && grep -q "$(printf "claude\t1052\tbuiltin\tANTHROPIC_API_KEY\tClaude Code")" <<<"$out"'
out="$(R "agents --other" 2>&1)"; rc=$?
check_sh "agents rejects unexpected flags in ai-sandbox-remote.sh (#62)" '[ $rc -ne 0 ] && grep -q "usage: agents \[--meta\]" <<<"$out"'
DSK="$(dirname "$SRC")/ai-sandbox-desktop.sh"
if [ -f "$DSK" ]; then
  mkdir -p "$T/dbin" "$T/dhome/.ssh" "$T/dhome/.ai-sandbox"
  : > "$T/dhome/.ssh/ai-sandbox-pve"
  printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeDesktopKeyForTestsOnly000000000000000 desktop\n' > "$T/dhome/.ssh/ai-sandbox-pve.pub"
  printf 'PVE_HOST=root@192.168.3.188\nPVE_KEY=%s/dhome/.ssh/ai-sandbox-pve\nPVE_DIR=/root\n' "$T" > "$T/dhome/.ai-sandbox/desktop.env"
  cat > "$T/dbin/ssh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/dssh.log"
# Last argument after -- root@192.168.3.188 is the remote command for PVE calls;
# for sandbox alias calls (ai-sandbox-*), just exit 0.
args=("\$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[\$i]}" = "--" ]; then
    target="\${args[\$((i+1))]:-}"
    cmd="\${args[\$((i+2))]:-}"
    case "\$target" in
      ai-sandbox-*) exit 0 ;;
      root@192.168.3.188)
        case "\$cmd" in
          "agents --meta")
            printf '%s\t%s\t%s\t%s\t%s\n' \
              claude 1052 builtin ANTHROPIC_API_KEY "Claude Code" \
              codex 1054 dropin OPENAI_API_KEY "OpenAI Codex CLI"
            exit 0 ;;
          "sshinfo claude")
            printf 'ip=192.168.3.77\nhostkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeSandboxHostKeyForTests00000000000000\nuserkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeSandboxUserKeyForTests00000000000000\n'
            exit 0 ;;
          "key claude")
            printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfake-sandbox-key\n-----END OPENSSH PRIVATE KEY-----\n'
            exit 0 ;;
          secret\ *)
            cat > "$T/dsecret.stdin"
            exit 0 ;;
          *) exit 0 ;;
        esac ;;
    esac
  fi
done
exit 0
EOF
  cat > "$T/dbin/code" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/dcode.log"
exit 0
EOF
  chmod +x "$T/dbin/ssh" "$T/dbin/code"
  : > "$T/dssh.log"; : > "$T/dcode.log"
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" secret codex --stdin <<<"sk-codex-test-12345" 2>&1)"; rc=$?
  check_sh "desktop secret looks up drop-in PROFILE_SECRET_VAR dynamically via agents --meta (#62/#63)" '[ $rc -eq 0 ] && grep -q "secret codex OPENAI_API_KEY" "$T/dssh.log" && grep -qx "sk-codex-test-12345" "$T/dsecret.stdin"'
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" secret claude --stdin <<<"sk-ant-oat01-token-12345" 2>&1)"; rc=$?
  check_sh "desktop secret switches claude sk-ant-oat* to CLAUDE_CODE_OAUTH_TOKEN (#63)" '[ $rc -eq 0 ] && grep -q "secret claude CLAUDE_CODE_OAUTH_TOKEN" "$T/dssh.log"'
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" connect claude /root/work 2>&1)"; rc=$?
  check_sh "desktop connect pins hostkey, saves mode-600 key & config, and opens VS Code (#63)" '[ $rc -eq 0 ] && [ "$(mode_of "$T/dhome/.ssh/ai-sandbox")" = 600 ] && [ "$(mode_of "$T/dhome/.ssh/config")" = 600 ] && grep -q "HostKeyAlias ai-sandbox-claude" "$T/dhome/.ssh/config" && grep -q "ai-sandbox-claude ssh-ed25519 " "$T/dhome/.ssh/ai-sandbox-claude.known_hosts" && grep -q "vscode-remote://ssh-remote+ai-sandbox-claude/root/work" "$T/dcode.log"'
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" ssh claude uname -a 2>&1)"; rc=$?
  check_sh "desktop ssh forwards extra command arguments after -- (#63)" '[ $rc -eq 0 ] && grep -q -- "-- ai-sandbox-claude uname -a" "$T/dssh.log"'
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" status --pve-host "-oProxyCommand=evil" 2>&1)"; rc=$?
  check_sh "desktop rejects invalid --pve-host (#63)" '[ $rc -ne 0 ] && grep -q "PVE_HOST must look like" <<<"$out"'
fi

echo "== wave 5: vscode-connect.sh validation (#75), ~/.ssh/config prepend & ai-sandbox-desktop.sh hardening (#75/#76)"
fresh
VSC="$(dirname "$SRC")/vscode-connect.sh"
if [ -f "$VSC" ]; then
  mkdir -p "$T/vbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/vbin/ssh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/vbin/code"
  chmod +x "$T/vbin/ssh" "$T/vbin/code"
  out="$(PATH="$T/vbin:$PATH" HOME="$T/home" PVE_HOST="root@192.168.3.188" SSH_ALIAS=$'a\nProxyCommand evil' bash "$VSC" mistral 2>&1)"; rc=$?
  check_sh "vscode-connect.sh rejects newline SSH_ALIAS injection (#75)" '[ $rc -ne 0 ] && grep -q "invalid SSH_ALIAS" <<<"$out"'
  out="$(PATH="$T/vbin:$PATH" HOME="$T/home" PVE_HOST="root@192.168.3.188" SSH_ALIAS="../escape" bash "$VSC" mistral 2>&1)"; rc=$?
  check_sh "vscode-connect.sh rejects path-traversal SSH_ALIAS (#75)" '[ $rc -ne 0 ] && grep -q "invalid SSH_ALIAS" <<<"$out"'
  out="$(PATH="$T/vbin:$PATH" HOME="$T/home" PVE_HOST="root@192.168.3.188" PVE_SCRIPT="/root/x;id" bash "$VSC" mistral 2>&1)"; rc=$?
  check_sh "vscode-connect.sh rejects shell metacharacters in PVE_SCRIPT (#75)" '[ $rc -ne 0 ] && grep -q "invalid PVE_SCRIPT" <<<"$out"'
  out="$(PATH="$T/vbin:$PATH" HOME="$T/home" PVE_HOST="root@192.168.3.188" PVE_KEY="/root/k;id" bash "$VSC" mistral 2>&1)"; rc=$?
  check_sh "vscode-connect.sh rejects shell metacharacters in PVE_KEY (#75)" '[ $rc -ne 0 ] && grep -q "invalid PVE_KEY" <<<"$out"'
fi
DSK="$(dirname "$SRC")/ai-sandbox-desktop.sh"
if [ -f "$DSK" ]; then
  mkdir -p "$T/dbin" "$T/dhome/.ssh" "$T/dhome/.ai-sandbox"
  : > "$T/dhome/.ssh/ai-sandbox-pve"
  printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeDesktopKeyForTestsOnly000000000000000 desktop\n' > "$T/dhome/.ssh/ai-sandbox-pve.pub"
  # Trailing whitespace in desktop.env must be trimmed (#76)
  printf 'PVE_HOST=root@192.168.3.188   \nPVE_KEY=%s/dhome/.ssh/ai-sandbox-pve  \nPVE_DIR=/root \n' "$T" > "$T/dhome/.ai-sandbox/desktop.env"
  # Seed ~/.ssh/config with an earlier Host * and a legacy Host ai-sandbox-claude followed by Match (#75/#76)
  cat > "$T/dhome/.ssh/config" <<'EOF'
Host *
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null

Host ai-sandbox-claude
    HostName 10.0.0.1

Match host keepme.example
    User alice
EOF
  cat > "$T/dbin/ssh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/dssh.log"
args=("\$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[\$i]}" = "--" ]; then
    target="\${args[\$((i+1))]:-}"
    cmd="\${args[\$((i+2))]:-}"
    case "\$target" in
      ai-sandbox-*) exit 0 ;;
      root@192.168.3.188)
        case "\$cmd" in
          "sshinfo claude")
            echo "Warning: Permanently added '192.168.3.188' to known hosts." >&2
            printf 'ip=192.168.3.77\nhostkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeSandboxHostKeyForTests00000000000000\nuserkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeSandboxUserKeyForTests00000000000000\n'
            exit 0 ;;
          "key claude")
            echo "Warning: Permanently added '192.168.3.188' to known hosts." >&2
            printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfake-sandbox-key\n-----END OPENSSH PRIVATE KEY-----\n'
            exit 0 ;;
          *) exit 0 ;;
        esac ;;
    esac
  fi
done
exit 0
EOF
  cat > "$T/dbin/code" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/dcode.log"
exit 0
EOF
  chmod +x "$T/dbin/ssh" "$T/dbin/code"
  : > "$T/dssh.log"; : > "$T/dcode.log"
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" connect claude "/root/my work" 2>&1)"; rc=$?
  check_sh "desktop connect trims trailing whitespace in desktop.env, isolates stderr from private key, prepends managed block before Host *, preserves Match, and encodes spaces in folder URI (#75/#76)" '[ $rc -eq 0 ] && ! grep -q "Permanently added" "$T/dhome/.ssh/ai-sandbox" && head -n 1 "$T/dhome/.ssh/config" | grep -q "^# BEGIN ai-sandbox-claude" && grep -q "^Match host keepme.example" "$T/dhome/.ssh/config" && ! grep -q "10.0.0.1" "$T/dhome/.ssh/config" && grep -q "vscode-remote://ssh-remote+ai-sandbox-claude/root/my%20work" "$T/dcode.log"'
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" ssh claude 2>&1)"; rc=$?
  check_sh "desktop ssh with zero extra args works cleanly under set -u (#76)" '[ $rc -eq 0 ] && grep -q -- "-- ai-sandbox-claude$" "$T/dssh.log"'
fi

echo "== wave 6: remote dispatcher hardening (#80)"
fresh
mkdir -p "$T/state/claude" "$T/state/ssh"
printf 'REMOTE_PROFILES=off\n' > "$T/state/config.env"; chmod 0002 "$T/state/config.env"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "config_value refuses single-digit octal mode 0002 (#80)" '[ $rc -ne 0 ] && grep -q "group/other-writable" <<<"$out"'
chmod 600 "$T/state/config.env"
ln -s "$T/state/config.env" "$T/state/claude/config.env"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "config_value refuses symlinked config.env (#80)" '[ $rc -ne 0 ] && grep -q "a symlink" <<<"$out"'
rm -f "$T/state/claude/config.env" "$T/state/config.env"

# #98: a comment or spaces after a value are not part of it
printf 'REMOTE_PROFILES=on   # my laptop only\nSSH_KEY_FILE="%s/state/mykey"  # moved\r\n' "$T" > "$T/state/config.env"; chmod 600 "$T/state/config.env"
printf 'OTHER-KEY\n' > "$T/state/mykey"; chmod 600 "$T/state/mykey"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "config_value takes a quoted value without the comment after it (#98)" '[ $rc -eq 0 ] && [ "$out" = OTHER-KEY ]'
out="$(R "profile codex" "$(printf 'profile_codex_meta() { :; }\n' | base64 | tr -d '\n')" 2>&1)"; rc=$?
check_sh "  ...and an unquoted one: REMOTE_PROFILES=on   # my laptop only (#98)" '[ $rc -eq 0 ] && grep -q "installed .*profiles/codex.sh" <<<"$out"'
rm -f "$T/state/config.env" "$T/state/mykey"; rm -rf "$T/state/profiles"

# #98: syslog gets the verb and the agent, and nothing else a desktop sent
mkdir -p "$T/logbin"; printf '#!/bin/sh\nshift 3; printf "%%s\\n" "$*" >> "%s/syslog"\n' "$T" > "$T/logbin/logger"; chmod +x "$T/logbin/logger"
for c in "up claude" "agents --meta" "status" "secret sk-live-1234567890 DEEPSEEK_API_KEY" "sk-live-1234567890" "up x;verb=down"; do
  PATH="$T/logbin:$PATH" R "$c" >/dev/null 2>&1
done
check_sh "a call is logged by its verb and agent, and words that are neither as (invalid): they could be a key (#98)" \
  '[ "$(cut -d" " -f2- "$T/syslog")" = "$(printf "%s\n" "verb=up agent=claude" "verb=agents agent=--meta" "verb=status agent=" "verb=secret agent=(invalid)" "verb=(invalid) agent=" "verb=up agent=(invalid)")" ]'

ln -s /etc/hosts "$T/state/ssh/ai-sandbox"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "remote_key refuses symlinked private key (#80)" '[ $rc -ne 0 ] && grep -q "a symlink" <<<"$out"'
rm -f "$T/state/ssh/ai-sandbox"

ln -s "$T/target.env" "$T/state/claude/secrets.env"
out="$(R "secret claude ANTHROPIC_API_KEY" "sk-test-valid" 2>&1)"; rc=$?
check_sh "remote_secret refuses symlinked secrets.env (#80)" '[ $rc -ne 0 ] && grep -q "a symlink" <<<"$out"'
rm -f "$T/state/claude/secrets.env"

printf 'SECRETS_FILE=%s/state/../escape.env\n' "$T" > "$T/state/claude/config.env"; chmod 600 "$T/state/claude/config.env"
out="$(R "secret claude ANTHROPIC_API_KEY" "sk-test-valid" 2>&1)"; rc=$?
check_sh "remote_secret refuses .. traversal in SECRETS_FILE (#80)" '[ $rc -ne 0 ] && grep -q "not a plain absolute path" <<<"$out"'
rm -f "$T/state/claude/config.env"

big="$(python3 -c 'print("a" * 5000)')"
out="$(R "secret claude ANTHROPIC_API_KEY" "$big" 2>&1)"; rc=$?
check_sh "remote_secret rejects oversized value via bounded read (#80)" '[ $rc -ne 0 ] && grep -q "longer than 4096 bytes" <<<"$out"'

python3 -c 'print("\n".join(f"K{i}=" + "x"*1000 for i in range(66)))' > "$T/state/claude/secrets.env"
chmod 600 "$T/state/claude/secrets.env"
out="$(R "secret claude ANTHROPIC_API_KEY" "sk-test-valid" 2>&1)"; rc=$?
check_sh "remote_secret caps total secrets.env size (#80)" '[ $rc -ne 0 ] && grep -q "would exceed 65536 bytes" <<<"$out"'
rm -f "$T/state/claude/secrets.env"

printf 'restrict,pty,command="evil; /root/ai-sandbox-remote.sh --remote" %s ai-sandbox-remote\n' "${K% *}" > "$T/home/.ssh/authorized_keys"
out="$(L list-keys 2>&1)"
check_sh "restricted_re rejects command prefix before ai-sandbox-remote.sh (#80)" '[ "$out" = "(no restricted keys)" ]'
out="$(L install-key <<<"$K" 2>&1)"; rc=$?
check_sh "install-key refuses key with injected command prefix (#80)" '[ $rc -ne 0 ] && grep -q "other access" <<<"$out"'

fresh_root
out="$(IS "$T/copy.sh" "$T/root/../copy.sh" 2>&1)"; rc=$?
check_sh "install-script rejects .. traversal in target path (#80)" '[ $rc -ne 0 ] && grep -q "invalid path" <<<"$out"'
chmod 666 "$T/copy.sh"
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "install-script refuses world-writable copy (#80)" '[ $rc -ne 0 ] && grep -q "group/other-writable" <<<"$out"'
chmod 644 "$T/copy.sh"
make_clone badclone
chmod 666 "$T/root/badclone/ai-sandbox.sh"
out="$(IS "$T/copy.sh" "" 2>&1)"; rc=$?
check_sh "install-script ignores world-writable git clone (#80)" '[ $rc -eq 0 ] && [ ! -L "$T/root/ai-sandbox.sh" ] && grep -q fresh-copy "$T/root/ai-sandbox.sh"'

echo "== wave 7: per-agent SSH keys (#86) and expanded desktop/vscode-connect coverage (#84)"
fresh
mkdir -p "$T/state/claude/ssh" "$T/state/mistral/ssh"
printf 'SSH_KEY_SCOPE=per-agent\n' > "$T/state/config.env"; chmod 600 "$T/state/config.env"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nclaude-only-key\n-----END OPENSSH PRIVATE KEY-----\n' > "$T/state/claude/ssh/ai-sandbox"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nmistral-only-key\n-----END OPENSSH PRIVATE KEY-----\n' > "$T/state/mistral/ssh/ai-sandbox"
chmod 600 "$T/state/claude/ssh/ai-sandbox" "$T/state/mistral/ssh/ai-sandbox"
out="$(R "key claude" 2>&1)"; rc=$?
check_sh "remote_key returns claude's dedicated key under SSH_KEY_SCOPE=per-agent (#86)" '[ $rc -eq 0 ] && grep -q "claude-only-key" <<<"$out"'
out="$(R "key mistral" 2>&1)"; rc=$?
check_sh "remote_key returns mistral's dedicated key under SSH_KEY_SCOPE=per-agent (#86)" '[ $rc -eq 0 ] && grep -q "mistral-only-key" <<<"$out"'
out="$(R "key" 2>&1)"; rc=$?
check_sh "remote_key without agent fails under SSH_KEY_SCOPE=per-agent (#86)" '[ $rc -ne 0 ] && grep -q "requires an agent name" <<<"$out"'

DSK="$(dirname "$SRC")/ai-sandbox-desktop.sh"
VSC="$(dirname "$SRC")/vscode-connect.sh"
if [ -f "$DSK" ] && [ -f "$VSC" ]; then
  fresh
  mkdir -p "$T/dhome/.ssh" "$T/dhome/.ai-sandbox" "$T/dbin"
  printf 'PVE_HOST=root@192.168.3.188\nPVE_KEY=%s/dhome/.ssh/ai-sandbox-pve\nPVE_DIR=/root\n' "$T" > "$T/dhome/.ai-sandbox/desktop.env"
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nfake-pve-key\n-----END OPENSSH PRIVATE KEY-----\n' > "$T/dhome/.ssh/ai-sandbox-pve"
  chmod 600 "$T/dhome/.ssh/ai-sandbox-pve"
  printf 'profile_demo_meta() { PROFILE_CTID=1070; }\n' > "$T/demo.sh"
  cat > "$T/dbin/ssh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/dssh.log"
args=("\$@")
for ((i=0; i<\${#args[@]}; i++)); do
  if [ "\${args[\$i]}" = "--" ]; then
    target="\${args[\$((i+1))]:-}"
    cmd="\${args[\$((i+2))]:-}"
    case "\$target" in
      ai-sandbox-*)
        [ -f "$T/probe-fail" ] && exit 255
        exit 0 ;;
      root@192.168.3.188)
        case "\$cmd" in
          "bash -s")
            cat > "$T/init-stdin.sh"
            exit 0 ;;
          "agents")
            printf 'claude  CT 1052  Claude Code\n'
            exit 0 ;;
          "profile demo")
            cat > "$T/profile-stdin.b64"
            exit 0 ;;
          "up claude"|"down claude"|"reset claude")
            exit 0 ;;
          "sshinfo claude"|"/root/ai-sandbox.sh sshinfo claude")
            printf 'ip=192.168.3.88\nhostkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeWave7HostKey000000000000000000000000\nuserkey=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeWave7UserKey000000000000000000000000\nuser=agent\nkeyscope=per-agent\n'
            exit 0 ;;
          "key claude")
            printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nwave7-per-agent-key\n-----END OPENSSH PRIVATE KEY-----\n'
            exit 0 ;;
          *) exit 0 ;;
        esac ;;
    esac
  fi
done
exit 0
EOF
  cat > "$T/dbin/scp" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/dscp.log"
dst="\${!#}"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nwave7-scp-per-agent-key\n-----END OPENSSH PRIVATE KEY-----\n' > "\$dst"
exit 0
EOF
  cat > "$T/dbin/code" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/dcode.log"
exit 0
EOF
  chmod +x "$T/dbin/ssh" "$T/dbin/scp" "$T/dbin/code"
  : > "$T/dssh.log"; : > "$T/dscp.log"; : > "$T/dcode.log"

  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" up claude --code /home/agent/work 2>&1)"; rc=$?
  check_sh "desktop up --code honors sshinfo user=agent & keyscope=per-agent and opens VS Code (#84/#86)" \
    '[ $rc -eq 0 ] && grep -q "User agent" "$T/dhome/.ssh/config" && grep -q "IdentityFile ~/.ssh/ai-sandbox-claude" "$T/dhome/.ssh/config" && grep -q "wave7-per-agent-key" "$T/dhome/.ssh/ai-sandbox-claude" && grep -q "vscode-remote://ssh-remote+ai-sandbox-claude/home/agent/work" "$T/dcode.log"'

  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" down claude 2>&1)"; rc=$?
  check_sh "desktop down invokes remote down verb (#84)" '[ $rc -eq 0 ] && grep -q -- "root@192.168.3.188 down claude" "$T/dssh.log"'

  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" reset claude 2>&1)"; rc=$?
  check_sh "desktop reset invokes remote reset verb (#84)" '[ $rc -eq 0 ] && grep -q -- "root@192.168.3.188 reset claude" "$T/dssh.log"'

  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" profile "$T/demo.sh" 2>&1)"; rc=$?
  check_sh "desktop profile uploads base64 payload to remote profile verb (#84)" '[ $rc -eq 0 ] && [ -s "$T/profile-stdin.b64" ] && grep -q -- "root@192.168.3.188 profile demo" "$T/dssh.log"'

  # vscode-connect.sh fast path (pinned entry exists & probe succeeds -> no host query)
  : > "$T/dssh.log"; : > "$T/dcode.log"
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" PVE_HOST=root@192.168.3.188 bash "$VSC" claude "/home/agent/my repo" 2>&1)"; rc=$?
  check_sh "vscode-connect.sh fast path skips host query on pinned entry and encodes folder URI (#84)" \
    '[ $rc -eq 0 ] && ! grep -q "192.168.3.188" "$T/dssh.log" && grep -q "vscode-remote://ssh-remote+ai-sandbox-claude/home/agent/my%20repo" "$T/dcode.log"'

  # vscode-connect.sh stale path (missing pinned entry -> fetches sshinfo + per-agent key via scp, pins hostkey & user=agent, defaults folder to /home/agent)
  rm -f "$T/dhome/.ssh/config" "$T/dhome/.ssh/ai-sandbox-claude" "$T/dhome/.ssh/ai-sandbox-claude.known_hosts"
  : > "$T/dssh.log"; : > "$T/dscp.log"; : > "$T/dcode.log"
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" PVE_HOST=root@192.168.3.188 bash "$VSC" claude 2>&1)"; rc=$?
  check_sh "vscode-connect.sh stale path fetches per-agent PVE_KEY, pins hostkey, sets User agent, and defaults folder to /home/agent (#84/#86/#94)" \
    '[ $rc -eq 0 ] && grep -q "/root/.ai-sandbox/claude/ssh/ai-sandbox" "$T/dscp.log" && grep -q "User agent" "$T/dhome/.ssh/config" && grep -q "IdentityFile ~/.ssh/ai-sandbox-claude" "$T/dhome/.ssh/config" && grep -q "^ai-sandbox-claude ssh-ed25519 " "$T/dhome/.ssh/ai-sandbox-claude.known_hosts" && grep -q "vscode-remote://ssh-remote+ai-sandbox-claude/home/agent$" "$T/dcode.log"'

  # ai-sandbox-desktop.sh connect without explicit folder defaults to /home/agent for user=agent (#94)
  : > "$T/dcode.log"
  out="$(PATH="$T/dbin:$PATH" HOME="$T/dhome" bash "$DSK" connect claude 2>&1)"; rc=$?
  check_sh "desktop connect without explicit folder defaults to /home/agent when sshinfo reports user=agent (#94)" \
    '[ $rc -eq 0 ] && grep -q "vscode-remote://ssh-remote+ai-sandbox-claude/home/agent$" "$T/dcode.log"'

  # desktop init end-to-end with mocked ssh + pre-existing keypair (non-interactive)
  rm -rf "$T/inithome"; mkdir -p "$T/inithome/.ssh"
  : > "$T/dssh.log"
  ssh-keygen -t ed25519 -N "" -C "ai-sandbox-remote" -f "$T/inithome/.ssh/ai-sandbox-pve" >/dev/null 2>&1
  out="$(PATH="$T/dbin:$PATH" HOME="$T/inithome" bash "$DSK" init --pve-host root@192.168.3.188 2>&1)"; rc=$?
  check_sh "desktop init uploads remote/main payloads, saves desktop.env (0600), and verifies restricted key (#84)" \
    '[ $rc -eq 0 ] && [ -s "$T/init-stdin.sh" ] && grep -q "install-key" "$T/init-stdin.sh" && grep -q "^PVE_HOST=root@192.168.3.188$" "$T/inithome/.ai-sandbox/desktop.env" && [ "$(mode_of "$T/inithome/.ai-sandbox/desktop.env")" = "600" ]'
fi

echo
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
