#!/usr/bin/env bash
# Register the current Herdr pane as pi-in-sandbox <name> with a resume command, so a Herdr server
# restart (or host reboot) re-runs `sbx-pi-resume <name>` in this pane.
# With --follow <pid>, keep running until <pid> exits and republish Herdr's own screen-detected state:
# a reported state overrides screen detection, and pi inside the VM can't report (nor should it get
# Herdr's socket, which controls every host pane).
# Only acts inside a Herdr pane. Usage: herdr-report.sh <name> [--follow <pid>]
set -euo pipefail

name=${1:?usage: herdr-report.sh <name> [--follow <pid>]}
[ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ] || exit 0
herdr=${HERDR_BIN_PATH:-herdr}
command -v sbx-pi-resume >/dev/null || { echo "sbx-pi-resume not on PATH; run scripts/install-host.sh" >&2; exit 1; }

# --seq must increase across restarts, so it is derived from the clock.
seq_base=$(( $(date +%s) * 1000 ))
n=0
report() {
  n=$((n + 1))
  "$herdr" pane report-agent "$HERDR_PANE_ID" --source "user:sbx-pi" --agent pi \
    --state "$1" --seq $((seq_base + n)) -- sbx-pi-resume "$name" >/dev/null
}

report idle
[ "${2:-}" = "--follow" ] || exit 0
pid=${3:?--follow needs a pid}

last=idle
while kill -0 "$pid" 2>/dev/null; do
  sleep 2
  state=$("$herdr" agent explain "$HERDR_PANE_ID" --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state",""))' 2>/dev/null || true)
  case "$state" in
    idle|working|blocked|done) [ "$state" != "$last" ] && report "$state" && last=$state ;;
  esac
done
