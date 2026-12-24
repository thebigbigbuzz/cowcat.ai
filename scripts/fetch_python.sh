#!/bin/zsh
# Downloads a standalone CPython (python-build-standalone) for the requested
# Mac architecture into .build/python-runtime-<arch> so make_app.sh can embed
# it. Cached per arch; safe to rerun.
#   COWCAT_ARCH=arm64|x86_64   target architecture (default: host arch)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOST_ARCH="$(uname -m)"
ARCH="${COWCAT_ARCH:-$HOST_ARCH}"
# One cache directory per architecture: a single shared .build/python-runtime
# would let an arm64 runtime be embedded into an x86_64 bundle (or vice versa),
# and the app would then fail to launch the dispatcher on the target Mac.
DEST="$ROOT/.build/python-runtime-$ARCH"
if [[ -x "$DEST/python/bin/python3" ]]; then
  echo "python runtime already present: $DEST ($ARCH)"
  exit 0
fi
case "$ARCH" in
  arm64) TRIPLE="aarch64-apple-darwin" ;;
  x86_64) TRIPLE="x86_64-apple-darwin" ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac
mkdir -p "$ROOT/.build"
# Pinned, verified-stable builds first (reproducible); the API is only a
# fallback because GitHub rate-limits anonymous release listings.
CANDIDATES=(
  "20241016/cpython-3.12.7%2B20241016-$TRIPLE-install_only_stripped.tar.gz"
  "20250115/cpython-3.13.1%2B20250115-$TRIPLE-install_only_stripped.tar.gz"
)
URL=""
for cand in "${CANDIDATES[@]}"; do
  u="https://github.com/astral-sh/python-build-standalone/releases/download/$cand"
  if [[ "$(curl -sIL -o /dev/null -w '%{http_code}' --max-time 20 "$u")" == "200" ]]; then
    URL="$u"
    break
  fi
done
if [[ -z "$URL" ]]; then echo "no matching CPython asset found" >&2; exit 1; fi
echo "fetching $URL"
TMP="$(mktemp -d)"
curl -fsSL "$URL" -o "$TMP/python.tar.gz"
tar -xzf "$TMP/python.tar.gz" -C "$TMP"
rm -rf "$DEST"
mkdir -p "$DEST"
mv "$TMP/python" "$DEST/python"
rm -rf "$TMP"
# Trim weight we never need at runtime (tests, GUI toolkits, package managers).
find "$DEST/python/lib" -maxdepth 2 -type d \( -name test -o -name idlelib \
     -o -name tkinter -o -name ensurepip -o -name lib2to3 -o -name pydoc_data \
     -o -name site-packages \) -exec rm -rf {} + 2>/dev/null || true
# The runtime must really be the requested architecture: an arm64 CPython
# inside an x86_64 bundle cannot launch on an Intel Mac.
ACTUAL="$(lipo -archs "$DEST/python/bin/python3" 2>/dev/null || true)"
if [[ "$ACTUAL" != "$ARCH" ]]; then
  echo "fetch_python: $DEST/python/bin/python3 is '$ACTUAL', expected '$ARCH'" >&2
  exit 1
fi
# A cross-arch runtime cannot run on the build host without Rosetta, so the
# import smoke test is only possible when the binary is runnable here.
if [[ "$ARCH" == "$HOST_ARCH" ]] || arch -"$ARCH" /usr/bin/true 2>/dev/null; then
  "$DEST/python/bin/python3" -c "import json, urllib.request, zoneinfo, concurrent.futures; print('runtime ok', __import__('sys').version.split()[0])"
else
  echo "python runtime $DEST ($ARCH) verified by arch; not runnable on this $HOST_ARCH host"
fi
du -sh "$DEST/python"
