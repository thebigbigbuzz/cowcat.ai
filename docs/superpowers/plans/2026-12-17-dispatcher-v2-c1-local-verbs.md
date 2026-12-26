# Dispatcher v2 — C1: local requirements-first verbs — Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the local agent-control verbs defined in the v2 spec's §C ("job verbs") to the Python core: a `schedule`/hold verb (exposing the existing `run_after`), an explicit `privacy` domain (`this-device | trusted-LAN | wan-allowed`), a formalized `priority` cost-ladder override gated by the hard safety gates, and a stdin/file path for large `interact` payloads so argv is not the transport. This is plan #2 of the v2 sequence; **B1 (Gemini tool transport, Swift)** is plan #3 and carries the app-side `dispatcher_interact` schema wiring.

**Architecture:** Four independent Python-core tasks on `Dispatcher/router.py` + tests, all TDD and fully verifiable in this harness (`python3 -m unittest discover -s Dispatcher/tests`). No Swift, no schema change in this plan (B1 wires the model-facing schema). Each task preserves v1 guarantees (fail-closed admission, primary refusal, idempotency, priority queue-jump) and backward compatibility (`private_only`, `policy private`, `priority high` still work).

**Tech Stack:** Python 3 stdlib only.

**Spec:** `docs/superpowers/specs/2026-12-17-dispatcher-v2-mesh-broker-design.md` §C. Plan #1 (C0, merged) landed the atomic-idempotency / signed-registry / fenced-recovery prerequisites this relies on.

## Global Constraints

- Stdlib-only Python; same state-home, flock, temp+fsync+atomic-rename conventions; never commit `config.json`/`state/`/`*.pyc`.
- **No public CLI family changes** beyond the new per-command flags; no new ID space; the job record stays canonical (schedule is `run_after` on the job, privacy/priority are dispatch-selection inputs).
- Preserve backward compatibility: `private_only`, `--policy private`, and `--priority high` keep their meaning; `privacy` domain is additive.
- Hard safety gates are unchanged and never relaxed: billing/`gemini_paid_gate`, duplicate-work refusal, primary exclusion, quota fail-closed.
- Priority honors `run_after`: a `priority` job is still a *future* job if scheduled — queue-jump applies only to runs whose `run_after` has arrived.
- Tests run from repo root: `python3 -m unittest discover -s Dispatcher/tests` stays green at every commit.

## Review Focus

Inputs/failure modes the spec implies that no single task's happy-path test exercises; each gets a pinned test in the owning task.

1. **A scheduled/hold job must not be claimed before its time** — `run_after` in the future → stays queued until then, even under a running worker and competing `priority` jobs. → Task 1.
2. **`privacy: this-device`/`trusted-LAN` must actually stop WAN egress** — dispatch must reject gemini/open-net/cloud candidates, and a `--model` escape-hatch override must not silently route a private job off-device. → Task 2.
3. **`priority` must lift the cost ladder but never breach a hard gate** — a priority job may use a paid/gated rung only when billing is on and gates pass; priority must never bypass billing, duplicate-work, or primary refusion. → Task 3.
4. **Large `interact` payloads must not break on argv limits** — a multi-hundred-KB prompt must round-trip via stdin/file, not `Argument list too long`. → Task 4.

---

## Task 1: `schedule` (hold / run-at) on the queue + interact

**Files:**
- Modify: `Dispatcher/router.py` — `cmd_queue_submit` (argparse + job `run_after`), `cmd_interact` (pass-through), and `_queue_claim` validation only if needed (it already honors `run_after`).
- Test: `Dispatcher/tests/test_router.py` — new class `ScheduleVerbTest`.

**Interfaces:**
- Consumes: existing `run_after` field + `_queue_claim` (`ready = run_after <= now`), `now_iso`, `queue submit` job writer (must stay a caller of the idempotent single-lock path from C0).
- Produces: `cmd_queue_submit --run-after <ISO>` (and a `--schedule run_now|run_later|at:<ISO>` convenience mapping to `run_after`), `cmd_interact --schedule` passthrough. Later tasks reuse `run_after` unchanged.

- [ ] **Step 1: Write the failing tests**

