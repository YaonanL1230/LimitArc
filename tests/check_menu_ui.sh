#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/work/menu-ui-tests"
BUNDLE="$BUILD/MenuUIChecks.app/Contents"
mkdir -p "$BUNDLE/MacOS" "$BUNDLE/Resources/brands" "$ROOT/work/swift-cache"
cp "$ROOT"/assets/brands/*.svg "$BUNDLE/Resources/brands/"
cp "$ROOT/assets/LimitArc.png" "$BUNDLE/Resources/"
python3 -B - "$BUNDLE/Info.plist" "$ROOT/config/identifiers.json" <<'PY'
import json
import pathlib, plistlib, sys
prefix = json.loads(pathlib.Path(sys.argv[2]).read_text())['launchd_prefix']
pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(dict(
    CFBundleExecutable="check-menu-ui", CFBundleIdentifier=f"{prefix}.ui-checks",
    CFBundlePackageType="APPL", CFBundleIconFile="LimitArc.png", LSUIElement=True, LimitArcUITesting=True,
)))
PY
# Reuse the actual UI implementation, replacing only the application event loop.
python3 - "$ROOT" "$BUILD" <<'PY'
from pathlib import Path
import sys
root, build = map(Path, sys.argv[1:])
source = (root / 'src/MenuBar.swift').read_text()
entry = '\nlet app = NSApplication.shared\n'
assert source.count(entry) == 1, 'Menu app entry point changed; update the UI test harness.'
(build / 'main.swift').write_text(source.split(entry)[0] + '\n' + (root / 'tests/menu_ui_checks.swift').read_text())
PY
source "$ROOT/src/menu_swift_sources.sh"
SWIFT_JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
xcrun swiftc -typecheck -parse-as-library -application-extension -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$ROOT/work/swift-cache" -framework WidgetKit -framework SwiftUI -framework AppKit \
    "${WIDGET_SHARED_SOURCES[@]}" "$ROOT/src/Widget/LimitArcWidget.swift" &
PID_WIDGET=$!
xcrun swiftc -j "$SWIFT_JOBS" -module-cache-path "$ROOT/work/swift-cache" "$BUILD/main.swift" \
    "${MENU_SWIFT_SOURCES[@]}" \
    "$ROOT/tests/antigravity_ui_checks.swift" \
    -o "$BUNDLE/MacOS/check-menu-ui" &
PID_UI=$!
COLD_START="$(mktemp -d "$BUILD/cold-start.XXXXXX")"
trap 'rm -r "$COLD_START"' EXIT
mkdir "$COLD_START/home" "$COLD_START/config"
cp -R "$ROOT/src" "$COLD_START/src"
cp "$ROOT/config/defaults.json" "$ROOT/config/identifiers.json" "$COLD_START/config/"
HOME="$COLD_START/home" python3 -B "$COLD_START/src/menu_backend.py" status > "$COLD_START/snapshot.json"
test ! -e "$COLD_START/config/local.json"
wait "$PID_WIDGET"
wait "$PID_UI"
LIMITARC_COLD_START_SNAPSHOT="$COLD_START/snapshot.json" "$BUNDLE/MacOS/check-menu-ui"
