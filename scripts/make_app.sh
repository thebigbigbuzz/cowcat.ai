#!/bin/bash
# Builds cowcat.ai.app (release) with icon, Info.plist and stable signing.
#   COWCAT_ARCH=arm64|x86_64   target architecture (default: host arch)
#   COWCAT_APP=<path>          output bundle (default: cowcat.ai.app)
set -euo pipefail
cd "$(dirname "$0")/.."

# SwiftUI macros need the full Xcode toolchain; CommandLineTools alone fails
# after a clean build with "SwiftUIMacros plugin not found".
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

VERSION="$(cat VERSION 2>/dev/null || echo 0.0.0)"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"

HOST_ARCH="$(uname -m)"
ARCH="${COWCAT_ARCH:-$HOST_ARCH}"
APP="${COWCAT_APP:-cowcat.ai.app}"

# --arch selects the slice; the macOS SDK can cross-compile x86_64 on Apple
# silicon and arm64 on Intel. Keep the rest of the script on the same path.
swift build -c release --arch "$ARCH"
BIN_DIR="$(swift build -c release --arch "$ARCH" --show-bin-path)"
BIN="$BIN_DIR/CowcatAI"

# Build-time Metal compilation when the toolchain is available.
METALLIB=".build/default.metallib"
./scripts/build_metallib.sh "$METALLIB" || true

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# Keep the previous bundle's icon: a cross-arch build may not be executable on
# this host (no Rosetta), and the icon does not depend on the architecture.
PREV_ICON="$TMP/prev-AppIcon.icns"
if [ -f "$APP/Contents/Resources/AppIcon.icns" ]; then
  cp "$APP/Contents/Resources/AppIcon.icns" "$PREV_ICON"
elif [ -f "cowcat.ai.app/Contents/Resources/AppIcon.icns" ]; then
  cp "cowcat.ai.app/Contents/Resources/AppIcon.icns" "$PREV_ICON"
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/cowcat.ai"
strip -x "$APP/Contents/MacOS/cowcat.ai" 2>/dev/null || true
lipo -info "$APP/Contents/MacOS/cowcat.ai" 2>/dev/null || true

# Dispatcher core ships inside the bundle: the app must not depend on a
# sibling checkout or on a copy installed in a skill folder.
DISPATCHER_DST="$APP/Contents/Resources/Dispatcher"
mkdir -p "$DISPATCHER_DST"
cp Dispatcher/router.py Dispatcher/provider_contracts.json Dispatcher/VERSION \
   Dispatcher/SKILL.md Dispatcher/config.example.json "$DISPATCHER_DST/"
# Distribution copy: drop LM Link device-segmented entries (real device ids).
python3 scripts/sanitize_registry.py Dispatcher/registry.json \
    "$DISPATCHER_DST/registry.json" >/dev/null
