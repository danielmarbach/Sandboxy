# Remote access

Run the sandboxes on an always-on Mac (the host) and work with them from another machine. Herdr's server,
every pane and every `sbx` client live on the host; the other machine only draws the UI. Detaching or
losing the connection leaves everything running.

## Setup

1. **Network:** put both machines on a private network or VPN (an overlay such as ZeroTier or Tailscale,
   or your LAN). Add its range to `policy/private.deny` if it isn't already inside 10/8, 172.16/12,
   192.168/16 or 100.64/10, and to the host firewall rule from [security](security.md#dns-rebinding).
2. **SSH on the host:** enable Remote Login (System Settings → General → Sharing) with key-only auth
   (`PasswordAuthentication no`). Authorize your client key in `~/.ssh/authorized_keys`, ideally limited
   to that network: `from="<subnet>/24" ssh-ed25519 …`.
3. **SSH on the client,** `~/.ssh/config`:

   ```
   Host sandbox-host
     HostName <host's address on the private network>
     User <you>
     ServerAliveInterval 30
     ForwardAgent no
   ```

   Keep your SSH agent (e.g. a password manager's) on the client. Forwarding it wouldn't help anyway:
   pane processes are children of the Herdr server, not of your SSH connection.
4. **Attach:** `herdr --remote sandbox-host` (default session) or `… --session <name>`. Herdr bridges over
   plain OpenSSH and finds `herdr` in Homebrew's path even though a non-login SSH shell lacks
   `/opt/homebrew/bin`. `ctrl+b q` detaches.
5. **Without a TUI:** `herdr machine add sandbox-host --label host`, then
   `herdr --machine host agent list` or `… pane list`.

## The keychain condition

A plain SSH shell can't read the host's login keychain, so `sbx create` and `sbx secret` fail there
("cannot prompt the user for password"). Commands typed into a **Herdr pane** work, because the pane is
a child of the Herdr server, and a server started from the GUI login inherits its keychain access. So
`sbx-task` works from a remote Herdr session, with two conditions:

- **The Herdr server must already run in the GUI session** (automatic login plus a LaunchAgent, or
  started from a GUI terminal). If `herdr --remote` finds no server, it starts one under SSH, and its
  panes can't create sandboxes.
- **The sbx daemon must also start in the GUI session,** so the credential proxy can read secrets.

`scripts/install-launch-agents.sh` sets up both as LaunchAgents in your GUI session. Run it once from a
terminal on the host; re-running it changes nothing unless the generated plists differ, and `--reload`
applies a changed one (restarting the Herdr server ends every pane's processes; Herdr restores the
layout).

The Herdr agent doesn't run `herdr server` directly. Herdr counts a server as detached only if it leads
its own session (`setsid()`), which Herdr does when it starts a server itself and launchd doesn't. A
server under launchd without that reports `detached_server_daemon: false` in `herdr status server
--json`, and every `herdr --remote` then asks to restart it. Answering yes ends every pane and starts
a replacement over SSH, whose panes can't use the keychain. So the agent starts the server through a
small `perl` wrapper that forks and calls `setsid()`; the parent stays behind for launchd's `KeepAlive`
and forwards stop signals.

Verified with a loopback SSH connection: `sbx secret ls` straight over SSH failed; the same command sent
over SSH into a pane of a GUI-started Herdr session succeeded, and `sbx-pi-new` from that pane created a
working sandbox.

## Day to day

- `herdr --remote sandbox-host` shows every sandbox pane as you left it, with each agent's state (idle,
  working, blocked).
- Leave with `ctrl+b q`, not `Ctrl-a d`. `Ctrl-a d` detaches the VM's tmux, ends that pane's `sbx`
  client, and the VM stops 30 seconds later if no other client is attached.
- Repos live on the host, so `git pull`, `push` and `gh` run there with the host's credentials. `gh auth
  login` over HTTPS keeps its token in the keychain, which panes can read for the reason above (the
  keychain access is verified, `gh` itself isn't).
