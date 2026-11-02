#!/usr/bin/env bash
set -euo pipefail

APP_PATH="/Applications/PulseBar.app"

if [[ ! -d "$APP_PATH" ]]; then
    echo "PulseBar is not installed at $APP_PATH" >&2
    echo "Run ./scripts/package_app.sh first." >&2
    exit 1
fi

# Quit normally so buffered history is saved; a kill loses up to 60 seconds of it.
if pgrep -x PulseBar >/dev/null; then
    osascript -e 'tell application id "com.local.pulsebar" to quit' 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x PulseBar >/dev/null || break
        sleep 0.5
    done
    pkill -x PulseBar 2>/dev/null || true
    sleep 1
fi
open "$APP_PATH"