mkdir -p "$DISPATCHER_DST/docs"
cp Dispatcher/docs/*.md "$DISPATCHER_DST/docs/" 2>/dev/null || true

# Mobile chat client ships the same way: the app never depends on a copy
# installed in a skill folder, and an app upgrade cannot leave an older one.
MOBILE_DST="$APP/Contents/Resources/Mobile"
mkdir -p "$MOBILE_DST"
cp Mobile/wsk.py Mobile/VERSION "$MOBILE_DST/"

# Legal texts travel with the binary: GPL-2.0 requires the license to accompany
# distributed builds, and the bundled CPython needs its PSF license shipped.
LEGAL_DST="$APP/Contents/Resources/legal"
mkdir -p "$LEGAL_DST"
cp LICENSE "$LEGAL_DST/GPL-2.0.txt"
cp docs/THIRD-PARTY.md "$LEGAL_DST/THIRD-PARTY.md"
cp docs/licenses/PYTHON-3.12.txt "$LEGAL_DST/PYTHON-PSF-2.0.txt"

# Bundled Python runtime: the dispatcher must run on machines without Python
# or Xcode tools. Fetched once per arch into .build (see scripts/fetch_python.sh).
PY_CACHE=".build/python-runtime-$ARCH/python"
if [[ ! -x "$PY_CACHE/bin/python3" ]]; then
  COWCAT_ARCH="$ARCH" ./scripts/fetch_python.sh
fi
PY_DST="$APP/Contents/Resources/python"
rm -rf "$PY_DST"
cp -R "$PY_CACHE" "$PY_DST"
# The bundle must be internally consistent: app binary and bundled CPython
# must both target $ARCH, or the dispatcher cannot launch on the target Mac.
ACTUAL_APP_ARCH="$(lipo -archs "$APP/Contents/MacOS/cowcat.ai" 2>/dev/null || true)"
ACTUAL_PY_ARCH="$(lipo -archs "$PY_DST/bin/python3" 2>/dev/null || true)"
if [ "$ACTUAL_APP_ARCH" != "$ARCH" ] || [ "$ACTUAL_PY_ARCH" != "$ARCH" ]; then
  echo "make_app: architecture mismatch: app='$ACTUAL_APP_ARCH' python='$ACTUAL_PY_ARCH' expected '$ARCH'" >&2
  exit 1
fi
# Strip code signatures/quarantine from the copied tree; the app bundle is
# signed as a whole afterwards.
find "$PY_DST" -name "*.pyc" -delete 2>/dev/null || true
find "$PY_DST" -name "__pycache__" -type d -prune -exec rm -rf {} + 2>/dev/null || true

# Icon export runs the app initializer. Isolate it from real defaults-backed
# migrations and stores so a build cannot hang on (or modify) the user's state.
printf '%s\n' '{"version":1,"excluded_devices":[],"peers":[]}' \
  >"$TMP/icon-device-policy.json"
if env COWCAT_AI_WORKSPACE="$TMP/icon-workspace" \
    COWCAT_AI_MEMORY_ROOT="$TMP/icon-memory" \
    COWCAT_AI_STORAGE_ROOT="$TMP/icon-storage" \
    COWCAT_AI_DEVICE_POLICY="$TMP/icon-device-policy.json" \
    COWCAT_AI_DISABLE_COPILOT=1 \
    "$BIN" -CowcatAIKeychainImportDeclined YES \
    --export-icon "$TMP/icon-1024.png" 2>"$TMP/icon-export.err"; then
  mkdir -p "$TMP/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon-1024.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    d=$((s*2))
    sips -z $d $d "$TMP/icon-1024.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
elif [ -f "$PREV_ICON" ]; then
  echo "make_app: cannot execute the $ARCH build on this $HOST_ARCH host (no Rosetta); reusing previous AppIcon.icns" >&2
  cp "$PREV_ICON" "$APP/Contents/Resources/AppIcon.icns"
else
  echo "make_app: cannot execute the $ARCH build on this $HOST_ARCH host: $(head -1 "$TMP/icon-export.err")" >&2
  echo "make_app: build on an $ARCH Mac or install Rosetta 2 to generate the app icon" >&2
  exit 1
fi
if [ -f "$METALLIB" ]; then
  cp "$METALLIB" "$APP/Contents/Resources/default.metallib"
  echo "metallib: bundled build-time shaders"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>cowcat.ai</string>
  <key>CFBundleDisplayName</key><string>cowcat.ai</string>
  <key>CFBundleIdentifier</key><string>ai.cowcat.app</string>
  <key>CFBundleExecutable</key><string>cowcat.ai</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSHumanReadableCopyright</key>
  <string>© 2026 thebigbigbuzz. GPL-2.0-only.</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>cowcat.ai discovers LM Studio model servers on your local network for research routing.</string>
</dict>
</plist>
PLIST


# Stable code identity so TCC/accessibility grants survive reinstalls. Falls
# back to ad-hoc only if signing setup fails (which re-prompts each rebuild).
if ! ./scripts/sign_app.sh "$APP"; then
    echo "warning: stable signing unavailable; falling back to ad-hoc (TCC grants will not survive rebuilds)" >&2
    codesign --force --deep --sign - "$APP" 2>/dev/null || true
fi
./scripts/scan_release_privacy.py "$APP"
echo "Built $APP v${VERSION} ($ARCH)"
