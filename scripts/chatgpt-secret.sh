#!/usr/bin/env bash
# Wire a ChatGPT subscription into sandboxes the way the Claude token is wired: the VM gets a placeholder,
# the sbx proxy swaps in a real access token. The token comes from a dedicated pi login used only by
# sandboxes, kept fresh by pi itself through a helper that sbx runs on the host. Handles both pi logins:
#   openai        "OpenAI (ChatGPT subscription)": openai/* models on api.openai.com
#   openai-codex  "OpenAI (ChatGPT Plus/Pro)", legacy in pi: openai-codex/* models on chatgpt.com
# Re-run after a node/pi upgrade, then recreate sandboxes.
# Usage: chatgpt-secret.sh
# Env:   SBX_CHATGPT_DIR  pi config dir holding the sandbox login (default ~/.config/sbx-codex)
#        SBX_HELPER_DIR   where the helpers go (default ~/.local/libexec/sbx)
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
source "$here/lib.sh"

dir=${SBX_CHATGPT_DIR:-${SBX_CODEX_DIR:-$HOME/.config/sbx-codex}}
helpers=${SBX_HELPER_DIR:-$HOME/.local/libexec/sbx}
require_sbx

# A separate login, so refreshing it never rotates the refresh token your own pi or Codex sessions use.
providers=$(python3 -c '
import json, sys
try: auth = json.load(open(sys.argv[1]))
except Exception: auth = {}
for p in ("openai", "openai-codex"):
    if auth.get(p, {}).get("type") == "oauth": print(p)' "$dir/auth.json")
if [ -z "$providers" ]; then
  mkdir -p "$dir" && chmod 700 "$dir"
  cat >&2 <<EOF
No ChatGPT login for sandboxes yet. Log in once (browser or device code), then re-run this script:

  PI_CODING_AGENT_DIR=$dir pi
  /login   (pick "OpenAI (ChatGPT subscription)")
  /quit
EOF
  exit 1
fi

node=$(command -v node) || die "node not on PATH"
cli=$(readlink -f "$(command -v pi)") || die "pi not on PATH"
mkdir -p "$helpers"

install_helper() {  # <provider> <helper path>
  # sbx runs the helper from the daemon with a bare environment, so every path is absolute. It lives
  # outside the repo because helpers must stay out of anything a sandbox can mount.
  cat > "$2" <<EOF
#!/bin/sh
# Installed by Sandboxy scripts/chatgpt-secret.sh; prints a $1 access token valid for 30+ minutes.
PI_CODING_AGENT_DIR=$(printf '%q' "$dir") exec $(printf '%q' "$node") $(printf '%q' "$cli") \\
  auth print-bearer-token --provider $1 --min-expiry 30m
EOF
  chmod 700 "$2"
  "$2" >/dev/null || die "the helper can't get a $1 token from $dir; log in again"
}

for provider in $providers; do
  case "$provider" in
    openai)
      install_helper openai "$helpers/openai-token"
      log "registering custom secret for api.openai.com (openai/* models)"
      sbx secret set-custom --host api.openai.com --env SBX_OPENAI_TOKEN \
        --placeholder 'sbx-openai-{rand}' --command "$helpers/openai-token" --refresh 15m
      ;;
    openai-codex)
      install_helper openai-codex "$helpers/codex-token"
      account=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["openai-codex"]["accountId"])' "$dir/auth.json")
      # pi reads the account id from the token's payload on every request, so the placeholder is a JWT
      # with a fake signature. pi decodes it with atob, which rejects base64url's '-' and '_'.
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
      log "registering custom secret for chatgpt.com (openai-codex/* models; placeholder carries the account id only)"
      sbx secret set-custom --host chatgpt.com --env SBX_CODEX_TOKEN \
        --placeholder "$placeholder_prefix.{rand}" --command "$helpers/codex-token" --refresh 15m
      ;;
  esac
done
log "done; sandboxes created from now on can use the models above (recreate existing ones)"
