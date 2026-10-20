---
name: sbx-operator
description: Operate pi agents running in Docker Sandboxes (sbx) microVMs from the host, with Herdr panes. Use to create, attach, resume, review, merge or remove sandboxes, edit the network allowlist, read the sbx network log, wire model credentials, or recover after a restart or reboot.
---

# Operating pi sandboxes (host side)

Repo root: `scripts/`, `policy/`, `kits/`, `template/`. Entry points on PATH
(`scripts/install-host.sh`): `sbx-pi-new`, `sbx-pi-attach`, `sbx-pi-resume`.

## Hard rules

1. `sbx settings get ssh.agentForwardingEnabled` must print `false`. If not:
   `sbx settings set ssh.agentForwardingEnabled false && sbx daemon restart`.
2. No real secret goes into a sandbox, a repo file, a command line or shell history. Read tokens
   with `read -rs VAR` and pipe them into `sbx secret …`; never `--value`/`--token`.
3. Never run `/login`, `claude /login` or `claude setup-token` inside a sandbox.
4. Never store `sbx secret set github` or `sbx secret set anthropic`: the first injects your GitHub
   token on github.com for every sandbox, the second breaks the OAuth Bearer path. `sbx-pi-new` refuses
   to run if either exists.
5. Before removing a sandbox, make its work safe: use `scripts/rm-sandbox.sh <name>` (starts it, refuses
   on dirty/stashed work, fetches, lists commits not on local branches), never a bare `sbx rm`.
6. Never give a sandbox the Herdr socket, the host Docker socket or a read-write host mount.
7. Don't delete sandboxes, templates or secrets you didn't create without asking.
8. `sbx secret ls` shows a token's first 6 and last 4 characters; don't paste that output anywhere.
9. Keep `allow-passthrough off` / `set-clipboard off` in the template's tmux.conf: VM output is drawn by
   your host terminal. Root and Docker inside the VM are by design; the boundary is the VM.

## Daily flow (preferred)

- `sandboxy` is the interactive front end for humans (menus, prints the equivalent command). It needs a
  TTY and refuses to run without one: an agent on the host uses the commands below.
- Start: `sbx-task [--read <repo>]... [--work <repo>]... [--skills] [--nuget] [--host-port <port>]... [--gh]
  <repo> <branch>` in a Herdr pane. `<repo>` is a
  path, a name under `~/Projects`, or `owner/repo` (cloned with gh). Fetches origin, prepares the branch on
  the host (local, origin's, or new from origin's default), creates `<repo>-<branch>`, opens a Herdr tab
  with pi. Running it again focuses the tab. Same env as `sbx-pi-new` (`NET`, `SBX_PI_MODEL`, …).
- Finish: `sbx-done <name>` reviews every repo with new commits (main + `--work`), then asks: diff, push,
  push + PR, merge into default, remove. Flags `--push --pr --merge --rm` run it non-interactively.
  Pushes use host credentials; removal goes through `rm-sandbox.sh` and closes the tab.
- Delivered commits are recreated with your git identity (author + committer, original dates, same trees)
  and signed per the repo's git config, or with `SBX_SIGNING_KEY_CMD` (a command printing an OpenSSH
  private key, e.g. `op read …?ssh-format=openssh` with a service account; held only in a throwaway
  ssh-agent). Ids stay stable across runs (`.git/sbx-rewrite/<name>`), so later pushes fast-forward.
  Every signing step fails after `SBX_SIGN_TIMEOUT` (60 s) instead of waiting on an unseen prompt.
  Inside sandboxes nothing signs: no signing config, no agent socket.
  Signing setup with a service account: `docs/signing.md`.

## Lifecycle

| Do | Command |
|---|---|
| Create + start pi | `sbx-pi-new <name> <main-checkout> [branch]` (env: `TEMPLATE`, `SBX_CPUS`=4, `SBX_MEMORY`=8g, `SBX_PI_MODEL`, `NO_ATTACH=1`) |
| Attach (same pi, any terminal) | `sbx-pi-attach <name>`; detach with Ctrl-a d |
| Resume after stop/reboot | `sbx-pi-resume <name>` (= attach + `pi --continue`) |
| List / stop | `sbx ls` / `sbx stop <name>` |
| Shell inside | `sbx exec -it <name> bash` (counts as a session; keeps the VM up) |
| Remove | `scripts/rm-sandbox.sh <name> [--force]` |

- Naming: `<repo>-<topic>` (letters, digits, hyphens); one sandbox per branch.
- Pass the **main checkout**, never a linked worktree (sbx rejects clone mode there). Branches that are
  checked out in other worktrees are still available in the clone as `origin/<branch>`.
- Templates: `docker.io/library/pi-dotnet-sbx:<ver>` (default) or `pi-base-sbx:<ver>` for Node-only
  repos. Rebuild with `template/build.sh` (bump `TEMPLATE_VERSION`); existing sandboxes keep their image.
