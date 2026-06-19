#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_EXEC="$SCRIPT_DIR/CodexUsage.app/Contents/MacOS/CodexUsage"
LOG_FILE="${TMPDIR:-/tmp}/CodexUsage.log"

if [[ ! -x "$APP_EXEC" ]]; then
  echo "CodexUsage executable was not found:"
  echo "$APP_EXEC"
  read -r -p "Press Enter to close..."
  exit 1
fi

nohup "$APP_EXEC" >"$LOG_FILE" 2>&1 &
echo "Codex Usage started."
echo "Log: $LOG_FILE"
