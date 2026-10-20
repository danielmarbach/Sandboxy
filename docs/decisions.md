# Decisions

Short records of the choices behind this setup and what was rejected.

## pi runs inside the VM

**Decision:** the whole agent runs in the microVM ("shape A"), with its own extensions and packages.

**Rejected:** pi on the host with its built-in tools redirected into the VM through `sbx exec`
("shape B", like pi's Gondolin example: seven tool overrides on pi's pluggable operations). Porting it was
estimated at 13–15 hours (5–6 for bash only), with risks in per-call latency, binary I/O and remote
cancellation. Worse, many host extensions would still run on the host and bypass the boundary: a grep
replacement that indexes host files, subagents (host child processes), the Claude Code bridge, web
fetchers, MCP servers with their credentials, and code-execution tools.

## Our own sbx kit, not the `shell` agent

**Decision:** `kits/pi-sandbox`, a `kind: sandbox` kit with the template image, `pi-session` as
entrypoint, and no credentials.

**Why:** the built-in `shell` agent exports placeholder variables for many services. `ANTHROPIC_API_KEY`
hijacks Claude Code under the bridge, and `OPENAI_API_KEY` made pi pick an OpenAI model. Owning the kit
also leaves room for per-service credentials later.

## Clone mode

**Decision:** `sbx create --clone`: a private clone in the VM, fetched by the host.

**Rejected:** direct mode, which mounts the host working tree read-write into the VM. Edits would land
on the host immediately, untracked secrets included.

## One pi per VM, Herdr on the host

**Decision:** a tmux session in the VM holds the single pi; Herdr on the host has one pane per sandbox.

**Why:** local sbx can't attach to a running process, so without tmux a second terminal starts a second
pi on the same session files. Herdr inside each VM would mean one Herdr per VM and no view across
sandboxes, and the VM must never get the host Herdr's socket.

## Network: protect the host, not the internet

**Decision:** open egress by default, with the host, LAN and private ranges denied
(`policy/private.deny`). Allowlist tiers (`restricted`, `research`) stay available.

