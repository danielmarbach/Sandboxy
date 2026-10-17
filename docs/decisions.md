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

**Rejected:** a per-sandbox, single-repo GitHub token. Commits would be unsigned, and the agent would hold
a push credential. A read-only token for watching CI runs from the sandbox is still open.

**Signing:** a signing-only key read by a 1Password service account, so no approval prompt has to be
clicked on the host ([signing](signing.md)).

## Extra repos as bundles or read-only mounts

**Decision:** `--work` repos travel as git bundles over `sbx exec` stdin; `--read` repos are mounted
read-only.

**Why:** sbx clone mode only covers the primary repo, and any other mount without `:ro` is read-write
on the host. `sbx cp` leaves files the agent can't delete, so the scripts stream bundles.

## Model access through pi-claude-bridge

**Decision:** pi uses Claude through pi-claude-bridge (the canonical package, pinned), which runs Claude
Code with a subscription OAuth token. The token stays on the host; the VM sees a placeholder. Check that
this use fits your Claude plan's terms.

## Codex subscription through a refreshed custom secret

**Decision:** pi's `openai-codex/*` models use the same placeholder-and-proxy pattern as Claude.
`scripts/codex-secret.sh` registers a custom secret for `chatgpt.com` whose value comes from a helper on
the host (`--command`, cached with `--refresh 15m`). The helper runs
`pi auth print-bearer-token --provider openai-codex` against a pi login used only by sandboxes, so pi
itself refreshes the token. Inside the VM, `pi-session` turns the placeholder into pi's Codex login with
an expiry far in the future, so pi never tries to refresh it.

**Details that shaped it:**
- pi reads the ChatGPT account id from the access token's JWT payload on every request, so the placeholder
  is a JWT with the real account id (an identifier, not a secret) and a random "signature" from sbx's
  `{rand}`. pi decodes it with `atob`, which rejects base64url's `-` and `_`; the script pads the payload
  until its base64 contains neither.
- The sandbox login is separate from your own pi or Codex login, because a refresh rotates the refresh
  token and would log the other one out.
- The proxy swaps the placeholder in pi's WebSocket upgrade as well as in plain HTTPS requests.

**Rejected:**
- An sbx kit with an OAuth credential (`sbx secret set openai --oauth`): sbx v0.48 only materializes OAuth
  credential files and swaps OAuth tokens for kits the daemon can reload by name (built-ins, OCI). A
  local kit gets an empty credential file. Publishing the kit to a private OCI registry might work, but
  would need a registry and a second credential mechanism next to the Claude one.
- A pasted access token: it expires after about ten days and needs manual rotation.
