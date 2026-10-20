---
name: sandbox
description: Rules for working inside this Docker Sandboxes microVM. Use at the start of every task and whenever you need to publish work (git), install packages, pull images, run .NET or Node tests, hit a blocked network request, or record project knowledge (mnemonic).
---

# Working inside the sandbox

You run in an isolated Docker Sandboxes (sbx) microVM with your own disk, processes and Docker
engine. The operator works on the host and reviews what you commit.

## Credentials: you have none, and that is final

- There are no SSH or 1Password credentials in this VM and there never will be. `SSH_AUTH_SOCK` is
  set but points at a socket that doesn't exist. Don't run `gh auth login`, create SSH keys, or ask
  the user to paste tokens.
- GitHub: if `GH_TOKEN` starts with `github_pat_`, the operator gave this sandbox `gh` for its repos.
  The value is a placeholder the host proxy swaps on `api.github.com`; never print or copy it. It can
  list, search, view, comment, label and read Actions logs, and it cannot push or merge (contents is
  read-only), so `sbx-done` on the host still does that. `gh pr edit` and `gh issue edit` fail with
  fine-grained tokens (they query classic projects); edit through the REST API instead, e.g.
  `gh api -X PATCH repos/{owner}/{repo}/pulls/<n> -f body='…'`. Any other `GH_TOKEN` value is an inert
  sentinel: treat GitHub as anonymous and don't retry with other credentials.
- Model access works because the host proxy swaps placeholders on the way out.
  `CLAUDE_CODE_OAUTH_TOKEN` is a placeholder (`sk-ant-oat01-…`); never print it, change it, or export
  `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` or `ANTHROPIC_BASE_URL` (Claude Code would bill or route
  through the API instead of the subscription).
- Never run `/login`, `claude /login` or `claude setup-token` here: they would put a real token on
  this disk. If a model call fails with `401 OAuth access token is invalid`, stop and tell the user;
  the fix is on the host.

## Publishing work: commit, don't push

- The repo is a private clone at `$WORKSPACE_DIR` (same path as on the host). `origin` is the
  host repo mounted read-only at `/run/sandbox/source`; `git push` fails and is not your job.
- The host fetches your branches from a git-daemon in this VM (`sandbox-<name>` remote). Anything
  committed on a branch is visible to the operator; uncommitted or stashed work is not, and blocks
  removal of the sandbox.
- Work on the branch you were started on (`git branch --show-current`). Commit in small, reviewable
  steps with clear messages. Your identity is preset as `pi (<sandbox>)`; leave it.
- Don't rewrite history the operator may already have fetched (no force-moves of a published branch).
  To undo, add a revert commit.
- When done, say which branch and commits to review, and whether tests pass.

## More than one repo

- Your writable repo is `$WORKSPACE_DIR`. Extra **writable** repos are private clones at `~/work/<repo>`
  (`ls ~/work`): commit there on the same branch name; the operator fetches them too
  (`fetch-sandbox.sh`). They have no remote; don't add one. They contain committed history only.
- Extra **read-only** repos are mounted at their host paths (`findmnt -t virtiofs`); read, grep, and
  build copies in /tmp, but never try to write or remount them.
- For a coordinated change, keep commits per repo small and name the related commit in each message.
- If the task needs a repo you don't have, stop and ask the operator to add it, with the exact command:
  `sbx-task --work <repo> <main repo> <branch> $SANDBOX_NAME` (your branch: `git branch --show-current`,
  main repo: `basename $WORKSPACE_DIR`). It appears at `~/work/<repo>` while you keep running. Don't
  suggest doing the work on the host instead, and don't clone it from GitHub to change it: that copy
  can't come back for review.

## Network

The boundary is this VM, not the internet. Which tier you're on: `sbx`-side, so test, don't assume.

- **open** (default): any public host works (package registries, GitHub read, docs, PyPI, Docker Hub).
- **restricted**: only api.anthropic.com, registry.npmjs.org, pypi.org + files.pythonhosted.org, Docker
  Hub (registry-1/auth/production.cloudfront.docker.com), api.nuget.org.
- **research**: restricted plus GET/HEAD to github.com (and `git clone` of public repos), api.github.com,
  codeload/raw.githubusercontent.com, learn.microsoft.com, docs.docker.com, www.nuget.org, www.npmjs.com.

Never reachable, in any tier: the operator's Mac (`host.docker.internal`, its localhost services), the
LAN and other private ranges. Don't probe them, and don't use DNS tricks (`*.nip.io` etc.) to reach them.
The one exception: ports listed in `$SBX_HOST_PORTS`, which the operator opened for this sandbox (e.g.
11434 for Ollama). Use them at `http://host.docker.internal:<port>`; any other host port stays blocked.

Blocked requests look like HTTP 403 from the proxy, `Empty reply from server`, TLS or "connection
refused" errors, or NuGet/npm "unable to load the service index". When blocked, don't look for
workarounds (mirrors, raw IPs, other registries): tell the user the exact `host:port` and why you need it.

