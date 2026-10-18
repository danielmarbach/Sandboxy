# Network policy

The global sbx policy stays `deny-all` (`sbx policy init deny-all`). Each sandbox gets per-sandbox
rules from the files here, applied by `scripts/new-sandbox.sh` with
`sbx policy allow network --sandbox <name> <host>`. sbx v0.48 has no local policy-file import, so
these files are the source of truth and the CLI is the loader.

Format: one `host[:port]` per line; `#` starts a comment. Every host must say why it is needed and
how it was discovered (`sbx policy log <sandbox>`), not guessed.

| File | Applied when |
|---|---|
| `private.deny` | every tier; denies win over allows (host, LAN and private ranges) |
| `open.allow` | tier `open` (default): any public host |
| `core.allow` | tiers `restricted` and `research` |
| `node.allow` | tiers `restricted` and `research` (pi runtime package installs; npm projects) |
| `python.allow` | tiers `restricted` and `research` |
| `containers.allow` | tiers `restricted` and `research` (Testcontainers / docker pull from Docker Hub inside the VM) |
| `dotnet.allow` | tiers `restricted` and `research`, template `pi-dotnet-*` |
| `research.allow` | tier `research` (`NET=research` or `RESEARCH=1`): read-only docs and GitHub |
| `github-api.allow` | any tier, sandboxes created with `SBX_GH=1` (`sbx-task --gh`): `api.github.com` for `gh` with the sandbox's own token |

Ignored on purpose (blocked at boot, harmless): `ports.ubuntu.com:80` and `download.docker.com:443`
(the base image's apt sources), `api.github.com:443` in sandboxes without `SBX_GH=1` (only `gh auth status`
probing a sentinel token).

Edit flow: add the host to the right file, then either recreate the sandbox or apply it live with
`sbx policy allow network --sandbox <name> <host>`.
