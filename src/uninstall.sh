#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$(id -u)" -eq 0 ]; then
    echo 'Run as your normal user; only pmset uses sudo.' >&2
    exit 1
fi
python3 "$ROOT/src/menu_backend.py" login-off
python3 "$ROOT/src/wake.py" remove
if ! python3 "$ROOT/src/power_schedule.py" remove; then
    echo 'Daily launch agent removed, but power schedule cleanup needs attention. Logs and ownership evidence were preserved.' >&2
    exit 1
fi