- The VM auto-stops ~30 s after its last `sbx run`/`sbx exec` client leaves. pi lives only while a
  Herdr pane (or another attached terminal) holds a session.

## Multiple repos

| Need | How |
|---|---|
| Research across repos | `READ_REPOS="~/Projects/a ~/Projects/b" sbx-pi-new …`: forced `:ro`, live, at the host path. Untracked files (`.env`) are readable. Never pass extra paths to `sbx create` without `:ro`: sbx mounts them read-write onto the host. |
| One agent, coordinated change | `WORK_REPOS="~/Projects/lib ~/Projects/app"`: committed history bundled into `~/work/<repo>` (no untracked files). Bring work back with `scripts/fetch-sandbox.sh <name>` (primary + every work repo → `refs/sandboxes/<name>/*`). |
| The agent needs another repo mid-task | `sbx-task --work <repo> <main repo> <branch> [name]` on the existing sandbox (`NO_ATTACH=1` to skip attaching): seeds `~/work/<repo>` while pi runs, skips repos already there, and if the sandbox has a GitHub token, waits until you add the repo to it on GitHub and re-probes the scope. Then tell the agent. Don't move the work to the host. |
| Independent agents per repo | One sandbox per repo, one Herdr pane each; drive from the host: `herdr agent prompt <pane> "…" --wait --timeout 600000`, then `herdr pane read <pane> --source recent`. Sandboxes can't reach each other. |

## Herdr

- New pane for a sandbox: in a Herdr pane run `sbx-pi-attach <name>` (or `herdr pane run <pane>
  'sbx-pi-attach <name>'`; only into a pane at a shell prompt, `herdr pane get` first, else the text
  becomes a prompt to the running pi). It registers `sbx-pi-resume <name>` as the pane's resume command and starts
  a host-side follower that mirrors Herdr's screen-detected state (idle/working/blocked).
- After `herdr server stop`/start or a reboot, the starting server re-runs the resume command in each
  pane (`[session] resume_agents_on_restore = true`); no client attach needed. A restart is quick enough
  that sandboxes don't hit the 30 s auto-stop, so pi keeps running.
- Remote: from another machine `herdr --remote <ssh-host>` (needs SSH key auth to this host); see
  `docs/remote-access.md`.
- Over SSH, `sbx create`/`sbx secret` fail (no keychain). Run them in a Herdr pane instead: panes of a
  server started in the GUI login can use the keychain, even when you're attached remotely.
- Test Herdr changes in a named session (`herdr --session test`; CLI via
  `HERDR_SOCKET_PATH=~/.config/herdr/sessions/test/herdr.sock`). `herdr server stop` on the main session
  kills every pane.

## Review and merge (clone mode)

1. The `sandbox-<name>` remote exists only while the sandbox runs. Start it: `sbx exec <name> true`
   (or have it attached).
2. `git fetch sandbox-<name>`. Branches land in `refs/remotes/sandbox-<name>/*` and are mirrored to
   `refs/sandboxes/<name>/*`, which survive stop and `sbx rm`.
3. Review: `git log -p main..sandbox-<name>/<branch>`; run tests on the host if needed.
4. Merge on the host (`git merge --no-ff sandbox-<name>/<branch>` or cherry-pick), then push to GitHub
   with your own credentials from the host. The sandbox never pushes.
5. Recover after removal: `git branch <local> refs/sandbox-archive/<name>/<stamp>/<branch>` (rm-sandbox.sh
   archives there because reusing a name force-overwrites `refs/sandboxes/<name>/*`, which has no reflog).
   Don't reuse a name with unmerged work; `sbx-pi-new` warns. Clean up later with
   `git for-each-ref --format='%(refname)' refs/sandboxes/<name>/ | xargs -n1 git update-ref -d`.

## Network policy

- Global policy stays `deny-all`; each sandbox gets rules at create time (`sbx rm` drops them).
- Tiers via `NET`: `open` (default: `policy/open.allow` = `**`), `restricted` (core, node, python,
  containers, + dotnet for pi-dotnet), `research` (restricted + `research.allow`, GET/HEAD-only docs and
  read-only GitHub incl. `POST /**/git-upload-pack`). `RESEARCH=1` = `NET=research`.