```python
class ScheduleVerbTest(unittest.TestCase):  # extends the RouterTest harness pattern
    def test_hold_job_is_not_claimed_before_run_after(self):
        # queue submit --schedule at:<now+30s via a run_after in the future>
        # then _queue_claim() -> None (nothing actionable), status stays queued;
        # set run_after to the past -> _queue_claim() returns the job.
    def test_run_later_sets_future_run_after(self):
        # --schedule run_later -> job["run_after"] > now
    def test_invalid_schedule_rejected(self):
        # --schedule nonsense / malformed ISO -> exit != 0, no job created,
        #   stderr carries a structured error
```

Use the existing `RouterTest` temp-home + `run_router` conventions; drive `_queue_claim` via a subprocess `queue run --idle-timeout 0` OR call the module's `_queue_claim` in-process (matching `RunnerRecoveryFencingTest._load_router`), whichever asserts "not claimed, then claimed after time passes" most directly. Prefer an in-process import so the test can mutate `run_after` deterministically.

- [ ] **Step 2: Run to verify they fail**

Run: `python3 -m unittest discover -s Dispatcher/tests -k ScheduleVerbTest -v`
Expected: FAIL/ERROR — `--schedule` not accepted (argparse error) or `run_after` unset.

- [ ] **Step 3: Implement `--run-after`/`--schedule` in `cmd_queue_submit` + passthrough in `cmd_interact`**

Add `--run-after ISO` (overrides default `now`) and `--schedule run_now|run_later|at:ISO`. Define `_resolve_run_after(schedule, run_after) -> ISO`: `run_now`/None → now; `run_later` → now (hold semantics = caller re-arms, but for a first-class verb default to now and let `at:`/`--run-after` hold); `at:<ISO>`/`--run-after` → validate with `_parse_aware`-style parsing, reject malformed (fail with a structured `queue` error). Set `job["run_after"]` accordingly inside the existing C0 idempotent submit path. `cmd_interact` threads `--schedule` into the `queue submit` argv. `_queue_claim` already honors `run_after` — verify no change is needed (if it re-arms or ignores, fix there).

- [ ] **Step 4: Run tests to verify pass**

Run: `python3 -m unittest discover -s Dispatcher/tests -k ScheduleVerbTest -v`
Expected: PASS.

- [ ] **Step 5: Full suite**

Run: `python3 -m unittest discover -s Dispatcher/tests`
Expected: all pass.

- [ ] **Step 6: Commit**

```bash
git add Dispatcher/router.py Dispatcher/tests/test_router.py
git commit -m "feat(dispatcher): schedule/hold verb (run_after first-class: run_now|run_later|at:ISO)"
```

---

## Task 2: `privacy` domain (`this-device | trusted-LAN | wan-allowed`) in dispatch + interact

**Files:**
- Modify: `Dispatcher/router.py` — `cmd_dispatch` (candidate filter), `cmd_interact` (arg + passthrough), plus the `dispatch` argparse.
- Test: `Dispatcher/tests/test_router.py` — new class `PrivacyDomainTest`.

**Interfaces:**
- Consumes: the current `private_only` filter (`if private_only and privacy != "local": rejected`), provider iteration order, model `privacy` field (`local`/`hosted`/...).
- Produces: `--privacy this-device|trusted-LAN|wan-allowed` on `dispatch`/`interact`; a `_privacy_domain_allows(provider, model, domain)` predicate; `private_only`/`policy private` map to `this-device` for backward compat.

- [ ] **Step 1: Write the failing tests**

```python
class PrivacyDomainTest(unittest.TestCase):
    def test_this_device_rejects_wan(self):
        # dispatch --privacy this-device --task ... -> gemini/open-net/lmstudio-cloud
        # candidates are rejected (result["rejected"] contains them / primary is local)
    def test_trusted_lan_rejects_wan(self):
        # --privacy trusted-LAN -> WAN providers rejected (same as this-device
        #   until LAN peers exist in A1); result["primary"] is local
    def test_wan_allowed_is_baseline(self):
        # --privacy wan-allowed (default) -> gemini candidate present (as today)
    def test_private_only_alias_maps_to_this_device(self):
        # --private-only behaves as --privacy this-device; --policy private too
    def test_escape_hatch_model_cannot_bypass_privacy(self):
        # --privacy this-device --model cloud:... -> rejected (primary_model-style
        #   hard fail), not silently routed off-device
```

