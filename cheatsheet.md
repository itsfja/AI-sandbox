# AI-sandbox cheat sheet

One page for day-to-day use from a Windows (`ai-sandbox.ps1`) or Linux/macOS
(`ai-sandbox-desktop.sh`, with `--code` / `--name` flags) desktop. The
[README](README.md) has the details.

## Every day (in your clone of this repo)

**Windows (PowerShell):**

```powershell
cd $HOME\AI-sandbox
.\ai-sandbox.ps1 up deepseek -Code      # fresh sandbox, VS Code opens inside it
.\ai-sandbox.ps1 down deepseek          # wipe it when you're done
```

**Linux / macOS (Bash):**

```bash
cd ~/AI-sandbox
./ai-sandbox-desktop.sh up deepseek --code
./ai-sandbox-desktop.sh down deepseek
```

- **Push your work before `down`.** Every sandbox starts clean and `down`
  wipes the disk. It stops and asks if it finds uncommitted or unpushed work.
- In VS Code, use the agent the sandbox is for (deepseek and claude:
  **Claude Code**, the ✱ icon; mistral and vibedeepseek: **Mistral Vibe**).
  Close any other agent's panel that asks you to sign in.
- **After a rebuild from the Proxmox GUI**, run
  `.\ai-sandbox.ps1 connect <agent>` (or `./ai-sandbox-desktop.sh connect <agent>`)
  before reopening VS Code from its recent list. Every rebuild has a new SSH
  host key, which `connect` pins; until then VS Code says
  `Host key verification failed`.

| Windows (`ai-sandbox.ps1`) | Linux/macOS (`ai-sandbox-desktop.sh`) | Does |
| --- | --- | --- |
| `.\ai-sandbox.ps1 agents` | `./ai-sandbox-desktop.sh agents [--meta]` | list the agents |
| `.\ai-sandbox.ps1 status [agent]` | `./ai-sandbox-desktop.sh status [agent]` | one sandbox, or all of them |
| `.\ai-sandbox.ps1 up <agent> [-Code]` | `./ai-sandbox-desktop.sh up <agent> [--code]` | build a fresh sandbox (and open VS Code) |
| `.\ai-sandbox.ps1 connect <agent> [folder]` | `./ai-sandbox-desktop.sh connect <agent> [folder]` | VS Code into a running sandbox |
| `.\ai-sandbox.ps1 ssh <agent> [cmd...]` | `./ai-sandbox-desktop.sh ssh <agent> [cmd...]` | terminal (or command) into a running sandbox |
| `.\ai-sandbox.ps1 reset <agent> [-Code]` | `./ai-sandbox-desktop.sh reset <agent> [--code]` | `down` then `up`: start over mid-work |
| `.\ai-sandbox.ps1 down <agent>` | `./ai-sandbox-desktop.sh down <agent>` | wipe it |
| `.\ai-sandbox.ps1 secret <agent>` | `./ai-sandbox-desktop.sh secret <agent>` | set or change the agent's API key (pasted hidden) |

## Agents

