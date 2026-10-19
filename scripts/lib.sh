#!/usr/bin/env bash
# Shared helpers for the sandbox scripts. Sourced, not executed.

PROTO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
POLICY_DIR="$PROTO_ROOT/policy"
TEMPLATE_VERSION="${TEMPLATE_VERSION:-0.4.7}"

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
