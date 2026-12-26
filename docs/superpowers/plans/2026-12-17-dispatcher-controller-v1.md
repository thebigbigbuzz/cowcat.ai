# Dispatcher Controller v1 Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Land the v1 increment of the dispatcher controller redesign: durable handoff metadata on queue jobs, crash-safe claim/ack delivery protocol, recovery scanning, and tool-side integration — shipping `notify` + explicit collection only.

**Architecture:** The queue job record is the single canonical state (`job.id` *is* the handoff id; no second store). Delivery state (`waiting→ready→claimed→delivered`) lives on the job and transitions atomically under the existing `state_lock`. Inbox entries and future push events are derived hints, recoverable by scanning canonical terminal jobs. The Swift app claims/acks through router commands only — it never writes core JSON directly.

**Tech Stack:** Python 3 stdlib (core + unittest), Swift/SwiftUI (app bridge + tools), `swift build` with full Xcode toolchain.

**Spec:** `docs/superpowers/specs/2026-12-16-dispatcher-controller-design.md` (v2, revised 2026-12-17 per `.plans/review-report-2026-12-17-dispatcher-controller.md`).

**Scope note:** This plan implements spec build-order stages **1 and 2** plus the stage-A app bug fix. Stages 3 (`inject` advertising), 4 (`push` watcher) and 5 (optional index) get their own plans after v1 is verified in use — each ships working, testable software on its own.

## Global Constraints

