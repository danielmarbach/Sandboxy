#!/usr/bin/env bash
# Start (or return to) a sandboxed pi task: one sandbox per repo + branch.
# Clones repos that are missing, fetches origin, prepares the branch on the host (existing local branch,
# origin's branch, or a new one from origin's default branch), creates the sandbox and attaches pi.
# Inside Herdr it opens a tab labelled with the sandbox name; running it again focuses that tab.
# Usage: task.sh [--read <repo>]... [--work <repo>]... [--skills] [--nuget] [--host-port <port>]... [--gh]
#                <repo> <branch> [name]
#   <repo>         a path, a directory name under $SBX_PROJECTS (default ~/Projects), or owner/repo to clone
#   --read <repo>  also mount <repo> read-only and live (READ_REPOS); a clean checkout is fast-forwarded first
#   --work <repo>  also give the agent a private clone at ~/work/<repo> on the same branch (WORK_REPOS);
#                  sbx-done delivers it together with the main repo
#   --skills       also give the agent a clone of your skills repo (the skillshare source) to write skills into;
#                  they come back through sbx-done like any --work repo
#   --nuget        mount the host NuGet cache read-only as a fallback package folder (HOST_NUGET=1);
#                  restore private packages on the host first
#   --host-port <port>  let the agent reach host.docker.internal:<port>, e.g. 11434 for Ollama (HOST_PORTS);
#                  needs NET=restricted or NET=research
#   --gh           give the agent `gh` for PRs and issues on the main and --work repos through a per-sandbox
#                  fine-grained token that can't push (SBX_GH=1; expiry days in SBX_GH_DAYS, default 7)
#   [name]         sandbox name (default <repo>-<branch>, lowercased, non-alphanumerics as hyphens)
# Env:   BASE          start point for a new branch in the main repo (default origin/<default branch>)
#        SBX_TASK_HERE=1  attach in this terminal even inside Herdr
#        plus everything new-sandbox.sh reads (NET, TEMPLATE, SBX_PI_MODEL, ...)
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

usage="usage: $0 [--read <repo>]... [--work <repo>]... [--skills] [--nuget] [--host-port <port>]... [--gh] <repo> <branch> [name]"
read_specs=() work_specs=() args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --read) [ $# -ge 2 ] || die "$usage"; read_specs+=("$2"); shift 2 ;;
    --work) [ $# -ge 2 ] || die "$usage"; work_specs+=("$2"); shift 2 ;;
    --skills) skills=$(git -C "${SKILLSHARE_SOURCE:-$HOME/.config/skillshare/skills}" rev-parse --show-toplevel 2>/dev/null) ||
                die "--skills: the skillshare source isn't in a git repo"
              work_specs+=("$skills"); shift ;;
    --nuget) export HOST_NUGET=1; shift ;;
    --host-port) [ $# -ge 2 ] || die "$usage"; export HOST_PORTS="${HOST_PORTS:+$HOST_PORTS }$2"; shift 2 ;;
    --gh) export SBX_GH=1; shift ;;
    -*) die "$usage" ;;
    *) args+=("$1"); shift ;;
  esac
