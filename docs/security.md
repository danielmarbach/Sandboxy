# Security

The agent is root inside its VM: it has passwordless `sudo` and the VM's Docker socket. That's by
design; the boundary is the microVM. What matters is whether anything reaches the host. These findings
come from an audit run by an agent inside a sandbox, each re-tested for a path to the host (sbx v0.48.0).

## In-VM findings and what they reach

| Finding | Verdict | Evidence |
|---|---|---|
| Docker socket and `docker` group = root | VM-local | The socket belongs to the VM's own engine. `docker run --privileged -v /:/host` sees the VM's root filesystem; the host user directory there holds only empty mount-point directories. Needed for Testcontainers. |
| `sudo` without password | By design (sbx base image) | Root can't write through host mounts or bypass egress (below). Removing sudo adds little while the docker group is root-equivalent anyway. |
| `/var/lib/docker` on a writable block device | VM-local | It's the sandbox's own Docker volume, not host Docker state. |
| Writable workspace device | VM-local | It's the private clone volume. A file written there doesn't appear in the host repo. |
| Read-only mounts | Hold against root | Root can remount the guest side `rw`, but writes still fail with `Read-only file system`, and a fresh virtiofs mount is refused. Read-only is enforced by the host. |
| Proxy bypass | Not possible | Direct connections with no proxy settings (`env -i`, `--noproxy '*'`) to the LAN router or a host port are intercepted and logged "Denied by local rule". |
| Credentials in the environment | Placeholders only | Searching the whole VM filesystem as root for the token prefix finds only the placeholder. |

Host environment variables are not forwarded into the VM (`FOO=bar sbx exec …` → absent in the VM).

## Host-facing channels that remain

- **The git daemon the host fetches from.** `git fetch` runs no hooks from the remote; keep host git
  patched.
- **Terminal output.** The host terminal renders whatever the VM prints. The template's tmux config sets
  `allow-passthrough off` and `set-clipboard off`, so the VM can't send raw escape sequences to the host
  terminal (for example OSC 52 clipboard writes or paste-jacking). Keep both off.
- **Read-only mounts:** `--read` repos and the skills source. Untracked files in them (`.env`) are
  readable by the agent.
- **Egress through the sbx proxy**, per network tier, with the gap below.
- **Host ports you open** with `--host-port` ([below](#host-ports)).
- **The host NuGet cache** with `--nuget`, read-only. The agent can read every package in it, private
  ones included, and in the open tier could send them anywhere. It can't change them: a writable shared
  cache would let it plant package build targets that run in your host builds.
- **Herdr's resume command**, which is fixed (`sbx-pi-resume <name>`) and written by the host. The VM
  never gets the Herdr socket: it controls every pane on the host.

## DNS rebinding

The private-range denies in `policy/private.deny` win over `**` for literal IPs and the
`host.docker.internal` aliases. They don't apply to hostnames that *resolve* to private IPs:
`192.168.1.1.nip.io` reached the LAN router through the open tier. Loopback through such names is
refused.

Close it on the host with a per-process firewall rule (Little Snitch, LuLu, …) that denies the sbx daemon
and proxy connections to RFC 1918, link-local, CGNAT and any VPN or overlay ranges you use. Add those
ranges to `policy/private.deny` as well.

## Host ports

`--host-port <port>` (`HOST_PORTS`) lets the agent reach `host.docker.internal:<port>`, e.g. Ollama on
11434. sbx sees such a request as `localhost:<port>`, and a deny always beats a more specific allow, so
the scripts skip the `localhost` deny and allow each listed port. In the open tier `**` would then match
every port on the host, including sbx's git daemons for other sandboxes and any MCP server bound to
localhost, so the option is refused there; use `NET=restricted` or `NET=research`.

Think about what a port exposes. Ollama answers model requests. A host MCP server acts with its own
credentials, so an agent that can reach it has those powers.

## Rules the scripts enforce

- SSH agent forwarding stays off (`sbx settings set ssh.agentForwardingEnabled false`); the launch
  scripts check it. With it off, `SSH_AUTH_SOCK` is still set in the VM but points at nothing.
- No `sbx secret set github`: it would inject your GitHub token on github.com for every sandbox. No
  `sbx secret set anthropic`: it adds an API key header next to the OAuth token and Anthropic rejects the
  request. `sbx-pi-new` refuses to run if either exists.
- A GitHub token only with `SBX_GH=1`, and then one fine-grained token per sandbox, scoped to that
  sandbox in sbx, limited to the task's repos, never with contents:write. The agent can act on PRs and
  issues of those repos as you (prompt injection included); it cannot push, merge or reach other repos.
- Extra repos are mounted read-only (`--read`) or copied as bundles (`--work`), never mounted
  read-write.
- Sandboxes are removed only after their work is fetched (`rm-sandbox.sh` refuses on uncommitted work and
  archives the refs).

## On the host

- `sbx secret ls` prints the first 6 and last 4 characters of stored tokens; don't paste its output.
- The Codex helper (`~/.local/libexec/sbx/codex-token`) and its login (`~/.config/sbx-codex`) live
  outside the repo and every mount. Anything that can edit the helper runs code as you whenever sbx
  resolves the secret, so keep both private to your user.
- An agent on the host using `skills/operator` runs unsandboxed with your credentials, and so does
  anything that signs commits without a click ([signing](signing.md)). Keep host-side agents to operator
  work.
- If your login shell fetches a secret at startup (for example with `op read`), every new Herdr pane
  does it too: it raises a password-manager prompt and keeps the secret in the pane's environment. It
  doesn't reach the VM, but on an always-on host load it lazily or skip it when `HERDR_ENV=1`.
