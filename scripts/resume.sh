#!/usr/bin/env bash
# Start the sandbox if needed and resume its most recent pi conversation (pi --continue).
# If pi is still running in the sandbox this just attaches to it. Herdr runs this after a
# server restart or host reboot (via the sbx-pi-resume symlink on PATH).
# Usage: resume.sh <name>
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

[ $# -eq 1 ] || die "usage: $0 <name>"
name=$1
require_sbx
assert_no_agent_forwarding
sandbox_exists "$name" || die "no sandbox named $name (disk is gone; recreate with new-sandbox.sh)"

exec "$here/attach.sh" "$name" --continue
