#!/bin/bash
# Bumps VERSION and inserts a changelog section.
# Default bumps the two-digit build suffix: 0.72.9 -> 0.72.9.01 -> 0.72.9.02.
# Usage: scripts/bump_version.sh [build|patch|minor|major]
# patch/minor/major change the release line and drop the build suffix; use
# them only when told to move off the held version.
set -euo pipefail
cd "$(dirname "$0")/.."

PART="${1:-build}"
CURRENT="$(cat VERSION)"
IFS='.' read -r MAJOR MINOR PATCH BUILD <<< "$CURRENT"

case "$PART" in
  build)
    if [[ -n "${BUILD:-}" ]]; then
      NEXT=$((10#$BUILD + 1))
    else
      NEXT=1
    fi
    NEW="$(printf '%s.%s.%s.%02d' "$MAJOR" "$MINOR" "$PATCH" "$NEXT")"
    ;;
  patch)
    PATCH=$((PATCH + 1))
    NEW="$MAJOR.$MINOR.$PATCH"
    ;;
  minor)
    MINOR=$((MINOR + 1)); PATCH=0
    NEW="$MAJOR.$MINOR.$PATCH"
    ;;
  major)
    MAJOR=$((MAJOR + 1)); MINOR=0; PATCH=0
    NEW="$MAJOR.$MINOR.$PATCH"
    ;;
  *) echo "usage: $0 [build|patch|minor|major]" >&2; exit 2 ;;
esac

printf '%s\n' "$NEW" > VERSION

python3 - "$NEW" <<'PY'
import datetime
import sys

new_version = sys.argv[1]
today = datetime.date.today().isoformat()
path = "CHANGELOG.md"
with open(path, encoding="utf-8") as handle:
    text = handle.read()

entry = f"\n## v{new_version} — {today}\n### Changed\n- \n"
header = "Format: [Keep a Changelog](https://keepachangelog.com/) · Versioning: SemVer.\n"
marker = "## Unreleased\n"
if marker in text:
    text = text.replace(marker, marker + entry, 1)
elif header in text:
    text = text.replace(header, header + entry, 1)
else:
    text = text.replace("# Changelog\n", "# Changelog\n" + entry, 1)

with open(path, "w", encoding="utf-8") as handle:
    handle.write(text)
PY

echo "Bumped VERSION -> $NEW"
echo "Fill in the new CHANGELOG section, then run scripts/make_app.sh"
