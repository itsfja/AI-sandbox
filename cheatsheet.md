# AI-sandbox cheat sheet

One page for day-to-day use from a Windows desktop. The [README](README.md)
has the details.

## Every day (PowerShell, in your clone of this repo)

```powershell
cd $HOME\AI-sandbox
.\ai-sandbox.ps1 up deepseek -Code      # fresh sandbox, VS Code opens inside it
.\ai-sandbox.ps1 down deepseek          # wipe it when you're done
```

- **Push your work before `down`.** Every sandbox starts clean and `down`
  wipes the disk. It stops and asks if it finds uncommitted or unpushed work.
- In VS Code, use the agent the sandbox is for (deepseek and claude:
  **Claude Code**, the ✱ icon). Close any other agent's panel that asks you
  to sign in.
- **After a rebuild from the Proxmox GUI**, run
  `.\ai-sandbox.ps1 connect <agent>` before reopening VS Code from its recent
  list. Every rebuild has a new SSH host key, which `connect` pins; until
  then VS Code says `Host key verification failed`.

| Command | Does |
| --- | --- |
| `.\ai-sandbox.ps1 agents` | list the agents |
| `.\ai-sandbox.ps1 status [agent]` | one sandbox, or all of them |
| `.\ai-sandbox.ps1 up <agent> [-Code]` | build a fresh sandbox (and open VS Code) |
| `.\ai-sandbox.ps1 connect <agent> [folder]` | VS Code into a running sandbox |
| `.\ai-sandbox.ps1 ssh <agent>` | terminal into a running sandbox |
| `.\ai-sandbox.ps1 reset <agent> [-Code]` | `down` then `up`: start over mid-work |
| `.\ai-sandbox.ps1 down <agent>` | wipe it |
| `.\ai-sandbox.ps1 secret <agent>` | set or change the agent's API key (pasted hidden) |

## Agents

| Agent | Tool | CT | Key in `secrets.env` |
| --- | --- | --- | --- |
| `mistral` | Mistral Vibe CLI | 1051 | `MISTRAL_API_KEY` (add `DEEPSEEK_API_KEY` for DeepSeek's models) |
| `claude` | Claude Code | 1052 | `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN` |
| `gemini` | Gemini CLI | 1053 | `GEMINI_API_KEY` |
| `codex` | OpenAI Codex CLI (drop-in) | 1054 | `OPENAI_API_KEY` |
| `deepseek` | Claude Code on DeepSeek | 1055 | `DEEPSEEK_API_KEY` |
| `opencode` | OpenCode on DeepSeek (drop-in) | 1056 | `DEEPSEEK_API_KEY` |

Keys live on the Proxmox host in `/root/.ai-sandbox/<agent>/secrets.env`, so
a rebuilt desktop does not need them again.

**DeepSeek inside Vibe:** give the Mistral sandbox a DeepSeek key as well, then
rebuild it. In Vibe, `/model` then lists `deepseek-v4-pro` and `deepseek-flash`.

```powershell
.\ai-sandbox.ps1 secret mistral -Name DEEPSEEK_API_KEY   # paste the DeepSeek key
.\ai-sandbox.ps1 up mistral -Code                        # rebuild with it
```

To make Vibe start on DeepSeek every time, run this once on the Proxmox host.
It applies from the next rebuild. Picking a model inside the sandbox, with
`/model` or by asking the agent, only lasts until the next rebuild.

```bash
echo 'VIBE_MODEL=deepseek-v4-pro' >> /root/.ai-sandbox/mistral/config.env
chmod 600 /root/.ai-sandbox/mistral/config.env
```

## Pasting a key

- `secret` asks at a hidden prompt. In the classic PowerShell window paste
  with a **right-click** (Ctrl+V may not reach a hidden prompt), or copy the
  key first and run `.\ai-sandbox.ps1 secret <agent> -FromClipboard`.
- Never paste a key at the normal `PS>` prompt: it lands in your history.

## Setting up a new or rebuilt desktop

Nothing on the host needs redoing. On the desktop:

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

Don't `ssh-add` the desktop key (`~\.ssh\ai-sandbox-pve`): a plain
`ssh root@<host>` would then get only the sandbox commands, not a shell.

## On the Proxmox host (root shell)

| Command | Does |
| --- | --- |
| `cd /root/AI-sandbox && git pull` | update everything (only once `main`'s CI is green); then `git pull` in `$HOME\AI-sandbox` on the desktop |
| `/root/ai-sandbox.sh agents` | list the agents |
| `/root/ai-sandbox.sh status` | every sandbox: state, IP, firewall |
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
| host `/root/.ai-sandbox/profiles/` | drop-in agents (`codex.sh`, `opencode.sh`) |
| desktop `%USERPROFILE%\.ai-sandbox\desktop.env` | Proxmox address, written by `init` |
| desktop `~\.ssh\ai-sandbox-pve` | desktop key (opens only the sandbox commands) |
| desktop `~\.ssh\ai-sandbox` | sandbox key (fetched on first `connect`, and again if the host's changes) |
| desktop `~\.ssh\ai-sandbox-<agent>.known_hosts` | the sandbox's pinned SSH host key (rewritten by `connect`, `ssh` and `up`) |
