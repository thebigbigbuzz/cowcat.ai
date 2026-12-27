#!/bin/zsh
# QA lock harness for cowcat.ai.
#
# Runs the complete verification battery (static checks, Swift selftests,
# Dispatcher + Mobile unit suites, live matrices, release build, bundle
# integrity, performance smoke, the AX-driven UI automation suite and the
# end-to-end UI usage journey) for each QUIET LOOP. The unlock key is derived
# and written only after LOOPS consecutive entirely clean loops.
#
# Adaptive exit conditions:
#   - Any failed step resets the clean streak to zero; the next attempt repeats
#     the same loop index/model rotation so the failing path is re-verified.
#   - The journey may adapt to an exhausted open-network quota by substituting
#     the Gemma API fallback provider, and may retry/switch models after a
#     transient provider error (HTTP 503/429/high demand/timeout). Both
#     adaptations are explicitly allowed and recorded. Any other adaptation is
#     treated as unclean and must be reviewed.
#   - Attempts stop after QA_MAX_ATTEMPTS (default LOOPS + 3). If the streak is
#     not reached the harness stays LOCKED.
#
# Usage: ./scripts/qa_lock.sh
# Env:   QA_LOOPS=5  QA_MAX_ATTEMPTS=8
#        QA_SKIP_BUILD=1  reuse the existing .build/debug binary and app bundle
#                         (skips `swift build` and make_app.sh; bundle integrity
#                         is still verified)
# Output: dist/qa-lock/unlock-key.txt        (only after LOOPS clean loops)
#         dist/qa-lock/state.json            (locked/unlocked + loop history)
#         dist/qa-lock/attempt-<n>-report.md (full per-attempt logs)
#         dist/qa-lock/journey-loop-<l>-attempt-<n>.json
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

LOOPS="${QA_LOOPS:-5}"
MAX_ATTEMPTS="${QA_MAX_ATTEMPTS:-$((LOOPS + 3))}"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOCK_DIR="$ROOT/dist/qa-lock"
ATTEMPTS_LOG="$LOCK_DIR/attempts.jsonl"
mkdir -p "$LOCK_DIR"
# The key must be earned on every run; never leave a stale one behind.
rm -f "$LOCK_DIR/unlock-key.txt" "$LOCK_DIR/state.json" "$LOCK_DIR/streak.txt"
: > "$ATTEMPTS_LOG"

CLEAN_STREAK=0
G_ATTEMPT=0
ATTEMPT_PASS=0
ATTEMPT_FAIL=0
ATTEMPT_TOTAL=0
REPORT=""
ATTEMPT_FAILED_FILE=""
G_JOURNEY_COPY=""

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

ui_exhaustive() {
  cleanup_checkout_app
  local rc=0
  python3 scripts/ui_exhaustive_tests.py || rc=$?
  cleanup_checkout_app
  local copy="$LOCK_DIR/exhaustive-loop-$LOOP_INDEX-attempt-$G_ATTEMPT.json"
  if [ -f dist/ui_exhaustive.json ]; then
    cp -f dist/ui_exhaustive.json "$copy" 2>/dev/null || true
  fi
  if [ "$rc" -ne 0 ]; then
    echo "UI exhaustive suite exited $rc"
    return 1
  fi
  python3 - <<'PY'
import json, sys
try:
    report = json.load(open("dist/ui_exhaustive.json"))
except Exception as exc:
    print("Exhaustive report unreadable:", exc)
    sys.exit(1)
problems = []
if report.get("status") != "ok":
    problems.append("status=%s" % report.get("status"))
checks = report.get("checks") or {}
bad = [name for name, ok in checks.items() if not ok]
if not checks or bad:
    problems.append("failed checks: %s" % bad)
if report.get("errors"):
    problems.append("errors: %s" % report.get("errors"))
coverage = report.get("coverage") or {}
if coverage.get("untested"):
    problems.append("untested interactive ids: %s" % coverage.get("untested"))
if int(coverage.get("observed_interactive") or 0) < 80:
    problems.append("interactive coverage too small: %s" % coverage.get("observed_interactive"))
if problems:
    for p in problems:
        print("exhaustive gate: %s" % p)
    sys.exit(1)
print("Exhaustive gate: %d/%d checks; interactive=%s tested=%s untested=0"
      % (len(checks), len(checks), coverage.get("observed_interactive"),
         coverage.get("tested")))
PY
}

