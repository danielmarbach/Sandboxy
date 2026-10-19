# Operations

## A task from start to finish

1. In a Herdr pane on the host: `sbx-task <repo> <branch>`. It fetches origin and prepares the branch on
   the host:
   - an existing local branch is reused (fast-forwarded if it's behind origin);
   - a branch that only exists on origin is tracked;
   - otherwise a new branch is created from origin's default branch.

   Then it creates the sandbox `<repo>-<branch>` and opens a Herdr tab with pi in it.
2. Work with pi in that tab. You can leave at any time; pi keeps working while the tab exists.
3. `sbx-done <name>` shows every repo with new commits (the primary and each `--work` repo), then offers:
   diff, push, push + PR, merge into the default branch, remove. Delivered commits are recreated with
   your identity and signed if configured ([signing](signing.md)). The original commits stay available
   under `refs/sandboxes/<name>/*`.

Running `sbx-task` again with the same repo and branch focuses the existing tab. `--read` and `--work`
only apply when the sandbox is created.

## What survives what

| Event | pi process | Conversation and disk |
|---|---|---|
| Herdr client detaches (laptop lid, network drop, `ctrl+b q`) | Keeps running | Kept |
| `Ctrl-a d` in the sandbox pane (detaches the VM's tmux) | Stops ~30 s later if that was the last client | Kept |
| Herdr server restart | Keeps running: at start the server re-runs each pane's `sbx-pi-resume` within seconds, before the VM's 30 s auto-stop | Kept |
| Host reboot | Stops | Kept; Herdr resumes each pane with `sbx-pi-resume` |
| Host sleep | Suspended | Kept |
| `rm-sandbox.sh` | Gone | Commits archived on the host; the VM's disk is gone |

A sandbox switched to detached mode (`sbx run -d --name <name>`, see [below](#running-on-an-always-on-host))
keeps running in the `Ctrl-a d` row too, and through a slow Herdr restart: the VM no longer stops when its last client
leaves, so pi stays in its tmux session. A host reboot still stops it.

After a resume, pi continues the last conversation (`pi --continue`). Work in progress inside the turn
that was running, and any processes the agent had started, are lost.

## After a reboot

1. Log in to the GUI session: the keychain, and with it the sbx credential proxy, needs it.
2. The sbx daemon and the Herdr server start from their LaunchAgents (`scripts/install-launch-agents.sh`);
   without them, the sbx daemon starts on first CLI use and you start Herdr yourself.
3. As the Herdr server starts, each pane re-runs `sbx-pi-resume <name>`, staggered by
   `startup_per_agent_delay_ms` (`herdr/config.fragment.toml`). No client needs to be attached.
4. `sbx exec` boots each VM (10–30 s); `pi-session` re-syncs skills and runs `pi --continue`.

Without Herdr, `sbx-pi-resume <name>` in any terminal does the same. Containers inside the VM don't
restart by themselves.

## Running on an always-on host

- **Login:** the sbx daemon and the keychain need a logged-in GUI session. That means automatic login,
  which is a trade-off with FileVault. Decide it consciously.
- **LaunchAgents:** `scripts/install-launch-agents.sh` starts the sbx daemon and the Herdr server in the
  GUI session at login. Sandboxes created from that Herdr's panes work even when you're attached remotely
  ([remote access](remote-access.md#the-keychain-condition)).
- **Keep it awake:** disable automatic sleep (display sleep doesn't matter).
- **Firewall:** close the [DNS-rebinding gap](security.md#dns-rebinding).
- **Keep VMs alive across Herdr restarts:** `sbx run -d --name <name>` switches an existing sandbox
  (running or stopped) to detached mode permanently; `sbx ls` shows `running (detached)`. It no longer
  auto-stops when its last client leaves, `sbx stop` still stops it, and `sbx exec` on the stopped
  sandbox starts it detached again. Verified on sbx v0.48.0 ([sbx behaviour](sbx-behaviour.md#lifecycle)).
  Without it, every Herdr restart means a resume and one turn without prompt cache. Detached VMs hold
  their memory until stopped, so count them in [sizing](#sizing).

## Sizing

Measurements from an Apple Silicon Mac (details in [sbx behaviour](sbx-behaviour.md#templates-disk-and-memory)):

- The scripts cap each VM at 4 vCPUs and 8 GB; real use is typically 1–3 GB. Raise `SBX_MEMORY` (e.g.
  `12g`) for heavy .NET builds.
- On 128 GB of RAM, 10–15 concurrent sandboxes are comfortable.
- Raise `sandbox.disk.dockerVolume` (default 10g) to 30–50g if agents pull big images; the volume never
  shrinks.
- Budget about 5 GB of disk per template version and prune old ones with `sbx template rm --force`.

## Updating the template

1. Edit `template/`, bump `TEMPLATE_VERSION` in `scripts/lib.sh` and `template/build.sh`.
2. Run `template/build.sh all`.
3. New sandboxes use the new version; existing ones keep their image until recreated.

pi packages and binaries are pinned in the Dockerfile (`PI_PACKAGES`, `ADD --checksum`).

## Network tiers and allowlists

- The default tier is `open`. For a stricter sandbox, use `NET=restricted` or `NET=research`.
- To find what a tool needs in a restricted tier:
  1. Run it.
  2. Read `sbx policy log <name> --json`.
  3. Allow one host at a time with `sbx policy allow network --sandbox <name> <host>`.
  4. Record the host with its reason in `policy/*.allow`.

See [policy/README.md](../policy/README.md).

## Troubleshooting

The operator skill (`skills/operator/SKILL.md`) has a recovery table: stale credentials, a missing
`sandbox-<name>` remote, a pane that came back as a plain shell, a full Docker volume, and more.
