#!/usr/bin/env bash
# Remove a sandbox only after its work is safe on the host.
# Starts the sandbox (its git remote only exists while it runs), fetches every branch into the host repo,
# and refuses if the clone has uncommitted/untracked changes or stashes, unless --force.
# Usage: rm-sandbox.sh <name> [--force]
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

name=${1:?usage: rm-sandbox.sh <name> [--force]}
force=${2:-}
require_sbx
sandbox_exists "$name" || die "no sandbox named $name"

repo=$(sbx ls --json | python3 -c '
import json, sys
s = next(s for s in json.load(sys.stdin) if s["name"] == sys.argv[1])
print(s["workspaces"][0])' "$name")

dirty=$(sbx exec "$name" bash -c '
  for d in "$WORKSPACE_DIR" "$HOME"/work/*/; do
    [ -d "$d/.git" ] || continue
    out=$(cd "$d" && git status --porcelain; cd "$d" && git stash list)
    [ -n "$out" ] && printf "%s:\n%s\n" "$d" "$out"
  done; true')
if [ -n "$dirty" ] && [ "$force" != "--force" ]; then
  echo "$dirty" >&2
  die "$name has uncommitted changes or stashes; commit them in the sandbox or pass --force"
fi

"$here/fetch-sandbox.sh" "$name"

# sbx mirrors with a forced refspec keyed by name, so a new sandbox with the same name would overwrite
# refs/sandboxes/<name>/* (no reflog). Archive them under a timestamp first.
stamp=$(date +%Y%m%d-%H%M%S)
hosts=("$repo")
for base in $(sbx exec "$name" bash -c 'ls "$HOME/work" 2>/dev/null' || true); do
  hosts+=("$(sbx exec "$name" git -C "/home/agent/work/$base" config sbx.hostPath)")
done
for h in "${hosts[@]}"; do
  git -C "$h" for-each-ref --format='%(refname) %(objectname)' "refs/sandboxes/$name/" | while read -r ref sha; do
    git -C "$h" update-ref "refs/sandbox-archive/$name/$stamp/${ref#refs/sandboxes/$name/}" "$sha"
  done
  log "archived refs/sandboxes/$name/* in $h to refs/sandbox-archive/$name/$stamp/"
done

sbx rm -f "$name"
log "removed $name; recover a branch with: git -C $repo branch <local> refs/sandbox-archive/$name/$stamp/<branch>"

# The token the sandbox had (new-sandbox.sh, SBX_GH=1) dies with it. Kept in the keychain on failure so a
# second run can retry; GitHub emails you about each revocation.
tok=$(gh_token_read "$name")
if [ -n "$tok" ]; then
  if gh_token_revoke "$tok"; then
    gh_token_forget "$name"
    log "revoked the GitHub token of $name (expect an email from GitHub)"
  else
    log "warning: could not revoke the GitHub token of $name; it stays in the keychain ($GH_TOKEN_KEYCHAIN_SERVICE/$name), run this again or revoke it on GitHub"
  fi
fi
unset tok
