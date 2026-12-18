#!/bin/bash
# Stable code-signing identity for cowcat.ai.app.
#
# The default build used ad-hoc signing (`codesign --sign -`), whose required
# code identity is the app's cdhash. TCC's Accessibility/other grants are bound
# to that cdhash, so EVERY rebuild changed it and macOS re-prompted for
# approval even though System Settings still listed the app as approved.
#
# This script signs with a persistent self-signed "cowcat.ai Dev" identity kept
# in the login keychain. Its designated requirement is anchored to the stable
# certificate leaf instead of the cdhash, so a grant made once survives
# reinstalls and rebuilds.
set -euo pipefail

APP="${1:?usage: sign_app.sh /path/to/cowcat.ai.app}"
IDENT="cowcat.ai Dev"

# Use the system LibreSSL: homebrew OpenSSL's PKCS12 output is rejected by
# macOS's `security import` ("MAC verification failed"), while LibreSSL's P12
# imports cleanly.
OPENSSL="/usr/bin/openssl"
if [ ! -x "$OPENSSL" ]; then OPENSSL="openssl"; fi

KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# 1) Make sure the identity exists (import only once; reimporting would create
#    duplicate identities).
if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null \
      | grep -q "$IDENT"; then
    echo "sign_app: using existing identity '$IDENT'"
else
    echo "sign_app: creating code-signing identity '$IDENT' in login keychain"
    CERT="$WORK/cowcat.ai-dev.pem"; KEY="$WORK/cowcat.ai-dev-key.pem"; P12="$WORK/cowcat.ai-dev.p12"
    "$OPENSSL" req -x509 -newkey rsa:3072 \
        -keyout "$KEY" -out "$CERT" -days 3650 -nodes \
        -subj "/CN=$IDENT/O=cowcat.ai/OU=cowcat.ai" \
        -addext "basicConstraints=critical,CA:FALSE" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=codeSigning" \
        -addext "subjectKeyIdentifier=hash" >/dev/null 2>&1
    "$OPENSSL" pkcs12 -export -inkey "$KEY" -in "$CERT" -out "$P12" \
        -passout pass:cowcat_ai -name "$IDENT" >/dev/null 2>&1
    # Trust codesign/security as permitted callers so no UI prompt interrupts
    # headless signing.
    security import "$P12" -k "$KEYCHAIN" -P cowcat_ai \
        -T /usr/bin/codesign -T /usr/bin/security >/dev/null
    security add-trusted-cert -d -r trustRoot -k "$KEYCHAIN" "$CERT" >/dev/null 2>&1 \
        || echo "sign_app: note: could not mark cert trusted (non-fatal)"
fi

# 2) Sign the whole tree (deep) so nested code — the bundled Python framework
#    and any helper binaries — is sealed under the same stable identity.
if codesign --force --deep --sign "$IDENT" "$APP" 2>"$WORK/err"; then
    echo "sign_app: signed with stable identity '$IDENT'"
    codesign --verify --verbose=1 "$APP" 2>&1 | tail -2
else
    echo "sign_app: codesign with '$IDENT' failed: $(head -1 "$WORK/err")" >&2
    exit 1
fi
