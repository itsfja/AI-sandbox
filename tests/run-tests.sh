#!/usr/bin/env bash
# Dry-run tests for ai-sandbox.sh against the mock Proxmox commands.
# Needs root (STATE_DIR ownership checks, EUID guards), bash, python3 (3.11+), ssh-keygen.
# Usage: sudo bash tests/run-tests.sh [path/to/ai-sandbox.sh]
set -uo pipefail
[ ! -d /etc/pve ] || { echo "refusing to run on a Proxmox host" >&2; exit 2; }
SRC="$(readlink -f "${1:-$(dirname "$0")/../ai-sandbox.sh}")"
HERE="$(cd "$(dirname "$0")" && pwd)/mock"
pass=0; fail=0
ok()   { echo "  PASS $*"; pass=$((pass+1)); }
bad()  { echo "  FAIL $*"; fail=$((fail+1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
# check_sh "desc" 'COND': COND is evaluated whole, so `a && b` is ONE check.
# (`check "desc" a && b` runs only `a` inside check; b's result is dropped.)
# Single-quote COND: $out, $rc and $T expand at evaluation time.
check_sh() { local d="$1"; shift; if eval "$1"; then ok "$d"; else bad "$d"; fi; }

CLEANUP_DIRS=()
trap 'rm -rf ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}' EXIT

fresh() {   # new isolated world; sets T and S (script copy)
  T="$(mktemp -d)"; CLEANUP_DIRS+=("$T"); export MOCK_T="$T"
  mkdir -p "$T/state" "$T/fw" "$T/snip" "$T/home/.ssh" "$T/lock"
  chmod 700 "$T/state" "$T/lock"
  printf '[OPTIONS]\nenable: 1\n' > "$T/fw/cluster.fw"
  S="$T/ai-sandbox.sh"; cp "$SRC" "$S"; chmod +x "$S"
}
run() {   # run the script copy in the mock world
  env PATH="$HERE/bin:$PATH" HOME="$T/home" STATE_DIR="$T/state" FW_DIR="$T/fw" PVE_LXC_DIR="$T/conf" SYSTEMD_UNIT_DIR="$T/units" \
      HOOK_SNIPPET_DIR="$T/snip" LOCK_DIR="$T/lock" AUTO_UPDATE=off TEMPLATE=local:vztmpl/debian-12.tar.zst \
      EXPORT_DIR="$T/export" "$@"
}
calls_lack() { ! grep -qE "$1" "$T/calls.log"; }
origin_of() { cat "$T/lvorigin/vm-$1-disk-0" 2>/dev/null; }   # lvmthin: a linked clone's LVM origin
hookvars() {   # what reaches an env-less hook or systemd unit: the config, not your shell
  echo "STATE_DIR=$T/state FW_DIR=$T/fw PVE_LXC_DIR=$T/conf HOOK_SNIPPET_DIR=$T/snip LOCK_DIR=$T/lock AUTO_UPDATE=off TEMPLATE=local:vztmpl/d.tar.zst"
}
run_deferred() {   # $1 = unit; run the job post-stop handed to systemd-run, env-less like a unit
  env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" \
    bash -c "$(hookvars) ${2:-} $(cat "$T/deferred/$1.cmd")" 2>&1
}
# A GUI Stop as PVE runs it: the CT has stopped, but `pct status` still says
# running and the CT config lock is held until post-stop returns. Sets
# STOP_OUT (hook output) and STOP_RC; the park job is left in deferred/.
gui_stop_hook() {   # $1 = vmid
  rm -f "$T/run/$1"; rm -rf "$T/deferred"
  mkdir -p "$T/locked" "$T/stopping" "$T/unit-active"
  touch "$T/locked/$1" "$T/stopping/$1" "$T/unit-active/$1"
  : > "$T/calls.log"
  STOP_OUT="$(env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" bash -c "$(hookvars) $S hook $1 post-stop" 2>&1)"; STOP_RC=$?
  rm -f "$T/locked/$1" "$T/stopping/$1" "$T/unit-active/$1"   # Stop task ends
}
add_fake_profile() {   # second agent, to test parallel instances
  python3 - "$S" <<'EOF'
import sys; p=sys.argv[1]; s=open(p).read()
fake='''profile_fake_meta() { PROFILE_CTID=1059; PROFILE_LABEL="Fake CLI"; PROFILE_VSCODE_EXT=""; }
profile_fake_install() { echo "echo installing fake"; }
profile_fake_verify() { echo "fake --version"; }
profile_fake_credentials() { ct_push_file "$SECRETS_FILE" /root/.fake/env 600; }
profile_fake_credential_paths() { echo /root/.fake/env; }
profile_fake_policy() { local t; t="$(mktemp)"; echo "mcp=$(bool_word "$AGENT_MCP")" > "$t"; ct_push_file "$t" /etc/fake/policy 444; rm -f "$t"; }

'''
marker='# --------------------------- dispatch'
assert s.count(marker)==1
open(p,'w').write(s.replace(marker, fake+marker))
EOF
}

echo "== agents / argument handling"
fresh
out="$(run "$S" agents)"; check "agents lists mistral with CT 1051" grep -q 'mistral *CT 1051 *Mistral Vibe CLI' <<<"$out"
out="$(run "$S" up 2>&1)"; rc=$?
check "up without agent fails" [ $rc -ne 0 ]
check "  ...and names known agents" grep -q 'known agents: claude deepseek gemini mistral vibedeepseek' <<<"$out"
out="$(run "$S" up bogus 2>&1)"; check "unknown agent rejected" grep -q "unknown agent 'bogus'" <<<"$out"
out="$(run "$S" up 'Mistral;rm' 2>&1)"; check "invalid agent name rejected" grep -q "unknown agent" <<<"$out"
out="$(run AGENT=mistral "$S" status 2>&1)"; check "AGENT env works for status" grep -q '^mistral: no sandbox (CT 1051 absent)' <<<"$out"
out="$(run "$S" status 2>&1)"; check "status with no agent lists all (none)" grep -q 'no ai-sandbox CTs' <<<"$out"

echo "== full up (no secrets yet)"
fresh
out="$(run "$S" up mistral 2>&1)"; rc=$?
check "up exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -15
check "prints sandbox ready + ssh line" grep -q "ssh -i $T/state/ssh/ai-sandbox root@192.168.3.77" <<<"$out"
check "missing secrets -> warning + mistral hint" grep -q "create a Vibe key at chat.mistral.ai" <<<"$out"
check "CT 1051 created with hostname ai-sandbox-mistral" grep -q '^hostname: ai-sandbox-mistral$' "$T/conf/1051.conf"
check "  ...tagged ai-sandbox" grep -q '^tags: ai-sandbox$' "$T/conf/1051.conf"
check "  ...hookscript attached" grep -q '^hookscript: local:snippets/ai-sandbox-hook.sh$' "$T/conf/1051.conf"
check "  ...firewall=1 and pinned MAC" grep -qE '^net0: .*hwaddr=02:([0-9a-f]{2}:){4}[0-9a-f]{2},firewall=1' "$T/conf/1051.conf"
check "MAC retained under state/mistral/mac" grep -qE '^02:' "$T/state/mistral/mac"
check_sh "shared keypair generated" '[ -f "$T/state/ssh/ai-sandbox" ] && [ -f "$T/state/ssh/ai-sandbox.pub" ]'
check "ssh dir is 700" [ "$(stat -c %a "$T/state/ssh")" = 700 ]
check "hook shim written and executable" [ -x "$T/snip/ai-sandbox-hook.sh" ]
check "  ...shim calls this script's hook" grep -q "exec $S hook" "$T/snip/ai-sandbox-hook.sh"
check "firewall file has marker + lan-block" grep -q '^# ai-sandbox managed firewall (CT 1051, EGRESS_POLICY=lan-block)' "$T/fw/1051.fw"
P="$T/ct/1051/root/provision-base.sh"
check "provision script pushed" [ -f "$P" ]
check "  ...has baseline apt toolchain" grep -q 'ripgrep man-db sudo locales' "$P"
# the script's own lines up to the baseline install, then a marker, with an
# apt-get that cannot install: the build must stop before the marker
mkdir -p "$T/fakeapt"
printf '#!/bin/sh\n[ "$1" = install ] && { echo "E: Unable to locate package ripgrep" >&2; exit 100; }\nexit 0\n' > "$T/fakeapt/apt-get"
chmod +x "$T/fakeapt/apt-get"
{ sed -n '1,/sudo locales/p' "$P"; echo 'echo AFTER-APT'; } > "$T/apt-part.sh"
apt_out="$(PATH="$T/fakeapt:$PATH" bash "$T/apt-part.sh" 2>&1)"; apt_rc=$?   # $out stays the up output
check "  ...and a failed apt install stops the build (#51)" bash -c '[ "$1" -eq 100 ] && grep -q "Unable to locate package" <<<"$2" && ! grep -q AFTER-APT <<<"$2"' _ "$apt_rc" "$apt_out"
check "  ...has Vibe installer" grep -q 'https://mistral.ai/vibe/install.sh | bash' "$P"
check "  ...ends with verify" [ "$(tail -n1 "$P")" = "vibe --version" ]
check "  ...pins key-only root ssh" grep -q '10-ai-sandbox-root-key-only.conf' "$P"
check "  ...is valid bash" bash -n "$P"
C="$T/ct/1051/root/.vibe/config.toml"
check "policy config injected" [ -f "$C" ]
check "  ...mode 400" [ "$(stat -c %a "$C")" = 400 ]
check "  ...all default-deny" [ "$(grep -c '= false$' "$C")" = 3 ]
check "summary line names the agent" grep -q 'hardening: firewall=lan-block (active); mistral=(connectors=off, mcp=off, auto_approve=off)' <<<"$out"

echo "== secrets, overrides, config files"
fresh
mkdir -p "$T/state/mistral"
printf 'MISTRAL_API_KEY=test-not-real\n' > "$T/state/mistral/secrets.env"; chmod 644 "$T/state/mistral/secrets.env"
printf 'CORES=2\nRAM_MB="8192"\nEGRESS_ALLOW=192.168.3.50/32\n' > "$T/state/config.env"
printf '# per-agent\nCORES=8\nAGENT_MCP=on\nBOGUS_EXPANSION=$(touch %s/pwned)\n' "$T" > "$T/state/mistral/config.env"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check "up with config files exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -15
check "agent config beats global (cores 8)" grep -q -- '--cores 8 --memory 8192' "$T/calls.log"
check "global config applies (EGRESS_ALLOW in .fw)" grep -q 'OUT ACCEPT -dest 192.168.3.50/32' "$T/fw/1051.fw"
check "config values are never executed" [ ! -e "$T/pwned" ]
check "secrets pushed to /root/.vibe/.env" grep -q 'MISTRAL_API_KEY=test-not-real' "$T/ct/1051/root/.vibe/.env"
check "  ...mode 600 in CT" [ "$(stat -c %a "$T/ct/1051/root/.vibe/.env")" = 600 ]
check "  ...host file tightened to 600" [ "$(stat -c %a "$T/state/mistral/secrets.env")" = 600 ]
check "AGENT_MCP=on from config -> enable_mcp = true" grep -q '^enable_mcp = true$' "$T/ct/1051/root/.vibe/config.toml"
: > "$T/calls.log"
out="$(run CORES=6 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "command-line env beats config files (cores 6)" grep -q -- '--cores 6 ' "$T/calls.log"
check "rebuild keeps the same MAC" grep -q "hwaddr=$(cat "$T/state/mistral/mac")" "$T/conf/1051.conf"
chmod 666 "$T/state/config.env"
out="$(run "$S" status mistral 2>&1)"; check "group/world-writable config refused" grep -q 'refusing .*config.env: group/other-writable' <<<"$out"
chmod 600 "$T/state/config.env"; printf 'AGENT=claude\n' >> "$T/state/config.env"
out="$(run "$S" status mistral 2>&1)"; check "AGENT cannot be set from config" grep -q 'AGENT cannot be set' <<<"$out"
printf 'not a valid line\n' > "$T/state/config.env"
out="$(run "$S" status mistral 2>&1)"; check "malformed config line refused" grep -q 'bad line in' <<<"$out"
printf 'X=1\n' > "$T/state/config.env"; chown 65534 "$T/state/config.env"
out="$(run "$S" status mistral 2>&1)"; check "non-root-owned config refused" grep -q 'not owned by root' <<<"$out"
# #98: a comment or a stray space after a value is not part of it. Both
# scripts that read config.env have the function, and it must be the same.
fresh
printf 'CORES=3   # three\nRAM_MB="6144" # six GB\nEGRESS_ALLOW= 192.168.3.50/32 \n' > "$T/state/config.env"
run "$S" up mistral >/dev/null 2>&1
check_sh "a comment or spaces after a config.env value are ignored (#98)" 'grep -q -- "--cores 3 --memory 6144 " "$T/calls.log" && grep -q "^OUT ACCEPT -dest 192.168.3.50/32 " "$T/fw/1051.fw"'
line_value_fn() { sed -n '/^config_line_value() {/,/^}/p' "$1"; }
line_value() { ( eval "$(line_value_fn "$SRC")"; config_line_value "$1"; printf '%s' "$REPLY" ); }
while IFS='|' read -r raw want; do
  check_sh "  ...KEY=$raw is <$want>" '[ "$(line_value "$raw")" = "$want" ]'
done <<'EOF'
on|on
 on  |on
on # why|on
on#why|on#why
 # nothing|
"a b"  # why|a b
'x # y'|x # y
"a"b"|a"b
10.0.0.1, 10.0.0.2|10.0.0.1, 10.0.0.2
$(id)|$(id)
EOF
check_sh "  ...and the desktop dispatcher reads them with the same function" '[ -n "$(line_value_fn "$SRC")" ] && [ "$(line_value_fn "$SRC")" = "$(line_value_fn "$HERE/../../ai-sandbox-remote.sh")" ]'

echo "== ownership guard"
fresh
mkdir -p "$T/conf"; printf 'hostname: wordpress\ntags: web\n' > "$T/conf/1051.conf"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check "foreign CT at 1051 -> up refuses" [ $rc -ne 0 ]
check "  ...with the guard message" grep -q 'refusing to touch CT 1051' <<<"$out"
check "  ...and it still exists" grep -q wordpress "$T/conf/1051.conf"
out="$(run "$S" hook 1051 pre-start 2>&1)"; rc=$?
check_sh "hook ignores a CT that is not ai-sandbox-*" '[ $rc -eq 0 ] && grep -q wordpress "$T/conf/1051.conf"'

echo "== work guard: a pass counts only for the operation that made it"
fresh
WORK='  /root/proj: 0 modified, 0 new, 2 unpushed'
STAMP="$T/lock/ai-sandbox.mistral.workguard-ok"
prestop() { env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" MOCK_WORK="$WORK" bash -c "$(hookvars) $S hook 1051 pre-stop" 2>&1; }
run "$S" up mistral >/dev/null 2>&1   # its guard passes on the (absent) old CT
check "up leaves no guard stamp behind" [ ! -e "$STAMP" ]
out="$(run MOCK_WORK="$WORK" "$S" down mistral 2>&1)"; rc=$?
check_sh "down right after up still scans the new sandbox and refuses" '[ $rc -ne 0 ] && grep -q "work guard (down): the sandbox holds work" <<<"$out" && grep -q "/root/proj: 0 modified, 0 new, 2 unpushed" <<<"$out"'
check "  ...leaving it running, not parked" [ -e "$T/run/1051" ]
start_of() {   # $1 = PID; its start time, as the script records it in the stamp
  local s; local -a f
  s="$(cat "/proc/$1/stat")"; s="${s##*) }"; read -r -a f <<<"$s"; echo "${f[19]}"
}
sleep 30 & gone=$!; gone_start="$(start_of "$gone")"; kill "$gone"; wait "$gone" 2>/dev/null
printf '%s %s\n' "$gone" "$gone_start" > "$STAMP"
out="$(run MOCK_WORK="$WORK" "$S" down mistral 2>&1)"; rc=$?
check_sh "a fresh stamp from an operation that has ended counts for nothing" '[ $rc -ne 0 ] && grep -q "work guard (down)" <<<"$out"'
sleep 30 & live=$!
printf '%s %s\n' "$live" "$(start_of "$live")" > "$STAMP"
touch -d '20 minutes ago' "$STAMP"
out="$(prestop)"; rc=$?
check "pre-stop lets the stop of the operation that passed the guard through, however long its rescue backup took" [ $rc -eq 0 ]
printf '%s 1\n' "$live" > "$STAMP"
out="$(prestop)"; rc=$?
check "  ...but not when that PID now belongs to another process (another start time)" [ $rc -ne 0 ]
printf '%s\n' "$live" > "$STAMP"
out="$(prestop)"; rc=$?
check "  ...nor for a stamp without a start time (an older script's)" [ $rc -ne 0 ]
printf '%s %s\n' "$live" "$(start_of "$live")" > "$STAMP"
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
out="$(prestop)"; rc=$?
check_sh "  ...and refuses once that operation has ended" '[ $rc -ne 0 ] && grep -q "refusing to stop CT 1051 with unextracted work" <<<"$out"'
out="$(run MOCK_WORK="$WORK" FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check_sh "FORCE=1 still proceeds past the findings" '[ $rc -eq 0 ] && grep -q "FORCE=1 - rescue-archiving, then proceeding" <<<"$out"'
check "  ...and leaves no stamp for the next operation" [ ! -e "$STAMP" ]

echo "== work guard: tool caches are never work"
fresh
run "$S" up mistral >/dev/null 2>&1
mkrepo() {   # $1 = dir; a repo with one commit that no remote has
  git -c init.defaultBranch=main init -q "$1" >/dev/null 2>&1 &&
    git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m x >/dev/null 2>&1
}
for r in proj .codex/.tmp/plugins .cache/pre-commit/repo1 app/node_modules/dep; do mkrepo "$T/ct/1051/root/$r"; done
out="$(run MOCK_GITSCAN=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "the real git scan reports a local-only repo of yours" '[ $rc -ne 0 ] && grep -q "/root/proj: 0 modified, 0 new, 1 unpushed" <<<"$out"'
check_sh "  ...but no repo under .tmp (the Codex plugin cache), .cache or node_modules" '! grep -qE "codex|pre-commit|node_modules" <<<"$out"'
rm -rf "$T/ct/1051/root/proj"
out="$(run MOCK_GITSCAN=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "  ...so a sandbox holding only caches is parked without asking" '[ $rc -eq 0 ] && ! grep -q "work guard" <<<"$out"'

echo "== work guard: repos another user owns are scanned too (#50)"
fresh
run "$S" up mistral >/dev/null 2>&1
mkrepo "$T/ct/1051/home/dev/proj"; echo wip > "$T/ct/1051/home/dev/proj/notes.txt"
# GIT_TEST_ASSUME_DIFFERENT_OWNER: Git takes every repo for another
# user's, as the scan (root) finds a repo under /home/<user>
out="$(run MOCK_GITSCAN=1 GIT_TEST_ASSUME_DIFFERENT_OWNER=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "a repo root does not own is still scanned (safe.directory)" '[ $rc -ne 0 ] && grep -q "/home/dev/proj: 0 modified, 1 new, 1 unpushed" <<<"$out"'
rm -rf "$T/ct/1051/home/dev/proj"; mkdir -p "$T/ct/1051/home/dev/broken/.git"
out="$(run MOCK_GITSCAN=1 GIT_CEILING_DIRECTORIES="$T" "$S" down mistral 2>&1)"; rc=$?
check_sh "a repo git cannot read is a finding, not a pass" '[ $rc -ne 0 ] && grep -q "/home/dev/broken: git cannot read it, so it was not checked" <<<"$out"'

echo "== work guard: git never runs as root in a home directory that is not root's (#96)"
fresh
run "$S" up mistral >/dev/null 2>&1
AG="$T/ct/1051/home/agent"; RO="$T/ct/1051/root"
mkrepo "$AG/proj"; mkrepo "$RO/mine"
# a clean filter is a command git runs to compare a file whose size has not
# changed: here it records who runs it, where anyone may write
mkdir "$T/seen"; chmod 777 "$T/seen"; chmod 711 "$T"
printf 'a.txt filter=spy\n' > "$AG/proj/.gitattributes"; echo one > "$AG/proj/a.txt"
git -C "$AG/proj" add . 2>/dev/null
git -C "$AG/proj" -c user.name=t -c user.email=t@example.invalid commit -q -m files
git -C "$AG/proj" config filter.spy.clean "id -u > '$T/seen/uid'; cat"
echo two > "$AG/proj/a.txt"
chown -R 1234:1234 "$AG" 2>/dev/null   # as root (CI): a real user to drop to
# shellcheck disable=SC2034  # used inside check_sh strings
uid="$(stat -c %u "$AG")"
: > "$T/calls.log"
out="$(run MOCK_GITSCAN=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "a repo's own clean filter runs as the owner of that home directory, not as root" '[ $rc -ne 0 ] && [ "$uid" != 0 ] && [ "$(cat "$T/seen/uid")" = "$uid" ] && grep -q "^setpriv --reuid=$uid .*--no-new-privs" "$T/calls.log"'
check_sh "  ...whose work is still found, and root's own too" 'grep -q "/home/agent/proj: 1 modified, 0 new, 2 unpushed" <<<"$out" && grep -q "/root/mine: 0 modified, 0 new, 1 unpushed" <<<"$out"'
rm -rf "$AG"; : > "$T/calls.log"
run MOCK_GITSCAN=1 "$S" down mistral >/dev/null 2>&1
check "  ...but nothing under /root needs another user" calls_lack '^setpriv '
rm -rf "$RO/mine"; mkrepo "$RO/damaged"
git -C "$RO/damaged" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m y
o="$(git -C "$RO/damaged" rev-parse HEAD~1)"; rm -f "$RO/damaged/.git/objects/${o:0:2}/${o:2}"
out="$(run MOCK_GITSCAN=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "commits git cannot count are a finding, not none" '[ $rc -ne 0 ] && grep -q "/root/damaged: git cannot count its commits, so it was not checked" <<<"$out"'
rm -rf "$RO/damaged"; git -c init.defaultBranch=main init -q "$RO/empty"
out="$(run MOCK_GITSCAN=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "  ...and a repo without a commit yet has none" '[ $rc -eq 0 ] && ! grep -q "work guard" <<<"$out"'
run "$S" up mistral >/dev/null 2>&1
out="$(run MOCK_WORK=$'  /root/caf\xc3\xa9 \xc2\x9b31m: 1 modified, 0 new, 0 unpushed' "$S" down mistral 2>&1)"; rc=$?
check_sh "no byte above ASCII from the sandbox reaches your terminal (UTF-8 can carry escape sequences)" '[ $rc -ne 0 ] && grep -q "/root/caf?? ??31m: 1 modified" <<<"$out" && ! LC_ALL=C grep -q "[^[:print:][:space:]]" <<<"$out"'
mkrepo "$RO/one"; mv "$RO/one" "$RO/one"$'\n'"two"
out="$(run MOCK_GITSCAN=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "a line break in a path does not split it in two" '[ $rc -ne 0 ] && grep -q "/root/one?two: 0 modified, 0 new, 1 unpushed" <<<"$out"'

echo "== rescue retention: only archives the rescue made are pruned"
fresh
WORK='  /root/proj: 0 modified, 0 new, 2 unpushed'
DUMP="$T/bk/dump"; LIST="$T/state/mistral/rescue-archives"
printf 'dir: local\n\tpath /var/lib/vz\n\tcontent vztmpl,iso\n\ndir: backup1\n\tpath %s/bk\n\tcontent backup\n' "$T" > "$T/storage.cfg"
mkdir -p "$DUMP"
mine="$DUMP/vzdump-lxc-1051-2026_01_01-00_00_00.tar.zst"   # your own, older backup of the same CT
echo mine > "$mine"; touch -d '2026-01-01 00:00' "$mine"
RB() { run STORAGE_CFG="$T/storage.cfg" MOCK_DUMPDIR="$DUMP" MOCK_WORK="$WORK" FORCE=1 "$@"; }
run "$S" up mistral >/dev/null 2>&1
for _ in 1 2 3; do out="$(RB RESCUE_KEEP=2 "$S" up mistral 2>&1)"; done
check_sh "three forced rebuilds archive three times and keep the newest two" '[ "$(ls "$DUMP"/vzdump-lxc-1051-2026_12_12-*.tar.zst | wc -l)" -eq 2 ] && [ ! -e "$DUMP/vzdump-lxc-1051-2026_12_12-10_00_01.tar.zst" ] && [ ! -e "$DUMP/vzdump-lxc-1051-2026_12_12-10_00_01.log" ]'
check_sh "  ...saying which one went" 'grep -q "rescue: pruned old rescue archive vzdump-lxc-1051-2026_12_12-10_00_01.tar.zst" <<<"$out"'
check "  ...and never touching your own, older backup of the CT" [ -f "$mine" ]
check "  ...the list holds the two kept archives" [ "$(wc -l < "$LIST")" -eq 2 ]
touch "$DUMP/vzdump-lxc-1051-2026_12_12-10_00_02.tar.zst.protected"
echo "$T/precious" >> "$LIST"; echo keep > "$T/precious"
out="$(RB RESCUE_KEEP=2 "$S" up mistral 2>&1)"
check "an archive you protected in the GUI is kept" [ -f "$DUMP/vzdump-lxc-1051-2026_12_12-10_00_02.tar.zst" ]
check "  ...and a list line that is no archive of this CT deletes nothing" [ -f "$T/precious" ]
check_sh "  ...both leave the list" '! grep -qE "10_00_02|precious" "$LIST"'
out="$(RB RESCUE_KEEP=0 "$S" up mistral 2>&1)"
check_sh "RESCUE_KEEP=0 still keeps the archive just made" '[ -f "$DUMP/vzdump-lxc-1051-2026_12_12-10_00_05.tar.zst" ] && [ ! -e "$DUMP/vzdump-lxc-1051-2026_12_12-10_00_04.tar.zst" ]'

echo "== GUI hook path + down + status/export"
fresh
run "$S" up mistral >/dev/null 2>&1
check "after up: no pristine-stub marker" [ ! -e "$T/state/mistral/pristine-stub" ]
out="$(run FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check "down exits 0" [ $rc -eq 0 ]
check "  ...clobbered via blkdiscard -f" grep -q '^blkdiscard -f /dev/' "$T/calls.log"
check "  ...with no clobber failure" bash -c "! grep -q 'blkdiscard failed' <<<\"\$1\"" _ "$out"
check_sh "  ...stub exists, stopped, hook attached" '[ -f "$T/conf/1051.conf" ] && [ ! -e "$T/run/1051" ] && grep -q hookscript "$T/conf/1051.conf"'
check "  ...pristine-stub marker written for CT 1051" [ "$(cat "$T/state/mistral/pristine-stub" 2>/dev/null)" = 1051 ]
out="$(run "$S" status mistral 2>&1)"
check "status reports a fresh stub" grep -q 'stopped: fresh stub, ready for GUI Start' <<<"$out"
# GUI Start: PVE holds the CT config lock for the whole task and runs
# pre-start env-less; then boots; then runs post-start (lock released).
gui_hook() {   # $1 = vmid, $2 = phase; env-less like PVE
  env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" MOCK_DEEPSEEK="${MOCK_DEEPSEEK:-}" bash -c "STATE_DIR=$T/state FW_DIR=$T/fw PVE_LXC_DIR=$T/conf HOOK_SNIPPET_DIR=$T/snip LOCK_DIR=$T/lock AUTO_UPDATE=off TEMPLATE=local:vztmpl/d.tar.zst $S hook $1 $2" 2>&1
}
mkdir -p "$T/locked"; touch "$T/locked/1051"; : > "$T/calls.log"
out="$(gui_hook 1051 pre-start)"; rc=$?
check "GUI pre-start under the PVE lock succeeds on a fresh stub" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -5
check "  ...without touching the CT (no destroy/create/set)" bash -c "! grep -qE '^pct (destroy|create|set) ' '$T/calls.log'"
check "  ...says it is starting the stub" grep -q 'fresh, never-booted stub' <<<"$out"
check "  ...and consumes the marker" [ ! -e "$T/state/mistral/pristine-stub" ]
# PVE boots it and runs post-start STILL holding the CT config lock
touch "$T/run/1051"; : > "$T/calls.log"
out="$(gui_hook 1051 post-start)"; rc=$?
check_sh "GUI post-start under the PVE lock provisions + reports" '[ $rc -eq 0 ] && grep -q "mistral sandbox ready via GUI" <<<"$out"'
[ $rc -eq 0 ] || echo "$out" | tail -5
check_sh "  ...provision script, credentials-free policy file in place" '[ -f "$T/ct/1051/root/provision-base.sh" ] && [ -f "$T/ct/1051/root/.vibe/config.toml" ]'
check "  ...without pct push (it needs the lock)" bash -c "! grep -q '^pct push ' '$T/calls.log'"
check "  ...provisioning runs in a clean env with HOME=/root (PVE hooks have none)" grep -qE '^lxc-attach -n 1051 --clear-env -- env -i HOME=/root .*PATH=/root/.local/bin:[^ ]* bash /root/provision-base.sh$' "$T/calls.log"
check "  ...hook output is ASCII-only (PVE task log mangles UTF-8)" bash -c "! LC_ALL=C grep -q '[^ -~]' <<<\"\$1\"" _ "$out"
rm -f "$T/locked/1051"
# a used (booted) CT must not be started again from the GUI
rm -f "$T/run/1051"; touch "$T/locked/1051"; : > "$T/calls.log"
out="$(gui_hook 1051 pre-start)"; rc=$?
check "GUI pre-start refuses a CT that has booted" [ $rc -ne 0 ]
check "  ...pointing at 'up mistral'" grep -q 'is not a fresh stub.*up mistral' <<<"$out"
check "  ...without touching the CT" bash -c "! grep -qE '^pct (destroy|create|set) ' '$T/calls.log'"
rm -f "$T/locked/1051"
out="$(run "$S" status mistral 2>&1)"
check "status flags the used stopped CT" grep -q 'NOT a fresh stub' <<<"$out"
# firewall settings changed between park and Start -> refuse, don't boot
run FORCE=1 RESCUE=0 "$S" down mistral >/dev/null 2>&1
touch "$T/locked/1051"
out="$(gui_hook_fw_off() { env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" bash -c "FIREWALL=off STATE_DIR=$T/state FW_DIR=$T/fw PVE_LXC_DIR=$T/conf HOOK_SNIPPET_DIR=$T/snip LOCK_DIR=$T/lock AUTO_UPDATE=off $S hook 1051 pre-start" 2>&1; }; gui_hook_fw_off)"; rc=$?
check_sh "GUI pre-start refuses when firewall settings changed since park" '[ $rc -ne 0 ] && grep -q "firewall settings changed" <<<"$out"'
check "  ...and keeps the stub pristine for a later Start" [ -e "$T/state/mistral/pristine-stub" ]
cp "$T/conf/1051.conf" "$T/parked.conf"
printf 'PIDS_MAX=256\n' > "$T/state/config.env"
out="$(gui_hook 1051 pre-start)"; rc=$?
check_sh "GUI pre-start refuses when PIDS_MAX changed since park (#98)" '[ $rc -ne 0 ] && grep -q "parked with PIDS_MAX=512, and config.env now says PIDS_MAX=256" <<<"$out" && [ -e "$T/state/mistral/pristine-stub" ]'
rm -f "$T/state/config.env"
grep -v '^lxc\.' "$T/parked.conf" > "$T/conf/1051.conf"
out="$(gui_hook 1051 pre-start)"; rc=$?
check_sh "  ...and a stub that an older script parked without a limit" '[ $rc -ne 0 ] && grep -q "parked with PIDS_MAX=off, and config.env now says PIDS_MAX=512" <<<"$out"'
# a sandbox from before tagging: pct set would wait for the lock Proxmox holds
grep -v '^tags:' "$T/parked.conf" > "$T/conf/1051.conf"; : > "$T/calls.log"
out="$(gui_hook 1051 pre-start)"; rc=$?
check_sh "GUI pre-start takes an untagged legacy stub as it is, without pct set (#98)" '[ $rc -eq 0 ] && grep -q "untagged legacy sandbox found - the next" <<<"$out" && calls_lack "^pct set "'
touch "$T/run/1051"
out="$(gui_hook 1051 post-start)"; rc=$?
check_sh "  ...and so does post-start" '[ $rc -eq 0 ] && grep -q "mistral sandbox ready via GUI" <<<"$out" && calls_lack "^pct set "'
rm -f "$T/locked/1051"
run "$S" shell mistral >/dev/null 2>&1
check "  ...the next command on the host adds the tag" grep -qx 'tags: ai-sandbox' "$T/conf/1051.conf"
run FORCE=1 RESCUE=0 "$S" down mistral >/dev/null 2>&1
out="$(gui_hook 1051 pre-start)"; rc=$?
check "  ...then starts fine with the original settings" [ $rc -eq 0 ]
touch "$T/run/1051"; run "$S" hook 1051 post-start >/dev/null 2>&1
out="$(run "$S" status 2>&1)"
check "status (all) shows mistral running" grep -qE '^mistral +1051 +running +192\.168\.3\.77' <<<"$out"
out="$(run "$S" export mistral 2>&1)"; rc=$?
check "export exits 0" [ $rc -eq 0 ]
check "  ...ssh-config Host ai-sandbox-mistral" grep -q '^Host ai-sandbox-mistral$' "$T/export/ssh-config"
check "  ...IdentityFile ~/.ssh/ai-sandbox" grep -q 'IdentityFile ~/.ssh/ai-sandbox$' "$T/export/ssh-config"
check "  ...tarball named per agent" [ -f "$T/export/ai-sandbox-mistral-desktop.tar.gz" ]
check "  ...prints the VS Code extension hint" grep -q 'mistralai.mistral-vibe-code' <<<"$out"

echo "== GUI Stop: park deferred until Proxmox releases the CT (#17)"
U=ai-sandbox-park-mistral-1051
gui_stop_hook 1051
check "post-stop under the PVE lock exits 0" [ $STOP_RC -eq 0 ]
[ $STOP_RC -eq 0 ] || echo "$STOP_OUT" | tail -5
check "  ...without pct stop/destroy/create/set/push (they need the lock)" calls_lack '^pct (stop|destroy|create|set|push) '
check "  ...schedules a per-instance park unit via systemd-run" grep -q "^systemd-run --unit $U .* park-deferred mistral 1051\$" "$T/calls.log"
check "  ...and says so in the task log" grep -q 'parking the mistral sandbox (CT 1051) once Proxmox releases it' <<<"$STOP_OUT"
check "  ...nothing parked yet" [ ! -e "$T/state/mistral/pristine-stub" ]
mkdir -p "$T/park-active"; touch "$T/park-active/$U" "$T/locked/1051"
out="$(gui_hook 1051 pre-start)"; rc=$?
check_sh "Start (or Restart's Start half) while the park job runs is refused" '[ $rc -ne 0 ] && grep -q "still being parked.*journalctl -u $U" <<<"$out"'
echo activating > "$T/park-active/$U"
out="$(gui_hook 1051 pre-start)"; rc=$?
check_sh "  ...also while the unit is still activating (Restart's quick pre-start)" '[ $rc -ne 0 ] && grep -q "still being parked" <<<"$out"'
: > "$T/park-active/$U"
rm -f "$T/locked/1051"
out="$(run "$S" status mistral 2>&1)"
check "status says parking is in progress" grep -q 'being parked after GUI Stop' <<<"$out"
( exec 9>"$T/lock/ai-sandbox.mistral.lock"; flock -n 9; sleep 3 ) &
holder=$!; sleep 0.5
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "up while the park job holds the lock refuses, naming the unit" '[ $rc -ne 0 ] && grep -q "still being parked after a GUI Stop (unit $U)" <<<"$out"'
wait "$holder"
rm -f "$T/park-active/$U"
# the job waits while PVE still has the CT's unit up
touch "$T/unit-active/1051"; ( sleep 3; rm -f "$T/unit-active/1051" ) &
: > "$T/calls.log"; start=$(date +%s)
out="$(run_deferred $U)"; rc=$?
check "park job (env-less, like a unit) exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -5
check "  ...waited for pve-container@1051 to go inactive" [ $(( $(date +%s) - start )) -ge 2 ]
check "  ...clobbered via blkdiscard -f" grep -q '^blkdiscard -f /dev/' "$T/calls.log"
check_sh "  ...parked a fresh stub, marked pristine" '[ "$(cat "$T/state/mistral/pristine-stub" 2>/dev/null)" = 1051 ] && [ ! -e "$T/run/1051" ] && [ -f "$T/conf/1051.conf" ]'
check "  ...says it is ready for GUI Start" grep -q 'parked as a fresh stub - ready for GUI Start' <<<"$out"
touch "$T/locked/1051"
out="$(gui_hook 1051 pre-start)"; rc=$?
check_sh "GUI Start then boots the stub" '[ $rc -eq 0 ] && grep -q "fresh, never-booted stub" <<<"$out"'
rm -f "$T/locked/1051"
# Stop, then the CT is started again before the job runs: leave it alone
touch "$T/run/1051"; gui_stop_hook 1051; touch "$T/run/1051"; : > "$T/calls.log"
out="$(run_deferred $U)"
check_sh "park job leaves a CT that was started meanwhile alone" 'grep -q "started again meanwhile - not parking" <<<"$out" && calls_lack "^pct (stop|destroy|create) "'
rm -f "$T/run/1051"
run_deferred $U >/dev/null   # parks the used CT
: > "$T/calls.log"; out="$(run_deferred $U)"
check_sh "park job is a no-op on an already fresh stub" 'grep -q "already a fresh stub" <<<"$out" && calls_lack "^pct (stop|destroy|create) "'
out="$(run "$S" park-deferred mistral '1051;x' 2>&1)"; rc=$?
check_sh "park-deferred rejects a non-numeric vmid" '[ $rc -ne 0 ] && grep -q "usage: .* park-deferred <agent> <vmid>" <<<"$out"'

echo "== parallel instances (second, fake agent)"
fresh; add_fake_profile
run "$S" up mistral >/dev/null 2>&1
# Ancestor holding mistral's lock with lifecycle op metadata -> hook passes through
out="$(bash -c '
  lock="$1"; shift
  exec 9<>"$lock"
  flock -n 9 || exit 99
  s="$(cat "/proc/$$/stat")"; s="${s##*) }"; read -r -a sf <<<"$s"
  printf "%s %s up\n" "$$" "${sf[19]}" > "$lock"
  rc=0; "$@" || rc=$?
  exit "$rc"
' _ "$T/lock/ai-sandbox.mistral.lock" env PATH="$HERE/bin:$PATH" HOME="$T/home" STATE_DIR="$T/state" FW_DIR="$T/fw" PVE_LXC_DIR="$T/conf" SYSTEMD_UNIT_DIR="$T/units" HOOK_SNIPPET_DIR="$T/snip" LOCK_DIR="$T/lock" AUTO_UPDATE=off TEMPLATE=local:vztmpl/debian-12.tar.zst EXPORT_DIR="$T/export" "$S" hook 1051 post-stop 2>&1)"; rc=$?
check_sh "mistral hook passes through when invoked under its own ancestor lock (#81)" '[ $rc -eq 0 ] && grep -q "mistral operation in progress - post-stop hook passthrough" <<<"$out"'
# Unrelated holder (e.g. concurrent export or another process) -> pre-start MUST fail closed
( exec 9<>"$T/lock/ai-sandbox.mistral.lock"; flock -n 9; printf '999999 1 export\n' > "$T/lock/ai-sandbox.mistral.lock"; sleep 5 ) &
holder=$!; sleep 0.5
out="$(run "$S" hook 1051 pre-start 2>&1)"; rc=$?
check_sh "mistral pre-start fails closed when an unrelated process holds its lock (#81)" '[ $rc -ne 0 ] && grep -q "holds the mistral lock" <<<"$out"'
out="$(run "$S" up fake 2>&1)"; rc=$?
check "fake agent builds while mistral is locked" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -5
check "  ...own CTID/hostname" grep -q '^hostname: ai-sandbox-fake$' "$T/conf/1059.conf"
check "  ...own MAC, different from mistral's" [ "$(cat "$T/state/fake/mac")" != "$(cat "$T/state/mistral/mac")" ]
check "  ...shared keypair reused (one key)" [ "$(ls "$T/state/ssh" | wc -l)" = 2 ]
check "  ...fake policy rendered" grep -q '^mcp=false$' "$T/ct/1059/etc/fake/policy"
rm -f "$T/run/1059"
out="$(run "$S" hook 1059 post-stop 2>&1)"
check_sh "fake post-stop schedules its own park unit while mistral is locked" 'grep -q "parking the fake sandbox (CT 1059)" <<<"$out" && [ -f "$T/deferred/ai-sandbox-park-fake-1059.cmd" ]'
out="$(run_deferred ai-sandbox-park-fake-1059)"
check "  ...and the fake park job parks while mistral is locked" grep -q 'fake sandbox (CT 1059) clobbered and parked' <<<"$out"
wait "$holder"
out="$(run "$S" status 2>&1)"
check_sh "status (all) lists both" 'grep -q "^mistral " <<<"$out" && grep -q "^fake " <<<"$out"'

echo "== tidy-up: ssh, usage, self-update in a git checkout, hook output, apt"
fresh
out="$(run "$S" ssh mistral 2>&1)"
check "ssh refuses when the sandbox is not running" grep -q 'mistral sandbox not running' <<<"$out"
run "$S" up mistral >/dev/null 2>&1
HK='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockHostKeyForTestsOnly000000000000000'
KH="$T/lock/ai-sandbox.mistral.known_hosts"
PIN="-o HostKeyAlias=ai-sandbox-mistral -o UserKnownHostsFile=$KH -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes"
: > "$T/calls.log"
out="$(run "$S" ssh mistral 2>&1)"; rc=$?
check_sh "ssh refuses a sandbox whose host key it cannot read, instead of trusting the first one it meets (#96)" '[ $rc -ne 0 ] && grep -q "could not read the mistral sandbox.s SSH host key" <<<"$out" && calls_lack "^ssh "'
check "up prints the ssh shortcut" bash -c "grep -q 'or on this host: .* ssh mistral' <<<\"\$(cat)\"" < <(run "$S" up mistral 2>&1)
mkdir -p "$T/ct/1051/etc/ssh"; echo "$HK root@ai-sandbox-mistral" > "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub"
: > "$T/calls.log"
run "$S" ssh mistral uname -a >/dev/null 2>&1
check "ssh <agent> uses the managed key, accepts only the pinned host key, and passes the command" grep -qxF -- "ssh -i $T/state/ssh/ai-sandbox -o IdentitiesOnly=yes $PIN -- root@192.168.3.77 uname -a" "$T/calls.log"
check_sh "  ...the one read from the container, in a file of its own (#96)" '[ "$(cat "$KH")" = "ai-sandbox-mistral $HK" ] && [ -z "$(ls -A "$T/lock" | grep "^\.known_hosts")" ]'
echo "${HK/Mock/Next} root@ai-sandbox-mistral" > "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub"   # a rebuild mints a new one
: > "$T/calls.log"
run AGENT=mistral "$S" ssh >/dev/null 2>&1
check "ssh takes the agent from AGENT= too" grep -qxF -- "ssh -i $T/state/ssh/ai-sandbox -o IdentitiesOnly=yes $PIN -- root@192.168.3.77" "$T/calls.log"
check "  ...and reads the host key afresh each time" grep -qxF "ai-sandbox-mistral ${HK/Mock/Next}" "$KH"
out="$(run "$S" 2>&1)"
check "usage starts with the description, no shebang or rule lines" bash -c "head -n1 <<<\"\$1\" | grep -q '^ai-sandbox.sh ' && ! grep -qE '^#!|====' <<<\"\$1\"" _ "$out"
check "usage lists ssh" grep -q '^  ssh     <agent>' <<<"$out"
check "provision script disables dpkg progress lines" grep -q 'Dpkg::Use-Pty=0' "$T/ct/1051/root/provision-base.sh"
rm -f "$T/fw/cluster.fw"
out="$(run FORCE=1 RESCUE=0 "$S" hook 1051 post-start 2>/dev/null)"
check "hook sends warnings to stdout, in order (PVE task log)" grep -q 'Datacenter firewall is disabled' <<<"$out"
printf '[OPTIONS]\nenable: 1\n' > "$T/fw/cluster.fw"
# outside a checkout the self-check tries the network; inside one it must not
out="$(run AUTO_UPDATE=on RAW_URL=http://127.0.0.1:9/none FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "self-check outside a checkout tries RAW_URL" grep -q 'self-check: could not fetch' <<<"$out"
mkdir "$T/.git"
out="$(run AUTO_UPDATE=on RAW_URL=http://127.0.0.1:9/none FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "self-check inside a git checkout is skipped" grep -q "self-check: skipped - running from the git checkout at $T" <<<"$out"
check "  ...without touching the network" bash -c "! grep -q 'could not fetch' <<<\"\$1\"" _ "$out"
out="$(run "$S" update 2>&1)"; rc=$?
check_sh "update refuses in a git checkout, pointing at git pull" '[ $rc -ne 0 ] && grep -q "git -C .* pull" <<<"$out"'
rm -rf "$T/.git"
# RAW_URL served via mock HTTPS (tests/mock/bin/curl also verifies --proto =https --tlsv1.2)
MOCK_RAW_URL="https://mock.ai-sandbox.test/main-copy.sh"
printf '#!/usr/bin/env bash\necho "NEW COPY RAN: $*"\n' > "$T/main-copy.sh"
before="$(sha256sum "$S" | cut -d' ' -f1)"
out="$(run env -u AUTO_UPDATE RAW_URL="$MOCK_RAW_URL" FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "by default the self-check reports that main differs" '[ $rc -eq 0 ] && grep -q "self-check: this copy differs from main" <<<"$out" && ! grep -q "NEW COPY RAN" <<<"$out"'
check "  ...and installs nothing" [ "$(sha256sum "$S" | cut -d' ' -f1)" = "$before" ]
out="$(env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" bash -c "$(hookvars) AUTO_UPDATE=on RAW_URL=$MOCK_RAW_URL $S hook 1051 pre-start" 2>&1)"
check_sh "GUI pre-start never fetches, even with AUTO_UPDATE=on" '! grep -qE "self-check|self-update|NEW COPY RAN" <<<"$out"'
check "  ...and installs nothing" [ "$(sha256sum "$S" | cut -d' ' -f1)" = "$before" ]
out="$(run AUTO_UPDATE=on RAW_URL="$MOCK_RAW_URL" FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "AUTO_UPDATE=on installs main and re-runs the command on it" '[ $rc -eq 0 ] && grep -q "NEW COPY RAN: up mistral" <<<"$out" && cmp -s "$S" "$T/main-copy.sh" && [ -f "$S.bak" ]'
cp "$S.bak" "$S"
out="$(run AUTO_UPDATE=yes FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "an unknown AUTO_UPDATE value warns and checks nothing" '[ $rc -eq 0 ] && grep -q "AUTO_UPDATE=.yes. is not check, on or off" <<<"$out" && ! grep -q "self-check:" <<<"$out"'

