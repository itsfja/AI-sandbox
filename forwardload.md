# AI-sandbox Forward Load

Prioritized remediation and improvement backlog produced from the December 2026
codebase evaluation covering **coding style**, **effectiveness**, **security**,
**usability**, and **documentation**.

Every item below is tracked as a GitHub issue (`#48`–`#64`, `#74`–`#86`,
`#92`–`#100`) and grouped into implementation waves aligned with this repository's focused-PR workflow.

---

## Priority Overview

| Wave | Theme | Issues | Status |
| --- | --- | --- | --- |
| **Wave 1 (P0)** | Correctness & high-impact security fixes | [#48](https://github.com/itsfja/AI-sandbox/issues/48), [#49](https://github.com/itsfja/AI-sandbox/issues/49), [#50](https://github.com/itsfja/AI-sandbox/issues/50), [#51](https://github.com/itsfja/AI-sandbox/issues/51) | Done ([#65](https://github.com/itsfja/AI-sandbox/pull/65)–[#68](https://github.com/itsfja/AI-sandbox/pull/68)) |
| **Wave 2 (P1)** | Credential, guard & drop-in hardening | [#52](https://github.com/itsfja/AI-sandbox/issues/52), [#53](https://github.com/itsfja/AI-sandbox/issues/53), [#54](https://github.com/itsfja/AI-sandbox/issues/54), [#55](https://github.com/itsfja/AI-sandbox/issues/55), [#56](https://github.com/itsfja/AI-sandbox/issues/56) | Done ([#70](https://github.com/itsfja/AI-sandbox/pull/70)) |
| **Wave 3 (P2)** | Validation, desktop hygiene, UX & docs | [#57](https://github.com/itsfja/AI-sandbox/issues/57), [#58](https://github.com/itsfja/AI-sandbox/issues/58), [#59](https://github.com/itsfja/AI-sandbox/issues/59), [#60](https://github.com/itsfja/AI-sandbox/issues/60), [#61](https://github.com/itsfja/AI-sandbox/issues/61), [#64](https://github.com/itsfja/AI-sandbox/issues/64) | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) |
| **Wave 4 (P3)** | Architecture decoupling & platform parity | [#62](https://github.com/itsfja/AI-sandbox/issues/62), [#63](https://github.com/itsfja/AI-sandbox/issues/63) | Done ([#72](https://github.com/itsfja/AI-sandbox/pull/72)) |
| **Wave 5 (P0)** | Trust boundaries, desktop & `geminiproxy` P0 fixes | [#74](https://github.com/itsfja/AI-sandbox/issues/74), [#75](https://github.com/itsfja/AI-sandbox/issues/75), [#76](https://github.com/itsfja/AI-sandbox/issues/76), [#77](https://github.com/itsfja/AI-sandbox/issues/77), [#78](https://github.com/itsfja/AI-sandbox/issues/78) | Done ([#87](https://github.com/itsfja/AI-sandbox/pull/87)) |
| **Wave 6 (P1)** | Firewall, remote dispatcher, locking & bake hardening | [#79](https://github.com/itsfja/AI-sandbox/issues/79), [#80](https://github.com/itsfja/AI-sandbox/issues/80), [#81](https://github.com/itsfja/AI-sandbox/issues/81), [#82](https://github.com/itsfja/AI-sandbox/issues/82), [#83](https://github.com/itsfja/AI-sandbox/issues/83) | Done ([#88](https://github.com/itsfja/AI-sandbox/pull/88)) |
| **Wave 7 (P2/P3)** | CI/testing, docs/governance & in-CT isolation | [#84](https://github.com/itsfja/AI-sandbox/issues/84), [#85](https://github.com/itsfja/AI-sandbox/issues/85), [#86](https://github.com/itsfja/AI-sandbox/issues/86) | Done ([#89](https://github.com/itsfja/AI-sandbox/pull/89)) |
| **Wave 8A (P0)** | Real-host critical regressions (`hook_lock`, `ct_push_stdin`, `SANDBOX_USER`, `clobber`/firewall) | [#92](https://github.com/itsfja/AI-sandbox/issues/92), [#93](https://github.com/itsfja/AI-sandbox/issues/93), [#94](https://github.com/itsfja/AI-sandbox/issues/94), [#95](https://github.com/itsfja/AI-sandbox/issues/95) | Done ([#101](https://github.com/itsfja/AI-sandbox/pull/101)) |
| **Wave 8B (P1)** | Deep security hardening (`work_guard`, `sandbox_ip`, `geminiproxy`, `rescue`, `guard_ct`, remote) | [#96](https://github.com/itsfja/AI-sandbox/issues/96), [#97](https://github.com/itsfja/AI-sandbox/issues/97), [#98](https://github.com/itsfja/AI-sandbox/issues/98) | In PR (`fix/96-guard-ip-hostkey`, `fix/97-geminiproxy-limits-installers`, `fix/98-rescue-limits-guard-remote`) |
| **Wave 8C (P2)** | Cross-platform CI (Windows/macOS), mock fidelity, timer & docs alignment | [#99](https://github.com/itsfja/AI-sandbox/issues/99), [#100](https://github.com/itsfja/AI-sandbox/issues/100) | In PR (`fix/99-ci-platforms-mocks-timer`, `fix/100-docs`) |

---

## Master Issue Index

| Issue | Priority | Category | Effort | Primary Files | Status | Summary |
| --- | --- | --- | --- | --- | --- | --- |
| [#48](https://github.com/itsfja/AI-sandbox/issues/48) | P0 | Effectiveness / Bug | S | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#65](https://github.com/itsfja/AI-sandbox/pull/65)) | Top-level default assignments override global settings in `config.env` (`AUTO_UPDATE`, `SANDBOX_TAG`, `RAW_URL`, `FW_DIR`, etc.); `update` and `status` skip `config.env`. |
| [#49](https://github.com/itsfja/AI-sandbox/issues/49) | P0 | Security | M | `ai-sandbox.sh`, `README.md`, `tests/run-tests.sh` | Done ([#66](https://github.com/itsfja/AI-sandbox/pull/66)) | Unrestricted outbound TCP/UDP port 53 allows bypassing `EGRESS_POLICY=strict` and probing LAN port 53; `lan-block` omits LAN multicast (`224.0.0.0/4`, `ff00::/8`). |
| [#50](https://github.com/itsfja/AI-sandbox/issues/50) | P0 | Effectiveness / Bug | S | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#67](https://github.com/itsfja/AI-sandbox/pull/67)) | `sandbox_work_findings()` fails silently on non-root Git repos due to Git 2.39 `safe.directory` checks (`2>/dev/null`). |
| [#51](https://github.com/itsfja/AI-sandbox/issues/51) | P0 | Effectiveness / Bug | XS | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#68](https://github.com/itsfja/AI-sandbox/pull/68)) | `provision_script()` swallows `apt-get install` failures with `\|\| true`, silently omitting `git`/`curl`/`jq` and weakening the work guard. |
| [#52](https://github.com/itsfja/AI-sandbox/issues/52) | P1 | Security | M | `ai-sandbox.sh`, `examples/profiles/*.sh` | Done ([#70](https://github.com/itsfja/AI-sandbox/pull/70)) | Stream secrets via a `ct_push_stdin` helper instead of host `/tmp` `mktemp` files; enforce `require_root_safe` + non-symlink checks on `$SECRETS_FILE`; validate Mistral `.env`. |
| [#53](https://github.com/itsfja/AI-sandbox/issues/53) | P1 | Security / Bug | XS | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#70](https://github.com/itsfja/AI-sandbox/pull/70)) | `guard_ct()` uses `grep -qw "$SANDBOX_TAG"`, matching hyphenated substrings (`not-ai-sandbox`, `ai-sandbox-prod`) and regex metacharacters. |
| [#54](https://github.com/itsfja/AI-sandbox/issues/54) | P1 | Security / Style | M | `ai-sandbox.sh`, `README.md`, `tests/run-tests.sh` | Done ([#70](https://github.com/itsfja/AI-sandbox/pull/70)) | Drop-in validation runs after `source` executes top-level code as root; `DROPIN_GUARDED_VARS` misses key globals; `declare -f` dumps the script twice per drop-in per run. |
| [#55](https://github.com/itsfja/AI-sandbox/issues/55) | P1 | Effectiveness / Bug | S | `examples/profiles/goosedeepseek.sh`, `tests/run-tests.sh` | Done ([#70](https://github.com/itsfja/AI-sandbox/pull/70)) | `goosedeepseek` writes required provider/keyring settings inside `profile_goosedeepseek_policy()`, breaking when `AGENT_HARDEN=off`. |
| [#56](https://github.com/itsfja/AI-sandbox/issues/56) | P1 | Effectiveness / Bug | S | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#70](https://github.com/itsfja/AI-sandbox/pull/70)) | Failed `bake` or `golden_leak_check()` leaves the build CT running instead of stopping it as documented. |
| [#57](https://github.com/itsfja/AI-sandbox/issues/57) | P2 | Effectiveness / Bug | XS | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) | `cmd_refresh_stub()` destroys and rebuilds stubs for agents configured with `MODE=rebuild` on every `bake`. |
| [#58](https://github.com/itsfja/AI-sandbox/issues/58) | P2 | Effectiveness / Bug | S | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) | `validate_cidr_or_ip()` accepts leading-zero IPv4 octets (`010.0.0.1`) and malformed IPv6 addresses (`1:2:3:4:5:6:7:8:9`, `:1:2`). |
| [#59](https://github.com/itsfja/AI-sandbox/issues/59) | P2 | Effectiveness / Bug | S | `ai-sandbox-remote.sh`, `ai-sandbox.ps1`, `ai-sandbox.sh`, `examples/profiles/codex.sh` | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) | Secret character-set and min-length checks differ between desktop/remote helpers and individual agent profiles. |
| [#60](https://github.com/itsfja/AI-sandbox/issues/60) | P2 | Security / Bug | S | `ai-sandbox.ps1`, `vscode-connect.sh`, `vscode-connect.ps1`, `ai-sandbox-remote.sh` | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) | Missing `--` before `PVE_HOST`, unvalidated `PVE_HOST` on non-`init` verbs, private-key `icacls` timing/silenced errors, tab-delimited `authorized_keys` gap, and narrow block stripping in `vscode-connect.sh`. |
| [#61](https://github.com/itsfja/AI-sandbox/issues/61) | P2 | Usability / Bug | XS | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) | `%-10s` misaligns 8 of 14 agents in `status`/`agents`; `cmd_up`/`cmd_down`/`cmd_purge` check `EUID` after `lock_or_die` (or omit it). |
| [#64](https://github.com/itsfja/AI-sandbox/issues/64) | P2 | Documentation | S | `README.md`, `cheatsheet.md`, `ai-sandbox.sh` | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) | Fix `vibedeepseek` omission, stale future-tense text, "five functions" comment, `cheatsheet.md` `status` columns, and add a Table of Contents to `README.md`. |
| [#62](https://github.com/itsfja/AI-sandbox/issues/62) | P3 | Coding Style | M | `ai-sandbox.sh`, `ai-sandbox-remote.sh`, `ai-sandbox.ps1`, `examples/profiles/*.sh` | Done ([#72](https://github.com/itsfja/AI-sandbox/pull/72)) | Decouple duplicated `BUILTIN_AGENTS`, hardcoded `$SecretNames`, repeated Node 22 installer snippets, and hand-assembled JSON/TOML loops. |
| [#63](https://github.com/itsfja/AI-sandbox/issues/63) | P3 | Usability | L | `ai-sandbox-desktop.sh`, `ai-sandbox.ps1`, `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#72](https://github.com/itsfja/AI-sandbox/pull/72)) | Add Linux/macOS desktop controller parity with `ai-sandbox.ps1`, forward remote commands in `ai-sandbox.ps1 ssh <agent> [cmd]`, and support configurable `LOCK_DIR` overrides. |
| [#74](https://github.com/itsfja/AI-sandbox/issues/74) | P0 | Security / Bug | M | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#87](https://github.com/itsfja/AI-sandbox/pull/87)) | Validate `sandbox_ip()` via host-side lookup, scrub/exclude secrets before `vzdump` rescue archives, and enforce `guard_ct()` before `work_guard`/`pct stop` in `down`/`purge`/CT verbs. |
| [#75](https://github.com/itsfja/AI-sandbox/issues/75) | P0 | Security / Bug | M | `vscode-connect.sh`, `vscode-connect.ps1`, `ai-sandbox-desktop.sh`, `ai-sandbox.ps1` | Done ([#87](https://github.com/itsfja/AI-sandbox/pull/87)) | Strictly validate `SSH_ALIAS`/`PVE_SCRIPT`/`PVE_KEY`/`PVE_HOST`, write keys atomically, and prepend managed `~/.ssh/config` blocks across all 4 desktop scripts (first-match-wins). |
| [#76](https://github.com/itsfja/AI-sandbox/issues/76) | P0 | Effectiveness / Bug | S | `ai-sandbox-desktop.sh`, `tests/run-remote-tests.sh` | Done ([#87](https://github.com/itsfja/AI-sandbox/pull/87)) | Fix stock macOS Bash 3.2 `set -u` empty-array crashes, remove `2>&1` private-key corruption, fix `read_settings` trailing whitespace, `awk` `Match`/case handling, and `init` edge cases. |
| [#77](https://github.com/itsfja/AI-sandbox/issues/77) | P0 | Security / Bug | M | `ai-sandbox.ps1`, `vscode-connect.ps1` | Done ([#87](https://github.com/itsfja/AI-sandbox/pull/87)) | Fix `[CmdletBinding()]` `ssh` arg hijacking, SID-based `Lock-KeyFile` stripping explicit ACEs, `Invoke-SshWithInput` `IOException`/quoting, PS 5.1 `agents --meta` stderr crash, UTF-8 settings, and `\z` regexes. |
| [#78](https://github.com/itsfja/AI-sandbox/issues/78) | P0 | Security / Bug | M | `examples/profiles/geminiproxy.sh`, `tests/test-gemini-proxy.mjs` | Done ([#87](https://github.com/itsfja/AI-sandbox/pull/87)) | Fix cross-provider API key leak, top-level async daemon crashes, fail-open `PROXY_TOKEN`, redirect SSRF, unbounded upstream/SSE/tool buffers, 413 delivery, and `/healthz` fail-closed. |
| [#79](https://github.com/itsfja/AI-sandbox/issues/79) | P1 | Security | M | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#88](https://github.com/itsfja/AI-sandbox/pull/88)) | Remove unscoped UDP 68->67 bypass, warn on empty `EGRESS_DNS` under `lan-block`, close IPv6/special-range gaps, support `INGRESS_SSH_ALLOW`, and fail closed / sync `pve-firewall` enforcement. |
| [#80](https://github.com/itsfja/AI-sandbox/issues/80) | P1 | Security | M | `ai-sandbox-remote.sh`, `tests/run-remote-tests.sh` | Done ([#88](https://github.com/itsfja/AI-sandbox/pull/88)) | Enforce `require_owner_safe` in `install-script`/`config_value`/`remote_secret`/`remote_key`, bound `remote_secret` stdin & file size, add `flock`+rollback to `remote_profile`/`rewrite_auth_keys`, tighten `restricted_re`. |
| [#81](https://github.com/itsfja/AI-sandbox/issues/81) | P1 | Security / Bug | S | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#88](https://github.com/itsfja/AI-sandbox/pull/88)) | Verify ancestor PID in `hook_lock()` before passthrough; move default `LOCK_DIR` to root-only `0700` `/run/ai-sandbox`, validate `GUARD_STAMP`, and defer `SHARED_LOCK`. |
| [#82](https://github.com/itsfja/AI-sandbox/issues/82) | P1 | Effectiveness / Bug | M | `ai-sandbox.sh`, `examples/profiles/copilotdeepseek.sh`, `tests/run-tests.sh` | Done ([#88](https://github.com/itsfja/AI-sandbox/pull/88)) | Fix `require_root_safe` `0002`–`0007` bypass, CSV globbing, work-guard fail-open/`.git/config`, `golden_leak_check`/`golden_strip_script` (preserve `/root/.cache/copilot`), Mistral `.env` synthesis, `clobber_disk`, atomic host writes. |
| [#83](https://github.com/itsfja/AI-sandbox/issues/83) | P1 | Security / Bug | S | `ai-sandbox.sh`, `examples/profiles/{codexdeepseek,geminiproxy,opencode,copilotdeepseek,goosedeepseek}.sh` | Done ([#88](https://github.com/itsfja/AI-sandbox/pull/88)) | Enforce `--proto '=https' --tlsv1.2` + same-FS locked auto-update, harden `codexdeepseek` host curl + pre-push `jq`, share `10#`-safe egress helper, and reject leading-zero token counts. |
| [#84](https://github.com/itsfja/AI-sandbox/issues/84) | P2 | Testing / CI | M | `.github/workflows/tests.yml`, `tests/*` | Done ([#89](https://github.com/itsfja/AI-sandbox/pull/89)) | Pin CI actions & `PSScriptAnalyzer`, harden `pct`/`vzdump`/`curl` mocks, fix test `/tmp` leaks, and add `pwsh`/desktop/`vscode-connect`/`geminiproxy` tests. |
| [#85](https://github.com/itsfja/AI-sandbox/issues/85) | P2 | Documentation | S | `README.md`, `cheatsheet.md`, `.gitattributes`, `SECURITY.md`, `.github/dependabot.yml` | Done ([#89](https://github.com/itsfja/AI-sandbox/pull/89)) | Reconcile post-Wave-4 & `geminiproxy` docs, document threat-model caveats, enforce LF on mocks/`.mjs`, and add `SECURITY.md`/`dependabot.yml`. |
| [#86](https://github.com/itsfja/AI-sandbox/issues/86) | P3 | Architecture / Security | L | `ai-sandbox.sh`, `ai-sandbox-remote.sh`, `examples/profiles/geminiproxy.sh` | Done ([#89](https://github.com/itsfja/AI-sandbox/pull/89)) | Support non-root `SANDBOX_USER` & `_geminiproxy` isolation, enforce `PIDS_MAX` cgroup2 cap, add `SSH_KEY_SCOPE=per-agent`, and pin `export` `known_hosts`. |
| [#92](https://github.com/itsfja/AI-sandbox/issues/92) | P0 | Effectiveness / Bug | S | `ai-sandbox.sh`, `tests/run-tests.sh` | Done ([#101](https://github.com/itsfja/AI-sandbox/pull/101)) | Fix real-Proxmox `post-stop` deadlock in `hook_lock()` when `lxc-pve-poststop-hook` runs under PID 1 (`pve-container@<CTID>.service`). |
| [#93](https://github.com/itsfja/AI-sandbox/issues/93) | P0 | Security / Bug | S | `ai-sandbox.sh`, `examples/profiles/geminiproxy.sh`, `tests/mock/bin/pct` | Done ([#101](https://github.com/itsfja/AI-sandbox/pull/101)) | Fix `ct_push_stdin` `0700` parent dirs breaking `_geminiproxy` and `/etc/<agent>` Layer-1 policies; keep `upstream.env` `0600 root:root` and widen `/healthz` wait. |
| [#94](https://github.com/itsfja/AI-sandbox/issues/94) | P0 | Security / Bug | M | `ai-sandbox.sh`, `examples/profiles/codexdeepseek.sh`, desktop scripts | Done ([#101](https://github.com/itsfja/AI-sandbox/pull/101)) | Fix `SANDBOX_USER != root` CLI symlinks (`/opt/uv`, `/usr/local/bin/claude`), `05-ai-sandbox-user.conf` order, drop-in config relocation, and desktop default `/home/<user>` folder. |
| [#95](https://github.com/itsfja/AI-sandbox/issues/95) | P0 | Security / Bug | S | `ai-sandbox.sh`, `tests/mock/bin/systemctl`, `tests/run-tests.sh` | Done ([#101](https://github.com/itsfja/AI-sandbox/pull/101)) | Guard `clobber_disk()` `CLOBBER=zero` with `lvchange -ay` + `[ -b ]`, reload firewall after `pct create`, and support PVE 8.2+/9 `proxmox-firewall.service`. |
| [#96](https://github.com/itsfja/AI-sandbox/issues/96) | P1 | Security | M | `ai-sandbox.sh`, `tests/run-tests.sh` | In PR (`fix/96-guard-ip-hostkey`) | Fix `work_guard` root `git` privesc, harden `sandbox_ip_for()` against guest IP+hostkey spoofing, and pin CT ed25519 host key in `cmd_ssh()`. |
| [#97](https://github.com/itsfja/AI-sandbox/issues/97) | P1 | Security | M | `examples/profiles/{geminiproxy,goosedeepseek,aiderdeepseek,copilotdeepseek}.sh`, `tests/test-gemini-proxy.mjs` | In PR (`fix/97-geminiproxy-limits-installers`) | Harden `geminiproxy` concurrency/backpressure/framing/`Host` checks, add HTTPS/TLS flags to `goosedeepseek`/`aiderdeepseek`, and atomically update `/etc/environment`. |
| [#98](https://github.com/itsfja/AI-sandbox/issues/98) | P1 | Security | M | `ai-sandbox.sh`, `ai-sandbox-remote.sh`, `ai-sandbox.ps1` | In PR (`fix/98-rescue-limits-guard-remote`) | Always exclude `/home/*` creds in `rescue_archive`, guard `apply_ct_limits` & `guard_ct`, expand `lan-block`/`DROPIN_GUARDED_VARS`, sanitize syslog & `config_value`, atomic `ai-sandbox.ps1` key write. |
| [#99](https://github.com/itsfja/AI-sandbox/issues/99) | P2 | Automation / CI | M | `.github/workflows/tests.yml`, `tests/*`, `ai-sandbox.sh` | In PR (`fix/99-ci-platforms-mocks-timer`) | Add `windows-latest` & `macos-latest` CI jobs, expand `tests/test-powershell.ps1` & mock fidelity, and pin `Environment=AUTO_UPDATE=check` in `ai-sandbox-bake.service`. |
| [#100](https://github.com/itsfja/AI-sandbox/issues/100) | P2 | Documentation | S | `ai-sandbox.sh`, `README.md`, `cheatsheet.md`, `SECURITY.md`, `forwardload.md` | In PR (`fix/100-docs`) | Fix `cmd_export` stdout and reconcile all `README.md`, `cheatsheet.md`, `SECURITY.md`, and `forwardload.md` contradictions & missing examples. |

*Effort key:* **XS** (< 30 min), **S** (1–2 hours), **M** (half day), **L** (1–2 days).

---

## Detailed Execution Plan

### Wave 1 — P0: Correctness & High-Impact Security Fixes *(Done)*

Completed on `main` via PRs [#65](https://github.com/itsfja/AI-sandbox/pull/65)–[#68](https://github.com/itsfja/AI-sandbox/pull/68):

1. **Fix `config.env` precedence for global variables ([#48](https://github.com/itsfja/AI-sandbox/issues/48))**
   - Defer defaults for `SANDBOX_TAG`, `HOOK_SNIPPET_DIR`, `AUTO_UPDATE`, `RAW_URL`, `STORAGE_CFG`, `FW_DIR`, `PVE_LXC_DIR`, and `SYSTEMD_UNIT_DIR` until after `load_config_file()` runs.
   - Ensure `cmd_update` and `cmd_status_all` load `${STATE_DIR}/config.env`.
   - **Verification:** Add mock tests in `tests/run-tests.sh` verifying `AUTO_UPDATE=off` and `SANDBOX_TAG` set in `config.env` take effect, while CLI env still wins.

2. **Harden DNS egress & LAN multicast in firewall rules ([#49](https://github.com/itsfja/AI-sandbox/issues/49))**
   - Introduce optional `EGRESS_DNS` (validated via `validate_cidr_or_ip`) to scope TCP/UDP 53 rules to explicit resolver IP(s).
   - Warn when `EGRESS_POLICY=strict` runs without `EGRESS_DNS`, and document the port-53 bypass risk.
   - Drop `224.0.0.0/4` and `ff00::/8` under `lan-block`.
   - **Verification:** Assert generated `.fw` rules for `lan-block`, `strict`, and `EGRESS_DNS` in `tests/run-tests.sh`.

3. **Fix work-guard Git ownership and swallowed `apt-get` errors ([#50](https://github.com/itsfja/AI-sandbox/issues/50), [#51](https://github.com/itsfja/AI-sandbox/issues/51))**
   - Pass `-c safe.directory='*'` to `git` commands inside `sandbox_work_findings()`.
   - Remove `|| true` from `apt-get install` in `provision_script()`.
   - **Verification:** Add dry-run tests covering non-root-owned Git repos and asserting no `|| true` on the base `apt-get install`.

---

### Wave 2 — P1: Credential, Guard & Lifecycle Hardening *(Done)*

Strengthen defense-in-depth and close lifecycle consistency bugs.

1. **Stream secrets directly into the CT and harden `$SECRETS_FILE` ([#52](https://github.com/itsfja/AI-sandbox/issues/52))**
   - Add `ct_push_stdin <dest> <mode>` in `ai-sandbox.sh` and migrate built-in and example profiles off host `/tmp` `mktemp` files for credentials.
   - Enforce `[ ! -L "$SECRETS_FILE" ]` and `require_root_safe "$SECRETS_FILE"` in `inject_credentials()`.
   - Validate Mistral `.env` keys before pushing `/root/.vibe/.env`.
   - **Verification:** Verify no secret temp files remain in `/tmp` on failure and symlinked/non-root `secrets.env` is refused.

2. **Tighten `guard_ct()` tag matching ([#53](https://github.com/itsfja/AI-sandbox/issues/53))**
   - Replace `grep -qw "$SANDBOX_TAG"` with exact delimiter-aware literal matching.
   - **Verification:** Add negative ownership-guard tests for `not-ai-sandbox` and `ai-sandbox-prod`.

3. **Improve drop-in profile safety & performance ([#54](https://github.com/itsfja/AI-sandbox/issues/54))**
   - Expand `DROPIN_GUARDED_VARS` to include `RAW_URL`, `AUTO_UPDATE`, `STORAGE_CFG`, `SHARED_LOCK`, `SSH_KEY_FILE`, `FIREWALL`, `AGENT_HARDEN`, and `EGRESS_POLICY`.
   - Reduce repeated `declare -f` serialization overhead across drop-ins, and clarify pre-source vs. post-source checks in `README.md`.
   - **Verification:** Add tests for guarded vars and verify `load_dropin_profiles` behavior across multiple installed drop-ins.

4. **Fix `goosedeepseek` under `AGENT_HARDEN=off` and failed `bake` CT state ([#55](https://github.com/itsfja/AI-sandbox/issues/55), [#56](https://github.com/itsfja/AI-sandbox/issues/56))**
   - Ensure `goosedeepseek` always writes its provider/keyring `config.yaml` even when `AGENT_HARDEN=off` (matching `mistral`).
   - Stop the build CT on failure in `report_bake_failure()` / `golden_leak_check()`.
   - **Verification:** Add `AGENT_HARDEN=off` test for `goosedeepseek` and assert CT is stopped after a failed bake/leak check.

---

### Wave 3 — P2: Validation, Desktop Hygiene, UX & Documentation *(Done)*

Clean up sharp edges, align cross-component validation, and sync documentation.

1. **Lifecycle & validation fixes ([#57](https://github.com/itsfja/AI-sandbox/issues/57), [#58](https://github.com/itsfja/AI-sandbox/issues/58), [#59](https://github.com/itsfja/AI-sandbox/issues/59))**
   - Skip `MODE=rebuild` agents in `cmd_refresh_stub()`.
   - Reject leading-zero IPv4 octets/prefixes and malformed IPv6 group counts in `validate_cidr_or_ip()`.
   - Reconcile secret character and length rules across `ai-sandbox.ps1`, `ai-sandbox-remote.sh`, `ai-sandbox.sh`, and `examples/profiles/codex.sh`.

2. **Desktop & remote SSH hygiene ([#60](https://github.com/itsfja/AI-sandbox/issues/60))**
   - Validate `PVE_HOST` consistently on all verbs and guard SSH invocations with `--`.
   - Surface `icacls` failures and tighten private-key file creation on Windows.
   - Support tab-delimited lines in `install_key()` and match any `(managed by ...)` block in `vscode-connect.sh`.

3. **CLI ergonomics & documentation sync ([#61](https://github.com/itsfja/AI-sandbox/issues/61), [#64](https://github.com/itsfja/AI-sandbox/issues/64))**
   - Widen `AGENT` column formatting to `%-17s` in `cmd_status_all()` and `cmd_agents()`.
   - Move `EUID` checks ahead of `lock_or_die()` (and add to `cmd_purge`).
   - Update `README.md`, `cheatsheet.md`, and `ai-sandbox.sh` comments for `vibedeepseek`, stale wording, `status` columns, and add a Table of Contents to `README.md`.

---

### Wave 4 — P3: Maintainability & Cross-Platform Parity *(Done)*

Completed on `main` via PR [#72](https://github.com/itsfja/AI-sandbox/pull/72):

1. **Decouple duplicated agent metadata & helpers ([#62](https://github.com/itsfja/AI-sandbox/issues/62))**
   - Expose profile metadata (built-in vs. drop-in, default secret variable name) from `ai-sandbox.sh` so `ai-sandbox-remote.sh` and `ai-sandbox.ps1` no longer maintain parallel hardcoded lists.
   - Provide shared helpers in `ai-sandbox.sh` for repeated profile patterns (`require_api_key`, `install_node22_snippet`, `json_object`).

2. **Linux/macOS desktop controller & developer ergonomics ([#63](https://github.com/itsfja/AI-sandbox/issues/63))**
   - Add a restricted-key Bash desktop controller (`ai-sandbox-desktop.sh`) matching `ai-sandbox.ps1`.
   - Forward extra command arguments in `ai-sandbox.ps1 ssh <agent> [cmd...]`.
   - Support a configurable `LOCK_DIR` for isolated dry-run tests.

---

### Wave 5 — P0: Trust Boundaries, Desktop & `geminiproxy` Critical Fixes *(Done)*

Close critical post-Wave-4 security and cross-platform breakage findings from the deep-dive audit:

1. **Host trust boundaries & guard ordering ([#74](https://github.com/itsfja/AI-sandbox/issues/74))**
   - Read container IP from the host (`lxc-info -n "$CTID" -iH` with strict validation via `validate_cidr_or_ip`) and guard `ssh-keygen -R` and `cmd_ssh` with `--`.
   - Scrub/exclude injected credentials before `vzdump` rescue archives.
   - Enforce `guard_ct()` before `work_guard`/`pct stop` in `cmd_down`, `cmd_purge`, `park_sandbox`, `cmd_hook pre-stop`, and CT-targeting verbs.

2. **`vscode-connect.*` validation & `~/.ssh/config` first-match-wins pinning ([#75](https://github.com/itsfja/AI-sandbox/issues/75))**
   - Validate `SSH_ALIAS`, `PVE_SCRIPT`, `PVE_KEY`, and `PVE_HOST`, add `--` to `probe()`/`Probe`, and write private keys/config/known_hosts atomically under `umask 077`.
   - Prepend managed `# BEGIN ai-sandbox-<agent>` blocks to the top of `~/.ssh/config` across all four desktop scripts so earlier `Host *` stanzas cannot override host-key pinning.

3. **`ai-sandbox-desktop.sh` macOS Bash 3.2 & key corruption fixes ([#76](https://github.com/itsfja/AI-sandbox/issues/76))**
   - Fix Bash 3.2 `set -u` empty-array crashes and remove `2>&1` private-key merge in `update_sandbox_entry()`.
   - Fix `read_settings` trailing whitespace, `..` checks, `awk` `Match`/case handling, quoted SSH config paths, `init` edge cases, and folder URI encoding.

4. **`ai-sandbox.ps1` `ssh` arg forwarding, `Lock-KeyFile` SID/ACE & PS 5.1 fixes ([#77](https://github.com/itsfja/AI-sandbox/issues/77))**
   - Parse `$args` manually (drop `[CmdletBinding()]`) so `ssh <agent> [cmd...]` never hijacks flags (`-d`, `-v`, `-c`, `-f`, `-n`, `-p`).
   - Use current-user SID + clean `.NET` `FileSecurity` in `Lock-KeyFile` (and `vscode-connect.ps1`), fix `Invoke-SshWithInput` `IOException`/quoting, wrap `agents --meta` for PS 5.1 stderr, save UTF-8 settings, use `\z` regexes, and honor `-Soft`.

5. **`geminiproxy.sh` crash, key-leak & proxy hardening ([#78](https://github.com/itsfja/AI-sandbox/issues/78))**
   - Select upstream API key strictly by target provider (no cross-provider fallback; warn on key over plaintext `http://`).
   - Wrap `http.createServer` in top-level `try/catch`, validate URLs/bodies/types/recursion/`__proto__`, fail closed on empty `PROXY_TOKEN`, disable `fetch()` redirects, bound upstream/SSE/tool buffers, cancel reader on close, fix 413 delivery, and fail closed on `/healthz`.

---

### Wave 6 — P1: Firewall, Remote Dispatcher, Locking & Bake Hardening *(Done)*

1. **Firewall egress & enforcement ([#79](https://github.com/itsfja/AI-sandbox/issues/79))** — Remove unscoped UDP 68->67 bypass, warn when `lan-block` runs without `EGRESS_DNS` (port 53 is then open to every LAN address: the DNS rules come before the LAN drops, so that a resolver on your LAN keeps working), close IPv6/special-range gaps, support `INGRESS_SSH_ALLOW`, and fail closed / sync `pve-firewall`.
2. **`ai-sandbox-remote.sh` hardening ([#80](https://github.com/itsfja/AI-sandbox/issues/80))** — Add `require_owner_safe` across `install-script`/`config_value`/`remote_secret`/`remote_key`, bound `remote_secret` reads & file size, add `flock`+rollback traps, tighten `restricted_re`, and lock down `--remote` env overrides.
3. **`hook_lock()` & `LOCK_DIR` hardening ([#81](https://github.com/itsfja/AI-sandbox/issues/81))** — Check ancestor PID in `hook_lock()`, move default `LOCK_DIR` to root-only `0700` `/run/ai-sandbox`, validate `GUARD_STAMP`, and defer `SHARED_LOCK`.
4. **Host correctness & bake gaps ([#82](https://github.com/itsfja/AI-sandbox/issues/82))** — Fix `require_root_safe` `0002`–`0007` bug, CSV globbing, work-guard fail-open/`.git/config`, `golden_leak_check`/`golden_strip_script` (preserve `/root/.cache/copilot`), Mistral `.env` synthesis, `clobber_disk`, and atomic host writes.
5. **Supply-chain fetches & shared profile validation ([#83](https://github.com/itsfja/AI-sandbox/issues/83))** — Enforce `--proto '=https' --tlsv1.2` + same-FS locked auto-update, harden `codexdeepseek` host curl, share `10#`-safe egress helper, and reject leading-zero token counts.

---

### Wave 7 — P2/P3: CI/Testing, Docs/Governance & In-CT Isolation *(Done)*

1. **CI supply chain, mock fidelity & test coverage ([#84](https://github.com/itsfja/AI-sandbox/issues/84))** — Pin CI actions & `PSScriptAnalyzer`, harden `pct`/`vzdump`/`curl` mocks, clean test `/tmp` dirs, and add `pwsh`/desktop/`vscode-connect`/`geminiproxy` tests.
2. **Documentation sync & repo governance ([#85](https://github.com/itsfja/AI-sandbox/issues/85))** — Sync `README.md`/`cheatsheet.md`, document threat-model caveats, enforce LF on mocks/`.mjs`, and add `SECURITY.md`/`dependabot.yml`.
3. **Non-root in-CT isolation & per-agent SSH keys ([#86](https://github.com/itsfja/AI-sandbox/issues/86))** — Support non-root `SANDBOX_USER` & `_geminiproxy` service-user isolation, add `PIDS_MAX` cgroup2 cap, support `SSH_KEY_SCOPE=per-agent`, and pin `export` `known_hosts`.

---

### Wave 8 — P0–P2: Real-Host Regressions, Deeper Hardening & Cross-Platform CI

1. **8A: real-host regressions ([#92](https://github.com/itsfja/AI-sandbox/issues/92)–[#95](https://github.com/itsfja/AI-sandbox/issues/95))** *(Done)* — `post-stop` deadlock in `hook_lock()`, `ct_push_stdin` folder modes, `SANDBOX_USER` CLI paths and desktop folder, `CLOBBER=zero` on an inactive volume, and the firewall reload after `pct create`.
2. **8B: work guard, sandbox IP and host key ([#96](https://github.com/itsfja/AI-sandbox/issues/96))** — Run the guard's `git` as the repo owner, not as container root; check the sandbox's address against the host's neighbour table and its pinned MAC; pin the host key in `ssh`.
3. **8B: `geminiproxy` and installers ([#97](https://github.com/itsfja/AI-sandbox/issues/97))** — Limit requests and memory in flight, wait for slow clients, bound upstream errors, check `Host`; HTTPS-only installers; replace `/etc/environment` lines instead of adding to them.
4. **8B: rescue, limits, guard, dispatcher ([#98](https://github.com/itsfja/AI-sandbox/issues/98))** — Leave credentials in every home directory out of rescue archives; write `PIDS_MAX` safely and check it at GUI Start; read every tag in `guard_ct()`; drop the transitional IPv6 and benchmark ranges; clean config values and log lines.
5. **8C: CI, mocks and bake timer ([#99](https://github.com/itsfja/AI-sandbox/issues/99))** — Run the PowerShell tests on Windows and the desktop tests on macOS; a `pct` mock that runs the container scripts; pin the timer's `AUTO_UPDATE` so a weekly bake never installs code.
6. **8C: documentation ([#100](https://github.com/itsfja/AI-sandbox/issues/100))** — Bring `export`'s message, `README.md`, `cheatsheet.md`, `SECURITY.md` and this file in line with the code.

---

## Tracking Hygiene

- Reference the corresponding issue (`Fixes #NN`) in each PR and keep CI green (`bash -n`, `node --check`, `shellcheck -S warning`, `tests/run-tests.sh`, `tests/run-remote-tests.sh`, `tests/run-desktop-tests.sh`, `tests/test-gemini-proxy.mjs`, `tests/test-powershell.ps1`, and `PSScriptAnalyzer`).
- As waves complete, mark items done here or roll completed milestones into the [README Roadmap](README.md#roadmap).
