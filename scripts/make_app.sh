#!/bin/bash
# Builds cowcat.ai.app (release) with icon, Info.plist and ad-hoc signature.
set -euo pipefail
cd "$(dirname "$0")/.."

# SwiftUI macros need the full Xcode toolchain; CommandLineTools alone fails
# after a clean build with "SwiftUIMacros plugin not found".
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

VERSION="$(cat VERSION 2>/dev/null || echo 0.0.0)"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"

swift build -c release

# Build-time Metal compilation when the toolchain is available.
METALLIB=".build/default.metallib"
./scripts/build_metallib.sh "$METALLIB" || true

APP="cowcat.ai.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/CowcatAI "$APP/Contents/MacOS/cowcat.ai"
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
# or Xcode tools. Fetched once into .build (see scripts/fetch_python.sh).
if [[ ! -x .build/python-runtime/python/bin/python3 ]]; then
  ./scripts/fetch_python.sh
fi
PY_DST="$APP/Contents/Resources/python"
rm -rf "$PY_DST"
cp -R .build/python-runtime/python "$PY_DST"
# Strip code signatures/quarantine from the copied tree; the app bundle is
# signed as a whole afterwards.
find "$PY_DST" -name "*.pyc" -delete 2>/dev/null || true
find "$PY_DST" -name "__pycache__" -type d -prune -exec rm -rf {} + 2>/dev/null || true

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
.build/release/CowcatAI --export-icon "$TMP/icon-1024.png"
mkdir -p "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon-1024.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s*2))
  sips -z $d $d "$TMP/icon-1024.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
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
echo "Built $APP v${VERSION}"