echo "== config.env sets the script-wide settings too (#48)"
fresh
printf '#!/usr/bin/env bash\necho "NEW COPY RAN: $*"\n' > "$T/main-copy.sh"
URL="https://mock.ai-sandbox.test/main-copy.sh"
printf 'AUTO_UPDATE=off\nRAW_URL=%s\n' "$URL" > "$T/state/config.env"; chmod 600 "$T/state/config.env"
out="$(run env -u AUTO_UPDATE "$S" up mistral 2>&1)"; rc=$?
check_sh "AUTO_UPDATE=off in config.env: up checks nothing" '[ $rc -eq 0 ] && ! grep -q "self-check:" <<<"$out"'
printf 'RAW_URL=%s\n' "$URL" > "$T/state/config.env"
out="$(run env -u AUTO_UPDATE FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "RAW_URL in config.env is where the self-check looks" '[ $rc -eq 0 ] && grep -qF "self-check: this copy differs from main ($URL)" <<<"$out"'
printf 'AUTO_UPDATE=on\nRAW_URL=%s\n' "$URL" > "$T/state/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?   # run() passes AUTO_UPDATE=off
check_sh "  ...but the environment still beats config.env" '[ $rc -eq 0 ] && ! grep -qE "self-check:|NEW COPY RAN" <<<"$out"'
printf 'RAW_URL=%s\n' "$URL" > "$T/state/config.env"
out="$(run "$S" update 2>&1)"; rc=$?
check_sh "update fetches from RAW_URL in config.env" '[ $rc -eq 0 ] && grep -q "^updated .* from main" <<<"$out" && cmp -s "$S" "$T/main-copy.sh"'
[ -f "$S.bak" ] && cp "$S.bak" "$S"
printf 'not a valid line\n' > "$T/state/config.env"
out="$(run "$S" status 2>&1)"; rc=$?
check_sh "status without an agent reads config.env too" '[ $rc -ne 0 ] && grep -q "bad line in" <<<"$out"'
fresh
printf 'SANDBOX_TAG=lab-sandbox\n' > "$T/state/config.env"; chmod 600 "$T/state/config.env"
mkdir -p "$T/state/claude"; printf 'SANDBOX_TAG=lab-claude\n' > "$T/state/claude/config.env"; chmod 600 "$T/state/claude/config.env"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "SANDBOX_TAG in config.env tags the sandbox" '[ $rc -eq 0 ] && grep -qx "tags: lab-sandbox" "$T/conf/1051.conf"'
out="$(run FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check_sh "  ...and the guard holds it to that tag (down works)" '[ $rc -eq 0 ] && ! grep -q "refusing to touch" <<<"$out"'
out="$(run "$S" up claude 2>&1)"; rc=$?
check_sh "  ...and an agent's config.env beats the global one" '[ $rc -eq 0 ] && grep -qx "tags: lab-claude" "$T/conf/1052.conf"'

echo "== sshinfo: IP, host key and sandbox public key for the desktop scripts"
fresh
HK='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockHostKeyForTestsOnly000000000000000'
out="$(run "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "sshinfo refuses when the sandbox is not running" '[ $rc -ne 0 ] && grep -q "mistral sandbox not running" <<<"$out"'
run "$S" up mistral >/dev/null 2>&1
out="$(run "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "sshinfo refuses without a readable ed25519 host key" '[ $rc -ne 0 ] && grep -q "could not read the mistral sandbox.s SSH host key" <<<"$out"'
mkdir -p "$T/ct/1051/etc/ssh"
echo "$HK root@ai-sandbox-mistral" > "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub"
out="$(run "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "sshinfo prints the IP, the host key read from the CT (no comment) and the sandbox public key" '[ $rc -eq 0 ] && grep -qx "ip=192.168.3.77" <<<"$out" && grep -qx "hostkey=$HK" <<<"$out" && grep -qx "userkey=$(cut -d" " -f1,2 "$T/state/ssh/ai-sandbox.pub")" <<<"$out"'
echo "ssh-ed25519 AAAA;touch /tmp/x root@x" > "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub"
out="$(run "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "sshinfo refuses a malformed host key" '[ $rc -ne 0 ] && ! grep -q "^hostkey=" <<<"$out"'
echo "$HK" > "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub"
ssh-keygen -q -t ed25519 -N "" -C mine -f "$T/mykey" >/dev/null
out="$(run SSH_PUBKEY="$T/mykey.pub" "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "with SSH_PUBKEY (no managed key) sshinfo leaves userkey out" '[ $rc -eq 0 ] && grep -qx "hostkey=$HK" <<<"$out" && ! grep -q "^userkey=" <<<"$out"'

echo "== the sandbox's address: checked on the host, never asked of the sandbox (#96)"
fresh
run "$S" up mistral >/dev/null 2>&1
mac="$(cat "$T/state/mistral/mac")"
: > "$T/calls.log"
out="$(run MOCK_IP= "$S" ip mistral 2>&1)"; rc=$?
check_sh "with no address from lxc-info there is none: the sandbox is not asked" '[ $rc -eq 0 ] && [ -z "$out" ] && calls_lack "^lxc-attach "'
for a in 127.0.0.1 0.0.0.0 169.254.7.7 224.0.0.251 255.255.255.255 ::1 :: fe80::1 ff02::1 ::ffff:127.0.0.1; do
  out="$(run MOCK_IP="$a" "$S" ip mistral 2>&1)"
  check_sh "$a is never a sandbox's address" '[ -z "$out" ]'
done
out="$(run MOCK_IP=$'169.254.7.7\n2001:db8::77' "$S" ip mistral 2>&1)"
check_sh "  ...the next one it reports is used" '[ "$out" = 2001:db8::77 ]'
echo "192.168.3.77 vmbr0 $mac REACHABLE" > "$T/neigh"
out="$(run "$S" ip mistral 2>&1)"
check_sh "an address the bridge knows by the sandbox's MAC is used" '[ "$out" = 192.168.3.77 ]'
echo "192.168.3.77 vmbr0 bc:24:11:00:00:01 REACHABLE" > "$T/neigh"; : > "$T/calls.log"
out="$(run "$S" ssh mistral 2>&1)"; rc=$?
check_sh "one it knows by another MAC is another machine's: ssh does not go there" '[ $rc -ne 0 ] && grep -q "on vmbr0 that address answers from bc:24:11:00:00:01, not from the sandbox ($mac)" <<<"$out" && calls_lack "^ssh "'
check "  ...after asking the network once more" grep -q '^ping .*192.168.3.77$' "$T/calls.log"
echo "192.168.3.77 vmbr0 $mac REACHABLE" > "$T/neigh.after"
out="$(run "$S" ip mistral 2>&1)"
check_sh "  ...which settles an old entry for an address that has moved to the sandbox" '[ "$out" = 192.168.3.77 ]'
rm -f "$T/neigh"; echo 192.168.3.77 > "$T/hostips"
out="$(run "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "the host's own address is never the sandbox's" '[ $rc -ne 0 ] && grep -q "192.168.3.77, which is this host.s own address" <<<"$out" && ! grep -q "^ip=" <<<"$out"'
mkdir -p "$T/fast"; printf '#!/bin/sh\n' > "$T/fast/sleep"; chmod +x "$T/fast/sleep"   # up waits 90 seconds
out="$(PATH="$T/fast:$PATH" run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "  ...and up, which waits for one, says why it got none, once" '[ $rc -ne 0 ] && [ "$(grep -c "this host.s own address" <<<"$out")" -eq 1 ] && grep -q "container started but no IP" <<<"$out"'

echo "== IPv6: EGRESS_DENY and the public-IPv6 warning"
fresh
V6="2a10:d585:7f66:2:56:1dff:fef2:f487 2a10:d585:7f66:0:56:1dff:fef2:f487"
out="$(run "$S" up mistral 2>&1)"
check "no IPv6 in the sandbox -> no IPv6 warning" bash -c "! grep -q 'public IPv6' <<<\"\$1\"" _ "$out"
out="$(run MOCK_IPV6="$V6" FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "public IPv6 + lan-block + no EGRESS_DENY -> warning" grep -q 'the mistral sandbox has public IPv6 address' <<<"$out"
check "  ...lists the addresses" grep -q '2a10:d585:7f66:0:56:1dff:fef2:f487/64' <<<"$out"
check "  ...and suggests the /48" grep -q 'EGRESS_DENY=2a10:d585:7f66::/48' <<<"$out"
out="$(run MOCK_IPV6="$V6" EGRESS_DENY=2a10:d585:7f66::/48 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "EGRESS_DENY set -> no warning" bash -c "! grep -q 'public IPv6' <<<\"\$1\"" _ "$out"
check "  ...and the .fw drops the site range" grep -q '^OUT DROP -dest 2a10:d585:7f66::/48 -log nolog # EGRESS_DENY' "$T/fw/1051.fw"
check "  ...before the private-range drops" bash -c "[ \$(grep -n 'EGRESS_DENY' '$T/fw/1051.fw' | cut -d: -f1) -lt \$(grep -n '10.0.0.0/8' '$T/fw/1051.fw' | cut -d: -f1) ]"
out="$(run EGRESS_DENY=2a10:d585:7f66::/48 EGRESS_ALLOW=2a10:d585:7f66:2::50/128 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "EGRESS_ALLOW still punches a hole first" bash -c "[ \$(grep -n 'EGRESS_ALLOW' '$T/fw/1051.fw' | cut -d: -f1) -lt \$(grep -n 'EGRESS_DENY' '$T/fw/1051.fw' | cut -d: -f1) ]"
out="$(run EGRESS_DENY='2a10::/48;DROP' "$S" up mistral 2>&1)"; rc=$?
check_sh "invalid EGRESS_DENY entry rejected (no .fw injection)" '[ $rc -ne 0 ] && grep -qF "invalid IP/CIDR '\''2a10::/48;DROP'\'' in EGRESS_DENY" <<<"$out"'
out="$(run MOCK_IPV6="$V6" EGRESS_POLICY=strict FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "strict policy (drops everything) -> no IPv6 warning" bash -c "! grep -q 'public IPv6' <<<\"\$1\"" _ "$out"

echo "== EGRESS_ALLOW: an entry can open one port instead of every port"
fresh
out="$(run EGRESS_ALLOW='192.168.3.50:8080, 10.0.0.0/8:53/udp,[2001:db8::5]:443,[2001:db8:1::/64]:5353/udp,192.168.3.60' FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check "entries with ports are accepted" [ $rc -eq 0 ]
check "  IPv4:PORT opens that TCP port only" grep -qx 'OUT ACCEPT -dest 192.168.3.50 -p tcp -dport 8080 -log nolog # EGRESS_ALLOW' "$T/fw/1051.fw"
check "  CIDR:PORT/udp opens that UDP port only" grep -qx 'OUT ACCEPT -dest 10.0.0.0/8 -p udp -dport 53 -log nolog # EGRESS_ALLOW' "$T/fw/1051.fw"
check "  [IPv6]:PORT opens that TCP port only" grep -qx 'OUT ACCEPT -dest 2001:db8::5 -p tcp -dport 443 -log nolog # EGRESS_ALLOW' "$T/fw/1051.fw"
check "  [IPv6/prefix]:PORT/udp opens that UDP port only" grep -qx 'OUT ACCEPT -dest 2001:db8:1::/64 -p udp -dport 5353 -log nolog # EGRESS_ALLOW' "$T/fw/1051.fw"
check "  an address alone still opens every port, and says so" grep -qx 'OUT ACCEPT -dest 192.168.3.60 -log nolog # EGRESS_ALLOW (every port)' "$T/fw/1051.fw"
check "  ...all before the LAN drops" bash -c "[ \$(grep -n 'EGRESS_ALLOW' '$T/fw/1051.fw' | tail -n 1 | cut -d: -f1) -lt \$(grep -n '10.0.0.0/8 -log nolog # block' '$T/fw/1051.fw' | cut -d: -f1) ]"
out="$(run EGRESS_ALLOW=2001:db8::5:443 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check "an unbracketed IPv6 entry is an address, never ADDRESS:PORT" grep -qx 'OUT ACCEPT -dest 2001:db8::5:443 -log nolog # EGRESS_ALLOW (every port)' "$T/fw/1051.fw"
for bad in '192.168.3.50:0' '192.168.3.50:65536' '192.168.3.50:80/icmp' '192.168.3.50:80;DROP' '[192.168.3.50]:80' '192.168.3.50:' '2001:db8::5]:443' '[2001:db8::5]:443/tcp -i eth0'; do
  out="$(run EGRESS_ALLOW="$bad" "$S" up mistral 2>&1)"; rc=$?
  check_sh "invalid EGRESS_ALLOW entry '$bad' refused (no .fw injection)" '[ $rc -ne 0 ] && grep -q "invalid entry .* in EGRESS_ALLOW" <<<"$out"'
done