| Agent | Tool | CT | Key in `secrets.env` |
| --- | --- | --- | --- |
| `mistral` | Mistral Vibe CLI | 1051 | `MISTRAL_API_KEY` (add `DEEPSEEK_API_KEY` for DeepSeek's models) |
| `claude` | Claude Code | 1052 | `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN` |
| `gemini` | Gemini CLI | 1053 | `GEMINI_API_KEY` |
| `codex` | OpenAI Codex CLI (drop-in) | 1054 | `OPENAI_API_KEY` |
| `deepseek` | Claude Code on DeepSeek | 1055 | `DEEPSEEK_API_KEY` |
| `opencode` | OpenCode on DeepSeek (drop-in) | 1056 | `DEEPSEEK_API_KEY` |
| `vibedeepseek` | Mistral Vibe on DeepSeek | 1057 | `DEEPSEEK_API_KEY` |
| `codexdeepseek` | Codex CLI on DeepSeek (drop-in) | 1058 | `DEEPSEEK_API_KEY` |
| `crushdeepseek` | Crush on DeepSeek (drop-in) | 1059 | `DEEPSEEK_API_KEY` |
| `copilotdeepseek` | GitHub Copilot CLI on DeepSeek (drop-in) | 1060 | `DEEPSEEK_API_KEY` |
| `qwencodedeepseek` | Qwen Code on DeepSeek (drop-in) | 1061 | `DEEPSEEK_API_KEY` |
| `clinedeepseek` | Cline CLI on DeepSeek (drop-in) | 1062 | `DEEPSEEK_API_KEY` |
| `aiderdeepseek` | Aider on DeepSeek (drop-in) | 1063 | `DEEPSEEK_API_KEY` |
| `goosedeepseek` | Goose on DeepSeek (drop-in) | 1064 | `DEEPSEEK_API_KEY` |
| `geminiproxy` | Gemini CLI on 3rd-party OpenAI-compatible API (drop-in) | 1065 | `DEEPSEEK_API_KEY` or `OPENAI_API_KEY` |

Keys live on the Proxmox host in `/root/.ai-sandbox/<agent>/secrets.env`, so
a rebuilt desktop does not need them again.

**Adding a drop-in** (`profile` needs `REMOTE_PROFILES=on` in the host's
`/root/.ai-sandbox/config.env`):

```powershell
# Windows
.\ai-sandbox.ps1 profile examples\profiles\crushdeepseek.sh
.\ai-sandbox.ps1 secret crushdeepseek       # paste the DeepSeek key
.\ai-sandbox.ps1 up crushdeepseek -Code
```

```bash
# Linux / macOS
./ai-sandbox-desktop.sh profile examples/profiles/crushdeepseek.sh
./ai-sandbox-desktop.sh secret crushdeepseek
./ai-sandbox-desktop.sh up crushdeepseek --code
```

The drop-ins without a VS Code extension run in VS Code's terminal:
`opencode`, `crush`, `copilot`, `qwen`, `cline`, `aider` or `goose session`.

**Vibe on DeepSeek:** use the `vibedeepseek` sandbox. Vibe starts there on
`deepseek-v4-pro`, and `/model` also lists `deepseek-flash`.

```powershell
# Windows
.\ai-sandbox.ps1 secret vibedeepseek        # paste the DeepSeek key
.\ai-sandbox.ps1 up vibedeepseek -Code
```

```bash
# Linux / macOS
./ai-sandbox-desktop.sh secret vibedeepseek
./ai-sandbox-desktop.sh up vibedeepseek --code
```

A DeepSeek key in the `mistral` sandbox also adds DeepSeek's models there, but
that sandbox keeps starting on Mistral. A model picked inside a sandbox, with
`/model` or by asking the agent, only lasts until the next rebuild.

## Pasting a key

- `secret` asks at a hidden prompt. In the classic PowerShell window paste
  with a **right-click** (Ctrl+V may not reach a hidden prompt), or copy the
  key first and run `.\ai-sandbox.ps1 secret <agent> -FromClipboard`
  (Linux/macOS: `./ai-sandbox-desktop.sh secret <agent> --from-clipboard`).
- Never paste a key at the normal `PS>` or `$` prompt: it lands in your
  history.
- If `up` warns that DeepSeek **rejected** the key, it's the wrong key: run
  the `secret` command the warning shows, then `up` again.

## Setting up a new or rebuilt desktop

Nothing on the host needs redoing.

### Windows

1. Install the tools, then open a new PowerShell window:
   ```powershell
   winget install --id Git.Git -e
   winget install --id Microsoft.VisualStudioCode -e
   code --install-extension ms-vscode-remote.remote-ssh
   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
   ```
   (`ssh -V` must print a version; if not, add **OpenSSH Client** under
   Settings → System → Optional features.)
2. Clone the repo:
   ```powershell
   git clone https://github.com/itsfja/AI-sandbox.git $HOME\AI-sandbox
   cd $HOME\AI-sandbox
   ```
3. If the old desktop's key is gone, remove it on the host **first**
   (Proxmox web UI → node → Shell). This removes every desktop key, so do it
   before step 4:
   ```bash
   /root/ai-sandbox-remote.sh remove-keys
   ```
4. Make the new desktop key (asks for the root password once; give the key
   a passphrase):
   ```powershell
   .\ai-sandbox.ps1 init -PveHost root@<proxmox address>
   ```
5. Check: `.\ai-sandbox.ps1 agents` lists the agents. Then
   `.\ai-sandbox.ps1 up deepseek -Code`. VS Code may ask once to trust the
   host; pick **Linux**.

### Linux or macOS

1. Install git, ssh and [VS Code](https://code.visualstudio.com/download).
   On Debian or Ubuntu, `sudo apt install git openssh-client` gets the first
   two; macOS has ssh, and offers to install git the first time you run
   `git`. On macOS, also open VS Code once, press **Cmd+Shift+P** and run
   **Shell Command: Install 'code' command in PATH**. Then:
   ```bash
   code --install-extension ms-vscode-remote.remote-ssh
   ```
2. Clone the repo:
   ```bash
   git clone https://github.com/itsfja/AI-sandbox.git ~/AI-sandbox
   cd ~/AI-sandbox
   ```
3. If the old desktop's key is gone, remove it on the host **first**: step 3
   above.
4. Make the new desktop key (asks for the root password once; give the key
   a passphrase):
   ```bash
   ./ai-sandbox-desktop.sh init --pve-host root@<proxmox address>
   ```
5. Check: `./ai-sandbox-desktop.sh agents` lists the agents. Then
   `./ai-sandbox-desktop.sh up deepseek --code`.

On either one, don't `ssh-add` the desktop key (`ai-sandbox-pve` in your
`.ssh` folder): a plain `ssh root@<host>` would then get only the sandbox
commands, not a shell.

## On the Proxmox host (root shell)

| Command | Does |
| --- | --- |
| `cd /root/AI-sandbox && git pull` | update everything (only once `main`'s CI is green); then `git pull` in your clone on the desktop (`$HOME\AI-sandbox` or `~/AI-sandbox`) |
| `/root/ai-sandbox.sh agents` | list the agents |
| `/root/ai-sandbox.sh status` | every sandbox: state, IP, provisioned (`status <agent>` adds firewall) |
| `/root/ai-sandbox.sh up <agent>` / `down <agent>` | same as from the desktop |
| `/root/ai-sandbox.sh purge <agent>` | remove a sandbox completely |
| `/root/ai-sandbox-remote.sh list-keys` | show the desktop keys |
| `/root/ai-sandbox-remote.sh remove-keys` | remove every desktop key |

In the Proxmox GUI: **Stop** wipes a sandbox, **Start** builds it fresh.
There's no Restart: use Stop, then Start.

## Where things are

| Where | What |
| --- | --- |
| host `/root/AI-sandbox` | the git clone everything runs from |
| host `/root/.ai-sandbox/<agent>/` | `secrets.env` (key), `config.env` (settings) |
| host `/root/.ai-sandbox/profiles/` | drop-in agents you added (`codex.sh`, `opencode.sh`, ...) |
| desktop `%USERPROFILE%\.ai-sandbox\desktop.env` (or `~/.ai-sandbox/desktop.env`) | Proxmox address, written by `init` |
| desktop `~\.ssh\ai-sandbox-pve` (or `~/.ssh/ai-sandbox-pve`) | desktop key (opens only the sandbox commands) |
| desktop `~\.ssh\ai-sandbox` (or `ai-sandbox-<agent>` under `SSH_KEY_SCOPE=per-agent`) | sandbox key (fetched on first `connect`, and again if the host's changes) |
| desktop `~\.ssh\ai-sandbox-<agent>.known_hosts` | the sandbox's pinned SSH host key (rewritten by `connect`, `ssh` and `up`) |
