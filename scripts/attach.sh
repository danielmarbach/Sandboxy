#!/usr/bin/env bash
# Attach this terminal to the sandbox's pi session, starting pi if it isn't running.
# Starts a stopped sandbox. Detach with Ctrl-a d (in-VM tmux); pi keeps running while any
# client is attached and for ~30 s after the last one leaves (sbx auto-stop).
# Usage: attach.sh <name> [pi args...]
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

[ $# -ge 1 ] || die "usage: $0 <name> [pi args...]"
name=$1; shift
require_sbx
sandbox_exists "$name" || die "no sandbox named $name"

if [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
  # $$ survives the exec below, so the follower lives exactly as long as this pane's sbx client.
  nohup "$here/herdr-report.sh" "$name" --follow $$ >/dev/null 2>&1 &
fi

# Herdr can't see pi inside the VM; this hint makes it read the pane with pi's screen manifest.
export HERDR_AGENT=pi
exec sbx exec -it "$name" pi-session "$@"