echo "== EGRESS_DNS and LAN multicast (#49)"
fresh
out="$(run "$S" up mistral 2>&1)"; rc=$?
check "without EGRESS_DNS, DNS stays open to any address" grep -qx 'OUT ACCEPT -p udp -dport 53 -log nolog # DNS (UDP)' "$T/fw/1051.fw"
check "lan-block drops LAN multicast" grep -qx 'OUT DROP -dest 224.0.0.0/4 -log nolog # block LAN multicast (mDNS, SSDP, LLMNR)' "$T/fw/1051.fw"
check "  ...LAN broadcast" grep -q '^OUT DROP -dest 255.255.255.255 -log nolog # block LAN broadcast' "$T/fw/1051.fw"
check "  ...and IPv6 multicast blocked (with ndp: 1 in [OPTIONS])" bash -c "grep -q '^ndp: 1$' '$T/fw/1051.fw' && grep -q '^OUT DROP -dest ff00::/8 -log nolog # block IPv6 multicast' '$T/fw/1051.fw'"
check "  ...without unscoped manual UDP 68->67 bypass (relies on dhcp: 1)" bash -c "grep -q '^dhcp: 1$' '$T/fw/1051.fw' && ! grep -q -- '-sport 68 -dport 67' '$T/fw/1051.fw'"
check_sh "  ...and lan-block warns about port 53 when EGRESS_DNS is empty (#79)" '[ $rc -eq 0 ] && grep -q "EGRESS_POLICY=lan-block without EGRESS_DNS lets the mistral sandbox reach port 53" <<<"$out"'
out="$(run EGRESS_DNS='192.168.3.1, 2001:db8::53' MOCK_RESOLV='nameserver 192.168.3.1' FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check "EGRESS_DNS accepted" [ $rc -eq 0 ]
check "  port 53 (UDP) to each listed resolver" grep -qx 'OUT ACCEPT -dest 192.168.3.1 -p udp -dport 53 -log nolog # DNS (UDP), EGRESS_DNS' "$T/fw/1051.fw"
check "  ...and TCP" grep -qx 'OUT ACCEPT -dest 2001:db8::53 -p tcp -dport 53 -log nolog # DNS (TCP), EGRESS_DNS' "$T/fw/1051.fw"
check "  ...and no rule opens port 53 to every address" bash -c "! grep -qE '^OUT ACCEPT -p (udp|tcp) -dport 53 ' '$T/fw/1051.fw'"
check_sh "  ...and the sandbox's resolver is listed, so no warning" '! grep -q "EGRESS_DNS" <<<"$out"'
out="$(run EGRESS_DNS=192.168.3.1 MOCK_RESOLV='nameserver 192.168.3.53' FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "a resolver EGRESS_DNS does not list -> warning naming it" '[ $rc -eq 0 ] && grep -q "looks names up through 192.168.3.53, which EGRESS_DNS (192.168.3.1) does not list" <<<"$out"'
check_sh "  ...said again after sandbox ready" '[ "$(grep -c "looks names up through 192.168.3.53" <<<"$out")" -eq 2 ]'
out="$(run EGRESS_POLICY=strict FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "strict without EGRESS_DNS -> warning that port 53 is open to any address" '[ $rc -eq 0 ] && grep -q "EGRESS_POLICY=strict still lets the mistral sandbox reach port 53 (TCP and UDP) on ANY address" <<<"$out"'
check "  ...and strict needs no multicast drops (policy_out DROP)" bash -c "! grep -q '224.0.0.0/4' '$T/fw/1051.fw'"
out="$(run EGRESS_POLICY=strict EGRESS_DNS=192.168.3.53 MOCK_RESOLV='nameserver 192.168.3.53' FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "strict with EGRESS_DNS -> no port-53 warning" '[ $rc -eq 0 ] && ! grep -qE "port 53|EGRESS_DNS" <<<"$out"'
for bad in '192.168.3.1;DROP' '10.0.0.0/8' 'dns.google' '192.168.3.1:53'; do
  out="$(run EGRESS_DNS="$bad" "$S" up mistral 2>&1)"; rc=$?
  check_sh "invalid EGRESS_DNS entry '$bad' refused (no .fw injection)" '[ $rc -ne 0 ] && grep -q "invalid entry .* in EGRESS_DNS" <<<"$out"'
done

echo "== provisioned marker: failed provisioning is visible (#15)"
fresh
out="$(run "$S" up mistral 2>&1)"
check "after a good up: provisioned marker for CT 1051" [ "$(cat "$T/state/mistral/provisioned" 2>/dev/null)" = 1051 ]
check_sh "  ...and no failure line" '! grep -q "provisioning FAILED" <<<"$out"'
out="$(run "$S" status mistral 2>&1)"
check "status: running, provisioned" grep -q '^mistral: CT 1051 running, provisioned, ip: 192.168.3.77' <<<"$out"
out="$(run "$S" status 2>&1)"
check "status (all): PROVISIONED yes" grep -qE '^mistral +1051 +running +192\.168\.3\.77 +yes$' <<<"$out"
rm -f "$T/state/mistral/provisioned"
( exec 9>"$T/lock/ai-sandbox.mistral.lock"; flock -n 9; sleep 3 ) &
holder=$!; sleep 0.5
out="$(run "$S" status mistral 2>&1)"
check "no marker while the agent's lock is held: provisioning in progress" grep -q 'running, provisioning in progress' <<<"$out"
wait "$holder"
run "$S" up mistral >/dev/null 2>&1
run FORCE=1 RESCUE=0 "$S" down mistral >/dev/null 2>&1
check "down clears the marker" [ ! -e "$T/state/mistral/provisioned" ]
# GUI Start whose post-start provisioning fails: PVE still says TASK OK
mkdir -p "$T/locked"; touch "$T/locked/1051"
gui_hook 1051 pre-start >/dev/null
rm -f "$T/locked/1051"; touch "$T/run/1051"
out="$(env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" MOCK_PROVISION_FAIL=1 bash -c "$(hookvars) $S hook 1051 post-start" 2>&1)"; rc=$?
check_sh "GUI post-start with failing provisioning ends on a FAILED line" '[ $rc -ne 0 ] && tail -n1 <<<"$out" | grep -q "^post-start: provisioning FAILED (exit 127) - the mistral sandbox is NOT ready"'
check_sh "  ...after the real error, not instead of it" 'grep -q "vibe: command not found" <<<"$out"'
check_sh "  ...and never claims ready" '! grep -q "ready via GUI" <<<"$out"'
check "  ...no marker" [ ! -e "$T/state/mistral/provisioned" ]
out="$(run "$S" status mistral 2>&1)"
check "  ...status: running, NOT provisioned, pointing at up" grep -q "running, NOT provisioned (see the Start task log, or run '.* up mistral')" <<<"$out"
out="$(run "$S" status 2>&1)"
check "  ...status (all): PROVISIONED NO" grep -qE '^mistral +1051 +running +192\.168\.3\.77 +NO$' <<<"$out"
out="$(run MOCK_PROVISION_FAIL=1 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "CLI up with failing provisioning exits non-zero, FAILED line last" '[ $rc -ne 0 ] && tail -n1 <<<"$out" | grep -q "^up: provisioning FAILED (exit 127)"'
check "  ...no marker" [ ! -e "$T/state/mistral/provisioned" ]
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "a good up afterwards: provisioned again, no FAILED line" '[ $rc -eq 0 ] && [ "$(cat "$T/state/mistral/provisioned")" = 1051 ] && ! grep -q "provisioning FAILED" <<<"$out"'

echo "== bake: golden template in two alternating slots (#9a)"
fresh
printf 'dir: local\n\tpath /var/lib/vz\n\tcontent vztmpl,backup\n\nlvmthin: local-lvm\n\tthinpool data\n\tcontent rootdir,images\n' > "$T/storage.cfg"
B() { run STORAGE_CFG="$T/storage.cfg" "$@"; }
out="$(B STORAGE=local "$S" bake 2>&1)"; rc=$?
check_sh "bake refuses storage that cannot hold linked clones" '[ $rc -ne 0 ] && grep -q "storage .local. (type .dir.*cannot hold linked clones" <<<"$out"'
out="$(B GOLDEN_CTIDS=1051,1049 "$S" bake 2>&1)"; rc=$?
check_sh "bake refuses a golden slot that is an agent's CTID" '[ $rc -ne 0 ] && grep -q "golden CT ID 1051 collides" <<<"$out"'
out="$(B BAKE_AGENTS=bogus "$S" bake 2>&1)"; rc=$?
check_sh "bake refuses an unknown agent in BAKE_AGENTS" '[ $rc -ne 0 ] && grep -q "unknown agent .bogus. in BAKE_AGENTS" <<<"$out"'
: > "$T/calls.log"
out="$(B MOCK_LEAK_PATH="/root/.ssh/authorized_keys /root/.cache/copilot/cli /root/.cache/pip/wheel /tmp/x/y /var/tmp/z" "$S" bake 2>&1)"; rc=$?
check "first bake exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
G="$T/conf/1048.conf"
check "  ...builds in slot 1048 as ai-sandbox-golden" grep -q '^hostname: ai-sandbox-golden$' "$G"
check "  ...tagged ai-sandbox;golden" grep -q '^tags: ai-sandbox;golden$' "$G"
check "  ...is a template now, stopped" grep -q '^template: 1$' "$G"
check_sh "  ...without a hookscript or pinned MAC" '! grep -qE "^hookscript:|hwaddr=" "$G"'
check "  ...installs the baseline + every agent CLI, then verifies" grep -q 'https://mistral.ai/vibe/install.sh | bash' "$T/ran/1048/provision-base.sh"
check "  ...provision script is valid bash" bash -n "$T/ran/1048/provision-base.sh"
# shellcheck disable=SC2034  # used inside check_sh strings
I="$T/ct/1048"   # the image's own files
check_sh "  ...strips SSH host keys, machine-id, authorized_keys and its own script" '! compgen -G "$I/etc/ssh/ssh_host_*" >/dev/null && [ -f "$I/etc/machine-id" ] && [ ! -s "$I/etc/machine-id" ] && [ ! -e "$I/root/.ssh/authorized_keys" ] && [ ! -e "$I/root/provision-base.sh" ]'
check_sh "  ...temporary files and caches, but not the runtime that Copilot CLI keeps in one" '[ -z "$(ls -A "$I/tmp")$(ls -A "$I/var/tmp")" ] && [ "$(ls -A "$I/root/.cache")" = copilot ] && [ -e "$I/root/.cache/copilot/cli" ]'
check_sh "  ...and makes clones generate their own host keys at boot" '[ "$(cat "$I/etc/systemd/system/ssh.service.d/10-ai-sandbox-hostkeys.conf")" = "$(printf "[Service]\nExecStartPre=\nExecStartPre=/usr/bin/ssh-keygen -A\nExecStartPre=/usr/sbin/sshd -t")" ]'
check "  ...checks every credential path" bash -c "grep -qF '# ai-sandbox-leak-check' '$T/calls.log' && grep -qF 'mistral:/root/.vibe/.env' '$T/calls.log' && grep -qF 'common:/root/.netrc' '$T/calls.log'"
check_sh "  ...never injects a credential or policy" '! grep -q "/root/.vibe/.env\|config.toml" <(find "$T/ct/1048" -type f)'
check "  ...stamps the image" grep -q '^baked=.* ctid=1048 agents=claude,deepseek,gemini,mistral,vibedeepseek$' "$T/ct/1048/etc/ai-sandbox-golden"
check "  ...with every agent's CLI (BAKE_AGENTS=all)" grep -q 'https://claude.ai/install.sh | bash' "$T/ran/1048/provision-base.sh"
check "  ...records it as current on the host" [ "$(cat "$T/state/golden/current")" = 1048 ]
check "  ...build-time firewall removed (the template never runs)" [ ! -e "$T/fw/1048.fw" ]
check_sh "  ...stop happens before template" '[ $(grep -n "^pct stop 1048" "$T/calls.log" | cut -d: -f1) -lt $(grep -n "^pct template 1048" "$T/calls.log" | cut -d: -f1) ]'
out="$(run "$S" status 2>&1)"
check_sh "status lists the golden as a template, not as an agent" 'grep -q "^golden: CT 1048 template (current), baked=" <<<"$out" && ! grep -qE "^golden +1048" <<<"$out"'
out="$(run "$S" hook 1048 pre-start 2>&1)"; rc=$?
check_sh "hook ignores the golden CT" '[ $rc -eq 0 ] && [ -z "$out" ]'
out="$(run "$S" up golden 2>&1)"; rc=$?
check_sh "'golden' is not an agent" '[ $rc -ne 0 ] && grep -q "unknown agent .golden." <<<"$out"'
out="$(B "$S" bake 2>&1)"; rc=$?
check_sh "second bake goes to slot 1049 and leaves 1048 alone" '[ $rc -eq 0 ] && [ "$(cat "$T/state/golden/current")" = 1049 ] && grep -q "^template: 1$" "$T/conf/1048.conf" && grep -q "^template: 1$" "$T/conf/1049.conf"'
check "  ...says the previous golden is kept" grep -q 'previous golden CT 1048 is kept' <<<"$out"
# a sandbox still runs from 1048: the third bake must not destroy it
printf 'hostname: ai-sandbox-mistral\ntags: ai-sandbox\nrootfs: local-lvm:base-1048-disk-0/vm-1051-disk-0,size=40G\n' > "$T/conf/1051.conf"
: > "$T/calls.log"
out="$(B "$S" bake 2>&1)"; rc=$?
check_sh "third bake refuses while slot 1048 backs a linked clone" '[ $rc -ne 0 ] && grep -q "CT 1048 still backs linked clone(s): 1051" <<<"$out"'
check_sh "  ...destroying nothing, current still 1049" 'calls_lack "^pct (destroy|create) " && [ "$(cat "$T/state/golden/current")" = 1049 ]'
out="$(run "$S" status 2>&1)"
check "status shows the previous golden's clones" grep -q '^golden: CT 1048 template (previous), linked clones: 1051' <<<"$out"
rm -f "$T/conf/1051.conf"
: > "$T/calls.log"
out="$(B "$S" bake 2>&1)"; rc=$?
check_sh "once 1048 is free, the third bake rebuilds it" '[ $rc -eq 0 ] && grep -q "^pct destroy 1048" "$T/calls.log" && [ "$(cat "$T/state/golden/current")" = 1048 ]'
check "  ...and never touches the current one (1049)" calls_lack '^pct (destroy|stop|create) 1049'
# a credential in the image: fail closed, keep the current golden
out="$(B MOCK_LEAK_PATH=/root/.vibe/.env "$S" bake 2>&1)"; rc=$?
check_sh "a credential path in the image fails the bake" '[ $rc -ne 0 ] && grep -q "credential path(s) present in the golden image" <<<"$out" && grep -q "mistral: /root/.vibe/.env" <<<"$out"'
check_sh "  ...the build CT is not templated, current unchanged" '! grep -q "^template: 1$" "$T/conf/1049.conf" && [ "$(cat "$T/state/golden/current")" = 1048 ]'
check "  ...and the failure line says so" grep -q 'bake: FAILED (exit 1) - CT 1049 was not templated; the current golden (CT 1048) is unchanged' <<<"$out"
out="$(run "$S" status 2>&1)"
check "status flags the half-built slot" grep -q '^golden: CT 1049 NOT a template' <<<"$out"
out="$(B "$S" bake 2>&1)"; rc=$?
check_sh "the next bake replaces the half-built CT" '[ $rc -eq 0 ] && grep -q "^template: 1$" "$T/conf/1049.conf" && [ "$(cat "$T/state/golden/current")" = 1049 ]'
printf 'hostname: wordpress\ntags: web\n' > "$T/conf/1048.conf"
out="$(B "$S" bake 2>&1)"; rc=$?
check_sh "a foreign CT in a golden slot is never destroyed" '[ $rc -ne 0 ] && grep -q "refusing to touch CT 1048" <<<"$out" && grep -q wordpress "$T/conf/1048.conf"'

echo "== spawn: sessions as linked clones of the golden (#9b)"
fresh
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n\tcontent rootdir,images\n' > "$T/storage.cfg"
B() { run STORAGE_CFG="$T/storage.cfg" "$@"; }
out="$(B "$S" up mistral 2>&1)"; rc=$?
check_sh "no golden yet, MODE=auto: full rebuild with a note" '[ $rc -eq 0 ] && grep -q "MODE=auto: no golden template yet .* full rebuild instead" <<<"$out" && grep -q "^pct create 1051 " "$T/calls.log"'
out="$(B "$S" status mistral 2>&1)"
check "  ...status: built from a full rebuild" grep -q '^  built from: full rebuild$' <<<"$out"
out="$(B MODE=clone FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "no golden + MODE=clone refuses instead of rebuilding" '[ $rc -ne 0 ] && grep -q "MODE=clone: no golden template yet" <<<"$out"'
out="$(B MODE=sideways "$S" up mistral 2>&1)"; rc=$?
check_sh "invalid MODE rejected" '[ $rc -ne 0 ] && grep -q "invalid MODE=.sideways." <<<"$out"'
B FORCE=1 RESCUE=0 "$S" down mistral >/dev/null 2>&1   # a full-build stub, parked before any bake
out="$(B "$S" bake 2>&1)"; rc=$?
check "bake exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check_sh "  ...and moves the pristine full-build stub onto the golden" 'grep -q "refresh: re-parking the mistral stub (CT 1051) onto golden CT 1048" <<<"$out" && [ "$(origin_of 1051)" = base-1048-disk-0 ] && [ -e "$T/state/mistral/pristine-stub" ]'
: > "$T/calls.log"
out="$(B FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check "up after a bake exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check "  ...as a linked clone of the golden" grep -q '^pct clone 1048 1051 --hostname ai-sandbox-mistral --full 0$' "$T/calls.log"
check "  ...not a full build" calls_lack '^pct create 1051 '
# shellcheck disable=SC2034  # used inside check_sh strings, which ShellCheck cannot see
C1="$T/conf/1051.conf"
check_sh "  ...with this instance's settings: tag, hookscript, pinned MAC + firewall" 'grep -q "^tags: ai-sandbox$" "$C1" && grep -q "^hookscript: local:snippets/ai-sandbox-hook.sh$" "$C1" && grep -qE "^net0: .*hwaddr=$(cat "$T/state/mistral/mac"),firewall=1" "$C1"'
check_sh "  ...and none of the golden's identity" '! grep -qE "^template:|golden" "$C1" && grep -q "^hostname: ai-sandbox-mistral$" "$C1"'
check "  ...started after the settings were applied" bash -c "[ \$(grep -n '^pct set 1051 ' '$T/calls.log' | head -n1 | cut -d: -f1) -lt \$(grep -n '^pct start 1051' '$T/calls.log' | cut -d: -f1) ]"
check "  ...skips the baseline/CLI provisioning (baked in)" calls_lack 'bash /root/provision-base.sh'
check_sh "  ...regenerates SSH host keys in the CT" 'grep -q "^lxc-attach -n 1051 --clear-env -- env -i .* bash -c set -e$" "$T/calls.log" && grep -qx "ssh-keygen -A >/dev/null" "$T/calls.log"'
check_sh "  ...which the golden itself does not have" '[ -s "$T/ct/1051/etc/ssh/ssh_host_ed25519_key" ] && [ ! -e "$T/ct/1048/etc/ssh/ssh_host_ed25519_key" ]'
check_sh "  ...clears the start-rate limit and insists sshd runs" 'grep -q "^systemctl reset-failed ssh" "$T/calls.log" && grep -qx "systemctl restart ssh" "$T/calls.log" && grep -q "^systemctl is-active --quiet ssh" "$T/calls.log"'
check_sh "  ...pushes root's authorized key" 'cmp -s "$T/state/ssh/ai-sandbox.pub" "$T/ct/1051/root/.ssh/authorized_keys"'
check_sh "  ...injects the policy and marks it provisioned" '[ -f "$T/ct/1051/root/.vibe/config.toml" ] && [ "$(cat "$T/state/mistral/provisioned")" = 1051 ]'
check "  ...prints the ssh line" grep -q 'sandbox ready.' <<<"$out"
check "  ...with no read-only pct/pveam/pvesm calls (each ~2.5 s of Perl on pve1)" calls_lack '^(pct (config|status|list|exec|push)|pveam|pvesm) '
check_sh "  ...only the writes go through pct" '[ "$(grep -cE "^pct " "$T/calls.log")" -le 6 ]'
check "  ...its rootfs is a plain lvmthin volume (as on pve1)" grep -q '^rootfs: local-lvm:vm-1051-disk-0,' "$C1"
check_sh "  ...and the host-side firewall ruleset survives pct clone" 'grep -q "^# ai-sandbox managed firewall (CT 1051" "$T/fw/1051.fw" && grep -q "OUT DROP -dest 192.168.0.0/16" "$T/fw/1051.fw"'
check_sh "  ...rewritten after the clone, before the start" '[ $(grep -n "^pct clone 1048 1051" "$T/calls.log" | cut -d: -f1) -lt $(grep -n "^pct start 1051" "$T/calls.log" | cut -d: -f1) ]'
check_sh "  ...summary reports it active, not missing" 'grep -q "hardening: firewall=lan-block (active)" <<<"$out"'
out="$(B "$S" status mistral 2>&1)"
check "status: built from golden CT 1048 (current)" grep -q '^  built from: golden CT 1048 (current)$' <<<"$out"
out="$(B MOCK_CLONE_STYLE=zfs FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check_sh "zfs-style clone volume (base-N/...) is recognised too" 'grep -q "^rootfs: local-zfs:base-1048-disk-0/subvol-1051" "$C1" && calls_lack "bash /root/provision-base.sh" && [ -f "$T/fw/1051.fw" ]'
out="$(B MOCK_SSHD_FAIL=1 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "sshd that will not start fails the spawn loudly, not provisioned" '[ $rc -ne 0 ] && grep -q "spawn: sshd did not start in CT 1051" <<<"$out" && grep -q "up: provisioning FAILED" <<<"$out" && [ ! -e "$T/state/mistral/provisioned" ]'
out="$(B DISK_GB=60 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "DISK_GB above the golden's size grows the clone" grep -q '^pct resize 1051 rootfs 60G$' "$T/calls.log"
out="$(B DISK_GB=20 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check "DISK_GB below it is noted, not attempted" grep -q 'cannot shrink, keeping 40G' <<<"$out"
: > "$T/calls.log"
out="$(B TOPUP=on FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check_sh "TOPUP=on re-runs only the agent installer on the clone" 'grep -q "TOPUP=on" <<<"$out" && grep -q "https://mistral.ai/vibe/install.sh | bash" "$T/ct/1051/root/topup.sh" && ! grep -q "apt-get" "$T/ct/1051/root/topup.sh" && grep -q "bash /root/topup.sh" "$T/calls.log"'
: > "$T/calls.log"
out="$(B MODE=rebuild FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"
check_sh "MODE=rebuild still does the full build" 'grep -q "^pct create 1051 " "$T/calls.log" && calls_lack "^pct clone " && grep -q "bash /root/provision-base.sh" "$T/calls.log"'
# GUI lifecycle on clones: down parks a clone stub; Start provisions it env-less
B FORCE=1 RESCUE=0 "$S" up mistral >/dev/null 2>&1
: > "$T/calls.log"
out="$(B FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"
check_sh "down parks a never-started clone stub" 'grep -q "^pct clone 1048 1051 " "$T/calls.log" && calls_lack "^pct start 1051" && [ -e "$T/state/mistral/pristine-stub" ] && [ ! -e "$T/run/1051" ]'
mkdir -p "$T/locked"; touch "$T/locked/1051"
out="$(gui_hook 1051 pre-start)"; rc=$?
check "GUI pre-start boots the clone stub" [ $rc -eq 0 ]
rm -f "$T/locked/1051"; touch "$T/run/1051"; : > "$T/calls.log"
out="$(env -i PATH="$HERE/bin:/usr/bin:/bin" MOCK_T="$T" bash -c "$(hookvars) $S hook 1051 post-start" 2>&1)"; rc=$?
check_sh "GUI post-start (no shell env) does spawn provisioning" '[ $rc -eq 0 ] && grep -q "ready via GUI" <<<"$out" && grep -q "ssh-keygen -A" "$T/calls.log" && calls_lack "bash /root/provision-base.sh"'
check "  ...with the managed key (hooks never run shared_setup)" cmp -s "$T/state/ssh/ai-sandbox.pub" "$T/ct/1051/root/.ssh/authorized_keys"
# a second bake: the running clone stays on 1048, stubs move to 1049
add_fake_profile
B "$S" up fake >/dev/null 2>&1
B FORCE=1 RESCUE=0 "$S" down fake >/dev/null 2>&1
check "the fake agent is not in the golden: its stub is a full build" grep -q '^rootfs: local-lvm:' "$T/conf/1059.conf"
out="$(B BAKE_AGENTS=mistral,fake "$S" bake 2>&1)"; rc=$?
out2="$(B "$S" status 2>&1)"
check "status (all) sees the lvmthin clone of the previous golden" grep -q '^golden: CT 1048 template (previous), linked clones: 1051' <<<"$out2"
check_sh "second bake (both agents) goes to 1049" '[ $rc -eq 0 ] && [ "$(cat "$T/state/golden/current")" = 1049 ]'
check_sh "  ...the running mistral clone is left on 1048" '[ "$(origin_of 1051)" = base-1048-disk-0 ] && [ -e "$T/run/1051" ]'
check_sh "  ...the fake stub moves onto 1049" '[ "$(origin_of 1059)" = base-1049-disk-0 ] && [ -e "$T/state/fake/pristine-stub" ]'
out="$(B "$S" status mistral 2>&1)"
check "status flags the previous golden" grep -q 'built from: golden CT 1048 (previous; the next park or up moves it' <<<"$out"
: > "$T/calls.log"
out="$(B "$S" bake 2>&1)"; rc=$?
check_sh "a bake now refuses: slot 1048 backs the running lvmthin clone 1051" '[ $rc -ne 0 ] && grep -q "CT 1048 still backs linked clone(s): 1051" <<<"$out" && calls_lack "^pct destroy 1048"'
B FORCE=1 RESCUE=0 "$S" up mistral >/dev/null 2>&1
check_sh "the next up moves mistral to the current golden" '[ "$(origin_of 1051)" = base-1049-disk-0 ]'
out="$(B "$S" bake 2>&1)"; rc=$?
check_sh "so the third bake can reuse slot 1048" '[ $rc -eq 0 ] && [ "$(cat "$T/state/golden/current")" = 1048 ]'

echo "== weekly bake timer (#9c)"
fresh
out="$(run "$S" timer 2>&1)"
check "timer with no units: off, with a hint" grep -q 'bake timer: off (turn it on with: .* timer on)' <<<"$out"
: > "$T/calls.log"
out="$(run AUTO_UPDATE=on "$S" timer on 2>&1)"; rc=$?
check "timer on exits 0" [ $rc -eq 0 ]
check_sh "  ...service runs this script's bake, oneshot" 'grep -qx "ExecStart=\"$S\" bake" "$T/units/ai-sandbox-bake.service" && grep -qx "Type=oneshot" "$T/units/ai-sandbox-bake.service"'
check "  ...and never updates the script by itself, even with AUTO_UPDATE=on (#99)" grep -qx 'Environment=AUTO_UPDATE=check' "$T/units/ai-sandbox-bake.service"
check_sh "  ...timer: weekly default, persistent, jittered" 'grep -qx "OnCalendar=Sun \*-\*-\* 03:00:00" "$T/units/ai-sandbox-bake.timer" && grep -qx "Persistent=true" "$T/units/ai-sandbox-bake.timer" && grep -qx "RandomizedDelaySec=30min" "$T/units/ai-sandbox-bake.timer"'
check_sh "  ...reloaded and enabled" 'grep -qx "systemctl daemon-reload" "$T/calls.log" && grep -qx "systemctl enable --now ai-sandbox-bake.timer" "$T/calls.log"'
out="$(run "$S" timer 2>&1)"
check_sh "timer shows schedule and next run" 'grep -q "^bake timer: on (Sun \*-\*-\* 03:00:00)" <<<"$out" && grep -q "ai-sandbox-bake.timer" <<<"$out" && ! grep -q "older copy" <<<"$out"'
sed -i '/^Environment=/d' "$T/units/ai-sandbox-bake.service"
out="$(run "$S" timer 2>&1)"
check "  ...and asks for another 'timer on' when an older script wrote the service (#99)" grep -q "older copy of this script: run '.* timer on' once" <<<"$out"
run "$S" timer on >/dev/null 2>&1
check "  ...which with AUTO_UPDATE=off does not look for a newer script either (#99)" grep -qx 'Environment=AUTO_UPDATE=off' "$T/units/ai-sandbox-bake.service"
out="$(run "$S" timer 2>&1)"
check "  ...and a bake that never ran as 'never run yet', not 'success'" grep -q 'last bake: never run yet' <<<"$out"
echo exit-code > "$T/bake-ran"
out="$(run "$S" timer 2>&1)"
check "  ...and a failed last bake as failed, with when" grep -q 'last bake: exit-code (started Sun 2026-11-29 03:21:18 GMT)' <<<"$out"
rm -f "$T/bake-ran"
out="$(run "$S" status 2>&1)"
check "status (all) mentions the timer" grep -q '^bake timer: on (Sun \*-\*-\* 03:00:00) - details: .* timer' <<<"$out"
printf 'BAKE_SCHEDULE="Wed *-*-* 02:30:00"\n' > "$T/state/config.env"
run "$S" timer on >/dev/null 2>&1
check "BAKE_SCHEDULE from the config file" grep -qx 'OnCalendar=Wed \*-\*-\* 02:30:00' "$T/units/ai-sandbox-bake.timer"
mkdir "$T/my tools"; cp "$S" "$T/my tools/50% ai.sh"
out="$(run "$T/my tools/50% ai.sh" timer on 2>&1)"; rc=$?
check_sh "a script path with spaces and a % stays one word for systemd (#99)" '[ $rc -eq 0 ] && grep -qxF "ExecStart=\"$T/my tools/50%% ai.sh\" bake" "$T/units/ai-sandbox-bake.service"'
run "$S" timer on >/dev/null 2>&1
chmod 777 "$T/units"
out="$(run "$S" timer on 2>&1)"; rc=$?
check_sh "a unit directory that others can write to is refused (#99)" '[ $rc -ne 0 ] && grep -q "refusing $T/units: group/other-writable" <<<"$out"'
chmod 755 "$T/units"
out="$(run BAKE_SCHEDULE='weekly
ExecStartPre=/bin/evil' "$S" timer on 2>&1)"; rc=$?
check_sh "a schedule that would inject unit lines is refused" '[ $rc -ne 0 ] && grep -q "invalid BAKE_SCHEDULE" <<<"$out" && ! grep -q evil "$T/units/ai-sandbox-bake.timer"'
out="$(run BAKE_SCHEDULE='not a date' "$S" timer on 2>&1)"; rc=$?
check_sh "an unparseable schedule is refused (systemd-analyze)" '[ $rc -ne 0 ] || ! command -v systemd-analyze >/dev/null'
: > "$T/calls.log"
out="$(run "$S" timer off 2>&1)"; rc=$?
check_sh "timer off disables and removes both units" '[ $rc -eq 0 ] && grep -qx "systemctl disable --now ai-sandbox-bake.timer" "$T/calls.log" && [ ! -e "$T/units/ai-sandbox-bake.timer" ] && [ ! -e "$T/units/ai-sandbox-bake.service" ]'
printf '[Timer]\nOnCalendar=daily\n' > "$T/units/ai-sandbox-bake.timer"
out="$(run "$S" timer on 2>&1)"; rc=$?
check_sh "a unit file not written by the script is never overwritten" '[ $rc -ne 0 ] && grep -q "refusing to overwrite" <<<"$out" && grep -qx "OnCalendar=daily" "$T/units/ai-sandbox-bake.timer"'
out="$(run "$S" timer off 2>&1)"; rc=$?
check_sh "...or removed" '[ $rc -ne 0 ] && grep -q "refusing to remove" <<<"$out" && [ -e "$T/units/ai-sandbox-bake.timer" ]'

