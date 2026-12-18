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

# Refresh the global Bionic dispatcher skill snapshot so a release carries the
# same instructions the repo documents (bundle.json hashes keep it drift-checked).
./scripts/sync_dispatcher_skill.sh
trap 'rm -rf "$STAGE"' EXIT

[[ -d cowcat.ai.app ]] || ./scripts/make_app.sh
# Never package/upload an artifact that contains secrets or identifying data.
./scripts/scan_release_privacy.py cowcat.ai.app
mkdir -p "$DIST" "$STAGE/Applications"
cp -R cowcat.ai.app "$STAGE/Applications/"
xattr -cr "$STAGE/Applications/cowcat.ai.app" 2>/dev/null || true

pkgbuild --root "$STAGE" \
         --identifier "ai.cowcat.pkg" \
         --version "$VERSION" \
         --install-location "/" \
         --ownership recommended \
         "$DIST/cowcat.ai-$VERSION.pkg"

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
  echo "  or double-click the pkg (unsigned: right-click, Open, to bypass Gatekeeper)"
  echo
  echo "Requirements: Apple silicon, macOS 14+, LM Studio for local/LM Link models."
  echo "Verify: shasum -a 256 -c cowcat.ai-$VERSION.sha256"
} > "$DIST/cowcat.ai-$VERSION.txt"

echo "dist ready:"
ls -lh "$DIST"/cowcat.ai-"$VERSION".*
