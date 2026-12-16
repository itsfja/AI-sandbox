#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034  # check_sh evals its condition: $out, $rc and the rest are read there
# Tests for the Linux and macOS desktop scripts, ai-sandbox-desktop.sh and
# vscode-connect.sh. Runs as any user: ssh, scp and code are stand-ins
# (tests/mock/desktop-commands), and each section has a home folder of its own.
# The scripts run in the Bash that runs this file. A Mac comes with Bash 3.2
# and BSD tools, so run it with /bin/bash there; this file sticks to those too.
# Usage: bash tests/run-desktop-tests.sh
set -uo pipefail
exec < /dev/null   # nothing may wait for an answer
REPO="$(cd "$(dirname "$0")/.." && pwd)"
SSH="$(command -v ssh)"
KEYGEN="$(command -v ssh-keygen)"; export KEYGEN
unset PVE_HOST PVE_SCRIPT PVE_KEY SSH_ALIAS AGENT   # yours do not count here
pass=0; fail=0
ok()  { echo "  PASS $*"; pass=$((pass+1)); }
bad() { echo "  FAIL $*"; fail=$((fail+1)); }
check_sh() { local d="$1"; shift; if eval "$1"; then ok "$d"; else bad "$d"; fi; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }   # GNU, BSD

KEYS="$(mktemp -d)"; CLEANUP_DIRS=("$KEYS")
trap 'rm -rf "${CLEANUP_DIRS[@]}"' EXIT
for k in desktop sandbox newsandbox host newhost; do "$KEYGEN" -q -t ed25519 -N "" -C "$k" -f "$KEYS/$k"; done
pub() { cut -d' ' -f1,2 "$KEYS/$1.pub"; }

