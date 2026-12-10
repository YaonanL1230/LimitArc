#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> Running Python unit tests"
python3 -B -m unittest discover -s tests -q

echo "==> Running API health checks"
bash "$ROOT/tests/check_api_health.sh"

echo "==> Running pure Swift module checks"
bash "$ROOT/tests/check_modules.sh"

echo "==> Running Antigravity quota/account/wake checks"
bash "$ROOT/tests/check_antigravity_quota.sh"

echo "==> Running menu UI checks"
bash "$ROOT/tests/check_menu_ui.sh"

echo "==> Verifying macOS app build (--build-only)"
bash "$ROOT/src/menu.sh" --build-only

echo "==> All LimitArc checks passed"
