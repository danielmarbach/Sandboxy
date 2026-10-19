#!/usr/bin/env bash
# Start the sbx daemon and the Herdr server at login, in the GUI session, so the sbx proxy and Herdr panes
# can use the login keychain even when you attach over SSH. Writes two LaunchAgents and loads them.
# Usage: install-launch-agents.sh [--reload]
#   --reload   reload agents whose plist changed; restarting the Herdr server ends every pane's processes
# Env:   SBX_LAUNCHD_PREFIX  label prefix (default net.particular.sandboxy)
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

reload=${1:-}
[ -z "$reload" ] || [ "$reload" = --reload ] || die "usage: $0 [--reload]"
[ "$(launchctl managername)" = Aqua ] || log "warning: not in the GUI session; loading may still work, but run this from a GUI terminal if it fails"
prefix=${SBX_LAUNCHD_PREFIX:-net.particular.sandboxy}
sbx_bin=$(command -v sbx) || die "sbx not on PATH"
herdr_bin=$(command -v herdr) || die "herdr not on PATH"
agents="$HOME/Library/LaunchAgents"
domain="gui/$(id -u)"
mkdir -p "$agents" "$HOME/Library/Logs"
# launchd starts jobs with a minimal PATH; sbx-pi-resume and friends live in ~/.local/bin.
launch_path="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Herdr treats its server as detached (no restart prompt on `herdr --remote`) only if it leads its own
# session, and launchd doesn't call setsid(). The fork is needed because launchd's job leads a process
# group, where setsid() fails; the parent stays for KeepAlive and forwards stop signals.
setsid_wrapper='use POSIX (); my $pid = fork // die qq(fork: $!\n); if (!$pid) { POSIX::setsid() or die qq(setsid: $!\n); exec @ARGV or die qq(exec: $!\n) } $SIG{$_} = do { my $s = $_; sub { kill $s, $pid } } for qw(TERM INT HUP); while (waitpid($pid, 0) == -1) { last unless $!{EINTR} } exit($? >> 8);'

install_agent() {  # <name> <keepalive true|false> <program> [args...]
  local name=$1 keepalive=$2; shift 2
  local label="$prefix.$name" plist="$agents/$prefix.$name.plist" tmp
  tmp=$(mktemp)
  python3 - "$tmp" "$label" "$keepalive" "$HOME/Library/Logs/sandboxy-$name.log" "$launch_path" "$@" <<'EOF'
import plistlib, sys
out, label, keepalive, logfile, path, *args = sys.argv[1:]
d = {"Label": label, "ProgramArguments": args, "RunAtLoad": True, "ProcessType": "Interactive",
     "EnvironmentVariables": {"PATH": path}, "StandardOutPath": logfile, "StandardErrorPath": logfile}
if keepalive == "true":
    d["KeepAlive"] = True
with open(out, "wb") as f:
    plistlib.dump(d, f)
EOF
  plutil -lint -s "$tmp" || die "generated plist for $label is invalid"
  # Compared by content: the same plist may have been written by another tool.
  if [ -f "$plist" ] && cmp -s <(plutil -convert xml1 -o - "$tmp") <(plutil -convert xml1 -o - "$plist"); then
    rm -f "$tmp"
    if launchctl print "$domain/$label" >/dev/null 2>&1; then log "$label unchanged and loaded"; return; fi
  else
    [ ! -f "$plist" ] || cp "$plist" "$plist.bak-$(date +%Y%m%d-%H%M%S)"
    mv "$tmp" "$plist"
    log "wrote $plist"
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
      [ -n "$reload" ] || { log "$label is loaded with the old plist; re-run with --reload to apply it"; return; }
      launchctl bootout "$domain/$label" || die "could not unload $label"
      sleep 2
    fi
  fi
  launchctl bootstrap "$domain" "$plist" || die "could not load $label"
  log "loaded $label"
}

install_agent sbxd false "$sbx_bin" daemon start
install_agent herdr true /usr/bin/perl -e "$setsid_wrapper" "$herdr_bin" server

sleep 3
detached=$("$herdr_bin" status server --json 2>/dev/null |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["capabilities"]["detached_server_daemon"])' 2>/dev/null || true)
[ "$detached" = True ] && log "herdr server runs detached; herdr --remote attaches without a restart prompt" ||
  log "warning: herdr server not detected as detached (got '${detached:-no answer}'); check ~/Library/Logs/sandboxy-herdr.log"