Use the `RouterTest` harness (`run_router("dispatch", "--task", ..., "--privacy", ..., "--json")`) with the fixture registry; assert via `rejected`/`primary` in the JSON result.

- [ ] **Step 2: Run to verify they fail**

Run: `python3 -m unittest discover -s Dispatcher/tests -k PrivacyDomainTest -v`
Expected: FAIL — `--privacy` unknown, or `this-device` does not reject cloud.

- [ ] **Step 3: Implement the privacy-domain filter + alias**

Add `privacy_domain = getattr(args, "privacy", "wan-allowed")`; when `--private-only`/`--policy private`, force `this-device`. Define the allow predicate: `this-device` → `provider == "lmstudio-local"` (self); `trusted-LAN` → `provider in ("lmstudio-local",)` until A1 adds LAN-peer pools, then also peer pools; `wan-allowed` → all. Apply it in `cmd_dispatch`'s candidate loop alongside the existing `private_only` check (reject WAN providers by domain). In `cmd_interact`, thread `--privacy` into the `dispatch` subprocess argv; and add a hard refusal when `--model` conflicts with a non-`wan-allowed` domain (a `--model` escape hatch must not route a private job off-device) — reuse the `_is_primary`/refusal patterns, new error kind e.g. `privacy_domain`.

- [ ] **Step 4: Run tests to verify pass**

Run: `python3 -m unittest discover -s Dispatcher/tests -k PrivacyDomainTest -v`
Expected: PASS.

- [ ] **Step 5: Full suite**

Run: `python3 -m unittest discover -s Dispatcher/tests`
Expected: all pass.

- [ ] **Step 6: Commit**

```bash
git add Dispatcher/router.py Dispatcher/tests/test_router.py
git commit -m "feat(dispatcher): explicit privacy domain (this-device|trusted-LAN|wan-allowed); private_only aliases"
```

---

## Task 3: `priority` cost-ladder override with hard-gate guard

**Files:**
- Modify: `Dispatcher/router.py` — `cmd_dispatch` (paid/gated gemini ladder trigger), `_queue_claim` ordering (already sorts `high` first) — confirm/formalize.
- Test: `Dispatcher/tests/test_router.py` — new class `PriorityOverrideTest`.

**Interfaces:**
- Consumes: existing `--priority normal|high`, the `billing_active` gate and `gemini_paid_gate`/approval-topic checks, duplicate-work refusal, primary exclusion, `_queue_claim`'s `(priority, created)` sort.
- Produces: confirmed/tested semantics — `priority=high` may select a paid/gated gemini rung ONLY when billing + approval gates pass; queue-jump (`high` sorts before `normal`) only among jobs whose `run_after` has arrived; no gate bypass.

- [ ] **Step 1: Write the failing tests**

```python
class PriorityOverrideTest(unittest.TestCase):
    def test_priority_admits_paid_rung_with_billing(self):
        # dispatch --priority high with registry billing_active=true + a paid
        #   gemini approved (approval poll) -> a paid/gated candidate is primary
    def test_priority_does_not_bypass_billing_gate(self):
        # billing_active=false -> paid/gated gemini still rejected even at high
    def test_priority_does_not_bypass_duplicate_or_primary(self):
        # identical in-flight task elsewhere -> duplicate_blocked=true even at high;
        # --model=primary -> refused (primary_model) even at high
    def test_priority_respects_run_after(self):
        # a high-priority scheduled (run_after future) job is NOT claimed before
        #   a normal-priority ready job
```

Use `RouterTest` (+ `set_registry(**{"billing_active": True})` where needed) and an in-process `_queue_claim` for the scheduling case.

- [ ] **Step 2: Run to verify they fail**

Run: `python3 -m unittest discover -s Dispatcher/tests -k PriorityOverrideTest -v`
Expected: FAIL — one or more gate/scheduling semantics not honored (e.g. priority bypasses billing, or overrides run_after).

- [ ] **Step 3: Formalize priority cost-ladder + gate guard**

In `cmd_dispatch`, keep the existing ladder but make the priority override explicit and test-pinned: a `priority` job may use a `paid`/`gated` gemini rung only when `billing_active` AND (for gated) the approval poll passes; every hard gate (billing, duplicate-work, primary-exclusion, quota) is evaluated identically regardless of priority. In `_queue_claim`, keep the `(priority, created)` sort and verify it does not re-order across `run_after` (a future job stays un-claimable). Fix only where a test proves the current code violates these.