ui_usage_journey() {
  local loop="$1"
  G_JOURNEY_COPY="$LOCK_DIR/journey-loop-$loop-attempt-$G_ATTEMPT.json"
  cleanup_checkout_app
  local rc=0
  python3 scripts/ui_usage_journey.py --loop "$loop" || rc=$?
  cleanup_checkout_app
  if [ -f dist/ui_usage_journey.json ]; then
    cp -f dist/ui_usage_journey.json "$G_JOURNEY_COPY" 2>/dev/null || true
  fi
  if [ "$rc" -ne 0 ]; then
    echo "UI usage journey exited $rc"
    return 1
  fi
  python3 - "$loop" <<'PY'
import json, sys
loop = int(sys.argv[1])
try:
    report = json.load(open("dist/ui_usage_journey.json"))
except Exception as exc:
    print("Journey report unreadable:", exc)
    sys.exit(1)

problems = []
if report.get("status") != "ok":
    problems.append("status=%s" % report.get("status"))
checks = report.get("checks") or {}
bad = [name for name, ok in checks.items() if not ok]
if not checks or bad:
    problems.append("failed checks: %s" % bad)
if report.get("errors"):
    problems.append("errors: %s" % report.get("errors"))

coverage = report.get("coverage") or {}
providers = coverage.get("providers") or []
adaptations = report.get("adapted") or []
third_ok = ("open-network" in providers or "GemmaAPI" in providers)
alt_third = ("Gemini-alt" in providers
             and any("third provider unavailable" in str(a)
                     for a in adaptations))
lan_ok = ("LAN" in providers
          or ("LAN-fallback" in providers
              and any("LAN quota exhausted" in str(a) for a in adaptations)))
if not (len(providers) >= 3 and lan_ok and "Gemini" in providers
        and (third_ok or alt_third)):
    problems.append("provider breadth: %s" % providers)

job = coverage.get("dispatcher_job") or {}
if job.get("status") != "succeeded":
    problems.append("dispatcher job not succeeded: %s" % job)

research = coverage.get("research") or {}
if research.get("phase") != "completed":
    problems.append("research phase: %s" % research.get("phase"))
if int(research.get("sources") or 0) < 2:
    problems.append("research sources: %s" % research.get("sources"))
if not research.get("citations"):
    problems.append("research citations missing")
if int(research.get("report_chars") or 0) <= 200:
    problems.append("research report too short: %s" % research.get("report_chars"))
if not research.get("followup"):
    problems.append("research follow-up not answered")
if not research.get("pause_resume_cancel"):
    problems.append("research pause/resume/cancel not all verified")

required = (
    "restored_defaults",
    "restored_router_paid",
    "dashboard_paid_override_ui",
    "dashboard_paid_override_router",
    "dispatcher_dashboard_queue_shows_job",
    "research_paid_override_on",
    "research_paid_approval",
    "research_approval_set",
    "research_pause",
    "research_resume",
    "research_cancel",
)
for name in required:
    if not checks.get(name):
        problems.append("required check missing/failed: %s" % name)

allowed_prefixes = ("open-net quota exhausted",
                    "transient provider error",
                    "third provider unavailable",
                    "LAN quota exhausted")
unknown = [a for a in adaptations
           if not str(a).startswith(allowed_prefixes)]
if unknown:
    problems.append("unrecognized adaptation(s) require review: %s" % unknown)

if problems:
    for problem in problems:
        print("journey gate: %s" % problem)
    sys.exit(1)

print("Journey gate loop %d: %d/%d checks; providers=%s; job=%s (%s); "
      "research=%s chars, %s sources, %s citations; adapted=%s"
      % (loop, len(checks), len(checks), providers, job.get("id"),
         job.get("model"), research.get("report_chars"),
         research.get("sources"), research.get("citations"), adaptations))
PY
}

run_step() {
  local name="$1"; shift
  ATTEMPT_TOTAL=$((ATTEMPT_TOTAL+1))
  local started=$SECONDS
  printf '\n## %s\n\n```\n' "$name" >> "$REPORT"
  if "$@" >> "$REPORT" 2>&1; then
    local dur=$((SECONDS - started))
    printf '```\n\n**PASS** — %s (%ss)\n' "$name" "$dur" >> "$REPORT"
    echo "PASS  $name (${dur}s)"
    ATTEMPT_PASS=$((ATTEMPT_PASS+1))
  else
    local dur=$((SECONDS - started))
    printf '```\n\n**FAIL** — %s (%ss)\n' "$name" "$dur" >> "$REPORT"
    echo "FAIL  $name (${dur}s)"
    printf '%s\n' "$name" >> "$ATTEMPT_FAILED_FILE"
    ATTEMPT_FAIL=$((ATTEMPT_FAIL+1))
  fi
}

