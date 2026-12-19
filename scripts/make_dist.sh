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
fi

PKG_SIGN_ARGS=()
if [ "${COWCAT_AI_NOTARIZE:-0}" = "1" ]; then
  INSTALLER_ID="$(security find-identity -v 2>/dev/null | awk -F'"' '/Developer ID Installer/{print $2; exit}')"
  if [ -n "$INSTALLER_ID" ]; then
    PKG_SIGN_ARGS=(--sign "$INSTALLER_ID")
  else
    echo "make_dist: WARN no 'Developer ID Installer' identity; the .pkg will be unsigned (notarize/stapling won't add an installer signature)." >&2
  fi
fi
pkgbuild --root "$STAGE" \
         --identifier "ai.cowcat.pkg" \
         --version "$VERSION" \
         --install-location "/" \
         --ownership recommended \
         "${PKG_SIGN_ARGS[@]}" \
         "$DIST/cowcat.ai-$VERSION.pkg"

if [ "$SIGNED" = "1" ]; then
  NOTARY="${NOTARY_PROFILE:-cowcat.ai-Notary}"
  echo "make_dist: notarizing pkg via profile '$NOTARY'..."
  xcrun notarytool submit "$DIST/cowcat.ai-$VERSION.pkg" \
    --keychain-profile "$NOTARY" --wait
  xcrun stapler staple "$DIST/cowcat.ai-$VERSION.pkg"
  echo "make_dist: signed + notarized + stapled."
fi

(
  cd "$DIST"
  shasum -a 256 "cowcat.ai-$VERSION.pkg" > "cowcat.ai-$VERSION.sha256"
)

{
  echo "cowcat.ai $VERSION"
  echo "dispatcher $(cat Dispatcher/VERSION)"
  echo "built $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  echo "Install: sudo installer -pkg cowcat.ai-$VERSION.pkg -target /"
  echo "  or double-click the pkg (signed+notarized with COWCAT_AI_NOTARIZE=1; otherwise right-click, Open to bypass Gatekeeper)"
  echo
  echo "Requirements: Apple silicon, macOS 14+, LM Studio for local/LM Link models."
  echo "Verify: shasum -a 256 -c cowcat.ai-$VERSION.sha256"
} > "$DIST/cowcat.ai-$VERSION.txt"

echo "dist ready:"
ls -lh "$DIST"/cowcat.ai-"$VERSION".*
