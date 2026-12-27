#!/bin/zsh
# Installs the canonical Dispatcher skill snapshot into the global LmStudio skill
# folder (~/.lmstudio/skills/dispatcher) and records a bundle.json of content
# hashes so the release gate can detect drift.
#
#   ./scripts/sync_dispatcher_skill.sh            install/copy + refresh bundle.json
#   ./scripts/sync_dispatcher_skill.sh --check    verify the installed copy matches Dispatcher/
#
# COWCAT_AI_SKILL_DIR overrides the destination (used by tests to target a temp
# dir without touching the user's real skill folder). The installed copy always
# resolves its canonical home to the app's shared dispatcher home at runtime, so
# install/refresh never touches state or the API key.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Dispatcher"
SKILL_DIR="${COWCAT_AI_SKILL_DIR:-$HOME/.lmstudio/skills/dispatcher}"

FILES=(router.py registry.json provider_contracts.json VERSION SKILL.md config.example.json)

# Hash the canonical Dispatcher/ file set and print an equivalent bundle.json,
# mirroring how the installed copy is expected to look.
make_bundle() {
  local dir="$1"
  python3 - "$dir" <<'PY'
import hashlib, json, os, sys
root = sys.argv[1]
version = open(os.path.join(root, "VERSION"), encoding="utf-8").read().strip()
files = ["router.py", "registry.json", "provider_contracts.json", "VERSION",
         "SKILL.md", "config.example.json"]
files += ["docs/" + n for n in sorted(os.listdir(os.path.join(root, "docs")))
          if n.endswith(".md")]
digests = {}
for rel in files:
    with open(os.path.join(root, rel), "rb") as fh:
        digests[rel] = hashlib.sha256(fh.read()).hexdigest()
print(json.dumps({"dispatcher_version": version, "files": digests},
                 indent=2, sort_keys=True))
PY
}

check() {
  [[ -f "$SKILL_DIR/bundle.json" ]] || { echo "skill-check: no bundle.json at $SKILL_DIR"; return 1; }
  # 1. Every canonical file must be present in the installed copy.
  local f
  for f in "${FILES[@]}"; do
    [[ -f "$SKILL_DIR/$f" ]] || { echo "skill-check: missing $SKILL_DIR/$f"; return 1; }
  done
  for f in "$SRC"/docs/*.md; do
    [[ -f "$SKILL_DIR/docs/${f:t}" ]] || { echo "skill-check: missing $SKILL_DIR/docs/${f:t}"; return 1; }
  done
  # 2. The installed bundle.json must match the canonical one exactly (content
  #    hashes imply a byte-for-byte file match, since we hash the same files).
  local expected actual
  expected="$(make_bundle "$SRC")"
  actual="$(cat "$SKILL_DIR/bundle.json")"
  if [[ "$expected" != "$actual" ]]; then
    echo "skill-check: installed dispatcher skill is out of sync with Dispatcher/"
    echo "  run ./scripts/sync_dispatcher_skill.sh and re-commit"
    return 1
  fi
  echo "skill-check: OK - dispatcher skill matches Dispatcher/ ($(cat Dispatcher/VERSION).x)"
}

if [[ "${1:-}" == "--check" ]]; then
  check
  exit $?
fi

# The directory holds runtime state that is NOT part of the snapshot:
# `config.json` carries this machine's API keys. Removing the tree would
# destroy them, so keep that one file across the reinstall.
PRESERVED_CONFIG=""
if [[ -f "$SKILL_DIR/config.json" ]]; then
  PRESERVED_CONFIG="$(mktemp)"
  cp "$SKILL_DIR/config.json" "$PRESERVED_CONFIG"
fi

rm -rf "$SKILL_DIR"
mkdir -p "$SKILL_DIR/docs"
# Intentional top-level loop (no function scope); zsh's `local` is invalid here.
for f in "${FILES[@]}"; do
  cp "$SRC/$f" "$SKILL_DIR/$f"
done
cp "$SRC"/docs/*.md "$SKILL_DIR/docs/"

if [[ -n "$PRESERVED_CONFIG" ]]; then
  cp "$PRESERVED_CONFIG" "$SKILL_DIR/config.json"
  chmod 600 "$SKILL_DIR/config.json"
  rm -f "$PRESERVED_CONFIG"
fi

make_bundle "$SRC" > "$SKILL_DIR/bundle.json"
echo "dispatcher skill installed -> $SKILL_DIR ($(cat Dispatcher/VERSION), $(wc -c < "$SKILL_DIR/router.py")-byte router)"
check
