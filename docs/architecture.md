# Architecture

## Goal

Let a coding agent run "normally" (its extensions, skills, subagents, web research, Docker) while it can
only damage its own VM. The boundary is the microVM, not the user inside it: the agent is root in its VM
by design.

## Pieces

```
host (macOS, GUI login)
├─ Herdr server ── one pane per sandbox ── `sbx exec -it <name> pi-session`
│                                           └─ follower: republishes the pane's agent state
├─ sbx daemon ── per-sandbox network policy, credential proxy, git daemon port
├─ your repos (main checkouts) ◀── git fetch sandbox-<name>
└─ sbx-task / sbx-done / rm-sandbox  (you, or an agent on the host using skills/operator)

microVM <name>   (template pi-base or pi-dotnet, kit pi-sandbox)
├─ tmux session "pi" ── pi (+ pi-claude-bridge → Claude Code)
├─ clone of the primary repo at its host path   (private; host fetches from its git daemon)
├─ ~/work/<repo> clones of --work repos    (seeded and returned as git bundles over sbx exec)
├─ read-only mounts: --read repos, the skills source
└─ its own Docker engine (Testcontainers)
```

## One pi per sandbox

Local sbx can't attach to a running process, so a second terminal would start a second pi on the same
session files. The image's `pi-session` keeps exactly one pi in a tmux session: the first client starts
it, later clients attach. tmux uses `Ctrl-a` because Herdr owns `Ctrl-b`.

A VM stops about 30 seconds after its last `sbx exec`/`sbx run` client leaves, unless it was switched
to detached mode ([operations](operations.md#running-on-an-always-on-host)). The Herdr pane is that
client, so by default pi lives as long as its pane. Disk contents survive stops and reboots; `pi --continue`
resumes the conversation.

## Getting work out

The primary repo uses sbx **clone mode**: the VM gets a private clone of the host checkout (read-only
source mount), and sbx publishes a git daemon on a host port as remote `sandbox-<name>`. The host fetches;
fetched branches are mirrored to `refs/sandboxes/<name>/*`, which survive stop and removal.

Nothing in the VM can push: no push-capable GitHub token, no SSH agent, no credential helper. `sbx-done`
brings the work to GitHub from the host: it recreates the agent's commits with your identity, signs them
if configured ([signing](signing.md)), and pushes or merges with your own credentials.

## More than one repo

Clone mode covers only the primary repo, and an extra path passed to `sbx create` without `:ro` is
mounted read-write onto the host. So there are three shapes, and a task can grow into the second:

| Need | How |
|---|---|
| Research across repos | `--read <repo>` (`READ_REPOS`): a live read-only mount at the host path. Untracked files such as `.env` are readable, so choose these repos with care. |
| One agent, coordinated change | `--work <repo>` (`WORK_REPOS`): the host bundles the committed history and streams it into `~/work/<repo>`; `sbx-done` and `fetch-sandbox.sh` stream the branches back. No host mount, no untracked files. |
| The task grows to more repos | Run `sbx-task --work <repo> <main repo> <branch> [name]` again for the existing sandbox: it seeds `~/work/<repo>` the same way while pi keeps running, and asks you to add the repo to the sandbox's GitHub token if it has one. `--read` can't be added later; sbx fixes mounts at creation. |
| Independent agents per repo | One sandbox and Herdr pane per repo. Sandboxes can't reach each other; coordinate from the host, e.g. `herdr agent prompt <pane> "…" --wait`. |

## Credentials

The Claude subscription token lives in the sbx secret store on the host. The VM gets the placeholder
`sk-ant-oat01-…` in `CLAUDE_CODE_OAUTH_TOKEN`; the sbx proxy replaces it with the real token on requests
to `api.anthropic.com`. pi talks to Claude through pi-claude-bridge, which runs Claude Code inside the
VM. pi-web-search reuses the same placeholder through pi's `anthropic` provider.

A ChatGPT subscription works the same way: pi's `openai/*` models get a placeholder in `OPENAI_API_KEY`,
swapped on `api.openai.com` (the legacy `openai-codex/*` models: `SBX_CODEX_TOKEN` on `chatgpt.com`). Its
real value comes from a helper on the host that prints a fresh token from a pi login reserved for
sandboxes ([decisions](decisions.md#chatgpt-subscription-through-a-refreshed-custom-secret)).

With `sbx-task --gh` the sandbox also gets `gh`: a fine-grained GitHub token you create for that task,
scoped to the main and `--work` repos with pull requests and issues write and contents, metadata and
actions read. It can edit PR descriptions, comment, label, search and read CI logs, and cannot push or
merge because contents stays read. The VM holds a `github_pat_…` placeholder in `SBX_GH_TOKEN`, which
`pi-session` exports as `GH_TOKEN`; the proxy swaps it on `api.github.com` only. The secret is scoped to
the sandbox, so `sbx rm` deletes it, and `rm-sandbox.sh` then revokes the token at GitHub from a copy
kept in the host keychain. Its expiry (`SBX_GH_DAYS`, default 7) is the backstop
([decisions](decisions.md#gh-in-the-sandbox-through-a-per-sandbox-fine-grained-token)).

The sandboxes run the repo's own kit `kits/pi-sandbox` instead of sbx's built-in `shell` agent. The
`shell` agent exports placeholder variables for many services (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`,
`GH_TOKEN`, …), which hijack Claude Code and confuse pi's model choice. Our kit declares no
credentials.

## Network

The global sbx policy is deny-all. Each sandbox gets rules at creation, from files in `policy/`:

| Tier (`NET=`) | Allows |
|---|---|
| `open` (default) | Any public host (`**`) |
| `restricted` | Only package registries and API hosts the template needs, each discovered from the policy log |
| `research` | `restricted` plus read-only documentation and GitHub (GET/HEAD, `git-upload-pack`) |

`policy/private.deny` applies to every tier and wins over `**`: loopback, RFC 1918, link-local, CGNAT,
IPv6 private ranges, `host.docker.internal`. The aim is to protect the host and the LAN, not to police
the internet. One gap remains: [DNS rebinding](security.md#dns-rebinding).

## Skills

- `template/skills/sandbox` is baked into the image and tells the agent how its world works: no
  credentials, commit don't push, which network tier it's on, how processes end.
- `skills/operator` is for an agent on the host that creates, reviews, merges and removes sandboxes.
- Your own skills can be mounted read-only from a skillshare source (`SKILLSHARE_SOURCE`); `pi-session` syncs them on start, and edits on the host are live.
- To let the agent write skills, `sbx-task --skills` also gives it a clone of the skills repo (a `--work`
  repo, path in `SBX_SKILLS_WORK`). New or changed skills come back as commits you review with
  `sbx-done`; the read-only mount every sandbox loads only changes after you merge.