**Why:** a strict allowlist broke normal agent work (package installs, research, docs) for little gain,
because the real asset is the host. Known gap: [DNS rebinding](security.md#dns-rebinding).

## Delivery from the host

**Decision:** the agent commits unsigned as `pi (<name>)` and can't push. `sbx-done` on the host
recreates the commits with your identity, signs them and pushes with your credentials.

**Rejected:** a per-sandbox GitHub token *with push rights*. Commits would be unsigned, and the agent
would hold a push credential. A token without contents:write is a different thing; see
[gh in the sandbox](#gh-in-the-sandbox-through-a-per-sandbox-fine-grained-token).

**Signing:** a signing-only key read by a 1Password service account, so no approval prompt has to be
clicked on the host ([signing](signing.md)).

## Extra repos as bundles or read-only mounts

**Decision:** `--work` repos travel as git bundles over `sbx exec` stdin; `--read` repos are mounted
read-only.

**Why:** sbx clone mode only covers the primary repo, and any other mount without `:ro` is read-write
on the host. `sbx cp` leaves files the agent can't delete, so the scripts stream bundles.

`--work` repos can also be added to a running sandbox (`sbx-task --work` on an existing one). A task that
grows to more repos would otherwise move to the host, outside the boundary, or start over in a new sandbox
without its conversation. It needs no new mechanism: the bundle path is the same, and `fetch-sandbox.sh`
and `sbx-done` list `~/work` when they run. A fine-grained token's repository selection can be edited on
GitHub and keeps its value, so the stored secret and the revocation on removal still work; the scope
probe runs again afterwards. Verified 2026-10-20: a public org repo added to a running sandbox of a
private one, the token edited on GitHub, and the VM's placeholder then reached it through the proxy.

## Host resources: read-only and opt-in

Other setups map the working folder, the NuGet cache, dotnet tooling and the agent's config directory
into the container read-write, and allow the host's loopback. Here each of those is narrower:

- **NuGet cache:** `--nuget` mounts it read-only as a fallback package folder. Restores reuse your
  packages, private ones included, without a feed; new packages go to the VM's own cache. Host dotnet
  tools aren't shared: they're macOS binaries, and a mismatched SDK makes agents try to "fix" the
  sandbox's install.
- **Host services:** `--host-port` per port, restricted tiers only ([security](security.md#host-ports)).
- **Skills write-back:** through a clone of the skills repo and review, not a writable mount. A skill
  is loaded by every later sandbox and by your host agent, so it gets the same review as code.
- **Working folder and `~/.pi/agent`:** never writable. A writable `.git` lets the agent install hooks or
  config (`core.fsmonitor`, `core.sshCommand`) that run on the host; a writable `~/.pi/agent` exposes
  every stored login and lets the agent change extensions your host pi loads.

## Model access through pi-claude-bridge

**Decision:** pi uses Claude through pi-claude-bridge (the canonical package, pinned), which runs Claude
Code with a subscription OAuth token. The token stays on the host; the VM sees a placeholder. Check that
this use fits your Claude plan's terms.

## ChatGPT subscription through a refreshed custom secret

**Decision:** pi's ChatGPT-backed models use the same placeholder-and-proxy pattern as Claude.
`scripts/chatgpt-secret.sh` registers a custom secret whose value comes from a helper on the host
(`--command`, cached with `--refresh 15m`). The helper runs `pi auth print-bearer-token` against a pi
login used only by sandboxes, so pi itself refreshes the token. pi has two such logins, and the script
registers whichever it finds:

- **"OpenAI (ChatGPT subscription)", provider `openai`** (current): pi sends the token like an API key to
  `api.openai.com`. The placeholder is plain (`sbx-openai-…` in `SBX_OPENAI_TOKEN`), and `pi-session`
  passes it to pi as `OPENAI_API_KEY`. Verified with `openai/gpt-6-sol` and `openai/gpt-5.6-sol`; a wrong
  token gets a 401. Older models such as `gpt-5.5` are refused for ChatGPT accounts.
- **"OpenAI (ChatGPT Plus/Pro)", provider `openai-codex`** (legacy in pi): `openai-codex/*` models on
  `chatgpt.com`. Inside the VM, `pi-session` turns the placeholder into pi's Codex login with an expiry far
  in the future, so pi never tries to refresh it.

**Details that shaped the legacy path:**
- pi reads the ChatGPT account id from the access token's JWT payload on every request, so the placeholder
  is a JWT with the real account id (an identifier, not a secret) and a random "signature" from sbx's
  `{rand}`. pi decodes it with `atob`, which rejects base64url's `-` and `_`; the script pads the payload
  until its base64 contains neither.
- The sandbox login is separate from your own pi or Codex login (both paths), because a refresh rotates the refresh
  token and would log the other one out.
- The proxy swaps the placeholder in pi's WebSocket upgrade as well as in plain HTTPS requests.

**Rejected:**
- An sbx kit with an OAuth credential (`sbx secret set openai --oauth`): sbx v0.48 only materializes OAuth
  credential files and swaps OAuth tokens for kits the daemon can reload by name (built-ins, OCI). A
  local kit gets an empty credential file. Publishing the kit to a private OCI registry might work, but
  would need a registry and a second credential mechanism next to the Claude one.
- A pasted access token: it expires after about ten days and needs manual rotation.

## The official `pi` kit from sbx-kits-contrib, evaluated and not adopted

**Decision:** keep `kits/pi-sandbox` and the `claude setup-token` custom secret. Re-evaluated on
2026-10-18 against `docker/sbx-kits-contrib/pi` (image `docker.io/sbx/pi-image:latest`, sbx v0.48.0).

**Why it doesn't apply here:** the official kit runs pi's own `anthropic` provider straight against
`api.anthropic.com`. We talk to Claude through pi-claude-bridge, which runs Claude Code in the VM, and
the official kit does nothing for that path. Worse for us, it declares the `anthropic` credential, so
`ANTHROPIC_API_KEY=proxy-managed` is injected unconditionally, which is exactly what hijacks Claude
Code under the bridge (see [sbx behaviour](sbx-behaviour.md#credentials)). Its own README documents the
resulting opaque 401 when no credential is bound.

**What it offers, and why each piece is out of reach or already covered:**
- Its `claude setup-token` path is our setup step 3 with a different variable name, which `pi-session`
  already maps. Equivalent, no gain.
- Its `oauth:` block (host OAuth login from a `claude` sandbox, proxy-side refresh, no long-lived token)
  needs the engine to materialize the credential file, which only happens for built-in and OCI-loaded
  kits; local kits get an empty file. The v0.47 and v0.48 release notes don't lift that. Using it would
  mean publishing our kit to a registry, and for the bridge the file would have to be Claude Code's,
  not pi's. Whether the proxy's refresh flow matches how Claude Code refreshes is unverified.
- The image is a subset of ours: rolling `latest` pi with nightly rebuilds, Node 22 from the template,
  `pi` as entrypoint with no tmux, no Claude Code, .NET, tgrep, skillshare or warm NuGet cache.

**The open question underneath:** bridge versus pi's native provider. Native would make the official
auth path fully applicable and fix the bridge limitations listed in
[sbx behaviour](sbx-behaviour.md#pi-and-pi-claude-bridge). `pi-session` already maps the placeholder
to `ANTHROPIC_OAUTH_TOKEN`, so `anthropic/*` models work today if selected. The blocker is whether a
subscription token may be used from a client other than Claude Code; Anthropic's plan documentation
says limits are shared across Claude and Claude Code and says nothing about third-party clients.
Verify before switching. If native is acceptable: publish the kit as OCI, add the `oauth:` block, drop
the setup-token step.

**Taken from the evaluation anyway:** the auto-stop can be switched off per sandbox. The
`com.docker.sandbox/long-running@1` capability behind that needs a v3 kit, but `sbx run -d --name <name>`
gives any existing sandbox the same detached mode. Both verified 2026-10-18 on a throwaway sandbox; it
replaces the keepalive LaunchAgent. See [sbx behaviour](sbx-behaviour.md#lifecycle) and
[operations](operations.md#running-on-an-always-on-host).

## gh in the sandbox through a per-sandbox fine-grained token

**Decision:** `sbx-task --gh` gives the agent `gh` through a fine-grained personal access token created
for that sandbox: resource owner of the main repo, the main and `--work` repos selected, pull requests
and issues write, contents, metadata and actions read, expiry `SBX_GH_DAYS` (default 7). Stored with
`sbx secret set-custom --sandbox <name>` on `api.github.com`, so the VM holds only a placeholder, the
proxy swaps it for that host only, and `sbx rm` deletes the grant with the sandbox.

**Why a token without contents:write:** it keeps the delivery model. The agent can search, comment, edit
PR descriptions, request reviews, label and read CI logs, and still cannot push or merge; `sbx-done`
does that as you. PR edits and comments appear under your account. Verified 2026-10-18 on a private
org repo: a pull-requests-only token lists PRs (200), the same call unauthenticated is 404, and a
contents read with that token is 403.

**Why fine-grained PAT, not a GitHub App:** an App's installation token would be minted per sandbox by a
host helper, expire in an hour and show as a bot, but installing it on an org needs an owner (or an
admin, where the org allows it). A fine-grained token needs no one else; GitHub's org default of
owner approval per token did not apply to the private org repo tested. Revisit the App if approval
ever becomes required.

**Limits:** one resource owner per token, so repos under a second owner are not covered (warned). The
read-only `--read` mounts get nothing; their files are mounted anyway. gh's GraphQL calls are POSTs to one
path, so network policy can't separate reads from writes; the token's permissions are the boundary
(`policy/github-api.allow`). Repository selection can't be pre-filled on GitHub's token page, so creating
a sandbox with `--gh` has one browser step, and with write permissions pre-filled the page defaults to
"All repositories". `new-sandbox.sh` therefore probes the token before storing it, and `sbx-task --work`
again when a repo joins: it asks to open a pull request with an empty body, which creates nothing and
answers 422 where the token reaches and 403 where it doesn't. Each task repo must answer 422, and a
public repo of the same owner outside the task must answer 403. Reads can't do this: a public repo
answers a PR list for any token, so a public task repo missing from the selection passed the first
version of the probe (found 2026-10-20). Without a repo outside the task the scope
stays unverified, with a warning. `gh pr edit` and `gh issue edit` fail with fine-grained tokens
because gh queries classic project cards, for which no fine-grained permission exists; the REST
`PATCH` works and the sandbox skill says so.

**Revoked with the sandbox:** sbx never hands a stored secret back, so `new-sandbox.sh` also keeps the
token in the login keychain (service `sbx-gh-token`, account = sandbox name; the same keychain sbx's own
store uses, fed through `security -i` so it never hits a command line). `rm-sandbox.sh` reads it after
`sbx rm`, posts it to GitHub's credential-revocation endpoint and deletes the item. That endpoint is the
only API that revokes a fine-grained token; it is unauthenticated, answers 202, and emails you about
each revocation. GitHub then lists the token as "expired"; the row stays until you delete it by hand,
since no API deletes a user's own token. A bare `sbx rm` skips this and the token lives until expiry,
which stays the backstop. Verified 2026-10-18: after `rm-sandbox.sh` the keychain item, the sandbox and
the scoped secret were gone and the token showed as expired.

**Verified end to end 2026-10-18** on a private test repo: placeholder in the VM, `gh api user`, `pr
list`, `pr comment` and a REST body edit succeed through the proxy; `pr merge` and creating a ref are
403; sbx accepts the sandbox-scoped secret before the sandbox exists.
