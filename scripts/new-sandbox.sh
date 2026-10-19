#!/usr/bin/env bash
# Create a clone-mode sandbox for a repo, apply the network allowlist, and start pi in it.
# Usage: new-sandbox.sh <name> <repo-path> [branch]
# Env:   TEMPLATE      template ref        (default docker.io/library/pi-dotnet-sbx:$TEMPLATE_VERSION)
#        SBX_CPUS      vCPUs per sandbox   (default 4)
#        SBX_MEMORY    memory per sandbox  (default 8g)
#        SBX_PI_MODEL      e.g. claude-bridge/claude-opus-5-5 or openai/gpt-6-sol (default: template's;
#                      openai/* and openai-codex/* need scripts/chatgpt-secret.sh)
#        NET           network tier: open (default, any public host) | restricted | research
#        SKILLSHARE_SOURCE  host skills source mounted read-only (default ~/.config/skillshare/skills if present)
#        READ_REPOS    space-separated host paths mounted read-only at the same path (live, untracked files visible)
#        WORK_REPOS    space-separated host repos seeded as private clones at ~/work/<repo> (committed history only);
#                      get the agent's branches back with fetch-sandbox.sh
#        NO_ATTACH=1   create and configure only; don't start pi in this terminal
#        HOST_NUGET=1  mount the host NuGet cache (NUGET_PACKAGES or ~/.nuget/packages) read-only as a fallback
#                      package folder: packages restored on the host, private ones included, need no feed
#        HOST_PORTS    space-separated host loopback ports the VM may reach at host.docker.internal:<port>
#                      (e.g. 11434 for Ollama); restricted and research tiers only
#        SBX_GH=1      give the agent `gh` for PRs and issues: opens GitHub's token page pre-filled for the
#                      main and WORK repos (pull requests + issues write, contents/metadata/actions read),
#                      asks for the token, and stores it as a proxy-only secret scoped to this sandbox
#        SBX_GH_DAYS   that token's expiry in days (default 7)
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

