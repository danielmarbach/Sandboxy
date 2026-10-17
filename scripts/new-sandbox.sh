#!/usr/bin/env bash
# Create a clone-mode sandbox for a repo, apply the network allowlist, and start pi in it.
# Usage: new-sandbox.sh <name> <repo-path> [branch]
# Env:   TEMPLATE      template ref        (default docker.io/library/pi-dotnet-sbx:$TEMPLATE_VERSION)
#        SBX_CPUS      vCPUs per sandbox   (default 4)
#        SBX_MEMORY    memory per sandbox  (default 8g)
#        SBX_PI_MODEL      e.g. claude-bridge/claude-opus-5-5 or openai-codex/gpt-5.5 (default: template's)
#        CODEX=1       use kits/pi-sandbox-codex (generate with scripts/codex-kit.sh) for openai-codex/* models
#        NET           network tier: open (default, any public host) | restricted | research
#        SKILLSHARE_SOURCE  host skills source mounted read-only (default ~/.config/skillshare/skills if present)
#        READ_REPOS    space-separated host paths mounted read-only at the same path (live, untracked files visible)
#        WORK_REPOS    space-separated host repos seeded as private clones at ~/work/<repo> (committed history only);
#                      get the agent's branches back with fetch-sandbox.sh
#        NO_ATTACH=1   create and configure only; don't start pi in this terminal
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

