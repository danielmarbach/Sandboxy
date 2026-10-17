#!/usr/bin/env bash
# Review a sandbox's work on the host and deliver it: push the branch (optionally open a PR), or merge it
# into the default branch, then remove the sandbox. Covers the main repo and every WORK_REPOS clone; repos
# without new commits are skipped. Pushes use your host credentials; the sandbox never does.
# Delivered commits are recreated with your git identity as author and committer, and signed when the
# repo's git config signs (commit.gpgsign); the trees are unchanged.
# Env:   SBX_SIGNING_KEY_CMD  command printing an OpenSSH private key to sign with instead of your git
#                             config, e.g. op read "op://<vault>/<item>/private key?ssh-format=openssh".
#                             The key lives only in a throwaway ssh-agent for this run.
#        SBX_SIGN_TIMEOUT     seconds a signing step may take (default 60), then it fails instead of hanging
# Without action flags on a terminal it shows the summary and asks what to do.
# Usage: done.sh <name> [--push] [--pr] [--merge] [--rm]
#   --push   push each branch to origin under the same name
#   --pr     --push, then open a GitHub PR against the default branch (gh)
#   --merge  merge into the default branch (must be checked out and clean on the host) and push it
#   --rm     remove the sandbox afterwards (rm-sandbox.sh: refuses on uncommitted work, archives refs)
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

name=${1:?usage: done.sh <name> [--push] [--pr] [--merge] [--rm]}; shift
actions=()
for a in "$@"; do
  case "$a" in --push|--pr|--merge|--rm) actions+=("${a#--}") ;; *) die "unknown option $a" ;; esac
done
require_sbx
sandbox_exists "$name" || die "no sandbox named $name"

