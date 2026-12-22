#!/bin/zsh
# Builds the distributable installer for the current VERSION into dist/.
#   dist/cowcat.ai-<version>.pkg   installer (places cowcat.ai.app in /Applications)
#   dist/cowcat.ai-<version>.sha256
#   dist/cowcat.ai-<version>.txt   release notes
# Unsigned build: macOS shows an unidentified-developer warning on first open.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION="$(tr -d '[:space:]' < VERSION)"
DIST="$ROOT/dist"
STAGE="$(mktemp -d)"

# Refresh the global LmStudio dispatcher skill snapshot so a release carries the
# same instructions the repo documents (bundle.json hashes keep it drift-checked).
./scripts/sync_dispatcher_skill.sh
trap 'rm -rf "$STAGE"' EXIT

[[ -d cowcat.ai.app ]] || ./scripts/make_app.sh
# Never package a bundle whose version does not match VERSION: the 0.72.10.21 and
# 0.72.10.22 artifacts were built from a stale 0.72.10.19 app this way.
BUILT_VERSION="$(plutil -extract CFBundleShortVersionString raw \
  cowcat.ai.app/Contents/Info.plist 2>/dev/null || true)"
if [[ "$BUILT_VERSION" != "$VERSION" ]]; then
  echo "make_dist: cowcat.ai.app is '$BUILT_VERSION' but VERSION is '$VERSION'" >&2
  echo "make_dist: rebuild it first: ./scripts/make_app.sh" >&2
  exit 1
fi

# Every release artifact re-proves the LM Studio import path. It is the one
# feature that depends on another application's CLI, so it is tested against a
# fake `lms` (healthy, empty, broken link, malformed JSON, failing, wedged)
# rather than against whatever happens to be installed on the build machine.
LMS_REPORT="$(mktemp)"
if ./cowcat.ai.app/Contents/MacOS/cowcat.ai --lmstudio-import-test >"$LMS_REPORT"; then
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("lmstudio import test: %s - %d checks" % (d["status"], len(d["checks"])))' "$LMS_REPORT"
  rm -f "$LMS_REPORT"
else
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("failed:", [k for k, v in d["checks"].items() if not v])' "$LMS_REPORT"
  rm -f "$LMS_REPORT"
  echo "make_dist: LM Studio import test failed" >&2
  exit 1
fi
# Never package/upload an artifact that contains secrets or identifying data.
./scripts/scan_release_privacy.py cowcat.ai.app
mkdir -p "$DIST" "$STAGE/Applications"
cp -R cowcat.ai.app "$STAGE/Applications/"
xattr -cr "$STAGE/Applications/cowcat.ai.app" 2>/dev/null || true

SIGNED="${COWCAT_AI_NOTARIZE:-0}"
DIST_IDENT=""
if [ "$SIGNED" = "1" ]; then
  DIST_IDENT="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'\"' '/Developer ID Application/{print $2; exit}')"
  if [ -z "$DIST_IDENT" ]; then
    echo "make_dist: COWCAT_AI_NOTARIZE=1 but no 'Developer ID Application' identity found." >&2
    exit 1
  fi
  echo "make_dist: signing staged app with Developer ID '$DIST_IDENT'"
  ./scripts/sign_nested.sh "$STAGE/Applications/cowcat.ai.app" "$DIST_IDENT"
  # Signing changes the code identity, so a ticket stapled earlier no longer
  # matches. Notarize THIS copy and staple it, or the shipped app is
  # "Unnotarized Developer ID" and Gatekeeper refuses to verify it.
  NOTARY="${NOTARY_PROFILE:-cowcat.ai-Notary}"
  TMPZIP="$(mktemp -t cowcat.ai-notarize).zip"
  ditto -c -k --sequesterRsrc --keepParent \
        "$STAGE/Applications/cowcat.ai.app" "$TMPZIP"
  echo "make_dist: notarizing staged app via profile '$NOTARY'..."
  xcrun notarytool submit "$TMPZIP" --keychain-profile "$NOTARY" --wait
  xcrun stapler staple "$STAGE/Applications/cowcat.ai.app"
  xcrun stapler validate "$STAGE/Applications/cowcat.ai.app"
  rm -f "$TMPZIP"
  # The first sweep ran before Developer ID signing, so it could not see the
  # release certificate's legal name. Re-scan the exact signed bundle that ships
  # (allow-list the Developer ID name via COWCAT_ALLOWED_SIGNING_IDENTITIES).
  ./scripts/scan_release_privacy.py "$STAGE/Applications/cowcat.ai.app"
fi

