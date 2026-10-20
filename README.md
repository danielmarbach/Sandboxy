# Sandboxy

Run [pi](https://pi.dev) coding agents in [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/)
(`sbx`) microVMs on a Mac: one VM per task, driven from [Herdr](https://herdr.dev) panes, reachable from
another machine. The agent works normally inside its VM (extensions, subagents, web research, Docker for
Testcontainers) but can't touch the host: it has no SSH or password-manager access and no credential that
can push, and its work comes back as git commits you review, rewrite as your own and push yourself.
Optionally it gets `gh` for PRs and issues through a per-sandbox token that dies with the sandbox.

```sh
sandboxy                                          # guided menus; prints the commands below as it goes
sbx-task --work ../shared-lib my-app fix/retry   # fetch, branch, create the VM, open a Herdr tab with pi
sbx-done my-app-fix-retry                         # review, push / PR / merge as you, remove the VM
```

## How it fits together

- **One microVM per task**, from a template with pi, pi-claude-bridge, Claude Code, Node, and optionally
  the .NET SDKs with a warm NuGet cache. The VM has its own Docker engine.
- **Clone mode:** the agent works on a private clone of your repo. You fetch its commits from a git
  daemon in the VM; nothing in the VM can push.
- **Credentials stay on the host.** The VM holds placeholder tokens; the sbx proxy swaps in your Claude
  subscription token for `api.anthropic.com` and, optionally, a ChatGPT token for `api.openai.com`.
- **Network:** "protect the host, not the internet". Public hosts are open by default; the host, LAN and
  private ranges are denied. Stricter allowlist tiers exist.
- **Herdr** on the host owns one pane per sandbox, shows each agent's state, and resumes them after a
  restart. You can attach from another Mac over SSH.

Details: [architecture](docs/architecture.md) · [security](docs/security.md) ·
[operations](docs/operations.md) · [remote access](docs/remote-access.md) ·
[commit signing](docs/signing.md) · [sbx behaviour notes](docs/sbx-behaviour.md) ·
[decisions](docs/decisions.md) · [network policy](policy/README.md)

## Requirements

- macOS on Apple Silicon (the only platform tested), with a logged-in GUI session (see
  [operations](docs/operations.md)).
- Docker Sandboxes `sbx` (tested with v0.48.0) and Docker Desktop (to build the templates).
- Herdr (tested with 0.9.5), git, optionally `gh`.
- A Claude subscription and the Claude Code CLI on the host (for `claude setup-token`).

## Setup

1. Keep the host's SSH agent out of the VMs and start from deny-all:

   ```sh
   sbx settings set ssh.agentForwardingEnabled false && sbx daemon restart
   sbx policy init deny-all
   ```

2. Build and load the templates (`pi-base` for Node/Python repos, `pi-dotnet` adds .NET):

   ```sh
   template/build.sh all        # WARMUP_REPO=<repo> pre-warms NuGet with that repo's packages
   ```

3. Store the Claude token as a proxy-only secret. It is read from stdin, so it never reaches the command
   line or your shell history:

   ```sh
   claude setup-token
   read -rs T; printf '%s' "$T" | sbx secret set-custom --host api.anthropic.com \
     --env CLAUDE_CODE_OAUTH_TOKEN --placeholder 'sk-ant-oat01-{rand}'; unset T
   ```

   Don't store `sbx secret set github` or `sbx secret set anthropic`; the scripts refuse to run if either
   exists ([why](docs/sbx-behaviour.md#credentials)).

   Optional, for pi's `openai/*` models on a ChatGPT subscription: run `scripts/chatgpt-secret.sh`. The
   first run asks you to log in once with a pi login reserved for sandboxes (pick "OpenAI (ChatGPT
   subscription)"); the second registers the secret
   ([how it works](docs/decisions.md#chatgpt-subscription-through-a-refreshed-custom-secret)).

4. Put the commands on your PATH and configure Herdr:

   ```sh
   scripts/install-host.sh                                   # symlinks into ~/.local/bin
   cat herdr/config.fragment.toml >> ~/.config/herdr/config.toml
   scripts/install-launch-agents.sh                          # optional: sbx daemon + Herdr server at login
   ```

   Then run `sandboxy`: its menu checks this setup, offers fixes, and is the easiest way to start a task.

5. Optional: give your host agent the operator skill, e.g. link `skills/operator` into
   `~/.agents/skills/sbx-operator`.

## Daily use

In a Herdr pane on the host:

| Command | What it does |
|---|---|
| `sandboxy` | Guided menu: check setup, start a task, open/extend/deliver/remove a sandbox; prints the equivalent command. |
| `sbx-task [--read <repo>]... [--work <repo>]... [--skills] [--nuget] [--host-port <port>]... [--gh] <repo> <branch>` | Clone or fetch the repo, prepare the branch from origin, create the sandbox, open a Herdr tab with pi. Again: focus that tab. |
| `sbx-done <name>` | Show each repo's new commits, then diff / push / push + PR / merge / remove. Flags `--push --pr --merge --rm` for scripts. |
| `sbx-pi-attach <name>`, `sbx-pi-resume <name>` | Attach to the sandbox's pi; start the VM and continue the last conversation. |
| `scripts/rm-sandbox.sh <name>` | Remove a sandbox after its work is safe on the host. |

`<repo>` is a path, a directory under `~/Projects` (`SBX_PROJECTS`), or `owner/repo` to clone. `--read`
mounts another repo read-only; `--work` gives the agent its own clone of it on the same branch. Running
`sbx-task --work <repo>` again for an existing sandbox adds the repo when a task grows mid-conversation,
without restarting it. `--gh`
opens GitHub's token page pre-filled for the main and `--work` repos (pull requests and issues write,
contents read), asks for the token, and stores it as a proxy-only secret scoped to the sandbox: the agent
can search, comment, edit PR descriptions and read CI logs with `gh`, but not push or merge
([architecture](docs/architecture.md#credentials)).

- `--skills` adds your skills repo (the skillshare source) as a `--work` repo, so the agent can write
  skills that come back for review through `sbx-done`.
- `--nuget` mounts your NuGet cache read-only as a fallback package folder: packages you restored on the
  host, private ones included, restore in the sandbox without a feed or credentials.
- `--host-port 11434` lets the agent reach a service on your Mac, such as Ollama, at
  `host.docker.internal:11434`. Only in the `restricted` and `research` tiers
  ([why](docs/security.md#host-ports)).

Environment knobs (`NET`, `SBX_PI_MODEL`, `SBX_MEMORY`, …) are listed at the top of each script.

## Layout

| Path | What |
|---|---|
| `scripts/` | Host commands: `wizard.sh`, `task.sh`, `done.sh`, `new-sandbox.sh`, `attach.sh`, `resume.sh`, `fetch-sandbox.sh`, `rm-sandbox.sh`, `herdr-report.sh`, `install-host.sh`, `install-launch-agents.sh`, `chatgpt-secret.sh` |
| `template/` | Dockerfile (targets `pi-base`, `pi-dotnet`), `build.sh`, the in-VM launcher `bin/pi-session`, pi settings, tmux config, the workspace skill |
| `kits/pi-sandbox/` | The sbx kit the sandboxes run (declares no credentials) |
| `policy/` | Network allow/deny files, one reason per host |
| `skills/operator/` | Skill for an agent on the host that operates the sandboxes |
| `herdr/` | Herdr config fragment (resume after restart) |
| `docs/` | The documents linked above |

## Tested versions

| Component | Version |
|---|---|
| `sbx` | v0.48.0 |
| Base template | `docker/sandbox-templates:shell-docker` (Ubuntu 26.04), pinned by digest in the Dockerfile |
| pi | 1.3.0, with pi-claude-bridge 0.9.3 and Claude Code 2.1.292 |
| pi packages | pi-subagents 0.79.0, context-mode 1.0.169, rpiv-todo 2.13.9, pi-tgrep 0.5.0, pi-web-search 1.7.0 |
| .NET SDKs / Node | 8.0.426 and 10.0.402 / 24.22.0 |
| Herdr | 0.9.5 |

Exact image ids are in `template/VERSIONS.txt` after a build.

## Known limitations

- **SQL Server Testcontainers** on Apple Silicon: the image is amd64-only and the VM has no emulation.
  RabbitMQ, PostgreSQL and other multi-arch images work.
- **Creating sandboxes from a plain SSH shell** fails because the CLI can't read the login keychain. Run
  it in a Herdr pane of a server started in the GUI login ([remote access](docs/remote-access.md)).
- **DNS rebinding:** hostnames that resolve to private IPs pass the open tier's denies. Close it with a
  host firewall rule ([security](docs/security.md#dns-rebinding)).
