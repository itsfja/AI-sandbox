# AI-sandbox Forward Load

Prioritized remediation and improvement backlog produced from the December 2026
codebase evaluation covering **coding style**, **effectiveness**, **security**,
**usability**, and **documentation**.

Every item below is tracked as a GitHub issue (`#48`–`#64`) and grouped
into implementation waves aligned with this repository's focused-PR workflow.

---

## Priority Overview

| Wave | Theme | Issues | Status |
| --- | --- | --- | --- |
| **Wave 1 (P0)** | Correctness & high-impact security fixes | [#48](https://github.com/itsfja/AI-sandbox/issues/48), [#49](https://github.com/itsfja/AI-sandbox/issues/49), [#50](https://github.com/itsfja/AI-sandbox/issues/50), [#51](https://github.com/itsfja/AI-sandbox/issues/51) | Done ([#65](https://github.com/itsfja/AI-sandbox/pull/65)–[#68](https://github.com/itsfja/AI-sandbox/pull/68)) |
| **Wave 2 (P1)** | Credential, guard & drop-in hardening | [#52](https://github.com/itsfja/AI-sandbox/issues/52), [#53](https://github.com/itsfja/AI-sandbox/issues/53), [#54](https://github.com/itsfja/AI-sandbox/issues/54), [#55](https://github.com/itsfja/AI-sandbox/issues/55), [#56](https://github.com/itsfja/AI-sandbox/issues/56) | Done ([#70](https://github.com/itsfja/AI-sandbox/pull/70)) |
| **Wave 3 (P2)** | Validation, desktop hygiene, UX & docs | [#57](https://github.com/itsfja/AI-sandbox/issues/57), [#58](https://github.com/itsfja/AI-sandbox/issues/58), [#59](https://github.com/itsfja/AI-sandbox/issues/59), [#60](https://github.com/itsfja/AI-sandbox/issues/60), [#61](https://github.com/itsfja/AI-sandbox/issues/61), [#64](https://github.com/itsfja/AI-sandbox/issues/64) | Done ([#71](https://github.com/itsfja/AI-sandbox/pull/71)) |
| **Wave 4 (P3)** | Architecture decoupling & platform parity | [#62](https://github.com/itsfja/AI-sandbox/issues/62), [#63](https://github.com/itsfja/AI-sandbox/issues/63) | In PR (`fix/wave-4`) |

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
| [#62](https://github.com/itsfja/AI-sandbox/issues/62) | P3 | Coding Style | M | `ai-sandbox.sh`, `ai-sandbox-remote.sh`, `ai-sandbox.ps1`, `examples/profiles/*.sh` | In PR (`fix/wave-4`) | Decouple duplicated `BUILTIN_AGENTS`, hardcoded `$SecretNames`, repeated Node 22 installer snippets, and hand-assembled JSON/TOML loops. |
| [#63](https://github.com/itsfja/AI-sandbox/issues/63) | P3 | Usability | L | `ai-sandbox-desktop.sh`, `ai-sandbox.ps1`, `ai-sandbox.sh`, `tests/run-tests.sh` | In PR (`fix/wave-4`) | Add Linux/macOS desktop controller parity with `ai-sandbox.ps1`, forward remote commands in `ai-sandbox.ps1 ssh <agent> [cmd]`, and support configurable `LOCK_DIR` overrides. |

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

### Wave 4 — P3: Maintainability & Cross-Platform Parity

Longer-term structural improvements to keep the codebase clean as more agents are added.

1. **Decouple duplicated agent metadata & helpers ([#62](https://github.com/itsfja/AI-sandbox/issues/62))**
   - Expose profile metadata (built-in vs. drop-in, default secret variable name) from `ai-sandbox.sh` so `ai-sandbox-remote.sh` and `ai-sandbox.ps1` no longer maintain parallel hardcoded lists.
   - Provide shared helpers in `ai-sandbox.sh` for repeated profile patterns (e.g., Node 22 installation, key validation, JSON/file pushing).

2. **Linux/macOS desktop controller & developer ergonomics ([#63](https://github.com/itsfja/AI-sandbox/issues/63))**
   - Add a restricted-key Bash desktop controller matching `ai-sandbox.ps1`.
   - Forward extra command arguments in `ai-sandbox.ps1 ssh <agent> [cmd...]`.
   - Support a configurable `LOCK_DIR` for unprivileged local runs of `tests/run-tests.sh`.

---

## Tracking Hygiene

- Reference the corresponding issue (`Fixes #NN`) in each PR and keep CI green (`bash -n`, `shellcheck -S warning`, `tests/run-tests.sh`, `tests/run-remote-tests.sh`, and `PSScriptAnalyzer`).
- As waves complete, mark items done here or roll completed milestones into the [README Roadmap](README.md#roadmap).