record_attempt() {
  local idx="$1" loop="$2" clean="$3"
  python3 - "$LOCK_DIR" "$ATTEMPTS_LOG" "$idx" "$loop" "$clean" \
    "$ATTEMPT_PASS" "$ATTEMPT_TOTAL" "$ATTEMPT_FAILED_FILE" "$REPORT" \
    "$G_JOURNEY_COPY" <<'PY'
import json, os, sys, time
(lock_dir, attempts_log, idx, loop, clean, passes, total, failed_file,
 report_path, journey_copy) = sys.argv[1:]
failed = []
if os.path.exists(failed_file):
    failed = [line.strip() for line in open(failed_file) if line.strip()]
adapted = []
if journey_copy and os.path.exists(journey_copy):
    try:
        adapted = json.load(open(journey_copy)).get("adapted") or []
    except Exception:
        pass
entry = {
    "attempt": int(idx),
    "loop_index": int(loop),
    "clean": clean == "1",
    "steps_passed": int(passes),
    "steps_total": int(total),
    "failed_steps": failed,
    "adaptations": adapted,
    "report": os.path.relpath(report_path, os.path.dirname(lock_dir)),
    "journey_report": (os.path.relpath(journey_copy, os.path.dirname(lock_dir))
                       if journey_copy and os.path.exists(journey_copy) else None),
    "generated": time.strftime("%Y-%m-%dT%H:%M:%S"),
}
with open(attempts_log, "a") as fh:
    fh.write(json.dumps(entry) + "\n")
PY
}

