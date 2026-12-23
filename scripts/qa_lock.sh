#!/bin/zsh
# QA lock harness for cowcat.ai.
#
# Runs the complete verification battery (static checks, Swift selftests,
# Dispatcher + Mobile unit suites, live matrices, release build, bundle
# integrity, performance smoke and the AX-driven UI automation suite) and
# only derives and writes the unlock key when every single step passes.
# Any failure leaves the harness LOCKED: no key file, non-zero exit.
#
# Usage: ./scripts/qa_lock.sh
# Output: dist/qa-lock/unlock-key.txt   (only after a 100% pass)
#         dist/qa-lock/state.json       (locked/unlocked + failing steps)
#         dist/qa-lock/report-<stamp>.md (full logs)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
LOCK_DIR="$ROOT/dist/qa-lock"
REPORT="$LOCK_DIR/report-$STAMP.md"
PASSED_FILE="$LOCK_DIR/passed.txt"
mkdir -p "$LOCK_DIR"
# The key must be earned on every run; never leave a stale one behind.
rm -f "$LOCK_DIR/unlock-key.txt" "$LOCK_DIR/state.json" "$PASSED_FILE"
: > "$PASSED_FILE"

PASSES=0
FAILS=0
TOTAL=0
FAILED_STEPS=()

echo "# cowcat.ai QA lock report — $STAMP" > "$REPORT"
echo "QA lock harness — app $(tr -d '[:space:]' < VERSION) @ $(git rev-parse --short HEAD)"
echo "Report: $REPORT"

run_step() {
  local name="$1"; shift
  TOTAL=$((TOTAL+1))
  local started=$SECONDS
  printf '\n## %s\n\n```\n' "$name" >> "$REPORT"
  if "$@" >> "$REPORT" 2>&1; then
    local dur=$((SECONDS - started))
    printf '```\n\n**PASS** — %s (%ss)\n' "$name" "$dur" >> "$REPORT"
    echo "PASS  $name (${dur}s)"
    printf '%s\n' "$name" >> "$PASSED_FILE"
    PASSES=$((PASSES+1))
  else
    local dur=$((SECONDS - started))
    printf '```\n\n**FAIL** — %s (%ss)\n' "$name" "$dur" >> "$REPORT"
    echo "FAIL  $name (${dur}s)"
    FAILED_STEPS+=("$name")
    FAILS=$((FAILS+1))
  fi
}

# Only kills processes started from the checkout bundle (`$ROOT/cowcat.ai.app`),
# including its dispatcher helpers left behind when the app is killed; the
# installed /Applications copy the user may have open is never touched.
cleanup_checkout_app() {
  local pid cmd
  for pid in $(pgrep -f "$ROOT/cowcat.ai.app/Contents/" 2>/dev/null); do
    cmd="$(ps -p "$pid" -o command= 2>/dev/null)"
    if [[ "$cmd" == "$ROOT/cowcat.ai.app/Contents/"* ]]; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  sleep 1
}

selftests() {
  local flags=(
    --selftest --skills-test --model-server-test --lmstudio-import-test --ui-test --ui-ux-test --data-mining-test --api-tool-test --research-test
    --shelltimeout --mobile-test --web-search-test --agent-context-test
    --ws-switch-test --model-selection-test --dispatch-catalog-test
    --device-policy-test --import-lmstudio-test --import-skills-test --import-skills-cli-test --skills-storage-test --memory-tool-test --memory-approval-test --defaults-migration-test --session-delete-test --always-allow-test
    --dispatcher-log-test --discovery-test --stream-tail-test --cancel-test
  )
  local f failed=0
  for f in "${flags[@]}"; do
    if perl -e 'alarm 180; exec @ARGV' .build/debug/CowcatAI "$f" >/dev/null 2>&1; then
      echo "PASS  selftest $f"
    else
      echo "FAIL  selftest $f"
      failed=1
    fi
  done
  return $failed
}

app_bundle_check() {
  [ -d cowcat.ai.app ] || { echo "missing cowcat.ai.app (run scripts/make_app.sh)"; return 1; }
  ./scripts/scan_release_privacy.py cowcat.ai.app || return 1
  codesign --verify --deep --strict cowcat.ai.app || return 1
  plutil -lint cowcat.ai.app/Contents/Info.plist || return 1
}

performance() {
  local home start elapsed i
  home="$(mktemp -d)"
  cp Dispatcher/router.py Dispatcher/registry.json "$home"/
  printf '{"api_key":"dummy"}\n' > "$home/config.json"
  start=$SECONDS
  for i in $(seq 1 10); do
    ( export MODEL_ROUTER_HOME="$home"; python3 "$home/router.py" dispatch --task "summarize a document" --json >/dev/null ) || { rm -rf "$home"; return 1; }
  done
  elapsed=$((SECONDS - start))
  rm -rf "$home"
  echo "10 dispatch calls: ${elapsed}s (threshold 120s)"
  [ "$elapsed" -le 120 ]
}

