#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$(id -u)" -eq 0 ]; then
    echo 'Run as your normal user; only pmset uses sudo.' >&2
    exit 1
fi
python3 "$ROOT/src/wake.py" install
if ! python3 "$ROOT/src/power_schedule.py" install; then
    echo 'Power schedule setup failed. The daily launch agent is installed; inspect pmset -g sched and rerun this installer.' >&2
    exit 1
fi