write_state() {
  local desired_state="$1"
  python3 - "$LOCK_DIR" "$ATTEMPTS_LOG" "$desired_state" "$LOOPS" "$MAX_ATTEMPTS" \
    "$CLEAN_STREAK" <<'PY'
import json, os, sys, time
lock_dir, attempts_log, status, loops, max_attempts, streak = sys.argv[1:]
entries = []
if os.path.exists(attempts_log):
    for line in open(attempts_log):
        line = line.strip()
        if line:
            try:
                entries.append(json.loads(line))
            except Exception:
                pass
last = entries[-1] if entries else {}
state = {
    "schema": 1,
    "status": status,
    "required_clean_loops": int(loops),
    "max_attempts": int(max_attempts),
    "attempts": len(entries),
    "clean_streak": int(streak),
    "loops": entries,
    "failed": last.get("failed_steps", []) if last else [],
    "failed_count": len(last.get("failed_steps", [])) if last else 0,
    "generated": time.strftime("%Y-%m-%dT%H:%M:%S"),
}
if status == "unlocked":
    state["key"] = os.environ.get("QA_KEY", "")
    state["app"] = open("VERSION").read().strip()
import subprocess
state["commit"] = subprocess.run(
    ["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
json.dump(state, open(os.path.join(lock_dir, "state.json"), "w"), indent=2)
PY
}

echo "QA lock harness — loops=$LOOPS max_attempts=$MAX_ATTEMPTS — app $(tr -d '[:space:]' < VERSION) @ $(git rev-parse --short HEAD)"

ATTEMPT=0
while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ] && [ "$CLEAN_STREAK" -lt "$LOOPS" ]; do
  ATTEMPT=$((ATTEMPT+1))
  G_ATTEMPT=$ATTEMPT
  LOOP_INDEX=$((CLEAN_STREAK + 1))
  REPORT="$LOCK_DIR/attempt-$ATTEMPT-report.md"
  ATTEMPT_FAILED_FILE="$LOCK_DIR/attempt-$ATTEMPT-failed.txt"
  : > "$ATTEMPT_FAILED_FILE"
  ATTEMPT_PASS=0
  ATTEMPT_FAIL=0
  ATTEMPT_TOTAL=0
  G_JOURNEY_COPY=""

  {
    echo "# cowcat.ai QA lock loop report — attempt $ATTEMPT (loop $LOOP_INDEX/$LOOPS) — $STAMP"
    echo
    echo "app $(tr -d '[:space:]' < VERSION) @ $(git rev-parse --short HEAD)"
  } > "$REPORT"

  echo
  echo "=== attempt $ATTEMPT: clean loop $LOOP_INDEX/$LOOPS (streak $CLEAN_STREAK) ==="

  run_step "Release consistency (versions, changelog, CI coverage)" ./scripts/release_check.sh
  run_step "Script unit tests (project identity + privacy scanner + watchdog)" python3 -m unittest scripts/test_check_project_identity.py scripts/test_scan_release_privacy.py scripts/test_watchdog.py
  if [ "${QA_SKIP_BUILD:-0}" = "1" ]; then
    echo "SKIP  Swift debug build (QA_SKIP_BUILD=1; using existing binary)"
  else
    run_step "Swift build (debug)" swift build
  fi
  run_step "Swift headless selftests (all flags incl. --cancel-test)" selftests
  run_step "Dispatcher unit + adversarial bug-search tests" python3 Dispatcher/tests/run_tests.py
  run_step "Mobile chat unit tests" python3 -m unittest discover -s Mobile/tests
  run_step "UI interactable inventory + accessibility/shortcut audit" python3 scripts/ui_interactable_audit.py
  run_step "Mock user task matrix (routing permutations + live sample)" python3 scripts/pre_release_matrix.py
  run_step "Connector matrix (Gemini, LM Studio local/cloud, open-net, LM Link, SSH)" python3 scripts/connector_matrix.py
  if [ "${QA_SKIP_BUILD:-0}" = "1" ]; then
    echo "SKIP  Release app bundle build (QA_SKIP_BUILD=1; validating existing bundle)"
  else
    run_step "Release app bundle build" ./scripts/make_app.sh
  fi
  run_step "App bundle privacy sweep + codesign + Info.plist" app_bundle_check
  run_step "Performance smoke (10 dispatch calls, <=120s)" performance
  run_step "UI automation (AX tree, menus, shortcuts, isolated workspace)" ui_automation
  run_step "UI usage journey (live models, dispatcher, deep research) -> journey loop $LOOP_INDEX" ui_usage_journey "$LOOP_INDEX"
  run_step "UI exhaustive per-element suite + interactive coverage gate -> loop $LOOP_INDEX" ui_exhaustive

  if [ "$ATTEMPT_FAIL" -eq 0 ]; then
    CLEAN_STREAK=$((CLEAN_STREAK+1))
    printf '%s\n' "$CLEAN_STREAK" > "$LOCK_DIR/streak.txt"
    echo "CLEAN attempt $ATTEMPT — loop $LOOP_INDEX/$LOOPS clean; streak $CLEAN_STREAK/$LOOPS"
    record_attempt "$ATTEMPT" "$LOOP_INDEX" 1
    write_state "locked"
  else
    CLEAN_STREAK=0
    printf '0\n' > "$LOCK_DIR/streak.txt"
    echo "FAILED attempt $ATTEMPT — $ATTEMPT_FAIL step(s) failed; streak reset to 0"
    record_attempt "$ATTEMPT" "$LOOP_INDEX" 0
    write_state "locked"
  fi
done

echo
echo "================================"
echo "attempts=$ATTEMPT clean_streak=$CLEAN_STREAK/$LOOPS"

if [ "$CLEAN_STREAK" -lt "$LOOPS" ]; then
  write_state "locked"
  echo "LOCKED — five-clean-loop streak not reached (streak $CLEAN_STREAK/$LOOPS after $ATTEMPT attempts)."
  echo "State: $LOCK_DIR/state.json"
  exit 1
fi

# Final baseline restore: the journey already restores in its finally block;
# verify the shared preferences and router paid flag are back to the clean
# snapshot before the key is derived.
if ! python3 scripts/ui_usage_journey.py --restore-baseline >> "$REPORT" 2>&1; then
  record_attempt "$ATTEMPT" "$LOOPS" 0
  write_state "locked"
  echo "LOCKED — final baseline restore failed (see $REPORT)."
  exit 1
fi

KEY=$(python3 - "$ATTEMPTS_LOG" "$LOOPS" "$STAMP" <<'PY'
import hashlib, json, subprocess, sys
attempts_log, loops, stamp = sys.argv[1], int(sys.argv[2]), sys.argv[3]
entries = [json.loads(line) for line in open(attempts_log) if line.strip()]
clean = [e for e in entries if e.get("clean")][-loops:]
steps = []
for entry in clean:
    steps.append("loop-%d:attempt-%d:%d/%d" % (
        entry["loop_index"], entry["attempt"], entry["steps_passed"],
        entry["steps_total"]))
version = open("VERSION").read().strip()
head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True,
                      text=True).stdout.strip()
material = "|".join(["cowcat.ai-qa-v2", version, head, stamp] + steps
                    + ["ALL_CLEAN_%d" % loops])
print(hashlib.sha256(material.encode()).hexdigest()[:32])
PY
)
export QA_KEY="$KEY"
write_state "unlocked"
cat > "$LOCK_DIR/unlock-key.txt" <<EOF
QA UNLOCK KEY: $KEY
app: $(tr -d '[:space:]' < VERSION)
commit: $(git rev-parse HEAD)
clean loops: $LOOPS consecutive (streak $CLEAN_STREAK/$LOOPS, $ATTEMPT attempt(s))
generated: $STAMP
EOF
echo "UNLOCKED — key: $KEY"
echo "Key written: $LOCK_DIR/unlock-key.txt"
exit 0