ui_automation() {
  cleanup_checkout_app
  local rc=0
  python3 scripts/ui_automation_tests.py || rc=$?
  cleanup_checkout_app
  if [ "$rc" -ne 0 ]; then
    return 1
  fi
  # A skipped suite (no Accessibility permission) exits 0 but must not
  # unlock the harness; require status "ok" and every check true.
  python3 - <<'PY'
import json, sys
try:
    report = json.load(open("dist/ui_automation.json"))
except Exception as exc:
    print("UI report unreadable:", exc)
    sys.exit(1)
checks = report.get("checks") or {}
bad = [name for name, ok in checks.items() if not ok]
if report.get("status") != "ok" or not checks or bad:
    print("UI automation not green: status=%s failed=%s" % (report.get("status"), bad))
    sys.exit(1)
print("UI automation: %d/%d checks passed" % (len(checks), len(checks)))
PY
}

run_step "Release consistency (versions, changelog, CI coverage)" ./scripts/release_check.sh
run_step "Script unit tests (project identity + privacy scanner)" python3 -m unittest scripts/test_check_project_identity.py scripts/test_scan_release_privacy.py
run_step "Swift build (debug)" swift build
run_step "Swift headless selftests (all flags incl. --cancel-test)" selftests
run_step "Dispatcher unit + adversarial bug-search tests" python3 -m unittest discover -s Dispatcher/tests
run_step "Mobile chat unit tests" python3 -m unittest discover -s Mobile/tests
run_step "UI interactable inventory + accessibility/shortcut audit" python3 scripts/ui_interactable_audit.py
run_step "Mock user task matrix (routing permutations + live sample)" python3 scripts/pre_release_matrix.py
run_step "Connector matrix (Gemini, LM Studio local/cloud, open-net, LM Link, SSH)" python3 scripts/connector_matrix.py
run_step "Release app bundle build" ./scripts/make_app.sh
run_step "App bundle privacy sweep + codesign + Info.plist" app_bundle_check
run_step "Performance smoke (10 dispatch calls, <=120s)" performance
run_step "UI automation (AX tree, menus, shortcuts, isolated workspace)" ui_automation

echo
echo "================================"
echo "PASS=$PASSES FAIL=$FAILS TOTAL=$TOTAL"
echo "Report: $REPORT"

if [ "$FAILS" -ne 0 ]; then
  python3 - "$LOCK_DIR" "${FAILED_STEPS[@]}" <<'PY'
import json, sys, time
lock_dir = sys.argv[1]
failed = sys.argv[2:]
json.dump({"schema": 1, "status": "locked", "failed": failed,
           "failed_count": len(failed),
           "generated": time.strftime("%Y-%m-%dT%H:%M:%S")},
          open(lock_dir + "/state.json", "w"), indent=2)
PY
  echo "LOCKED — $FAILS step(s) failed: ${FAILED_STEPS[*]}"
  exit 1
fi

KEY=$(python3 - "$PASSED_FILE" <<'PY'
import hashlib, subprocess, sys
steps = [line.strip() for line in open(sys.argv[1]) if line.strip()]
version = open("VERSION").read().strip()
head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True,
                      text=True).stdout.strip()
material = "|".join(["cowcat.ai-qa-v1", version, head] + steps + ["ALL_PASS"])
print(hashlib.sha256(material.encode()).hexdigest()[:32])
PY
)
cat > "$LOCK_DIR/unlock-key.txt" <<EOF
QA UNLOCK KEY: $KEY
app: $(tr -d '[:space:]' < VERSION)
commit: $(git rev-parse HEAD)
steps: $PASSES/$TOTAL passed
generated: $STAMP
EOF
python3 - "$LOCK_DIR" "$KEY" "$PASSES" "$TOTAL" <<'PY'
import json, subprocess, sys, time
lock_dir, key, passes, total = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
version = open("VERSION").read().strip()
head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True,
                      text=True).stdout.strip()
json.dump({"schema": 1, "status": "unlocked", "key": key,
           "app": version, "commit": head, "steps_passed": passes,
           "steps_total": total,
           "generated": time.strftime("%Y-%m-%dT%H:%M:%S")},
          open(lock_dir + "/state.json", "w"), indent=2)
PY
echo "UNLOCKED — key: $KEY"
echo "Key written: $LOCK_DIR/unlock-key.txt"
exit 0
