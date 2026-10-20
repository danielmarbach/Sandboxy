#!/usr/bin/env bash
# Interactive front end for the sandbox commands: choose repos and options from menus instead of
# remembering sbx-task flags. It prints the equivalent command before it runs anything, so you learn them.
# Menus: start a task, open / extend / deliver / stop / remove a sandbox, clean up, check the setup.
# Needs a terminal; scripts and agents call sbx-task, sbx-done and rm-sandbox.sh directly.
# Installed as `sandboxy` by install-host.sh.
# Usage: wizard.sh
# Env:   SBX_PROJECTS  directory holding your repos (default ~/Projects)
#        SBX_NO_FZF=1  numbered menus even when fzf is installed
#        SBX_LAUNCHD_PREFIX  LaunchAgent label prefix the setup check looks for (as install-launch-agents.sh)
set -euo pipefail
here=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
source "$here/lib.sh"

projects=${SBX_PROJECTS:-$HOME/Projects}
SETUP_CHECKS="sbx agent_forwarding deny_all templates claude_secret service_secrets commands herdr launch_agents chatgpt_secret gh fzf"

# --- prompts -----------------------------------------------------------------------------------------------
# fzf when installed, numbered lists otherwise. Esc or an empty answer returns non-zero: callers go back.

use_fzf() { command -v fzf >/dev/null && [ "${SBX_NO_FZF:-}" != 1 ]; }

list_items() {
  local i=1 item
  for item in "$@"; do printf '  %2d) %s\n' "$i" "$item" >&2; i=$((i + 1)); done
}

