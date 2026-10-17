#!/usr/bin/env bash
# Wire pi's openai-codex models (ChatGPT subscription) into sandboxes the way the Claude token is wired:
# the VM gets a placeholder, the sbx proxy swaps in a real access token on chatgpt.com.
# The token comes from a dedicated pi login used only by sandboxes, kept fresh by pi itself through a
# helper that sbx runs on the host. Re-run after a node/pi upgrade, then recreate sandboxes.
# Usage: codex-secret.sh
# Env:   SBX_CODEX_DIR   pi config dir holding the sandbox login (default ~/.config/sbx-codex)
#        SBX_CODEX_HELPER  where to install the helper (default ~/.local/libexec/sbx/codex-token)
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

dir=${SBX_CODEX_DIR:-$HOME/.config/sbx-codex}
helper=${SBX_CODEX_HELPER:-$HOME/.local/libexec/sbx/codex-token}
require_sbx

# A separate login, so refreshing it never rotates the refresh token your own pi or Codex sessions use.
account=$(python3 -c '
import json, sys
try: print(json.load(open(sys.argv[1]))["openai-codex"]["accountId"])
except Exception: pass' "$dir/auth.json")
if [ -z "$account" ]; then
  mkdir -p "$dir" && chmod 700 "$dir"
  cat >&2 <<EOF
No ChatGPT login for sandboxes yet. Log in once (browser or device code), then re-run this script:

  PI_CODING_AGENT_DIR=$dir pi
  /login   (pick the ChatGPT / Codex subscription provider)
  /quit
EOF
  exit 1
fi

node=$(command -v node) || die "node not on PATH"
cli=$(readlink -f "$(command -v pi)") || die "pi not on PATH"
# sbx runs the helper from the daemon with a bare environment, so every path is absolute. It lives
# outside the repo because helpers must stay out of anything a sandbox can mount.
mkdir -p "$(dirname "$helper")"
cat > "$helper" <<EOF
#!/bin/sh
# Installed by Sandboxy scripts/codex-secret.sh; prints a ChatGPT access token valid for 30+ minutes.
PI_CODING_AGENT_DIR=$(printf '%q' "$dir") exec $(printf '%q' "$node") $(printf '%q' "$cli") \\
  auth print-bearer-token --provider openai-codex --min-expiry 30m
EOF
chmod 700 "$helper"
"$helper" >/dev/null || die "the helper can't get a token from $dir; log in again (see above)"

# pi reads the account id from the token's payload on every request, so the placeholder is a JWT with
# a fake signature. pi decodes it with atob, which rejects base64url's '-' and '_'.
placeholder_prefix=$(python3 -c '
import base64, json, sys
def b64(obj, pad=""):
    while True:
        s = base64.b64encode(json.dumps(obj | ({"pad": pad} if pad else {}), separators=(",", ":")).encode()).decode().rstrip("=")
        if not set(s) & set("+/"): return s
        pad += "x"
header = b64({"alg": "none", "typ": "JWT"})
payload = b64({"https://api.openai.com/auth": {"chatgpt_account_id": sys.argv[1]}, "exp": 4102444800})
print(f"{header}.{payload}")' "$account")

log "registering custom secret for chatgpt.com (placeholder carries the account id only)"
sbx secret set-custom --host chatgpt.com --env SBX_CODEX_TOKEN \
  --placeholder "$placeholder_prefix.{rand}" --command "$helper" --refresh 15m
log "done; sandboxes created from now on can use openai-codex/* models (recreate existing ones)"
