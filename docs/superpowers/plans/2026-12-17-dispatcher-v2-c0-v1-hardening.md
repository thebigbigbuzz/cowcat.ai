# Dispatcher v2 — C0: v1 Critical hardening — Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Land the three v1 Critical correctness fixes that the mesh broker's SSH/idempotency/retry design depends on: atomic queue idempotency, never mutating the signed bundled registry during refresh/probe, and locked + fenced runner recovery. This is plan #1 of the dispatcher v2 workstream; later plans cover B1∥C1, B2a, A1, B2b, B3.

**Architecture:** Three surgical, TDD'd fixes to `Dispatcher/router.py`. Each is independently testable against the existing unittest suite and changes no public tool schema — it hardens the substrate v2's distributed submission protocol relies on.

**Tech Stack:** Python 3 stdlib only (the dispatcher is `sys`/`argparse`/`json`/`subprocess`/`fcntl`/`secrets` — no dependencies).

**Spec:** `docs/superpowers/specs/2026-12-17-dispatcher-v2-mesh-broker-design.md` → §0 ("v1 pre-requisite") and §D (idempotent submission). Review records: `.plans/review-kimi-2026-12-17-dispatcher-v2.md` (found the idempotency race 5/5 and the registry/recovery defects), `.plans/review-report-2026-12-17-dispatcher-v2-current-and-proposal.md`.

## Global Constraints

- Stdlib-only Python; same state-home, `flock`, temp-file+fsync+atomic-rename conventions; never commit `config.json` / `state/` / `*.pyc`.
- All delivery-state and queue mutations continue to go through router commands / existing helpers; never write core JSON directly.
- Preserve v1 guarantees: fail-closed admission, primary exclusion, claim/ack crash-safety, exactly-once durable insertion into a conversation.
- Test commands below run from the repo root: `python3 -m unittest discover -s Dispatcher/tests` (full suite stays green at every commit).
- The bundled/signed `registry.json` at `Dispatcher/registry.json` must be bit-for-bit unchanged after any `refresh`/`probe`/`sync`/`dispatch` run (selftest asserts it).
- Dispatcher/app version sync rules unchanged; version bump happens at feature-workstream merge, not in this hardening plan (unless a C0 merge is needed first — see final task).

## Review Focus

These are the inputs/failure modes the spec implies but no single task's happy-path test exercises; each gets a pinned test in the owning task.

1. **Concurrent same-key submission** — two submitters racing the idempotency check must yield exactly one durable job and one "deduplicated" outcome; never two jobs sharing a key (a paid call must not double-fire). → Task 1.
2. **Refresh/probe against a signed, read-only-in-place registry** — after a refresh with `--update-registry`, and an open-net/cloud probe, the committed `registry.json` bytes are unchanged (no accidental overlay write-back). → Task 2.
3. **Runner restart while a worker is still alive** — recovery must not requeue a running job while its live worker can still commit a result afterward; a job whose worker couldn't be stopped must not be silently re-run. → Task 3.
4. **Runner restart racing a concurrent cancel/update** — startup recovery must not overwrite a cancel/update that lands mid-recovery; recovery holds the same lock as every other mutation. → Task 3.

---

## Task 1: Atomic queue idempotency (check-and-insert in one locked transaction)

**Files:**
- Modify: `Dispatcher/router.py` — `cmd_queue_submit` (the idempotency block ~4840–4860 and the `queue_save` insert ~4909)
- Test: `Dispatcher/tests/test_router.py` — new class `IdempotencyAtomicTest`
- Reference fix context: Kimi review findings "Critical — queue idempotency is not atomic" (`.plans/review-kimi-2026-12-17-dispatcher-v2.md`).

**Interfaces:**
- Consumes: existing `state_lock()` context manager, `queue_all()`, `queue_save(job)`, `_submit_controller(args)`, `load_registry_strict()`, `_write_private()`.
- Produces: changed behavior of `cmd_queue_submit` — the idempotency scan and the insert now run **inside one `with state_lock():` block**, so a unique key yields exactly one job. No signature change.

- [ ] **Step 1: Write the failing concurrency test**

In `Dispatcher/tests/test_router.py` add:

