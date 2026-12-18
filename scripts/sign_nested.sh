#!/bin/bash
# Deep-sign every Mach-O in an app bundle with Developer ID + hardened runtime +
# timestamp, deepest-first, then seal the bundle. `codesign --deep` does NOT
# recurse into arbitrary Resources trees (e.g. the bundled Python runtime), so
# Apple's notary finds unsigned binaries there; this enumerates and signs them.
set -euo pipefail

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

APP="${1:?usage: sign_nested.sh /path/to/X.app [identity]}"
IDENT="${2:-${DEVELOPER_ID:-$(
  security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application/{print $2; exit}'
)}}"
if [ -z "$IDENT" ]; then
  echo "sign_nested: no 'Developer ID Application' identity in the login keychain." >&2
  exit 2
fi

xattr -cr "$APP" 2>/dev/null || true
MACHOS="$(mktemp)"
find "$APP" -type f -print0 | while IFS= read -r -d '' f; do
  if file "$f" 2>/dev/null | grep -q 'Mach-O'; then printf '%s\0' "$f"; fi
done > "$MACHOS"
python3 - "$MACHOS" "$IDENT" <<'PY'
import subprocess, sys
path, ident = sys.argv[1], sys.argv[2]
files = [x.decode() for x in open(path, 'rb').read().split(b'\0') if x]
files.sort(key=lambda p: p.count('/'), reverse=True)   # deepest first
bad = 0
for f in files:
    r = subprocess.run(['codesign', '--force', '--options', 'runtime',
                        '--timestamp', '--sign', ident, f],
                       capture_output=True, text=True)
    if r.returncode:
        bad += 1
        print('signing failed:', f, '::', (r.stderr or '').strip()[:200], file=sys.stderr)
print('sign_nested: signed %d nested Mach-O binaries' % (len(files) - bad))
sys.exit(1 if bad else 0)
PY
rm -f "$MACHOS"
codesign --force --options runtime --timestamp --sign "$IDENT" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "sign_nested: sealed '$APP' with '$IDENT'"