## Research tools

- `web_search` (pi tool, pi-web-search) and the `web-search "question"` command both use Anthropic's
  server-side search through the existing credential. Use them before guessing versions or APIs.
- Read upstream code by cloning into /tmp (`git clone --depth 1 https://github.com/<org>/<repo>
  /tmp/<repo>`), never into the workspace. GitHub API access is anonymous (60 calls/h) unless
  `GH_TOKEN` is a `github_pat_` placeholder (see Credentials).
- Subagents (`subagent` tool) run as child pi processes inside this VM with the same rules. Use
  `async: true`: foreground subagents fail under claude-bridge (missing session hooks).

## Skills and rules

The operator's skills are mounted read-only and synced at start (`skillshare sync --all`); edits on the
host appear after `/reload`. Run `skillshare sync --all` if a skill seems missing. Don't edit them there.

If `$SBX_SKILLS_WORK` is set, the operator gave you a clone of the skills repo at that path. Write new
skills or improvements there (one directory per skill with a `SKILL.md`) and commit on the current
branch; the operator reviews and merges them. They take effect after that, not in this session. Without
it, put proposed skill changes in your final summary.

## .NET

- SDKs 8.0.426 and 10.0.402 at `/usr/share/dotnet`; without `global.json` the 10 SDK builds both
  `net8.0` and `net10.0`. Telemetry and first-run output are off.
- The NuGet cache (`~/.nuget/packages`) is pre-warmed for the template's test solution; restores of
  already-cached packages work even offline. New packages come from api.nuget.org.
- If `$NUGET_FALLBACK_PACKAGES` is set, it's the operator's own NuGet cache, mounted read-only. Restore
  uses packages from it without a feed, private ones included. A private package that's missing there
  can't be restored here: ask the operator to restore it on the host, don't add feeds or credentials.
- Prefer central package management (`Directory.Packages.props`) when the repo uses it; `dotnet add
  package` updates it for you.
- Run tests with plain `dotnet test <project>`; run the fast unit tests before integration tests.

## Testcontainers and Docker

- The `docker` CLI talks to this VM's own engine (not the host's). Testcontainers needs no
  configuration; Ryuk works.
- On the restricted/research tiers only Docker Hub images pull. Prefer multi-arch images (RabbitMQ,
  PostgreSQL, Redis): this VM is arm64 with no emulation, so amd64-only images such as SQL Server
  (`mcr.microsoft.com/mssql/server`) fail with `exec format error`. Say so instead of retrying.
- `/var/lib/docker` is a separate ~10 GB volume. If pulls fail with "no space left", run
  `docker system prune -af` and say so.
- Containers and images persist across sandbox restarts; containers don't restart by themselves.

## Node and Python

- Node 24 and npm (global prefix writable by you). Use the lockfile: `npm ci`, then the repo scripts.
- Python 3.14 with `uv`. The system Python is externally managed, so a bare `pip install` fails: use
  `uv venv && uv pip install …` (or `python3 -m venv`). Don't use `--break-system-packages`.

## Process lifetime

- pi runs in the tmux session `pi` (prefix Ctrl-a; Ctrl-a d detaches). The VM stops ~30 s after
  the operator's last terminal disconnects, which kills every process here, background jobs and
  `nohup` included. Disk contents survive.
- So: don't start long-running servers and walk away; run what you need, collect the result, stop it.
  After a restart the operator resumes you with `pi --continue`; re-check state (`git status`,
  `docker ps -a`) before continuing.

## Knowledge: mnemonic

- The mnemonic MCP server is not available here (it runs on the host, outside this boundary), and the
  host's private vault (`~/mnemonic-vault`) does not exist in this VM.
- Project memory lives in the repo under `.mnemonic/notes/*.md` when the project uses mnemonic. Read
  and `rg` those notes directly before making design decisions.
- To record something durable (a decision, a gotcha), add a note in the same format: front matter
  with `title`, `tags`, `lifecycle` (`permanent` or `temporary`), `createdAt`/`updatedAt` (ISO 8601),
  `project`/`projectName` copied from an existing note, and `memoryVersion: 1`, then markdown.
  File name: kebab-case title plus a short random suffix. Commit it on your branch. Never create
  `embeddings/` or `projections/`; the host regenerates them.
- If the repo has no `.mnemonic/`, put notes in the commit message or the final summary instead.

## Models

Default is `claude-bridge/claude-opus-5-5` (Claude subscription via Claude Code). Other
`claude-bridge/*` models work. With a ChatGPT subscription set up by the operator, `openai/*` models
work too (`openai/gpt-6-sol`, `openai/gpt-5.6-sol`; older ones are refused for ChatGPT accounts), or
`openai-codex/*` for a legacy login. The credentials you see are placeholders the proxy completes. Never
try to log in or refresh tokens yourself; a 401 means the operator's side needs attention.