PKG_SIGN_ARGS=()
PKG_SIGNED=0
if [ "${COWCAT_AI_NOTARIZE:-0}" = "1" ]; then
  INSTALLER_ID="$(security find-identity -v 2>/dev/null | awk -F'"' '/Developer ID Installer/{print $2; exit}')"
  if [ -n "$INSTALLER_ID" ]; then
    PKG_SIGN_ARGS=(--sign "$INSTALLER_ID")
    PKG_SIGNED=1
  else
    # An unsigned pkg fails Gatekeeper with "Apple could not verify". The app
    # inside is still notarized and stapled, so ship a zip beside it and point
    # people there instead of handing them a package that cannot open.
    echo "make_dist: WARN no 'Developer ID Installer' identity; the .pkg will be unsigned." >&2
    echo "make_dist: WARN shipping cowcat.ai-$VERSION.zip as the install path (the app itself is notarized+stapled)." >&2
  fi
fi
pkgbuild --root "$STAGE" \
         --identifier "ai.cowcat.pkg" \
         --version "$VERSION" \
         --install-location "/" \
         --ownership recommended \
         "${PKG_SIGN_ARGS[@]}" \
         "$DIST/cowcat.ai-$VERSION.pkg"

if [ "$PKG_SIGNED" = "1" ]; then
  # Scan the signed installer too: its Installer certificate is a second
  # Developer ID identity separate from the app's Application certificate.
  ./scripts/scan_release_privacy.py "$DIST/cowcat.ai-$VERSION.pkg"
fi

if [ "$SIGNED" = "1" ] && [ "$PKG_SIGNED" = "1" ]; then
  NOTARY="${NOTARY_PROFILE:-cowcat.ai-Notary}"
  echo "make_dist: notarizing pkg via profile '$NOTARY'..."
  xcrun notarytool submit "$DIST/cowcat.ai-$VERSION.pkg" \
    --keychain-profile "$NOTARY" --wait
  xcrun stapler staple "$DIST/cowcat.ai-$VERSION.pkg"
  echo "make_dist: signed + notarized + stapled."
elif [ "$SIGNED" = "1" ]; then
  # Notarizing an unsigned pkg is rejected by Apple ("The binary is not
  # signed"), so do not pretend: the zip carries the notarized app instead.
  echo "make_dist: pkg not notarized (unsigned); shipping the notarized app as a zip." >&2
fi

if [ "$PKG_SIGNED" = "0" ]; then
  ditto -c -k --sequesterRsrc --keepParent "$STAGE/Applications/cowcat.ai.app" \
        "$DIST/cowcat.ai-$VERSION.zip"
fi

(
  cd "$DIST"
  shasum -a 256 "cowcat.ai-$VERSION.pkg" > "cowcat.ai-$VERSION.sha256"
  # A signed pkg ships alone (no zip). Do not let a failed test abort the
  # script under `set -e` before the checksum file and release notes are written.
  if [ -f "cowcat.ai-$VERSION.zip" ]; then
    shasum -a 256 "cowcat.ai-$VERSION.zip" >> "cowcat.ai-$VERSION.sha256"
  fi
)

{
  echo "cowcat.ai $VERSION"
  echo "dispatcher $(cat Dispatcher/VERSION)"
  echo "built $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  if [ "$PKG_SIGNED" = "1" ]; then
    echo "Install: double-click cowcat.ai-$VERSION.pkg (signed + notarized installer)"
  elif [ "$SIGNED" = "1" ]; then
    echo "Install: unzip cowcat.ai-$VERSION.zip, drag cowcat.ai.app to /Applications (app is notarized + stapled)"
    echo "  The .pkg beside it is UNSIGNED (no Developer ID Installer certificate): Gatekeeper"
    echo "  will say 'Apple could not verify'. Use the zip, or create the installer certificate and rebuild."
  else
    echo "Install: unzip cowcat.ai-$VERSION.zip, drag cowcat.ai.app to /Applications."
    echo "  Signed with the project's stable development identity, NOT notarized: on first"
    echo "  launch use right-click > Open (or System Settings > Privacy & Security > Open Anyway)."
    echo "  The .pkg beside it is UNSIGNED: Gatekeeper will refuse it. Use the zip."
  fi
  echo
  echo "Requirements: Apple silicon, macOS 14+, LM Studio for local/LM Link models."
  echo "Verify: shasum -a 256 -c cowcat.ai-$VERSION.sha256"
} > "$DIST/cowcat.ai-$VERSION.txt"

echo "dist ready:"
ls -lh "$DIST"/cowcat.ai-"$VERSION".*
