#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/exports/LimitArc.app"
INSTALLED_APP="/Applications/LimitArc.app"
LEGACY_INSTALLED_APP="/Applications/Codex Wake.app"
LEGACY_STAGE_APP=""
PREVIOUS_APP=""
MODE="${1:-}"
LEGACY_BUNDLE_ID=""
if [ "$#" -eq 3 ] && [ "$MODE" = '--install' ] && [ "$2" = '--migrate-legacy-id' ]; then
    LEGACY_BUNDLE_ID="$(python3 -B "$ROOT/src/install_migration.py" validate "$3")"
elif [ "$#" -gt 1 ] || { [ "$MODE" != '' ] && [ "$MODE" != '--build-only' ] && [ "$MODE" != '--install' ]; }; then
    echo 'Usage: ./src/menu.sh [--build-only | --install [--migrate-legacy-id LEGACY_ID]]' >&2
    exit 2
fi
SIGNING_FILE="$ROOT/config/menu-signing.local"
SIGNING_IDENTITY="${LIMITARC_SIGN_IDENTITY:-${LIMITARC_SIGNING_IDENTITY:-}}"
if [ -z "$SIGNING_IDENTITY" ] && [ -f "$SIGNING_FILE" ]; then
    SIGNING_IDENTITY="$(tr -d '[:space:]' < "$SIGNING_FILE")"
    if [ -z "$SIGNING_IDENTITY" ] || [ "$SIGNING_IDENTITY" = '-' ]; then
        echo 'config/menu-signing.local must name an installed code-signing identity.' >&2
        exit 2
    fi
fi
if [ -z "$SIGNING_IDENTITY" ]; then
    SIGNING_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning | awk '
        /"(Apple Development|Developer ID Application): / && !apple { apple = $2 }
        tolower($0) ~ /limitarc|codex wake/ { legacy = $2; legacy_count++ }
        END { if (apple) print apple; else if (legacy_count == 1) print legacy }
    ')"
fi
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
INSTALL_MENU=0
if [ "$MODE" = '--install' ] || { [ "$MODE" != '--build-only' ] && { [ -d "$INSTALLED_APP" ] || [ -d "$LEGACY_INSTALLED_APP" ]; }; }; then
    INSTALL_MENU=1
    for EXISTING in "$INSTALLED_APP" "$LEGACY_INSTALLED_APP"; do
        if [ "$SIGNING_IDENTITY" = '-' ] && [ -d "$EXISTING" ] &&
           [[ $(codesign --display --verbose=2 "$EXISTING" 2>&1) == *$'\nAuthority='* ]]; then
            echo 'The installed app uses a signing certificate. Set config/menu-signing.local before updating it.' >&2
            exit 2
        fi
    done
fi
ICON_SOURCE="$ROOT/assets/LimitArc.png"
ICON_FILE="LimitArc.icns"
BUILD="$ROOT/work/menu-build"
ICONSET="$BUILD/LimitArc.iconset"
IDENTIFIERS="$(python3 -B "$ROOT/src/app_identifiers.py")"
BUNDLE_ID="$(sed -n '1p' <<< "$IDENTIFIERS")"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" "$ROOT/work/swift-cache" "$ICONSET" "$BUILD"
for SIZE in 16 32 128 256 512; do
    sips -s format png -z "$SIZE" "$SIZE" "$ICON_SOURCE" --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
    DOUBLE=$((SIZE * 2))
    sips -s format png -z "$DOUBLE" "$DOUBLE" "$ICON_SOURCE" --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/$ICON_FILE"