- `policy/private.deny` is applied in every tier; deny wins over `**`. It blocks host.docker.internal
  (your Mac's localhost services), LAN and private ranges. Gap: names that *resolve* to private IPs
  (`192.168.1.1.nip.io`) still pass; close it with a host firewall rule for sbx on the host.
- `--host-port <port>` (`HOST_PORTS`): skips the `localhost` deny and allows `localhost:<port>`
  (that's how sbx matches `host.docker.internal:<port>`). Refused in the open tier, where `**` would open
  every host port. Don't open ports of host MCP servers that hold credentials without asking.
- Discover what something needs (restricted tiers): run it, then `sbx policy log <name> --json`
  (`allowed`/`blocked`). Allow one host at a time, retry, record it with a reason in `policy/*.allow`.
  A method/path block on an allowed host is not shown as a new blocked host; check `sbx policy ls
  <name> --type http`. Boot noise: `ports.ubuntu.com:80`, `download.docker.com:443`.
- Live edits: `sbx policy allow|deny network --sandbox <n> <host> [--method GET,HEAD] [--path /x/**]`;
  remove with `sbx policy rm network --sandbox <n> --resource <host> --force`.

## Skills and extensions in the sandbox

- `sbx-pi-new` mounts your skillshare source (`~/.config/skillshare/skills`, override with
  `SKILLSHARE_SOURCE`, empty to disable) read-only; `pi-session` runs `skillshare sync --all` on start.
  Edits on the host are live (symlinks); new skills appear on the next start or `skillshare sync --all`.
- `--skills` adds the skills repo as a `--work` repo (`SBX_SKILLS_WORK` in the VM). Review its commits in
  `sbx-done` like code: a merged skill is loaded by every later sandbox and by host agents.
- `--nuget` (`HOST_NUGET=1`): host NuGet cache read-only via `NUGET_FALLBACK_PACKAGES`. Restore private
  packages on the host first; never give the sandbox feed credentials.
- Packages (pinned in `template/Dockerfile` `PI_PACKAGES`): claude-bridge, pi-subagents, context-mode,
  rpiv-todo, pi-tgrep (+ tgrep binary), pi-web-search (via `web-search.json` → pi's `anthropic`
  provider, reusing the Claude placeholder as `ANTHROPIC_OAUTH_TOKEN`). No MCP servers yet.
- Never run `sbx-pi-new` with an unqualified model: pi exports `PI_MODEL` to child commands, hence
  `SBX_PI_MODEL=provider/model`.

## Credentials

- Claude subscription (global, all new sandboxes): on the host run `claude setup-token`, then
  `read -rs T; printf '%s' "$T" | sbx secret set-custom --host api.anthropic.com --env
  CLAUDE_CODE_OAUTH_TOKEN --placeholder 'sk-ant-oat01-{rand}'; unset T`.
- Bindings are fixed at create time. After re-running `set-custom` (new `{rand}`), recreate sandboxes.
- Verify a sandbox: `sbx exec <name> bash -c 'echo ${CLAUDE_CODE_OAUTH_TOKEN:0:13}'` shows only the
  placeholder prefix. Plan windows: run pi with `CLAUDE_BRIDGE_DEBUG=1` and read `rate_limit_event`
  (`five_hour`/`seven_day` utilization, `isUsingOverage`) in `~/.pi/agent/claude-bridge.log`.
- ChatGPT subscription: `scripts/chatgpt-secret.sh`. First run: log in once with
  `PI_CODING_AGENT_DIR=~/.config/sbx-codex pi` → `/login` → "OpenAI (ChatGPT subscription)" (needs the
  user; never reuse their own pi login, a refresh would log it out). Second run registers a `--command`
  custom secret: api.openai.com for `openai/*` models (`gpt-6-*`, `gpt-5.6-*`; older ones are refused for
  ChatGPT accounts), or chatgpt.com for a legacy "ChatGPT Plus/Pro" login (`openai-codex/*`). 401: check
  `~/.local/libexec/sbx/openai-token` (or `codex-token`) prints a token; re-run the script after node/pi
  upgrades (absolute paths), then recreate sandboxes.

## Recovery

| Symptom | Fix |
|---|---|
| `401 OAuth access token is invalid` | Stale or missing placeholder: recreate the sandbox (after checking work). |
| `API key is invalid` / double auth | An `anthropic` service secret exists: `sbx secret rm anthropic`. |
| `sandbox-<name>` remote missing | Sandbox is stopped: `sbx exec <name> true`, then fetch. |
| Pane is a plain shell after restart | Run `sbx-pi-resume <name>`; check `herdr pane get <pane>`. |
| pi on the wrong model | `pi-session` passes `--model` from `~/.pi/agent/sandbox-model`; fix that file. |
| sbx misbehaves | `sbx diagnose`; `sbx daemon restart` (stops nothing on disk). |
| Docker volume full in VM | `sbx exec <name> docker system prune -af`; raise `sandbox.disk.dockerVolume`. |
| After host reboot | With `scripts/install-launch-agents.sh` the sbx daemon and Herdr server start at login and panes resume by themselves. Without Herdr: `sbx-pi-resume <name>`. |
| `herdr --remote` asks to restart the server | Answer No. The server isn't detached (`herdr status server --json` → `detached_server_daemon`); re-run `scripts/install-launch-agents.sh --reload` on the host (works over SSH too; it ends every pane). |