sandbox() {   # what the host says about the claude sandbox: <ip> <its host key> <key that opens it> [<line>...]
  local key="$3"
  {
    printf 'ip=%s\nhostkey=%s\nuserkey=%s\n' "$1" "$(pub "$2")" "$(pub "$3")"
    shift 3
    [ $# -eq 0 ] || printf '%s\n' "$@"
  } > "$T/answers/sshinfo_claude"
  cp "$T/answers/sshinfo_claude" "$T/answers/_root_ai_sandbox_sh_sshinfo_claude"
  cp "$KEYS/$key" "$T/answers/key_claude"; cp "$KEYS/$key" "$T/answers/scp"
}
fresh() {   # a desktop that init has set up, and a host with the claude sandbox on it
  local c
  T="$(mktemp -d)"; CLEANUP_DIRS+=("$T"); H="$T/home"
  mkdir -p "$T/bin" "$T/answers" "$H/.ssh" "$H/.ai-sandbox"
  for c in ssh scp ssh-keygen ssh-add code pbpaste; do ln -s "$REPO/tests/mock/desktop-commands" "$T/bin/$c"; done
  cp "$KEYS/desktop" "$H/.ssh/ai-sandbox-pve"; cp "$KEYS/desktop.pub" "$H/.ssh/ai-sandbox-pve.pub"
  printf 'PVE_HOST=root@192.168.3.188\nPVE_KEY=%s\nPVE_DIR=/root\n' "$H/.ssh/ai-sandbox-pve" > "$H/.ai-sandbox/desktop.env"
  printf 'claude\t1052\tbuiltin\tANTHROPIC_API_KEY\tClaude Code\ncodex\t1054\tdropin\tOPENAI_API_KEY\tOpenAI Codex CLI\n' > "$T/answers/agents___meta"
  sandbox 192.168.3.77 host sandbox
  quiet
}
quiet() { : > "$T/ssh.log"; : > "$T/scp.log"; : > "$T/code.log"; }
D() { PATH="$T/bin:$PATH" HOME="$H" "$BASH" "$REPO/ai-sandbox-desktop.sh" "$@" 2>&1; }
V() { PATH="$T/bin:$PATH" HOME="$H" PVE_HOST="${PVE_HOST-root@192.168.3.188}" "$BASH" "$REPO/vscode-connect.sh" "$@" 2>&1; }
to_host() { grep -qxF -- "-i $H/.ssh/ai-sandbox-pve -o IdentitiesOnly=yes -o ConnectTimeout=10 $1" "$T/ssh.log"; }
entry() {   # $1 = ERE: a setting that OpenSSH gets for the sandbox from ~/.ssh/config
  grep -qxE -- "$1" <<<"$("$SSH" -G -F "$H/.ssh/config" ai-sandbox-claude 2>/dev/null)"
}
pinned() {   # $1 = IP, $2 = host key: ssh uses that address, that key and no other
  [ "$(cat "$H/.ssh/ai-sandbox-claude.known_hosts")" = "ai-sandbox-claude $(pub "$2")" ] \
    && entry "hostname $1" && entry 'stricthostkeychecking (yes|true)' && entry 'hostkeyalias ai-sandbox-claude' \
    && entry 'userknownhostsfile [^ ]*/\.ssh/ai-sandbox-claude\.known_hosts'
}
no_litter() { [ -z "$(find "$H/.ssh/" -mindepth 1 -name '.*')" ]; }   # every temp file starts with a dot
echo "bash $BASH_VERSION, $(uname -s)"

echo "== ai-sandbox-desktop.sh: connect and ssh"
fresh
# as editors and older versions leave things: spaces and CRLF, loose defaults, an unmanaged block
printf 'PVE_HOST=root@192.168.3.188   \r\nPVE_KEY=%s  \r\nPVE_DIR=/root \r\n' "$H/.ssh/ai-sandbox-pve" > "$H/.ai-sandbox/desktop.env"
cat > "$H/.ssh/config" <<'EOF'
Host *
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null

Host ai-sandbox-claude
    HostName 10.0.0.1

Match host keepme.example
    User alice
EOF
out="$(D connect claude '/root/my 50% #1?')"; rc=$?
check_sh "connect saves the sandbox key as the host sends it, with none of ssh's messages in it (#76)" '[ $rc -eq 0 ] && cmp -s "$KEYS/sandbox" "$H/.ssh/ai-sandbox"'
check_sh "  ...pins the host key, whatever an older block or Host * says (#63/#75)" 'pinned 192.168.3.77 host'
check_sh "  ...and keeps the rest of ~/.ssh/config, behind its own block" 'grep -q "^# BEGIN ai-sandbox-claude" <<<"$(head -n 1 "$H/.ssh/config")" && grep -qx "Host \*" "$H/.ssh/config" && grep -qx "Match host keepme.example" "$H/.ssh/config" && ! grep -q "10\.0\.0\.1" "$H/.ssh/config"'
check_sh "  ...all for this user only" '[ "$(mode_of "$H/.ssh/ai-sandbox")$(mode_of "$H/.ssh/config")$(mode_of "$H/.ssh/ai-sandbox-claude.known_hosts")" = 600600600 ]'
check_sh "  ...and opens VS Code in the folder, whatever is in its name (#75)" 'grep -qxF -- "--folder-uri vscode-remote://ssh-remote+ai-sandbox-claude/root/my%2050%25%20%231%3F" "$T/code.log"'
quiet
out="$(D ssh claude uname -a)"; rc=$?
check_sh "ssh runs the words after the agent's name in the sandbox (#63)" '[ $rc -eq 0 ] && [ "$(tail -n 1 "$T/ssh.log")" = "-- ai-sandbox-claude uname -a" ]'
check_sh "  ...and does not fetch a key that is still right (#99)" '! grep -q " key claude$" "$T/ssh.log"'
out="$(D ssh claude)"; rc=$?
check_sh "ssh with no words after it opens a terminal (#76)" '[ $rc -eq 0 ] && [ "$(tail -n 1 "$T/ssh.log")" = "-- ai-sandbox-claude" ]'
out="$(D connect claude)"; rc=$?
check_sh "connect opens /root when no folder is given" '[ $rc -eq 0 ] && [ "$(tail -n 1 "$T/code.log")" = "--folder-uri vscode-remote://ssh-remote+ai-sandbox-claude/root" ]'

echo "== ai-sandbox-desktop.sh: up, down, reset, status, agents"
sandbox 192.168.3.78 newhost newsandbox; quiet
out="$(D up claude)"; rc=$?
check_sh "up builds through the restricted key, with a terminal for the questions it may ask (#84)" '[ $rc -eq 0 ] && to_host "-t -- root@192.168.3.188 up claude"'
check_sh "  ...and pins the new sandbox's address and host key, if you have connected before (#99)" 'pinned 192.168.3.78 newhost'
check_sh "  ...with the key that opens it now, if the host has another one (#99)" 'cmp -s "$KEYS/newsandbox" "$H/.ssh/ai-sandbox"'
check_sh "  ...and no temp files left in ~/.ssh (#99)" no_litter
echo 1 > "$T/answers/sshinfo_claude.rc"
out="$(D reset claude)"; rc=$?
check_sh "reset that can do all but the pinning says so, and does not fail (#99)" '[ $rc -eq 0 ] && to_host "-t -- root@192.168.3.188 reset claude" && grep -q "could not pin the rebuilt sandbox.s new SSH host key; run .* connect claude" <<<"$out"'
rm -f "$T/answers/sshinfo_claude.rc"; quiet
D down claude >/dev/null; D status >/dev/null; D status claude >/dev/null; D agents >/dev/null; D agents --meta >/dev/null
check_sh "down, status and agents reach the host as they are, and ask it nothing else (#84)" 'to_host "-t -- root@192.168.3.188 down claude" && to_host "-- root@192.168.3.188 status" && to_host "-- root@192.168.3.188 status claude" && to_host "-- root@192.168.3.188 agents" && to_host "-- root@192.168.3.188 agents --meta" && [ "$(grep -c "" "$T/ssh.log")" = 5 ]'
echo 3 > "$T/answers/up_claude.rc"; quiet
out="$(D up claude --code)"; rc=$?
check_sh "a build that fails on the host fails here, and opens nothing (#99)" '[ $rc -eq 3 ] && [ ! -s "$T/code.log" ]'
fresh
sandbox 192.168.3.88 host sandbox user=agent keyscope=per-agent
out="$(D up claude --code /home/agent/work)"; rc=$?
check_sh "up --code opens VS Code, as the user and with the key that the host names (#84/#86)" '[ $rc -eq 0 ] && pinned 192.168.3.88 host && entry "user agent" && entry "identityfile [^ ]*/\.ssh/ai-sandbox-claude" && cmp -s "$KEYS/sandbox" "$H/.ssh/ai-sandbox-claude" && grep -qx -- "--folder-uri vscode-remote://ssh-remote+ai-sandbox-claude/home/agent/work" "$T/code.log"'
out="$(D connect claude)"; rc=$?
check_sh "  ...and that user's home when no folder is given (#94)" '[ $rc -eq 0 ] && [ "$(tail -n 1 "$T/code.log")" = "--folder-uri vscode-remote://ssh-remote+ai-sandbox-claude/home/agent" ]'
out="$(D status --pve-host "-oProxyCommand=evil")"; rc=$?
check_sh "a --pve-host that ssh would read as an option is refused (#63)" '[ $rc -ne 0 ] && grep -q "PVE_HOST must look like" <<<"$out"'
out="$(D up golden)"; rc=$?
check_sh "golden is not an agent" '[ $rc -ne 0 ] && grep -q "give an agent name" <<<"$out"'

echo "== ai-sandbox-desktop.sh: secret and profile"
fresh
out="$(D secret codex --stdin <<<"sk-codex-test-12345")"; rc=$?
check_sh "secret asks the host for the name of a drop-in's key (#62/#63)" '[ $rc -eq 0 ] && to_host "-- root@192.168.3.188 secret codex OPENAI_API_KEY"'
check_sh "  ...and sends the key on stdin, in no command line (#99)" '[ "$(od -c "$T/stdin")" = "$(printf "sk-codex-test-12345\n" | od -c)" ] && ! grep -q "sk-codex" "$T/ssh.log"'
out="$(D secret claude --stdin <<<"sk-ant-oat01-token-12345")"; rc=$?
check_sh "a Claude subscription token is saved under its own name (#63)" '[ $rc -eq 0 ] && to_host "-- root@192.168.3.188 secret claude CLAUDE_CODE_OAUTH_TOKEN"'
printf '\357\273\277  sk-clip-test-12345 \r' > "$T/answers/clipboard"
out="$(D secret claude --from-clipboard)"; rc=$?
check_sh "a key from the clipboard loses the spaces, line end and byte-order mark around it (#99)" '[ $rc -eq 0 ] && [ "$(cat "$T/stdin")" = sk-clip-test-12345 ]'
echo 1 > "$T/answers/agents___meta.rc"
out="$(D secret mistral --stdin <<<"sk-old-host-12345")"; rc=$?
check_sh "a host too old to tell the name: the built-in agents still work (#99)" '[ $rc -eq 0 ] && to_host "-- root@192.168.3.188 secret mistral MISTRAL_API_KEY"'
rm -f "$T/answers/agents___meta.rc" "$T/stdin"
out="$(D secret claude --stdin <<<"short")"; rc=$?
check_sh "a paste that went wrong is refused here, and nothing is sent (#99)" '[ $rc -ne 0 ] && grep -q "that is not a key (5 character(s)" <<<"$out" && [ ! -e "$T/stdin" ]'
printf 'first-line-12345\nsecond-line-12345\n' > "$T/answers/clipboard"
out="$(D secret claude --from-clipboard)"; rc=$?
check_sh "  ...and so is one of two lines, without showing it (#99)" '[ $rc -ne 0 ] && ! grep -q "first-line" <<<"$out" && [ ! -e "$T/stdin" ]'
printf 'profile_demo_meta() { PROFILE_CTID=1070; }\r\n# \303\251\r\n' > "$T/demo.sh"
out="$(D profile "$T/demo.sh")"; rc=$?
check_sh "profile sends the file, with Unix line ends, as one line of base64 (#84/#99)" '[ $rc -eq 0 ] && to_host "-- root@192.168.3.188 profile demo" && [ "$(tr -d "\n" < "$T/stdin" | base64 --decode)" = "$(tr -d "\r" < "$T/demo.sh")" ]'

echo "== ai-sandbox-desktop.sh: init"
fresh
rm -rf "$H/.ssh" "$H/.ai-sandbox"; mkdir "$T/host"
printf 'PVE_DIR=%s\n' "$T/host" > "$T/desktop.env"; mkdir "$H/.ai-sandbox"; cp "$T/desktop.env" "$H/.ai-sandbox/"
out="$(D init --pve-host root@192.168.3.188)"; rc=$?
check_sh "init makes the desktop key, saves the settings and tries the restricted key (#84)" '[ $rc -eq 0 ] && [ -s "$H/.ssh/ai-sandbox-pve.pub" ] && grep -qx "PVE_HOST=root@192.168.3.188" "$H/.ai-sandbox/desktop.env" && grep -qxF "PVE_KEY=$H/.ssh/ai-sandbox-pve" "$H/.ai-sandbox/desktop.env" && to_host "-- root@192.168.3.188 agents" && grep -q "^ai-sandbox: ready" <<<"$out"'
check_sh "  ...settings for this user only" '[ "$(mode_of "$H/.ai-sandbox/desktop.env")" = 600 ]'
check_sh "  ...and logs in once, as you do" '[ "$(head -n 1 "$T/ssh.log")" = "-o ConnectTimeout=10 -- root@192.168.3.188 bash -s" ] && [ "$(grep -c "" "$T/ssh.log")" = 2 ]'
if [ "$(uname -s)" != Darwin ]; then   # the host's half needs the host's GNU tools
  sent="$(AI_SANDBOX_SCRIPT="$T/host/ai-sandbox.sh" HOOK_SNIPPET_DIR="$T/snip" AUTHORIZED_KEYS="$T/host/authorized_keys" "$BASH" -s < "$T/stdin" 2>&1)"; rc=$?
  check_sh "what it sends installs both scripts on the host, as they are here (#99)" '[ $rc -eq 0 ] && cmp -s "$REPO/ai-sandbox-remote.sh" "$T/host/ai-sandbox-remote.sh" && cmp -s "$REPO/ai-sandbox.sh" "$T/host/ai-sandbox.sh"'
  [ $rc -eq 0 ] || tail -n 5 <<<"$sent"
  check_sh "  ...and lets the desktop key in for the sandbox commands alone (#99)" '[ "$(grep -c "" "$T/host/authorized_keys")" = 1 ] && grep -qF " --remote\" $(cut -d" " -f1,2 "$H/.ssh/ai-sandbox-pve.pub") ai-sandbox-remote" "$T/host/authorized_keys" && grep -q "^restrict,pty,command=" "$T/host/authorized_keys"'
fi
cp "$H/.ssh/ai-sandbox-pve.pub" "$T/answers/agent"; quiet
out="$(D init)"; rc=$?
check_sh "init again keeps the key and, with that key in ssh-agent, does not log in with it (#99)" '[ $rc -eq 0 ] && cmp -s "$H/.ssh/ai-sandbox-pve.pub" "$T/answers/agent" && [ "$(head -n 1 "$T/ssh.log")" = "-o IdentitiesOnly=yes -o ConnectTimeout=10 -- root@192.168.3.188 bash -s" ]'
out="$(D status)"
check_sh "  ...which every command warns about, with the way out (#99)" 'grep -qF "ssh-add -d \"$H/.ssh/ai-sandbox-pve\"" <<<"$out"'
rm -f "$H/.ai-sandbox/desktop.env" "$T/answers/agent"; echo 255 > "$T/answers/bash__s.rc"
out="$(D init --pve-host root@192.168.3.188)"; rc=$?
check_sh "init that cannot log in says so and saves no settings (#99)" '[ $rc -ne 0 ] && grep -q "host setup failed" <<<"$out" && [ ! -e "$H/.ai-sandbox/desktop.env" ]'

echo "== vscode-connect.sh"
fresh
sandbox 192.168.3.88 host sandbox user=agent keyscope=per-agent
out="$(V claude)"; rc=$?
check_sh "first run: asks the host, fetches the agent's own key and pins the host key (#84/#86)" '[ $rc -eq 0 ] && [ "$(cut -d" " -f1-3 "$T/scp.log")" = "-q -- root@192.168.3.188:/root/.ai-sandbox/claude/ssh/ai-sandbox" ] && cmp -s "$KEYS/sandbox" "$H/.ssh/ai-sandbox-claude" && pinned 192.168.3.88 host && entry "user agent"'
check_sh "  ...opens that user's home (#94)" 'grep -qx -- "--folder-uri vscode-remote://ssh-remote+ai-sandbox-claude/home/agent" "$T/code.log"'
check_sh "  ...and leaves no temp files in ~/.ssh (#99)" no_litter
quiet
out="$(V claude "/home/agent/my repo")"; rc=$?
check_sh "from then on it does not ask the host again (#84)" '[ $rc -eq 0 ] && ! grep -q "192\.168\.3\.188" "$T/ssh.log" && [ ! -s "$T/scp.log" ] && grep -qx -- "--folder-uri vscode-remote://ssh-remote+ai-sandbox-claude/home/agent/my%20repo" "$T/code.log"'
sandbox 192.168.3.89 newhost sandbox user=agent keyscope=per-agent; quiet
out="$(V claude)"; rc=$?
check_sh "  ...until a rebuild gives the sandbox a new host key, which it pins (#99)" '[ $rc -eq 0 ] && pinned 192.168.3.89 newhost && [ ! -s "$T/scp.log" ] && [ -s "$T/code.log" ]'
sandbox 192.168.3.89 host newsandbox user=agent keyscope=per-agent; quiet
printf 'half a k' > "$T/answers/scp"; echo 1 > "$T/answers/scp.rc"
out="$(V claude)"; rc=$?
check_sh "a key that cannot be fetched whole leaves the old one as it was (#99)" '[ $rc -ne 0 ] && grep -q "could not fetch the sandbox key" <<<"$out" && cmp -s "$KEYS/sandbox" "$H/.ssh/ai-sandbox-claude" && no_litter && [ ! -s "$T/code.log" ]'
rm -f "$T/answers/scp.rc"; echo 1 > "$T/answers/_root_ai_sandbox_sh_sshinfo_claude.rc"
out="$(V claude)"; rc=$?
check_sh "a sandbox that is not running: says how to start it (#99)" '[ $rc -ne 0 ] && grep -q "Not running? Run ./root/ai-sandbox.sh up claude." <<<"$out"'
quiet
for bad_host in "-oProxyCommand=evil" "root@host extra"; do
  out="$(PVE_HOST="$bad_host" V mistral)"; rc=$?
  check_sh "PVE_HOST='$bad_host' is refused (#60)" '[ $rc -ne 0 ] && grep -q "invalid PVE_HOST" <<<"$out"'
done
out="$(SSH_ALIAS=$'a\nProxyCommand evil' V mistral)"; rc=$?
check_sh "an SSH_ALIAS with a line break is refused (#75)" '[ $rc -ne 0 ] && grep -q "invalid SSH_ALIAS" <<<"$out"'
out="$(SSH_ALIAS=../escape V mistral)"; rc=$?
check_sh "  ...and one that leaves ~/.ssh (#75)" '[ $rc -ne 0 ] && grep -q "invalid SSH_ALIAS" <<<"$out"'
out="$(PVE_SCRIPT="/root/x;id" V mistral)"; rc=$?
check_sh "a PVE_SCRIPT with shell characters is refused (#75)" '[ $rc -ne 0 ] && grep -q "invalid PVE_SCRIPT" <<<"$out"'
out="$(PVE_KEY="/root/k;id" V mistral)"; rc=$?
check_sh "  ...and such a PVE_KEY (#75)" '[ $rc -ne 0 ] && grep -q "invalid PVE_KEY" <<<"$out"'
check_sh "  ...all before anything is called" '[ ! -s "$T/ssh.log" ] && [ ! -s "$T/scp.log" ]'

echo
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
