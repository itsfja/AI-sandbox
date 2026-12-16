# Security Policy

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for a security vulnerability.

Instead, report it privately via GitHub's **Report a vulnerability** button under
the repository's **Security** tab (GitHub Private Vulnerability Reporting), or
contact the repository maintainer directly. Include:

- Affected script(s), configuration settings, and Proxmox VE / OS versions
- Steps to reproduce or a minimal proof of concept
- Expected vs. actual impact across trust boundaries

We aim to acknowledge reports within 72 hours and coordinate a fix before public
disclosure.

## Supported Versions

Security fixes are applied to the `main` branch. Keep your Proxmox host clone
and desktop scripts up to date (`git pull`, or check `/root/ai-sandbox.sh status`
and `AUTO_UPDATE=check`).

## Threat Model & Boundaries

`AI-sandbox` isolates coding agents inside ephemeral, unprivileged Proxmox LXC
containers, enforced from the host. Understand these explicit boundaries when
hardening a deployment:

1. **Container vs. Host (primary boundary):**
   - Containers are unprivileged LXC CTs with host-enforced `pve-firewall`
     egress/ingress rules (`FIREWALL=on`, `FIREWALL_REQUIRE_HOST=on`), ownership
     tags (`SANDBOX_TAG`), and a host-side cgroup2 PID cap (`PIDS_MAX=512`).
   - Host-side operations (`sandbox_ip`, `guard_ct`, firewall rules, `vzdump`)
     avoid trusting container-controlled strings or files.
2. **In-CT privilege (`SANDBOX_USER` & `_geminiproxy`):**
   - By default (`SANDBOX_USER=root`), an agent runs as container root and can
     modify `/etc/*` Layer-1 agent policies inside its own CT.
   - Set `SANDBOX_USER=agent` (in `/root/.ai-sandbox/config.env` or per-agent
     `config.env`) to run SSH/VS Code and the agent as an unprivileged user with
     `PermitRootLogin no` and no passwordless `sudo`. That user cannot change the
     managed policies in `/etc` (mode `444`, root-owned).
   - **The Layer-1 policy stays a guardrail, even then.** Containers run with
     `--features nesting=1`, which systemd inside them needs, so any user in the
     container can make a user and mount namespace of its own
     (`unshare -Urm`), mount another file over `/etc/...` there, and start the
     agent's CLI against that. The real policy file is not changed, and file
     permissions still hold (the `_geminiproxy` key below stays unreadable), but
     the CLI no longer reads the policy. Vibe's policy is not in `/etc` at all:
     it is `~/.vibe/config.toml`, which belongs to the user that runs Vibe.
     What an agent must not be able to do at all has to be stopped outside the
     container: by the container boundary, the host firewall (item 1), and the
     connector settings of your account at the provider.
   - In `examples/profiles/geminiproxy.sh`, `ai-sandbox-gemini-proxy.service`
     runs as a dedicated `_geminiproxy` system user (`ProtectSystem=strict`,
     `ProtectHome=yes`, `PrivateTmp=yes`) owning
     `/etc/ai-sandbox-gemini-proxy/upstream.env` (`0600`), isolating the
     upstream provider API key from an unprivileged `SANDBOX_USER`.
3. **Desktop-to-Host (`ai-sandbox-remote.sh`):**
   - The desktop key is restricted via `authorized_keys` `restrict,pty,command=`
     to explicit sandbox verbs and never grants a host root shell.
   - `REMOTE_PROFILES=off` by default. Enabling `REMOTE_PROFILES=on` allows the
     desktop key to upload drop-in `.sh` files that are sourced as host `root`;
     treat `REMOTE_PROFILES=on` as granting host-root code execution to that
     desktop key.
4. **Sandbox SSH Keys (`SSH_KEY_SCOPE`):**
   - Default `SSH_KEY_SCOPE=shared` uses one keypair across all sandboxes.
   - Set `SSH_KEY_SCOPE=per-agent` to isolate keys per agent
     (`/root/.ai-sandbox/<agent>/ssh/ai-sandbox` and `~/.ssh/ai-sandbox-<agent>`).
   - Desktop scripts and `cmd_export` pin each container's `ed25519` host key
     in `~/.ssh/ai-sandbox-<agent>.known_hosts` with `StrictHostKeyChecking yes`.
5. **Rescue Backups (`vzdump`):**
   - Pre-teardown `vzdump` archives exclude injected credentials
     (`profile_<agent>_credential_paths`, `authorized_keys`, host keys,
     `.netrc`, `.git-credentials`, `.npmrc`), but **do** contain everything in
     the agent's workspace (`/root`, `/home`). Protect your backup storage
     accordingly and use least-privileged, revocable API keys.