is_choice() {  # <value> <item count>
  [[ $1 =~ ^[0-9]+$ ]] && [ $((10#$1)) -ge 1 ] && [ $((10#$1)) -le "$2" ]
}

in_list() {  # <needle> <items...>
  local needle=$1 item; shift
  for item in "$@"; do [ "$item" = "$needle" ] && return 0; done
  return 1
}

pick() {  # <prompt> <items...>: prints the chosen item
  local prompt=$1 reply; shift
  [ $# -gt 0 ] || return 1
  if use_fzf; then
    fzf --height='~50%' --reverse --prompt="$prompt> " --header='Enter selects, Esc goes back' \
      <<<"$(printf '%s\n' "$@")" || return 1
    return 0
  fi
  list_items "$@"
  while :; do
    printf '%s [1-%d, Enter to go back]: ' "$prompt" $# >&2
    read -r reply || return 1
    [ -n "$reply" ] || return 1
    if is_choice "$reply" $#; then
      reply=$((10#$reply))
      printf '%s\n' "${!reply}"
      return 0
    fi
    echo "not a choice: $reply" >&2
  done
}

pick_many() {  # <prompt> <items...>: prints the chosen items, one per line; nothing chosen is success
  local prompt=$1 out reply item n ok nums=() picked=(); shift
  [ $# -gt 0 ] || return 0
  if use_fzf; then
    # fzf -m returns the cursor line when nothing is marked, hence the first line.
    out=$(fzf -m --height='~50%' --reverse --prompt="$prompt> " \
      --header='TAB marks, Enter confirms; Enter on (none) chooses nothing, Esc goes back' \
      <<<"$(printf '%s\n' '(none)' "$@")") || return 1
    while IFS= read -r item; do [ "$item" = '(none)' ] || printf '%s\n' "$item"; done <<<"$out"
    return 0
  fi
  list_items "$@"
  while :; do
    printf '%s [numbers separated by spaces, Enter for none]: ' "$prompt" >&2
    read -r reply || return 1
    read -r -a nums <<<"$reply"
    picked=() ok=1
    for n in ${nums[@]+"${nums[@]}"}; do
      if is_choice "$n" $#; then
        n=$((10#$n))
        picked+=("${!n}")
      else
        echo "not a choice: $n" >&2
        ok=
        break
      fi
    done
    [ -n "$ok" ] || continue
    [ ${#picked[@]} -eq 0 ] || printf '%s\n' "${picked[@]}"
    return 0
  done
}

pick_or_type() {  # <prompt> <items...>: prints the chosen item, or the text typed instead
  local prompt=$1 out rc=0 query= selection= reply; shift
  if use_fzf; then
    out=$(fzf --height='~50%' --reverse --prompt="$prompt> " --print-query --bind 'alt-enter:print-query' \
      --header='Enter picks, Alt-Enter uses what you typed, Esc goes back' \
      <<<"$(printf '%s\n' ${1+"$@"})") || rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ] || return 1
    { IFS= read -r query; IFS= read -r selection; } <<<"$out" || true
    [ -z "$selection" ] || query=$selection
    [ -n "$query" ] || return 1
    printf '%s\n' "$query"
    return 0
  fi
  list_items "$@"
  while :; do
    printf '%s [number to pick, or type a value; Enter to go back]: ' "$prompt" >&2
    read -r reply || return 1
    [ -n "$reply" ] || return 1
    if is_choice "$reply" $#; then
      reply=$((10#$reply))
      printf '%s\n' "${!reply}"
      return 0
    fi
    if [[ $reply =~ ^[0-9]+$ ]]; then
      echo "not a choice: $reply" >&2
      continue
    fi
    printf '%s\n' "$reply"
    return 0
  done
}

ask() {  # <prompt> [default]
  local reply
  printf '%s%s: ' "$1" "${2:+ [$2]}" >&2
  read -r reply || return 1
  printf '%s\n' "${reply:-${2:-}}"
}

confirm() {  # <prompt> <y|n default>
  local reply hint='Y/n'
  [ "$2" = y ] || hint='y/N'
  while :; do
    printf '%s [%s] ' "$1" "$hint" >&2
    read -r reply || return 1
    case "${reply:-$2}" in
      [yY]|[yY][eE][sS]) return 0 ;;
      [nN]|[nN][oO]) return 1 ;;
    esac
  done
}

announce_line() {  # <y|n default> <command line>
  printf '\nEquivalent command:\n  %s\n\n' "$2" >&2
  confirm 'Run it?' "$1"
}

announce() {  # <y|n default> <env assignments and command...>
  local default=$1 line; shift
  line=$(printf '%q ' "$@")
  announce_line "$default" "${line% }"
}

# --- repos and sandboxes -------------------------------------------------------------------------------------

local_repo_names() {  # directories directly under $projects that hold a git checkout
  local d
  for d in "$projects"/*/; do
    if [ -d "${d}.git" ]; then basename "$d"; fi
  done
}

# Same lookup as task.sh's resolve_repo, without cloning.
resolve_local_repo() {  # <spec>: prints the repo's top-level path if it exists here
  local spec=$1 dir=
  if [ -d "$spec" ]; then dir=$(cd "$spec" && pwd)
  elif [ -d "$projects/${spec##*/}" ]; then dir="$projects/${spec##*/}"
  fi
  [ -n "$dir" ] && git -C "$dir" rev-parse --show-toplevel 2>/dev/null
}

# One sorted list across local and origin branches; awk instead of head so nothing upstream gets SIGPIPE.
repo_branches() {  # <repo>: local and origin branch names, newest first, at most 50
  git -C "$1" for-each-ref --sort=-committerdate --format='%(refname)' refs/heads refs/remotes/origin |
    sed -e 's#^refs/heads/##' -e 's#^refs/remotes/origin/##' |
    awk '$0 != "HEAD" && !seen[$0]++ && ++n <= 50'
}

sandbox_rows() {  # "name  status  main repo" per sandbox
  sbx ls --json 2>/dev/null | python3 -I -c '
import json, os, sys
data = json.load(sys.stdin)
items = data if isinstance(data, list) else data.get("sandboxes", data.get("items", []))
rows = [(s["name"], s.get("status", "?"), os.path.basename((s.get("workspaces") or [""])[0])) for s in items]
if rows:
    w, v = max(len(r[0]) for r in rows), max(len(r[1]) for r in rows)
    for name, status, repo in rows:
        print(f"{name:<{w}}  {status:<{v}}  {repo}".rstrip())' 2>/dev/null || true
}

# --- start a task --------------------------------------------------------------------------------------------

ask_ports() {  # prints one port per line; empty answer = none
  local input port nums ok
  while :; do
    input=$(ask 'Port(s) on this Mac, space separated (e.g. 11434 for Ollama; Enter for none)') || return 1
    read -r -a nums <<<"$input"
    ok=1
    for port in ${nums[@]+"${nums[@]}"}; do
      [[ $port =~ ^[0-9]+$ ]] || { echo "not a port: $port" >&2; ok=; break; }
    done
    [ -n "$ok" ] || continue
    [ ${#nums[@]} -eq 0 ] || printf '%s\n' "${nums[@]}"
    return 0
  done
}

ask_model() {  # prints provider/model, or nothing for the default
  local model
  while :; do
    model=$(ask 'Model as provider/model (Enter for the template default)') || return 1
    case "$model" in
      '') return 0 ;;
      */*) printf '%s\n' "$model"; return 0 ;;
    esac
    echo "a model needs the form provider/model" >&2
  done
}

start_task() {
  local spec repo_path= base branch name sel line n r input choice
  local names=() others=() branches=() work=() rest=() read_repos=() ports=() env=() cmd=()
  local want_read= want_ports= advanced= net= template= model=

  IFS=$'\n' read -r -d '' -a names < <(local_repo_names) || true
  spec=$(pick_or_type 'Main repo (pick, or type a path or owner/repo)' ${names[@]+"${names[@]}"}) || return 0
  [ ! -d "$projects/$spec/.git" ] || spec="$projects/$spec"
  repo_path=$(resolve_local_repo "$spec") || repo_path=
  [ -n "$repo_path" ] || log "$spec is not on this Mac; sbx-task will clone it"

  if [ -n "$repo_path" ]; then
    IFS=$'\n' read -r -d '' -a branches < <(repo_branches "$repo_path") || true
  fi
  branch=$(pick_or_type 'Branch (pick, or type a new name)' ${branches[@]+"${branches[@]}"}) || return 0
  git check-ref-format --branch "$branch" >/dev/null 2>&1 || { echo "not a valid branch name: $branch" >&2; return 0; }

  name=$(sandbox_default_name "${repo_path:-$spec}" "$branch")
  if sandbox_exists "$name"; then
    log "a sandbox for this repo and branch already exists: $name"
    sandbox_actions "$name"
    return 0
  fi

  base=$(basename "${repo_path:-$spec}")
  for n in ${names[@]+"${names[@]}"}; do
    [ "$n" = "$base" ] || others+=("$n")
  done
  if [ ${#others[@]} -gt 0 ]; then
    sel=$(pick_many 'Repos the agent also changes (--work)' "${others[@]}") || return 0
    IFS=$'\n' read -r -d '' -a work <<<"$sel" || true
  fi

  sel=$(pick_many 'Options' \
    'GitHub CLI for PRs and issues (--gh; asks for a token)' \
    'Write skills for review (--skills)' \
    'Host NuGet cache, read-only (--nuget)' \
    'Read-only repos (--read)' \
    'Reach a service on this Mac (--host-port)' \
    'Advanced: network tier, template, model') || return 0
  cmd=(sbx-task)
  while IFS= read -r line; do
    case "$line" in
      *'(--gh;'*) cmd+=(--gh) ;;
      *'(--skills)'*) cmd+=(--skills) ;;
      *'(--nuget)'*) cmd+=(--nuget) ;;
      *'(--read)'*) want_read=1 ;;
      *'(--host-port)'*) want_ports=1 ;;
      Advanced*) advanced=1 ;;
    esac
  done <<<"$sel"

  for r in ${work[@]+"${work[@]}"}; do cmd+=(--work "$projects/$r"); done

  if [ -n "$want_read" ]; then
    for n in ${others[@]+"${others[@]}"}; do
      in_list "$n" ${work[@]+"${work[@]}"} || rest+=("$n")
    done
    if [ ${#rest[@]} -eq 0 ]; then
      echo "no repos left to mount read-only" >&2
    else
      sel=$(pick_many 'Repos the agent can read (--read)' "${rest[@]}") || return 0
      IFS=$'\n' read -r -d '' -a read_repos <<<"$sel" || true
      for r in ${read_repos[@]+"${read_repos[@]}"}; do cmd+=(--read "$projects/$r"); done
    fi
  fi

  if [ -n "$want_ports" ]; then
    input=$(ask_ports) || return 0
    IFS=$'\n' read -r -d '' -a ports <<<"$input" || true
    for n in ${ports[@]+"${ports[@]}"}; do cmd+=(--host-port "$n"); done
  fi

  if [ -n "$advanced" ]; then
    choice=$(pick 'Network tier' 'open (any public host, the default)' 'restricted (allowlist only)' \
      'research (allowlist plus read-only docs and GitHub)') || return 0
    net=${choice%% *}
    [ "$net" != open ] || net=
    choice=$(pick 'Template' 'pi-dotnet (the default: .NET SDKs, Node, Python)' 'pi-base (Node and Python only)') || return 0
    case "$choice" in pi-base*) template="docker.io/library/pi-base-sbx:$TEMPLATE_VERSION" ;; esac
    model=$(ask_model) || return 0
  fi
  if [ ${#ports[@]} -gt 0 ] && [ -z "$net" ]; then
    echo "host ports need the restricted or research network tier" >&2
    choice=$(pick 'Network tier' 'restricted (allowlist only)' 'research (allowlist plus read-only docs and GitHub)') || return 0
    net=${choice%% *}
  fi

  [ -z "$net" ] || env+=("NET=$net")
  [ -z "$template" ] || env+=("TEMPLATE=$template")
  [ -z "$model" ] || env+=("SBX_PI_MODEL=$model")
  cmd+=("$spec" "$branch")

  announce y ${env[@]+"${env[@]}"} "${cmd[@]}" || return 0
  # Inside Herdr sbx-task opens a tab and returns, so the menu stays useful here.
  if inside_herdr; then
    env ${env[@]+"${env[@]}"} "${cmd[@]}" || true
    return 0
  fi
  exec env ${env[@]+"${env[@]}"} "${cmd[@]}"
}

# --- one sandbox ---------------------------------------------------------------------------------------------

open_pi() {  # <name>
  local name=$1 primary
  announce y sbx-pi-resume "$name" || return 1
  if inside_herdr; then
    primary=$(sandbox_primary_repo "$name") || return 1
    herdr_open "$name" "$primary" sbx-pi-resume "$name"
  else
    exec sbx-pi-resume "$name"
  fi
}

add_work_repos() {  # <name>
  local name=$1 primary branch listing p n sel
  local names=() candidates=() chosen=() cmd=()
  primary=$(sandbox_primary_repo "$name") || return 1
  log "reading $name (this starts the VM if it is stopped)"
  branch=$(sbx exec "$name" bash -c 'git -C "$WORKSPACE_DIR" branch --show-current' </dev/null) ||
    { echo "could not read $name" >&2; return 1; }
  [ -n "$branch" ] || { echo "the main repo of $name has no branch checked out; switch to one in the sandbox first" >&2; return 1; }
  listing=$(sbx exec "$name" bash -c 'for d in "$HOME"/work/*/; do [ -d "$d/.git" ] && git -C "$d" config sbx.hostPath; done; true' </dev/null) ||
    { echo "could not read $name" >&2; return 1; }

  IFS=$'\n' read -r -d '' -a names < <(local_repo_names) || true
  for n in ${names[@]+"${names[@]}"}; do
    p="$projects/$n"
    [ "$p" != "$primary" ] || continue
    if grep -qxF "$p" <<<"$listing"; then continue; fi
    candidates+=("$n")
  done
  if [ ${#candidates[@]} -eq 0 ]; then
    echo "no other repos under $projects to add" >&2
    return 0
  fi
  sel=$(pick_many "Repos to add to $name (branch $branch)" "${candidates[@]}") || return 1
  IFS=$'\n' read -r -d '' -a chosen <<<"$sel" || true
  [ ${#chosen[@]} -gt 0 ] || return 0

  cmd=(NO_ATTACH=1 SBX_TASK_HERE=1 sbx-task)
  for n in "${chosen[@]}"; do cmd+=(--work "$projects/$n"); done
  cmd+=("$primary" "$branch" "$name")
  announce y "${cmd[@]}" || return 1
  env "${cmd[@]}" || return 1
  echo "Tell the agent to look in ~/work for the added repos." >&2
}

# Why a host branch has to stay after its sandbox is gone; prints nothing when it can go.
# Sandbox remotes are left out of the "on a remote" test: their refs only mirror the sandbox's own commits.
branch_keep_reason() {  # <repo> <branch>
  local repo=$1 b=$2 remotes unpushed
  if [ ! -d "$repo" ]; then echo "repo not found"
  elif ! git -C "$repo" show-ref -q --verify "refs/heads/$b"; then echo "no local branch"
  elif branch_checked_out "$repo" "$b"; then echo "checked out in a worktree"
  elif [ "$b" = "$(default_branch "$repo")" ]; then echo "default branch"
  else
    remotes=$(git -C "$repo" for-each-ref --format='%(refname)' refs/remotes | grep -v '^refs/remotes/sandbox-' || true)
    # shellcheck disable=SC2086 # ref names hold no whitespace
    unpushed=$(git -C "$repo" rev-list --count "refs/heads/$b" --not $remotes) || { echo "could not compare with the remotes"; return 0; }
    [ "$unpushed" -eq 0 ] || echo "$unpushed commit(s) not on any remote"
  fi
}

offer_branch_cleanup() {  # <primary repo> <lines of branch<TAB>host path>
  local primary=$1 b host reason keys=() deletable=() line repo branch
  while IFS=$'\t' read -r b host; do
    [ -n "$b" ] || continue
    [ "$host" != - ] || host=$primary
    in_list "$host:$b" ${keys[@]+"${keys[@]}"} && continue
    keys+=("$host:$b")
    reason=$(branch_keep_reason "$host" "$b")
    if [ -z "$reason" ]; then deletable+=("$host"$'\t'"$b")
    else echo "keeping $(basename "$host"): $b ($reason)" >&2
    fi
  done <<<"$2"
  [ ${#deletable[@]} -gt 0 ] || return 0
  echo "These local branches were used by the sandbox and are fully on a remote:" >&2
  for line in "${deletable[@]}"; do
    repo=${line%%$'\t'*} branch=${line#*$'\t'}
    printf '  git -C %q branch -D %q\n' "$repo" "$branch" >&2
  done
  confirm 'Delete them?' n || return 0
  for line in "${deletable[@]}"; do
    repo=${line%%$'\t'*} branch=${line#*$'\t'}
    git -C "$repo" branch -D "$branch" || true
  done
}

remove_sandbox() {  # <name>
  local name=$1 primary captured
  printf '\nRemoving %s: its commits are fetched to the host and archived under refs/sandbox-archive/%s/ first,\nthen the VM and its disk are deleted.\n' "$name" "$name" >&2
  announce y "$here/rm-sandbox.sh" "$name" || return 1
  primary=$(sandbox_primary_repo "$name") || return 1
  # Gone after the removal, so read which branches the sandbox used now.
  captured=$(sbx exec "$name" bash -c '
    row() { printf "%s\t%s\n" "$(git -C "$1" branch --show-current)" "$2"; }
    row "$WORKSPACE_DIR" -
    for d in "$HOME"/work/*/; do [ -d "$d/.git" ] && row "$d" "$(git -C "$d" config sbx.hostPath)"; done; true' </dev/null) || captured=
  if ! "$here/rm-sandbox.sh" "$name"; then
    echo "Removal stopped (see above). --force discards uncommitted work and stashes in the sandbox." >&2
    announce n "$here/rm-sandbox.sh" "$name" --force || return 1
    "$here/rm-sandbox.sh" "$name" --force || return 1
  fi
  offer_branch_cleanup "$primary" "$captured"
}

sandbox_actions() {  # <name>
  local name=$1 action
  while sandbox_exists "$name"; do
    action=$(pick "Sandbox $name" \
      'Open pi (attach, or resume the last conversation)' \
      'Add repos the agent can change' \
      'Review and deliver' \
      'Fetch its commits to the host only' \
      'Stop the VM' \
      'Remove') || return 0
    case "$action" in
      Open*) open_pi "$name" && return 0 ;;
      Add*) add_work_repos "$name" || true ;;
      Review*) announce y sbx-done "$name" && { sbx-done "$name" || true; } ;;
      Fetch*) announce y "$here/fetch-sandbox.sh" "$name" && { "$here/fetch-sandbox.sh" "$name" || true; } ;;
      Stop*) announce y sbx stop "$name" && { sbx stop "$name" || true; } ;;
      Remove*) remove_sandbox "$name" || true ;;
    esac
  done
}

open_sandbox() {
  local rows row items=()
  rows=$(sandbox_rows)
  [ -n "$rows" ] || { echo "no sandboxes yet" >&2; return 0; }
  IFS=$'\n' read -r -d '' -a items <<<"$rows" || true
  row=$(pick 'Sandbox' "${items[@]}") || return 0
  sandbox_actions "${row%% *}"
}

cleanup_sandboxes() {
  local rows sel row items=() chosen=()
  rows=$(sandbox_rows)
  [ -n "$rows" ] || { echo "no sandboxes yet" >&2; return 0; }
  IFS=$'\n' read -r -d '' -a items <<<"$rows" || true
  sel=$(pick_many 'Sandboxes to remove' "${items[@]}") || return 0
  IFS=$'\n' read -r -d '' -a chosen <<<"$sel" || true
  for row in ${chosen[@]+"${chosen[@]}"}; do
    remove_sandbox "${row%% *}" || true
  done
}

# --- setup checks --------------------------------------------------------------------------------------------

# No pipefail: grep -q may close the pipe before sbx has finished writing. Output is never shown.
secret_listed() {  # <grep pattern> [sbx secret ls args...]
  ( set +o pipefail; sbx secret ls "${@:2}" 2>/dev/null | grep -q -e "$1" )
}

chk_sbx() { command -v sbx >/dev/null; }

chk_agent_forwarding() {
  chk_sbx && [ "$(sbx settings get ssh.agentForwardingEnabled 2>/dev/null)" = false ]
}

# A policy row for `all` with network allows means every sandbox starts with open egress.
chk_deny_all() {
  chk_sbx || return 1
  sbx policy ls 2>/dev/null | python3 -I -c '
import re, sys
for line in sys.stdin:
    cols = re.split(r"\s{2,}", line.strip())
    m = len(cols) >= 4 and cols[2] == "all" and re.search(r"network: (\d+) allow", cols[3])
    if m and int(m.group(1)) > 0:
        sys.exit(1)'
}

chk_templates() {
  local out t
  chk_sbx || return 1
  out=$(sbx template ls 2>/dev/null) || return 1
  for t in pi-dotnet-sbx pi-base-sbx; do
    awk -v t="$t" -v v="$TEMPLATE_VERSION" '$1 ~ ("(^|/)" t "$") && $2 == v { found = 1 } END { exit !found }' <<<"$out" || return 1
  done
}

chk_claude_secret() { chk_sbx && secret_listed CLAUDE_CODE_OAUTH_TOKEN; }

chk_service_secrets() {
  chk_sbx || return 1
  ! secret_listed '^github$' --service github -q && ! secret_listed '^anthropic$' --service anthropic -q
}

chk_commands() {
  local c p
  for c in sbx-pi-new sbx-pi-attach sbx-pi-resume sbx-task sbx-done sandboxy; do
    p=$(command -v "$c") || return 1
    [ "$(dirname "$(readlink -f "$p")")" = "$here" ] || return 1
  done
}

chk_herdr() {
  command -v herdr >/dev/null &&
    grep -Eq '^[[:space:]]*resume_agents_on_restore[[:space:]]*=[[:space:]]*true' "$HOME/.config/herdr/config.toml" 2>/dev/null
}

launchd_prefix() {
  printf '%s\n' "${SBX_LAUNCHD_PREFIX:-$(sed -n -E 's/^prefix=\$\{SBX_LAUNCHD_PREFIX:-([^}]*)\}.*/\1/p' "$here/install-launch-agents.sh")}"
}

chk_launch_agents() { compgen -G "$HOME/Library/LaunchAgents/$(launchd_prefix).*.plist" >/dev/null; }

chk_chatgpt_secret() { chk_sbx && secret_listed api.openai.com; }

chk_gh() { command -v gh >/dev/null; }

chk_fzf() { command -v fzf >/dev/null; }

check_info() {  # <id>: prints "<required|optional>|<label>|<fix>"
  case "$1" in
    sbx) echo "required|sbx is on PATH|install Docker Sandboxes (sbx)" ;;
    agent_forwarding) echo "required|the host SSH agent is not forwarded into sandboxes|sbx settings set ssh.agentForwardingEnabled false && sbx daemon restart" ;;
    deny_all) echo "required|no global network allow rule|sbx policy init deny-all" ;;
    templates) echo "required|templates pi-dotnet-sbx and pi-base-sbx at $TEMPLATE_VERSION|template/build.sh all (slow)" ;;
    claude_secret) echo "required|Claude subscription token stored|claude setup-token, then store it with sbx secret set-custom (README step 3)" ;;
    service_secrets) echo "required|no github or anthropic service secrets|sbx secret rm github / sbx secret rm anthropic" ;;
    commands) echo "required|sbx-task, sbx-done, sbx-pi-*, sandboxy on PATH from this checkout|scripts/install-host.sh" ;;
    herdr) echo "optional|Herdr installed, resuming panes after a restart (optional)|install Herdr, then append herdr/config.fragment.toml to ~/.config/herdr/config.toml" ;;
    launch_agents) echo "optional|sbx daemon and Herdr server start at login (optional)|scripts/install-launch-agents.sh" ;;
    chatgpt_secret) echo "optional|ChatGPT subscription secret for openai/* models (optional)|scripts/chatgpt-secret.sh" ;;
    gh) echo "optional|gh CLI for pull requests from sbx-done (optional)|brew install gh" ;;
    fzf) echo "optional|fzf for nicer menus (optional)|brew install fzf" ;;
  esac
}

check_kind() { check_info "$1" | cut -d'|' -f1; }

count_setup_problems() {
  local id n=0
  for id in $SETUP_CHECKS; do
    [ "$(check_kind "$id")" = required ] || continue
    "chk_$id" || n=$((n + 1))
  done
  echo "$n"
}

has_fix() {
  case "$1" in
    agent_forwarding|deny_all|templates|claude_secret|service_secrets|commands|herdr|launch_agents|chatgpt_secret) return 0 ;;
  esac
  return 1
}

# The token goes from the terminal into sbx's stdin, never onto a command line.
store_claude_token() {
  local token
  command -v claude >/dev/null || { echo "the claude CLI is not on PATH" >&2; return 1; }
  announce_line y "claude setup-token" || return 1
  claude setup-token || return 1
  printf 'Paste the token (hidden): ' >&2
  read -rs token || return 1
  echo >&2
  [ -n "$token" ] || { echo "no token entered" >&2; return 1; }
  announce_line y "read -rs T; printf '%s' \"\$T\" | sbx secret set-custom --host api.anthropic.com --env CLAUDE_CODE_OAUTH_TOKEN --placeholder 'sk-ant-oat01-{rand}'; unset T" || return 1
  printf '%s' "$token" | sbx secret set-custom --host api.anthropic.com --env CLAUDE_CODE_OAUTH_TOKEN --placeholder 'sk-ant-oat01-{rand}'
}

append_herdr_config() {
  local config="$HOME/.config/herdr/config.toml" fragment="$PROTO_ROOT/herdr/config.fragment.toml"
  command -v herdr >/dev/null || { echo "install Herdr first (https://herdr.dev)" >&2; return 1; }
  # A second [session] table or a repeated key would make the file invalid TOML.
  if grep -Eq '^\[session\]|^[[:space:]]*resume_agents_on_restore' "$config" 2>/dev/null; then
    echo "$config already has a [session] section or the key; set resume_agents_on_restore = true there by hand" >&2
    return 1
  fi
  announce_line y "cat $fragment >> $config" || return 1
  mkdir -p "$(dirname "$config")"
  cat "$fragment" >> "$config"
}

apply_fix() {  # <id>
  local svc rc=0
  case "$1" in
    agent_forwarding)
      announce_line n 'sbx settings set ssh.agentForwardingEnabled false && sbx daemon restart' || return 1
      sbx settings set ssh.agentForwardingEnabled false && sbx daemon restart ;;
    deny_all) announce n sbx policy init deny-all && sbx policy init deny-all ;;
    templates) announce n "$PROTO_ROOT/template/build.sh" all && "$PROTO_ROOT/template/build.sh" all ;;
    claude_secret) store_claude_token ;;
    service_secrets)
      for svc in github anthropic; do
        secret_listed "^$svc\$" --service "$svc" -q || continue
        if announce n sbx secret rm "$svc"; then sbx secret rm "$svc" || rc=1; else rc=1; fi
      done
      return $rc ;;
    commands) announce y "$here/install-host.sh" && "$here/install-host.sh" ;;
    herdr) append_herdr_config ;;
    launch_agents) announce n "$here/install-launch-agents.sh" && "$here/install-launch-agents.sh" ;;
    chatgpt_secret) announce n "$here/chatgpt-secret.sh" && "$here/chatgpt-secret.sh" ;;
  esac
}

