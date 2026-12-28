#!/bin/zsh
# Release consistency gate. Run before tagging, and by CI on every push:
#   * every registered test flag runs in CI, unless it needs the network/live
#     LM Studio (the allowlist below), so new selftests cannot be forgotten
#   * CI runs no flag the app no longer registers
#   * VERSION matches the suptitle in CHANGELOG and the dispatcher constants
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
FAIL=0

note() { print -- "release-check: $*"; }
fail() { print -- "release-check: FAIL $*"; FAIL=1; }

APP_VERSION="$(tr -d '[:space:]' < VERSION)"
DISP_VERSION="$(tr -d '[:space:]' < Dispatcher/VERSION)"

# 0. The retired identity must not survive in the release tree, paths, or refs.
if ! python3 scripts/check_project_identity.py; then
  fail "project identity check failed"
fi

# 1. Dispatcher constant must match Dispatcher/VERSION.
CONST=$(grep -oE 'public static let version = "[^"]+"' Sources/CowcatAI/DispatcherClient.swift \
        | head -1 | sed -E 's/.*"([^"]+)"/\1/')
[[ "$CONST" == "$DISP_VERSION" ]] || fail "DispatcherCoreInfo.version ($CONST) != Dispatcher/VERSION ($DISP_VERSION)"

# 1b. Mobile chat: Swift const == Mobile/VERSION == Mobile/wsk.py.
MOBILE_VERSION="$(tr -d '[:space:]' < Mobile/VERSION)"
MCONST=$(grep -oE 'static let version = "[^"]+"' Sources/CowcatAI/MobileSession.swift \
        | head -1 | sed -E 's/.*"([^"]+)"/\1/')
[[ "$MCONST" == "$MOBILE_VERSION" ]] || fail "MobileCoreInfo.version ($MCONST) != Mobile/VERSION ($MOBILE_VERSION)"
grep -qxF "VERSION = \"$MOBILE_VERSION\"" Mobile/wsk.py \
    || fail "Mobile/wsk.py VERSION does not match Mobile/VERSION ($MOBILE_VERSION)"

# 1c. The global LmStudio dispatcher skill snapshot must match Dispatcher/.
if ! ./scripts/sync_dispatcher_skill.sh --check; then
  fail "installed dispatcher skill is out of sync with the repo; run scripts/sync_dispatcher_skill.sh"
fi

# 2. CHANGELOG must document the current app version.
grep -q "^## v$APP_VERSION" CHANGELOG.md || fail "CHANGELOG.md has no '## v$APP_VERSION' entry"

# 2b. User/developer docs must name the current app version (no drift after a
# VERSION bump). Published-release download links intentionally stay on the
# tagged release; only the live version markers move.
for doc in README.md GUIDE.md docs/ROADMAP.md docs/DEVELOPING.md; do
  grep -qF "$APP_VERSION" "$doc" \
    || fail "$doc does not mention the current app version ($APP_VERSION)"
done

# 2c. The shared provider-contract file must exist and carry every key both
# the Python dispatcher and the Swift app consume. Parity with the embedded
# fallbacks is enforced by the dispatcher and Swift test suites.
python3 - "$ROOT/Dispatcher/provider_contracts.json" <<'PY' \
  || fail "Dispatcher/provider_contracts.json is missing required contract keys"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
assert data.get("schema") == 1, "schema"
for key in ("truncated_finish_reasons", "thinking_kwargs_providers"):
    assert isinstance(data.get(key), list) and data[key], key
open_net = data["open_net"]
for key in ("max_completion_tokens_endpoints", "tool_feature_keys",
            "json_feature_keys"):
    assert isinstance(open_net.get(key), list) and open_net[key], key
copilot = data["copilot"]
assert isinstance(copilot["max_completion_tokens"]["contains"], list)
assert isinstance(copilot["max_completion_tokens"]["bare_prefixes"], list)
chat = copilot["chat_stream"]
assert isinstance(chat["stream_options"], bool), "copilot.stream_options"
reasoning = chat["reasoning_effort"]
assert reasoning.get("catalog_capability") is True
assert isinstance(reasoning.get("fallback_bare_prefixes"), list)
assert isinstance(reasoning.get("fallback_contains"), list)
lm = data["lmstudio"]["chat_stream"]
assert isinstance(lm["stream_options"], bool), "lmstudio.stream_options"
assert isinstance(lm["reasoning_effort"], bool), "lmstudio.reasoning_effort"
PY

# 3. Every registered test flag is exercised by CI or explicitly excluded.
APP_FLAGS=$(grep -oE '"--[a-z0-9-]*(test|selftest|ping|state|timeout)"' \
            Sources/CowcatAI/CowcatAIApp.swift | tr -d '"' | sort -u)
CI_FLAGS=$(grep -oE '\-\-[a-z0-9-]+' .github/workflows/ci.yml | sort -u)
# Script-only flags (python tools, not app flags) are not app registrations.
CI_FLAGS=$(printf '%s\n' "$CI_FLAGS" | grep -vE '^--(baseline|root|json|all-refs)$')
# Flags that need a live/networked environment; CI cannot run them.
# --server-launcher-test stops and starts a real LM Studio server via `lms`,
# which a clean runner does not have.
EXCLUDED=(--agent-ping --chat-ping --dispatcher-ping --remote-browser-test
          --research-web-test --ssh-test --ws-state --server-launcher-test)
for flag in ${(f)APP_FLAGS}; do
  if printf '%s\n' "$CI_FLAGS" | grep -qx -- "$flag"; then continue; fi
  if (( ${EXCLUDED[(Ie)$flag]} )); then continue; fi
  fail "test flag $flag is registered but not run by CI (add a step or the exclusion list)"
done
# 4. CI must not reference flags that no longer exist.
for flag in ${(f)CI_FLAGS}; do
  case "$flag" in --version|--all-refs) continue;; esac
  printf '%s\n' "$APP_FLAGS" | grep -qx -- "$flag" || fail "CI runs $flag but the app does not register it"
done

(( FAIL == 0 )) && note "OK - app $APP_VERSION, dispatcher $DISP_VERSION, mobile $MOBILE_VERSION, CI current"
exit $FAIL
