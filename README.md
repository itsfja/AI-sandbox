# AI-sandbox

Single-use, auto-rebuild Linux container (LXC) sandboxes for AI coding
agents on Proxmox VE. Each agent gets its own disposable container,
provisioned on every build with the agent's current CLI, its credential,
and a default-deny configuration: a contained place to let an agent work
with full outbound internet access, without handing it your machine.

AI-sandbox is the generalisation of
[mistral-sandbox](https://github.com/itsfja/mistral-sandbox), which
stays as it is. All of its safety machinery (ownership guard, work-loss
guard, rescue archive, egress firewall, GUI trap, self-check) is carried
over; what is new is that the agent is a pluggable **profile**
and that several agents can run side by side.

| Agent | Profile | Status |
| --- | --- | --- |
| Mistral Vibe CLI | `mistral` | available |
| Claude Code | `claude` | available |
| Gemini CLI | `gemini` | available |
| Claude Code on DeepSeek | `deepseek` | available |
| Mistral Vibe on DeepSeek | `vibedeepseek` | available |
| anything else (examples: OpenAI Codex CLI, OpenCode, Crush, Copilot, Qwen Code, Cline, Aider, Goose, and Gemini CLI on DeepSeek or another OpenAI-compatible API, `geminiproxy`) | drop-in profile | available (see [Writing a profile](#writing-a-profile)) |

See [Roadmap](#roadmap) for what is coming and the design decisions behind it.
For day-to-day commands on one page, see [cheatsheet.md](cheatsheet.md).

## Contents

- [Design](#design)
- [Requirements](#requirements)
- [Quick start (step by step)](#quick-start-step-by-step)
- [Agents](#agents) ([Writing a profile](#writing-a-profile))
- [Configuration](#configuration)
- [Golden template (bake)](#golden-template-bake)
- [Driving it from your desktop (restricted key)](#driving-it-from-your-desktop-restricted-key)
- [From your desktop (export)](#from-your-desktop-export)
- [Coding from the sandbox in VS Code (Remote-SSH)](#coding-from-the-sandbox-in-vs-code-remote-ssh)
- [GUI-driven lifecycle (Proxmox right-click)](#gui-driven-lifecycle-proxmox-right-click)
- [Ownership guard](#ownership-guard)
- [Connector & egress hardening](#connector--egress-hardening)
- [Subcommands](#subcommands)
- [Self-check and update](#self-check-and-update)
- [Credentials (rotation and revocation)](#credentials-rotation-and-revocation)
- [Provisioning hooks](#provisioning-hooks)
- [Auto-rebuild on host boot (optional)](#auto-rebuild-on-host-boot-optional)
- [Troubleshooting](#troubleshooting)
- [Tests](#tests)
- [Roadmap](#roadmap)
- [Security notes](#security-notes)

## Design

- **Single use** — nothing persists between sessions. `up` (or a GUI
  Start) never resumes an old container: it destroys any existing one and
  rebuilds from the template, so every session starts clean.
- **One instance per agent** — each agent has its own CTID, hostname
  (`ai-sandbox-<agent>`), MAC, credential store, and lock, so a Mistral
  sandbox and a Claude sandbox can run at the same time without
  touching each other. One SSH keypair serves every instance, unless you
  ask for one each (`SSH_KEY_SCOPE=per-agent`).
- **Profiles** — everything agent-specific (CLI install, version check,
  credential injection, default-deny policy config, VS Code extension ID)
  lives in a small set of `profile_<agent>_*` functions; everything else
  is agent-neutral.
- **Internet-enabled** — unrestricted outbound net by default (minus your
  LAN, see egress below): the agent can download any tool it needs and
  search or fetch the web.
- **Credential store** — each agent's credential lives on the host in
  `/root/.ai-sandbox/<agent>/secrets.env` (mode 600) and is re-injected
  into every rebuild in the form that agent expects. It never lives in
  this repository.
- **SSH-kept** — a dedicated sandbox keypair is retained on the host
  (`/root/.ai-sandbox/ssh/ai-sandbox`), generated on the first build and
  injected into every rebuild of every instance. Override with
  `SSH_PUBKEY` to reuse an existing key instead.
- **MAC-kept** — each instance's MAC is generated once, retained on the
  host (`/root/.ai-sandbox/<agent>/mac`), and pinned on every rebuild, so
  one DHCP reservation per agent fixes its IP forever.
- **GUI-trapped** — the Proxmox GUI drives the lifecycle: right-click
  Stop = disk clobber + a freshly built, never-booted stub (about a
  minute after the Stop task ends); Start = boot that stub and provision
  it. Restart is not supported: use Stop, then Start. One shared `pct`
  hookscript shim serves every instance and maps the CT back to its
  agent by hostname.
- **Clobbered** — on stop, the rootfs is discarded (`CLOBBER=discard`) or
  zero-filled (`CLOBBER=zero`) and the CT is replaced by a pristine,
  unprovisioned stopped stub.
- **Ownership-guarded** — every destroy or clobber first verifies the CT
  carries the `ai-sandbox` tag and the instance hostname. Anything else
  at that CTID aborts loudly instead of being destroyed; in the GUI, the
  task fails closed.
- **Work-guarded** — no teardown silently incinerates unextracted work:
  a running sandbox is scanned for git repos, whoever owns them, with
  uncommitted changes, meaningful new files, or unpushed commits (tool
  caches under `node_modules`, `.cache` or `.tmp` are skipped; a repo git
  cannot read, or whose commits it cannot count, counts as work). In a home
  directory under `/home`, git runs as that directory's owner, not as root.
  Findings abort the teardown
  (interactive default-No; fail-closed when unattended) unless
  `FORCE=1`, and an approved teardown is rescue-archived with `vzdump`
  first.
- **Hardened** — every build injects the agent's default-deny config
  (connectors, MCP servers, and auto-approve all off) and a host-side
  Proxmox egress firewall that blocks your LAN. See
  [Connector & egress hardening](#connector--egress-hardening).
- **Self-checking** — `up` and `bake` sha256-check the script against
  `main` and tell you when it differs. Installing that copy is your call
  (`update`, or `AUTO_UPDATE=on`); a GUI Start never fetches code.
- **Configurable without your shell** — settings can live in
  `config.env` files on the host, so GUI Start/Stop (which run without
  your environment) honour them too.

## Requirements

- Proxmox VE 8.x; run on the host as root (uses `pct` / `pveam` / `pvesm`).
- A bridge with DHCP (default `vmbr0`).
- A storage pool for the rootfs (default `local-lvm`).
- The Proxmox firewall turned on for the Datacenter. It is off on a new
  Proxmox install, and `up` refuses to start a sandbox without it (see
  [step 3](#3-check-four-host-settings-a-few-minutes)).
- Internet access from the host (the build downloads the container
  template, the toolchain, and the agent CLI).

## Quick start (step by step)

Every command below runs in a root shell on the Proxmox VE host itself.
(To run the lifecycle from a Windows, Linux or macOS desktop instead, set
this up once and then see
[Driving it from your desktop](#driving-it-from-your-desktop-restricted-key).)
The examples use the `mistral` agent; `/root/ai-sandbox.sh agents`
lists every agent this copy of the script knows.

```bash
sudo -i
```

### 1. Download the script to the host

```bash
curl -fsSL https://raw.githubusercontent.com/itsfja/AI-sandbox/main/ai-sandbox.sh -o /root/ai-sandbox.sh
chmod +x /root/ai-sandbox.sh
/root/ai-sandbox.sh          # prints usage; no side effects
/root/ai-sandbox.sh agents   # lists the agent profiles and their CTIDs
```

Prefer git? `git clone https://github.com/itsfja/AI-sandbox.git` and use
the script from the checkout; every later step is identical. A curl copy
tells you when `main` has moved on, and `/root/ai-sandbox.sh update`
installs it (see [Self-check and update](#self-check-and-update)); a git
checkout is updated with `git pull` instead, and the script never rewrites
it.

### 2. Add the agent's credential (one time per agent)

```bash
mkdir -p /root/.ai-sandbox/mistral && chmod 700 /root/.ai-sandbox
printf 'MISTRAL_API_KEY=paste_your_key_here\n' > /root/.ai-sandbox/mistral/secrets.env
chmod 600 /root/.ai-sandbox/mistral/secrets.env
```

What goes in `secrets.env` depends on the agent; see
[Agents](#agents). Never paste a real key anywhere except this file — not
into issues, PRs, chats, or screenshots. If you skip this step, builds
still work, but the agent falls back to its own interactive sign-in.

### 3. Check four host settings (a few minutes)

```bash
pct list       # the agent's CTID (mistral: 1051) must not already be in use
pvesm status   # find your rootfs storage name; default expected: local-lvm
ip -br link show type bridge    # list bridges; default expected: vmbr0
pve-firewall status             # must say enabled/running, not disabled
```

**If the firewall is disabled, turn it on.** The rules that keep a sandbox
off your LAN are Proxmox firewall rules, and Proxmox ignores them while its
own firewall is off. So `up` stops with `refusing to start an unfiltered
sandbox` until you set, in the Proxmox web UI, **Datacenter > Firewall >
Options > Firewall: Yes**. From then on Proxmox also protects the host
itself: its web UI (8006) and SSH (22) stay open to the host's own network,
and everything else is blocked. Read
[what to allow first](#2-host-enforced-proxmox-lxc-firewall-outside-container-control)
if you reach the host from another network, such as a VPN, or if it serves
anything else, such as a file share. Your other VMs and containers are not
affected, unless you gave them firewall rules of their own.

Confirm the bridge actually carries working DHCP. Best signal: what your
existing CTs already use:

```bash
grep -H net0 /etc/pve/lxc/*.conf 2>/dev/null || echo "no existing CTs — use the DHCP probe below"
```

On a fresh node, probe the candidate bridge for a DHCP server without
creating any CT (one real DHCPDISCOVER is sent; the offered address is
never applied):

```bash
timeout 60 dhclient -1 -d -sf /bin/true -lf /dev/null -pf /tmp/dhcptest.pid vmbr0 \
  && echo "DHCP reachable on vmbr0" || echo "no DHCP answer on vmbr0"
```

Or skip the probe and treat `up`'s `container started but no IP` error
as the check: `purge` the half-built CT, fix DHCP, and run `up` again.

If anything differs from the defaults, put it in a config file so every
command — and the GUI — picks it up (see [Configuration](#configuration)):

```bash
printf 'STORAGE=my-pool\nBRIDGE=vmbr1\n' > /root/.ai-sandbox/config.env
chmod 600 /root/.ai-sandbox/config.env
```

### 4. Build the sandbox

```bash
/root/ai-sandbox.sh up mistral
```

The first run downloads the container template, generates the retained
SSH keypair, provisions the toolchain and the agent CLI, and deploys the
GUI hookscript shim — expect a few minutes. It ends with `sandbox ready.`
followed by the ssh line. If you do not see both lines, it failed: read
the message above them and check [Troubleshooting](#troubleshooting).

### 5. Get inside

```bash
/root/ai-sandbox.sh ssh mistral
```

That is shorthand for `ssh -i /root/.ai-sandbox/ssh/ai-sandbox root@<ip>`,
except that it first reads the sandbox's SSH host key from inside the
container, and connects to nothing that answers with another key. Add a
command to run just that (`/root/ai-sandbox.sh ssh mistral vibe --version`).
There is no root password: a plain `ssh root@<ip>` without the key asks
for one and never gets in. Then start the agent (`vibe` for Mistral).
Other doors in:

- `/root/ai-sandbox.sh shell mistral` on the **host** — a root shell in
  the CT (`pct enter`, no password).
- Your desktop or VS Code: see [From your desktop](#from-your-desktop-export)
  and [VS Code](#coding-from-the-sandbox-in-vs-code-remote-ssh).
- The Proxmox GUI **console** never opens, by design: root has no
  password and root SSH is key-only.

### 6. When you are done

```bash
/root/ai-sandbox.sh down mistral
```

The disk is clobbered and the sandbox is parked as a fresh, stopped stub:
nothing from your session is recoverable from it. The credential store
and SSH keypair stay on the host. Next session: `up` again, or
right-click Start on the stub in the Proxmox GUI. `purge` removes the CT
from the tree entirely.

## Agents

Each agent is an instance with its own CTID, hostname, MAC, credential
store and lock. Defaults:

| Agent | CTID | Hostname | `secrets.env` | Policy file in the CT |
| --- | --- | --- | --- | --- |
| `mistral` | 1051 | `ai-sandbox-mistral` | `MISTRAL_API_KEY=<key>` and/or `DEEPSEEK_API_KEY=<key>` → `/root/.vibe/.env` | `/root/.vibe/config.toml` (mode 400) |
| `claude` | 1052 | `ai-sandbox-claude` | `ANTHROPIC_API_KEY=` or `CLAUDE_CODE_OAUTH_TOKEN=` → `/root/.claude/settings.json` | `/etc/claude-code/managed-settings.json` |
| `gemini` | 1053 | `ai-sandbox-gemini` | `GEMINI_API_KEY=<key>` → `/root/.gemini/.env` | `/etc/gemini-cli/settings.json` |
| `codex` (example drop-in) | 1054 | `ai-sandbox-codex` | `OPENAI_API_KEY=<key>` → `codex login --with-api-key` | `/etc/codex/requirements.toml` (mode 444) |
| `opencode` (example drop-in) | 1056 | `ai-sandbox-opencode` | `DEEPSEEK_API_KEY=<key>` → `/root/.config/opencode/opencode.json` | `/etc/opencode/opencode.json` (mode 444) |
| `codexdeepseek` (example drop-in) | 1058 | `ai-sandbox-codexdeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.codex/config.toml` | `/etc/codex/requirements.toml` (mode 444) |
| `crushdeepseek` (example drop-in) | 1059 | `ai-sandbox-crushdeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.config/crush/crush.json` | `/etc/crush/crush.json` (mode 444; defaults, see below) |
| `copilotdeepseek` (example drop-in) | 1060 | `ai-sandbox-copilotdeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.copilot/providers.json` | `/etc/github-copilot/managed-settings.json` (mode 444) |
| `qwencodedeepseek` (example drop-in) | 1061 | `ai-sandbox-qwencodedeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.qwen/.env` | `/etc/qwen-code/settings.json` (mode 444) |
| `clinedeepseek` (example drop-in) | 1062 | `ai-sandbox-clinedeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.cline/data/settings/providers.json` | `/root/.cline/data/settings/global-settings.json` (defaults, see below) |
| `aiderdeepseek` (example drop-in) | 1063 | `ai-sandbox-aiderdeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.aider.conf.yml` | `AIDER_*` defaults in `/etc/environment` (see below) |
| `goosedeepseek` (example drop-in) | 1064 | `ai-sandbox-goosedeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.config/goose/secrets.yaml` | `/root/.config/goose/config.yaml` (defaults, see below) |
| `geminiproxy` (example drop-in) | 1065 | `ai-sandbox-geminiproxy` | `DEEPSEEK_API_KEY=` or `OPENAI_API_KEY=` → `/etc/ai-sandbox-gemini-proxy/upstream.env` | as `gemini` |
| `deepseek` | 1055 | `ai-sandbox-deepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.claude/settings.json` | as `claude` |
| `vibedeepseek` | 1057 | `ai-sandbox-vibedeepseek` | `DEEPSEEK_API_KEY=<key>` → `/root/.vibe/.env` | as `mistral` |

Override an agent's CTID with `CTID=` in its `config.env`. Instances do
not share locks, so `up mistral` and a GUI Start of another agent can run
at once; a short shared lock only serialises first-time keypair
generation, the template download, and writing the hook shim.

`status` without an agent lists every ai-sandbox CT on the node:

```text
# /root/ai-sandbox.sh status
AGENT      CTID   STATE    IP              PROVISIONED
mistral    1051   running  192.168.3.77    yes
```

`PROVISIONED` (and `running, provisioned` in `status <agent>`) means the
last build finished every provisioning step; the mark lives in
`/root/.ai-sandbox/<agent>/provisioned` and is cleared by every rebuild,
park, and destroy. `NO` on a running CT means provisioning failed, which
the Proxmox task status does not show (see
[Troubleshooting](#troubleshooting)).

### Mistral (`mistral`)

- **Credential**: a **Vibe** key from chat.mistral.ai (Code > Vibe CLI),
  not a Studio key. Both authenticate against the API, but only a Vibe key
  carries the Vibe Code entitlement — a Studio key leaves every prompt
  failing with `Invalid API key` (see Troubleshooting). Only one Vibe key
  exists at a time: creating a new one revokes the previous one wherever
  it was used.
- **Inside**: `vibe` (the CLI) and `vibe-acp`; `/whoami` shows which
  credentials are in use, `/model` switches presets.
- **VS Code extension**: `mistralai.mistral-vibe-code`; it reads the
  injected `/root/.vibe/.env`, so it comes up authenticated.
- **DeepSeek's models (optional)**: with a DeepSeek Platform key in the
  same `secrets.env`, every rebuild adds DeepSeek to Vibe as a second
  provider, through its OpenAI-compatible API: `/model` lists
  `deepseek-v4-pro` and `deepseek-flash` beside Mistral's models. Set the
  key from the desktop with
  `.\ai-sandbox.ps1 secret mistral -Name DEEPSEEK_API_KEY` (Linux/macOS:
  `./ai-sandbox-desktop.sh secret mistral --name DEEPSEEK_API_KEY`; it leaves
  `MISTRAL_API_KEY` alone), or add a `DEEPSEEK_API_KEY=<key>` line on the
  host; then `up mistral`. The key stays in `/root/.vibe/.env`, and
  `config.toml` only names it. Vibe starts on its usual default model
  unless `VIBE_MODEL=` in `/root/.ai-sandbox/mistral/config.env` names
  another, such as `VIBE_MODEL=deepseek-v4-pro`. A DeepSeek key without a
  Mistral key works too: Vibe then starts on `deepseek-v4-pro` and never
  asks for a Mistral sign-in. Vibe's cost readout does not know DeepSeek's
  prices; platform.deepseek.com shows the real usage. For a sandbox of its
  own that always starts on DeepSeek, use
  [`vibedeepseek`](#mistral-vibe-on-deepseek-vibedeepseek) instead.

### Claude Code (`claude`)

CT 1052, hostname `ai-sandbox-claude`.

- **Credential**, one line in `/root/.ai-sandbox/claude/secrets.env`:
  - `ANTHROPIC_API_KEY=...`: a Claude Console API key (API billing). The
    first interactive `claude` in each session asks once whether to use it.
  - `CLAUDE_CODE_OAUTH_TOKEN=...`: your Pro, Max, Team or Enterprise
    subscription. Create it with `claude setup-token` on any machine with
    a browser; it is valid for a year and only makes model requests, so
    claude.ai connectors and Remote Control are unavailable with it (they
    are off in the sandbox anyway).

  It is parsed, never executed, and written to the CT as the `env` block of
  `/root/.claude/settings.json` (mode 600), which the CLI and the VS Code
  extension both read. A value with characters no key or token contains is
  refused. If both lines are present, Claude Code uses the API key.
- **Policy**: `/etc/claude-code/managed-settings.json`, Claude Code's
  managed settings, which nothing in the CT's user or project settings can
  override. By default it disables bypass-permissions and auto mode
  (`AGENT_AUTO_APPROVE`), claude.ai connectors (`AGENT_CONNECTORS`), and
  every MCP server a user or project adds (`allowedMcpServers: []`,
  `enableAllProjectMcpServers: false`; `AGENT_MCP`).
- **Install**: the native installer (`claude` on `PATH`, no Node). Native
  installs update themselves in the background, so a clone runs at least
  the version the last bake installed.
- **VS Code extension**: `anthropic.claude-code`.

### Gemini CLI (`gemini`)

CT 1053, hostname `ai-sandbox-gemini`.

- **Credential**: `GEMINI_API_KEY=...` in `/root/.ai-sandbox/gemini/secrets.env`,
  a key from Google AI Studio (Get API key). Parsed, never executed, and
  written to `/root/.gemini/.env` (mode 600); the user settings select
  API-key sign-in so the first run does not ask. A Google-account login
  (OAuth) is not kept between rebuilds, so the key is the supported route.
  Gemini CLI loads no `.env` file at all in a folder you have not trusted
  (its "safe mode"), not even `~/.gemini/.env`, so a small launcher at
  `/usr/local/bin/gemini` reads the key from that one sandbox file and
  starts the real CLI. Folder trust stays on: an untrusted project's own
  `.env` and settings are still ignored. Interactive `gemini` asks once
  whether to trust a folder; headless `gemini -p` in an untrusted folder
  refuses to run, so scripts pass `--skip-trust` (or trust the folder first).
- **Policy**: `/etc/gemini-cli/settings.json`, the system settings file,
  which overrides user and project settings. By default it disables YOLO
  mode and "Always allow" (`security.disableYoloMode`,
  `security.disableAlwaysAllow`, `admin.secureModeEnabled`;
  `AGENT_AUTO_APPROVE`), MCP servers (`mcp.allowed: []`,
  `admin.mcp.enabled: false`; `AGENT_MCP`), and extensions, Gemini's
  add-ons, which can bring their own tools and MCP servers
  (`admin.extensions.enabled: false`, `security.blockGitExtensions`;
  `AGENT_CONNECTORS`).
- **Install**: Node.js 22 LTS from NodeSource when the CT has no Node 20+
  (Debian 12 ships 18), then `npm install -g @google/gemini-cli`. Node
  ends up in the golden template, so every agent's sandbox has it.
- **VS Code extension**: `google.gemini-cli-vscode-ide-companion`.

### Writing a profile

A new agent is one file on the host, `/root/.ai-sandbox/profiles/<agent>.sh`,
that defines six functions named `profile_<agent>_<part>`. Nothing in
`ai-sandbox.sh` changes: the file name is the agent name, and the agent
shows up in `agents`, `up`, `status`, `bake` and the GUI hooks like the
built-in ones.

| Part | Job |
| --- | --- |
| `meta` | set `PROFILE_CTID`, `PROFILE_LABEL`, `PROFILE_VSCODE_EXT` |
| `install` | print a bash snippet that installs the CLI (runs in the CT as root after the base toolchain; `/root/.local/bin` is on `PATH`) |
| `verify` | print the command that proves the CLI works, e.g. `foo --version` |
| `credentials` | push `$SECRETS_FILE` into the CT in the agent's native form (read values with `secrets_get NAME "$SECRETS_FILE"`; stream directly with `ct_push_stdin <dest> <mode>` so credentials never touch host `/tmp`, use `ct_push_file <src> <dest> <mode>` for an existing file, or pipe into `ct_run` so a key never lands on a command line) |
| `policy` | write the default-deny config from `AGENT_CONNECTORS`, `AGENT_MCP`, `AGENT_AUTO_APPROVE` (use `bool_word on\|off` → `true\|false`) |
| `credential_paths` | print the in-CT path(s) `credentials` writes, one per line; `bake` refuses to template an image where any of them exists |
| `credentials_hint` | *optional*: tell the user how to create `secrets.env` when it is missing |

The repo ships several examples in [`examples/profiles`](examples/profiles). The first, [`examples/profiles/codex.sh`](examples/profiles/codex.sh)
(OpenAI Codex CLI, CT 1054: npm install, `codex login --with-api-key`,
and a `/etc/codex/requirements.toml` that forbids `never` approvals,
`danger-full-access`, and MCP servers unless you turn them on). To use it:

```bash
install -D -o root -g root -m 644 examples/profiles/codex.sh /root/.ai-sandbox/profiles/codex.sh
install -d -m 700 /root/.ai-sandbox/codex
printf 'OPENAI_API_KEY=<key>\n' > /root/.ai-sandbox/codex/secrets.env
chmod 600 /root/.ai-sandbox/codex/secrets.env
/root/ai-sandbox.sh agents        # codex   CT 1054   OpenAI Codex CLI
/root/ai-sandbox.sh up codex
```

The second, [`examples/profiles/opencode.sh`](examples/profiles/opencode.sh)
(CT 1056), runs [OpenCode](https://opencode.ai) (npm `@opencode/cli`) on
DeepSeek's OpenAI-compatible API with the same `DEEPSEEK_API_KEY` as the
built-in `deepseek` agent. DeepSeek is not a built-in OpenCode provider, so
the profile declares it in the user config (`deepseek/deepseek-v4-pro` by
default, `deepseek/deepseek-flash` too; set `OPENCODE_MODEL` in
`/root/.ai-sandbox/opencode/config.env` to change the default). The policy
goes in OpenCode's system config, `/etc/opencode/opencode.json`, which user
and project files cannot override: shell and edits ask first and approvals
cannot be saved, MCP servers, plugins and OpenCode's own cloud and hosted
models are denied by policy, and self-update and remote pairing are off.
OpenCode bills nothing itself: every turn is DeepSeek usage on your key.
Install it like `codex.sh`, with `opencode` as the name.

To add a local model as well (free, offline, and nothing leaves your
network), point it at an OpenAI-compatible server such as llama-server in
`/root/.ai-sandbox/opencode/config.env`:

```bash
LOCAL_LLM_URL=http://192.168.3.50:8080/v1   # llama-server's address, not localhost
LOCAL_LLM_MODEL=local-model                 # the model id it serves
EGRESS_ALLOW=192.168.3.50:8080              # let the sandbox reach that one port
```

The model shows up as `local/<model>` in `/models`. With no
`DEEPSEEK_API_KEY` (an empty `secrets.env` is enough) it is the only model
and the default. The sandbox firewall drops LAN addresses by default, so
`EGRESS_ALLOW` is needed: a deliberate hole, here for llama-server's port
alone (an address without a port would open every port on that machine).
`up` warns when the address and port are not covered, and names the entry
to add, rather than opening it for you. `localhost` is refused, because
inside the sandbox it means the sandbox itself.

More examples run other coding agents on DeepSeek, with the same
`DEEPSEEK_API_KEY` as the built-in `deepseek` agent. Each one was tried
end to end in a sandbox before it was added, on `deepseek-v4-pro`: a task
that writes a file and runs a shell command (Aider, which only suggests
commands, created one file and changed another). A tool that does not
work is written up as an issue instead, as
[Gemini CLI on DeepSeek](https://github.com/itsfja/AI-sandbox/issues/38)
was until `geminiproxy`, below, gave it a proxy.
Most of these tools have no settings an admin can lock, so for them the
sandbox only sets safer defaults; each row below says which.
From the desktop, each is three
commands (the `profile` command needs `REMOTE_PROFILES=on` on the host,
see [Driving it from your desktop](#driving-it-from-your-desktop-restricted-key)):

```powershell
# Windows (PowerShell)
.\ai-sandbox.ps1 profile examples\profiles\codexdeepseek.sh
.\ai-sandbox.ps1 secret codexdeepseek          # paste the DeepSeek key
.\ai-sandbox.ps1 up codexdeepseek -Code
```

```bash
# Linux / macOS
./ai-sandbox-desktop.sh profile examples/profiles/codexdeepseek.sh
./ai-sandbox-desktop.sh secret codexdeepseek   # paste the DeepSeek key
./ai-sandbox-desktop.sh up codexdeepseek --code
```

| Example | CT | Tool | Notes |
| --- | --- | --- | --- |
| [`codexdeepseek.sh`](examples/profiles/codexdeepseek.sh) | 1058 | [Codex CLI](https://github.com/openai/codex) and its VS Code extension | Set up as in DeepSeek's own Codex guide: the Responses API, the key in `/root/.codex/config.toml` (which the extension reads too), and DeepSeek's model catalog, copied out of DeepSeek's setup script at each spawn (without it Codex still works, with a warning). The same `/etc/codex/requirements.toml` as `codex`. Web search is off, since DeepSeek bills it per request; `CODEX_MODEL` picks the default model. |
| [`crushdeepseek.sh`](examples/profiles/crushdeepseek.sh) | 1059 | [Crush](https://github.com/charmbracelet/crush), in a terminal (it has no VS Code extension) | DeepSeek is one of Crush's built-in providers: the key goes in `/root/.config/crush/crush.json`, where the shell commands Crush runs never see it. `deepseek-v4-pro` does the work, `deepseek-flash` the background jobs; `CRUSH_MODEL` picks the first. Crush has no settings a project cannot change, so `/etc/crush/crush.json` only sets defaults: no usage metrics, Charm's Hyper service off (`AGENT_CONNECTORS`), and yolo mode only with `AGENT_AUTO_APPROVE=on`. `AGENT_MCP` has nothing to turn off. |
| [`copilotdeepseek.sh`](examples/profiles/copilotdeepseek.sh) | 1060 | [GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/add-llm-models), in a terminal (Copilot's VS Code extension needs a GitHub sign-in) | No GitHub account or Copilot subscription: DeepSeek is your own provider in `/root/.copilot/providers.json`, over DeepSeek's chat API. Copilot's managed settings, which users cannot loosen, block `--allow-all`/`--yolo` (`AGENT_AUTO_APPROVE`) and every MCP server (`AGENT_MCP`). With `AGENT_CONNECTORS` off, Copilot also runs in offline mode (`COPILOT_OFFLINE=true` in `/etc/environment`): no GitHub sign-in, telemetry or auto-update, and no web tools. Its first run downloads Copilot's runtime (about 360 MB), so a golden template that bakes it grows by that much. `COPILOT_MODEL` picks the default model. |
| [`qwencodedeepseek.sh`](examples/profiles/qwencodedeepseek.sh) | 1061 | [Qwen Code](https://github.com/QwenLM/qwen-code), in a terminal | No Qwen account: DeepSeek's models are OpenAI-compatible providers in `/root/.qwen/settings.json`, and the key is in `/root/.qwen/.env`, which also puts it in the environment of the shell commands Qwen runs. Qwen's system settings (`/etc/qwen-code/settings.json`) override user and project settings, but not command-line flags: no usage statistics, sign-in locked to the DeepSeek provider (`AGENT_CONNECTORS`), approval mode "default" (`AGENT_AUTO_APPROVE`; `qwen --yolo` still works) and no MCP servers (`AGENT_MCP`; `--allowed-mcp-server-names` still works). Needs Node 22+. `QWEN_MODEL` picks the default model. |
| [`clinedeepseek.sh`](examples/profiles/clinedeepseek.sh) | 1062 | [Cline CLI](https://github.com/cline/cline), in a terminal (Cline's VS Code extension keeps its key in VS Code itself) | No Cline account: DeepSeek is one of Cline's built-in providers, and the key is in Cline's provider settings, where the shell commands Cline runs cannot see it. Cline has no settings a user cannot change, so the sandbox only sets defaults: no telemetry, no self-update, and Cline asks before it edits a file or runs a command (`AGENT_AUTO_APPROVE`). Left to itself, `cline "<prompt>"` approves its own actions, and `cline --yolo` still does. `AGENT_MCP` and `AGENT_CONNECTORS` have nothing to turn off. The npm package carries a ready-built program, about 400 MB with its dependencies. `CLINE_MODEL` picks the model. |
| [`aiderdeepseek.sh`](examples/profiles/aiderdeepseek.sh) | 1063 | [Aider](https://github.com/Aider-AI/aider), in a terminal | DeepSeek is one of Aider's built-in providers: deepseek-v4-pro edits, in Aider's diff format, and deepseek-flash writes the commit messages. Aider applies its edits without asking and commits each one to git (`/undo` takes it back); it runs a shell command only when it suggests one and you agree. The key is in `/root/.aider.conf.yml`, and Aider puts it in its environment, so the commands it runs can read it. Aider has no settings a user cannot change, so the sandbox only sets defaults, in `/etc/environment`: no analytics or update check, and `AIDER_YES_ALWAYS=true` (no questions) only with `AGENT_AUTO_APPROVE=on`. `AGENT_MCP` and `AGENT_CONNECTORS` have nothing to turn off. Installed with uv, with its own Python 3.12: about 650 MB. `AIDER_MODEL` picks the main model. |
| [`goosedeepseek.sh`](examples/profiles/goosedeepseek.sh) | 1064 | [Goose](https://github.com/aaif-goose/goose), in a terminal (`goose session`) | Goose has no built-in DeepSeek provider, so the sandbox adds a custom one over DeepSeek's OpenAI-compatible API, and keeps the key in Goose's own secret file, where the shell commands Goose runs cannot see it. Goose has no settings a user cannot change, so the sandbox only sets defaults, in `/root/.config/goose/config.yaml`: no telemetry; mode `smart_approve` (`AGENT_AUTO_APPROVE`), in which a session asks before actions that change things and a one-off `goose run` refuses them, where `auto`, Goose's own default, acts alone; and the extension manager off (`AGENT_MCP`), so the agent cannot turn on extensions (MCP servers) by itself. `AGENT_CONNECTORS` has nothing to turn off. One program, about 200 MB. `GOOSE_MODEL` picks the default model. |
| [`geminiproxy.sh`](examples/profiles/geminiproxy.sh) | 1065 | [Gemini CLI](https://github.com/google-gemini/gemini-cli) and its VS Code companion, via a loopback Node.js proxy | Pairs `@google/gemini-cli` with a zero-dependency Node.js translator proxy (`ai-sandbox-gemini-proxy.service` on `127.0.0.1:4141`) that converts Gemini `generateContent` / `streamGenerateContent` (including streaming tool calls and thinking) to any OpenAI-compatible `/chat/completions` API. Defaults to DeepSeek (`deepseek-v4-pro` / `deepseek-flash` with `DEEPSEEK_API_KEY`); set `GEMINI_OPENAI_BASE_URL`, `GEMINI_MODEL`, `GEMINI_SMALL_MODEL` and `OPENAI_API_KEY` for OpenRouter, OpenAI, or a local LAN `llama-server` / Ollama (empty `secrets.env` allowed for keyless LAN servers; add `EGRESS_ALLOW`). Keeps the upstream key in `/etc/ai-sandbox-gemini-proxy/upstream.env` (mode 600) while Gemini CLI only receives a per-spawn random localhost token. Reuses the built-in `gemini` installer and `/etc/gemini-cli/settings.json` admin hardening. Google-only server tools (`googleSearch`, `urlContext`) are stripped; `:countTokens` uses a local estimate. The proxy handles 16 requests, with 40 MB of data between them, at a time, and answers more with a 503, which Gemini CLI tries again. Covered by automated proxy and dry-run tests (`tests/test-gemini-proxy.mjs`, `tests/run-tests.sh`); verify end to end on your Proxmox host against your target provider. |

Claude Code on DeepSeek, shipped here as a third example until it became
the built-in `deepseek` agent, is described under
[Claude Code on DeepSeek](#claude-code-on-deepseek-deepseek).

A drop-in is sourced as root on every run, so treat every file in
`/root/.ai-sandbox/profiles` as trusted host-root code. The script
refuses a drop-in (and stops the whole run) when:

- **before sourcing:** the file or `/root/.ai-sandbox/profiles` is not owned
  by root, is group/other-writable (the same rule as `config.env`), or is a
  symlink; the name is not a valid agent name (a lower-case letter, then up
  to 15 lower-case letters or digits; `golden` is reserved) or is a built-in
  agent's; or the file fails `bash -n`;
- **after sourcing:** it defines anything other than `profile_<agent>_*`
  functions, redefines an existing function, changes the script's guarded
  settings (`STATE_DIR`, `FW_DIR`, `RAW_URL`, `FIREWALL`, `PATH`, …), is
  missing one of the six required parts, or uses a `PROFILE_CTID` that is
  not a number ≥ 100 or collides with another profile.

One exception: a leftover `deepseek.sh`, from when Claude Code on DeepSeek
was an example drop-in, is skipped with a warning instead (never sourced),
since `deepseek` is built in now. Remove it with
`rm /root/.ai-sandbox/profiles/deepseek.sh`.

A refused drop-in stops every command, GUI hooks included, so a bad file
cannot start a CT half-configured; fix or remove it and the next run
works. The built-in profiles near the top of `ai-sandbox.sh` are the
reference for the helpers they use.

### Claude Code on DeepSeek (`deepseek`)

The built-in `deepseek` agent (CT 1055) runs the same Claude Code CLI,
policy and VS Code extension as `claude`, pointed at DeepSeek's
Anthropic-compatible API (`https://api.deepseek.com/anthropic`) with a
DeepSeek Platform key; no Anthropic account is involved. It reuses the
`claude` functions for install, verify and policy, so a bake that includes
both installs Claude Code once.

```bash
install -d -m 700 /root/.ai-sandbox/deepseek
printf 'DEEPSEEK_API_KEY=<key>\n' > /root/.ai-sandbox/deepseek/secrets.env   # platform.deepseek.com/api_keys
chmod 600 /root/.ai-sandbox/deepseek/secrets.env
/root/ai-sandbox.sh up deepseek
```

The models default to `deepseek-v4-pro` (main, Opus and Sonnet slots) and
`deepseek-flash` (Haiku slot and subagents); set `DEEPSEEK_MODEL` /
`DEEPSEEK_SMALL_MODEL` in `/root/.ai-sandbox/deepseek/config.env` to change
them (`[1m]` suffix allowed). Claude Code has no metadata for DeepSeek's
model IDs, so the profile declares a 1M-token context and 128000 output
tokens (Claude Code's cap for a model it does not know);
`DEEPSEEK_CONTEXT_TOKENS` / `DEEPSEEK_MAX_OUTPUT_TOKENS` override them.
DeepSeek ignores prompt caching, so long sessions cost more than the token
count suggests; MCP fields are ignored, image support depends on the model,
and web search is billed as extra tokens.

Every build also asks DeepSeek, in one free, read-only call from the host,
whether it accepts the key. A refused key, or an account whose balance can
no longer pay for requests, is a warning in the build output, said again
after `sandbox ready`; the build still finishes, so you can fix the key and
run `up` again. The same check runs for `vibedeepseek`, for `mistral` with
a DeepSeek key, and in the `opencode` example. `DEEPSEEK_KEY_CHECK=off` in
the agent's `config.env` skips it.

### Mistral Vibe on DeepSeek (`vibedeepseek`)

The built-in `vibedeepseek` agent (CT 1057) runs the same Vibe CLI, policy
and VS Code extension as `mistral`, starting on DeepSeek's models through
DeepSeek's OpenAI-compatible API (`https://api.deepseek.com/v1`) with a
DeepSeek Platform key; no Mistral account is involved. It reuses the
`mistral` functions for install and verify, so a bake that includes both
installs Vibe once. From the desktop:

```powershell
# Windows (PowerShell)
.\ai-sandbox.ps1 secret vibedeepseek        # paste the DeepSeek key (DEEPSEEK_API_KEY)
.\ai-sandbox.ps1 up vibedeepseek -Code
```

```bash
# Linux / macOS
./ai-sandbox-desktop.sh secret vibedeepseek
./ai-sandbox-desktop.sh up vibedeepseek --code
```

(or, on the host, a `DEEPSEEK_API_KEY=<key>` line in
`/root/.ai-sandbox/vibedeepseek/secrets.env`, mode 600). Vibe starts on
`deepseek-v4-pro`; `/model` also lists `deepseek-flash`, and
`VIBE_MODEL=deepseek-flash` in `/root/.ai-sandbox/vibedeepseek/config.env`
makes that the start model. Mistral's own models show in `/model` too,
usable only with a `MISTRAL_API_KEY` line as well. A `secrets.env` without
`DEEPSEEK_API_KEY` fails the build, since Vibe would otherwise start on
Mistral and ask for a sign-in. Vibe's cost readout does not know
DeepSeek's prices; platform.deepseek.com shows the real usage.

## Configuration

Settings come from, highest precedence first:

1. the environment of the command (`CORES=8 /root/ai-sandbox.sh up mistral`)
2. `/root/.ai-sandbox/<agent>/config.env` — one agent
3. `/root/.ai-sandbox/config.env` — every agent
4. the built-in default

The config files hold plain `KEY=value` lines (optionally quoted;
blank lines and `#` comments are fine, also after a value: `CORES=8  # note`).
They are **parsed, never executed** — no `$(...)`, no variable expansion —
and refused unless owned by root and not group- or world-writable. `AGENT`
and `STATE_DIR` cannot be set from a file.

Prefer the files for anything lasting: GUI Start/Stop run the hook
without your shell's environment, so only the files reach them.

Host state layout (`STATE_DIR`, default `/root/.ai-sandbox`):

```text
/root/.ai-sandbox/
├── config.env               optional, every agent
├── ssh/ai-sandbox[.pub]     sandbox keypair (generated on first build)
└── <agent>/
    ├── config.env           optional, this agent
    ├── secrets.env          the agent's credential (mode 600)
    ├── mac                  retained MAC (generated on first build)
    └── provision.sh         optional per-agent provisioning hook
```

Settings (all optional). Unless the table says otherwise, each one can
be set in the environment or in either `config.env`: the environment
wins, then the agent's file, then the global one.

| Variable | Default | Meaning |
| --- | --- | --- |
| `CTID` | per profile (mistral 1051) | the agent's fixed container ID |
| `CORES`, `RAM_MB`, `SWAP_MB`, `DISK_GB` | 4, 4096, 2048, 40 | container size |
| `STORAGE` | `local-lvm` | rootfs storage |
| `BRIDGE` | `vmbr0` | network bridge (needs DHCP) |
| `TEMPLATE` | newest Debian 12 | e.g. `local:vztmpl/debian-12-standard_...tar.zst` |
| `SSH_PUBKEY` | managed keypair | use an existing public key instead |
| `SSH_KEY_SCOPE` | `shared` | `shared` (one keypair for all agents) or `per-agent` (`STATE_DIR/<agent>/ssh/ai-sandbox`, saved on desktops as `~/.ssh/ai-sandbox-<agent>`) |
| `SSH_KEY_FILE` | `STATE_DIR/ssh/ai-sandbox` (or `STATE_DIR/<agent>/ssh/ai-sandbox` when `SSH_KEY_SCOPE=per-agent`) | where the managed keypair lives |
| `PIDS_MAX` | `512` | host-enforced `lxc.cgroup2.pids.max` per CT (`32`..`65535`, or `off`) to stop fork bombs |
| `SANDBOX_USER` | `root` | `root` (default) or an unprivileged Linux user inside the CT (e.g. `agent`), enabling `PermitRootLogin no` and keeping it from changing the `/etc/*` managed policies (still a guardrail, see [layer 1](#1-in-container-agent-policy-automated-on-every-rebuild)) |
| `MAC_FILE`, `CT_MAC` | `STATE_DIR/<agent>/mac` | retained MAC store / pin a specific MAC |
| `SECRETS_FILE` | `STATE_DIR/<agent>/secrets.env` | the agent's credential store |
| `HOOK` | `on` | attach the GUI lifecycle hookscript |
| `CLOBBER` | `discard` | post-stop rootfs wipe: `discard` / `zero` / `off` |
| `SANDBOX_TAG` | `ai-sandbox` | ownership tag enforced by the guard |
| `LOCK_DIR` | `/run/ai-sandbox` | root-only (`0700`) directory for per-agent and shared `flock` files |
| `EXPORT_DIR` | `/root/ai-sandbox-export/<agent>` | where `export` writes the desktop bundle |
| `HOST_IP` | first of `hostname -I` | host address in `export`'s scp hint |
| `AUTO_UPDATE` | `check` | `check`: `up`/`bake` say when the script differs from `main`; `on`: also install it and re-run; `off`: never fetch (see [Self-check and update](#self-check-and-update)) |
| `RAW_URL` | this repo's `main` | where the self-check fetches from |
| `FORCE` | `0` | `1` = proceed through the work guard without prompting (still rescue-archives) |
| `RESCUE` | `1` | take the pre-teardown rescue archive |
| `RESCUE_STORAGE` | `auto` | ordered list of backup storages; `auto` = first with backup content |
| `RESCUE_KEEP` | `2` | rescue archives of the CT to keep (at least 1); only archives the work guard made count, so your own backups of the CT are never pruned |
| `AGENT_HARDEN` | `on` | inject the agent's default-deny policy config |
| `AGENT_CONNECTORS` | `off` | allow account/app connectors |
| `AGENT_MCP` | `off` | allow MCP servers |
| `AGENT_AUTO_APPROVE` | `off` | allow auto-approve / YOLO / bypass modes |
| `FIREWALL` | `on` | attach `firewall=1` and manage `/etc/pve/firewall/<CTID>.fw` |
| `FIREWALL_REQUIRE_HOST` | `on` | `on` = fail closed if Datacenter firewall, node firewall (`host.fw`), or `pve-firewall.service` is inactive; `off` = warn and continue |
| `EGRESS_POLICY` | `lan-block` | `lan-block` / `strict` / `off` |
| `EGRESS_ALLOW` | — | comma-separated outbound holes: `IP` or `IP/CIDR` opens every port on it; `IP:PORT`, `IP/CIDR:PORT` or `[IPv6]:PORT` opens one TCP port (`:PORT/udp` for UDP) |
| `EGRESS_DENY` | — | extra CIDRs `lan-block` drops — set it to your site's public IPv6 prefix (e.g. your /48) |
| `EGRESS_DNS` | — | comma-separated resolver IPs, the only addresses the sandbox may reach on port 53; empty = any address (see [the firewall](#2-host-enforced-proxmox-lxc-firewall-outside-container-control)) |
| `INGRESS_SSH_ALLOW` | — | optional comma-separated source IP/CIDRs allowed inbound to sandbox SSH (port 22); empty = any source |
| `FW_DIR` | `/etc/pve/firewall` | Proxmox firewall config directory |
| `STATE_DIR` | `/root/.ai-sandbox` | host state root (environment only) |
| `GOLDEN_CTIDS` | `1048,1049` | the two CT IDs `bake` alternates between (global config only) |
| `BAKE_AGENTS` | `all` | comma-separated agents whose CLIs `bake` installs (global config only) |
| `MODE` | `auto` | how sessions are built: `auto` (linked clone of the golden when it has this agent, else full rebuild), `clone` (clone or refuse), `rebuild` (always the full build) |
| `BAKE_SCHEDULE` | `Sun *-*-* 03:00:00` | when `timer on` bakes: a systemd `OnCalendar` expression (global config only) |
| `TOPUP` | `off` | `on` = re-run the agent's CLI installer on a clone at spawn, for the latest release |
| `DEEPSEEK_KEY_CHECK` | `on` | `off` = don't ask DeepSeek during the build whether it accepts `DEEPSEEK_API_KEY` (see [Claude Code on DeepSeek](#claude-code-on-deepseek-deepseek)) |

### Examples to copy

Each line below goes in `/root/.ai-sandbox/config.env`, for every agent, or
in `/root/.ai-sandbox/<agent>/config.env`, for one. Take the ones you want,
then run `up <agent>` once (not a GUI Start: a parked sandbox was made with
the old settings).

```bash
# Run the agent as an ordinary user instead of root in its container. Its
# files are then in /home/agent, and VS Code opens there.
echo 'SANDBOX_USER=agent' >> /root/.ai-sandbox/config.env

# One SSH key pair per agent, so the key of one sandbox opens no other. The
# desktop scripts fetch the new key by themselves.
echo 'SSH_KEY_SCOPE=per-agent' >> /root/.ai-sandbox/config.env

# Let only these addresses ssh into a sandbox: your desktop, and the Proxmox
# host itself (for '/root/ai-sandbox.sh ssh <agent>').
echo 'INGRESS_SSH_ALLOW=192.168.3.20,192.168.3.188' >> /root/.ai-sandbox/config.env

# Allow more processes at once, for example for a big parallel build.
echo 'PIDS_MAX=2048' >> /root/.ai-sandbox/config.env
```

If the file already has a line for a setting, change that line instead: when
a setting is there twice, the first one counts.

## Golden template (bake)

`bake` does the expensive build once: a CT from the Debian template, the
baseline toolchain, and every agent's CLI (`BAKE_AGENTS`). It then strips
what no session may inherit (SSH host keys, machine-id, root's
`authorized_keys`, the provisioning script, caches), **refuses** if any
profile's credential path exists in the image, stamps it
(`/etc/ai-sandbox-golden`: date, agents, CLI versions), and turns it into
a Proxmox template:

```bash
/root/ai-sandbox.sh bake
/root/ai-sandbox.sh status      # ... golden: CT 1048 template (current), baked=...
```

Two slots, `GOLDEN_CTIDS` (default `1048,1049`), are used alternately.
Proxmox cannot destroy a template while linked clones still use its base
disk, so a bake never touches the current golden: it builds into the
other slot, replacing the old template there only when no CT's rootfs
still references it. If sandboxes still run from it, the bake stops and
names them; rebuild them (`up`, or GUI Stop) and bake again. A failed bake
leaves the current golden as it was, and the half-built CT stopped in the
other slot for inspection (`status` flags it; the next bake replaces it).

The template needs rootfs storage that supports linked clones: `lvmthin`
(like `local-lvm`), `zfspool` or `rbd`. Its hostname is
`ai-sandbox-golden`, so `golden` cannot be an agent name; it carries no
hookscript, and the GUI hook ignores it.

### Sessions as linked clones

Once a golden exists, every session is a **linked clone** of it: `up`,
`down`/GUI Stop (the parked stub) and `reset` clone instead of building,
so a fresh sandbox takes seconds and every session from one bake starts
from the same image. Per session, only what must be unique is added:
fresh SSH host keys, root's authorized key, the agent's credential and
policy, and your [provisioning hooks](#provisioning-hooks). The clone
gets this instance's own CPU/RAM, pinned MAC, firewall, tag and
hookscript; `DISK_GB` can grow the golden's disk size but not shrink it.

- `MODE=auto` (default) clones when the current golden has the agent baked
  in and falls back to a full rebuild, with a note, when it does not
  (no bake yet, or a new agent since the last bake). `MODE=clone` refuses
  instead of falling back; `MODE=rebuild` always builds from scratch.
- CLIs are as fresh as the last bake. `TOPUP=on` re-runs the agent's
  installer at spawn when you need today's release.
- After a bake, parked never-started stubs are moved onto the new golden
  right away. Running sandboxes stay on the golden they were cloned from
  until their next park or `up`; `status <agent>` shows which
  (`built from: golden CT 1048 (current)`).
- A linked clone lives on the golden's storage, whatever `STORAGE` says.

### Weekly bake (timer)

```bash
/root/ai-sandbox.sh timer on     # installs + enables ai-sandbox-bake.timer
/root/ai-sandbox.sh timer        # schedule, next run, last result
/root/ai-sandbox.sh timer off    # disables + removes it
```

`timer on` writes `ai-sandbox-bake.service` (oneshot, runs this script's
`bake`) and `ai-sandbox-bake.timer` to `/etc/systemd/system`: weekly at
`BAKE_SCHEDULE` (default Sunday 03:00), up to 30 minutes later at random,
and a missed run catches up at the next boot. Settings come from the
config files at run time. Logs: `journalctl -u ai-sandbox-bake.service`.

The weekly bake never updates the script by itself: `timer on` sets its
`AUTO_UPDATE` to `check`, or to `off` if that is what you have. If you turned
the timer on with an older copy of the script, run `timer on` once more to get
that; `timer` tells you when it is needed.

The timer runs the script at the path you ran `timer on` from: from a git
checkout, that is whatever branch is checked out. A weekly bake fails,
changing nothing, when both golden slots are busy: a sandbox has been
running from the older golden since two bakes ago. Rebuild it (`up`, or
GUI Stop) and the next run succeeds; `timer` shows the failure meanwhile.

## Driving it from your desktop (restricted key)

Everything above runs in a root shell on the Proxmox host. From a Windows
desktop (`ai-sandbox.ps1`) or a Linux/macOS desktop (`ai-sandbox-desktop.sh`),
you can run the same lifecycle remotely without holding a root shell on the
host. Both talk to `ai-sandbox-remote.sh`, a small dispatcher beside
`ai-sandbox.sh` that a dedicated desktop key is pinned to:

```text
desktop: .\ai-sandbox.ps1 up deepseek   (Linux/macOS: ./ai-sandbox-desktop.sh up deepseek)
   └─ ssh -i ~\.ssh\ai-sandbox-pve root@pve "up deepseek"
        └─ authorized_keys: restrict,pty,command="/root/ai-sandbox-remote.sh --remote"
             └─ checks the verb and agent, then runs: /root/ai-sandbox.sh up deepseek
```

Once, from a clone of this repo on the desktop (it uses your normal root
login one time, then never again):

```powershell
# Windows (PowerShell)
.\ai-sandbox.ps1 init -PveHost root@192.168.3.188
```

```bash
# Linux / macOS
./ai-sandbox-desktop.sh init --pve-host root@192.168.3.188
```

`init` creates `~\.ssh\ai-sandbox-pve` (set a passphrase if you like),
installs `ai-sandbox-remote.sh` on the host, adds the key to root's
`authorized_keys` with the forced command, and saves the host in
`~/.ai-sandbox/desktop.env` (`%USERPROFILE%\.ai-sandbox\desktop.env` on
Windows). When the host runs `ai-sandbox.sh` from a git clone, `init` makes
`/root/ai-sandbox-remote.sh` a link to the clone's own copy, so `git pull`
there updates both.

The desktop must run the same `ai-sandbox.sh` you run on the host, so
`init` makes `/root/ai-sandbox.sh` that copy. It keeps an existing
`/root/ai-sandbox.sh`. If there is none, it links it to the script the
Proxmox GUI hooks already run, or to a git clone of this repo in `/root`
(such as `/root/AI-sandbox`). It installs a fresh copy only when it finds
neither (`/root/ai-sandbox.sh update` brings that copy up to date later).
With a git clone elsewhere, or several of them, name it yourself:

```powershell
# Windows (PowerShell)
.\ai-sandbox.ps1 init -PveHost root@192.168.3.188 -PveScript /opt/AI-sandbox/ai-sandbox.sh
```

```bash
# Linux / macOS
./ai-sandbox-desktop.sh init --pve-host root@192.168.3.188 --pve-script /opt/AI-sandbox/ai-sandbox.sh
```

That replaces a standalone `/root/ai-sandbox.sh` with a link (the old file
is kept as `ai-sandbox.sh.bak`). Without a link, a second copy would update
itself from `main` and, on its next build, point the GUI hooks at itself
instead of at your clone. `init` warns when it sees that split. It also
refuses to relink while a `provision.sh` beside the current copy would stop
running (`ai-sandbox.sh` reads the one beside the file the link points to):
copy it next to the clone first, as the message says.

After that, for example for Claude Code on DeepSeek:

```powershell
# Windows (PowerShell)
.\ai-sandbox.ps1 secret deepseek                         # asks for DEEPSEEK_API_KEY, hidden
.\ai-sandbox.ps1 up deepseek -Code                       # build, then VS Code inside it
.\ai-sandbox.ps1 ssh deepseek                            # or a terminal (or command) inside it
.\ai-sandbox.ps1 down deepseek
```

```bash
# Linux / macOS
./ai-sandbox-desktop.sh secret deepseek
./ai-sandbox-desktop.sh up deepseek --code
./ai-sandbox-desktop.sh ssh deepseek
./ai-sandbox-desktop.sh down deepseek
```

`ai-sandbox-desktop.sh` takes the same verbs as `ai-sandbox.ps1`, with
GNU-style flags (`--code`, `--name VAR`, `--from-clipboard`, `--stdin`,
`--pve-host`, `--pve-script`).

A drop-in such as [`examples/profiles/codex.sh`](examples/profiles/codex.sh)
is installed the same way first, with
`.\ai-sandbox.ps1 profile examples\profiles\codex.sh` or
`./ai-sandbox-desktop.sh profile examples/profiles/codex.sh` (needs
`REMOTE_PROFILES=on`, below).

| Desktop command | What runs on the host |
| --- | --- |
| `agents`, `status [agent]` | `ai-sandbox.sh agents` / `status` |
| `up` / `down` / `reset <agent>` | the same, over an interactive session, so the work guard can still ask before it destroys unpushed work |
| `secret <agent> [-Name VAR] [-FromClipboard]` | sets `VAR` (default: queried from the host profile's `PROFILE_SECRET_VAR`, see [Agents](#agents)) in the agent's secrets file (`<agent>/secrets.env`, or `SECRETS_FILE` from its `config.env`), mode 600. For `claude`, a subscription token (`sk-ant-oat…`) is stored as `CLAUDE_CODE_OAUTH_TOKEN` and anything else as `ANTHROPIC_API_KEY`; setting either removes the other, since Claude Code would otherwise keep using the API key. The value is pasted at a hidden prompt (in the classic PowerShell window, paste with a right-click: Ctrl+V may not reach a hidden prompt) or, with `-FromClipboard` / `--from-clipboard`, read from the clipboard. It is sent on stdin, so it never appears on a command line, in history or in the host's log. Never paste a key at the normal `PS>` prompt: it lands in your PowerShell history |
| `profile <file.sh>` | installs a drop-in profile, checked by `ai-sandbox.sh` and rolled back if refused |
| `connect <agent> [folder]`, `ssh <agent> [cmd...]` | asks the host for the sandbox's IP and SSH host key (`sshinfo`; the host reads the key from inside the container), pins that key in `~\.ssh\ai-sandbox-<agent>.known_hosts`, fetches the sandbox key when it is missing or no longer matches the host's, updates the `ai-sandbox-<agent>` block in `~\.ssh\config` (the same block `vscode-connect.ps1` / `vscode-connect.sh` manages), then opens VS Code or runs ssh (forwarding any `[cmd...]`) |

**Each rebuild's SSH host key is pinned.** Every rebuild mints new host
keys. `connect` and `ssh` ask the host for the new one, which it reads from
inside the container, and pin it, so ssh and VS Code refuse anything else
that answers at the sandbox's address. `up` and `reset` do the same once you
have connected to that agent before, so an open VS Code window reconnects.
After a rebuild started elsewhere (the Proxmox GUI, or `up` on the host),
run `connect <agent>` once before reopening VS Code from its recent list:
until then it fails with `Host key verification failed`, which is the pin
doing its job. The desktop scripts need the host's `sshinfo` command, so
update the host before the desktop.

What the desktop key can and cannot do:

- It can run only the verbs above, plus the read-only `ip` and `sshinfo`
  that `connect` and `ssh` use, on agents `ai-sandbox.sh` knows.
  Everything else (`purge`, `shell`, `bake`, `update`, a plain shell, port
  forwarding) is refused. The client's words are split, never evaluated by a
  shell, and every call is logged to syslog (tag `ai-sandbox-remote`) with
  its verb and agent name only: never a secret value or a profile body, and
  a word that is neither is logged as `(invalid)`.
- It can read the sandbox SSH key (`key`, honouring `SSH_KEY_FILE`), which
  opens the sandboxes and nothing else. With `SSH_PUBKEY` set, the host has
  no managed key to give out: put your own private key at `~\.ssh\ai-sandbox`.
- **Profile upload is off by default.** A drop-in profile runs as root on
  the host, so allowing it makes the desktop key as powerful as root. Turn it
  on only if you accept that, with `REMOTE_PROFILES=on` in
  `/root/.ai-sandbox/config.env`; otherwise copy profiles on the host as
  shown in [Writing a profile](#writing-a-profile).
- Treat the desktop key like any other credential: give it a passphrase,
  and revoke it on the host with `/root/ai-sandbox-remote.sh remove-keys`
  (`list-keys` shows what is installed). `init` refuses to restrict a key
  that already has other access (such as a full root login), so your own
  admin key is never cut off.
- **Do not load the desktop key into ssh-agent** (`ssh-add`). ssh offers
  agent keys before your identity files, so a plain `ssh root@<host>` would
  log in with it and get only the sandbox verbs, not a shell. `ai-sandbox.ps1`
  and `ai-sandbox-desktop.sh` name the key themselves on every call, so they
  never need the agent; they warn when the key is loaded
  (`ssh-add -d ~/.ssh/ai-sandbox-pve` removes it), and `init` and
  `vscode-connect.*` then log in to the host without the agent's keys.
- Key changes are written in place (on Proxmox, `authorized_keys` is a link
  into the cluster filesystem) and only after the new content is checked: a
  failed read or write, such as a full `/tmp`, leaves the file as it was.

Settings: `-PveHost` / `--pve-host` beats `desktop.env` (`%USERPROFILE%\.ai-sandbox\desktop.env` on Windows, `~/.ai-sandbox/desktop.env` on Linux/macOS), which beats `$env:PVE_HOST` / `$PVE_HOST`; `desktop.env` also holds `PVE_KEY` (the desktop key) and `PVE_DIR` (where the scripts live on the host, default `/root`). On Linux and macOS, use `./ai-sandbox-desktop.sh` with the same verbs (`init --pve-host root@<ip>`, `up <agent> --code`, `secret <agent> --from-clipboard` / `--stdin`, `profile <file.sh>`, `connect`, `ssh`, `down`, `reset`).

## From your desktop (export)

Only the build (`up`) and teardown (`down`) have to run on the PVE
console; day-to-day ssh sessions can run from your desktop. After `up`:

```bash
/root/ai-sandbox.sh export mistral
```

writes a desktop bundle to `/root/ai-sandbox-export/mistral`: a copy of
the sandbox keypair, the sandbox's SSH host key
(`ai-sandbox-mistral.known_hosts`), an `ssh-config` snippet
(`ssh ai-sandbox-mistral`), and a README.txt with per-OS instructions
(Linux/macOS, Windows built-in OpenSSH, and a PuTTY `.ppk` conversion). It
prints the `scp` command to fetch the tarball (on multi-homed hosts,
override the printed address with `HOST_IP=<reachable-address>`), then:

```text
tar -xzf ai-sandbox-mistral-desktop.tar.gz   # Linux/macOS
mkdir -p ~/.ssh && chmod 700 ~/.ssh
cp ai-sandbox ai-sandbox.pub ai-sandbox-mistral.known_hosts ~/.ssh/
chmod 600 ~/.ssh/ai-sandbox
cat ssh-config >> ~/.ssh/config
ssh ai-sandbox-mistral
```

By default every agent shares one keypair, so exporting a second agent only
adds its `Host ai-sandbox-<agent>` block and its `.known_hosts` file. With
`SSH_KEY_SCOPE=per-agent` each bundle has a key of its own,
`ai-sandbox-<agent>`.

### Fix the IP on your DHCP server (recommended)

Each instance gets its address over DHCP, so the IP can change on every
rebuild — but its **MAC is permanent**: retained on the host and pinned on
every rebuild. Create one DHCP reservation per agent for its MAC, and the
same IP comes back for every future rebuild, so your ssh config stays right.
What still changes is the sandbox's SSH host key (see the notes below).

```bash
cat /root/.ai-sandbox/mistral/mac       # the retained MAC
pct config 1051 | grep net0             # hwaddr=... on the host
```

`export` also prints it. The retained MAC is **locally administered**
(`02:...`, deliberately, so it never squats on a real vendor OUI). Some
routers flag such MACs as "private"/"unknown manufacturer"; that is
cosmetic. If your router genuinely objects, overwrite the MAC file with a
universally-administered MAC, or set `CT_MAC` in the agent's config.env.

Notes:

- **The keypair is permanent**: the exported key opens every future rebuild.
- **The host key is pinned, and every rebuild mints a new one.** `export`
  reads it from inside the container, and the bundled `ssh-config` accepts
  no other (`StrictHostKeyChecking yes`). After a rebuild, ssh therefore
  refuses with `Host key verification failed` until you run `export` again
  and copy the new `ai-sandbox-<agent>.known_hosts` over the old one. If the
  IP changed too, replace the old `Host ai-sandbox-<agent>` block in your ssh
  config: ssh uses the first one it finds, so adding a second does nothing.
- **The desktop scripts do all of that by themselves** (`ai-sandbox.ps1`,
  `ai-sandbox-desktop.sh`, `vscode-connect.*`), so prefer them where you can.
- If `export` cannot read the host key, it says so, and the `ssh-config`
  trusts the key that ssh meets on the first connect (`accept-new`). With
  that, or with a config you wrote yourself, expect `REMOTE HOST
  IDENTIFICATION HAS CHANGED` after each rebuild; clear it with
  `ssh-keygen -R <ip>`.
- `export` needs a running sandbox (it embeds the current IP) and the
  managed keypair; with an `SSH_PUBKEY` override, export your own key.
- Honest cost: the private key then also exists in the export dir and on
  your desktop. Delete the export dir after fetching the tarball.

## Coding from the sandbox in VS Code (Remote-SSH)

The `ssh ai-sandbox-<agent>` alias also works as a VS Code remote: the
editor UI runs on your desktop, the
[Remote - SSH](https://marketplace.visualstudio.com/items?itemName=ms-vscode-remote.remote-ssh)
extension connects through the same pinned ssh config, and the agent's
own extension (where it has one) runs inside the container over the same
credentials as the CLI. `vscode-server` and extensions live inside the
CT and die with every rebuild, by design.

Setup (desktop side, once):

1. Set `remote.autoForwardPorts` to `false` in your VS Code settings
   **before the first connect**, so ports opened inside the sandbox are
   not forwarded to your desktop's localhost.
2. **Remote-SSH: Connect to Host**, pick `ai-sandbox-<agent>`. The first
   connect installs `vscode-server` into the CT (a minute or two).
3. Make the agent's extension install itself on every connect: add its
   marketplace ID (`export` prints it) to `remote.SSH.defaultExtensions`
   in the same settings.json:

   ```json
   "remote.SSH.defaultExtensions": ["mistralai.mistral-vibe-code"]
   ```

4. Optionally pin the remote platform so a fresh desktop never asks:

   ```json
   "remote.SSH.remotePlatform": { "ai-sandbox-mistral": "linux" }
   ```

### One-command reconnect (desktop scripts)

`vscode-connect.sh` (Linux/macOS) and `vscode-connect.ps1` (Windows)
refresh the desktop ssh entry for one agent and open VS Code straight
into it:

```bash
# Linux/macOS; PVE_HOST must be ssh-reachable from the desktop
PVE_HOST=root@192.168.3.188 bash vscode-connect.sh mistral              # opens /root
PVE_HOST=root@192.168.3.188 bash vscode-connect.sh mistral /root/work   # another folder
```

```powershell
# Windows (PowerShell; ssh/scp are built in from Windows 10)
$env:PVE_HOST = 'root@192.168.3.188'
.\vscode-connect.ps1 mistral
```

To set `PVE_HOST` permanently: `[Environment]::SetEnvironmentVariable('PVE_HOST', 'root@192.168.3.188', 'User')`
in PowerShell (then open a new window), or `export PVE_HOST=...` in
`~/.bashrc` / `~/.zshrc`.

What a run does:

- Fast path: when its block already pins a host key, tries
  `ssh ai-sandbox-<agent>` as-is; if that works (the same sandbox, at the
  same IP), the Proxmox host is never contacted. A rebuild changes the
  host key, so after one this fails and the stale path runs.
- Stale path: asks `$PVE_HOST` for the sandbox's IP and SSH host key
  (`ai-sandbox.sh sshinfo <agent>`; the host reads the key from inside the
  container), pins the key in `~/.ssh/ai-sandbox-<agent>.known_hosts`,
  rewrites **only** its own marked `# BEGIN/END ai-sandbox-<agent>` block
  in your ssh config (other hosts and other agents' blocks are untouched),
  fetches the private key when it is missing or no longer matches the
  host's, waits for ssh, then opens
  `code --folder-uri vscode-remote://ssh-remote+ai-sandbox-<agent>/root`
  (`/home/<user>` when the host sets `SANDBOX_USER`).

Overrides: `AGENT` (instead of the first argument), `PVE_SCRIPT`,
`PVE_KEY`, `SSH_ALIAS`. The account at `PVE_HOST` must be able to read
the managed key (root by default).

Per-rebuild tax: every rebuild wipes `vscode-server` and the extension;
reconnecting reinstalls them. That is dev-tooling churn, not lost work.
Do not preinstall `vscode-server` in [`provision.sh`](#provisioning-hooks):
it self-installs, version-matched to your desktop editor.

Security habits for the remote path:

- ssh from the desktop is the only door; never expose CT services to the
  LAN to work around friction.
- Keep the remote workspace **untrusted** unless a task truly needs
  trust, and decline extension installs that workspace content
  recommends.
- Read shell-command approvals before allowing them; never adopt an
  always-allow option.
- `down` when you are done for the day; never leave an idle VS Code
  remote session connected overnight to a live sandbox.

## GUI-driven lifecycle (Proxmox right-click)

With `HOOK=on` (the default), each sandbox CT carries the shared `pct`
hookscript, so the Proxmox GUI becomes the front end:

```mermaid
flowchart TD
    S["GUI: right-click Start"] --> PS1["pre-start hook:<br/>map CT to agent, guard,<br/>check it is a never-booted stub"]
    PS1 -->|fresh stub| PVEB["PVE boots the stub"]
    PS1 -->|anything else| AB["Start aborted:<br/>run 'up agent' on the host"]
    PVEB --> PS2["post-start hook:<br/>provision + inject credentials + policy<br/>ssh line goes to the task log"]
    T["GUI: right-click Stop / Shutdown"] --> PR1["post-stop hook:<br/>schedule the park job, return"]
    PR1 --> PR2["park job (systemd unit, after the Stop task ends):<br/>guard + clobber rootfs + park fresh stub"]
    PR2 --> S
```

| GUI action | What actually happens |
| --- | --- |
| Start | boots the pristine stub left by the last Stop / `down`, then provisions it; the Start task stays busy until provisioning finishes — open its log for the `ssh -i ...` line. A CT that has booted since it was built is refused (see below) |
| Stop / Shutdown | the post-stop hook hands the park to a transient systemd unit, `ai-sandbox-park-<agent>-<CTID>`, and the Stop task ends. About a minute later that unit has clobbered the rootfs (`CLOBBER`) and replaced the CT with a freshly built, never-booted stub. Progress: `journalctl -u ai-sandbox-park-<agent>-<CTID>`; `status <agent>` shows it too |
| Restart | **not supported**: its Start half arrives while the park is still running and is refused. Use Stop, wait for the park (about a minute), then Start |
| Snapshot / Clone / Migrate / Backup / Console | **not trappable** (no hook phase) — harmless, since the next Start purges everything |

The hook runs without your shell's environment: it finds the agent from
the CT's hostname (`ai-sandbox-<agent>`) and takes its settings from the
[config files](#configuration).

CLI and hooks coexist: a hook phase fires from *inside* the `pct` call
that triggered it. When `up` or `down` triggers one, that operation
already holds the agent's lock and does the phase's work itself — the
hook passes through with a one-line notice. When the GUI triggers it,
the hook takes the lock and does the work. Locks are per agent, so one
agent's build never makes another agent's hook pass through.

Why no hook rebuilds the CT: Proxmox holds the CT's config lock
(`/run/lock/lxc/pve-config-<CTID>.lock`) for the whole Start *and* Stop
tasks, every hookscript phase included, and `pct status` still reports
the CT as running during post-stop. Any `pct stop`, `destroy`, `create`,
`set` or `push` from a hook waits on its own task and times out.
(Provisioning therefore copies files in through `pct exec`, which does
not take that lock.) So post-stop only schedules the park with
`systemd-run` (a plain background job would be killed with the
container's cgroup); the park job takes the agent's lock, waits until
`pve-container@<CTID>` is inactive, and leaves the CT alone if it has
been started again by then. Every Stop / `down` leaves a freshly built stub and
records that it has never booted (`/root/.ai-sandbox/<agent>/pristine-stub`).
Start only boots a stub carrying that record and clears it as it boots.
Anything else — a CT that ran and was never parked (host crash, `pct
start` by hand), or a stub whose firewall settings or `PIDS_MAX` changed
since it was parked — makes pre-start abort the Start with a message to run
`/root/ai-sandbox.sh up <agent>` on the host. `status <agent>` shows
which state a stopped CT is in.

Honest caveats:
- **Clobber levels.** `discard` is instant on SSDs but relies on TRIM —
  not guaranteed against chip-level forensics. `zero` is overwrite-grade
  at the cost of a few minutes per stop. Neither protects the *host's*
  credential stores: if physical theft is in your threat model, encrypt
  the PVE host with LUKS and keep each agent's credential dedicated and
  instantly revocable.

## Ownership guard

The script destroys and wipes a fixed CTID per agent on every rebuild, so
it refuses to touch any CT it cannot prove it owns. Ownership = the CT
carries both the instance hostname (`ai-sandbox-<agent>`) and the
ownership tag (`ai-sandbox`):

- **Created by this script** — tagged automatically at `pct create`.
- **Untagged, but with the instance hostname and the ai-sandbox
  hookscript** — recognised and tagged.
- **Anything else at that ID** — every `up`, `down`, `purge`, and GUI hook
  aborts with `refusing to touch CT <id>`: move that CT or set the
  agent's `CTID` to a free ID.

The guard fails closed: in the GUI, a refused Start or Stop aborts the
task with the refusal message in the task log.

## Connector & egress hardening

Isolating a container only contains **compute and local filesystem
state** — not information, as long as outbound connectors are enabled or
the container can probe internal network services. An agent can
introspect runtime, hostname, kernel, or hypervisor details and relay
them outward through any write-capable connector (a Slack message, a
Gmail draft, a GitHub issue). The boundary therefore has **three layers**.

### 1. In-container agent policy (automated on every rebuild)

Every build has the agent's profile write a default-deny config, owned by
root and read-only:

| Switch | Default | Mistral (`/root/.vibe/config.toml`) |
| --- | --- | --- |
| `AGENT_CONNECTORS` | `off` | `enable_connectors = false` |
| `AGENT_MCP` | `off` | `enable_mcp = false` |
| `AGENT_AUTO_APPROVE` | `off` | `enable_auto_approve = false` |

Open one up only when a task needs it, ideally per agent in its
config.env; `AGENT_HARDEN=off` skips injection entirely:

```bash
AGENT_MCP=on /root/ai-sandbox.sh up mistral
```

Honest caveat: by default the agent runs as `root` inside the CT, so this
is a **guardrail** against implicit connector use and auto-approved
execution, not a tamper-proof boundary against a malicious root process.
With `SANDBOX_USER=agent` the agent can no longer change the files in
`/etc`, but it is still a guardrail: the CT runs with `nesting=1`, so any
user in it can open a namespace of its own (`unshare -Urm`) and mount
something else over the policy there (see [SECURITY.md](SECURITY.md)).
Layers 2 and 3 enforce the hard boundary outside the CT.

### 2. Host-enforced Proxmox LXC firewall (outside container control)

The Proxmox firewall runs on the hypervisor bridge, so a root process
inside the sandbox cannot flush or disable it. With `FIREWALL=on`
(default), the script attaches `firewall=1` to `net0` and atomically
writes `/etc/pve/firewall/<CTID>.fw` **before** the container boots:

| `EGRESS_POLICY` | Inbound | Outbound |
| --- | --- | --- |
| `lan-block` *(default)* | `DROP` except SSH (`TCP 22`) | Allows DHCP, DNS (`53`, see below), explicit `EGRESS_ALLOW`, and general internet; **DROPs** RFC1918 LAN (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local/metadata (`169.254.0.0/16`), CGNAT (`100.64.0.0/10`), the benchmark range (`198.18.0.0/15`), IPv6 ULA, link-local and site-local (`fc00::/7`, `fe80::/10`, `fec0::/10`), IPv6 that carries an IPv4 address (NAT64 `64:ff9b::/96`, 6to4 `2002::/16`, Teredo `2001::/32`), and LAN multicast and broadcast (`224.0.0.0/4`, `255.255.255.255`, UDP to `ff00::/8`: mDNS, SSDP, LLMNR) |
| `strict` | `DROP` except SSH (`TCP 22`) | `policy_out: DROP`; allows **only** DHCP, DNS (`53`, see below), and `EGRESS_ALLOW` |
| `off` | Unmanaged | Unmanaged (`firewall=1` omitted; managed `.fw` removed) |

**Native IPv6 needs one setting.** `lan-block`'s built-in ranges are all
private. If your network has public IPv6, the sandbox picks up a public
address from your router like any other device, and every LAN device's
public IPv6 address is reachable through a rule set that only knows
private ranges. List your ISP-delegated prefix in `EGRESS_DENY`, once,
for every agent:

```bash
echo 'EGRESS_DENY=2a10:d585:7f66::/48' >> /root/.ai-sandbox/config.env   # your prefix
```

`up` and GUI Start warn when a sandbox has public IPv6 and `EGRESS_DENY`
is empty, and suggest the /48 from the sandbox's own address.
`EGRESS_ALLOW` still punches holes before it.

**DNS reaches any address until you name your resolvers.** Without
`EGRESS_DNS`, the DNS rules open port 53 (TCP and UDP) to every
address: every device on your LAN under `lan-block`, and the whole
internet under `strict`, where a port that is always open can carry
more than lookups. List the resolver(s) your sandboxes use (the
`nameserver` lines in a sandbox's `/etc/resolv.conf`), and only those
get port 53:

```bash
echo 'EGRESS_DNS=192.168.3.1' >> /root/.ai-sandbox/config.env   # your resolver(s), comma-separated
```

`up` and GUI Start warn when `EGRESS_DNS` is empty, and when a sandbox's
resolver is missing from it, since its lookups would then be dropped.

An `EGRESS_ALLOW` entry is an address or CIDR, which opens **every** port
on it, or the same with a port, which opens just that one:
`192.168.3.50:443` (TCP), `192.168.3.0/24:53/udp`, `[2001:db8::5]:443`.
An IPv6 entry with a port needs the brackets; without them it is an
address. Prefer the one-port form for anything on your LAN.

```bash
# Allow one internal LAN Git server's HTTPS port while keeping the rest of the LAN blocked
EGRESS_ALLOW=192.168.3.50:443 /root/ai-sandbox.sh up mistral

# Strict egress: drop all outbound except an explicit proxy
EGRESS_POLICY=strict EGRESS_ALLOW=192.168.3.10:3128 /root/ai-sandbox.sh up mistral
```

**Datacenter firewall prerequisite:** Proxmox ignores per-CT `.fw` rules
unless its own firewall is on. So `up`, `bake` and a GUI Start stop with
`refusing to start an unfiltered sandbox` unless all of these are true:

- the **Datacenter** firewall is on (a new Proxmox install has it off);
- the **node's** firewall has not been turned off (it is on by default);
- `pve-firewall.service`, or the newer `proxmox-firewall.service`, runs.

The script never turns a firewall on for you, since that could lock you out
of SSH or the web UI. To turn it on safely:

1. Keep an SSH session to the host open while you do this.
2. Proxmox leaves SSH (`22`) and the web UI (`8006`) open to the host's own
   network only. If you reach the host from another network (a VPN, say),
   first add that network to an IP set named `management`
   (**Datacenter > Firewall > IPSet**). If the host serves anything else (a
   file share, say), first add a rule that allows it.
3. Set **Datacenter > Firewall > Options > Firewall: Yes**.
4. Run `up <agent>`, and confirm that `status <agent>` shows
   `firewall: lan-block (enforced)`.

`FIREWALL_REQUIRE_HOST=off` in `config.env` starts sandboxes anyway. `up`
then only warns, and until the firewall is on a sandbox can reach your whole
LAN.

### 3. Account-level connectors (manual, per provider)

Connectors attached to your account at the provider live outside the
container and host, so the script cannot toggle them.

**Mistral (Vibe Work)** — connectors such as Slack, Gmail, Notion, the
GitHub App, Linear, Atlassian, Outlook, Box, SharePoint, and Stripe:

1. **Default-deny connectors per chat**: disable all connectors in the
   sandbox chat (**`+` > Tools**) while keeping them connected at the
   account level for normal work.
2. **Never pre-authorize connector functions ("Always allow").**
3. **Restrict write-capable connectors**: prefer read-only functions, or
   keep write-capable connectors disabled for sandboxed runs.
4. **Strip ambient context**: do not attach scheduled tasks, shared
   projects, libraries, or knowledge files that carry host, LAN, or
   hypervisor details into a sandbox session.

References: [Vibe Work Connectors](https://docs.mistral.ai/vibe/work/connectors),
[Vibe Work Safety and Approvals](https://docs.mistral.ai/vibe/work/safety-and-approvals).

## Subcommands

`/root/ai-sandbox.sh <command> [agent]` (or `AGENT=<agent>` in the environment):

| Command | Action |
| --- | --- |
| `up <agent>` | destroy any prior sandbox for that agent, rebuild, start, provision, print ssh line |
| `down <agent>` | clobber the disk and park a fresh stopped stub (GUI Start-able) |
| `purge <agent>` | destroy completely — no stub, gone from the tree |
| `reset <agent>` | `down` then `up` — fresh rebuild mid-work |
| `status [agent]` | one agent's CTID, state, provisioned or not, IP and firewall; every ai-sandbox CT when no agent is given |
| `ip <agent>` | the current IP (empty if not running, or if the address it reports is another machine's; a warning says so) |
| `sshinfo <agent>` | the IP, the SSH host key read from inside the CT, and the sandbox's public key, for desktop scripts that pin the host key |
| `ssh <agent> [command]` | ssh in with the managed key (or run one command); only the host key read from inside the CT is accepted |
| `shell <agent>` | root shell inside the CT (`pct enter`) |
| `export <agent>` | desktop bundle (keypair copy + ssh-config + per-OS instructions) |
| `agents` | list the agent profiles and their default CTIDs |
| `bake` | build a golden template with every agent's CLI in the free slot (see [Golden template](#golden-template-bake)) |
| `timer [on\|off]` | weekly `bake` via a systemd timer; no argument shows its schedule, next run and last result |
| `update` | install `main`'s copy of the script now (previous copy kept beside it as `.bak`); a copy in a git checkout is updated with `git pull` instead |
| `hook` | internal — called by the PVE hookscript shim with (vmid, phase) |

## Self-check and update

The script is installed by hand, so local copies drift. `up` and `bake`
therefore compare the running script's sha256 with the copy on `main`
(`RAW_URL`). When they differ, they say so and carry on with the copy you
have: nothing is installed until you decide. Read what changed on `main`,
then run `/root/ai-sandbox.sh update`, which installs it (only after it
passes `bash -n`; the previous copy is kept as `ai-sandbox.sh.bak`; the
swap is an atomic `mv`). If the check cannot run (offline, timeout, invalid
file) it warns and proceeds.

| `AUTO_UPDATE` | What `up` and `bake` do |
| --- | --- |
| `check` *(default)* | say when the script differs from `main`; install nothing |
| `on` | install `main`'s copy and re-run the command on it |
| `off` | never fetch |

A GUI Start never checks or fetches, whatever `AUTO_UPDATE` says: it runs
the script you installed. A copy inside a git checkout is never checked or
rewritten (that would change a tracked file and break the next
`git pull`); update it with `git pull`.

Honest caveat for `AUTO_UPDATE=on`: it runs code as root that was fetched
from GitHub without review, so the trust boundary becomes this repo's
`main` branch, and hand-edited local copies are overwritten on the next
build (your edits land in the `.bak`). The default keeps that decision
with you.

## Credentials (rotation and revocation)

Every build pushes the agent's `secrets.env` into the fresh container in
that agent's native form (for Mistral, `/root/.vibe/.env`). Rotate or
revoke at the provider at any time; to rotate locally, edit the host
file — the next rebuild picks it up. Use a credential dedicated to the
sandbox so revoking it never disturbs your other usage.

Both kinds of credential are supported: pay-per-use
**API keys**, and reusable **subscription tokens** where a provider
offers one. Interactive sign-ins are never baked into an image, so they
would be lost at every rebuild; a token in `secrets.env` is the way to
use a subscription.

## Provisioning hooks

Extra setup to run inside each fresh container after base provisioning
(toolchains, repo clones):

- `provision.sh` beside the script — every agent
- `/root/.ai-sandbox/<agent>/provision.sh` — one agent (runs second)

Keep them deterministic to keep rebuilds identical. (Unrelated to the
PVE hookscript.)

## Auto-rebuild on host boot (optional)

`/etc/cron.d/ai-sandbox`:

```cron
@reboot root /root/ai-sandbox.sh up mistral >> /var/log/ai-sandbox.log 2>&1
```

## Troubleshooting

- `no agent given` / `unknown agent` — name the agent:
  `/root/ai-sandbox.sh up mistral`; `/root/ai-sandbox.sh agents` lists
  them.
- `refusing /root/.ai-sandbox/...config.env: ...` — a config file must be
  owned by root and not group/world-writable: `chown root:root <file>;
  chmod 600 <file>`. `bad line in ...` means a line is not `KEY=value`.
- A setting works from the CLI but not from the GUI — the GUI hook runs
  without your shell environment. Put it in the agent's `config.env`.
- `no debian-12 template found; set TEMPLATE manually` — run
  `pveam update`, find a name with `pveam available --section system`,
  then `pveam download local <name>` or set `TEMPLATE=local:vztmpl/<name>`.
- `container started but no IP (check vmbr0/DHCP)` — the bridge has no
  DHCP server. Fix DHCP on that network or set `BRIDGE`; `purge` the
  half-built CT and run `up` again.
- `must run as root` or `permission denied` — `sudo -i` first.
- `warning: DeepSeek rejected DEEPSEEK_API_KEY` — DeepSeek refuses the key
  in that agent's `secrets.env`. Replace it from the desktop
  (`.\ai-sandbox.ps1 secret <agent> -Name DEEPSEEK_API_KEY`, or
  `./ai-sandbox-desktop.sh secret <agent> --name DEEPSEEK_API_KEY`) and run
  `up` again. `...balance cannot pay for requests` means
  the key is fine but the account needs topping up at platform.deepseek.com.
- `another ai-sandbox operation is running on the <agent> sandbox` — a
  build or teardown of that agent is in progress; operations are serial
  per agent by design. Other agents are unaffected.
- `clobber: blkdiscard failed on <dev>: <reason>` — the volume could not
  be discarded (the reason is blkdiscard's own message; for example
  storage without discard support). Set `CLOBBER=zero` in the agent's
  config.env to overwrite instead.
- `refusing to touch CT <id>: it is not this script's sandbox` — the
  ownership guard fired: something else sits at that agent's CTID. Move
  it, or set the agent's `CTID` to a free ID in its config.env.
- `ssh ai-sandbox-<agent>` connects to nothing after a rebuild — the IP
  went stale (DHCP). Re-run `export`, use `vscode-connect`, or set a DHCP
  reservation for the agent's MAC.
- `warning: CT <id> reports <ip>, but on vmbr0 that address answers from
  <mac>, not from the sandbox` — another machine on your network has that
  address, or the sandbox claims one that is not its own. The script does
  not log in there. Try again after ten seconds, in case the address has
  only just moved to the sandbox; if the warning stays, look for a second
  machine with that address (a DHCP reservation per agent avoids it), or
  rebuild with `up <agent>`.
- GUI Start shows `OK` but the sandbox is not usable (no ssh line,
  `vibe: command not found` inside) — post-start found no IP or
  provisioning failed, and Proxmox marks the Start task `OK` whatever the
  hook's exit code. The task log then ends with `post-start: provisioning
  FAILED (exit N)`, after the real error; `status <agent>` says `running,
  NOT provisioned`. Fix the cause, then run `/root/ai-sandbox.sh up
  <agent>`. The `<agent> sandbox ready via GUI` line, or `running,
  provisioned`, is the proof it worked, not the green tick.
- GUI Start fails with `pre-start: CT <id> is not a fresh stub` — the CT
  has booted since it was built (for example the host went down while
  the sandbox was running) and was never parked. Run
  `/root/ai-sandbox.sh up <agent>` on the host; Stop/Start works again
  after that.
- GUI Start fails with `can't lock file '/run/lock/lxc/pve-config-<id>.lock'`
  — another task on that CT is still running (a second click, say).
  Wait for it to finish, then try once.
- GUI Start fails with `pre-start: CT <id> was parked with PIDS_MAX=...` —
  the stub's process limit is fixed when it is parked, and `PIDS_MAX` in
  `config.env` says something else now. (`PIDS_MAX=off` there can also mean
  that a copy of the script from before this setting parked it.) Run
  `up <agent>`, or `down <agent>` to park it again.
- `pre-start: CT <id> is still being parked after the last Stop` — the
  park job from the last GUI Stop is still running (about a minute).
  Wait, then Start again; follow it with
  `journalctl -u ai-sandbox-park-<agent>-<CTID>`. GUI **Restart** always
  hits this: use Stop, then Start. `up` and `down` give the same advice
  while the job holds the agent's lock.
- A GUI Stop ends `OK` but a second `CT <id> - Stop` task fails with
  `can't lock file ... pve-config-<id>.lock`, and the next Start says
  `not a fresh stub` — a script from before the deferred park: post-stop
  tried to park inside the Stop task. Update the script, then run
  `down <agent>` (or `up <agent>`) once.
- `self-check: could not fetch/validate ...` (warning, build continues) —
  the self-check could not reach `RAW_URL`; harmless offline.
- `self-check: this copy differs from main` — `main` has changed since you
  installed the script. Read what changed, then run
  `/root/ai-sandbox.sh update` (`AUTO_UPDATE=off` silences the check).
- GUI console refuses every login, or ssh asks for a password — by
  design: no root password, key-only SSH. Use
  `/root/ai-sandbox.sh ssh <agent>` (or `ssh -i
  /root/.ai-sandbox/ssh/ai-sandbox root@<ip>`), or `shell <agent>`.
- `REMOTE HOST IDENTIFICATION HAS CHANGED` — expected after a rebuild
  (fresh host keys). `up` and GUI Start purge the host-side entry
  automatically; on a desktop with a hand-rolled config,
  `ssh-keygen -R <ip>`.
- `Host key verification failed` when VS Code or `ssh ai-sandbox-<agent>`
  connects from the desktop — the sandbox was rebuilt (from the GUI, or on
  the host) since the desktop pinned its host key. Run
  `.\ai-sandbox.ps1 connect <agent>` or
  `./ai-sandbox-desktop.sh connect <agent>` (or `ssh <agent>`, or
  `vscode-connect`) to pin the new key. With an `export` bundle, run
  `export` again and copy the new `ai-sandbox-<agent>.known_hosts`.
- `'sshinfo' is not allowed over this key` from the desktop — the host's
  dispatcher is older than the desktop scripts. Run `git pull` in the
  host's clone. If the message stays, `/root/ai-sandbox-remote.sh` is a
  copy of its own (an older `init` installed one) that `git pull` never
  updates: link it to the clone's,
  `ln -sfn /root/AI-sandbox/ai-sandbox-remote.sh /root/ai-sandbox-remote.sh`,
  or run `init` again.
- `export`'s scp line points at an unreachable address — rerun with
  `HOST_IP=<reachable-address> /root/ai-sandbox.sh export <agent>`.
- `up`, `down`, `purge`, or a GUI Stop/Restart aborts with the **work
  guard** — the running sandbox holds unpushed git work. Tool caches never
  count: repos under `node_modules`, `.cache` or `.tmp` (such as the Codex
  extension's `~/.codex/.tmp/plugins`) are skipped. A repo listed as
  `git cannot read it` could not be checked at all: repair or remove its
  `.git`, or proceed past it. Push or extract
  it and re-run; `FORCE=1` proceeds without prompting (a rescue archive
  is still taken first). Archives go to the first usable entry of
  `RESCUE_STORAGE`; if the archive fails, nothing is destroyed. Recover
  one with `pct restore <CTID> <archive>`. The newest `RESCUE_KEEP` rescue
  archives are kept; only archives the work guard made count, so your own
  backups of the CT, and any rescue archive you protect in the GUI, are
  never pruned. Rescue archives made by an older copy of the script are not
  on its list: delete those yourself when you no longer need them.
- `firewall: Proxmox Datacenter firewall is disabled ... refusing to start
  an unfiltered sandbox` (or the same about the node firewall or
  `pve-firewall.service`) — Proxmox would ignore the sandbox's firewall
  rules. Turn its firewall on as described under the
  [prerequisite](#2-host-enforced-proxmox-lxc-firewall-outside-container-control)
  and run `up` again. With `FIREWALL_REQUIRE_HOST=off` this is only a
  warning (`... per-CT egress rules ... are NOT enforced`), and the sandbox
  can reach your LAN.
- `warning: the <agent> sandbox has public IPv6 address(es)` — your
  network hands out public IPv6, which `lan-block`'s private ranges do
  not cover. Set `EGRESS_DENY` to your delegated prefix (see
  [layer 2](#2-host-enforced-proxmox-lxc-firewall-outside-container-control))
  and rebuild (`down`, or `up`).
- The container cannot reach a LAN Git server, proxy, or registry —
  expected under `lan-block`. Punch a surgical hole for just the port it
  needs with `EGRESS_ALLOW=<ip>:<port>` (an address alone opens every port
  on it).
- `refusing to overwrite unmanaged firewall ruleset` — a `.fw` file
  without this script's marker sits at that CTID; inspect it, pick
  another `CTID`, or set `FIREWALL=off`.
- The agent blocks MCP servers, connectors, or auto-approve — expected:
  see [layer 1](#1-in-container-agent-policy-automated-on-every-rebuild).

Mistral-specific:

- Every prompt fails with `Invalid API key` although `/whoami`
  authenticates and reports `Plan: Free` on a paid account — the key is
  a **Studio** key without the Vibe Code entitlement. Create a **Vibe**
  key at chat.mistral.ai (Code > Vibe CLI), put it in
  `/root/.ai-sandbox/mistral/secrets.env`, and `up` again; `/whoami`
  should then show `Key scope: vibe`.
- The Mistral Vibe extension is gone after a rebuild — expected; list
  `mistralai.mistral-vibe-code` in `remote.SSH.defaultExtensions` so it
  reinstalls itself on connect.
- No DeepSeek models in `/model` — the last build found no
  `DEEPSEEK_API_KEY` in `/root/.ai-sandbox/mistral/secrets.env` (a build
  that found one prints `deepseek: Vibe lists deepseek-v4-pro and
  deepseek-flash under /model`). Set it with
  `.\ai-sandbox.ps1 secret mistral -Name DEEPSEEK_API_KEY` or
  `./ai-sandbox-desktop.sh secret mistral --name DEEPSEEK_API_KEY`, and
  `up mistral` again.

## Tests

Five automated test suites cover the host script, restricted dispatcher, desktop
scripts, and the `geminiproxy` loopback proxy:

- `tests/run-tests.sh` dry-runs `ai-sandbox.sh` against offline mock `pct`,
  `pveam`, `pvesm`, `vzdump`, `curl`, `systemd-run`, and `systemctl` commands
  (requires root, bash, python3, and `ssh-keygen`; refuses to run on a real
  Proxmox host). The scripts that `ai-sandbox.sh` runs inside a container do run
  there, in a temporary folder that stands in for the container:
  ```bash
  sudo bash tests/run-tests.sh
  ```
- `tests/run-remote-tests.sh` tests `ai-sandbox-remote.sh` as any user:
  ```bash
  bash tests/run-remote-tests.sh
  ```
- `tests/run-desktop-tests.sh` tests `ai-sandbox-desktop.sh` and
  `vscode-connect.sh` on Linux and macOS, as any user. They run in the Bash that
  you start it with, so on a Mac take its own:
  ```bash
  /bin/bash tests/run-desktop-tests.sh
  ```
- `tests/test-gemini-proxy.mjs` tests the `geminiproxy` translation proxy
  (auth, routing, streaming, tool calls, schema depth, SSRF/redirect blocking,
  request limits, slow clients, and adversarial error handling):
  ```bash
  node tests/test-gemini-proxy.mjs
  ```
- `tests/test-powershell.ps1` runs runtime tests against `ai-sandbox.ps1` and
  `vscode-connect.ps1`, in the PowerShell that you start it with (Windows
  PowerShell 5.1, or `pwsh` on Windows and Linux):
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File tests\test-powershell.ps1
  ```

CI (`.github/workflows/tests.yml`) runs all five suites on Linux on every push to
`main` and every pull request, and the desktop ones also on Windows (PowerShell
5.1 and 7) and macOS, along with `bash -n`, `node --check`, ShellCheck
(`-S warning`), PowerShell parser + pinned `PSScriptAnalyzer`, and an
executable-bit check. When writing a Bash test, use `check_sh "desc" 'a && b'`
for a compound condition: `check "desc" a && b` only runs `a` inside the check,
so `b` is never counted.

The dry-run suite proves the scripts' logic, not Proxmox's behaviour: test a
real build on your PVE host before relying on a change.

## Roadmap

Work is tracked as PTFs and hardening waves (see [forwardload.md](forwardload.md)):

1. **PTF 1 — profiles and instances** *(done)*: the Mistral
   sandbox refactored into an agent profile; per-agent instances that
   can run in parallel; host state and config files under
   `/root/.ai-sandbox`.
2. **PTF 2 — bake and spawn** *(done)*: build a golden template
   (`bake`, weekly with `timer on`, with a check that no credential ever
   lands in it), then start each session as a linked clone (~30 s on
   pve1, from ~1.5 min). Full rebuild stays available (`MODE=rebuild`).
   CLIs are as fresh as the last bake; `TOPUP=on` re-installs at spawn
   when you need the latest.
3. **PTF 3 — Claude Code profile** *(done)*: API key or subscription
   token (`claude setup-token`), managed-settings policy.
4. **PTF 4 — Gemini CLI profile** *(done)*: AI Studio key, system
   settings policy, Node 22 for the npm package.
5. **PTF 5 — drop-in profiles** *(done)*: any other agent as
   `/root/.ai-sandbox/profiles/<agent>.sh`, checked before it is
   sourced; Codex CLI as a shipped example (Claude Code on DeepSeek
   started as one and is built in now).
6. **PTF 6 — desktop control** *(done)*: `ai-sandbox.ps1` (Windows) and
   `ai-sandbox-desktop.sh` (Linux/macOS) drive `up`/`down`/`status`,
   secrets and drop-in profiles from a desktop through `ai-sandbox-remote.sh`,
   a restricted-key dispatcher on the host
   (see [Driving it from your desktop](#driving-it-from-your-desktop-restricted-key)).
7. **DeepSeek, OpenCode and a cheat sheet** *(done)*: Claude Code on
   DeepSeek as the built-in `deepseek` agent; OpenCode on DeepSeek as a
   drop-in example, optionally with a local llama-server model; a one-page
   [cheat sheet](cheatsheet.md).
8. **Review fixes** *(done)*: every teardown checks the sandbox it
   is about to destroy for unsaved work; the self-check reports instead of
   installing (`AUTO_UPDATE=check`) and a GUI Start never fetches code;
   desktop connections pin each rebuild's SSH host key and fetch a sandbox
   key that changed; `EGRESS_ALLOW` entries can open a single port; rescue
   retention prunes only the archives it made. Follow-ups from first use: a
   work-guard pass lasts for its whole operation, however long the rescue
   backup takes; tool caches never count as work; `init` links the
   dispatcher to your clone, so `git pull` updates it.
9. **DeepSeek in the Mistral sandbox** *(done)*: a DeepSeek key in
   the `mistral` agent's `secrets.env` adds DeepSeek's models to Vibe,
   beside Mistral's; `VIBE_MODEL` picks the model Vibe starts on.
10. **Vibe on DeepSeek** *(done)*: the built-in `vibedeepseek`
    agent (CT 1057) runs Mistral Vibe on DeepSeek in a sandbox of its own,
    beside `mistral` on Mistral's models.
11. **DeepSeek key check** *(done)*: every build asks DeepSeek
    whether it accepts the key, so a refused key, or an account that can no
    longer pay, is a plain warning in the build output instead of an error
    inside the sandbox later.
12. **More agents on DeepSeek & `geminiproxy`** *(done)*: eight example
    drop-ins run coding agents on DeepSeek or OpenAI-compatible APIs: Codex CLI,
    Crush, GitHub Copilot CLI, Qwen Code, the Cline CLI, Aider, Goose, and
    `geminiproxy` (CT 1058 to 1065).
13. **Security hardening & least-privilege isolation (Waves 1–7)** *(done)*:
    host-side IP lookup, `vzdump` credential exclusions, fail-closed
    `pve-firewall` enforcement + `INGRESS_SSH_ALLOW`, root-only `LOCK_DIR` +
    ancestor-verified `hook_lock`, hardened `ai-sandbox-remote.sh` & desktop
    wrappers (`ai-sandbox-desktop.sh` / `ai-sandbox.ps1`), `PIDS_MAX` cgroup2
    PID limits, opt-in non-root `SANDBOX_USER` + `_geminiproxy` service user,
    `SSH_KEY_SCOPE=per-agent`, and pinned `export` `known_hosts`.

Decisions so far: parallel instances (one CT per agent from a shared
golden template); both API keys and subscription tokens supported where
the provider allows; weekly bake, no CLI update at spawn by default.

## Security notes

See [SECURITY.md](SECURITY.md) for vulnerability reporting and the full threat
model. Key points and explicit caveats:

- No credentials are stored in this repository (see `.gitignore`). Each
  agent's credential and the sandbox SSH private key live only on the
  host (`/root/.ai-sandbox`) and inside the ephemeral container — until
  a desktop fetches the sandbox key via `connect` or `export`.
- Containers are unprivileged with nesting enabled and a host-side cgroup2
  PID limit (`PIDS_MAX=512` by default) to prevent fork bombs.
- **In-CT privilege (`SANDBOX_USER` & `_geminiproxy`):** by default
  (`SANDBOX_USER=root`), SSH access is key-only (`PermitRootLogin prohibit-password`),
  and the agent runs as container root (meaning it could edit `/etc/*` Layer-1
  policies inside its own CT). Set `SANDBOX_USER=agent` to isolate sessions
  under an unprivileged user (`PermitRootLogin no`, no passwordless `sudo`),
  which can neither change the `/etc/*` policies (`444 root:root`) nor read
  `geminiproxy`'s `_geminiproxy`-owned `upstream.env` (`600`). Because of
  nesting, it can still hide a policy from a CLI that it starts itself
  (`unshare -Urm`, see [SECURITY.md](SECURITY.md)), so Layer 1 stays a
  guardrail; the container and the host firewall are the boundary.
- **Sandbox SSH key scope (`SSH_KEY_SCOPE`):** default `SSH_KEY_SCOPE=shared`
  uses one keypair across all sandboxes. Set `SSH_KEY_SCOPE=per-agent` to keep
  separate keypairs per agent (`STATE_DIR/<agent>/ssh/ai-sandbox` on the host,
  `~/.ssh/ai-sandbox-<agent>` on desktops).
- **Drop-in profiles (`REMOTE_PROFILES`):** drop-in `.sh` files are sourced as
  host `root`. `REMOTE_PROFILES` defaults to `off`; enabling `REMOTE_PROFILES=on`
  effectively trusts the restricted desktop key with host-root code execution.
- **Rescue backups (`vzdump`):** pre-teardown rescue archives exclude injected
  credentials (`profile_<agent>_credential_paths`, `authorized_keys`, SSH host
  keys, `.netrc`, `.git-credentials`, `.npmrc`), in `/root` and in each home
  directory under `/home`, but still archive everything else in the agent's
  workspace (`/root`, `/home`). Protect backup storage accordingly
  and use least-privileged, revocable credentials.
- Config files are parsed, never executed, and refused unless root-owned
  and not group/world-writable.
- Clobber protects the stopped CT's disk only; for physical-theft threat
  models, LUKS-encrypt the PVE host.
- Destructive operations are ownership-guarded and fail closed in GUI
  hooks.
- The script never replaces itself unless you ask: by default the
  self-check only reports that `main` has changed (`AUTO_UPDATE=check`),
  uses HTTPS (`TLS 1.2+`), and a GUI Start never fetches code.
- Desktop connections (`ai-sandbox.ps1`, `ai-sandbox-desktop.sh`,
  `vscode-connect.*`) and `export` bundles pin each rebuild's SSH host key
  (`StrictHostKeyChecking yes` in `ai-sandbox-<agent>.known_hosts`), prepended
  to the top of `~/.ssh/config` so an earlier `Host *` cannot disable pinning.
- The isolation boundary includes **tool and connector access**, not
  just the container: every build disables the agent's connectors, MCP
  servers, and auto-approve by default and attaches a host-enforced
  egress firewall (`FIREWALL_REQUIRE_HOST=on` fails closed if Proxmox's
  Datacenter/node firewall or `pve-firewall.service` is off); disable
  account-level connectors at the provider too
  (see [Connector & egress hardening](#connector--egress-hardening)).
