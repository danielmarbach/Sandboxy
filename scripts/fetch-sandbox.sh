#!/usr/bin/env bash
# Bring a sandbox's work to the host: the primary repo via the sandbox-<name> git remote, every
# ~/work/<repo> clone via a git bundle streamed through `sbx exec`. Branches land in
# refs/sandboxes/<name>/* of each host repo. Starts the sandbox if needed (its remote only exists then).
# Usage: fetch-sandbox.sh <name>
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

name=${1:?usage: fetch-sandbox.sh <name>}
require_sbx
sandbox_exists "$name" || die "no sandbox named $name"

primary=$(sbx ls --json | python3 -c '
import json, sys
print(next(s for s in json.load(sys.stdin) if s["name"] == sys.argv[1])["workspaces"][0])' "$name")

report() {  # <host repo>
  git -C "$1" for-each-ref --format='%(refname:short)' "refs/sandboxes/$name/" | while read -r ref; do
    printf '  %-55s %s commit(s) not on any local branch\n' "$ref" "$(git -C "$1" rev-list --count "$ref" --not --branches)"
  done
}

sbx exec "$name" true
log "primary: $primary"
git -C "$primary" fetch -q "sandbox-$name"
report "$primary"

for base in $(sbx exec "$name" bash -c 'ls "$HOME/work" 2>/dev/null' || true); do
  host=$(sbx exec "$name" git -C "/home/agent/work/$base" config sbx.hostPath) || continue
  bundle=$(mktemp -t "sbx-$name-$base").bundle
  sbx exec "$name" git -C "/home/agent/work/$base" bundle create -q - --branches > "$bundle"
  log "work repo ~/work/$base -> $host"
  git -C "$host" fetch -q "$bundle" "+refs/heads/*:refs/sandboxes/$name/*"
  rm -f "$bundle"
  report "$host"
done