- Stdlib-only Python; no new dependencies anywhere.
- State files mode 0600; writes via temp-file + fsync + atomic rename under `state_lock()` (existing conventions).
- Never commit `Dispatcher/config.json`, `Dispatcher/state/`, or `*.pyc`.
- Dispatcher and app version strings must stay in sync (`scripts/bump_version.sh`; selftest asserts equality).
- Token ceilings: rendered `_manifest_prompt` stays ≤ 900 UTF-8 bytes (existing budget test + one new delivery line); `DispatcherTools.usageHint` < 400 chars (existing check). No full JSON manifest is ever injected into prompts.
- Changelog headings use an em dash (`## v0.7.0 — date`).
- Swift builds require `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
- Run `python3 -m unittest discover -s Dispatcher/tests` before every commit that touches the core; run app selftests before commits touching Swift.
- Exit-code contract: 0 ok · 1 IO · 2 quota · 3 task conflict · 6 state unreadable · 7 idempotency conflict. Success JSON to stdout with `"schema": 1`; failures one JSON object on stderr `{"error": KIND, "code": N, "detail": "…"}`.

## Review Focus

Failure modes the spec implies that no single task's happy-path tests would catch:

1. **App crash between claim and ack** → a completion is inserted twice or lost forever. Pinned by Task 3 (lease expiry returns to `ready`; re-claim succeeds) and Task 8 (conversation-side dedup record makes replay an ack-only no-op).
2. **Session switch mid-handoff** → a notice for session A injects into session B of the same workspace. Pinned by Task 8 (controller identity is `<workspace>/<session>`; claim/ack/list are controller-scoped, mismatch = exit 3).
3. **Legacy string batch items after the schema change** → an item silently disappears from results. Pinned by Task 6 (decoder accepts strings and objects; exactly one result line per input item, errors included).
4. **Corrupt job file during recovery scan** → delivered work re-fires ("redelivery storm") or terminal work vanishes silently. Pinned by Task 4 (unreadable job files warn + skip; never treated as undelivered).
5. **A Gemini primary offered `inject` it cannot receive** (injection loop is LM Studio-provider only) → agent picks a mode that never delivers. Pinned by Task 1 (`available_deliveries()` defaults to notify-only unless the app sets consumer flags; provider-compatibility gating lands with stage 3 and must not regress this default).

---

### Task 1: Core — handoff envelope + availability on submission

**Files:**
- Modify: `Dispatcher/router.py` (near `available_deliveries` insertion point before `cmd_dispatch`; `cmd_queue_submit`; `cmd_interact`; argparse section in `main()`)
- Test: `Dispatcher/tests/test_router.py`

**Interfaces:**
- Produces:
  - `available_deliveries(environment=None) -> dict[str, bool]` — `{"notify": True, "inject": <env COWCAT_AI_DELIVERY_INJECT truthy>, "push": <env COWCAT_AI_PUSH_WATCH truthy>}`. Truthy set matches existing `wake_local_enabled()` parsing (`1/true/on/yes`).
  - Queue job gains optional `"handoff"` field: `{"controller": str, "requested_delivery": str, "delivery_state": "waiting", "delivered_via": None, "events": [{"ts": iso, "kind": str, "detail": str}]}`. Absent on non-handoff jobs (backward compatible).
  - CLI: `queue submit` and `interact` gain `--controller ID` (default: workspace label) and `--delivery MODE` (`notify|inject|push`, default `notify`). Requested mode not in `available_deliveries()` → honored as `notify` with an appended event `{"kind": "fallback", "detail": "requested <mode> unavailable"}`.

- [ ] **Step 1: Write the failing tests** — class `HandoffEnvelopeTest`:
  - `test_submit_stores_handoff_envelope`: submit with `--controller ws/sess --delivery notify`; job JSON has `handoff.controller == "ws/sess"`, `requested_delivery == "notify"`, `delivery_state == "waiting"`.
  - `test_unavailable_delivery_falls_back_with_event`: env without flags, `--delivery push` → envelope `requested_delivery == "push"` (immutable) and events contain one `fallback` event; submission still succeeds.
  - `test_available_deliveries_defaults_notify_only`: no env flags → `{"notify": True, "inject": False, "push": False}`; with `COWCAT_AI_PUSH_WATCH=1` → push True.
- [ ] **Step 2: Run tests to verify they fail** — `python3 -m unittest discover -s Dispatcher/tests -v -k HandoffEnvelopeTest`. Expected: FAIL (unknown option / missing key).
- [ ] **Step 3: Implement** — add `available_deliveries()`; extend the two submit paths to build the envelope and validate/fall back before `queue_save`; add argparse options. No behavior change for jobs without `--delivery` beyond storing a default envelope when `--controller` is passed explicitly (keep legacy submits byte-identical: only attach `handoff` when either new flag is present).
- [ ] **Step 4: Run tests to verify they pass** — same command; then full suite `python3 -m unittest discover -s Dispatcher/tests`. Expected: all PASS.
- [ ] **Step 5: Commit** — `git add Dispatcher/router.py Dispatcher/tests/test_router.py && git commit -m "feat(dispatcher): handoff envelope + delivery availability on submission"`

### Task 2: Core — one terminal-transition helper (crash-safe `ready`)

**Files:**
- Modify: `Dispatcher/router.py` (`_queue_update` ~4266; `cmd_queue_cancel` ~4825; restart-exhaustion block in `cmd_queue_run` ~4887-4901)
- Test: `Dispatcher/tests/test_router.py`

**Interfaces:**
- Produces: `queue_terminal(job_id, status, result=None, error=None) -> dict` — under one `state_lock`: loads job, sets terminal `status`/`finished`/`error`/`result`, and **in the same save** for handoff jobs sets `handoff.delivery_state = "ready"` + appends event `{"kind": "ready"}`; then appends the inbox hint (existing derived-hint behavior). All four terminal paths route through it.

- [ ] **Step 1: Write the failing tests** — class `TerminalTransitionTest`:
  - `test_cancel_sets_ready_in_same_save`: handoff job running → cancel → single job file contains `status == "cancelled"` AND `handoff.delivery_state == "ready"`.
  - `test_restart_exhaustion_produces_one_durable_ready_failure` (acceptance #2): a `running` handoff job with `attempts >= max_attempts`; run the runner-restart requeue logic once; assert exactly one terminal save with `status == "failed"` and `delivery_state == "ready"`, and an inbox hint exists.
  - `test_success_and_failure_paths_set_ready`: worker success and definite-failure paths both leave `ready` (reuse existing queue test fixtures).
- [ ] **Step 2: Run to verify fail** — `-k TerminalTransitionTest`. Expected: FAIL (cancel/restart paths don't touch delivery_state).
- [ ] **Step 3: Implement** — extract the terminal branch of `_queue_update` into `queue_terminal()`; refactor `_queue_update`, `cmd_queue_cancel`, and the restart-exhaustion block to call it. The requeue branch (attempts not exhausted) stays as-is but must NOT set delivery state.
- [ ] **Step 4: Run to verify pass** — `-k TerminalTransitionTest`, then full suite. Expected: PASS.
- [ ] **Step 5: Commit** — `git commit -m "fix(dispatcher): single terminal transition sets handoff ready atomically"`

### Task 3: Core — claim/ack with leases and controller scoping

**Files:**
- Modify: `Dispatcher/router.py` (new commands near the queue section; argparse in `main()`)
- Test: `Dispatcher/tests/test_router.py`

**Interfaces:**
- Produces:
  - CLI `queue claim --id JOB [--controller C] [--lease S]` (default lease 120s). Under lock, requires terminal status + handoff job + `delivery_state == "ready"`; sets `"claimed"`, adds `claim_token` (secrets.token_hex(8)) and `claim_expires` (iso), appends event. stdout: `{"schema":1,"id":…,"state":"claimed","token":…,"lease_s":N}`. If `delivery_state == "delivered"` → stdout `{"schema":1,"id":…,"state":"delivered"}`, exit 0 (skip signal). Valid unexpired claim by another consumer, controller mismatch, non-terminal job, or missing handoff → `fail(EXIT_TASK, …)` (exit 3) with distinct kinds: `claim_conflict`, `controller_mismatch`, `not_claimable`.
  - CLI `queue ack --id JOB --token T [--via MODE]` — token must match and lease unexpired → `delivery_state = "delivered"`, `delivered_via = MODE`, event; else `fail(EXIT_TASK, "claim_expired")` (consumer re-claims after expiry).

- [ ] **Step 1: Write the failing tests** — class `ClaimAckTest`:
  - `test_claim_then_ack_roundtrip`; `test_second_claim_conflicts_while_lease_valid` (acceptance #3: exactly one winner); `test_ack_wrong_token_fails_and_expired_claim_returns_to_ready` (manually backdate `claim_expires`, then claim succeeds again — acceptance #4 crash-after-claim); `test_reclaim_delivered_job_returns_skip_signal` (acceptance #8 replay); `test_controller_mismatch_exit_3` (Review Focus #2 core side).
- [ ] **Step 2: Run to verify fail** — `-k ClaimAckTest`. Expected: FAIL (unknown command).
- [ ] **Step 3: Implement** — both commands under `state_lock`, reusing `queue_load`/`queue_save`; expiry comparison uses the same Pacific-time helpers as leases elsewhere. No inbox writes here (hints are Task 4's concern).
- [ ] **Step 4: Run to verify pass** — `-k ClaimAckTest`, then full suite. Expected: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat(dispatcher): claim/ack delivery protocol with leases"`