- [ ] **Step 4: Run tests to verify pass**

Run: `python3 -m unittest discover -s Dispatcher/tests -k PriorityOverrideTest -v`
Expected: PASS.

- [ ] **Step 5: Full suite**

Run: `python3 -m unittest discover -s Dispatcher/tests`
Expected: all pass.

- [ ] **Step 6: Commit**

```bash
git add Dispatcher/router.py Dispatcher/tests/test_router.py
git commit -m "feat(dispatcher): priority cost-ladder override with hard-gate guard + run_after ordering"
```

---

## Task 4: stdin/file transport for large `interact` payloads (no argv)

**Files:**
- Modify: `Dispatcher/router.py` — `cmd_interact` (route large `--prompt` to a body/prompt file or a `--prompt-stdin` mode) and the `queue submit` body path it already supports.
- Test: `Dispatcher/tests/test_router.py` — new class `InteractLargePayloadTest`.

**Interfaces:**
- Consumes: `queue submit --prompt-file/--body-file` (already writes to `QUEUE_BODIES_DIR`), `worker_env`, the C0 idempotent submit path.
- Produces: a large-payload path in `cmd_interact` that never places the prompt in argv (writes a temp prompt file / reads stdin), preserving the exact same job + handoff + `poll` payload.

- [ ] **Step 1: Write the failing test**

```python
class InteractLargePayloadTest(unittest.TestCase):
    def test_large_prompt_round_trips_without_argv(self):
        # a ~300 KB prompt via interact (no --model, --no-start) queues a job
        # whose prompt_file exists and whose worker can read the full text;
        # exit 0, no "Argument list too long".
    def test_prompt_stdin_mode(self):
        # --prompt-stdin reads the payload from stdin (not argv)
```

Use `RouterTest`; drive `cmd_interact` (subprocess) with a large prompt and assert the queued job's `prompt_file` exists and the file contains the full text (read via `queue get --json` or the job record).

- [ ] **Step 2: Run to verify it fails**

Run: `python3 -m unittest discover -s Dispatcher/tests -k InteractLargePayloadTest -v`
Expected: FAIL/ERROR — argv transport chokes on the large payload, or no stdin mode.

- [ ] **Step 3: Implement stdin/file path in `cmd_interact`**

When the prompt exceeds a threshold (or `--prompt-stdin` is set), write the prompt to a temp prompt file and pass `--prompt-file` to `queue submit` instead of `--prompt <text>` (or read stdin). Keep the emitted JSON payload (`interaction_id`, `handoff`, `poll`) identical. Guard against partial reads (write temp under the queue bodies dir; the C0 idempotent path stays the only submit writer).

- [ ] **Step 4: Run test to verify pass**

Run: `python3 -m unittest discover -s Dispatcher/tests -k InteractLargePayloadTest -v`
Expected: PASS.

- [ ] **Step 5: Full suite**

Run: `python3 -m unittest discover -s Dispatcher/tests`
Expected: all pass. (`--selftest`/`--dispatcher-log-test` untouched.)

- [ ] **Step 6: Commit**

```bash
git add Dispatcher/router.py Dispatcher/tests/test_router.py
git commit -m "feat(dispatcher): stdin/file transport for large interact payloads (no argv)"
```

---

## Plan close-out

- [ ] Full `python3 -m unittest discover -s Dispatcher/tests` green; record count.
- [ ] Update `.engramory-memory/dispatcher-vision.md` C1 status (4 tasks landed on branch).
- [ ] Note B1 (Gemini tool transport + Swift `dispatcher_interact` schema wiring) is plan #3.

## Self-review notes (recorded)

- **Spec coverage:** §C's four verbs map 1:1 to Tasks 1–4 (schedule→1, privacy→2, priority→3, stdin→4). Swift schema wiring is deliberately deferred to B1 (plan #3) per the B1∥C1 parallel split and because it needs the app-build verification loop.
- **Proportion:** four focused tasks; no large bodies — interfaces + invariants only. Test-first for every behavior change.
- **Sequencing:** Tasks 1–4 are independent and each lands green; order is by dependency weight (schedule simplest first).