```python
class IdempotencyAtomicTest(unittest.TestCase):
    def test_concurrent_same_key_yields_exactly_one_job(self):
        # ROUTER = absolute path to Dispatcher/router.py (module top, as the existing
        # test harness does); this test uses the suite's temp-home helper to point
        # MODEL_ROUTER_HOME at a throwaway dir.
        with self.temp_home() as _:
            key = "k-" + secrets.token_hex(8)
            submit = ["--model", "models/gemini-flash-latest", "--prompt", "same task",
                      "--idempotency-key", key, "--controller", "ws/test",
                      "--no-start", "--json"]
            def go(_):
                return subprocess.run([sys.executable, ROUTER, "queue", "submit"] + submit,
                                      capture_output=True, text=True)
            with ThreadPoolExecutor(max_workers=6) as ex:
                outs = list(ex.map(go, range(6)))
            created = [o for o in outs if json.loads(o.stdout).get("status") == "queued"]
            dedup = [o for o in outs if json.loads(o.stdout).get("deduplicated") is True]
            self.assertEqual(len(created), 1)   # exactly one created
            self.assertEqual(len(dedup), 5)     # the other five saw the existing key
            listing = subprocess.run([sys.executable, ROUTER, "queue", "list", "--json"],
                                     capture_output=True, text=True)
            jobs = json.loads(listing.stdout)["jobs"]
            matches = [j for j in jobs if j.get("idempotency_key") == key]
            self.assertEqual(len(matches), 1)                  # one durable job for the key
            self.assertIn("ws/test", (matches[0].get("handoff") or {}).get("controller", ""))
```

Note: `temp_home()` is whatever temp-home helper the existing suite already uses for the `HOME`/`MODEL_ROUTER_HOME` overrides (see `HomePathTest`); `ROUTER` is the absolute path to `Dispatcher/router.py`.

- [ ] **Step 2: Run the test to verify it fails**

Run: `python3 -m unittest Dispatcher.tests.test_router.IdempotencyAtomicTest -v`
Expected: FAIL — more than one job created (reproduces the 5/5 race), `len(created) != 1`.

- [ ] **Step 3: Make check-and-insert one locked transaction in `cmd_queue_submit`**

Restructure so the idempotency scan and the `queue_save(job)` insert share one `with state_lock():` block: generate `job_id` and write the prompt/body files **after** the dedupe scan inside that same lock, so a dedup hit returns before any file write and a unique key can never be inserted twice. The body is what a reasonable implementer chooses; the invariant is: *across any interleaving of concurrent submits, at most one durable job exists per `(controller, idempotency_key)`*.

- [ ] **Step 4: Run the test to verify it passes**

Run: `python3 -m unittest Dispatcher.tests.test_router.IdempotencyAtomicTest -v`
Expected: PASS (`len(created)==1`, `len(dedup)==5`, one job with the key).

- [ ] **Step 5: Run the full suite**

Run: `python3 -m unittest discover -s Dispatcher/tests`
Expected: all pass (existing idempotency/dedupe tests still green).

- [ ] **Step 6: Commit**

```bash
git add Dispatcher/router.py Dispatcher/tests/test_router.py
git commit -m "fix(dispatcher): atomic queue idempotency (check+insert under one lock)"
```

---

## Task 2: Never write the signed registry during refresh / probe

**Files:**
- Modify: `Dispatcher/router.py` — `cmd_refresh` (`--update-registry`/`--probe-cloud` paths ~3952–4108) and any other `save_json(REGISTRY_PATH, …)` on the mutable-discovery path
- Test: `Dispatcher/tests/test_router.py` — extend or add `RegistryMutabilityTest`
- Reference: Kimi "Important — registry updates can rewrite the signed app bundle" (`router.py:3736`, `3970`, `4085`).

**Interfaces:**
- Consumes: `REGISTRY_PATH`, `save_json`, `load_json`, the probe helpers `_probe_gemini_model`/`_probe_cloud_model`.
- Produces: behavior — `refresh`/`probe`/`sync_local` never mutate `REGISTRY_PATH`; mutable discoveries land in state overlays (an existing overlay to reuse, or a new `state/mesh_overlay.json` merged at read time, per spec §A "static vs observed").

- [ ] **Step 1: Write the failing test**

`RegistryMutabilityTest.test_refresh_update_registry_does_not_mutate_registry`:
- Snapshot `sha1(open("Dispatcher/registry.json","rb").read())`.
- Invoke `router.py refresh` + `--update-registry` (and `probe-open-net`) in a temp home where refresh can reach the cached gemini list.
- Assert `sha1(REGISTRY_PATH)` is unchanged after each; assert the probe outcome (e.g. retired/removed model IDs) is recorded in a **state file**, not the registry.

- [ ] **Step 2: Run to verify it fails**

Run: `python3 -m unittest Dispatcher.tests.test_router.RegistryMutabilityTest -v`
Expected: FAIL — the registry hash changes (or the discovery is written to `REGISTRY_PATH`).

- [ ] **Step 3: Route mutable discoveries to a state overlay**

Introduce/confirm a single writable `state/mesh_overlay.json` (schema `{version, models: {…}, retired, observed_at}`) and a read-time merge `registry_with_overlay(reg)` so every registry *read* still sees the overlaid models/capabilities/tests but **no code path writes `REGISTRY_PATH`**. Convert the `--update-registry`/`--probe-cloud` writes in `cmd_refresh` (and any `save_json(REGISTRY_PATH,…)` in the probe/sync paths) to write the overlay. Preserve the existing `local_inventory_overlay` merge behavior for local facts.