### Task 4: Core — recovery scan + corrupt-state fail-closed

**Files:**
- Modify: `Dispatcher/router.py` (new `_queue_delivery_recovery()`; call at top of `cmd_queue_run` after lock acquisition and in `cmd_queue_inbox`)
- Test: `Dispatcher/tests/test_router.py`

**Interfaces:**
- Produces: `_queue_delivery_recovery() -> int` — scans canonical jobs; for every terminal handoff job with `delivery_state == "ready"`, ensures an inbox hint exists (append if missing, dedup by `job_id`); returns count repaired. Unreadable/corrupt job files → append to module-level `WARNINGS` (`"queue job <path> unreadable; delivery recovery skipped"`) and skip — never treated as undelivered (acceptance #1/#5/#11, Review Focus #4).

- [ ] **Step 1: Write the failing tests** — class `DeliveryRecoveryTest`:
  - `test_scan_restores_missing_inbox_hint` (delete the inbox row for a ready job; run scan; hint reappears exactly once); `test_corrupt_job_file_warns_and_skips` (write garbage over one job file; scan emits warning via WARNINGS, other jobs still repaired, no exception).
- [ ] **Step 2: Run to verify fail** — `-k DeliveryRecoveryTest`. Expected: FAIL.
- [ ] **Step 3: Implement** — the scan uses `queue_all()` (which already tolerates invalid records) plus a direct per-file readability check for the warning path; wire both call sites.
- [ ] **Step 4: Run to verify pass** — `-k DeliveryRecoveryTest`, then full suite. Expected: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat(dispatcher): delivery recovery scan; corrupt state fails closed"`

### Task 5: Core — idempotency scoping + gate preservation on handoff paths

**Files:**
- Modify: `Dispatcher/router.py` (queue dedupe block ~4728-4737)
- Test: `Dispatcher/tests/test_router.py`

**Interfaces:**
- Consumes: Task 1 envelope (`handoff.controller`).
- Produces: queue idempotency dedupe compares `(idempotency_key, controller)` — a handoff job with controller A no longer dedupes against controller B's same key (acceptance #8); replay for the same controller returns the original job unchanged.

- [ ] **Step 1: Write the failing tests** — class `HandoffGateTest`:
  - `test_same_key_different_controller_not_deduped`; `test_same_key_same_controller_replays_original` (returns existing id, no new envelope mutation); `test_handoff_submit_refuses_primary_model` and `test_handoff_fallback_refuses_primary_as_fallback` (acceptance #10 — set `MODEL_ROUTER_PRIMARY_MODEL`, submit with that model / as fallback → exit 1 `primary_model`); `test_duplicate_work_gate_still_blocks` (interact without explicit model, fingerprint already open in another workspace → exit 3).
- [ ] **Step 2: Run to verify fail** — `-k HandoffGateTest`. Expected: FAIL on the cross-controller case at minimum.
- [ ] **Step 3: Implement** — minimal change to the dedupe comparison; confirm (do not re-implement) existing primary-exclusion and duplicate-gate checks cover the handoff path, adding tests only where they don't.
- [ ] **Step 4: Run to verify pass** — `-k HandoffGateTest`, then full suite. Expected: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat(dispatcher): controller-scoped idempotency; gate tests for handoff paths"`

### Task 6: Swift — delivery parameter + object batch items with per-item errors

**Files:**
- Modify: `Sources/CowcatAI/DispatcherClient.swift` (`RouterClient.interact` signature), `Sources/CowcatAI/DispatcherTools.swift` (spec + execute), `Sources/CowcatAI/SelfTest.swift`
- Test: Swift selftest (`--dispatcher-log-test` pattern) + manual CLI verification

**Interfaces:**
- Consumes: Task 1 CLI flags.
- Produces:
  - `RouterClient.interact(..., delivery: String = "notify", controller: String? = nil)` — passes `--delivery`/`--controller` through.
  - Batch decoder: each `tasks[]` item is a `String` **or** an object with `"prompt"` (required) and optional `"delivery"`. Execution returns exactly one line per input item, in order: success `"<id>:<state>"` (+`":fallback:<mode>"` when the core recorded a fallback event), failure `"error:<index>:<kind>"`. No silent skips.
  - v1 tool schema: single-form `delivery` enum is `["notify"]` (honest availability; inject/push enums land with stages 3-4). Batch object items accept the same enum for forward compatibility.

- [ ] **Step 1: Write the failing selftest checks** — extend the dispatcher tools selftest: mixed batch `["plain string", {"prompt":"obj task","delivery":"notify"}, ""]` → three result lines (the empty item yields an error line, never vanishes); single-form schema enum equals `["notify"]`.
- [ ] **Step 2: Build + run to verify fail** — `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build && .build/debug/CowcatAI --dispatcher-log-test` (or the registered selftest name). Expected: FAIL.
- [ ] **Step 3: Implement** — decoder + per-item result assembly in `DispatcherTools.execute`; parameter passthrough in `RouterClient.interact`; schema enum update. Keep `usageHint` < 400 chars (existing check must stay green).
- [ ] **Step 4: Build + run to verify pass** — same commands; also run `.build/debug/CowcatAI --selftest`. Expected: PASS.
- [ ] **Step 5: Commit** — `git add Sources/CowcatAI && git commit -m "feat(cowcat_ai): per-item delivery on dispatcher_interact batch"`

### Task 7: Swift — result batch wait deadline + handoff metadata in jobs view

**Files:**
- Modify: `Sources/CowcatAI/DispatcherTools.swift`, `Sources/CowcatAI/DispatcherClient.swift` (if a batch-wait helper is needed), `Sources/CowcatAI/SelfTest.swift`
- Test: Swift selftest

**Interfaces:**
- Consumes: Task 2/3 core states.
- Produces: `dispatcher_result {ids:[...], timeout_seconds:N}` polls until **all** ids are terminal or one overall deadline N elapses (never `timeout × ids`). `dispatcher_jobs` compact lines for handoff jobs append delivery state: `"<id>:<status>:<delivery_state>"`.

- [ ] **Step 1: Write the failing selftest checks** — batch wait with two ids and a short deadline returns when both terminal or at deadline (single elapsed window); jobs line format includes delivery state for handoff jobs and omits it otherwise.
- [ ] **Step 2: Build + run to verify fail.** Expected: FAIL.
- [ ] **Step 3: Implement** — loop with one `Date()` deadline; reuse existing `queueGet` per id inside the window.
- [ ] **Step 4: Build + run to verify pass**; also `--selftest`. Expected: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat(cowcat_ai): overall-deadline batch wait; delivery state in jobs view"`

### Task 8: Swift — claim/ack adoption, controller identity, dedup record (fixes the mark-read bug)

**Files:**
- Modify: `Sources/CowcatAI/DispatcherTools.swift` (`pendingNotifications`), `Sources/CowcatAI/ChatModel.swift` (session switch → update identity), `Sources/CowcatAI/DispatcherClient.swift` (new static + env passthrough), new small file `Sources/CowcatAI/DispatcherDeliveryLog.swift`, `Sources/CowcatAI/SelfTest.swift`
- Test: Swift selftest + manual two-session verification

**Interfaces:**
- Consumes: Task 3 claim/ack CLI.
- Produces:
  - `RouterController.identity: String?` — app-generated `<sanitized-workspace>/<session-id>`; ChatModel updates it on session switch and at run start. Passed to the core as `--controller` by every tool submission (Task 6 plumbing).
  - `DispatcherDeliveryLog` — per-controller JSON at `~/Library/Application Support/cowcat.ai/dispatcher-delivery/<sanitized-identity>.json`: bounded list (last 200) of `{handoff_id, generation}` inserted into that conversation; survives app restart.
  - Fixed `pendingNotifications` flow: for each unread notification → if its handoff id is in the delivery log, ack-only skip; else `queue claim --controller <identity>` → build note → **after the model request completes successfully**, append to delivery log and `queue ack`. A failed/cancelled request leaves the claim to expire (no ack), so the notice re-delivers on a later round. The old mark-read-before-request behavior is gone.

- [ ] **Step 1: Write the failing selftest checks** — identity sanitization (`"My WS"/"sess 1"` → `"My_WS/sess_1"` style, no path separators beyond one); delivery-log append/prune/read-roundtrip; `pendingNotifications` unit check that a claimed-but-unacked job is still reported on the next round (simulate by stubbing the router call — follow existing selftest stubbing patterns).
- [ ] **Step 2: Build + run to verify fail.** Expected: FAIL.
- [ ] **Step 3: Implement** — identity static + ChatModel wiring; delivery log file I/O (0600, atomic rename); rework `pendingNotifications` to claim→insert→ack with the dedup short-circuit. Manual verification step: two sessions in one workspace, complete a handoff in session A while session B is active → notice appears only in A's next round (record evidence in the commit message).
- [ ] **Step 4: Build + run to verify pass**; also `--selftest`. Expected: PASS.
- [ ] **Step 5: Commit** — `git add Sources/CowcatAI && git commit -m "fix(cowcat_ai): claim/ack delivery with session-scoped controller; no mark-read loss"`

### Task 9: Version bump, docs, full verification

**Files:**
- Modify: `Dispatcher/VERSION`, `Sources/CowcatAI/DispatcherClient.swift` (`DispatcherCoreInfo.version`), `Dispatcher/CHANGELOG.md`, `Dispatcher/SKILL.md` (command reference + handoff section), `Dispatcher/docs/API.md`, root `CHANGELOG.md` if the app version moves
- Test: full suites

**Interfaces:** Consumes everything above.

- [ ] **Step 1: Bump versions** — run `scripts/bump_version.sh` (or manual edit): dispatcher → **0.7.0**; keep `DispatcherCoreInfo.version` in sync; changelog headings use the em-dash convention (`## v0.7.0 — 2026-12-XX`).
- [ ] **Step 2: Update docs** — SKILL.md command reference gains `queue claim/ack`, `--delivery/--controller` on submit paths, and a short "handoffs" section mirroring the spec's delivery table; API.md documents the new JSON fields and exit codes.
- [ ] **Step 3: Full verification** — `python3 -m unittest discover -s Dispatcher/tests`; `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build`; `.build/debug/CowcatAI --selftest`; confirm the version-sync selftest passes. Expected: all green.
- [ ] **Step 4: Commit** — `git commit -m "release(dispatcher 0.7.0): controller v1 (handoffs, claim/ack delivery)"`

---

## Self-review record

- Spec coverage: stages 1-2 + stage-A bug fix map to Tasks 1-8; versioning/shipping to Task 9. Stages 3-5 explicitly deferred to follow-up plans (scope note). Acceptance tests #1-#5, #8, #10, #11 are pinned by Tasks 2-5/8; #6/#7/#9/#12 partially depend on stages 3-4 and are noted there.
- Type consistency: `available_deliveries`, `queue_terminal`, envelope field names (`requested_delivery`, `delivery_state`, `delivered_via`), CLI kinds (`claim_conflict`, `controller_mismatch`, `not_claimable`, `claim_expired`) are defined once in Tasks 1-3 and referenced unchanged later.
- Proportion: bodies omitted where signatures + tests determine them; no step carries undecided work.