[ $# -ge 2 ] || die "usage: $0 <name> <repo-path> [branch]"
name=$1
repo=$(cd "$2" && pwd)
branch=${3:-}
template=${TEMPLATE:-docker.io/library/pi-dotnet-sbx:$TEMPLATE_VERSION}
# Our own sandbox kit instead of the built-in `shell` agent: it declares no service credentials, so the
# VM gets no ANTHROPIC_API_KEY/OPENAI_API_KEY sentinels.
kit="$PROTO_ROOT/kits/pi-sandbox"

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
# A writable shared cache would let the agent plant package build targets that run in host builds.
if [ -n "${HOST_NUGET:-}" ]; then
  nuget_dir=${NUGET_PACKAGES:-$HOME/.nuget/packages}
  [ -d "$nuget_dir" ] || die "HOST_NUGET=1 but there is no NuGet cache at $nuget_dir"
  mounts+=("$nuget_dir:ro")
  envs+=(-e "NUGET_FALLBACK_PACKAGES=$nuget_dir")
fi
# sbx sees host.docker.internal:<port> as localhost:<port>, and a deny beats a more specific allow. So the
# localhost deny goes and each port is allowed; with `**` (open tier) that would open every host port.
host_ports=()
for p in ${HOST_PORTS:-}; do
  [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || die "HOST_PORTS: not a port: $p"
  host_ports+=("$p")
done
if [ ${#host_ports[@]} -gt 0 ]; then
  [ "$(net_tier)" != open ] ||
    die "HOST_PORTS needs NET=restricted or NET=research: in the open tier every host port would be reachable"
  envs+=(-e "SBX_HOST_PORTS=${host_ports[*]}")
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
  # The skills repo as a work repo: tell the agent where to write skills so they come back for review.
  if [ -n "$skills_src" ] && [ -d "$skills_src" ] &&
     [ "$(git -C "$skills_src" rev-parse --show-toplevel 2>/dev/null)" = "$r" ]; then
    rel=${skills_src#"$r"}
    envs+=(-e "SBX_SKILLS_WORK=/home/agent/work/$(basename "$r")$rel")
  fi
done

# One fine-grained token per sandbox, scoped to it in sbx, so `sbx rm` (rm-sandbox.sh) deletes the grant.
# It never carries contents:write: the agent still can't push or merge; sbx-done does that as you.
gh_token=
if [ -n "${SBX_GH:-}" ]; then
  slugs=() owners=()
  for r in "$repo" ${work_repos[@]+"${work_repos[@]}"}; do
    s=$(github_slug "$r") || true
    [ -n "$s" ] || { log "warning: $r has no github.com origin; not covered by the token"; continue; }
    slugs+=("$s"); owners+=("${s%%/*}")
  done
  [ ${#slugs[@]} -gt 0 ] || die "SBX_GH=1 but no repo has a github.com origin"
  owner=${owners[0]}
  for o in "${owners[@]}"; do
    [ "$o" = "$owner" ] || log "warning: a fine-grained token has one resource owner; $owner is used, repos under $o are not covered"
  done
  # Repository selection can't be pre-filled; everything else can.
  url=$(python3 -c '
import sys, urllib.parse
name, owner, days, desc = sys.argv[1:5]
q = {"name": ("sbx " + name)[:40], "description": desc, "target_name": owner, "expires_in": days,
     "pull_requests": "write", "issues": "write", "contents": "read", "metadata": "read", "actions": "read"}
print("https://github.com/settings/personal-access-tokens/new?" + urllib.parse.urlencode(q))' \
    "$name" "$owner" "${SBX_GH_DAYS:-7}" "Sandboxy $name: ${slugs[*]}")
  log "GitHub token for this sandbox: select ${slugs[*]} under 'Only select repositories', generate, paste below"
  log "$url"
  command -v open >/dev/null && open "$url"
  [ -t 0 ] || [ -r /dev/tty ] || die "SBX_GH=1 needs a terminal to paste the token into"
  read -rs -p "token: " gh_token </dev/tty; echo >&2
  case "$gh_token" in github_pat_*) ;; *) die "that is not a fine-grained token (expected github_pat_...)" ;; esac

  # GitHub's page defaults to "All repositories" once write permissions are pre-filled, and that token could
  # act on every repo you can reach. /user/repos lists the account's repos, not the token's, so the test
  # is a read of a private repo outside the task: 404 for a scoped token, 200 for an unscoped one. Public
  # repos can't serve as the control; they read anonymously.
  verdict=$(GH_PROBE_TOKEN=$gh_token python3 -I - "${slugs[@]}" <<'EOF'
import json, os, sys, urllib.error, urllib.request
tok, slugs = os.environ["GH_PROBE_TOKEN"], [s.lower() for s in sys.argv[1:]]
def get(path):
    req = urllib.request.Request("https://api.github.com" + path,
        headers={"Authorization": "Bearer " + tok, "Accept": "application/vnd.github+json"})
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, None
for s in slugs:
    code, _ = get(f"/repos/{s}/pulls?per_page=1")
    if code != 200:
        print(f"MISSING {s} {code}"); sys.exit(0)
controls = []
for page in range(1, 11):
    code, batch = get(f"/user/repos?per_page=100&affiliation=owner,collaborator,organization_member&page={page}")
    if code != 200:
        print(f"ERR {code}"); sys.exit(0)
    controls += [r["full_name"] for r in batch if r["private"] and r["full_name"].lower() not in slugs]
    if len(batch) < 100 or controls:
        break
# Same owner first: a user-owned token can't reach org repos anyway.
controls.sort(key=lambda n: n.split("/")[0].lower() != slugs[0].split("/")[0])
if not controls:
    print("UNKNOWN"); sys.exit(0)
code, _ = get(f"/repos/{controls[0]}/pulls?per_page=1")
print(("ALL " if code == 200 else "SCOPED ") + controls[0])
EOF
)
  case "$verdict" in
    MISSING*) set -- $verdict; die "the token can't reach $2 (HTTP $3); revoke it and create one that selects it" ;;
    ERR*) die "GitHub rejected the token ($verdict)" ;;
    ALL*) die "the token reaches repos beyond this task (${verdict#ALL }): it was created for all repositories; revoke it and create one with 'Only select repositories'" ;;
    UNKNOWN) log "warning: no private repo outside the task to probe with, so the token's repository scope is unverified" ;;
    SCOPED*) log "token reaches ${slugs[*]} and not ${verdict#SCOPED }" ;;
    *) die "unexpected probe result: $verdict" ;;
  esac
fi

# Stored before create, scoped to the (not yet existing) sandbox name, so the placeholder is in the VM's
# environment from the first start and `sbx rm` deletes it with the sandbox. The keychain copy is what
# rm-sandbox.sh revokes at GitHub.
if [ -n "$gh_token" ]; then
  printf '%s' "$gh_token" | sbx secret set-custom --sandbox "$name" --host api.github.com \
    --env SBX_GH_TOKEN --placeholder 'github_pat_{rand}' >/dev/null || die "could not store the GitHub token for $name"
  gh_token_keep "$name" "$gh_token" || log "warning: token not kept in the keychain; rm-sandbox.sh won't revoke it"
  unset gh_token
fi

log "creating $name from $template with kit ${kit##*/} (clone of $repo)"
sbx create --clone --name "$name" --skills off --pull never \
  --cpus "${SBX_CPUS:-4}" --memory "${SBX_MEMORY:-8g}" ${envs[@]+"${envs[@]}"} \
  -t "$template" "$kit" "$repo" ${mounts[@]+"${mounts[@]}"}

if [ ${#host_ports[@]} -gt 0 ]; then apply_deny "$name" localhost; else apply_deny "$name"; fi
# shellcheck disable=SC2046
apply_policy "$name" $(policy_files_for_template "$template")
[ -z "${SBX_GH:-}" ] || apply_policy "$name" github-api.allow
for p in ${host_ports[@]+"${host_ports[@]}"}; do
  sbx policy allow network --sandbox "$name" "localhost:$p" >/dev/null || die "policy allow localhost:$p failed"
  log "allow host port $p (host.docker.internal:$p)"
done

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