- [ ] **Step 4: Run to verify it passes**

Run: `python3 -m unittest Dispatcher.tests.test_router.RegistryMutabilityTest -v`
Expected: PASS — registry hash stable; discoveries visible via a registry read.

- [ ] **Step 5: Full suite + registry hash invariant**

Run: `python3 -m unittest discover -s Dispatcher/tests`
Expected: all pass. Then run `refresh`/`dispatch`/`sync-local` and assert the selftest registry-hash check stays green.

- [ ] **Step 6: Commit**

```bash
git add Dispatcher/router.py Dispatcher/tests/test_router.py Dispatcher/state/.gitignore
git commit -m "fix(dispatcher): never mutate signed registry during refresh/probe; overlay observed facts"
```

---

## Task 3: Locked + fenced runner recovery

**Files:**
- Modify: `Dispatcher/router.py` — `cmd_queue_run` startup recovery (the `for job in queue_all(): if status=="running"` block ~5134) and the worker completion path where a fencing token is checked
- Test: `Dispatcher/tests/test_router.py` — `RunnerRecoveryFencingTest`
- Reference: Kimi "Important — runner recovery is neither fully serialized nor fenced."

**Interfaces:**
- Consumes: `state_lock()`, `queue_all()`, `queue_load`, `queue_save`, `queue_terminal`, `_terminate_worker(pid)` (returns success/False), `_queue_delivery_recovery()`.
- Produces: a new helper `_reconcile_running_on_start()` that performs recovery under `state_lock`, and a fencing token (`attempt`/`pid`) on each worker job that the worker completion checks before committing a result.

- [ ] **Step 1: Write the failing tests**

In `RunnerRecoveryFencingTest`:
- `test_recovery_does_not_requeue_when_worker_survives` — seed a `running` job whose `_terminate_worker` returns False (worker can't be stopped); recovery must **not** requeue it for another attempt (terminal-fails or stays fenced), and a later worker commit for the old attempt is discarded.
- `test_recovery_does_not_overwrite_concurrent_cancel` — a cancel that lands during recovery is not lost (recovery honors/keeps the `cancel_requested`/terminal state).

- [ ] **Step 2: Run to verify they fail**

Run: `python3 -m unittest Dispatcher.tests.test_router.RunnerRecoveryFencingTest -v`
Expected: FAIL — requeue happens despite surviving worker; or concurrent cancel overwritten.

- [ ] **Step 3: Extract a locked, fenced `_reconcile_running_on_start()`**

Move the startup recovery into a helper that runs **under `state_lock`**, captures `_terminate_worker`'s return value, and honors a fencing token: only a worker whose `pid`/`attempt` still matches the current job may commit a result; recovery never requeues a `running` job (terminal-path) whose worker could not be stopped. On a surviving-runner case, terminal-fail with a durable `ready` (via `queue_terminal`, already locked) and do not start a replacement attempt until the old worker is demonstrably dead.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `python3 -m unittest Dispatcher.tests.test_router.RunnerRecoveryFencingTest -v`
Expected: PASS.

- [ ] **Step 5: Full suite + fault-injection sanity (rerun the v1 acceptance for restart)**

Run: `python3 -m unittest discover -s Dispatcher/tests`
Expected: all pass (recovery/claim/ack matrix still green).

- [ ] **Step 6: Commit**

```bash
git add Dispatcher/router.py Dispatcher/tests/test_router.py
git commit -m "fix(dispatcher): locked + fenced runner recovery (no requeue under live worker)"
```

---

## Final: Plan close-out

- [ ] Run the full dispatcher suite plus the app-side selftests (`--selftest`, `--dispatcher-log-test`) and `release_check.sh` if a release gate is due; record results.
- [ ] Update the engramory note `.engramory-memory/dispatcher-vision.md` to mark C0 landed and the idempotency/registry/recovery Criticals closed.
- [ ] Confirm the three Criticals are closed so plan #2 (`B1 ∥ C1`) can start.

## Self-review notes (recorded)

- **Spec coverage:** §0's three pre-reqs map 1:1 to Tasks 1–3. §D's idempotent-submission dependency is satisfied by Task 1. "contracts written down" is already the committed spec, not code — no task needed.
- **Proportion:** three surgical tasks; no large code bodies in the plan (interfaces + invariants only). This is the first of several v2 plans.
- **Sequencing:** Tasks 1–3 are independent and each lands green; order is 1→2→3 for dependency clarity (idempotency first, since it is the SSH-retry blocker).
