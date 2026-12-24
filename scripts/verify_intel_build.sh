#!/bin/bash
# Cross-compiles the app for Intel (x86_64) without packaging, so CI on an
# Apple silicon runner catches source-level breakage in the Intel build.
# Running the selftests on the Intel binary needs an Intel Mac (or Rosetta 2).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

swift build -c release --arch x86_64
BIN_DIR="$(swift build -c release --arch x86_64 --show-bin-path)"
ARCHS="$(lipo -archs "$BIN_DIR/CowcatAI")"
echo "verify_intel_build: $BIN_DIR/CowcatAI ($ARCHS)"
[ "$ARCHS" = "x86_64" ]