[ $# -ge 2 ] || die "usage: $0 <name> <repo-path> [branch]"
name=$1
repo=$(cd "$2" && pwd)
branch=${3:-}
template=${TEMPLATE:-docker.io/library/pi-dotnet-sbx:$TEMPLATE_VERSION}
# Our own sandbox kit instead of the built-in `shell` agent: it declares no service credentials, so the
# VM gets no ANTHROPIC_API_KEY/OPENAI_API_KEY sentinels, and only agent kits may carry OAuth (Codex).
kit="$PROTO_ROOT/kits/pi-sandbox"
if [ -n "${CODEX:-}" ]; then
  kit="$PROTO_ROOT/kits/pi-sandbox-codex"
  [ -f "$kit/spec.yaml" ] || die "missing $kit; run scripts/codex-kit.sh after: sbx secret set openai --oauth"
fi

require_sbx
assert_no_agent_forwarding
sandbox_exists "$name" && die "sandbox $name already exists (use attach.sh or resume.sh)"

git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$repo is not a git repository"
# sbx rejects clone mode from a linked worktree: its .git pointer can't be resolved read-only.
if [ "$(git -C "$repo" rev-parse --path-format=absolute --git-dir)" != "$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)" ]; then
  die "$repo is a linked git worktree; pass the main checkout and a branch name instead"
fi
repo=$(git -C "$repo" rev-parse --show-toplevel)
# A reused name overwrites refs/sandboxes/<name>/* on the next fetch; warn about unmerged work there.
unmerged=$(git -C "$repo" for-each-ref --format='%(refname)' "refs/sandboxes/$name/" | while read -r ref; do
  if [ "$(git -C "$repo" rev-list --count "$ref" --not --branches)" -gt 0 ]; then echo "$ref"; fi; done)
if [ -n "$unmerged" ]; then
  log "warning: earlier sandbox '$name' left unmerged commits (archived copies: refs/sandbox-archive/$name/): $unmerged"
fi

# A stored `github` service secret would be injected on github.com for every sandbox (GH_TOKEN sentinel);
# a stored `anthropic` one adds x-api-key next to the OAuth Bearer and Anthropic rejects the request.
for svc in github anthropic; do
  if sbx secret ls --service "$svc" -q 2>/dev/null | grep -qx "$svc"; then
    die "a '$svc' service secret is stored in sbx; remove it (sbx secret rm $svc) before creating sandboxes"
  fi
done

if ! sbx secret ls 2>/dev/null | grep -q 'CLAUDE_CODE_OAUTH_TOKEN'; then
  log "warning: no custom secret for CLAUDE_CODE_OAUTH_TOKEN; claude-bridge models will fail (see skills/operator)"
fi

skills_src=${SKILLSHARE_SOURCE-$HOME/.config/skillshare/skills}
mounts=() envs=()
if [ -n "$skills_src" ] && [ -d "$skills_src" ]; then
  mounts+=("$skills_src:ro")
  envs+=(-e "SKILLSHARE_SOURCE=$skills_src")
fi
# Extra workspaces are bind-mounted read-WRITE onto the host unless :ro (only the primary gets clone mode).
for r in ${READ_REPOS:-}; do
  r=$(cd "$r" && pwd) || die "READ_REPOS: no such directory $r"
  mounts+=("$r:ro")
done
work_repos=()
for r in ${WORK_REPOS:-}; do
  r=$(git -C "$r" rev-parse --show-toplevel 2>/dev/null) || die "WORK_REPOS: $r is not a git repository"
  work_repos+=("$r")
done

log "creating $name from $template with kit ${kit##*/} (clone of $repo)"
sbx create --clone --name "$name" --skills off --pull never \
  --cpus "${SBX_CPUS:-4}" --memory "${SBX_MEMORY:-8g}" ${envs[@]+"${envs[@]}"} \
  -t "$template" "$kit" "$repo" ${mounts[@]+"${mounts[@]}"}

apply_deny "$name"
# shellcheck disable=SC2046
apply_policy "$name" $(policy_files_for_template "$template")

sbx exec "$name" bash -c '
  set -e
  cd "$WORKSPACE_DIR"
  git config user.name "pi ($SANDBOX_NAME)"
  git config user.email "$SANDBOX_NAME@sandbox.invalid"
  if [ -n "$1" ]; then git switch "$1" 2>/dev/null || git switch -c "$1"; fi
  echo "clone at $WORKSPACE_DIR on branch $(git branch --show-current)"
' _ "$branch"

for r in ${work_repos[@]+"${work_repos[@]}"}; do
  base=$(basename "$r")
  bundle=$(mktemp -t "sbx-$name-$base").bundle
  git -C "$r" bundle create -q "$bundle" HEAD --branches --tags
  # Streamed over stdin: `sbx cp` would leave a file owned by the host uid that the agent can't delete.
  sbx exec -i "$name" bash -c 'mkdir -p "$HOME/.cache" && cat > "$HOME/.cache/seed-$1.bundle"' _ "$base" < "$bundle"
  rm -f "$bundle"
  sbx exec "$name" bash -c '
    set -e
    dest="$HOME/work/$1"
    [ ! -e "$dest" ] || { echo "~/work/$1 already exists (two WORK_REPOS with the same name?)" >&2; exit 1; }
    mkdir -p "$HOME/work"
    git clone -q "$HOME/.cache/seed-$1.bundle" "$dest" && rm "$HOME/.cache/seed-$1.bundle"
    cd "$dest"
    # Switch while the bundle is still origin, so a branch that exists on the host is picked up.
    if [ -n "$3" ]; then
      git switch -q --no-guess "$3" 2>/dev/null ||
        { git show-ref -q --verify "refs/remotes/origin/$3" && git switch -q --no-track -c "$3" "origin/$3"; } ||
        git switch -q -c "$3"
    fi
    git remote remove origin
    git config sbx.hostPath "$2"
    git config user.name "pi ($SANDBOX_NAME)"
    git config user.email "$SANDBOX_NAME@sandbox.invalid"
    echo "work repo ~/work/$1 (from $2) on branch $(git branch --show-current)"
  ' _ "$base" "$r" "$branch"
done

if [ -n "${SBX_PI_MODEL:-}" ]; then
  # Unqualified ids are ambiguous once pi's own anthropic provider is authenticated too.
  case "$SBX_PI_MODEL" in */*) ;; *) die "SBX_PI_MODEL must be provider/model, got '$SBX_PI_MODEL'" ;; esac
  # Read by pi-session on every start, including resume.
  sbx exec "$name" bash -c 'printf "%s\n" "$1" > ~/.pi/agent/sandbox-model' _ "$SBX_PI_MODEL"
fi

log "ready: sbx policy ls $name | git -C $repo fetch sandbox-$name"
[ -n "${NO_ATTACH:-}" ] && exit 0
exec "$here/attach.sh" "$name"
