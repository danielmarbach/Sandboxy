# sbx behaviour notes

Observed with Docker Sandboxes `sbx` v0.48.0 on macOS (Apple Silicon), October 2026, together with pi
1.3.0, pi-claude-bridge 0.9.3 and Herdr 0.9.5. Where this differs from the docs, the observation wins;
re-check after upgrading.

## Clone mode and git

- There's no "branch mode" and no `--branch` flag. Clone mode is `sbx create --clone`. The clone follows
  whatever ref the host checkout has at create time; the scripts switch to the task branch inside.
- The clone lives at the repo's **host path** inside the VM; its `origin` is a read-only mount of the
  host repo. Host branches appear there as `origin/<branch>`, so a branch prepared on the host can be
  checked out in the VM.
- Clone mode is rejected from a linked worktree ("--clone is not supported when run from a Git
  worktree"). From the main checkout it works while worktrees exist; their branches appear as
  `origin/<branch>`. Only committed state travels.
- The host remote `sandbox-<name>` exists **only while the sandbox runs**. Stopping removes the remote
  and `refs/remotes/sandbox-<name>/*`; every start publishes the git daemon on a new port and re-adds
  the remote. `sbx exec <name> true` starts a stopped sandbox, which is enough to fetch.
- sbx adds the refspec `+refs/heads/*:refs/sandboxes/<name>/*`. Those refs survive stop and `sbx rm`,
  but are **force-overwritten when a sandbox name is reused** (no reflog). `rm-sandbox.sh` archives them
  to `refs/sandbox-archive/<name>/<timestamp>/` first.
- An extra workspace path passed to `sbx create` is mounted **read-write onto the host** unless it ends
  in `:ro`. Only the primary workspace gets clone mode.
- Files copied in with `sbx cp` are owned by the host uid (501), so the agent can't delete them from
  sticky directories like `/tmp`. Stream through `sbx exec -i` instead.

## Lifecycle

- A sandbox **auto-stops about 30 seconds after its last `sbx run`/`sbx exec` client disconnects**,
  killing every process inside (background jobs and `nohup` included). "Sandboxes persist" holds for
  disk, not processes. A control sandbox created with our kit and left alone after one `sbx exec` was
  stopped within a minute (v0.48.0).
- There's no global setting, but **detached mode** turns it off per sandbox: `sbx run -d --name <name>`
  works on an existing sandbox, running or stopped, and is permanent (recreate to undo). `sbx ls` shows
  `running (detached)`. Verified over several minutes with no client: it stays up, survives an
  `sbx exec` session ending, `sbx stop` still stops it, and `sbx exec` on the stopped sandbox starts it
  detached again.
- The `com.docker.sandbox/long-running@1` kit capability (v0.47) gives the same detached mode from the
  kit, but only **v3 kits** can declare it: a v2 `spec.yaml` with `capabilities:` fails validation
  (`field capabilities not found in type spec.specFileV2`). Building a v3 source kit from a directory
  needs a buildx builder that can export OCI: Docker Desktop's default `docker` driver fails with
  `OCI exporter is not supported for the docker driver`; a `docker buildx create --driver
  docker-container --use` builder works (26 s for a two-line Dockerfile) and the result appears in
  `sbx template ls` as `sbx-kit-src:<kit>-<hash>`. A container-driver builder can't see host Docker
  images, so the kit's `FROM` must be pullable, which rules out our locally built templates.
- Local sbx can't attach to a running process (`sbx attach` is cloud-only); hence tmux in the VM.
- `sbx inspect <name>` doesn't exist. Use `sbx ls --json`, `sbx policy ls <name>`,
  `sbx template inspect`.
- `sbx rm` also drops the sandbox's network rules.
- A sandbox records the kit path it was created from, but starting it again doesn't need that path.

## Credentials

- `sbx secret set-custom` reads the value from stdin when `--value` is omitted (not in `--help`). It
  also accepts `--command` or `--ref op://…` to fetch the value at use time.
- Bindings are wired at **create time**. Re-running `set-custom` mints a new placeholder; the proxy
  updates live, but existing sandboxes keep the old placeholder and fail with
  `401 OAuth access token is invalid` until recreated.
- A credential's host isn't implicitly allowed by the network policy; `api.anthropic.com` needs its own
  allow rule in restricted tiers.
- The built-in `shell` agent exports placeholders for many services (`ANTHROPIC_API_KEY=proxy-managed`,
  `OPENAI_API_KEY`, `GH_TOKEN=gho_sbxproxymanaged…`). `ANTHROPIC_API_KEY` hijacks Claude Code under
  pi-claude-bridge. A custom kit without credentials avoids them (`GH_TOKEN` remains; `pi-session`
  unsets it).
- `gh auth status` with the `GH_TOKEN` placeholder says the token is invalid but **exits 0** (gh 2.46).
- A stored `anthropic` service secret adds an `x-api-key` header next to the OAuth Bearer token, and
  Anthropic rejects the request. A stored `github` service secret injects your token on github.com for
  every sandbox.
- `sbx secret ls` prints the first 6 and last 4 characters of stored values.
- `set-custom --command <helper>` stores the command, not a value. The daemon runs it with a bare
  environment from a fresh temporary directory, so use absolute paths, and keep the helper outside
  anything a sandbox can mount. It runs once at registration to verify. Without `--refresh <duration>`
  it resolves on demand; with it, the value is cached for that long.
- Placeholders may contain dots, so a JWT-shaped placeholder (`<header>.<payload>.{rand}`) works.
- The proxy swaps placeholders in WebSocket upgrade requests too (`101` with the placeholder, `401` with
  a wrong token on `chatgpt.com`).
- SSH agent forwarding is **on by default**. With it off, `SSH_AUTH_SOCK` is still exported in the VM,
  pointing at a socket that doesn't exist.

## Kits

- Only one kit may own a service: a mixin declaring `openai` next to the `shell` agent fails ("defined
  in both").
- Mixins may not declare OAuth credentials ("only allowed on agent kits").
- Local kits (directory or `.zip`) don't get OAuth credential files or token swapping: the daemon logs
  "could not load agent artifact … spec.yml: file does not exist" and leaves the credential file empty.
  This works only for kits the daemon can reload by name (built-ins, OCI). A custom secret with
  `--command` avoids kits altogether ([decisions](decisions.md#chatgpt-subscription-through-a-refreshed-custom-secret)).
- `-t <template>` overrides a kit's image, and kits work with `--clone`.

## Network policy

- No local policy file import (`sbx policy profile` is for organization governance). Per-sandbox rules
  are applied with `sbx policy allow|deny network --sandbox <name> …`, which the scripts read from
  `policy/`.
- `sbx policy log <name> --json` has `allowed` and `blocked` arrays: the way to discover what a tool
  needs. A method or path block on an allowed host doesn't show up as a newly blocked host; check
  `sbx policy ls <name> --type http`.
- HTTP method and path rules work (GET 200, POST 403 on the same host).
- A request to `host.docker.internal:<port>` is matched as `localhost:<port>`; the `host.docker.internal`
  rule doesn't decide it.
- A deny beats a more specific allow: `deny localhost` + `allow localhost:11434` blocks 11434. Rules may
  name a port (`localhost:11434`) or all ports (`localhost:*`), but not a range (`localhost:1-1000` is
  rejected).
- `**` matches single-label names like `localhost` too. Patterns need literal content: `*.*` and `*.**`
  are rejected, so "every name with a dot" can't be expressed.
- CIDR and host denies win over `allow **` for literal IPs and aliases, but **not for hostnames that
  resolve to private IPs** ([DNS rebinding](security.md#dns-rebinding)). Loopback through such names is
  refused.
- Boot noise blocked under deny-all, harmless: `ports.ubuntu.com:80`, `download.docker.com:443`.
- Discovered hosts: Docker Hub needs `registry-1.docker.io`, `auth.docker.io`,
  `production.cloudfront.docker.com`; NuGet only `api.nuget.org`; PyPI `pypi.org` and
  `files.pythonhosted.org`; mcr `mcr.microsoft.com` plus a regional `<region>.data.mcr.microsoft.com`.
- Each VM has its own network; one sandbox reaching another goes through the host proxy and is denied.

## Keychain and headless use

- Over a plain SSH session, `sbx ls`, `sbx exec`, `sbx run` and full model turns work, but
  `sbx secret ls` ("cannot prompt the user for password") and `sbx create` ("docker login service
  unavailable") fail: the CLI can't read the login keychain from that session.
- Commands run in a Herdr pane **do** work when the Herdr server was started from the GUI login, even
  when the command comes in over SSH. The pane inherits the server's keychain access.
- Credential substitution keeps working over SSH as long as the sbx daemon was started in the GUI
  session.
- A non-login SSH shell has no `/opt/homebrew/bin` on `PATH`.

## Templates, disk and memory

- `sbx template rm` needs `--force` when run non-interactively.
- Templates dominate disk: about 2.3–4.5 GB per version (blob plus unpacked filesystem). Prune old
  versions.
- Per sandbox, sparse: clone volume 6–23 MB, writable root 6–72 MB, Docker volume from a few MB to GBs
  depending on images. The Docker volume (`sandbox.disk.dockerVolume`, default 10g) **doesn't shrink**
  after `docker image rm`.
- The VM process uses about 280 MiB with an idle pi and around 2 GiB after a Testcontainers run. The sbx
  daemon uses about 190 MiB, each attached `sbx exec` client about 105 MiB. The default VM memory cap is
  half the host's RAM; the scripts set 4 vCPUs and 8 GB.
- The VM can't run amd64 images on Apple Silicon (`exec format error`).

## pi and pi-claude-bridge

- pi ignores `settings.json`'s default model for extension providers and falls back to the first catalog
  model; pass `--model provider/model` explicitly. Unqualified model ids become ambiguous once pi's own
  `anthropic` provider is authenticated.
- pi **exports `PI_MODEL`** to child commands; don't read a variable with that name in scripts started
  from pi.
- The pi TUI checks pi.dev for updates; `PI_SKIP_VERSION_CHECK=1` and `PI_TELEMETRY=0` silence it.
- pi wants `extended-keys-format csi-u` in tmux.
- pi-claude-bridge passes its environment to Claude Code unchanged, so an exported `ANTHROPIC_API_KEY`,
  `ANTHROPIC_AUTH_TOKEN` or `ANTHROPIC_BASE_URL` hijacks it. It uses the Agent SDK's bundled `claude`
  binary, not the one on `PATH`.
- The canonical bridge has no `claude-bridge:usage` event (only a fork does). Plan usage shows up in its
  `rate_limit_event` with `CLAUDE_BRIDGE_DEBUG=1`, in `~/.pi/agent/claude-bridge.log`.
- After a restart the bridge rebuilds the Claude Code session from pi's history: correct context, but
  the first turn misses the prompt cache.
- Foreground subagents fail under claude-bridge (missing session hooks); async subagents work.
- `AskClaude` only registers when pi uses a provider other than the bridge.
- `claude -p --allowedTools WebSearch` searches the web with only `api.anthropic.com` allowed (the search
  runs server-side); the template's `web-search` command uses that.

## Herdr

- No config for pane commands: panes are created and driven through the CLI.
- A resume command is registered with `herdr pane report-agent … -- <argv>`; `argv[0]` must be a bare
  command on the host's `PATH` (hence the `~/.local/bin` symlinks, and scripts resolving their real
  location with `readlink -f`).
- A *reported* agent state overrides Herdr's screen detection. `HERDR_AGENT=pi` makes the screen
  detection apply pi's rules to a pane running `sbx`, and `scripts/herdr-report.sh` republishes Herdr's
  own verdict while the pane's `sbx` client lives.
- `herdr server stop` kills every pane. Test changes in a named session (`herdr --session test`).
- Herdr reports a server as `detached_server_daemon` only if it leads its own session
  (`getsid(0) == getpid()`). A server started directly by launchd doesn't, and `herdr --remote` then asks
  to restart it on every attach (default No). `HERDR_MACOS_SERVER_CONTEXT=user` doesn't change that; it's
  a one-shot request Herdr sets on its own server starts to move into the per-user bootstrap context.
- `herdr tab create` returns the new root pane id; panes carry `HERDR_ENV`, `HERDR_PANE_ID`,
  `HERDR_TAB_ID`, `HERDR_WORKSPACE_ID` and `HERDR_SOCKET_PATH`.

## git

- `git commit-tree` ignores `commit.gpgsign`; pass `-S` to sign.
- `git rev-list … --not --remotes` also excludes the `sandbox-<name>` remote's refs; use
  `--remotes=origin` when "not yet upstream" is meant.
