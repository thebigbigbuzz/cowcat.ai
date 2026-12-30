#!/bin/zsh
# One-command pre-release capability + bug-search gate for cowcat.ai.
# Runs static/release checks, the privacy sweep, dispatcher + mobile tests,
# a clean Swift build, and every headless selftest. Writes a Markdown report.
# Usage: ./scripts/pre_release_test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
STAMP="$(date +%Y%m%d-%H%M%S)"
REPORT="$ROOT/dist/pre-release-report-$STAMP.md"
mkdir -p "$ROOT/dist"
FAILS=0
PASSES=0

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

run_step() {
  local name="$1"; shift
  printf '\n## %s\n\n```\n' "$name" >> "$REPORT"
  if "$@" >> "$REPORT" 2>&1; then
    printf '```\n\n**PASS** — %s\n' "$name" >> "$REPORT"
    echo "PASS  $name"
    PASSES=$((PASSES+1))
  else
    printf '```\n\n**FAIL** — %s\n' "$name" >> "$REPORT"
    echo "FAIL  $name"
    FAILS=$((FAILS+1))
  fi
}

privacy() {
  if [ ! -d cowcat.ai.app ]; then
    echo "skip: cowcat.ai.app not built"
    return 0
  fi
  ./scripts/scan_release_privacy.py cowcat.ai.app
}

integrity() {
  if [ ! -d cowcat.ai.app ]; then echo "skip: cowcat.ai.app not built"; return 0; fi
  codesign --verify --deep --strict cowcat.ai.app
  plutil -lint cowcat.ai.app/Contents/Info.plist
}

performance() {
  local home start elapsed i
  home="$(mktemp -d)"
  cp Dispatcher/router.py Dispatcher/registry.json \
     Dispatcher/provider_contracts.json "$home"/
  printf '{"api_key":"dummy"}\n' > "$home/config.json"
  start=$(date +%s)
  for i in $(seq 1 10); do
    ( export MODEL_ROUTER_HOME="$home"; python3 "$home/router.py" dispatch --task "summarize a document" --json >/dev/null ) || { rm -rf "$home"; return 1; }
  done
  elapsed=$(( $(date +%s) - start ))
  rm -rf "$home"
  echo "10 dispatch calls: ${elapsed}s (threshold 120s)"
  [ "$elapsed" -le 120 ]
}

selftests() {
  local flags=(
    --selftest --skills-test --model-server-test --lmstudio-import-test --ui-test --ui-ux-test --data-mining-test --api-tool-test --research-test
    --shelltimeout --mobile-test --web-search-test --agent-context-test
    --ws-switch-test --model-selection-test --dispatch-catalog-test
    --device-policy-test --import-lmstudio-test --import-skills-test --import-skills-cli-test --skills-storage-test --memory-tool-test --memory-approval-test --defaults-migration-test --session-delete-test --session-draft-test --always-allow-test
    --dispatcher-log-test --discovery-test --stream-tail-test --cancel-test
  )
  local f failed=0
  for f in "${flags[@]}"; do
    if perl -e 'alarm 150; exec @ARGV' .build/debug/CowcatAI "$f" >>"$REPORT" 2>&1; then
      echo "PASS  selftest $f"
    else
      # Report the flag, and fail the step below, so a broken selftest can no
      # longer be printed as PASS (it used to be counted here and nowhere else).
      echo "FAIL  selftest $f"; failed=1
    fi
  done
  return $failed
}

echo "# cowcat.ai pre-release report — $STAMP" > "$REPORT"
run_step "Release consistency (versions, changelog, CI coverage)" ./scripts/release_check.sh
run_step "Dispatcher skill snapshot matches repo" ./scripts/sync_dispatcher_skill.sh --check
run_step "Installer privacy sweep (keys/PII/device ids)" privacy
run_step "Installer integrity (codesign + Info.plist)" integrity
run_step "Dispatcher unit + adversarial bug-search tests" python3 Dispatcher/tests/run_tests.py
run_step "Mobile chat unit tests" python3 -m unittest discover -s Mobile/tests
run_step "Connector matrix (Gemini, LM Studio local/cloud, open-net, LM Link, SSH)" python3 scripts/connector_matrix.py
run_step "Mock user task matrix (routing permutations + live sample)" python3 scripts/pre_release_matrix.py
run_step "UI interactable inventory + accessibility/shortcut audit" python3 scripts/ui_interactable_audit.py
run_step "UI automation (AX tree, actions, screenshots)" python3 scripts/ui_automation_tests.py
run_step "Performance smoke (10 dispatch calls, <=120s)" performance
run_step "Swift build (debug)" swift build
run_step "Swift build (release)" swift build -c release
run_step "Swift headless selftests" selftests

echo
echo "================================"
echo "PASS=$PASSES FAIL=$FAILS"
echo "Report: $REPORT"
[ "$FAILS" -eq 0 ]