done
[ ${#args[@]} -ge 2 ] && [ ${#args[@]} -le 3 ] || die "$usage"
branch=${args[1]}
projects=${SBX_PROJECTS:-$HOME/Projects}
require_sbx

resolve_repo() {  # <spec>: prints the repo's top-level path, cloning owner/repo if needed
  local spec=$1 dir
  if [ -d "$spec" ]; then
    dir=$(cd "$spec" && pwd)
  elif [ -d "$projects/${spec##*/}" ]; then
    dir="$projects/${spec##*/}"
  elif [[ "$spec" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    dir="$projects/${spec##*/}"
    log "cloning $spec into $dir"
    if command -v gh >/dev/null; then gh repo clone "$spec" "$dir" -- -q >&2
    else git clone -q "https://github.com/$spec.git" "$dir" >&2; fi
  else
    die "no repo at $spec or $projects/${spec##*/}; pass a path or owner/repo"
  fi
  git -C "$dir" rev-parse --show-toplevel 2>/dev/null || die "$dir is not a git repository"
}

fetch_origin() {
  if git -C "$1" remote get-url origin >/dev/null 2>&1; then
    log "fetching origin in $1"
    git -C "$1" fetch -q --prune origin
  else
    log "warning: $1 has no origin; using local state"
  fi
}

prepare_branch() {  # <repo> <branch> <base or empty>
  local repo=$1 b=$2 base=$3 remote_ref="refs/remotes/origin/$2" default
  if git -C "$repo" show-ref -q --verify "refs/heads/$b"; then
    # Fast-forward a stale local branch so the agent doesn't start behind origin.
    if git -C "$repo" show-ref -q --verify "$remote_ref" &&
       ! git -C "$repo" merge-base --is-ancestor "$remote_ref" "refs/heads/$b"; then
      if branch_checked_out "$repo" "$b"; then
        log "warning: $b is checked out in $repo and behind origin; the sandbox starts from the local branch"
      elif git -C "$repo" merge-base --is-ancestor "refs/heads/$b" "$remote_ref"; then
        git -C "$repo" branch -q -f "$b" "$remote_ref"
        log "fast-forwarded $b to origin/$b in $repo"
      else
        log "warning: $b and origin/$b have diverged in $repo; the sandbox starts from the local branch"
      fi
    fi
  elif git -C "$repo" show-ref -q --verify "$remote_ref"; then
    git -C "$repo" branch -q --track "$b" "origin/$b"
    log "created $b tracking origin/$b in $repo"
  else
    default=$(default_branch "$repo")
    [ -n "$base" ] || base=$(git -C "$repo" show-ref -q --verify "refs/remotes/origin/$default" && echo "origin/$default" || echo "$default")
    git -C "$repo" branch -q --no-track "$b" "$base"
    log "created $b from $base in $repo"
  fi
}

# Read-only mounts are live, so the agent sees whatever is checked out; bring a clean checkout up to date.
refresh_read_repo() {
  local repo=$1
  fetch_origin "$repo"
  git -C "$repo" rev-parse -q --verify '@{u}' >/dev/null 2>&1 || return 0
  if [ -n "$(git -C "$repo" status --porcelain)" ]; then
    log "warning: $repo has local changes; mounted as is"
  elif git -C "$repo" merge -q --ff-only '@{u}' >/dev/null 2>&1; then
    log "$repo is at $(git -C "$repo" rev-parse --abbrev-ref '@{u}')"
  else
    log "warning: $repo can't fast-forward to its upstream; mounted as is"
  fi
}

repo=$(resolve_repo "${args[0]}")
read_repos=() work_repos=()
for s in ${read_specs[@]+"${read_specs[@]}"}; do read_repos+=("$(resolve_repo "$s")"); done
for s in ${work_specs[@]+"${work_specs[@]}"}; do work_repos+=("$(resolve_repo "$s")"); done

name=${args[2]:-$(printf '%s-%s' "$(basename "$repo")" "$branch" | tr '[:upper:]' '[:lower:]' |
  sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-48 | sed 's/-$//')}

in_herdr() { [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ] && [ -z "${SBX_TASK_HERE:-}" ]; }

if sandbox_exists "$name"; then
  log "sandbox $name exists; attaching"
  [ ${#read_repos[@]} -eq 0 ] && [ ${#work_repos[@]} -eq 0 ] && [ -z "${SBX_GH:-}" ] && [ -z "${HOST_NUGET:-}${HOST_PORTS:-}" ] ||
    log "warning: --read/--work/--skills/--nuget/--host-port/--gh only apply when the sandbox is created; remove it to change them"
  cmd=(sbx-pi-attach "$name")
else
  fetch_origin "$repo"
  prepare_branch "$repo" "$branch" "${BASE:-}"
  for r in ${work_repos[@]+"${work_repos[@]}"}; do
    fetch_origin "$r"
    prepare_branch "$r" "$branch" ""
  done
  for r in ${read_repos[@]+"${read_repos[@]}"}; do refresh_read_repo "$r"; done

  # new-sandbox.sh takes the extra repos as space-separated lists.
  for r in "$repo" ${read_repos[@]+"${read_repos[@]}"} ${work_repos[@]+"${work_repos[@]}"}; do
    case "$r" in *" "*) die "repo paths with spaces aren't supported: $r" ;; esac
  done
  READ_REPOS=$(echo ${READ_REPOS:-} ${read_repos[@]+"${read_repos[@]}"})
  WORK_REPOS=$(echo ${WORK_REPOS:-} ${work_repos[@]+"${work_repos[@]}"})
  [ -n "$READ_REPOS" ] || unset READ_REPOS
  [ -n "$WORK_REPOS" ] || unset WORK_REPOS

  # The sandbox clones the host repo, so the branch above shows up there as origin/<branch>.
  cmd=()
  for v in TEMPLATE SBX_CPUS SBX_MEMORY SBX_PI_MODEL NET RESEARCH SKILLSHARE_SOURCE READ_REPOS WORK_REPOS SBX_GH SBX_GH_DAYS HOST_NUGET HOST_PORTS; do
    [ -n "${!v+x}" ] && cmd+=("$v=${!v}")
  done
  cmd+=(sbx-pi-new "$name" "$repo" "$branch")
fi

in_herdr || exec env "${cmd[@]}"

tab=$(herdr_tab_by_label "$name")
if [ -n "$tab" ]; then
  herdr tab focus "$tab" >/dev/null
  log "focused existing tab $name"
  exit 0
fi
pane=$(herdr tab create --workspace "$HERDR_WORKSPACE_ID" --cwd "$repo" --label "$name" --focus |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])')
sleep 0.5
herdr pane run "$pane" "$(printf '%q ' "${cmd[@]}")" >/dev/null
log "opened tab $name ($pane)"
