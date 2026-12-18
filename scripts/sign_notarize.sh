#!/bin/bash
# Developer ID sign + notarize + staple for cowcat.ai.app (and optional dmg/pkg).
#
# One-time setup (yours, on your Apple Developer account):
#   1. Certificates -> + -> "Developer ID Application" -> download .cer, open it
#      (installs into the login keychain). It appears as:
#          Developer ID Application: <Your Name> (<TEAMID>)
#   2. Store a notarytool keychain profile (App-specific password + Apple ID):
#          xcrun notarytool store-credentials cowcat.ai-Notary \
#            --apple-id YOUR_APPLE_ID@icloud.com \
#            --password app-specific-password \
#            --team-id TEAMID
#      (or use an App Store Connect API key instead:
#         --key path/AuthKey_XXX.p8 --key-id KEYID --issuer ISSUER).
#      Validate immediately with --validate (default).
#
# Usage:
#   ./scripts/sign_notarize.sh /path/to/cowcat.ai.app [signed.dmg|signed.pkg]
# Env overrides: DEVELOPER_ID (exact cert name), NOTARY_PROFILE (default cowcat.ai-Notary)
set -euo pipefail

# Codesign/notarytool want the full Xcode toolchain; CommandLineTools alone can
# trip on the Apple Developer ID chain. Mirror make_app.sh and select Xcode.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

APP="${1:?usage: sign_notarize.sh /path/to/cowcat.ai.app [dmg-or-pkg]}"
PROFILE="${NOTARY_PROFILE:-cowcat.ai-Notary}"
IDENT="${DEVELOPER_ID:-$(
  security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application/{print $2; exit}'
)}"
if [ -z "$IDENT" ]; then
  echo "sign_notarize: no 'Developer ID Application' identity in the login keychain." >&2
  echo "  Create one at developer.apple.com (Certificates -> Developer ID Application)." >&2
  exit 2
fi

echo "sign_notarize: signing '$APP' with '$IDENT'"
"$(dirname "$0")/sign_nested.sh" "$APP" "$IDENT"
echo "sign_notarize: code signature verified."

ART="${2:-$APP}"
# notarytool accepts .zip/.pkg/.dmg, not a bare .app. Zip the signed app for
# submission, then staple the .app (zip/dmg/pkg are stapled only when passed).
SUBMIT="$ART"
ZIPTMP=""
if [[ "$ART" == *.app ]]; then
  ZIPTMP="$(mktemp -d)/$(basename "$ART").zip"
  ditto -c -k --keepParent --sequesterRsrc "$ART" "$ZIPTMP"
  SUBMIT="$ZIPTMP"
fi
echo "sign_notarize: notarizing via profile '$PROFILE'..."
xcrun notarytool submit "$SUBMIT" --keychain-profile "$PROFILE" --wait
echo "sign_notarize: notarization accepted; stapling."
xcrun stapler staple "$ART"
[ -n "$ZIPTMP" ] && rm -rf "$(dirname "$ZIPTMP")"
echo "sign_notarize: stapled."

echo "--- Gatekeeper assessment of ${APP} ---"
xcrun spctl -a -vv --type exec "$APP" 2>&1 | tail -4 || true

echo "sign_notarize: done."