check_setup() {
  local id kind label fix status failed=()
  echo >&2
  for id in $SETUP_CHECKS; do
    IFS='|' read -r kind label fix <<<"$(check_info "$id")"
    if "chk_$id"; then
      printf '  %-5s %s\n' ok "$label" >&2
    else
      if [ "$kind" = required ]; then status=FAIL; else status='--'; fi
      printf '  %-5s %s\n' "$status" "$label" >&2
      printf '        fix: %s\n' "$fix" >&2
      failed+=("$id")
    fi
  done
  echo >&2
  for id in ${failed[@]+"${failed[@]}"}; do
    has_fix "$id" || continue
    IFS='|' read -r kind label fix <<<"$(check_info "$id")"
    printf '\nFix: %s\n' "$label" >&2
    apply_fix "$id" || echo "not applied (declined or failed)" >&2
  done
}

# --- main ----------------------------------------------------------------------------------------------------

main() {
  local problems rows choice items
  [ -t 0 ] && [ -t 1 ] ||
    die "sandboxy is interactive and needs a terminal; from scripts or agents run sbx-task, sbx-done and rm-sandbox.sh directly"
  log "checking the setup"
  problems=$(count_setup_problems)
  while :; do
    rows=$(sandbox_rows)
    items=()
    if [ "$problems" -gt 0 ]; then
      items+=("Check setup ($problems problem$([ "$problems" -eq 1 ] || echo s))")
    fi
    items+=("Start a new task")
    if [ -n "$rows" ]; then items+=("Open a sandbox" "Clean up sandboxes"); fi
    [ "$problems" -gt 0 ] || items+=("Check setup")
    items+=("Quit")
    choice=$(pick Sandboxy "${items[@]}") || break
    case "$choice" in
      Check*) check_setup; problems=$(count_setup_problems) ;;
      Start*) start_task || true ;;
      Open*) open_sandbox || true ;;
      Clean*) cleanup_sandboxes || true ;;
      Quit) break ;;
    esac
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