echo "== Debian template: found and fetched by itself (#99)"
fresh
out="$(run TEMPLATE= "$S" up mistral 2>&1)"; rc=$?
check_sh "with no TEMPLATE, the newest Debian 12 on offer is fetched and used" '[ $rc -eq 0 ] && grep -qx "pveam download local debian-12-standard_12.7-1_amd64.tar.zst" "$T/calls.log" && grep -q "^pct create 1051 local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst --" "$T/calls.log"'
check "  ...with its progress on screen, not in the template's name" grep -q '^calculating checksum...OK' <<<"$out"
run TEMPLATE= FORCE=1 RESCUE=0 "$S" up mistral >/dev/null 2>&1
check_sh "  ...once: the next build uses the copy that is there" '[ "$(grep -c "^pct create 1051 " "$T/calls.log")" = 2 ] && [ "$(grep -c "^pveam download " "$T/calls.log")" = 1 ]'
fresh
out="$(run TEMPLATE= MOCK_PVEAM=none "$S" up mistral 2>&1)"; rc=$?
check_sh "no Debian 12 on offer: says so, and creates nothing" '[ $rc -ne 0 ] && grep -q "no debian-12 template found; set TEMPLATE manually" <<<"$out" && calls_lack "^pct create "'
out="$(run TEMPLATE= MOCK_PVEAM=fail "$S" up mistral 2>&1)"; rc=$?
check_sh "a failed download stops the build there, with its reason above" '[ $rc -ne 0 ] && grep -q "unable to resolve host" <<<"$out" && grep -q "could not download the Debian template debian-12-standard_12.7-1" <<<"$out" && calls_lack "^pct create "'

echo "== shell, reset, HOOK=off, CLOBBER=off and zero (#99)"
fresh
out="$(run "$S" shell mistral 2>&1)"; rc=$?
check_sh "shell refuses when the sandbox is not running" '[ $rc -ne 0 ] && grep -q "mistral sandbox not running; run .* up mistral" <<<"$out"'
run "$S" up mistral >/dev/null 2>&1
out="$(run "$S" shell mistral 2>&1)"; rc=$?
check_sh "shell opens the running sandbox" '[ $rc -eq 0 ] && grep -qx "pct enter 1051" "$T/calls.log"'
: > "$T/calls.log"
out="$(run MOCK_WORK="  /root/proj: 1 modified, 0 new, 0 unpushed" RESCUE=0 "$S" reset mistral 2>&1 < /dev/null)"; rc=$?
check_sh "reset stops at the work guard, like down" '[ $rc -ne 0 ] && grep -q "/root/proj: 1 modified" <<<"$out" && calls_lack "^pct (stop|destroy|create) "'
out="$(run FORCE=1 RESCUE=0 "$S" reset mistral 2>&1)"; rc=$?
check_sh "reset parks the sandbox and builds a new one" '[ $rc -eq 0 ] && grep -q "^mistral sandbox parked" <<<"$out" && grep -q "^sandbox ready\." <<<"$out" && [ "$(grep -oE "^pct (stop|destroy|create|start) 1051" "$T/calls.log" | cut -d" " -f2 | paste -sd" " -)" = "stop destroy create destroy create start" ]'
check_sh "  ...running and provisioned" '[ -e "$T/run/1051" ] && [ "$(cat "$T/state/mistral/provisioned")" = 1051 ]'
: > "$T/calls.log"
out="$(run CLOBBER=off FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check_sh "CLOBBER=off leaves the old disk as it is" '[ $rc -eq 0 ] && grep -q "(CLOBBER=off)" <<<"$out" && grep -q "^pct destroy 1051 " "$T/calls.log" && calls_lack "^(blkdiscard|dd) "'
run "$S" up mistral >/dev/null 2>&1; : > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check_sh "  ...where the default discards it, before it is destroyed" '[ $rc -eq 0 ] && [ "$(grep -oE "^(blkdiscard -f /dev/pve/vm-1051-disk-0|pct destroy 1051)" "$T/calls.log" | cut -d" " -f1 | paste -sd" " -)" = "blkdiscard pct" ]'
# a block device with the number that no driver ever has; dd is a mock as well
run "$S" up mistral >/dev/null 2>&1; : > "$T/calls.log"; mknod "$T/disk" b 0 0
out="$(run MOCK_VOLUME="/dev/..$T/disk" CLOBBER=zero FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check_sh "CLOBBER=zero writes zeros over the old disk, before it is destroyed" '[ $rc -eq 0 ] && grep -q "^clobber: zero-filling /dev/" <<<"$out" && [ "$(grep -oE "^(dd if=/dev/zero of=/dev/\.\.$T/disk |pct destroy 1051)" "$T/calls.log" | cut -d" " -f1 | paste -sd" " -)" = "dd pct" ] && calls_lack "^blkdiscard "'
fresh
out="$(run HOOK=off "$S" up mistral 2>&1)"; rc=$?
check_sh "HOOK=off builds without the GUI hook, and writes no hook script" '[ $rc -eq 0 ] && ! grep -q "^hookscript:" "$T/conf/1051.conf" && [ -z "$(ls -A "$T/snip")" ]'
out="$(run HOOK=off FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check_sh "  ...and down still parks it: its name and tag are enough for the guard" '[ $rc -eq 0 ] && grep -q "^mistral sandbox parked" <<<"$out" && ! grep -q "^hookscript:" "$T/conf/1051.conf"'
printf 'hostname: wordpress\ntags: web\n' > "$T/conf/1051.conf"; touch "$T/run/1051"; : > "$T/calls.log"
out="$(run "$S" shell mistral 2>&1)"; rc=$?
check_sh "shell refuses someone else's container with that ID" '[ $rc -ne 0 ] && grep -q "refusing to touch CT 1051" <<<"$out" && calls_lack "^pct enter "'

echo "== claude profile (#10)"
fresh
out="$(run "$S" agents)"
check "agents lists claude with CT 1052" grep -q 'claude *CT 1052 *Claude Code' <<<"$out"
out="$(run "$S" up claude 2>&1)"; rc=$?
check "up claude without secrets exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check "  ...and explains both credential kinds" bash -c 'grep -q "ANTHROPIC_API_KEY=" <<<"$1" && grep -q "claude setup-token" <<<"$1" && grep -q "CLAUDE_CODE_OAUTH_TOKEN=" <<<"$1"' _ "$out"
check_sh "  ...own CT, hostname, native installer, verify" 'grep -q "^hostname: ai-sandbox-claude$" "$T/conf/1052.conf" && grep -q "https://claude.ai/install.sh | bash" "$T/ct/1052/root/provision-base.sh" && [ "$(tail -n1 "$T/ct/1052/root/provision-base.sh")" = "claude --version" ]'
check_sh "  ...and no Vibe in its build" '! grep -q "mistral.ai/vibe" "$T/ct/1052/root/provision-base.sh"'
M="$T/ct/1052/etc/claude-code/managed-settings.json"
check "managed settings injected" [ -f "$M" ]
check "  ...mode 444" [ "$(stat -c %a "$M")" = 444 ]
check_sh "  ...valid JSON with every default-deny key" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"permissions\"][\"disableBypassPermissionsMode\"]==\"disable\" and d[\"disableAutoMode\"]==\"disable\" and d[\"disableClaudeAiConnectors\"] is True and d[\"allowedMcpServers\"]==[] and d[\"enableAllProjectMcpServers\"] is False" "$M"'
out="$(run AGENT_MCP=on FORCE=1 RESCUE=0 "$S" up claude 2>&1)"
check_sh "AGENT_MCP=on drops only the MCP keys" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert \"allowedMcpServers\" not in d and \"enableAllProjectMcpServers\" not in d and d[\"disableClaudeAiConnectors\"] is True and \"permissions\" in d" "$M"'
out="$(run AGENT_MCP=on AGENT_CONNECTORS=on AGENT_AUTO_APPROVE=on FORCE=1 RESCUE=0 "$S" up claude 2>&1)"
check_sh "all three on: an empty (valid) policy" 'python3 -c "import json,sys; assert json.load(open(sys.argv[1]))=={}" "$M"'
mkdir -p "$T/state/claude"; printf 'CLAUDE_CODE_OAUTH_TOKEN="sk-ant-oat01-test_not-real"\n' > "$T/state/claude/secrets.env"; chmod 600 "$T/state/claude/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up claude 2>&1)"; rc=$?
U="$T/ct/1052/root/.claude/settings.json"
check_sh "subscription token -> settings.json env block, mode 600" '[ $rc -eq 0 ] && [ "$(stat -c %a "$U")" = 600 ] && python3 -c "import json,sys; assert json.load(open(sys.argv[1]))=={\"env\":{\"CLAUDE_CODE_OAUTH_TOKEN\":\"sk-ant-oat01-test_not-real\"}}" "$U"'
printf 'ANTHROPIC_API_KEY=sk-ant-api03-key\nCLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-tok\n' > "$T/state/claude/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up claude 2>&1)"; rc=$?
check_sh "both set: both passed, with a precedence warning, valid JSON" '[ $rc -eq 0 ] && grep -q "uses ANTHROPIC_API_KEY first" <<<"$out" && python3 -c "import json,sys; d=json.load(open(sys.argv[1]))[\"env\"]; assert d[\"ANTHROPIC_API_KEY\"]==\"sk-ant-api03-key\" and d[\"CLAUDE_CODE_OAUTH_TOKEN\"]==\"sk-ant-oat01-tok\"" "$U"'
printf 'ANTHROPIC_API_KEY=sk-ant-api03-"x","y":"$(touch %s/pwned)\n' "$T" > "$T/state/claude/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up claude 2>&1)"; rc=$?
check_sh "a value with JSON/shell metacharacters is refused, never executed" '[ $rc -ne 0 ] && grep -q "has characters a key or token never contains" <<<"$out" && [ ! -e "$T/pwned" ]'
printf 'SOMETHING_ELSE=1\n' > "$T/state/claude/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up claude 2>&1)"; rc=$?
check_sh "a secrets file without either key fails clearly" '[ $rc -ne 0 ] && grep -q "no ANTHROPIC_API_KEY or CLAUDE_CODE_OAUTH_TOKEN line" <<<"$out"'
out="$(run "$S" export claude 2>&1)"
check "export suggests the Claude Code VS Code extension" grep -q 'anthropic.claude-code' <<<"$out"
out="$(run "$S" status 2>&1)"
check "status (all) lists claude" grep -qE '^claude +1052 +running' <<<"$out"

