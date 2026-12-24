#!/bin/bash
# Builds a drag-to-Applications DMG from the packaged app bundle.
# Usage: [COWCAT_APP=cowcat.ai-<arch>.app] scripts/make_dmg.sh [output.dmg]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(cat VERSION 2>/dev/null || echo 0.0.0)"
APP="${COWCAT_APP:-cowcat.ai.app}"

if [ ! -d "$APP" ]; then
  echo "missing $APP — run scripts/make_app.sh first" >&2
  exit 1
fi

# The binary is the source of truth for the name: a cross-built bundle
# (e.g. x86_64 on an Apple silicon host) does not match `uname -m`.
BIN_ARCHS="$(lipo -archs "$APP/Contents/MacOS/cowcat.ai" 2>/dev/null || true)"
if [ "$(echo "$BIN_ARCHS" | wc -w | tr -d ' ')" = "1" ]; then
  ARCH="$BIN_ARCHS"
else
  ARCH="universal"
fi
OUT="${1:-cowcat.ai-${VERSION}-macOS-${ARCH}.dmg}"
# A release DMG must carry the notarized app, not the repo's development-signed
# bundle (make_dist signs its staged copy). A nested bundle means someone copied
# one app into another; neither ships.
if [ -d "$APP/cowcat.ai.app" ]; then
  echo "make_dmg: $APP contains a nested cowcat.ai.app; remove and copy cleanly" >&2
  exit 1
fi
if [ "${COWCAT_AI_NOTARIZE:-0}" = "1" ]; then
  # awk must consume the whole stream: an early exit closes the pipe under
  # `set -o pipefail` and SIGPIPEs codesign (exit 141).
  IDENT="$(codesign -dv --verbose=2 "$APP" 2>&1 \
    | awk -F': ' '/^Authority=Developer ID Application/ && !seen {print $2; seen=1}')"
  if [ -z "$IDENT" ]; then
    echo "make_dmg: COWCAT_AI_NOTARIZE=1 but $APP is not Developer ID-signed" >&2
    echo "make_dmg: unzip the signed app from dist/cowcat.ai-<version>-<arch>.zip first" >&2
    exit 1
  fi
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/cowcat.ai.app"
# Drag target: install by dropping the app on this symlink.
ln -s /Applications "$STAGE/Applications"

rm -f "$OUT"
diskutil image create from --volumeName "cowcat.ai ${VERSION}" --format UDZO \
  "$STAGE" "$OUT" >/dev/null
echo "Built $OUT"
echo "Verify with: hdiutil verify '$OUT'"