mkdir -p "$APP/Contents/Resources/brands"
cp "$ROOT"/assets/brands/*.svg "$APP/Contents/Resources/brands/"
source "$ROOT/src/menu_swift_sources.sh"
cp "$ROOT/src/MenuBar.swift" "$BUILD/main.swift"
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$ROOT/work/swift-cache" "$BUILD/main.swift" \
    "${MENU_SWIFT_SOURCES[@]}" \
    -o "$APP/Contents/MacOS/LimitArc"
AGY_HELPER="$APP/Contents/Helpers/AntigravityWake"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$ROOT/work/swift-cache" \
    "$ROOT/src/GoogleAntigravityQuotaProvider.swift" "$ROOT/src/AntigravityWake.swift" \
    -o "$AGY_HELPER"
# Sign the helper first. Its verified signature gives the certificate's team,
# even when the subject name ends with a personal certificate identifier.
codesign --force --sign "$SIGNING_IDENTITY" "$AGY_HELPER"
SIGNATURE="$(codesign -dv --verbose=2 "$AGY_HELPER" 2>&1)"
TEAM_ID="$(awk -F= '$1=="TeamIdentifier"{print $2}' <<< "$SIGNATURE")"
AUTHORITY="$(sed -n 's/^Authority=//p' <<< "$SIGNATURE" | head -1)"
WIDGET_ID="$BUNDLE_ID.widget"
WIDGET="$APP/Contents/PlugIns/LimitArcWidget.appex"
APP_GROUP=""
rm -rf "$WIDGET"
if [[ "$AUTHORITY" =~ ^(Apple\ Development|Developer\ ID\ Application): ]] && [[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
    APP_GROUP="$TEAM_ID.com.limitarc.shared"
    echo "Widget signing identity: $AUTHORITY (TEAM_ID=$TEAM_ID)"
    mkdir -p "$WIDGET/Contents/MacOS" "$WIDGET/Contents/Resources/brands"
    cp "$APP/Contents/Resources/$ICON_FILE" "$WIDGET/Contents/Resources/"
    cp "$ROOT"/assets/brands/*.svg "$WIDGET/Contents/Resources/brands/"
    compile_limitarc_widget "$WIDGET/Contents/MacOS/LimitArcWidget"
else
    echo '已跳过 WidgetKit 扩展。可在 Xcode 用免费 Apple ID 创建 Apple Development 证书后重新安装。' >&2
fi
python3 -B - "$APP" "$ROOT" "$ICON_FILE" "$BUNDLE_ID" "$WIDGET" "$WIDGET_ID" "$APP_GROUP" "$BUILD" <<'PY'
import pathlib, plistlib, sys
app, root, icon_file, app_id, widget, widget_id, group, build = sys.argv[1:]
sys.path.insert(0, str(pathlib.Path(root) / 'src'))
from app_version import BUILD_NUMBER, VERSION

bundle = pathlib.Path(app)
brand = 'LimitArc'
info = dict(CFBundleExecutable='LimitArc', CFBundleIdentifier=app_id,
            CFBundleDisplayName=brand, CFBundleName=brand, CFBundleDevelopmentRegion='en',
            CFBundlePackageType='APPL',
            CFBundleIconFile=icon_file, LSUIElement=True,
            CFBundleURLTypes=[dict(CFBundleURLName=app_id, CFBundleTypeRole='Viewer', CFBundleURLSchemes=['limitarc'])],
            ProjectRoot=root, PythonPath=sys.executable, CFBundleVersion=BUILD_NUMBER, CFBundleShortVersionString=VERSION)
if group:
    info['LimitArcAppGroup'] = group
    extension = dict(CFBundleExecutable='LimitArcWidget', CFBundleIdentifier=widget_id, CFBundleName='LimitArcWidget',
                     CFBundleDisplayName=brand, CFBundleDevelopmentRegion='en', CFBundlePackageType='XPC!',
                     CFBundleVersion=info['CFBundleVersion'], CFBundleShortVersionString=info['CFBundleShortVersionString'],
                     LSMinimumSystemVersion='14.0', LimitArcAppGroup=group,
                     NSExtension=dict(NSExtensionPointIdentifier='com.apple.widgetkit-extension'))
    (pathlib.Path(widget) / 'Contents/Info.plist').write_bytes(plistlib.dumps(extension))
    groups = {'com.apple.security.application-groups': [group]}
    (pathlib.Path(build) / 'LimitArc.entitlements').write_bytes(plistlib.dumps(groups))
    (pathlib.Path(build) / 'LimitArcWidget.entitlements').write_bytes(
        plistlib.dumps({'com.apple.security.app-sandbox': True, **groups}))
(bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
localization = bundle / 'Contents/Resources/en.lproj'
localization.mkdir(parents=True, exist_ok=True)
localized_names = dict(CFBundleDisplayName=brand, CFBundleName=brand)
(localization / 'InfoPlist.strings').write_bytes(plistlib.dumps(localized_names, fmt=plistlib.FMT_BINARY))
PY
rm -f "$APP/Contents/MacOS/CodexWake" "$APP/Contents/Resources/CodexWake.icns" "$APP/Contents/Resources/CodexWakeStatus.png" \
    "$APP/Contents/Resources/LimitArcStatusTemplate.png" "$APP/Contents/Resources/LimitArcStatusTemplate@2x.png"
if [ "$SIGNING_IDENTITY" = '-' ]; then
    echo 'Building with ad-hoc signing; a changed build may need access to legacy app-private Keychain items.' >&2
fi
if [ -n "$APP_GROUP" ]; then
    codesign --force --sign "$SIGNING_IDENTITY" --entitlements "$BUILD/LimitArcWidget.entitlements" "$WIDGET"
    codesign --force --sign "$SIGNING_IDENTITY" --entitlements "$BUILD/LimitArc.entitlements" "$APP"
    python3 - "$APP" "$WIDGET" "$BUILD" <<'PY'
import pathlib, plistlib, subprocess, sys
app, widget, build = map(pathlib.Path, sys.argv[1:])
for bundle in (app, widget):
    signed = subprocess.check_output(['codesign', '-d', '--entitlements', '-', '--xml', str(bundle)])
    actual = plistlib.loads(signed)
    if actual != plistlib.loads((build / (bundle.stem + '.entitlements')).read_bytes()):
        sys.exit(f'{bundle.name}: unexpected entitlements {actual}')
    print(f'{bundle.name}: {actual}')
PY
else
    codesign --force --sign "$SIGNING_IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP"
if [ "$INSTALL_MENU" = 1 ]; then
    for CANDIDATE in "$INSTALLED_APP" "$LEGACY_INSTALLED_APP"; do
        if [ -e "$CANDIDATE" ]; then
            python3 - "$CANDIDATE" "$ROOT" "$BUNDLE_ID" "$LEGACY_BUNDLE_ID" <<'PY'
import pathlib, plistlib, sys
try:
    info = plistlib.loads((pathlib.Path(sys.argv[1]) / 'Contents/Info.plist').read_bytes())
except (OSError, ValueError, plistlib.InvalidFileException):
    sys.exit('Existing application is not a recognized LimitArc bundle.')
recorded_root = info.get('ProjectRoot')
if info.get('CFBundleIdentifier') not in {identifier for identifier in sys.argv[3:] if identifier} or (
        recorded_root != sys.argv[2] and isinstance(recorded_root, str) and pathlib.Path(recorded_root).exists()):
    sys.exit('Installed app ID or project differs. An older LimitArc ID requires --migrate-legacy-id.')
PY
        fi
    done
    # Stage the complete signed bundle before replacing the installed copy.
    STAGE="$(mktemp -d "$ROOT/work/menu-install.XXXXXX")"
    trap 'rm -rf "$STAGE"' EXIT
    ditto "$APP" "$STAGE/LimitArc.app"
    codesign --verify --deep --strict "$STAGE/LimitArc.app"
    if [ -e "$INSTALLED_APP" ]; then
        PREVIOUS_APP="$STAGE/previous.app"
        mv "$INSTALLED_APP" "$PREVIOUS_APP"
    fi
    if ! mv "$STAGE/LimitArc.app" "$INSTALLED_APP"; then
        if [ -n "$PREVIOUS_APP" ]; then mv "$PREVIOUS_APP" "$INSTALLED_APP"; fi
        exit 1
    fi
    if [ -e "$LEGACY_INSTALLED_APP" ]; then
        LEGACY_STAGE_APP="$STAGE/legacy.app"
        mv "$LEGACY_INSTALLED_APP" "$LEGACY_STAGE_APP"
    fi
    APP="$INSTALLED_APP"
fi
if [ "$MODE" != '--build-only' ]; then
    python3 - "$ROOT/exports/LimitArc.app/Contents/MacOS/LimitArc" \
        "$INSTALLED_APP/Contents/MacOS/LimitArc" \
        "${PREVIOUS_APP:+$PREVIOUS_APP/Contents/MacOS/LimitArc}" \
        "$ROOT/exports/LimitArc.app/Contents/MacOS/CodexWake" "$ROOT/exports/Codex Wake.app/Contents/MacOS/CodexWake" \
        "$INSTALLED_APP/Contents/MacOS/CodexWake" "$LEGACY_INSTALLED_APP/Contents/MacOS/CodexWake" \
        "${PREVIOUS_APP:+$PREVIOUS_APP/Contents/MacOS/CodexWake}" \
        "${LEGACY_STAGE_APP:+$LEGACY_STAGE_APP/Contents/MacOS/CodexWake}" <<'PY'
import os
import signal
import subprocess
import sys
import time

executables = set(sys.argv[1:])
def running():
    listing = subprocess.check_output(['ps', '-axo', 'pid=,comm='], text=True)
    matches = []
    for line in listing.splitlines():
        fields = line.strip().split(None, 1)
        if len(fields) == 2 and fields[1] in executables:
            matches.append(int(fields[0]))
    return matches

for pid in running():
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
for _ in range(50):
    if not running():
        break
    time.sleep(0.1)
else:
    sys.exit('Menu app did not exit; close LimitArc and retry.')
PY
    LAUNCH_ARG=--show-settings
    if [ -n "$LEGACY_BUNDLE_ID" ]; then
        python3 -B "$ROOT/src/install_migration.py" preferences "$LEGACY_BUNDLE_ID"
        LAUNCH_ARG=--wait-for-interaction
    fi
    if ! open "$APP" --args "$LAUNCH_ARG"; then
        echo 'Launch Services failed; starting the compiled menu executable directly.' >&2
        nohup "$APP/Contents/MacOS/LimitArc" "$LAUNCH_ARG" >> "$ROOT/work/menu.log" 2>&1 < /dev/null &
    fi
    if [ -n "$LEGACY_BUNDLE_ID" ]; then
        python3 -B "$ROOT/src/install_migration.py" agents "$LEGACY_BUNDLE_ID" --app "$APP"
    fi
    echo 'LimitArc 已启动，请点击菜单栏图标查看账户和设置。'
fi

if [ "$INSTALL_MENU" = 1 ] && [ -n "$APP_GROUP" ]; then
    INSTALLED_WIDGET="$INSTALLED_APP/Contents/PlugIns/LimitArcWidget.appex"
    registration="$(/usr/bin/pluginkit -m -v -i "$WIDGET_ID")"
    if [[ "$registration" != *"$INSTALLED_WIDGET"* ]]; then
        /usr/bin/pluginkit -a "$INSTALLED_WIDGET"
        registration="$(/usr/bin/pluginkit -m -v -i "$WIDGET_ID")"
    fi
    echo "$registration"
    [[ "$registration" == *"$INSTALLED_WIDGET"* ]] || { echo "Widget registration missing: $WIDGET_ID" >&2; exit 1; }
fi