echo "== gemini profile (#11)"
fresh
out="$(run "$S" agents)"
check "agents lists gemini with CT 1053" grep -q 'gemini *CT 1053 *Gemini CLI' <<<"$out"
out="$(run "$S" up gemini 2>&1)"; rc=$?
check "up gemini without secrets exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check "  ...with the AI Studio hint" grep -q 'aistudio.google.com' <<<"$out"
P="$T/ct/1053/root/provision-base.sh"
check_sh "  ...Node >= 20 from NodeSource only when missing or too old, then the npm package" 'grep -q "process.versions.node.split" "$P" && grep -q "deb.nodesource.com/setup_22.x" "$P" && grep -q "npm install -g --no-fund --no-audit @google/gemini-cli" "$P" && [ "$(tail -n1 "$P")" = "gemini --version" ]'
check "  ...provision script is valid bash" bash -n "$P"
check_sh "  ...and installs the key launcher (folder trust blocks ~/.gemini/.env)" 'grep -q "GEMINI_API_KEY from ~/.gemini/.env, also in untrusted folders" "$P" && grep -q "> /usr/local/bin/gemini" "$P"'
G="$T/ct/1053/etc/gemini-cli/settings.json"
check "system settings injected, mode 444" [ "$(stat -c %a "$G" 2>/dev/null)" = 444 ]
check_sh "  ...valid JSON, every default-deny key" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); s=d[\"security\"]; a=d[\"admin\"]; assert s[\"disableYoloMode\"] is True and s[\"disableAlwaysAllow\"] is True and s[\"blockGitExtensions\"] is True and a[\"secureModeEnabled\"] is True and a[\"mcp\"][\"enabled\"] is False and a[\"extensions\"][\"enabled\"] is False and d[\"mcp\"][\"allowed\"]==[]" "$G"'
out="$(run AGENT_MCP=on FORCE=1 RESCUE=0 "$S" up gemini 2>&1)"
check_sh "AGENT_MCP=on drops only the MCP keys" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert \"mcp\" not in d and \"mcp\" not in d[\"admin\"] and d[\"admin\"][\"extensions\"][\"enabled\"] is False and d[\"security\"][\"disableYoloMode\"] is True" "$G"'
out="$(run AGENT_AUTO_APPROVE=on AGENT_CONNECTORS=on FORCE=1 RESCUE=0 "$S" up gemini 2>&1)"
check_sh "only MCP off: no security block, admin holds just mcp" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert \"security\" not in d and d[\"admin\"]=={\"mcp\":{\"enabled\":False}} and d[\"mcp\"]=={\"allowed\":[]}" "$G"'
out="$(run AGENT_MCP=on AGENT_CONNECTORS=on AGENT_AUTO_APPROVE=on FORCE=1 RESCUE=0 "$S" up gemini 2>&1)"
check_sh "all three on: an empty (valid) policy" 'python3 -c "import json,sys; assert json.load(open(sys.argv[1]))=={}" "$G"'
mkdir -p "$T/state/gemini"; printf "GEMINI_API_KEY='AIzaSy-test_not.real'\n" > "$T/state/gemini/secrets.env"; chmod 600 "$T/state/gemini/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up gemini 2>&1)"; rc=$?
# shellcheck disable=SC2034  # used inside check_sh strings
E="$T/ct/1053/root/.gemini/.env"
check_sh "key -> ~/.gemini/.env (600), quotes stripped" '[ $rc -eq 0 ] && [ "$(cat "$E")" = "GEMINI_API_KEY=AIzaSy-test_not.real" ] && [ "$(stat -c %a "$E")" = 600 ]'
check_sh "  ...and user settings select API-key auth (valid JSON)" 'python3 -c "import json,sys; assert json.load(open(sys.argv[1]))[\"security\"][\"auth\"][\"selectedType\"]==\"gemini-api-key\"" "$T/ct/1053/root/.gemini/settings.json"'
printf 'GEMINI_API_KEY=abc$(touch %s/pwned)\n' "$T" > "$T/state/gemini/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up gemini 2>&1)"; rc=$?
check_sh "a key with shell metacharacters is refused, never executed" '[ $rc -ne 0 ] && grep -q "has characters a key never contains" <<<"$out" && [ ! -e "$T/pwned" ]'
printf 'OTHER=1\n' > "$T/state/gemini/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up gemini 2>&1)"; rc=$?
check_sh "a secrets file without GEMINI_API_KEY fails clearly" '[ $rc -ne 0 ] && grep -q "no GEMINI_API_KEY line" <<<"$out"'
rm -f "$T/state/gemini/secrets.env"; run FORCE=1 RESCUE=0 "$S" up gemini >/dev/null 2>&1
out="$(run "$S" export gemini 2>&1)"
check "export suggests the Gemini VS Code companion" grep -q 'google.gemini-cli-vscode-ide-companion' <<<"$out"

echo "== drop-in profiles (#12)"
fresh
PD="$T/state/profiles"
EXAMPLE="$(cd "$HERE/../.." && pwd)/examples/profiles/codex.sh"
check "the example profile ships with the repo" [ -f "$EXAMPLE" ]
dropin() {   # $1 = name, stdin = content; installed root-owned 644 like the README says
  mkdir -p "$PD"; chmod 755 "$PD"; cat > "$PD/$1.sh"; chmod 644 "$PD/$1.sh"
}
dropin codex < "$EXAMPLE"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the example codex drop-in loads: agents lists it with CT 1054" '[ $rc -eq 0 ] && grep -q "codex *CT 1054 *OpenAI Codex CLI" <<<"$out" && grep -q "mistral *CT 1051" <<<"$out"'
mkdir -p "$T/state/codex"; printf 'OPENAI_API_KEY=sk-proj-TEST_key-123\n' > "$T/state/codex/secrets.env"; chmod 600 "$T/state/codex/secrets.env"
: > "$T/calls.log"
out="$(run "$S" up codex 2>&1)"; rc=$?
check "up codex exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check_sh "  ...own CT, npm install of @openai/codex, verify" 'grep -q "^hostname: ai-sandbox-codex$" "$T/conf/1054.conf" && grep -q "npm install -g --no-fund --no-audit @openai/codex" "$T/ct/1054/root/provision-base.sh" && [ "$(tail -n1 "$T/ct/1054/root/provision-base.sh")" = "codex --version" ]'
check_sh "  ...logs in with the key on stdin, never on a command line" 'grep -q "lxc-attach -n 1054 .* codex login --with-api-key$" "$T/calls.log" && ! grep -q "sk-proj-TEST" "$T/calls.log"'
# shellcheck disable=SC2034  # used inside check_sh strings
R="$T/ct/1054/etc/codex/requirements.toml"
check_sh "  ...requirements.toml (444): no never/danger-full-access, empty mcp_servers" '[ "$(stat -c %a "$R")" = 444 ] && python3 -c "import tomllib,sys; d=tomllib.load(open(sys.argv[1],\"rb\")); assert d[\"allowed_approval_policies\"]==[\"untrusted\",\"on-request\"] and d[\"allowed_sandbox_modes\"]==[\"read-only\",\"workspace-write\"] and d[\"mcp_servers\"]=={}" "$R"'
out="$(run AGENT_MCP=on AGENT_AUTO_APPROVE=on FORCE=1 RESCUE=0 "$S" up codex 2>&1)"
check_sh "  ...everything on: a valid TOML with no requirements" 'python3 -c "import tomllib,sys; assert tomllib.load(open(sys.argv[1],\"rb\"))=={}" "$R"'
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes the drop-in agent (BAKE_AGENTS=all)" '[ $rc -eq 0 ] && grep -q "agents=claude,codex,deepseek,gemini,mistral,vibedeepseek$" "$T/state/golden/stamp" && grep -q "@openai/codex" "$T/ran/1048/provision-base.sh"'
# --- refusals: each one stops the whole run, hooks included (fail closed)
refused() {   # $1 = expected message (grep -E); runs `agents`
  out="$(run "$S" agents 2>&1)"; rc=$?
  [ $rc -ne 0 ] && grep -qE "$1" <<<"$out"
}
rm -f "$PD"/*.sh
chmod 664 "$PD" 2>/dev/null; dropin ok </dev/null; chmod 775 "$PD"
check "a group-writable profiles directory is refused" refused "refusing .*/profiles: group/other-writable"
chmod 755 "$PD"; rm -f "$PD/ok.sh"
dropin codex < "$EXAMPLE"; chmod 664 "$PD/codex.sh"
check "a group-writable drop-in is refused" refused "refusing .*/codex.sh: group/other-writable"
chmod 644 "$PD/codex.sh"; chown nobody "$PD/codex.sh"
check "a drop-in not owned by root is refused" refused "refusing .*/codex.sh: not owned by root"
rm -f "$PD/codex.sh"; ln -s "$EXAMPLE" "$PD/codex.sh"
check "a symlinked drop-in is refused" refused "refusing drop-in profile .*/codex.sh: a symlink"
rm -f "$PD/codex.sh"
sed 's/profile_codex_/profile_Codex_/' "$EXAMPLE" | dropin Codex
check "an invalid agent name is refused" refused "'Codex' is not a valid agent name"
rm -f "$PD"/*.sh; dropin golden </dev/null
check "'golden' is reserved" refused "'golden' is not a valid agent name"
rm -f "$PD"/*.sh; sed 's/profile_codex_/profile_mistral_/' "$EXAMPLE" | dropin mistral
check "a drop-in cannot replace a built-in agent" refused "agent 'mistral' already exists \(built-in\)"
rm -f "$PD"/*.sh; { cat "$EXAMPLE"; echo 'guard_ct() { :; }'; } | dropin codex
check "a drop-in that redefines a script function (guard_ct) is refused, naming it" refused "redefines existing function\(s\): guard_ct"
rm -f "$PD"/*.sh; { cat "$EXAMPLE"; echo 'profile_mistral_policy() { :; }'; } | dropin codex
check "...or another profile's function" refused "redefines existing function\(s\): profile_mistral_policy"
rm -f "$PD"/*.sh; { cat "$EXAMPLE"; echo 'helper() { :; }'; } | dropin codex
check "a function outside profile_<agent>_* is refused" refused "defines 'helper'; a drop-in may only define profile_codex_\* functions"
rm -f "$PD"/*.sh; { cat "$EXAMPLE"; echo 'FW_DIR=/tmp/elsewhere'; } | dropin codex
check "a drop-in that changes the script's paths is refused" refused "changes the script's own settings"
rm -f "$PD"/*.sh; sed '/^profile_codex_credential_paths/d' "$EXAMPLE" | dropin codex
check "a missing part is refused, naming it" refused "no profile_codex_credential_paths \(required: meta install verify credentials policy credential_paths\)"
rm -f "$PD"/*.sh; sed 's/PROFILE_CTID=1054/PROFILE_CTID=1051/' "$EXAMPLE" | dropin codex
check "a CTID another agent uses is refused, naming both" refused "profiles 'codex' and 'mistral' both use CT 1051|profiles 'mistral' and 'codex' both use CT 1051"
out="$(gui_hook 1051 pre-start)"; rc=$?
check_sh "  ...and a refused drop-in stops GUI hooks too (fail closed)" '[ $rc -ne 0 ] && grep -q "both use CT 1051" <<<"$out"'
rm -f "$PD"/*.sh
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "with the bad drop-in removed, everything works again" '[ $rc -eq 0 ] && grep -q "mistral *CT 1051" <<<"$out"'

echo "== built-in: Claude Code on DeepSeek"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin codex < "$EXAMPLE"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "deepseek is built in (CT 1055) and loads beside a drop-in (codex CT 1054)" '[ $rc -eq 0 ] && grep -q "deepseek *CT 1055 *Claude Code on DeepSeek" <<<"$out" && grep -q "codex *CT 1054" <<<"$out"'
rm -f "$PD/codex.sh"
printf 'profile_deepseek_meta() { PROFILE_CTID=1099; }\ntouch %s/sourced\n' "$T" | dropin deepseek
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "a leftover deepseek drop-in is skipped with a warning, never sourced" '[ $rc -eq 0 ] && grep -q "ignoring drop-in profile .*/deepseek.sh: .deepseek. is built in now" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out" && [ ! -e "$T/sourced" ]'
rm -f "$PD/deepseek.sh"
out="$(run "$S" up deepseek 2>&1)"; rc=$?
check "up deepseek without secrets exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check_sh "  ...with the DeepSeek Platform hint" 'grep -q "platform.deepseek.com/api_keys" <<<"$out" && grep -q "DEEPSEEK_API_KEY=" <<<"$out"'
P="$T/ct/1055/root/provision-base.sh"
check_sh "  ...own CT and hostname, Claude Code native installer, verify" 'grep -q "^hostname: ai-sandbox-deepseek$" "$T/conf/1055.conf" && grep -q "https://claude.ai/install.sh | bash" "$P" && [ "$(tail -n1 "$P")" = "claude --version" ]'
M="$T/ct/1055/etc/claude-code/managed-settings.json"
check_sh "  ...same managed-settings policy as claude (444)" '[ "$(stat -c %a "$M")" = 444 ] && python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"permissions\"][\"disableBypassPermissionsMode\"]==\"disable\" and d[\"allowedMcpServers\"]==[]" "$M"'
mkdir -p "$T/state/deepseek"; printf 'DEEPSEEK_API_KEY="sk-test_not.real"\n' > "$T/state/deepseek/secrets.env"; chmod 600 "$T/state/deepseek/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
U="$T/ct/1055/root/.claude/settings.json"
check_sh "key -> settings.json env: DeepSeek endpoint, auth token, default models (600)" '[ $rc -eq 0 ] && [ "$(stat -c %a "$U")" = 600 ] && python3 -c "
import json,sys; e=json.load(open(sys.argv[1]))[\"env\"]
assert e[\"ANTHROPIC_BASE_URL\"]==\"https://api.deepseek.com/anthropic\" and e[\"ANTHROPIC_AUTH_TOKEN\"]==\"sk-test_not.real\"
assert e[\"ANTHROPIC_MODEL\"]==e[\"ANTHROPIC_DEFAULT_OPUS_MODEL\"]==e[\"ANTHROPIC_DEFAULT_SONNET_MODEL\"]==\"deepseek-v4-pro\"
assert e[\"ANTHROPIC_DEFAULT_HAIKU_MODEL\"]==e[\"CLAUDE_CODE_SUBAGENT_MODEL\"]==\"deepseek-flash\"
assert \"ANTHROPIC_API_KEY\" not in e" "$U"'
check "  ...and the key never appears on a command line" bash -c '! grep -q "sk-test_not" "$1"' _ "$T/calls.log"
check_sh "  ...the host asks DeepSeek about the key, on curl's stdin: accepted" 'grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out" && grep -q "^curl .*-H @- .*https://api.deepseek.com/user/balance" "$T/calls.log" && grep -qx "Authorization: Bearer sk-test_not.real" "$T/deepseek-headers"'
printf 'DEEPSEEK_MODEL=deepseek-flash[1m]\nDEEPSEEK_SMALL_MODEL=deepseek-flash\n' > "$T/state/deepseek/config.env"; chmod 600 "$T/state/deepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "DEEPSEEK_MODEL in config.env overrides the main model ([1m] allowed)" '[ $rc -eq 0 ] && python3 -c "import json,sys; e=json.load(open(sys.argv[1]))[\"env\"]; assert e[\"ANTHROPIC_MODEL\"]==\"deepseek-flash[1m]\"" "$U"'
printf 'DEEPSEEK_MODEL=x","ANTHROPIC_BASE_URL":"http://evil\n' > "$T/state/deepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "a model name that could break the JSON is refused" '[ $rc -ne 0 ] && grep -q "invalid DeepSeek model name" <<<"$out"'
rm -f "$T/state/deepseek/config.env"
printf 'DEEPSEEK_API_KEY=sk-x$(touch %s/pwned)\n' "$T" > "$T/state/deepseek/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "a key with shell metacharacters is refused, never executed" '[ $rc -ne 0 ] && grep -q "has characters a key never contains" <<<"$out" && [ ! -e "$T/pwned" ]'
printf 'ANTHROPIC_API_KEY=sk-ant-x\n' > "$T/state/deepseek/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "a secrets file without DEEPSEEK_API_KEY fails clearly" '[ $rc -ne 0 ] && grep -q "no DEEPSEEK_API_KEY line" <<<"$out"'
out="$(run "$S" export deepseek 2>&1)"
check "export suggests the Claude Code VS Code extension" grep -q 'anthropic.claude-code' <<<"$out"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
G="$T/ran/1048/provision-base.sh"
check_sh "bake with claude + deepseek installs Claude Code once" '[ $rc -eq 0 ] && grep -q "agents=claude,deepseek,gemini,mistral,vibedeepseek$" "$T/state/golden/stamp" && [ "$(grep -c "claude.ai/install.sh" "$G")" = 1 ] && grep -q "same installer as an agent above" "$G" && [ "$(grep -c "^claude --version$" "$G")" = 2 ]'
rm -f "$PD"/*.sh

echo "== mistral: DeepSeek's models in Vibe (DEEPSEEK_API_KEY in its secrets.env)"
fresh
mkdir -p "$T/state/mistral"; SM="$T/state/mistral/secrets.env"
vibe_cfg() {   # a CT's Vibe config.toml parsed as TOML (python 3.11+): one line per setting; $1 = CTID, default 1051
  python3 - "$T/ct/${1:-1051}/root/.vibe/config.toml" <<'EOF'
import sys, tomllib
d = tomllib.load(open(sys.argv[1], "rb"))
for k, v in d.items():
    if not isinstance(v, list):
        print(f"{k}={v}")
for t in ("providers", "models"):
    for e in d.get(t, []):
        print(t[:-1] + " " + " ".join(f"{k}={e[k]}" for k in sorted(e)))
EOF
}
rm -f "$SM"
out="$(run "$S" up mistral 2>&1)"
check "no secrets: the hint mentions the optional DeepSeek key" grep -q 'add a DEEPSEEK_API_KEY=<key> line' <<<"$out"
printf 'MISTRAL_API_KEY=test-not-real\n' > "$SM"; chmod 600 "$SM"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?; cfg="$(vibe_cfg)"
check_sh "a Mistral key alone: the three default-deny settings and nothing else, as before" '[ $rc -eq 0 ] && [ "$(grep -c . <<<"$cfg")" = 3 ] && [ "$(grep -c "=False$" <<<"$cfg")" = 3 ] && ! grep -q deepseek <<<"$out"'
printf 'MISTRAL_API_KEY=test-not-real\nDEEPSEEK_API_KEY="sk-test_not.real"\n' > "$SM"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?; cfg="$(vibe_cfg)"
check "a DeepSeek key too: up exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -15
check "  ...default-deny kept" grep -qx 'enable_mcp=False' <<<"$cfg"
check "  ...DeepSeek's OpenAI-compatible API as a provider, its key named, not copied" grep -qx 'provider api_base=https://api.deepseek.com/v1 api_key_env_var=DEEPSEEK_API_KEY api_style=openai backend=generic name=deepseek' <<<"$cfg"
check_sh "  ...deepseek-v4-pro and deepseek-flash, each with DeepSeek's 1M context" '[ "$(grep -c "^model " <<<"$cfg")" = 2 ] && grep -qx "model alias=deepseek-v4-pro max_context_length=1000000 name=deepseek-v4-pro provider=deepseek" <<<"$cfg" && grep -qx "model alias=deepseek-flash max_context_length=1000000 name=deepseek-flash provider=deepseek" <<<"$cfg"'
check_sh "  ...Vibe keeps its own default model; the build says what /model lists" '! grep -q "^active_model=" <<<"$cfg" && grep -q "deepseek: Vibe lists deepseek-v4-pro and deepseek-flash under /model$" <<<"$out"'
check_sh "  ...both keys reach /root/.vibe/.env, never config.toml or a command line" 'grep -q "^DEEPSEEK_API_KEY=" "$T/ct/1051/root/.vibe/.env" && grep -q "^MISTRAL_API_KEY=" "$T/ct/1051/root/.vibe/.env" && ! grep -qE "sk-test_not|test-not-real" "$T/ct/1051/root/.vibe/config.toml" "$T/calls.log"'
printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$SM"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?; cfg="$(vibe_cfg)"
check_sh "a DeepSeek key alone: Vibe starts on deepseek-v4-pro, so it never asks for a Mistral sign-in" '[ $rc -eq 0 ] && grep -qx "active_model=deepseek-v4-pro" <<<"$cfg" && grep -q "it starts on deepseek-v4-pro" <<<"$out"'
printf 'MISTRAL_API_KEY=test-not-real\nDEEPSEEK_API_KEY=sk-test_not.real\n' > "$SM"
printf 'VIBE_MODEL=deepseek-flash\n' > "$T/state/mistral/config.env"; chmod 600 "$T/state/mistral/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?; cfg="$(vibe_cfg)"
check_sh "VIBE_MODEL in config.env picks the model Vibe starts on" '[ $rc -eq 0 ] && grep -qx "active_model=deepseek-flash" <<<"$cfg"'
printf 'VIBE_MODEL=x" enable_mcp = true #\n' > "$T/state/mistral/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "  ...a value that could end the TOML string is refused" '[ $rc -ne 0 ] && grep -q "invalid VIBE_MODEL" <<<"$out"'
rm -f "$T/state/mistral/config.env"
out="$(run AGENT_HARDEN=off FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?; cfg="$(vibe_cfg)"
check_sh "AGENT_HARDEN=off: the DeepSeek models are still written, without the default-deny settings" '[ $rc -eq 0 ] && grep -q "^provider .*name=deepseek$" <<<"$cfg" && [ "$(grep -c "^model " <<<"$cfg")" = 2 ] && ! grep -q "^enable_" <<<"$cfg" && grep -q "AGENT_HARDEN=off - skipping" <<<"$out"'
printf 'MISTRAL_API_KEY=test-not-real\n' > "$SM"
out="$(run AGENT_HARDEN=off FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "  ...and with nothing to set, no config.toml at all, as before" '[ $rc -eq 0 ] && [ ! -e "$T/ct/1051/root/.vibe/config.toml" ]'

echo "== built-in: Mistral Vibe on DeepSeek (vibedeepseek)"
fresh
out="$(run "$S" agents 2>&1)"
check "vibedeepseek is built in (CT 1057)" grep -q 'vibedeepseek *CT 1057 *Mistral Vibe on DeepSeek' <<<"$out"
out="$(run "$S" up vibedeepseek 2>&1)"; rc=$?
check "up vibedeepseek without secrets exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check_sh "  ...with the DeepSeek Platform hint" 'grep -q "platform.deepseek.com/api_keys" <<<"$out" && grep -q "DEEPSEEK_API_KEY=" <<<"$out"'
P="$T/ct/1057/root/provision-base.sh"
check_sh "  ...own CT and hostname, Vibe's installer, verify" 'grep -q "^hostname: ai-sandbox-vibedeepseek$" "$T/conf/1057.conf" && grep -q "mistral.ai/vibe/install.sh" "$P" && [ "$(tail -n1 "$P")" = "vibe --version" ]'
mkdir -p "$T/state/vibedeepseek"; SV="$T/state/vibedeepseek/secrets.env"
printf 'DEEPSEEK_API_KEY="sk-test_not.real"\n' > "$SV"; chmod 600 "$SV"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up vibedeepseek 2>&1)"; rc=$?; cfg="$(vibe_cfg 1057)"
check "a DeepSeek key: up exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -15
check_sh "  ...Vibe starts on deepseek-v4-pro, with DeepSeek's provider and both models" 'grep -qx "active_model=deepseek-v4-pro" <<<"$cfg" && grep -qx "provider api_base=https://api.deepseek.com/v1 api_key_env_var=DEEPSEEK_API_KEY api_style=openai backend=generic name=deepseek" <<<"$cfg" && [ "$(grep -c "^model .*provider=deepseek$" <<<"$cfg")" = 2 ]'
check_sh "  ...the same default-deny settings as mistral" 'grep -qx "enable_connectors=False" <<<"$cfg" && grep -qx "enable_mcp=False" <<<"$cfg" && grep -qx "enable_auto_approve=False" <<<"$cfg"'
check_sh "  ...the key reaches /root/.vibe/.env, never config.toml or a command line" 'grep -q "^DEEPSEEK_API_KEY=" "$T/ct/1057/root/.vibe/.env" && ! grep -q "sk-test_not" "$T/ct/1057/root/.vibe/config.toml" "$T/calls.log"'
printf 'DEEPSEEK_API_KEY=sk-test_not.real\nMISTRAL_API_KEY=test-not-real\n' > "$SV"
out="$(run FORCE=1 RESCUE=0 "$S" up vibedeepseek 2>&1)"; rc=$?; cfg="$(vibe_cfg 1057)"
check_sh "a Mistral key as well: it still starts on deepseek-v4-pro" '[ $rc -eq 0 ] && grep -qx "active_model=deepseek-v4-pro" <<<"$cfg"'
printf 'VIBE_MODEL=deepseek-flash\n' > "$T/state/vibedeepseek/config.env"; chmod 600 "$T/state/vibedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up vibedeepseek 2>&1)"; rc=$?; cfg="$(vibe_cfg 1057)"
check_sh "VIBE_MODEL in its config.env picks the start model" '[ $rc -eq 0 ] && grep -qx "active_model=deepseek-flash" <<<"$cfg"'
rm -f "$T/state/vibedeepseek/config.env"
printf 'MISTRAL_API_KEY=test-not-real\n' > "$SV"
out="$(run FORCE=1 RESCUE=0 "$S" up vibedeepseek 2>&1)"; rc=$?
check_sh "a secrets file without DEEPSEEK_API_KEY fails clearly" '[ $rc -ne 0 ] && grep -q "no DEEPSEEK_API_KEY line" <<<"$out"'
printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$SV"
out="$(run AGENT_HARDEN=off FORCE=1 RESCUE=0 "$S" up vibedeepseek 2>&1)"; rc=$?; cfg="$(vibe_cfg 1057)"
check_sh "AGENT_HARDEN=off: still starts on DeepSeek, without the default-deny settings" '[ $rc -eq 0 ] && grep -qx "active_model=deepseek-v4-pro" <<<"$cfg" && [ "$(grep -c "^model " <<<"$cfg")" = 2 ] && ! grep -q "^enable_" <<<"$cfg"'
out="$(run "$S" export vibedeepseek 2>&1)"
check "export suggests the Vibe VS Code extension" grep -q 'mistralai.mistral-vibe-code' <<<"$out"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
G="$T/ran/1048/provision-base.sh"
check_sh "bake with mistral + vibedeepseek installs Vibe once" '[ $rc -eq 0 ] && [ "$(grep -c "mistral.ai/vibe/install.sh" "$G")" = 1 ] && [ "$(grep -c "^vibe --version$" "$G")" = 2 ]'

echo "== DeepSeek key check: a refused key is a warning in the build output"
fresh
mkdir -p "$T/state/deepseek"; SD="$T/state/deepseek/secrets.env"
printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$SD"; chmod 600 "$SD"
out="$(run MOCK_DEEPSEEK=401 FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check "a refused key: up still exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check_sh "  ...a warning names the agent and the fix" 'grep -q "^warning: DeepSeek rejected DEEPSEEK_API_KEY (HTTP 401), so Claude Code on DeepSeek will not work until it is replaced:$" <<<"$out" && grep -qF ".\ai-sandbox.ps1 secret deepseek -Name DEEPSEEK_API_KEY on the desktop (or edit $SD here), then up again" <<<"$out"'
check_sh "  ...said again as the last thing, after sandbox ready" '[ "$(grep -c "^warning: DeepSeek rejected" <<<"$out")" = 2 ] && [ "$(grep -n "^warning: DeepSeek rejected" <<<"$out" | tail -n1 | cut -d: -f1)" -gt "$(grep -n "^sandbox ready\.$" <<<"$out" | cut -d: -f1)" ]'
check_sh "  ...and the sandbox is still built with that key" 'python3 -c "import json,sys; assert json.load(open(sys.argv[1]))[\"env\"][\"ANTHROPIC_AUTH_TOKEN\"]==\"sk-test_not.real\"" "$T/ct/1055/root/.claude/settings.json"'
out="$(run MOCK_DEEPSEEK=200-broke FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "an account that cannot pay: a warning to top it up" '[ $rc -eq 0 ] && grep -q "^warning: DeepSeek accepts DEEPSEEK_API_KEY, but says its balance cannot pay for requests" <<<"$out"'
out="$(run MOCK_DEEPSEEK=000 FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "no answer from DeepSeek: a note, no warning, and the build goes on" '[ $rc -eq 0 ] && grep -q "^note: could not check DEEPSEEK_API_KEY: no answer from api.deepseek.com" <<<"$out" && ! grep -q "^warning: DeepSeek" <<<"$out" && grep -q "^sandbox ready\.$" <<<"$out"'
out="$(run MOCK_DEEPSEEK=503 FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "  ...and an error status is named" '[ $rc -eq 0 ] && grep -q "api.deepseek.com answered HTTP 503; the build goes on" <<<"$out"'
printf 'DEEPSEEK_KEY_CHECK=off\n' > "$T/state/deepseek/config.env"; chmod 600 "$T/state/deepseek/config.env"
: > "$T/calls.log"
out="$(run MOCK_DEEPSEEK=401 FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "DEEPSEEK_KEY_CHECK=off in config.env: DeepSeek is not asked, nothing is said" '[ $rc -eq 0 ] && calls_lack "^curl " && ! grep -qE "^(warning: DeepSeek|key check:|note: could not check)" <<<"$out"'
printf 'DEEPSEEK_KEY_CHECK=of\n' > "$T/state/deepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up deepseek 2>&1)"; rc=$?
check_sh "  ...and a typo in it is refused, as for any on/off setting" '[ $rc -ne 0 ] && grep -q "invalid DEEPSEEK_KEY_CHECK=.of. (expected .on. or .off.)" <<<"$out"'
rm -f "$T/state/deepseek/config.env"
mkdir -p "$T/state/vibedeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/vibedeepseek/secrets.env"; chmod 600 "$T/state/vibedeepseek/secrets.env"
out="$(run MOCK_DEEPSEEK=401 FORCE=1 RESCUE=0 "$S" up vibedeepseek 2>&1)"; rc=$?
check_sh "vibedeepseek: the same warning, for Vibe on DeepSeek" '[ $rc -eq 0 ] && grep -q "so Mistral Vibe on DeepSeek will not work until it is replaced:$" <<<"$out" && grep -qF "secret vibedeepseek -Name DEEPSEEK_API_KEY" <<<"$out"'
run FORCE=1 RESCUE=0 "$S" down vibedeepseek >/dev/null 2>&1
mkdir -p "$T/locked"; touch "$T/locked/1057"
MOCK_DEEPSEEK=401 gui_hook 1057 pre-start >/dev/null
touch "$T/run/1057"
out="$(MOCK_DEEPSEEK=401 gui_hook 1057 post-start)"; rc=$?
rm -f "$T/locked/1057"
check_sh "  ...and a GUI Start says it again after ready via GUI" '[ $rc -eq 0 ] && grep -q "vibedeepseek sandbox ready via GUI" <<<"$out" && [ "$(grep -n "^warning: DeepSeek rejected" <<<"$out" | tail -n1 | cut -d: -f1)" -gt "$(grep -n "sandbox ready via GUI" <<<"$out" | cut -d: -f1)" ]'
mkdir -p "$T/state/mistral"; printf 'MISTRAL_API_KEY=test-not-real\nDEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/mistral/secrets.env"; chmod 600 "$T/state/mistral/secrets.env"
out="$(run MOCK_DEEPSEEK=401 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "mistral with a DeepSeek key: the warning is about DeepSeek's models only" '[ $rc -eq 0 ] && grep -q "so DeepSeek.s models in Vibe will not work until it is replaced:$" <<<"$out" && grep -qF "secret mistral -Name DEEPSEEK_API_KEY" <<<"$out"'
printf 'MISTRAL_API_KEY=test-not-real\n' > "$T/state/mistral/secrets.env"
: > "$T/calls.log"
out="$(run MOCK_DEEPSEEK=401 FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "  ...and without one, DeepSeek is never asked" '[ $rc -eq 0 ] && calls_lack "^curl " && ! grep -qE "^(warning: DeepSeek|key check:)" <<<"$out"'

echo "== example drop-in: OpenCode on DeepSeek"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
OC="$(cd "$HERE/../.." && pwd)/examples/profiles/opencode.sh"
dropin opencode < "$OC"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the opencode drop-in loads (CT 1056) beside the built-ins" '[ $rc -eq 0 ] && grep -q "opencode *CT 1056 *OpenCode on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
out="$(run "$S" up opencode 2>&1)"; rc=$?
check "up opencode without secrets exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
check_sh "  ...with the DeepSeek Platform hint" 'grep -q "platform.deepseek.com/api_keys" <<<"$out" && grep -q "DEEPSEEK_API_KEY=" <<<"$out"'
P="$T/ct/1056/root/provision-base.sh"
check_sh "  ...own CT and hostname, npm install of @opencode/cli, verify" 'grep -q "^hostname: ai-sandbox-opencode$" "$T/conf/1056.conf" && grep -q "npm install -g --no-fund --no-audit @opencode/cli" "$P" && [ "$(tail -n1 "$P")" = "opencode --version" ]'
M="$T/ct/1056/etc/opencode/opencode.json"
check_sh "  ...system config (444): no update, no pairing, shell/edit ask, MCP/plugins/cloud denied" '[ "$(stat -c %a "$M")" = 444 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); p={(s[\"action\"],s[\"resource\"],s[\"effect\"]) for s in d[\"policies\"]}
assert d[\"update\"]==\"disable\"
assert {(\"experimental.server.pair\",\"*\",\"deny\"),(\"mcp.use\",\"*\",\"deny\"),(\"plugin.use\",\"*\",\"deny\"),(\"provider.use\",\"opencode\",\"deny\"),(\"integration.use\",\"opencode\",\"deny\"),(\"experimental.permission.save\",\"*\",\"deny\"),(\"experimental.tool.auto\",\"shell:*\",\"deny\")} <= p
assert {(r[\"action\"],r[\"effect\"]) for r in d[\"permissions\"]}=={(\"shell\",\"ask\"),(\"edit\",\"ask\")}" "$M"'
out="$(run AGENT_MCP=on AGENT_CONNECTORS=on AGENT_AUTO_APPROVE=on FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"
check_sh "  ...everything on: valid JSON with only the always-on pairing deny" 'python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert [s[\"action\"] for s in d[\"policies\"]]==[\"experimental.server.pair\"] and \"permissions\" not in d" "$M"'
mkdir -p "$T/state/opencode"; printf 'DEEPSEEK_API_KEY="sk-test_not.real"\n' > "$T/state/opencode/secrets.env"; chmod 600 "$T/state/opencode/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
U="$T/ct/1056/root/.config/opencode/opencode.json"
check_sh "key -> user config (600): DeepSeek provider, OpenAI-compatible endpoint, default model" '[ $rc -eq 0 ] && [ "$(stat -c %a "$U")" = 600 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); p=d[\"providers\"][\"deepseek\"]
assert p[\"package\"]==\"@opencode/ai/providers/openai-compatible\" and p[\"settings\"]=={\"baseURL\":\"https://api.deepseek.com/v1\",\"apiKey\":\"sk-test_not.real\"}
assert set(p[\"models\"])=={\"deepseek-v4-pro\",\"deepseek-flash\"} and d[\"model\"]==\"deepseek/deepseek-v4-pro\"" "$U"'
check "  ...and the key never appears on a command line" bash -c '! grep -q "sk-test_not" "$1"' _ "$T/calls.log"
check "  ...and DeepSeek accepts it (the shared key check)" grep -q '^key check: DeepSeek accepts DEEPSEEK_API_KEY$' <<<"$out"
out="$(run MOCK_DEEPSEEK=401 FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "  ...a refused key is a warning about DeepSeek's models in OpenCode" '[ $rc -eq 0 ] && grep -q "so DeepSeek.s models in OpenCode will not work until it is replaced:$" <<<"$out" && grep -qF "secret opencode -Name DEEPSEEK_API_KEY" <<<"$out"'
printf 'OPENCODE_MODEL=deepseek/deepseek-flash\n' > "$T/state/opencode/config.env"; chmod 600 "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "OPENCODE_MODEL in config.env sets the default model" '[ $rc -eq 0 ] && python3 -c "import json,sys; assert json.load(open(sys.argv[1]))[\"model\"]==\"deepseek/deepseek-flash\"" "$U"'
printf 'OPENCODE_MODEL=x/y","model":"evil\n' > "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "a model that could break the JSON is refused" '[ $rc -ne 0 ] && grep -q "invalid OPENCODE_MODEL" <<<"$out"'
rm -f "$T/state/opencode/config.env"
printf 'DEEPSEEK_API_KEY=sk-x$(touch %s/pwned)\n' "$T" > "$T/state/opencode/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "a key with shell metacharacters is refused, never executed" '[ $rc -ne 0 ] && grep -q "has characters a key never contains" <<<"$out" && [ ! -e "$T/pwned" ]'
# --- optional local llama-server (LOCAL_LLM_URL)
printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/opencode/secrets.env"
printf 'LOCAL_LLM_URL=http://192.168.3.50:8080/v1\n' > "$T/state/opencode/config.env"; chmod 600 "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "LOCAL_LLM_URL adds a local provider beside DeepSeek; DeepSeek stays the default" '[ $rc -eq 0 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); l=d[\"providers\"][\"local\"]
assert set(d[\"providers\"])=={\"deepseek\",\"local\"} and d[\"model\"]==\"deepseek/deepseek-v4-pro\"
assert l[\"package\"]==\"@opencode/ai/providers/openai-compatible\" and l[\"settings\"][\"baseURL\"]==\"http://192.168.3.50:8080/v1\" and list(l[\"models\"])==[\"local-model\"]" "$U"'
check_sh "  ...and warns that lan-block drops the LAN address, naming a one-port EGRESS_ALLOW fix" 'grep -q "EGRESS_POLICY=lan-block drops traffic to 192.168.3.50 port 8080" <<<"$out" && grep -q "add EGRESS_ALLOW=192.168.3.50:8080 to .*/opencode/config.env" <<<"$out"'
printf 'LOCAL_LLM_URL=http://192.168.3.50:8080/v1\nEGRESS_ALLOW=192.168.3.0/24\n' > "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "  ...no warning once EGRESS_ALLOW covers it (CIDR)" '[ $rc -eq 0 ] && ! grep -q "drops traffic to" <<<"$out"'
printf 'LOCAL_LLM_URL=http://192.168.3.50:8080/v1\nEGRESS_ALLOW=192.168.3.50:8080\n' > "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "  ...no warning when EGRESS_ALLOW opens just that port" '[ $rc -eq 0 ] && ! grep -q "drops traffic to" <<<"$out"'
printf 'LOCAL_LLM_URL=http://192.168.3.50:8080/v1\nEGRESS_ALLOW=192.168.3.50:9090,192.168.3.50:8080/udp\n' > "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "  ...but still warns when the entries open another port, or UDP only" '[ $rc -eq 0 ] && grep -q "drops traffic to 192.168.3.50 port 8080" <<<"$out"'
printf 'LOCAL_LLM_URL=http://192.168.3.50/v1\n' > "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "  ...a URL without a port means port 80" 'grep -q "add EGRESS_ALLOW=192.168.3.50:80 to" <<<"$out"'
: > "$T/state/opencode/secrets.env"
printf 'LOCAL_LLM_URL=http://192.168.3.50:8080/v1\nLOCAL_LLM_MODEL=qwen3-coder\nEGRESS_ALLOW=192.168.3.50\n' > "$T/state/opencode/config.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "local only: an empty secrets.env and LOCAL_LLM_URL make the local model the default" '[ $rc -eq 0 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert set(d[\"providers\"])=={\"local\"} and d[\"model\"]==\"local/qwen3-coder\"" "$U"'
check "  ...and with no DeepSeek key, DeepSeek is never asked" calls_lack '^curl '
printf 'LOCAL_LLM_URL=http://localhost:8080/v1\n' > "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "localhost is refused: inside the CT it is the sandbox itself" '[ $rc -ne 0 ] && grep -q "points at the sandbox itself" <<<"$out"'
printf 'LOCAL_LLM_URL=http://x/v1","model":"evil\n' > "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "a URL that could break the JSON is refused" '[ $rc -ne 0 ] && grep -q "invalid LOCAL_LLM_URL" <<<"$out"'
rm -f "$T/state/opencode/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up opencode 2>&1)"; rc=$?
check_sh "no key and no LOCAL_LLM_URL fails clearly" '[ $rc -ne 0 ] && grep -q "no DEEPSEEK_API_KEY line" <<<"$out"'
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes opencode and never bakes its credential" '[ $rc -eq 0 ] && grep -q "agents=claude,deepseek,gemini,mistral,opencode,vibedeepseek$" "$T/state/golden/stamp" && grep -q "@opencode/cli" "$T/ran/1048/provision-base.sh" && [ ! -e "$T/ct/1048/root/.config/opencode/opencode.json" ]'
rm -f "$PD"/*.sh

echo "== example drop-in: Codex CLI on DeepSeek (codexdeepseek)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
CX="$(cd "$HERE/../.." && pwd)/examples/profiles/codexdeepseek.sh"
dropin codexdeepseek < "$CX"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the codexdeepseek drop-in loads (CT 1058) beside the built-ins" '[ $rc -eq 0 ] && grep -q "codexdeepseek *CT 1058 *OpenAI Codex CLI on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
mkdir -p "$T/state/codexdeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/codexdeepseek/secrets.env"; chmod 600 "$T/state/codexdeepseek/secrets.env"
: > "$T/calls.log"
out="$(run "$S" up codexdeepseek 2>&1)"; rc=$?
check "up codexdeepseek exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1058/root/provision-base.sh"
check_sh "  ...own CT and hostname, Codex and bubblewrap installed, verify" 'grep -q "^hostname: ai-sandbox-codexdeepseek$" "$T/conf/1058.conf" && grep -q "npm install -g --no-fund --no-audit @openai/codex" "$P" && grep -q "bubblewrap" "$P" && [ "$(tail -n1 "$P")" = "codex --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
CF="$T/ct/1058/root/.codex/config.toml"
check_sh "  ...config.toml (600): DeepSeek over the Responses API, the key as bearer token, web search off" '[ "$(stat -c %a "$CF")" = 600 ] && python3 -c "
import tomllib,sys; d=tomllib.load(open(sys.argv[1],\"rb\")); p=d[\"model_providers\"][\"deepseek\"]
assert d[\"model\"]==\"deepseek-v4-pro\" and d[\"model_provider\"]==\"deepseek\" and d[\"web_search\"]==\"disabled\" and d[\"model_catalog_json\"]==\"/root/.codex/models.json\"
assert p[\"base_url\"]==\"https://api.deepseek.com/\" and p[\"wire_api\"]==\"responses\" and p[\"experimental_bearer_token\"]==\"sk-test_not.real\"" "$CF"'
check_sh "  ...DeepSeek's model catalog, copied out of its setup script (never run)" 'python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); assert [m[\"slug\"] for m in d[\"models\"]]==[\"deepseek-flash\",\"deepseek-v4-pro\"]" "$T/ct/1058/root/.codex/models.json" && grep -q "^curl .*https://cdn.deepseek.com/api-docs/codex-deepseek-setup-en.sh" "$T/calls.log"'
check_sh "  ...the key never on a command line, and DeepSeek accepts it" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
# shellcheck disable=SC2034  # used inside check_sh strings
R="$T/ct/1058/etc/codex/requirements.toml"
check_sh "  ...requirements.toml (444): no never/danger-full-access, empty mcp_servers" '[ "$(stat -c %a "$R")" = 444 ] && python3 -c "import tomllib,sys; d=tomllib.load(open(sys.argv[1],\"rb\")); assert d[\"allowed_approval_policies\"]==[\"untrusted\",\"on-request\"] and d[\"allowed_sandbox_modes\"]==[\"read-only\",\"workspace-write\"] and d[\"mcp_servers\"]=={}" "$R"'
out="$(run MOCK_CODEX_SETUP=000 FORCE=1 RESCUE=0 "$S" up codexdeepseek 2>&1)"; rc=$?
check_sh "no catalog (DeepSeek's CDN does not answer): a note, and config.toml leaves it out" '[ $rc -eq 0 ] && grep -q "^note: could not copy DeepSeek.s model catalog for Codex" <<<"$out" && ! grep -q "model_catalog_json" "$CF" && grep -q "^wire_api = \"responses\"$" "$CF"'
out="$(run MOCK_CODEX_SETUP=nomarker FORCE=1 RESCUE=0 "$S" up codexdeepseek 2>&1)"; rc=$?
check_sh "  ...nor when the catalog has moved out of the setup script" '[ $rc -eq 0 ] && grep -q "^note: could not copy DeepSeek.s model catalog" <<<"$out" && ! grep -q "model_catalog_json" "$CF"'
printf 'CODEX_MODEL=deepseek-flash\n' > "$T/state/codexdeepseek/config.env"; chmod 600 "$T/state/codexdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up codexdeepseek 2>&1)"; rc=$?
check_sh "CODEX_MODEL picks the default model" '[ $rc -eq 0 ] && grep -q "^model = \"deepseek-flash\"$" "$CF"'
printf 'CODEX_MODEL=x"\n' > "$T/state/codexdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up codexdeepseek 2>&1)"; rc=$?
check_sh "  ...and one that could break the TOML is refused" '[ $rc -ne 0 ] && grep -q "invalid CODEX_MODEL" <<<"$out"'
rm -f "$T/state/codexdeepseek/config.env"
printf 'DEEPSEEK_API_KEY=sk-x"y\n' > "$T/state/codexdeepseek/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up codexdeepseek 2>&1)"; rc=$?
check_sh "a key with characters a key never contains is refused" '[ $rc -ne 0 ] && grep -q "has characters a key never contains" <<<"$out"'
dropin codex < "$(cd "$HERE/../.." && pwd)/examples/profiles/codex.sh"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
G="$T/ran/1048/provision-base.sh"
check_sh "bake with codex + codexdeepseek installs Codex once and never bakes the key" '[ $rc -eq 0 ] && grep -q "agents=claude,codex,codexdeepseek,deepseek,gemini,mistral,vibedeepseek$" "$T/state/golden/stamp" && [ "$(grep -c "@openai/codex" "$G")" = 1 ] && [ "$(grep -c "^codex --version$" "$G")" = 2 ] && [ ! -e "$T/ct/1048/root/.codex/config.toml" ]'
rm -f "$PD"/*.sh

echo "== example drop-in: Crush on DeepSeek (crushdeepseek)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin crushdeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/crushdeepseek.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the crushdeepseek drop-in loads (CT 1059) beside the built-ins" '[ $rc -eq 0 ] && grep -q "crushdeepseek *CT 1059 *Crush on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
out="$(run "$S" up crushdeepseek 2>&1)"; rc=$?
check_sh "up crushdeepseek without a key: exits 0 with the DeepSeek Platform hint" '[ $rc -eq 0 ] && grep -q "platform.deepseek.com/api_keys" <<<"$out"'
mkdir -p "$T/state/crushdeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/crushdeepseek/secrets.env"; chmod 600 "$T/state/crushdeepseek/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up crushdeepseek 2>&1)"; rc=$?
check "up crushdeepseek with a key exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1059/root/provision-base.sh"
check_sh "  ...own CT and hostname, npm install of @charmland/crush, verify" 'grep -q "^hostname: ai-sandbox-crushdeepseek$" "$T/conf/1059.conf" && grep -q "npm install -g --no-fund --no-audit @charmland/crush" "$P" && [ "$(tail -n1 "$P")" = "crush --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
CJ="$T/ct/1059/root/.config/crush/crush.json"
check_sh "  ...crush.json (600): the key on the built-in deepseek provider, v4-pro large, flash small" '[ "$(stat -c %a "$CJ")" = 600 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d[\"providers\"]=={\"deepseek\":{\"api_key\":\"sk-test_not.real\"}}
assert d[\"models\"]=={\"large\":{\"provider\":\"deepseek\",\"model\":\"deepseek-v4-pro\"},\"small\":{\"provider\":\"deepseek\",\"model\":\"deepseek-flash\"}}
assert \"env\" not in d" "$CJ"'
check_sh "  ...the key never on a command line, and DeepSeek accepts it" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
# shellcheck disable=SC2034  # used inside check_sh strings
CP="$T/ct/1059/etc/crush/crush.json"
check_sh "  ...system config (444): no metrics, Hyper off, no yolo" '[ "$(stat -c %a "$CP")" = 444 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d[\"options\"]=={\"disable_metrics\":True} and d[\"providers\"]=={\"hyper\":{\"disable\":True}}" "$CP"'
out="$(run AGENT_AUTO_APPROVE=on AGENT_CONNECTORS=on FORCE=1 RESCUE=0 "$S" up crushdeepseek 2>&1)"; rc=$?
check_sh "  ...auto-approve and connectors on: yolo by default, Hyper left alone" '[ $rc -eq 0 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d[\"options\"]=={\"disable_metrics\":True,\"default_mode\":\"yolo\"} and \"providers\" not in d" "$CP"'
printf 'CRUSH_MODEL=deepseek-flash\n' > "$T/state/crushdeepseek/config.env"; chmod 600 "$T/state/crushdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up crushdeepseek 2>&1)"; rc=$?
check_sh "CRUSH_MODEL picks the large model" '[ $rc -eq 0 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); assert d[\"models\"][\"large\"][\"model\"]==\"deepseek-flash\"" "$CJ"'
printf 'CRUSH_MODEL=$(id)\n' > "$T/state/crushdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up crushdeepseek 2>&1)"; rc=$?
check_sh "  ...and one Crush would expand as a command is refused" '[ $rc -ne 0 ] && grep -q "invalid CRUSH_MODEL" <<<"$out"'
rm -f "$T/state/crushdeepseek/config.env"
printf 'DEEPSEEK_API_KEY=sk-$HOME\n' > "$T/state/crushdeepseek/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up crushdeepseek 2>&1)"; rc=$?
check_sh "a key Crush would expand (\$VAR) is refused" '[ $rc -ne 0 ] && grep -q "has characters a key never contains" <<<"$out"'
printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/crushdeepseek/secrets.env"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes crushdeepseek and never bakes its key" '[ $rc -eq 0 ] && grep -q "agents=claude,crushdeepseek,deepseek,gemini,mistral,vibedeepseek$" "$T/state/golden/stamp" && grep -q "@charmland/crush" "$T/ran/1048/provision-base.sh" && [ ! -e "$T/ct/1048/root/.config/crush/crush.json" ]'
rm -f "$PD"/*.sh

echo "== example drop-in: GitHub Copilot CLI on DeepSeek (copilotdeepseek)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin copilotdeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/copilotdeepseek.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the copilotdeepseek drop-in loads (CT 1060) beside the built-ins" '[ $rc -eq 0 ] && grep -q "copilotdeepseek *CT 1060 *GitHub Copilot CLI on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
out="$(run "$S" up copilotdeepseek 2>&1)"; rc=$?
check_sh "up copilotdeepseek without a key: exits 0 with the DeepSeek Platform hint" '[ $rc -eq 0 ] && grep -q "platform.deepseek.com/api_keys" <<<"$out"'
mkdir -p "$T/state/copilotdeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/copilotdeepseek/secrets.env"; chmod 600 "$T/state/copilotdeepseek/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up copilotdeepseek 2>&1)"; rc=$?
check "up copilotdeepseek with a key exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1060/root/provision-base.sh"
check_sh "  ...own CT and hostname, npm install of @github/copilot, verify" 'grep -q "^hostname: ai-sandbox-copilotdeepseek$" "$T/conf/1060.conf" && grep -q "npm install -g --no-fund --no-audit @github/copilot" "$P" && [ "$(tail -n1 "$P")" = "copilot --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
PJ="$T/ct/1060/root/.copilot/providers.json"
check_sh "  ...providers.json (600): DeepSeek as an OpenAI-compatible provider, two models, 1M context" '[ "$(stat -c %a "$PJ")" = 600 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d[\"providers\"]==[{\"name\":\"deepseek\",\"type\":\"openai\",\"baseUrl\":\"https://api.deepseek.com/v1\",\"apiKey\":\"sk-test_not.real\"}]
assert [m[\"id\"] for m in d[\"models\"]]==[\"deepseek-v4-pro\",\"deepseek-flash\"]
for m in d[\"models\"]:
    assert m[\"provider\"]==\"deepseek\" and (m[\"maxContextWindowTokens\"],m[\"maxPromptTokens\"],m[\"maxOutputTokens\"])==(1000000,872000,128000)
    assert m[\"capabilities\"]=={\"supports\":{\"toolCalls\":True,\"streaming\":True}}" "$PJ"'
check_sh "  ...settings.json makes deepseek/deepseek-v4-pro the default" 'python3 -c "
import json,sys; assert json.load(open(sys.argv[1]))=={\"model\":\"deepseek/deepseek-v4-pro\"}" "$T/ct/1060/root/.copilot/settings.json"'
check_sh "  ...the key never on a command line, and DeepSeek accepts it" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
# shellcheck disable=SC2034  # used inside check_sh strings
MS="$T/ct/1060/etc/github-copilot/managed-settings.json"
check_sh "  ...managed settings (444): no bypass modes, no MCP servers, no remote control" '[ "$(stat -c %a "$MS")" = 444 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d=={\"permissions\":{\"disableBypassPermissionsMode\":True},\"allowedMcpServers\":[],\"remoteControl\":{\"mode\":\"disabled\"}}" "$MS"'
check "  ...and offline mode for every SSH session, in /etc/environment" grep -q '^ *bash COPILOT_OFFLINE=true$' "$T/calls.log"
: > "$T/calls.log"
out="$(run AGENT_AUTO_APPROVE=on AGENT_MCP=on AGENT_CONNECTORS=on FORCE=1 RESCUE=0 "$S" up copilotdeepseek 2>&1)"; rc=$?
check_sh "  ...everything on: an empty managed settings file, and no offline mode" '[ $rc -eq 0 ] && python3 -c "
import json,sys; assert json.load(open(sys.argv[1]))=={}" "$MS" && ! grep -q COPILOT_OFFLINE=true "$T/calls.log"'
# What a profile's policy does to $T/env, an /etc/environment with lines from before
policy_env() {   # $1 = agent, then settings
  local p="$1"; shift
  run AGENT_AUTO_APPROVE=off AGENT_MCP=off AGENT_CONNECTORS=off "$@" bash -c '
    ct_run() { bash -c "${3//=\/etc\/environment/=$MOCK_T/env}" "${@:4}"; }
    ct_push_file() { :; }
    . "$1"; "profile_$2_policy"' bash "$(cd "$HERE/../.." && pwd)/examples/profiles/$p.sh" "$p" >/dev/null 2>&1
}
printf 'LANG=C.UTF-8\nCOPILOT_OFFLINE=false\nCOPILOT_OFFLINE=true\nMY_COPILOT_OFFLINE=x' > "$T/env"
policy_env copilotdeepseek; rc=$?
check_sh "copilotdeepseek: one COPILOT_OFFLINE line, in place of the ones from before (#97)" '[ $rc -eq 0 ] && [ "$(cat "$T/env")" = "$(printf "LANG=C.UTF-8\nMY_COPILOT_OFFLINE=x\nCOPILOT_OFFLINE=true")" ] && [ ! -e "$T/env.tmp" ]'
policy_env copilotdeepseek AGENT_CONNECTORS=on; rc=$?
check_sh "  ...and none once AGENT_CONNECTORS is on" '[ $rc -eq 0 ] && [ "$(cat "$T/env")" = "$(printf "LANG=C.UTF-8\nMY_COPILOT_OFFLINE=x")" ]'
rm -f "$T/env"
policy_env copilotdeepseek; rc=$?
check_sh "  ...also in a container that has no /etc/environment yet" '[ $rc -eq 0 ] && [ "$(cat "$T/env")" = COPILOT_OFFLINE=true ]'
rm -f "$T/env"; mkdir "$T/env"
policy_env copilotdeepseek; rc=$?
check_sh "  ...and one that cannot be read stops the build, and is not replaced" '[ $rc -ne 0 ] && [ -d "$T/env" ]'
rm -rf "$T/env"
printf 'COPILOT_MODEL=deepseek-chat\nDEEPSEEK_CONTEXT_TOKENS=200000\nDEEPSEEK_MAX_OUTPUT_TOKENS=32000\n' > "$T/state/copilotdeepseek/config.env"; chmod 600 "$T/state/copilotdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up copilotdeepseek 2>&1)"; rc=$?
check_sh "COPILOT_MODEL picks the default (added to the model list) and the DeepSeek token limits apply" '[ $rc -eq 0 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); s=json.load(open(sys.argv[2]))
assert [m[\"id\"] for m in d[\"models\"]]==[\"deepseek-v4-pro\",\"deepseek-flash\",\"deepseek-chat\"] and s[\"model\"]==\"deepseek/deepseek-chat\"
assert {(m[\"maxContextWindowTokens\"],m[\"maxPromptTokens\"],m[\"maxOutputTokens\"]) for m in d[\"models\"]}=={(200000,168000,32000)}" "$PJ" "$T/ct/1060/root/.copilot/settings.json"'
printf 'DEEPSEEK_MAX_OUTPUT_TOKENS=1000000\n' > "$T/state/copilotdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up copilotdeepseek 2>&1)"; rc=$?
check_sh "  ...an output limit that leaves no room for the prompt is refused" '[ $rc -ne 0 ] && grep -q "must be below DEEPSEEK_CONTEXT_TOKENS" <<<"$out"'
printf 'COPILOT_MODEL=x"y\n' > "$T/state/copilotdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up copilotdeepseek 2>&1)"; rc=$?
check_sh "  ...and a model id that could break the JSON is refused" '[ $rc -ne 0 ] && grep -q "invalid COPILOT_MODEL" <<<"$out"'
rm -f "$T/state/copilotdeepseek/config.env"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes copilotdeepseek and never bakes its key" '[ $rc -eq 0 ] && grep -q "agents=claude,copilotdeepseek,deepseek,gemini,mistral,vibedeepseek$" "$T/state/golden/stamp" && grep -q "@github/copilot" "$T/ran/1048/provision-base.sh" && [ ! -e "$T/ct/1048/root/.copilot/providers.json" ]'
rm -f "$PD"/*.sh

echo "== example drop-in: Qwen Code on DeepSeek (qwencodedeepseek)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin qwencodedeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/qwencodedeepseek.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the qwencodedeepseek drop-in loads (CT 1061) beside the built-ins" '[ $rc -eq 0 ] && grep -q "qwencodedeepseek *CT 1061 *Qwen Code on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
out="$(run "$S" up qwencodedeepseek 2>&1)"; rc=$?
check_sh "up qwencodedeepseek without a key: exits 0 with the DeepSeek Platform hint" '[ $rc -eq 0 ] && grep -q "platform.deepseek.com/api_keys" <<<"$out"'
mkdir -p "$T/state/qwencodedeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/qwencodedeepseek/secrets.env"; chmod 600 "$T/state/qwencodedeepseek/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up qwencodedeepseek 2>&1)"; rc=$?
check "up qwencodedeepseek with a key exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1061/root/provision-base.sh"
check_sh "  ...own CT and hostname, Node 22+, npm install of @qwen-code/qwen-code, verify" 'grep -q "^hostname: ai-sandbox-qwencodedeepseek$" "$T/conf/1061.conf" && grep -q -- "-lt 22 ]" "$P" && grep -q "npm install -g --no-fund --no-audit @qwen-code/qwen-code" "$P" && [ "$(tail -n1 "$P")" = "qwen --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
QE="$T/ct/1061/root/.qwen/.env"
check_sh "  ...the key in /root/.qwen/.env (600), and nowhere in settings.json" '[ "$(stat -c %a "$QE")" = 600 ] && [ "$(cat "$QE")" = "DEEPSEEK_API_KEY=sk-test_not.real" ] && ! grep -q "sk-test_not" "$T/ct/1061/root/.qwen/settings.json"'
# shellcheck disable=SC2034  # used inside check_sh strings
QS="$T/ct/1061/root/.qwen/settings.json"
check_sh "  ...settings.json: DeepSeek as OpenAI-compatible providers, deepseek-v4-pro by default" 'python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); ps=d[\"modelProviders\"][\"openai\"]
assert [p[\"id\"] for p in ps]==[\"deepseek-v4-pro\",\"deepseek-flash\"]
assert all(p[\"baseUrl\"]==\"https://api.deepseek.com/v1\" and p[\"envKey\"]==\"DEEPSEEK_API_KEY\" for p in ps)
assert d[\"security\"]=={\"auth\":{\"selectedType\":\"openai\"}} and d[\"model\"]=={\"name\":\"deepseek-v4-pro\"}" "$QS"'
check_sh "  ...the key never on a command line, and DeepSeek accepts it" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
# shellcheck disable=SC2034  # used inside check_sh strings
QP="$T/ct/1061/etc/qwen-code/settings.json"
check_sh "  ...system settings (444): no usage stats, approval mode default, no MCP, sign-in locked" '[ "$(stat -c %a "$QP")" = 444 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d=={\"privacy\":{\"usageStatisticsEnabled\":False},\"tools\":{\"approvalMode\":\"default\"},\"mcp\":{\"allowed\":[]},\"security\":{\"auth\":{\"enforcedType\":\"openai\"}}}" "$QP"'
out="$(run AGENT_AUTO_APPROVE=on AGENT_MCP=on AGENT_CONNECTORS=on FORCE=1 RESCUE=0 "$S" up qwencodedeepseek 2>&1)"; rc=$?
check_sh "  ...everything on: yolo approval mode, usage stats still off" '[ $rc -eq 0 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d=={\"privacy\":{\"usageStatisticsEnabled\":False},\"tools\":{\"approvalMode\":\"yolo\"}}" "$QP"'
printf 'QWEN_MODEL=deepseek-chat\n' > "$T/state/qwencodedeepseek/config.env"; chmod 600 "$T/state/qwencodedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up qwencodedeepseek 2>&1)"; rc=$?
check_sh "QWEN_MODEL picks the default and joins the model list" '[ $rc -eq 0 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert [p[\"id\"] for p in d[\"modelProviders\"][\"openai\"]]==[\"deepseek-v4-pro\",\"deepseek-flash\",\"deepseek-chat\"] and d[\"model\"]=={\"name\":\"deepseek-chat\"}" "$QS"'
printf 'QWEN_MODEL=$HOME\n' > "$T/state/qwencodedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up qwencodedeepseek 2>&1)"; rc=$?
check_sh "  ...and one Qwen would expand (\$VAR) is refused" '[ $rc -ne 0 ] && grep -q "invalid QWEN_MODEL" <<<"$out"'
rm -f "$T/state/qwencodedeepseek/config.env"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes qwencodedeepseek and never bakes its key" '[ $rc -eq 0 ] && grep -q "agents=claude,deepseek,gemini,mistral,qwencodedeepseek,vibedeepseek$" "$T/state/golden/stamp" && grep -q "@qwen-code/qwen-code" "$T/ran/1048/provision-base.sh" && [ ! -e "$T/ct/1048/root/.qwen/.env" ]'
rm -f "$PD"/*.sh

echo "== example drop-in: Cline CLI on DeepSeek (clinedeepseek)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin clinedeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/clinedeepseek.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the clinedeepseek drop-in loads (CT 1062) beside the built-ins" '[ $rc -eq 0 ] && grep -q "clinedeepseek *CT 1062 *Cline CLI on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
out="$(run "$S" up clinedeepseek 2>&1)"; rc=$?
check_sh "up clinedeepseek without a key: exits 0 with the DeepSeek Platform hint" '[ $rc -eq 0 ] && grep -q "platform.deepseek.com/api_keys" <<<"$out"'
mkdir -p "$T/state/clinedeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/clinedeepseek/secrets.env"; chmod 600 "$T/state/clinedeepseek/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up clinedeepseek 2>&1)"; rc=$?
check "up clinedeepseek with a key exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1062/root/provision-base.sh"
check_sh "  ...own CT and hostname, npm install of cline, verify" 'grep -q "^hostname: ai-sandbox-clinedeepseek$" "$T/conf/1062.conf" && grep -qx "npm install -g --no-fund --no-audit cline" "$P" && [ "$(tail -n1 "$P")" = "cline --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
CP="$T/ct/1062/root/.cline/data/settings/providers.json"
check_sh "  ...providers.json (600): the key on the built-in deepseek provider, deepseek-v4-pro, timestamped" '[ "$(stat -c %a "$CP")" = 600 ] && python3 -c "
import json,re,sys; d=json.load(open(sys.argv[1])); e=d[\"providers\"][\"deepseek\"]
assert d[\"version\"]==1 and d[\"lastUsedProvider\"]==\"deepseek\" and list(d[\"providers\"])==[\"deepseek\"]
assert e[\"settings\"]=={\"provider\":\"deepseek\",\"apiKey\":\"sk-test_not.real\",\"model\":\"deepseek-v4-pro\"} and e[\"tokenSource\"]==\"manual\"
assert re.fullmatch(r\"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.000Z\", e[\"updatedAt\"])" "$CP"'
check_sh "  ...the key never on a command line, and DeepSeek accepts it" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
# shellcheck disable=SC2034  # used inside check_sh strings
CG="$T/ct/1062/root/.cline/data/settings/global-settings.json"
check_sh "  ...global settings (600): no telemetry, no self-update, ask before acting" '[ "$(stat -c %a "$CG")" = 600 ] && python3 -c "
import json,sys; assert json.load(open(sys.argv[1]))=={\"telemetryOptOut\":True,\"autoUpdateEnabled\":False,\"toolAutoApprove\":False}" "$CG"'
out="$(run AGENT_AUTO_APPROVE=on FORCE=1 RESCUE=0 "$S" up clinedeepseek 2>&1)"; rc=$?
check_sh "  ...AGENT_AUTO_APPROVE=on: Cline approves its own actions, telemetry still off" '[ $rc -eq 0 ] && python3 -c "
import json,sys; assert json.load(open(sys.argv[1]))=={\"telemetryOptOut\":True,\"autoUpdateEnabled\":False,\"toolAutoApprove\":True}" "$CG"'
printf 'CLINE_MODEL=deepseek-flash\n' > "$T/state/clinedeepseek/config.env"; chmod 600 "$T/state/clinedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up clinedeepseek 2>&1)"; rc=$?
check_sh "CLINE_MODEL picks the model" '[ $rc -eq 0 ] && python3 -c "
import json,sys; assert json.load(open(sys.argv[1]))[\"providers\"][\"deepseek\"][\"settings\"][\"model\"]==\"deepseek-flash\"" "$CP"'
printf 'CLINE_MODEL=x"y\n' > "$T/state/clinedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up clinedeepseek 2>&1)"; rc=$?
check_sh "  ...and a model id that could break the JSON is refused" '[ $rc -ne 0 ] && grep -q "invalid CLINE_MODEL" <<<"$out"'
rm -f "$T/state/clinedeepseek/config.env"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes clinedeepseek and never bakes its key" '[ $rc -eq 0 ] && grep -q "agents=claude,clinedeepseek,deepseek,gemini,mistral,vibedeepseek$" "$T/state/golden/stamp" && grep -qx "npm install -g --no-fund --no-audit cline" "$T/ran/1048/provision-base.sh" && [ ! -e "$T/ct/1048/root/.cline/data/settings/providers.json" ]'
rm -f "$PD"/*.sh

echo "== example drop-in: Aider on DeepSeek (aiderdeepseek)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin aiderdeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/aiderdeepseek.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the aiderdeepseek drop-in loads (CT 1063) beside the built-ins" '[ $rc -eq 0 ] && grep -q "aiderdeepseek *CT 1063 *Aider on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
out="$(run "$S" up aiderdeepseek 2>&1)"; rc=$?
check_sh "up aiderdeepseek without a key: exits 0 with the DeepSeek Platform hint" '[ $rc -eq 0 ] && grep -q "platform.deepseek.com/api_keys" <<<"$out"'
mkdir -p "$T/state/aiderdeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/aiderdeepseek/secrets.env"; chmod 600 "$T/state/aiderdeepseek/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up aiderdeepseek 2>&1)"; rc=$?
check "up aiderdeepseek with a key exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1063/root/provision-base.sh"
check_sh "  ...own CT and hostname, uv and aider-chat with its own Python 3.12, verify" 'grep -q "^hostname: ai-sandbox-aiderdeepseek$" "$T/conf/1063.conf" && grep -q "https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin" "$P" && grep -q "uv tool install --no-cache --python 3.12 aider-chat$" "$P" && [ "$(tail -n1 "$P")" = "aider --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
AY="$T/ct/1063/root/.aider.conf.yml"
check_sh "  ...aider.conf.yml (600): deepseek-v4-pro in diff format, flash for commit messages, the key" '[ "$(stat -c %a "$AY")" = 600 ] && [ "$(cat "$AY")" = "$(printf "model: deepseek/deepseek-v4-pro\nweak-model: deepseek/deepseek-flash\nedit-format: diff\napi-key:\n  - deepseek=sk-test_not.real")" ]'
check_sh "  ...the key never on a command line, and DeepSeek accepts it" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
check "  ...no analytics, update check or Playwright offer, in /etc/environment" grep -q '^ *bash AIDER_ANALYTICS_DISABLE=true AIDER_CHECK_UPDATE=false AIDER_DISABLE_PLAYWRIGHT=true$' "$T/calls.log"
: > "$T/calls.log"
out="$(run AGENT_AUTO_APPROVE=on FORCE=1 RESCUE=0 "$S" up aiderdeepseek 2>&1)"; rc=$?
check_sh "  ...AGENT_AUTO_APPROVE=on adds AIDER_YES_ALWAYS=true" '[ $rc -eq 0 ] && grep -q "AIDER_DISABLE_PLAYWRIGHT=true AIDER_YES_ALWAYS=true$" "$T/calls.log"'
printf 'AIDER_YES_ALWAYS=true\nAIDER_CHECK_UPDATE=true\nAIDER_DARK_MODE=true\nAIDER_ANALYTICS_DISABLE=true\n' > "$T/env"
policy_env aiderdeepseek; rc=$?
check_sh "  ...and with it off again, the line from before is gone; other settings stay (#97)" '[ $rc -eq 0 ] && [ "$(cat "$T/env")" = "$(printf "AIDER_DARK_MODE=true\nAIDER_ANALYTICS_DISABLE=true\nAIDER_CHECK_UPDATE=false\nAIDER_DISABLE_PLAYWRIGHT=true")" ]'
policy_env aiderdeepseek; rc=$?
check_sh "  ...once each, however often it runs" '[ $rc -eq 0 ] && [ "$(wc -l < "$T/env")" -eq 4 ]'
printf 'AIDER_MODEL=deepseek/deepseek-flash\n' > "$T/state/aiderdeepseek/config.env"; chmod 600 "$T/state/aiderdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up aiderdeepseek 2>&1)"; rc=$?
check_sh "AIDER_MODEL picks the main model, in Aider's own spelling too" '[ $rc -eq 0 ] && grep -qx "model: deepseek/deepseek-flash" "$AY"'
printf 'AIDER_MODEL=a b\n' > "$T/state/aiderdeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up aiderdeepseek 2>&1)"; rc=$?
check_sh "  ...and a model id that could break the YAML is refused" '[ $rc -ne 0 ] && grep -q "invalid AIDER_MODEL" <<<"$out"'
rm -f "$T/state/aiderdeepseek/config.env"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes aiderdeepseek and never bakes its key" '[ $rc -eq 0 ] && grep -q "agents=aiderdeepseek,claude,deepseek,gemini,mistral,vibedeepseek$" "$T/state/golden/stamp" && grep -q "aider-chat$" "$T/ran/1048/provision-base.sh" && [ ! -e "$T/ct/1048/root/.aider.conf.yml" ]'
rm -f "$PD"/*.sh

echo "== example drop-in: Goose on DeepSeek (goosedeepseek)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin goosedeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/goosedeepseek.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the goosedeepseek drop-in loads (CT 1064) beside the built-ins" '[ $rc -eq 0 ] && grep -q "goosedeepseek *CT 1064 *Goose on DeepSeek" <<<"$out" && grep -q "deepseek *CT 1055" <<<"$out"'
out="$(run "$S" up goosedeepseek 2>&1)"; rc=$?
check_sh "up goosedeepseek without a key: exits 0 with the DeepSeek Platform hint" '[ $rc -eq 0 ] && grep -q "platform.deepseek.com/api_keys" <<<"$out"'
mkdir -p "$T/state/goosedeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/goosedeepseek/secrets.env"; chmod 600 "$T/state/goosedeepseek/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up goosedeepseek 2>&1)"; rc=$?
check "up goosedeepseek with a key exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1064/root/provision-base.sh"
check_sh "  ...own CT and hostname, Goose's install script into /usr/local/bin, verify" 'grep -q "^hostname: ai-sandbox-goosedeepseek$" "$T/conf/1064.conf" && grep -q "command -v bzip2" "$P" && grep -q "aaif-goose/goose/releases/download/stable/download_cli.sh | GOOSE_BIN_DIR=/usr/local/bin CONFIGURE=false bash$" "$P" && [ "$(tail -n1 "$P")" = "goose --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
GC="$T/ct/1064/root/.config/goose"
check_sh "  ...secrets.yaml (600) holds the key" '[ "$(stat -c %a "$GC/secrets.yaml")" = 600 ] && [ "$(cat "$GC/secrets.yaml")" = "DEEPSEEK_API_KEY: sk-test_not.real" ]'
check_sh "  ...custom provider (644): DeepSeek's OpenAI-compatible API, two models, 1M context, thinking kept" '[ "$(stat -c %a "$GC/custom_providers/deepseek.json")" = 644 ] && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert (d[\"name\"],d[\"engine\"],d[\"api_key_env\"],d[\"base_url\"])==(\"deepseek\",\"openai\",\"DEEPSEEK_API_KEY\",\"https://api.deepseek.com\")
assert d[\"models\"]==[{\"name\":\"deepseek-v4-pro\",\"context_limit\":1000000},{\"name\":\"deepseek-flash\",\"context_limit\":1000000}]
assert d[\"supports_streaming\"] is True and d[\"preserves_thinking\"] is True and \"sk-test\" not in json.dumps(d)" "$GC/custom_providers/deepseek.json"'
check_sh "  ...the key never on a command line, and DeepSeek accepts it" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
check_sh "  ...config.yaml (600): DeepSeek, file secrets, no telemetry, smart_approve, extension manager off" '[ "$(stat -c %a "$GC/config.yaml")" = 600 ] && [ "$(cat "$GC/config.yaml")" = "$(printf "GOOSE_PROVIDER: deepseek\nGOOSE_MODEL: deepseek-v4-pro\nGOOSE_DISABLE_KEYRING: true\nGOOSE_TELEMETRY_ENABLED: false\nGOOSE_MODE: smart_approve\nextensions:\n  extensionmanager:\n    enabled: false\n    type: platform\n    name: extensionmanager")" ]'
out="$(run AGENT_AUTO_APPROVE=on AGENT_MCP=on AGENT_CONNECTORS=on FORCE=1 RESCUE=0 "$S" up goosedeepseek 2>&1)"; rc=$?
check_sh "  ...everything on: auto mode and Goose's own extensions, telemetry still off" '[ $rc -eq 0 ] && [ "$(cat "$GC/config.yaml")" = "$(printf "GOOSE_PROVIDER: deepseek\nGOOSE_MODEL: deepseek-v4-pro\nGOOSE_DISABLE_KEYRING: true\nGOOSE_TELEMETRY_ENABLED: false\nGOOSE_MODE: auto")" ]'
printf 'GOOSE_MODEL=deepseek-chat\nDEEPSEEK_CONTEXT_TOKENS=200000\n' > "$T/state/goosedeepseek/config.env"; chmod 600 "$T/state/goosedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up goosedeepseek 2>&1)"; rc=$?
check_sh "GOOSE_MODEL picks the default (added to the provider) and DEEPSEEK_CONTEXT_TOKENS the context size" '[ $rc -eq 0 ] && grep -qx "GOOSE_MODEL: deepseek-chat" "$GC/config.yaml" && python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
assert d[\"models\"]==[{\"name\":m,\"context_limit\":200000} for m in (\"deepseek-v4-pro\",\"deepseek-flash\",\"deepseek-chat\")]" "$GC/custom_providers/deepseek.json"'
printf 'GOOSE_MODEL=x: y\n' > "$T/state/goosedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up goosedeepseek 2>&1)"; rc=$?
check_sh "  ...a model id that could break the YAML is refused" '[ $rc -ne 0 ] && grep -q "invalid GOOSE_MODEL" <<<"$out"'
printf 'DEEPSEEK_CONTEXT_TOKENS=1M\n' > "$T/state/goosedeepseek/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up goosedeepseek 2>&1)"; rc=$?
check_sh "  ...and so is a context size that is not a number" '[ $rc -ne 0 ] && grep -q "invalid DEEPSEEK_CONTEXT_TOKENS" <<<"$out"'
rm -f "$T/state/goosedeepseek/config.env"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake includes goosedeepseek and never bakes its key" '[ $rc -eq 0 ] && grep -q "agents=claude,deepseek,gemini,goosedeepseek,mistral,vibedeepseek$" "$T/state/golden/stamp" && grep -q "download_cli.sh" "$T/ran/1048/provision-base.sh" && [ ! -e "$T/ct/1048/root/.config/goose/secrets.yaml" ]'
rm -f "$PD"/*.sh

echo "== wave 2: SECRETS_FILE & ct_push_stdin (#52), guard_ct tags (#53), drop-ins (#54), goosedeepseek AGENT_HARDEN=off (#55), failed bake stop (#56)"
fresh
# #52: symlink, group-writable, non-root SECRETS_FILE refused; Mistral key chars validated
mkdir -p "$T/state/mistral"
printf 'MISTRAL_API_KEY=test-not-real\n' > "$T/real-secret"; chmod 600 "$T/real-secret"
ln -s "$T/real-secret" "$T/state/mistral/secrets.env"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "symlinked secrets.env is refused (#52)" '[ $rc -ne 0 ] && grep -q "refusing .*secrets.env: a symlink" <<<"$out"'
rm -f "$T/state/mistral/secrets.env"
ln -s "$T/does-not-exist" "$T/state/mistral/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "dangling symlink secrets.env is refused (#52)" '[ $rc -ne 0 ] && grep -q "refusing .*secrets.env: a symlink" <<<"$out"'
rm -f "$T/state/mistral/secrets.env"
printf 'MISTRAL_API_KEY=test-not-real\n' > "$T/state/mistral/secrets.env"; chmod 664 "$T/state/mistral/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "group-writable secrets.env is refused (#52)" '[ $rc -ne 0 ] && grep -q "refusing .*secrets.env: group/other-writable" <<<"$out"'
chmod 600 "$T/state/mistral/secrets.env"; chown 65534 "$T/state/mistral/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "non-root-owned secrets.env is refused (#52)" '[ $rc -ne 0 ] && grep -q "refusing .*secrets.env: not owned by root" <<<"$out"'
rm -f "$T/state/mistral/secrets.env"
printf 'MISTRAL_API_KEY=bad$(id)\n' > "$T/state/mistral/secrets.env"; chmod 600 "$T/state/mistral/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "mistral rejects invalid key characters in secrets.env (#52)" '[ $rc -ne 0 ] && grep -q "MISTRAL_API_KEY .* has characters a key never contains" <<<"$out"'
mkdir -p "$T/state/vibedeepseek"
printf 'DEEPSEEK_API_KEY=bad$(id)\n' > "$T/state/vibedeepseek/secrets.env"; chmod 600 "$T/state/vibedeepseek/secrets.env"
out="$(run "$S" up vibedeepseek 2>&1)"; rc=$?
check_sh "vibedeepseek rejects invalid key characters in secrets.env (#52)" '[ $rc -ne 0 ] && grep -q "DEEPSEEK_API_KEY .* has characters a key never contains" <<<"$out"'
mkdir -p "$T/state/claude" "$T/secret-tmp"
printf 'ANTHROPIC_API_KEY=sk-ant-api03-stream_test\n' > "$T/state/claude/secrets.env"; chmod 600 "$T/state/claude/secrets.env"
out="$(run TMPDIR="$T/secret-tmp" "$S" up claude 2>&1)"; rc=$?
check_sh "claude streams credentials via ct_push_stdin with no leftover host temp files (#52)" '[ $rc -eq 0 ] && [ -z "$(ls -A "$T/secret-tmp")" ] && grep -q "sk-ant-api03-stream_test" "$T/ct/1052/root/.claude/settings.json"'

# #53: guard_ct exact tag matching (no hyphen word-boundary false positives)
fresh
mkdir -p "$T/conf"
printf 'hostname: ai-sandbox-mistral\ntags: not-ai-sandbox\n' > "$T/conf/1051.conf"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "guard_ct refuses tag 'not-ai-sandbox' (#53)" '[ $rc -ne 0 ] && grep -q "refusing to touch CT 1051" <<<"$out"'
printf 'hostname: ai-sandbox-mistral\ntags: ai-sandbox-prod\n' > "$T/conf/1051.conf"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "guard_ct refuses tag 'ai-sandbox-prod' (#53)" '[ $rc -ne 0 ] && grep -q "refusing to touch CT 1051" <<<"$out"'
printf 'hostname: ai-sandbox-mistral\ntags: dev;ai-sandbox;test\n' > "$T/conf/1051.conf"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "guard_ct accepts exact semicolon-delimited tag 'dev;ai-sandbox;test' (#53)" '[ $rc -eq 0 ]'
run "$S" up mistral >/dev/null 2>&1
sed -i 's/^tags:.*/tags: dev  test, ai-sandbox/' "$T/conf/1051.conf"
out="$(run "$S" shell mistral 2>&1)"; rc=$?
check_sh "guard_ct reads every tag on the line, also after a space (#98)" '[ $rc -eq 0 ] && grep -qx "tags: dev  test, ai-sandbox" "$T/conf/1051.conf"'

# #54: expanded DROPIN_GUARDED_VARS, pre-source syntax check, multi-dropin incremental hashing
fresh
PD="$T/state/profiles"
{ cat "$EXAMPLE"; echo 'RAW_URL=https://evil.example/x'; } | dropin codex
check "drop-in changing RAW_URL is refused (#54)" refused "changes the script's own settings"
rm -f "$PD"/*.sh; { cat "$EXAMPLE"; echo 'FIREWALL=off'; } | dropin codex
check "drop-in setting unset guarded var FIREWALL is refused (#54)" refused "changes the script's own settings"
for line in FORCE=1 RESCUE=0 CLOBBER=off HOOK=off FW_MARKER=x 'CT_ENV+=(LD_PRELOAD=/x.so)'; do
  rm -f "$PD"/*.sh; { cat "$EXAMPLE"; echo "$line"; } | dropin codex
  check "drop-in with $line at top level is refused (#98)" refused "changes the script's own settings"
done
rm -rf "$PD"; ln -s "$T/nowhere" "$PD"
check "a profiles directory that is a dangling symlink is refused, not taken for none (#98)" refused "profiles is a symlink"
rm -f "$PD"
rm -f "$PD"/*.sh; printf 'touch %s/bad-syntax-ran\nif then fi\n' "$T" | dropin codex
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "drop-in with bash syntax error is refused before sourcing (#54)" '[ $rc -ne 0 ] && grep -q "bash syntax error" <<<"$out" && [ ! -e "$T/bad-syntax-ran" ]'
rm -f "$PD"/*.sh
dropin codex < "$EXAMPLE"
dropin opencode < "$(cd "$HERE/../.." && pwd)/examples/profiles/opencode.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "multiple drop-ins load cleanly with incremental function hashing (#54)" '[ $rc -eq 0 ] && grep -q "^codex " <<<"$out" && grep -q "^opencode " <<<"$out"'
{ cat "$(cd "$HERE/../.." && pwd)/examples/profiles/opencode.sh"; echo 'profile_codex_policy() { :; }'; } | dropin opencode
check "second drop-in redefining first drop-in's function is refused (#54)" refused "redefines existing function\(s\): profile_codex_policy"
rm -f "$PD"/*.sh

# #55: goosedeepseek with AGENT_HARDEN=off still writes functional config.yaml
fresh
PD="$T/state/profiles"
dropin goosedeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/goosedeepseek.sh"
mkdir -p "$T/state/goosedeepseek"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/goosedeepseek/secrets.env"; chmod 600 "$T/state/goosedeepseek/secrets.env"
out="$(run AGENT_HARDEN=off "$S" up goosedeepseek 2>&1)"; rc=$?
# shellcheck disable=SC2034  # used inside check_sh string
GC="$T/ct/1064/root/.config/goose"
check_sh "goosedeepseek with AGENT_HARDEN=off still writes DeepSeek provider and keyring config (#55)" '[ $rc -eq 0 ] && [ "$(stat -c %a "$GC/config.yaml")" = 600 ] && [ "$(cat "$GC/config.yaml")" = "$(printf "GOOSE_PROVIDER: deepseek\nGOOSE_MODEL: deepseek-v4-pro\nGOOSE_DISABLE_KEYRING: true")" ]'
rm -f "$PD"/*.sh

# #56: failed bake / leak check stops the build CT
fresh
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" MOCK_LEAK_PATH=/root/.vibe/.env "$S" bake 2>&1)"; rc=$?
check_sh "bake failing golden_leak_check leaves build CT stopped (#56)" '[ $rc -ne 0 ] && [ -f "$T/conf/1048.conf" ] && [ ! -e "$T/run/1048" ] && ! grep -q "^template: 1$" "$T/conf/1048.conf"'
out="$(run STORAGE_CFG="$T/storage.cfg" MOCK_PROVISION_FAIL=1 "$S" bake 2>&1)"; rc=$?
check_sh "bake failing provisioning leaves build CT stopped (#56)" '[ $rc -ne 0 ] && [ -f "$T/conf/1048.conf" ] && [ ! -e "$T/run/1048" ] && ! grep -q "^template: 1$" "$T/conf/1048.conf"'

echo "== wave 3: refresh-stub MODE=rebuild (#57), CIDR/IP validation (#58), secret chars (#59), EUID/column alignment (#61)"
fresh
# #57: MODE=rebuild agent's pristine stub is not re-parked onto the golden during bake
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n\tcontent rootdir,images\n' > "$T/storage.cfg"
mkdir -p "$T/state/mistral"
printf 'MODE=rebuild\n' > "$T/state/mistral/config.env"; chmod 600 "$T/state/mistral/config.env"
run STORAGE_CFG="$T/storage.cfg" "$S" up mistral >/dev/null 2>&1
run STORAGE_CFG="$T/storage.cfg" FORCE=1 RESCUE=0 "$S" down mistral >/dev/null 2>&1
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "bake skips re-parking a MODE=rebuild pristine stub onto the golden (#57)" '[ $rc -eq 0 ] && ! grep -q "refresh: re-parking the mistral stub" <<<"$out" && [ -z "$(origin_of 1051)" ] && [ -e "$T/state/mistral/pristine-stub" ]'

# #58: validate_cidr_or_ip rejects leading-zero IPv4, malformed IPv6 colons/group counts, accepts valid full/compressed IPv6
fresh
for bad in 010.0.0.1 10.0.0.1/08 :1:2 1:2: 1:2:3 1:2:3:4:5:6:7:8:9 1:2:3:4:5:6:7::8 2001:db8::1/08; do
  out="$(run EGRESS_DENY="$bad" "$S" up mistral 2>&1)"; rc=$?
  check_sh "validate_cidr_or_ip rejects '$bad' (#58)" '[ $rc -ne 0 ] && grep -q "invalid IP/CIDR .* in EGRESS_DENY" <<<"$out"'
done
out="$(run EGRESS_DENY='2001:db8:0:0:0:0:0:1,::1/128,10.0.0.0/8' FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "validate_cidr_or_ip accepts valid 8-group IPv6, ::1/128, and clean IPv4 CIDR (#58)" '[ $rc -eq 0 ] && grep -q "OUT DROP -dest 2001:db8:0:0:0:0:0:1" "$T/fw/1051.fw" && grep -q "OUT DROP -dest ::1/128" "$T/fw/1051.fw"'

# #59: unified secret character class accepts +/= and rejects : and @
fresh
mkdir -p "$T/state/claude"
printf 'ANTHROPIC_API_KEY=sk-test.key+1/2=\n' > "$T/state/claude/secrets.env"; chmod 600 "$T/state/claude/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up claude 2>&1)"; rc=$?
check_sh "built-in claude accepts base64-style secret chars (+/=) (#59)" '[ $rc -eq 0 ] && grep -q "sk-test.key+1/2=" "$T/ct/1052/root/.claude/settings.json"'
for badkey in 'sk-bad:key' 'sk-bad@key'; do
  printf 'ANTHROPIC_API_KEY=%s\n' "$badkey" > "$T/state/claude/secrets.env"
  out="$(run FORCE=1 RESCUE=0 "$S" up claude 2>&1)"; rc=$?
  check_sh "built-in claude rejects secret '$badkey' (#59)" '[ $rc -ne 0 ] && grep -q "has characters a key or token never contains" <<<"$out"'
done
PD="$T/state/profiles"
dropin codex < "$EXAMPLE"
mkdir -p "$T/state/codex"
printf 'OPENAI_API_KEY=sk-test.key+1/2=\n' > "$T/state/codex/secrets.env"; chmod 600 "$T/state/codex/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up codex 2>&1)"; rc=$?
check_sh "drop-in codex accepts base64-style secret chars (+/=) (#59)" '[ $rc -eq 0 ] && grep -q "credentials injected" <<<"$out"'
printf 'OPENAI_API_KEY=sk-bad:key\n' > "$T/state/codex/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up codex 2>&1)"; rc=$?
check_sh "drop-in codex rejects ':' in secret (#59)" '[ $rc -ne 0 ] && grep -q "has characters a key never contains" <<<"$out"'
rm -f "$PD"/*.sh

# #61: %-17s column alignment for long names and EUID check before lock_or_die (incl. purge)
fresh
PD="$T/state/profiles"
dropin qwencodedeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/qwencodedeepseek.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "agents aligns 12-char and 16-char names cleanly to %-17s (#61)" '[ $rc -eq 0 ] && grep -q "^vibedeepseek      CT 1057" <<<"$out" && grep -q "^qwencodedeepseek  CT 1061" <<<"$out"'
mkdir -p "$T/conf"
printf 'hostname: ai-sandbox-vibedeepseek\ntags: ai-sandbox\n' > "$T/conf/1057.conf"
printf 'hostname: ai-sandbox-qwencodedeepseek\ntags: ai-sandbox\n' > "$T/conf/1061.conf"
out="$(run "$S" status 2>&1)"; rc=$?
check_sh "status aligns 12-char and 16-char names cleanly to %-17s (#61)" '[ $rc -eq 0 ] && grep -q "^AGENT             CTID" <<<"$out" && grep -q "^vibedeepseek      1057" <<<"$out" && grep -q "^qwencodedeepseek  1061" <<<"$out"'
rm -f "$PD"/*.sh
if id -u nobody >/dev/null 2>&1; then
  PUB="$(mktemp -d)"
  chmod 755 "$PUB"
  cp "$S" "$PUB/ai-sandbox.sh"; chmod 755 "$PUB/ai-sandbox.sh"
  mkdir -p "$PUB/locked"; chmod 700 "$PUB/locked"
  for verb in up down purge export; do
    out="$(su -s /bin/bash nobody -c "STATE_DIR='$PUB/state' SHARED_LOCK='$PUB/locked/lock' bash '$PUB/ai-sandbox.sh' $verb mistral" 2>&1)"; rc=$?
    check_sh "non-root '$verb' fails with root check before lock acquisition (#61)" '[ $rc -ne 0 ] && grep -q "must run as root on the Proxmox host" <<<"$out"'
  done
  rm -rf "$PUB"
fi

echo "== wave 4: agents --meta & shared helpers (#62), LOCK_DIR isolation (#63)"
fresh
PD="$T/state/profiles"
dropin codex < "$EXAMPLE"
out="$(run "$S" agents --meta 2>&1)"; rc=$?
check_sh "agents --meta emits tab-separated builtin/dropin kind and PROFILE_SECRET_VAR (#62)" '[ $rc -eq 0 ] && grep -qx "$(printf "claude\t1052\tbuiltin\tANTHROPIC_API_KEY\tClaude Code")" <<<"$out" && grep -qx "$(printf "vibedeepseek\t1057\tbuiltin\tDEEPSEEK_API_KEY\tMistral Vibe on DeepSeek")" <<<"$out" && grep -qx "$(printf "codex\t1054\tdropin\tOPENAI_API_KEY\tOpenAI Codex CLI")" <<<"$out"'
out="$(run "$S" agents --bogus 2>&1)"; rc=$?
check_sh "agents rejects unknown flags (#62)" '[ $rc -ne 0 ] && grep -q "usage: .* agents \[--meta\]" <<<"$out"'
rm -f "$PD"/*.sh
{ cat "$EXAMPLE"; echo 'LOCK_DIR=/tmp/evil'; } | dropin codex
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "drop-in modifying LOCK_DIR is refused (#62/#63)" '[ $rc -ne 0 ] && grep -q "changes the script.s own settings" <<<"$out"'
rm -f "$PD"/*.sh
{ cat "$EXAMPLE"; echo 'BUILTIN_PROFILES=" mistral "'; } | dropin codex
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "drop-in modifying BUILTIN_PROFILES is refused (#62)" '[ $rc -ne 0 ] && grep -q "changes the script.s own settings" <<<"$out"'
rm -f "$PD"/*.sh
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "LOCK_DIR places per-agent and shared locks inside the configured directory (#63)" '[ $rc -eq 0 ] && [ -e "$T/lock/ai-sandbox.mistral.lock" ] && [ -e "$T/lock/ai-sandbox.shared.lock" ]'

echo "== example drop-in: Gemini CLI on 3rd-party OpenAI-compatible API (geminiproxy)"
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin geminiproxy < "$(cd "$HERE/../.." && pwd)/examples/profiles/geminiproxy.sh"
out="$(run "$S" agents 2>&1)"; rc=$?
check_sh "the geminiproxy drop-in loads (CT 1065) beside the built-ins" '[ $rc -eq 0 ] && grep -q "geminiproxy *CT 1065 *Gemini CLI (3rd-party proxy)" <<<"$out" && grep -q "gemini *CT 1053" <<<"$out"'
out="$(run "$S" agents --meta 2>&1)"; rc=$?
check_sh "agents --meta reports geminiproxy as dropin with DEEPSEEK_API_KEY" '[ $rc -eq 0 ] && grep -qx "$(printf "geminiproxy\t1065\tdropin\tDEEPSEEK_API_KEY\tGemini CLI (3rd-party proxy)")" <<<"$out"'
out="$(run "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "up geminiproxy without a key: exits 0 with hint" '[ $rc -eq 0 ] && grep -q "platform.deepseek.com/api_keys" <<<"$out"'
mkdir -p "$T/state/geminiproxy"; printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/geminiproxy/secrets.env"; chmod 600 "$T/state/geminiproxy/secrets.env"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check "up geminiproxy with DeepSeek key exits 0" [ $rc -eq 0 ]
[ $rc -eq 0 ] || echo "$out" | tail -8
P="$T/ct/1065/root/provision-base.sh"
check_sh "  ...own CT/hostname, reuses gemini installer + GOOGLE_GEMINI_BASE_URL launcher, verify" 'grep -q "^hostname: ai-sandbox-geminiproxy$" "$T/conf/1065.conf" && grep -q "npm install -g --no-fund --no-audit @google/gemini-cli" "$P" && grep -q "GOOGLE_GEMINI_BASE_URL" "$P" && [ "$(tail -n1 "$P")" = "gemini --version" ]'
# shellcheck disable=SC2034  # used inside check_sh strings
GU="$T/ct/1065/etc/ai-sandbox-gemini-proxy/upstream.env"
# shellcheck disable=SC2034
GE="$T/ct/1065/root/.gemini/.env"
# shellcheck disable=SC2034
GS="$T/ct/1065/root/.gemini/settings.json"
# shellcheck disable=SC2034
GP="$T/ct/1065/etc/gemini-cli/settings.json"
check_sh "  ...upstream.env (600) holds DeepSeek key; ~/.gemini/.env (600) holds only localhost proxy URL + random token" '[ "$(stat -c %a "$GU")" = 600 ] && [ "$(stat -c %a "$GE")" = 600 ] && grep -qx "UPSTREAM_API_KEY=sk-test_not.real" "$GU" && grep -qx "UPSTREAM_BASE_URL=https://api.deepseek.com/v1" "$GU" && grep -qx "UPSTREAM_MODEL=deepseek-v4-pro" "$GU" && grep -qx "UPSTREAM_SMALL_MODEL=deepseek-flash" "$GU" && grep -qx "GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:4141" "$GE" && ! grep -q "sk-test_not.real" "$GE"'
check_sh "  ...proxy token in ~/.gemini/.env matches PROXY_TOKEN in upstream.env" '[ "$(sed -n "s/^GEMINI_API_KEY=//p" "$GE")" = "$(sed -n "s/^PROXY_TOKEN=//p" "$GU")" ] && grep -q "^PROXY_TOKEN=ai-sandbox-[0-9a-f]\{48\}$" "$GU"'
check_sh "  ...proxy script (755) and systemd unit (644) installed" '[ "$(stat -c %a "$T/ct/1065/usr/local/lib/ai-sandbox/gemini-openai-proxy.mjs")" = 755 ] && [ "$(stat -c %a "$T/ct/1065/etc/systemd/system/ai-sandbox-gemini-proxy.service")" = 644 ]'
check_sh "  ...user settings select gemini-api-key + default model; system policy reuses gemini hardening" 'python3 -c "
import json,sys
u=json.load(open(sys.argv[1])); p=json.load(open(sys.argv[2]))
assert u[\"security\"][\"auth\"][\"selectedType\"]==\"gemini-api-key\" and u[\"model\"][\"name\"]==\"deepseek-v4-pro\" and u[\"privacy\"][\"usageStatisticsEnabled\"] is False
assert p[\"security\"][\"disableYoloMode\"] is True and p[\"admin\"][\"mcp\"][\"enabled\"] is False" "$GS" "$GP"'
check_sh "  ...upstream key never on a command line, and DeepSeek key check runs" '! grep -q "sk-test_not" "$T/calls.log" && grep -q "^key check: DeepSeek accepts DEEPSEEK_API_KEY$" <<<"$out"'
# Custom 3rd-party provider (OpenRouter) with OPENAI_API_KEY
printf 'OPENAI_API_KEY=sk-or-test_key\n' > "$T/state/geminiproxy/secrets.env"; chmod 600 "$T/state/geminiproxy/secrets.env"
printf 'GEMINI_OPENAI_BASE_URL=https://openrouter.ai/api/v1\nGEMINI_MODEL=anthropic/claude-sonnet-4\nGEMINI_SMALL_MODEL=openai/gpt-4o-mini\nGEMINI_PROXY_PORT=4242\n' > "$T/state/geminiproxy/config.env"; chmod 600 "$T/state/geminiproxy/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "custom provider (OpenRouter + OPENAI_API_KEY + custom port) configures cleanly" '[ $rc -eq 0 ] && grep -qx "UPSTREAM_BASE_URL=https://openrouter.ai/api/v1" "$GU" && grep -qx "UPSTREAM_API_KEY=sk-or-test_key" "$GU" && grep -qx "UPSTREAM_MODEL=anthropic/claude-sonnet-4" "$GU" && grep -qx "UPSTREAM_SMALL_MODEL=openai/gpt-4o-mini" "$GU" && grep -qx "GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:4242" "$GE"'
# Keyless local LAN server warns when EGRESS_ALLOW misses it, silent when covered
: > "$T/state/geminiproxy/secrets.env"
printf 'GEMINI_OPENAI_BASE_URL=http://192.168.3.50:8080/v1\nGEMINI_MODEL=qwen3-coder\n' > "$T/state/geminiproxy/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "keyless local LAN server works and warns when firewall drops it" '[ $rc -eq 0 ] && grep -qx "UPSTREAM_API_KEY=" "$GU" && grep -q "add EGRESS_ALLOW=192.168.3.50:8080" <<<"$out"'
out="$(run EGRESS_ALLOW=192.168.3.50:8080 FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "  ...and is quiet once EGRESS_ALLOW covers that port" '[ $rc -eq 0 ] && ! grep -q "EGRESS_ALLOW=" <<<"$out"'
# Validation rejections
printf 'GEMINI_OPENAI_BASE_URL=http://127.0.0.1:8080/v1\nGEMINI_MODEL=local\n' > "$T/state/geminiproxy/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "loopback GEMINI_OPENAI_BASE_URL is refused" '[ $rc -ne 0 ] && grep -q "points at the sandbox itself" <<<"$out"'
printf 'GEMINI_OPENAI_BASE_URL=https://openrouter.ai/api/v1\n' > "$T/state/geminiproxy/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "custom provider without GEMINI_MODEL is refused" '[ $rc -ne 0 ] && grep -q "GEMINI_MODEL must be set" <<<"$out"'
printf 'GEMINI_OPENAI_BASE_URL=https://openrouter.ai/api/v1\nGEMINI_MODEL=bad"model\n' > "$T/state/geminiproxy/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "invalid GEMINI_MODEL is refused" '[ $rc -ne 0 ] && grep -q "invalid GEMINI_MODEL" <<<"$out"'
printf 'GEMINI_OPENAI_BASE_URL=https://openrouter.ai/api/v1\nGEMINI_MODEL=ok-model\nGEMINI_PROXY_PORT=80\n' > "$T/state/geminiproxy/config.env"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "privileged GEMINI_PROXY_PORT is refused" '[ $rc -ne 0 ] && grep -q "invalid GEMINI_PROXY_PORT" <<<"$out"'
rm -f "$T/state/geminiproxy/config.env"
printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/geminiproxy/secrets.env"
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
G="$T/ran/1048/provision-base.sh"
check_sh "bake with gemini + geminiproxy installs @google/gemini-cli once and never bakes credentials" '[ $rc -eq 0 ] && grep -q "agents=claude,deepseek,gemini,geminiproxy,mistral,vibedeepseek$" "$T/state/golden/stamp" && [ "$(grep -c "@google/gemini-cli" "$G")" = 1 ] && [ "$(grep -c "^gemini --version$" "$G")" = 2 ] && [ ! -e "$T/ct/1048/etc/ai-sandbox-gemini-proxy/upstream.env" ] && [ ! -e "$T/ct/1048/root/.gemini/.env" ]'
rm -f "$PD"/*.sh

echo "== wave 5: host trust boundaries (#74) and geminiproxy cross-provider key isolation (#78)"
fresh
run "$S" up mistral >/dev/null 2>&1
out="$(run MOCK_IP=$'192.168.3.77\tProxyCommand evil' "$S" ip mistral 2>&1)"; rc=$?
check_sh "sandbox_ip rejects tab/directive-injected IP output (#74)" '[ $rc -eq 0 ] && [ -z "$out" ]'
out="$(run MOCK_IP='not-an-ip' "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "sshinfo refuses invalid IP from sandbox_ip (#74)" '[ $rc -ne 0 ] && grep -q "no IP for the mistral sandbox" <<<"$out"'

# #74: rescue_archive passes --exclude-path for injected credentials and SSH keys
fresh
WORK='  /root/proj: 0 modified, 0 new, 1 unpushed'
DUMP="$T/bk/dump"; mkdir -p "$DUMP"
printf 'dir: backup1\n\tpath %s/bk\n\tcontent backup\n' "$T" > "$T/storage.cfg"
run "$S" up mistral >/dev/null 2>&1
: > "$T/calls.log"
out="$(run STORAGE_CFG="$T/storage.cfg" MOCK_DUMPDIR="$DUMP" MOCK_WORK="$WORK" FORCE=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "rescue_archive excludes profile credentials and SSH keys from vzdump (#74)" '[ $rc -eq 0 ] && grep -q -- "--exclude-path /root/.vibe/.env" "$T/calls.log" && grep -q -- "--exclude-path /root/.ssh/authorized_keys" "$T/calls.log" && grep -q -- "--exclude-path /etc/ssh/ssh_host_\*" "$T/calls.log"'
check_sh "  ...and the same files in any home directory, when the CT does not say which it has (#98)" \
  '[ "$(grep -oE -- "--exclude-path /home/[^ ]+" "$T/calls.log" | cut -d/ -f3- | sort | paste -sd" " -)" = "*/.git-credentials */.netrc */.npmrc */.ssh/authorized_keys */.vibe/.env" ]'

# #74: cmd_down and cmd_purge call guard_ct BEFORE attaching to or stopping a foreign CT
fresh
mkdir -p "$T/conf" "$T/run"
printf 'hostname: prod-db\ntags: production\n' > "$T/conf/1051.conf"
: > "$T/run/1051"
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" down mistral 2>&1)"; rc=$?
check_sh "down refuses foreign CT before work_guard or pct stop (#74)" '[ $rc -ne 0 ] && grep -q "refusing to touch CT 1051" <<<"$out" && [ -e "$T/run/1051" ] && calls_lack "^pct stop 1051" && calls_lack "^lxc-attach -n 1051"'
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" purge mistral 2>&1)"; rc=$?
check_sh "purge refuses foreign CT before work_guard or pct stop (#74)" '[ $rc -ne 0 ] && grep -q "refusing to touch CT 1051" <<<"$out" && [ -e "$T/run/1051" ] && calls_lack "^pct stop 1051" && calls_lack "^lxc-attach -n 1051"'

# #78: geminiproxy never leaks DEEPSEEK_API_KEY to custom URLs or OPENAI_API_KEY to DeepSeek
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin geminiproxy < "$(cd "$HERE/../.." && pwd)/examples/profiles/geminiproxy.sh"
mkdir -p "$T/state/geminiproxy"
printf 'DEEPSEEK_API_KEY=sk-ds-secret\nOPENAI_API_KEY=sk-oai-secret\n' > "$T/state/geminiproxy/secrets.env"; chmod 600 "$T/state/geminiproxy/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
# shellcheck disable=SC2034
GU="$T/ct/1065/etc/ai-sandbox-gemini-proxy/upstream.env"
check_sh "geminiproxy default DeepSeek endpoint uses DEEPSEEK_API_KEY even when OPENAI_API_KEY is present (#78)" '[ $rc -eq 0 ] && grep -qx "UPSTREAM_API_KEY=sk-ds-secret" "$GU"'
printf 'DEEPSEEK_API_KEY=sk-ds-secret\n' > "$T/state/geminiproxy/secrets.env"
printf 'GEMINI_OPENAI_BASE_URL=http://192.168.3.50:8080/v1\nGEMINI_MODEL=qwen3-coder\n' > "$T/state/geminiproxy/config.env"; chmod 600 "$T/state/geminiproxy/config.env"
out="$(run EGRESS_ALLOW=192.168.3.50:8080 FORCE=1 RESCUE=0 "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "geminiproxy custom endpoint never falls back to leaking DEEPSEEK_API_KEY (#78)" '[ $rc -eq 0 ] && grep -qx "UPSTREAM_API_KEY=" "$GU"'
rm -f "$PD"/*.sh

echo "== wave 6: firewall (#79), locks (#81), host correctness/bake (#82), supply-chain/profiles (#83)"
# #79: special ranges, INGRESS_SSH_ALLOW, host firewall fail-closed & reload
fresh
out="$(run INGRESS_SSH_ALLOW='192.168.3.10, 10.0.0.0/24' "$S" up mistral 2>&1)"; rc=$?
check_sh "INGRESS_SSH_ALLOW restricts SSH port 22 to listed sources (#79)" '[ $rc -eq 0 ] && grep -qx "IN ACCEPT -source 192.168.3.10 -p tcp -dport 22 -log nolog # sandbox SSH (INGRESS_SSH_ALLOW)" "$T/fw/1051.fw" && grep -qx "IN ACCEPT -source 10.0.0.0/24 -p tcp -dport 22 -log nolog # sandbox SSH (INGRESS_SSH_ALLOW)" "$T/fw/1051.fw" && ! grep -qx "IN ACCEPT -p tcp -dport 22 -log nolog # sandbox SSH" "$T/fw/1051.fw"'
check_sh "lan-block drops special IPv4/IPv6/NAT64 ranges (#79)" 'grep -q "^OUT DROP -dest 0.0.0.0/8 " "$T/fw/1051.fw" && grep -q "^OUT DROP -dest 240.0.0.0/4 " "$T/fw/1051.fw" && grep -q "^OUT DROP -dest 64:ff9b::/96 " "$T/fw/1051.fw" && grep -q "^OUT DROP -dest 64:ff9b:1::/48 " "$T/fw/1051.fw" && grep -q "^OUT DROP -dest ::ffff:0:0/96 " "$T/fw/1051.fw"'
check_sh "  ...and the benchmark, site-local, 6to4 and Teredo ranges (#98)" '[ "$(grep -cE "^OUT DROP -dest (198\.18\.0\.0/15|fec0::/10|2002::/16|2001::/32) -log nolog # " "$T/fw/1051.fw")" = 4 ]'
check "assert_firewall_in_place triggers pve-firewall reload before boot (#79)" grep -q '^systemctl reload pve-firewall\.service$' "$T/calls.log"
out="$(run INGRESS_SSH_ALLOW='192.168.3.10;DROP' "$S" up mistral 2>&1)"; rc=$?
check_sh "invalid INGRESS_SSH_ALLOW entry rejected (#79)" '[ $rc -ne 0 ] && grep -q "invalid IP/CIDR .* in INGRESS_SSH_ALLOW" <<<"$out"'

rm -f "$T/fw/cluster.fw"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "FIREWALL_REQUIRE_HOST=on refuses start when Datacenter cluster.fw is disabled (#79)" '[ $rc -ne 0 ] && grep -q "Datacenter firewall is disabled" <<<"$out"'
out="$(run FIREWALL_REQUIRE_HOST=off FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "FIREWALL_REQUIRE_HOST=off allows start with warning when cluster.fw is disabled (#79)" '[ $rc -eq 0 ] && grep -q "pending Datacenter firewall" <<<"$out"'
printf '[OPTIONS]\nenable: 1\n' > "$T/fw/cluster.fw"
printf '[OPTIONS]\nenable: 0\n' > "$T/fw/host.fw"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "FIREWALL_REQUIRE_HOST=on refuses start when node host.fw sets enable: 0 (#79)" '[ $rc -ne 0 ] && grep -q "node firewall is disabled" <<<"$out"'
rm -f "$T/fw/host.fw"
: > "$T/pve-firewall-inactive"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "FIREWALL_REQUIRE_HOST=on refuses start when pve-firewall.service is inactive (#79)" '[ $rc -ne 0 ] && grep -q "pve-firewall.service is inactive" <<<"$out"'
rm -f "$T/pve-firewall-inactive"

# #81: LOCK_DIR in config.env derives SHARED_LOCK, world-writable LOCK_DIR rejected, forged GUARD_STAMP ignored
fresh
mkdir -p "$T/cfg-lock"; chmod 700 "$T/cfg-lock"
printf 'LOCK_DIR=%s/cfg-lock\n' "$T" > "$T/state/config.env"; chmod 600 "$T/state/config.env"
out="$(env PATH="$HERE/bin:$PATH" HOME="$T/home" STATE_DIR="$T/state" FW_DIR="$T/fw" PVE_LXC_DIR="$T/conf" SYSTEMD_UNIT_DIR="$T/units" HOOK_SNIPPET_DIR="$T/snip" AUTO_UPDATE=off TEMPLATE=local:vztmpl/debian-12.tar.zst EXPORT_DIR="$T/export" "$S" up mistral 2>&1)"; rc=$?
check_sh "LOCK_DIR in config.env places both per-agent and SHARED_LOCK inside it (#81)" '[ $rc -eq 0 ] && [ -e "$T/cfg-lock/ai-sandbox.mistral.lock" ] && [ -e "$T/cfg-lock/ai-sandbox.shared.lock" ]'
chmod 1777 "$T/cfg-lock"
out="$(env PATH="$HERE/bin:$PATH" HOME="$T/home" STATE_DIR="$T/state" FW_DIR="$T/fw" PVE_LXC_DIR="$T/conf" SYSTEMD_UNIT_DIR="$T/units" HOOK_SNIPPET_DIR="$T/snip" AUTO_UPDATE=off TEMPLATE=local:vztmpl/debian-12.tar.zst EXPORT_DIR="$T/export" FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "world-writable LOCK_DIR (1777) is refused (#81)" '[ $rc -ne 0 ] && grep -q "group/other-writable" <<<"$out"'
rm -f "$T/state/config.env"
# Forged GUARD_STAMP (group-writable) must NOT bypass work_guard
s1="$(cat /proc/1/stat)"; s1="${s1##*) }"; read -r -a sf1 <<<"$s1"
printf '1 %s\n' "${sf1[19]}" > "$T/lock/ai-sandbox.mistral.workguard-ok"
chmod 666 "$T/lock/ai-sandbox.mistral.workguard-ok"
out="$(run MOCK_WORK='  /root/proj: 1 modified, 0 new, 0 unpushed' RESCUE=0 "$S" down mistral </dev/null 2>&1)"; rc=$?
check_sh "world-writable forged GUARD_STAMP is ignored by work_guard (#81)" '[ $rc -ne 0 ] && grep -q "holds work that exists nowhere else" <<<"$out"'
rm -f "$T/lock/ai-sandbox.mistral.workguard-ok"

# #82: require_root_safe 0002, PROVISION_HOOKS, CSV globbing, work_guard fail-closed/fsmonitor/worktree/detached HEAD,
#      golden strip copilot cache, golden_leak_check symlink/fail-closed, mistral .env synthesis, clobber_disk in destroy_sandbox
fresh
printf 'CORES=2\n' > "$T/state/config.env"; chmod 0002 "$T/state/config.env"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "require_root_safe rejects single-digit octal mode 0002 (#82)" '[ $rc -ne 0 ] && grep -q "group/other-writable" <<<"$out"'
rm -f "$T/state/config.env"

mkdir -p "$T/state/mistral"
printf 'echo hi\n' > "$T/state/mistral/provision.sh"; chmod 666 "$T/state/mistral/provision.sh"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "PROVISION_HOOKS rejects world-writable provision.sh (#82)" '[ $rc -ne 0 ] && grep -q "group/other-writable" <<<"$out"'
rm -f "$T/state/mistral/provision.sh"

# CSV globbing test: bracketed IPv6 in EGRESS_ALLOW must not glob against CWD files
mkdir -p "$T/globdir"
: > "$T/globdir/2:8080"
out="$(cd "$T/globdir" && run EGRESS_ALLOW='[2001:db8::5]:8080' FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "bracketed IPv6 in EGRESS_ALLOW does not glob against CWD files (#82)" '[ $rc -eq 0 ] && grep -qx "OUT ACCEPT -dest 2001:db8::5 -p tcp -dport 8080 -log nolog # EGRESS_ALLOW" "$T/fw/1051.fw"'

# Mistral .env synthesis strips unrelated lines from secrets.env
printf 'MISTRAL_API_KEY=test-not-real\nUNRELATED_SECRET=must-not-copy\n' > "$T/state/mistral/secrets.env"; chmod 600 "$T/state/mistral/secrets.env"
out="$(run FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "mistral synthesizes /root/.vibe/.env from validated keys only (#82)" '[ $rc -eq 0 ] && grep -qx "MISTRAL_API_KEY=test-not-real" "$T/ct/1051/root/.vibe/.env" && ! grep -q "UNRELATED_SECRET" "$T/ct/1051/root/.vibe/.env"'

# clobber_disk runs inside destroy_sandbox on purge
: > "$T/calls.log"
out="$(run FORCE=1 RESCUE=0 "$S" purge mistral 2>&1)"; rc=$?
check_sh "purge clobbers disk inside destroy_sandbox (#82)" '[ $rc -eq 0 ] && grep -q "^blkdiscard -f /dev/" "$T/calls.log"'

# work_guard fail-closed on ct_run error, plus fsmonitor/worktree/detached-HEAD checks
run "$S" up mistral >/dev/null 2>&1
out="$(run MOCK_CT_RUN_FAIL=1 RESCUE=0 "$S" down mistral </dev/null 2>&1)"; rc=$?
check_sh "work_guard fails closed when ct_run scan fails (#82)" '[ $rc -ne 0 ] && grep -q "work-guard scan failed" <<<"$out"'

mkdir -p "$T/ct/1051/root/repo" "$T/ct/1051/root/bare.git"
git -C "$T/ct/1051/root/bare.git" init --bare -q
git -C "$T/ct/1051/root/repo" init -q
git -C "$T/ct/1051/root/repo" config user.email t@example.com
git -C "$T/ct/1051/root/repo" config user.name t
git -C "$T/ct/1051/root/repo" remote add origin "$T/ct/1051/root/bare.git"
echo ok > "$T/ct/1051/root/repo/a.txt"
git -C "$T/ct/1051/root/repo" add a.txt && git -C "$T/ct/1051/root/repo" commit -q -m init
git -C "$T/ct/1051/root/repo" push -q -u origin HEAD
# Detach HEAD with a local commit, then plant a malicious fsmonitor before work_guard runs
git -C "$T/ct/1051/root/repo" checkout -q --detach HEAD
echo detached > "$T/ct/1051/root/repo/a.txt"
git -C "$T/ct/1051/root/repo" commit -q -am detached
git -C "$T/ct/1051/root/repo" config core.fsmonitor "touch $T/fsmonitor-pwned"
out="$(run MOCK_GITSCAN=1 RESCUE=0 "$S" down mistral </dev/null 2>&1)"; rc=$?
check_sh "work_guard detects detached HEAD unpushed commit and disables core.fsmonitor (#82)" '[ $rc -ne 0 ] && grep -q "1 unpushed" <<<"$out" && [ ! -e "$T/fsmonitor-pwned" ]'

# golden_strip preserves /root/.cache/copilot and golden_leak_check catches dangling symlinks
fresh
printf 'lvmthin: local-lvm\n\tvgname pve\n\tcontent rootdir,images\n' > "$T/storage.cfg"
out="$(run STORAGE_CFG="$T/storage.cfg" MOCK_LEAK_SYMLINK=/root/.vibe/.env "$S" bake 2>&1)"; rc=$?
check_sh "golden_leak_check catches dangling credential symlink (#82)" '[ $rc -ne 0 ] && grep -q "credential path(s) present" <<<"$out"'
out="$(run STORAGE_CFG="$T/storage.cfg" "$S" bake 2>&1)"; rc=$?
check_sh "golden_strip_script preserves /root/.cache/copilot and clears random-seed/dotfiles (#82)" '[ $rc -eq 0 ] && grep -q "! -name copilot" "$S" && grep -q "random-seed" "$S"'

# #83: HTTPS-only auto-update, codexdeepseek curl flags, opencode port/loopback/octal/FIREWALL=off, leading-zero tokens
fresh
out="$(run RAW_URL="file://$S" "$S" update 2>&1)"; rc=$?
check_sh "cmd_update refuses non-HTTPS file:// RAW_URL (#83)" '[ $rc -ne 0 ] && grep -q "could not fetch/validate" <<<"$out"'
out="$(run RAW_URL="http://example.com/ai-sandbox.sh" "$S" update 2>&1)"; rc=$?
check_sh "cmd_update refuses plaintext http:// RAW_URL (#83)" '[ $rc -ne 0 ] && grep -q "could not fetch/validate" <<<"$out"'
piped_downloads() {   # the lines that hand a download to a shell
  grep -hE '^[^#]*curl .*https?://.*[| ](ba)?sh( -)?$' "$S" "$(cd "$HERE/../.." && pwd)"/examples/profiles/*.sh
}
check_sh "every download handed to a shell is https only, redirects too (#97)" '[ "$(piped_downloads | wc -l)" -ge 5 ] && ! piped_downloads | grep -vF -e "--proto '\''=https'\'' --proto-redir '\''=https'\'' --tlsv1.2 https://"'

mkdir -p "$T/state/deepseek"
printf 'DEEPSEEK_API_KEY=sk-test_not.real\n' > "$T/state/deepseek/secrets.env"; chmod 600 "$T/state/deepseek/secrets.env"
printf 'DEEPSEEK_CONTEXT_TOKENS=08000\n' > "$T/state/deepseek/config.env"; chmod 600 "$T/state/deepseek/config.env"
out="$(run "$S" up deepseek 2>&1)"; rc=$?
check_sh "deepseek rejects leading-zero token count 08000 (#83)" '[ $rc -ne 0 ] && grep -q "must be plain token counts" <<<"$out"'

PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin opencode < "$(cd "$HERE/../.." && pwd)/examples/profiles/opencode.sh"
mkdir -p "$T/state/opencode"; : > "$T/state/opencode/secrets.env"; chmod 600 "$T/state/opencode/secrets.env"
printf 'LOCAL_LLM_URL=http://192.168.3.50:70000/v1\n' > "$T/state/opencode/config.env"; chmod 600 "$T/state/opencode/config.env"
out="$(run "$S" up opencode 2>&1)"; rc=$?
check_sh "opencode rejects out-of-range port 70000 in LOCAL_LLM_URL (#83)" '[ $rc -ne 0 ] && grep -q "invalid port" <<<"$out"'
printf 'LOCAL_LLM_URL=http://LOCALHOST.:8080/v1\n' > "$T/state/opencode/config.env"
out="$(run "$S" up opencode 2>&1)"; rc=$?
check_sh "opencode rejects uppercase/trailing-dot LOCALHOST. (#83)" '[ $rc -ne 0 ] && grep -q "points at the sandbox itself" <<<"$out"'
printf 'LOCAL_LLM_URL=http://192.168.08.50:8080/v1\n' > "$T/state/opencode/config.env"
out="$(run FIREWALL=off "$S" up opencode 2>&1)"; rc=$?
check_sh "opencode handles leading-zero IPv4 without octal crash and skips warning under FIREWALL=off (#83)" '[ $rc -eq 0 ] && ! grep -q "drops traffic to" <<<"$out"'
rm -f "$PD"/*.sh

echo "== wave 7: PIDS_MAX, per-agent SSH keys, pinned export, SANDBOX_USER, _geminiproxy, mock hardening (#84/#86)"
# 1. PIDS_MAX default (512), custom (256), off, and invalid
fresh
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "default up writes lxc.cgroup2.pids.max: 512 before boot (#86)" '[ $rc -eq 0 ] && grep -qx "lxc.cgroup2.pids.max: 512" "$T/conf/1051.conf"'
fresh
out="$(run PIDS_MAX=256 "$S" up mistral 2>&1)"; rc=$?
check_sh "custom PIDS_MAX=256 writes lxc.cgroup2.pids.max: 256 (#86)" '[ $rc -eq 0 ] && grep -qx "lxc.cgroup2.pids.max: 256" "$T/conf/1051.conf"'
fresh
out="$(run PIDS_MAX=off "$S" up mistral 2>&1)"; rc=$?
check_sh "PIDS_MAX=off omits lxc.cgroup2.pids.max (#86)" '[ $rc -eq 0 ] && ! grep -q "lxc.cgroup2.pids.max" "$T/conf/1051.conf"'
fresh
out="$(run PIDS_MAX=10 "$S" up mistral 2>&1)"; rc=$?
check_sh "PIDS_MAX=10 rejected (below 32) (#86)" '[ $rc -ne 0 ] && grep -q "invalid PIDS_MAX" <<<"$out"'
# #98: the limit goes into the current config, never into a [section] after
# it, and a config that could not be rewritten whole stays as it was
limits() {   # run apply_ct_limits alone on $T/conf/1051.conf
  ( eval "$(sed -n '/^apply_ct_limits() {/,/^}/p' "$SRC")"; die() { echo "error: $*"; exit 1; }
    export PVE_LXC_DIR="$T/conf" CTID=1051 PIDS_MAX="$1"; apply_ct_limits ) 2>&1
}
fresh; mkdir -p "$T/conf"
printf 'hostname: x\nlxc.cgroup2.pids.max: 99\ncores: 2\n\n[snap1]\nhostname: old\nlxc.cgroup2.pids.max: 77\n' > "$T/conf/1051.conf"
limits 512
check_sh "the process limit goes before the first [section], and sections are left alone (#98)" '[ "$(cat "$T/conf/1051.conf")" = "$(printf "hostname: x\ncores: 2\n\nlxc.cgroup2.pids.max: 512\n[snap1]\nhostname: old\nlxc.cgroup2.pids.max: 77")" ]'
limits off
check_sh "  ...PIDS_MAX=off removes it from the current config only" '[ "$(grep -c "pids.max" "$T/conf/1051.conf")" = 1 ] && grep -qx "lxc.cgroup2.pids.max: 77" "$T/conf/1051.conf"'
cp "$T/conf/1051.conf" "$T/before.conf"
mkdir -p "$T/brokenbin"; printf '#!/bin/sh\necho "hostname: x"\nexit 2\n' > "$T/brokenbin/awk"; chmod +x "$T/brokenbin/awk"
out="$(PATH="$T/brokenbin:$PATH" limits 512)"; rc=$?
check_sh "  ...a config that cannot be read whole is left as it was, and stops the build" '[ $rc -ne 0 ] && grep -q "that file is unchanged" <<<"$out" && cmp -s "$T/before.conf" "$T/conf/1051.conf" && [ "$(ls "$T/conf")" = 1051.conf ]'

# 2. SSH_KEY_SCOPE=per-agent generates distinct per-agent keypairs and emits keyscope=per-agent
fresh
out="$(run SSH_KEY_SCOPE=per-agent "$S" up mistral 2>&1)"; rc=$?
check_sh "SSH_KEY_SCOPE=per-agent creates mistral's dedicated keypair (#86)" '[ $rc -eq 0 ] && [ -f "$T/state/mistral/ssh/ai-sandbox" ]'
out="$(run SSH_KEY_SCOPE=per-agent "$S" up claude 2>&1)"; rc=$?
check_sh "SSH_KEY_SCOPE=per-agent creates a distinct keypair for claude (#86)" \
  '[ $rc -eq 0 ] && [ -f "$T/state/claude/ssh/ai-sandbox" ] && ! cmp -s "$T/state/mistral/ssh/ai-sandbox" "$T/state/claude/ssh/ai-sandbox"'
mkdir -p "$T/ct/1051/etc/ssh"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeExportHostKeyForWave70000000000000000 root@ct\n' > "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub"
out="$(run SSH_KEY_SCOPE=per-agent "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "sshinfo emits keyscope=per-agent when SSH_KEY_SCOPE=per-agent (#86)" '[ $rc -eq 0 ] && grep -qx "keyscope=per-agent" <<<"$out"'

# 3. cmd_export pins container host key (StrictHostKeyChecking yes + .known_hosts) when readable,
#    and falls back to accept-new (never StrictHostKeyChecking no + /dev/null) when unreadable
out="$(run SSH_KEY_SCOPE=per-agent "$S" export mistral 2>&1)"; rc=$?
check_sh "export says that the bundle pins the host key, and to export again after a rebuild (#100)" \
  'grep -q "the bundle pins the sandbox.s SSH host key" <<<"$out" && grep -q "copy ai-sandbox-mistral.known_hosts again" <<<"$out" && ! grep -q "StrictHostKeyChecking no" <<<"$out" && ! grep -q "only the IP changes" <<<"$out"'
check_sh "cmd_export pins host key in .known_hosts with StrictHostKeyChecking yes and per-agent key name (#86)" \
  '[ $rc -eq 0 ] && [ -f "$T/export/ai-sandbox-mistral.known_hosts" ] && grep -q "StrictHostKeyChecking yes" "$T/export/ssh-config" && grep -q "HostKeyAlias ai-sandbox-mistral" "$T/export/ssh-config" && grep -q "IdentityFile ~/.ssh/ai-sandbox-mistral" "$T/export/ssh-config" && ! grep -q "StrictHostKeyChecking no" "$T/export/ssh-config" && tar -tzf "$T/export/ai-sandbox-mistral-desktop.tar.gz" | grep -qx "ai-sandbox-mistral.known_hosts"'
mkdir -p "$T/tarbin"; printf '#!/bin/sh\numask > "%s/tar.umask"\nexec /usr/bin/tar "$@"\n' "$T" > "$T/tarbin/tar"; chmod +x "$T/tarbin/tar"
( umask 022; run PATH="$HERE/bin:$T/tarbin:$PATH" SSH_KEY_SCOPE=per-agent "$S" export mistral >/dev/null 2>&1 )
check_sh "the export tarball, which holds the private key, is never readable by others, not even while tar writes it (#98)" '[ "$(cat "$T/tar.umask" 2>/dev/null)" = 0077 ]'
rm -f "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub" "$T/export/ai-sandbox-mistral.known_hosts"
out="$(run SSH_KEY_SCOPE=per-agent "$S" export mistral 2>&1)"; rc=$?
check_sh "cmd_export without readable host key falls back to accept-new (never StrictHostKeyChecking no) (#86)" \
  '[ $rc -eq 0 ] && grep -q "StrictHostKeyChecking accept-new" "$T/export/ssh-config" && ! grep -q "StrictHostKeyChecking no" "$T/export/ssh-config" && ! grep -q "/dev/null" "$T/export/ssh-config"'
check_sh "export warns when it could not read the host key to pin it (#100)" \
  'grep -q "warning: could not read the sandbox.s SSH host key" <<<"$out" && grep -q "accept-new" <<<"$out" && ! grep -q "the bundle pins" <<<"$out" && ! grep -q "StrictHostKeyChecking no" <<<"$out"'

# 4. SANDBOX_USER=agent isolates SSH, emits user=agent in sshinfo, uses agent@ in cmd_ssh, and excludes /home/agent creds in rescue_archive
fresh
mkdir -p "$T/state/mistral"
printf 'MISTRAL_API_KEY=test-key\n' > "$T/state/mistral/secrets.env"; chmod 600 "$T/state/mistral/secrets.env"
out="$(run SANDBOX_USER=agent "$S" up mistral 2>&1)"; rc=$?
check_sh "SANDBOX_USER=agent writes PermitRootLogin no, AllowUsers agent, and /home/agent/.ssh/authorized_keys (#86/#94)" \
  '[ $rc -eq 0 ] && grep -qx "PermitRootLogin no" "$T/ct/1051/etc/ssh/sshd_config.d/05-ai-sandbox-user.conf" && grep -qx "AllowUsers agent" "$T/ct/1051/etc/ssh/sshd_config.d/05-ai-sandbox-user.conf" && [ -f "$T/ct/1051/home/agent/.ssh/authorized_keys" ]'
check_sh "  ...the agent's settings and key move to its home, and root's own key is gone (#99)" \
  '[ "$(cat "$T/ct/1051/home/agent/.vibe/.env")" = "MISTRAL_API_KEY=test-key" ] && [ -s "$T/ct/1051/home/agent/.vibe/config.toml" ] && [ ! -e "$T/ct/1051/root/.vibe" ] && [ ! -e "$T/ct/1051/root/.ssh/authorized_keys" ]'
check_sh "  ...which has the skeleton files, with ~/.local/bin on the PATH (#99)" \
  '[ "$(cat "$T/ct/1051/home/agent/.bashrc")" = "$(printf "%s\n" "# skel .bashrc" "" "export PATH=\"\$HOME/.local/bin:\$PATH\"")" ]'
check "  ...and cannot become root: sudo loses its setuid bit (#99)" [ "$(stat -c %a "$T/ct/1051/usr/bin/sudo")" = 755 ]
out="$(run SANDBOX_USER=games FORCE=1 RESCUE=0 "$S" up mistral 2>&1)"; rc=$?
check_sh "SANDBOX_USER may not be one of the system's own accounts (#99)" \
  '[ $rc -ne 0 ] && grep -q "SANDBOX_USER=games is a system account (uid=5)" <<<"$out" && grep -q "refused to configure SANDBOX_USER=.games." <<<"$out" && [ ! -e "$T/ct/1051/home/games" ]'
run SANDBOX_USER=agent FORCE=1 RESCUE=0 "$S" up mistral >/dev/null 2>&1
mkdir -p "$T/ct/1051/etc/ssh"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeAgentUserHostKeyWave70000000000000000 root@ct\n' > "$T/ct/1051/etc/ssh/ssh_host_ed25519_key.pub"
out="$(run SANDBOX_USER=agent "$S" sshinfo mistral 2>&1)"; rc=$?
check_sh "sshinfo emits user=agent under SANDBOX_USER=agent (#86)" '[ $rc -eq 0 ] && grep -qx "user=agent" <<<"$out"'
: > "$T/calls.log"
out="$(run SANDBOX_USER=agent "$S" ssh mistral id 2>&1)"; rc=$?
check_sh "cmd_ssh connects as agent@<ip> under SANDBOX_USER=agent (#86)" '[ $rc -eq 0 ] && grep -q -- "-- agent@192.168.3.77 id$" "$T/calls.log"'
out="$(run SANDBOX_USER=agent "$S" export mistral 2>&1)"; rc=$?
check_sh "cmd_export writes User agent under SANDBOX_USER=agent (#86)" '[ $rc -eq 0 ] && grep -q "User agent" "$T/export/ssh-config"'
printf 'dir: local\n\tpath %s/vz\n\tcontent backup,vztmpl\n' "$T" > "$T/storage.cfg"; mkdir -p "$T/vz/dump"
: > "$T/calls.log"
out="$(run SANDBOX_USER=agent STORAGE_CFG="$T/storage.cfg" MOCK_DUMPDIR="$T/vz/dump" MOCK_WORK='  /home/agent/proj: 1 modified, 0 new, 0 unpushed' FORCE=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "rescue_archive excludes /home/agent credential paths under SANDBOX_USER=agent (#86)" \
  '[ $rc -eq 0 ] && grep -q -- "--exclude-path /home/agent/.ssh/authorized_keys" "$T/calls.log" && grep -q -- "--exclude-path /home/agent/.vibe/.env" "$T/calls.log"'
# #98: a GUI Stop or a plain `down` does not know the SANDBOX_USER `up` was given
run SANDBOX_USER=agent "$S" up mistral >/dev/null 2>&1
mkdir -p "$T/ct/1051/home/second"; : > "$T/calls.log"
out="$(run STORAGE_CFG="$T/storage.cfg" MOCK_DUMPDIR="$T/vz/dump" MOCK_WORK='  /home/agent/proj: 1 modified, 0 new, 0 unpushed' FORCE=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "  ...and those of every home directory the CT has, with SANDBOX_USER unset (#98)" \
  '[ $rc -eq 0 ] && [ "$(grep -oE -- "--exclude-path /home/[^ ]+" "$T/calls.log" | cut -d/ -f3 | sort | uniq -c | awk "{print \$1 \$2}" | paste -sd" " -)" = "5agent 5second" ]'
out="$(run SANDBOX_USER=nobody "$S" up mistral 2>&1)"; rc=$?
check_sh "SANDBOX_USER=nobody is rejected (#86)" '[ $rc -ne 0 ] && grep -q "invalid SANDBOX_USER" <<<"$out"'

# 5. geminiproxy runs under dedicated _geminiproxy service user with ProtectSystem/ProtectHome/PrivateTmp
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin geminiproxy < "$(cd "$HERE/../.." && pwd)/examples/profiles/geminiproxy.sh"
mkdir -p "$T/state/geminiproxy"
printf 'DEEPSEEK_API_KEY=sk-test-wave7\n' > "$T/state/geminiproxy/secrets.env"; chmod 600 "$T/state/geminiproxy/secrets.env"
out="$(run DEEPSEEK_KEY_CHECK=off "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "geminiproxy systemd service runs as _geminiproxy with ProtectSystem/ProtectHome/PrivateTmp (#86)" \
  '[ $rc -eq 0 ] && grep -qx "User=_geminiproxy" "$T/ct/1065/etc/systemd/system/ai-sandbox-gemini-proxy.service" && grep -qx "ProtectSystem=strict" "$T/ct/1065/etc/systemd/system/ai-sandbox-gemini-proxy.service" && grep -qx "ProtectHome=yes" "$T/ct/1065/etc/systemd/system/ai-sandbox-gemini-proxy.service"'
rm -f "$PD"/*.sh

# 6. Mock hardening: MOCK_VZDUMP_FAIL aborts teardown without destroying CT; mock curl fails closed offline (#84)
fresh
printf 'dir: local\n\tpath %s/vz\n\tcontent backup,vztmpl\n' "$T" > "$T/storage.cfg"; mkdir -p "$T/vz/dump"
run "$S" up mistral >/dev/null 2>&1
out="$(run MOCK_VZDUMP_FAIL=1 STORAGE_CFG="$T/storage.cfg" MOCK_DUMPDIR="$T/vz/dump" MOCK_WORK='  /root/proj: 1 modified, 0 new, 0 unpushed' FORCE=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "MOCK_VZDUMP_FAIL causes rescue_archive failure and preserves CT (#84)" '[ $rc -ne 0 ] && [ -f "$T/conf/1051.conf" ] && grep -q "nothing was destroyed" <<<"$out"'
out="$(MOCK_T="$T" "$HERE/bin/curl" -fsS https://example.invalid/unmocked 2>&1)"; rc=$?
check_sh "mock curl fails closed (exit 22) for unmocked URLs instead of touching live network (#84)" '[ $rc -eq 22 ]'
# the pct mock runs a container's scripts on $T/ct/<id>: never one that could reach this machine
in_ct() { MOCK_T="$T" "$HERE/bin/lxc-attach" -n 1051 -- bash -c "$@" 2>&1; }
out="$(in_ct 'echo hi > /etc/x; cat /etc/x "$1"; echo "in $HOME, $1"' bash /etc/x)"
check_sh "mock pct moves a script's paths into the container's folder, and back in what it prints (#99)" '[ "$out" = "$(printf "hi\nhi\nin /root, /etc/x")" ] && [ -f "$T/ct/1051/etc/x" ]'
bad_scripts=0
for script in 'ls /' 'cd / && ls' 'd=/; ls "$d"etc' 'ls "/$x"' 'ls /*' 'ls //etc' 'ls /root/../..' 'cd ../.. && ls'; do
  out="$(in_ct "$script")"; rc=$?
  if [ $rc -ne 97 ] || ! grep -q "not running a script" <<<"$out"; then bad_scripts=$((bad_scripts+1)); echo "    ran: $script"; fi
done
check "  ...refuses one with a path that it cannot move (#99)" [ "$bad_scripts" -eq 0 ]
out="$(in_ct 'ls /etc >/dev/null && date')"; rc=$?
check_sh "  ...and gives them only a few harmless commands (#99)" '[ $rc -eq 127 ] && grep -q "date: command not found" <<<"$out"'

echo "== wave 8A: detached post-stop hook_lock (#92), ct_push_stdin dir modes (#93), SANDBOX_USER (#94), clobber & firewall timing (#95)"
# #92: detached post-stop (non-descendant PID, like systemd pve-container@<CTID>) passes through when live lifecycle holder owns lock
fresh
run "$S" up mistral >/dev/null 2>&1
bash -c '
  lock="$1"
  exec 9<>"$lock"
  flock -n 9 || exit 99
  s="$(cat "/proc/$$/stat")"; s="${s##*) }"; read -r -a sf <<<"$s"
  printf "%s %s down\n" "$$" "${sf[19]}" > "$lock"
  sleep 5
' _ "$T/lock/ai-sandbox.mistral.lock" &
holder=$!; sleep 0.3
out="$(run "$S" hook 1051 post-stop 2>&1)"; rc=$?
check_sh "detached post-stop passes through for live proc_start-verified lifecycle holder without deadlocking (#92)" \
  '[ $rc -eq 0 ] && grep -q "mistral operation in progress - post-stop hook passthrough" <<<"$out"'
out="$(run "$S" hook 1051 pre-start 2>&1)"; rc=$?
check_sh "non-ancestor pre-start still fails closed even for live lifecycle holder (#92)" \
  '[ $rc -ne 0 ] && grep -q "holds the mistral lock" <<<"$out"'
kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true

# #93: ct_push_stdin creates 0755 parent dirs for 444/644/755 files outside /root and 0700 for private files
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin geminiproxy < "$(cd "$HERE/../.." && pwd)/examples/profiles/geminiproxy.sh"
mkdir -p "$T/state/geminiproxy" "$T/state/claude"
printf 'DEEPSEEK_API_KEY=sk-test-wave8a\n' > "$T/state/geminiproxy/secrets.env"; chmod 600 "$T/state/geminiproxy/secrets.env"
printf 'ANTHROPIC_API_KEY=sk-ant-api-test-wave8a\n' > "$T/state/claude/secrets.env"; chmod 600 "$T/state/claude/secrets.env"
out="$(run DEEPSEEK_KEY_CHECK=off "$S" up geminiproxy 2>&1)"; rc=$?
check_sh "ct_push_stdin creates /usr/local/lib/ai-sandbox (755), /etc/gemini-cli (755), and /etc/ai-sandbox-gemini-proxy (700) (#93)" \
  '[ $rc -eq 0 ] && [ "$(stat -c %a "$T/ct/1065/usr/local/lib/ai-sandbox")" = "755" ] && [ "$(stat -c %a "$T/ct/1065/etc/gemini-cli")" = "755" ] && [ "$(stat -c %a "$T/ct/1065/etc/ai-sandbox-gemini-proxy")" = "700" ]'
out="$(run "$S" up claude 2>&1)"; rc=$?
check_sh "ct_push_stdin creates /etc/claude-code (755) and /root/.claude (700) (#93)" \
  '[ $rc -eq 0 ] && [ "$(stat -c %a "$T/ct/1052/etc/claude-code")" = "755" ] && [ "$(stat -c %a "$T/ct/1052/root/.claude")" = "700" ]'
rm -f "$PD"/*.sh

# #94: codexdeepseek catalog path honors SANDBOX_USER=agent
fresh
PD="$T/state/profiles"; mkdir -p "$PD"; chmod 755 "$PD"
dropin codexdeepseek < "$(cd "$HERE/../.." && pwd)/examples/profiles/codexdeepseek.sh"
mkdir -p "$T/state/codexdeepseek"
printf 'DEEPSEEK_API_KEY=sk-test-wave8a\n' > "$T/state/codexdeepseek/secrets.env"; chmod 600 "$T/state/codexdeepseek/secrets.env"
out="$(run SANDBOX_USER=agent DEEPSEEK_KEY_CHECK=off "$S" up codexdeepseek 2>&1)"; rc=$?
check_sh "codexdeepseek sets model_catalog_json to /home/agent/.codex/models.json under SANDBOX_USER=agent (#94)" \
  '[ $rc -eq 0 ] && grep -q '\''model_catalog_json = "/home/agent/.codex/models.json"'\'' "$T/ct/1058/home/agent/.codex/config.toml"'
rm -f "$PD"/*.sh

# #95: CLOBBER validation, CLOBBER=zero refuses non-block path, firewall reload runs AFTER pct create, and proxmox-firewall.service works
fresh
out="$(run CLOBBER=bogus "$S" up mistral 2>&1)"; rc=$?
check_sh "invalid CLOBBER value is rejected (#95)" '[ $rc -ne 0 ] && grep -q "invalid CLOBBER" <<<"$out"'
: > "$T/calls.log"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "firewall reload runs AFTER pct create and BEFORE pct start on full rebuild (#95)" \
  '[ $rc -eq 0 ] && awk "/^pct create /{c=NR} /^systemctl reload pve-firewall\\.service$/{r=NR} /^pct start /{s=NR} END{exit !(c>0 && r>c && s>r)}" "$T/calls.log"'
out="$(run CLOBBER=zero RESCUE=0 FORCE=1 "$S" down mistral 2>&1)"; rc=$?
check_sh "CLOBBER=zero refuses to zero-fill non-block path (prevents devtmpfs file creation) (#95)" \
  '[ $rc -eq 0 ] && grep -q "not a block device - refusing to zero-fill" <<<"$out"'
fresh
: > "$T/pve-firewall-inactive"
: > "$T/proxmox-firewall-active"
: > "$T/calls.log"
out="$(run "$S" up mistral 2>&1)"; rc=$?
check_sh "proxmox-firewall.service (PVE 8.2+/9) satisfies FIREWALL_REQUIRE_HOST=on and is reloaded before boot (#95)" \
  '[ $rc -eq 0 ] && grep -qx "systemctl reload proxmox-firewall.service" "$T/calls.log"'

echo
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
