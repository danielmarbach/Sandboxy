#!/usr/bin/env bash
# Shared helpers for the sandbox scripts. Sourced, not executed.

PROTO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
POLICY_DIR="$PROTO_ROOT/policy"
TEMPLATE_VERSION="${TEMPLATE_VERSION:-0.4.9}"

die() { echo "error: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }

require_sbx() {
  command -v sbx >/dev/null || die "sbx not on PATH"
}

sandbox_exists() {
  sbx ls --json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
items = data if isinstance(data, list) else data.get("sandboxes", data.get("items", []))
sys.exit(0 if any(s.get("name") == sys.argv[1] for s in items) else 1)' "$1"
}

sandbox_primary_repo() {
  sbx ls --json | python3 -c '
import json, sys
print(next(s for s in json.load(sys.stdin) if s["name"] == sys.argv[1])["workspaces"][0])' "$1"
}

# Default sandbox name for a task: <repo directory>-<branch>, lowercased, non-alphanumerics as hyphens, at most 48 characters.
sandbox_default_name() {  # <repo> <branch>
  printf '%s-%s' "$(basename "$1")" "$2" | tr '[:upper:]' '[:lower:]' |
    sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-48 | sed 's/-$//'
}

# origin's default branch (e.g. main); falls back to the checked-out branch for repos without origin.
default_branch() {
  local repo=$1 ref
  if git -C "$repo" remote get-url origin >/dev/null 2>&1; then
    ref=$(git -C "$repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) ||
      { git -C "$repo" remote set-head origin --auto >/dev/null 2>&1 &&
        ref=$(git -C "$repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null); } || true
    [ -n "$ref" ] && { echo "${ref#origin/}"; return; }
  fi
  git -C "$repo" branch --show-current
}

branch_checked_out() {  # <repo> <branch>
  git -C "$1" worktree list --porcelain | grep -qx "branch refs/heads/$2"
}

# Prints the id of the Herdr tab labelled <label>, if any.
herdr_tab_by_label() {
  herdr tab list 2>/dev/null | python3 -c '
import json, sys
tabs = json.load(sys.stdin).get("result", {}).get("tabs", [])
print(next((t["tab_id"] for t in tabs if t.get("label") == sys.argv[1]), ""))' "$1"
}

inside_herdr() { [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ]; }

# Focuses the Herdr tab labelled <label>, or opens one in <cwd> that runs <cmd>.
herdr_open() {  # <label> <cwd> <cmd...>
  local label=$1 cwd=$2 tab pane; shift 2
  tab=$(herdr_tab_by_label "$label")
  if [ -n "$tab" ]; then
    herdr tab focus "$tab" >/dev/null
    log "focused existing tab $label"
    return 0
  fi
  pane=$(herdr tab create --workspace "$HERDR_WORKSPACE_ID" --cwd "$cwd" --label "$label" --focus |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])')
  sleep 0.5
  herdr pane run "$pane" "$(printf '%q ' "$@")" >/dev/null
  log "opened tab $label ($pane)"
}

# Runs <cmd> and kills it with all its descendants after <secs> (exit 124). Same process group on purpose,
# so a signer can still prompt on the terminal.
run_with_timeout() {  # <secs> <cmd...>
  perl -e '
    my $t = shift;
    my $pid = fork // die "fork: $!\n";
    if (!$pid) { exec @ARGV or die "$ARGV[0]: $!\n" }
    $SIG{ALRM} = sub {
      my (%kids, @all, @queue);
      for (`ps -A -o pid=,ppid=`) { my ($p, $pp) = split; push @{$kids{$pp}}, $p }
      @queue = ($pid);
      while (@queue) { my $p = shift @queue; push @all, $p; push @queue, @{$kids{$p} || []} }
      kill "TERM", reverse @all;
      exit 124;
    };
    alarm $t;
    waitpid($pid, 0);
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$@"
}

assert_no_agent_forwarding() {
  [ "$(sbx settings get ssh.agentForwardingEnabled 2>/dev/null)" = "false" ] ||
    die "ssh.agentForwardingEnabled is not false; run: sbx settings set ssh.agentForwardingEnabled false && sbx daemon restart"
}

# Prints owner/repo for a repo whose origin is on github.com (ssh or https); nothing otherwise.
github_slug() {
  git -C "$1" remote get-url origin 2>/dev/null |
    sed -n -E 's#^(git@github\.com:|https://github\.com/|ssh://git@github\.com/)([^/]+/[^/]+)/?$#\2#p' |
    sed -E 's/\.git$//'
}

# The host's copy of a sandbox's GitHub token, so rm-sandbox.sh can revoke it: sbx never hands a stored
# secret back. Same login keychain sbx's own store uses. Fed through `security -i` to keep it off argv.
GH_TOKEN_KEYCHAIN_SERVICE=sbx-gh-token
gh_token_keep() {   # <sandbox> <token>
  printf 'add-generic-password -U -a %s -s %s -w %s\n' "$1" "$GH_TOKEN_KEYCHAIN_SERVICE" "$2" | security -i >/dev/null
}
gh_token_read() {   # <sandbox>; prints the token, nothing if none kept
  security find-generic-password -a "$1" -s "$GH_TOKEN_KEYCHAIN_SERVICE" -w 2>/dev/null || true
}
gh_token_forget() { # <sandbox>
  security delete-generic-password -a "$1" -s "$GH_TOKEN_KEYCHAIN_SERVICE" >/dev/null 2>&1 || true
}
# GitHub's only API for revoking a fine-grained token is the unauthenticated exposed-credentials endpoint;
# it answers 202 and emails the owner. Token via the environment, never argv.
gh_token_revoke() { # <token>; exit 0 on 202
  GH_REVOKE_TOKEN=$1 python3 -I - <<'EOF'
import json, os, sys, urllib.error, urllib.request
req = urllib.request.Request("https://api.github.com/credentials/revoke",
    data=json.dumps({"credentials": [os.environ["GH_REVOKE_TOKEN"]]}).encode(),
    headers={"Accept": "application/vnd.github+json", "Content-Type": "application/json"}, method="POST")
try:
    with urllib.request.urlopen(req) as r:
        sys.exit(0 if r.status == 202 else 1)
except urllib.error.HTTPError as e:
    print(f"revoke: HTTP {e.code} {e.read()[:200].decode(errors='replace')}", file=sys.stderr); sys.exit(1)
EOF
}

# Checks a fine-grained token against the task's repos. Reads prove nothing, since public repos answer any
# token, so it asks to open a pull request with an empty body: 422 (fields missing) where the token reaches,
# 403 where it doesn't, and nothing is created either way. The control is a public repo of the same owner
# outside the task: it answers 422 only to a token created for "All repositories", which GitHub's page
# defaults to once write permissions are pre-filled.
# Prints MISSING <slug> <code> | ERR <code> | ALL <repo> | SCOPED <repo> | UNKNOWN.
gh_token_probe() {  # <token> <owner/repo>...
  local tok=$1; shift
  GH_PROBE_TOKEN=$tok python3 -I - "$@" <<'EOF'
import json, os, sys, urllib.error, urllib.request
tok, slugs = os.environ["GH_PROBE_TOKEN"], sys.argv[1:]
def call(method, path, body=None):
    req = urllib.request.Request("https://api.github.com" + path, method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": "Bearer " + tok, "Accept": "application/vnd.github+json"})
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, None
def write_probe(slug):
    return call("POST", f"/repos/{slug}/pulls", {})[0]
for s in slugs:
    code = write_probe(s)
    if code == 401:
        print(f"ERR {code}"); sys.exit(0)
    if code != 422:
        print(f"MISSING {s} {code}"); sys.exit(0)
code, repos = call("GET", f"/users/{slugs[0].split('/')[0]}/repos?per_page=100&sort=pushed")
if code != 200:
    print(f"ERR {code}"); sys.exit(0)
# Archived repos refuse every write, so they'd always look out of reach.
task = {s.lower() for s in slugs}
controls = [r["full_name"] for r in repos if not r["archived"] and r["full_name"].lower() not in task]
if not controls:
    print("UNKNOWN"); sys.exit(0)
print(("ALL " if write_probe(controls[0]) == 422 else "SCOPED ") + controls[0])
EOF
}

# Gives a sandbox a private clone of a host repo at ~/work/<repo> on <branch>: committed history only,
# streamed as a bundle because `sbx cp` would leave a file owned by the host uid that the agent can't delete.
seed_work_repo() {  # <sandbox> <host repo> <branch or empty>
  local name=$1 r=$2 b=$3 base bundle
  base=$(basename "$r")
  bundle=$(mktemp -t "sbx-$name-$base").bundle
  git -C "$r" bundle create -q "$bundle" HEAD --branches --tags
  sbx exec -i "$name" bash -c 'mkdir -p "$HOME/.cache" && cat > "$HOME/.cache/seed-$1.bundle"' _ "$base" < "$bundle"
  rm -f "$bundle"
  sbx exec "$name" bash -c '
    set -e
    dest="$HOME/work/$1"
    [ ! -e "$dest" ] || { echo "~/work/$1 already exists (two work repos with the same name?)" >&2; exit 1; }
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
  ' _ "$base" "$r" "$b"
}

# Prints "host [methods] [path]" lines from a policy file: comments and blank lines stripped.
policy_hosts() {
  sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' "$1" | grep -v '^$' || true
}

apply_policy() {
  local name=$1; shift
  local f host methods path args
  for f in "$@"; do
    [ -f "$POLICY_DIR/$f" ] || die "missing policy file $POLICY_DIR/$f"
    while read -r host methods path; do
      args=(--sandbox "$name" "$host")
      [ -n "$methods" ] && args+=(--method "$methods")
      [ -n "$path" ] && args+=(--path "$path")
      sbx policy allow network "${args[@]}" >/dev/null || die "policy allow $host failed"
      log "allow $host ${methods:+$methods }${path:+$path }($f)"
    done < <(policy_hosts "$POLICY_DIR/$f")
  done
}

# Network tiers (NET): open (default) = any public host; restricted = allowlist only;
# research = restricted + read-only docs/GitHub. private.deny applies to every tier.
net_tier() {
  if [ -n "${RESEARCH:-}" ]; then echo research; else echo "${NET:-open}"; fi
}

policy_files_for_template() {
  local tier files
  tier=$(net_tier)
  case "$tier" in
    open) echo "open.allow"; return ;;
    restricted|research) ;;
    *) die "unknown NET tier '$tier' (open|restricted|research)" ;;
  esac
  files="core.allow node.allow python.allow containers.allow"
  case "$1" in *pi-dotnet*) files+=" dotnet.allow" ;; esac
  [ "$tier" = research ] && files+=" research.allow"
  echo "$files"
}

apply_deny() {  # <name> [host to skip]...
  local name=$1 host; shift
  while read -r host _; do
    case " $* " in *" $host "*) log "skipping deny $host"; continue ;; esac
    sbx policy deny network --sandbox "$name" "$host" >/dev/null 2>&1 || die "policy deny $host failed"
  done < <(policy_hosts "$POLICY_DIR/private.deny")
  log "deny host + private ranges (private.deny)"
}
