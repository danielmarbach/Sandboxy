#!/usr/bin/env bash
# Generate the local sandbox kit that wires pi's openai-codex provider (ChatGPT/Codex subscription)
# through the sbx proxy: kits/pi-sandbox + an openai OAuth credential. sbx only allows OAuth on agent
# (kind: sandbox) kits, not mixins. Output: kits/pi-sandbox-codex/ (git-ignored: contains your account id).
# Prereq on the host: `sbx secret set openai --oauth` (tokens stay in the host store, proxy refreshes).
# Account id source: $CODEX_ACCOUNT_ID, else ~/.codex/auth.json, else ~/.pi/agent/auth.json (id only).
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
out="$here/../kits/pi-sandbox-codex"

acc=${CODEX_ACCOUNT_ID:-}
[ -n "$acc" ] || acc=$(jq -r '.tokens.account_id // empty' ~/.codex/auth.json 2>/dev/null || true)
[ -n "$acc" ] || acc=$(jq -r '."openai-codex".accountId // empty' ~/.pi/agent/auth.json 2>/dev/null || true)
[ -n "$acc" ] || { echo "no ChatGPT account id found; set CODEX_ACCOUNT_ID" >&2; exit 1; }

b64u() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
# pi decodes the access token as a JWT on every request to read chatgpt_account_id, so the sentinel must
# be JWT-shaped. Unsigned and useless upstream: the proxy replaces the whole value on chatgpt.com.
header=$(printf '{"alg":"none","typ":"JWT"}' | b64u)
payload=$(printf '{"https://api.openai.com/auth":{"chatgpt_account_id":"%s"},"exp":4102444800}' "$acc" | b64u)
sentinel="$header.$payload.sbx-proxy-managed"

mkdir -p "$out"
cat > "$out/spec.yaml" <<EOF
schemaVersion: "2"
kind: sandbox
name: pi-sandbox-codex
displayName: pi (sbx prototype) + Codex subscription
description: pi-sandbox plus ~/.pi/agent/auth.json openai-codex with proxy sentinels; real tokens stay on the host.
sandbox:
  image: docker.io/library/pi-dotnet-sbx:0.4.4
  entrypoint:
    - pi-session
permissions:
  network:
    allow:
      - chatgpt.com
credentials:
  - service: openai
    oauth:
      tokenEndpoint:
        host: auth.openai.com
        path: /oauth/token
      resourceHosts:
        - chatgpt.com
      sentinels:
        accessToken: "$sentinel"
        refreshToken: oai-ort01-sbx-proxy-managed
      credentialFile:
        path: ~/.pi/agent/auth.json
        structure:
          openai-codex:
            type: oauth
            access: "{{.AccessToken}}"
            refresh: "{{.RefreshToken}}"
            expires: "{{.ExpiresAt}}"
            accountId: "$acc"
EOF
echo "wrote $out/spec.yaml"
