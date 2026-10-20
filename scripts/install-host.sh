#!/usr/bin/env bash
# Put bare-named entry points on PATH (Herdr resume argv must start with a plain command name).
# Creates ~/.local/bin/sbx-pi-{new,attach,resume}, sbx-{task,done} and sandboxy as symlinks into this checkout. Idempotent.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
bin="${INSTALL_BIN:-$HOME/.local/bin}"
mkdir -p "$bin"
ln -sfn "$here/new-sandbox.sh" "$bin/sbx-pi-new"
ln -sfn "$here/attach.sh" "$bin/sbx-pi-attach"
ln -sfn "$here/resume.sh" "$bin/sbx-pi-resume"
ln -sfn "$here/task.sh" "$bin/sbx-task"
ln -sfn "$here/done.sh" "$bin/sbx-done"
ln -sfn "$here/wizard.sh" "$bin/sandboxy"
case ":$PATH:" in *":$bin:"*) ;; *) echo "warning: $bin is not on PATH" >&2 ;; esac
ls -l "$bin"/sbx-pi-* "$bin"/sbx-task "$bin"/sbx-done "$bin"/sandboxy