# One line per repo: branch, host path (- for the main repo), uncommitted file count.
# sbx exec also starts a stopped sandbox, which the fetch below needs.
listing=$(sbx exec "$name" bash -c '
  row() { printf "%s\t%s\t%s\n" "$(git -C "$1" branch --show-current)" "$2" "$(git -C "$1" status --porcelain | wc -l | tr -d " ")"; }
  row "$WORKSPACE_DIR" -
  for d in "$HOME"/work/*/; do [ -d "$d/.git" ] && row "$d" "$(git -C "$d" config sbx.hostPath)"; done; true')
if ! out=$("$here/fetch-sandbox.sh" "$name" 2>&1); then echo "$out" >&2; die "fetch failed"; fi

repos=() branches=() dirties=() refs=() defaults=() bases=() counts=() delivered=()
primary=$(sandbox_primary_repo "$name")
while IFS=$'\t' read -r b host dirty; do
  r=$host; [ "$r" = - ] && r=$primary
  [ -n "$b" ] || { log "warning: $r is on a detached HEAD in the sandbox; skipped"; continue; }
  git -C "$r" remote get-url origin >/dev/null 2>&1 && git -C "$r" fetch -q origin
  ref="refs/sandboxes/$name/$b"
  git -C "$r" show-ref -q --verify "$ref" || { log "warning: $ref missing in $r after fetch; skipped"; continue; }
  d=$(default_branch "$r")
  base=$(git -C "$r" show-ref -q --verify "refs/remotes/origin/$d" && echo "origin/$d" || echo "$d")
  repos+=("$r") branches+=("$b") dirties+=("$dirty") refs+=("$ref") defaults+=("$d") bases+=("$base") delivered+=("")
  counts+=("$(git -C "$r" rev-list --count "$base..$ref")")
done <<< "$listing"
[ ${#repos[@]} -gt 0 ] || die "nothing to review"

# Overrides the signing setup for every git call in this script, via git's GIT_CONFIG_* environment.
# Signing can wait on an approval prompt nobody sees (1Password on a remote host); fail instead.
sign_timeout=${SBX_SIGN_TIMEOUT:-60}
timed=(run_with_timeout "$sign_timeout")

signing_ready=
use_signing_key_cmd() {
  local pub
  [ -n "${SBX_SIGNING_KEY_CMD:-}" ] && [ -z "$signing_ready" ] || return 0
  signing_ready=1
  eval "$(ssh-agent -s)" >/dev/null
  trap 'ssh-agent -k >/dev/null 2>&1' EXIT
  "${timed[@]}" bash -c "$SBX_SIGNING_KEY_CMD" </dev/null | ssh-add -q -t 300 - ||
    die "SBX_SIGNING_KEY_CMD did not yield a usable key within ${sign_timeout}s"
  pub=$(ssh-add -L | head -1)
  export GIT_CONFIG_COUNT=4
  export GIT_CONFIG_KEY_0=gpg.format GIT_CONFIG_VALUE_0=ssh
  export GIT_CONFIG_KEY_1=gpg.ssh.program GIT_CONFIG_VALUE_1=ssh-keygen
  export GIT_CONFIG_KEY_2=user.signingkey GIT_CONFIG_VALUE_2="key::$pub"
  export GIT_CONFIG_KEY_3=commit.gpgsign GIT_CONFIG_VALUE_3=true
}

summary() {
  local i
  for i in "${!repos[@]}"; do
    echo
    echo "${repos[i]}: ${branches[i]}, ${counts[i]} commit(s) on top of ${bases[i]}"
    git -C "${repos[i]}" --no-pager log --oneline --no-decorate "${bases[i]}..${refs[i]}"
    git -C "${repos[i]}" --no-pager diff --stat "${bases[i]}...${refs[i]}" | tail -15
    [ "${dirties[i]}" = 0 ] || echo "warning: ${dirties[i]} uncommitted file(s) in the sandbox (not included)"
    echo "delivered as $(git -C "${repos[i]}" config user.name) <$(git -C "${repos[i]}" config user.email)>," \
      "$(if [ -n "${SBX_SIGNING_KEY_CMD:-}" ]; then echo "signed via SBX_SIGNING_KEY_CMD"
         elif [ "$(git -C "${repos[i]}" config --bool commit.gpgsign)" = true ]; then echo signed
         else echo unsigned; fi)"
  done
  echo
}

mapped() {  # <map file> <commit>: prints the rewritten id
  awk -v c="$2" '$1 == c { print $2; found = 1 } END { exit !found }' "$1"
}

# The map is kept in the repo, so a second delivery reuses the ids of the first and still fast-forwards.
rewrite_one() {  # <index>: sets delivered[index]
  local r=${repos[$1]} ref=${refs[$1]} me_name me_email map c p np new tip parents sign=()
  use_signing_key_cmd
  # commit-tree ignores commit.gpgsign, so ask for the signature explicitly.
  [ "$(git -C "$r" config --bool commit.gpgsign)" = true ] && sign=(-S)
  me_name=$(git -C "$r" config user.name) && me_email=$(git -C "$r" config user.email) ||
    { log "set user.name and user.email for $r"; return 1; }
  map="$(git -C "$r" rev-parse --path-format=absolute --git-common-dir)/sbx-rewrite/$name"
  mkdir -p "${map%/*}" && touch "$map"
  # Commits already on a host branch or origin are yours or upstream's; only the sandbox's are recreated.
  for c in $(git -C "$r" rev-list --reverse --topo-order "$ref" --not --branches --remotes=origin); do
    mapped "$map" "$c" >/dev/null && continue
    parents=()
    for p in $(git -C "$r" rev-list --parents -n 1 "$c" | cut -s -d' ' -f2-); do
      np=$(mapped "$map" "$p") || np=$p
      parents+=(-p "$np")
    done
    new=$(git -C "$r" cat-file commit "$c" | sed '1,/^$/d' |
      "${timed[@]}" env GIT_AUTHOR_NAME="$me_name" GIT_AUTHOR_EMAIL="$me_email" \
      GIT_AUTHOR_DATE="$(git -C "$r" log -1 --format=%ad --date=raw "$c")" \
      GIT_COMMITTER_NAME="$me_name" GIT_COMMITTER_EMAIL="$me_email" \
      git -C "$r" commit-tree ${sign[@]+"${sign[@]}"} ${parents[@]+"${parents[@]}"} "$c^{tree}") ||
      { log "recreating $c failed (signing took over ${sign_timeout}s or failed)"; return 1; }
    echo "$c $new" >> "$map"
  done
  tip=$(git -C "$r" rev-parse "$ref")
  tip=$(mapped "$map" "$tip") || true
  delivered[$1]="refs/sandbox-delivered/$name/${branches[$1]}"
  git -C "$r" update-ref "${delivered[$1]}" "${tip:-$ref}"
}

confirm() {
  local answer
  read -r -p "$1 [y/N] " answer
  [ "$answer" = y ] || [ "$answer" = Y ]
}

update_local_branch() {  # <index>
  local r=${repos[$1]} b=${branches[$1]} ref=${delivered[$1]}
  if git -C "$r" show-ref -q --verify "refs/heads/$b" && ! branch_checked_out "$r" "$b" &&
     git -C "$r" merge-base --is-ancestor "refs/heads/$b" "$ref"; then
    git -C "$r" branch -q -f "$b" "$ref"
  fi
}

push_one() {
  local r=${repos[$1]} b=${branches[$1]}
  git -C "$r" remote get-url origin >/dev/null 2>&1 || { log "$r has no origin"; return 1; }
  rewrite_one "$1" || return 1
  git -C "$r" push origin "${delivered[$1]}:refs/heads/$b" || return 1
  update_local_branch "$1"
  log "pushed $b in $r"
}

pr_one() {
  local r=${repos[$1]} b=${branches[$1]} url
  command -v gh >/dev/null || { log "gh not installed; open the PR on GitHub"; return 1; }
  push_one "$1" || return 1
  if url=$(cd "$r" && gh pr view "$b" --json url -q .url 2>/dev/null); then
    log "PR already open: $url"
  else
    (cd "$r" && gh pr create --head "$b" --base "${defaults[$1]}" --fill)
  fi
}

merge_one() {
  local r=${repos[$1]} d=${defaults[$1]} base=${bases[$1]}
  [ "$(git -C "$r" branch --show-current)" = "$d" ] || { log "check out $d in $r first"; return 1; }
  [ -z "$(git -C "$r" status --porcelain)" ] || { log "$r has local changes; commit or stash them first"; return 1; }
  if [ "$base" != "$d" ]; then git -C "$r" merge -q --ff-only "$base" || return 1; fi
  rewrite_one "$1" || return 1
  "${timed[@]}" git -C "$r" merge --no-ff -m "Merge ${branches[$1]} (sandbox $name)" "${delivered[$1]}" ||
    { git -C "$r" merge --abort 2>/dev/null; log "merge failed (signing took over ${sign_timeout}s or failed)"; return 1; }
  if [ "$base" != "$d" ]; then git -C "$r" push origin "$d" || return 1; fi
  update_local_branch "$1"
  log "merged ${branches[$1]} into $d in $r"
}

# Runs <action>_one for every repo with new commits; returns non-zero if any failed.
each() {
  local i failed=0
  for i in "${!repos[@]}"; do
    [ "${counts[i]}" -gt 0 ] || continue
    "$1_one" "$i" || { log "$1 failed for ${repos[i]}"; failed=1; }
  done
  return $failed
}

undelivered() {
  local i tip
  for i in "${!repos[@]}"; do
    [ "${counts[i]}" -gt 0 ] || continue
    tip=${delivered[i]:-${refs[i]}}
    git -C "${repos[i]}" branch -r --contains "$tip" | grep -q . && continue
    git -C "${repos[i]}" merge-base --is-ancestor "$tip" "${defaults[i]}" && continue
    echo "${repos[i]} (${branches[i]})"
  done
}

do_rm() {
  "$here/rm-sandbox.sh" "$name" || return 1
  # Close the sandbox's Herdr tab unless this script runs inside it.
  if [ "${HERDR_ENV:-}" = 1 ]; then
    local tab
    tab=$(herdr_tab_by_label "$name")
    [ -n "$tab" ] && [ "$tab" != "${HERDR_TAB_ID:-}" ] && herdr tab close "$tab" >/dev/null
  fi
  return 0
}

summary
total=0
for c in "${counts[@]}"; do total=$((total + c)); done

if [ ${#actions[@]} -gt 0 ]; then
  for a in "${actions[@]}"; do
    case "$a" in
      push) each push ;;
      pr) each pr ;;
      merge) each merge ;;
      rm) do_rm ;;
    esac || die "$a failed"
  done
  exit 0
fi
[ -t 0 ] || exit 0

while true; do
  read -r -p "[d]iff  [p]ush  pu[s]h + PR  [m]erge into default  [r]emove sandbox  [q]uit: " choice
  case "$choice" in
    d) for i in "${!repos[@]}"; do git -C "${repos[i]}" log -p --reverse "${bases[i]}..${refs[i]}"; done ;;
    p) each push || true ;;
    s) each pr || true ;;
    m) confirm "Merge $total commit(s) into the default branch and push?" && { each merge || true; } ;;
    r) left=$(undelivered)
       [ -z "$left" ] || log "not pushed or merged (kept in refs/sandbox-archive/$name/): $left"
       confirm "Remove sandbox $name?" && { do_rm && exit 0; } ;;
    q|"") exit 0 ;;
  esac
done
