# Wake Local Models Before Dispatch — Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Before any dispatch action, the dispatcher ensures the LM Studio server answers so local and LM Link models are visible and JIT-loadable; cowcat.ai exposes a "Wake local models" switch, on by default, that controls it.

**Architecture:** `wake_local()` in `router.py` probes `/v1/models`, starts the `lms` server when down, re-probes, and caches the outcome per process. It is called at the top of `dispatch`, `interact`, `queue run`, and `openai-call` for `local:`/`cloud:` models. cowcat.ai stores the preference in `RouterControlSettings` and passes `COWCAT_AI_WAKE_LOCAL_MODELS` in every dispatcher subprocess environment.

**Tech Stack:** stdlib Python, SwiftUI/Foundation.

**Spec:** design in conversation 2026-12-16 (short-form; user approved).

## Global Constraints

- Wake never blocks or fails dispatch: on any error the result is `{"status": "unavailable"}` and dispatch continues.
- Cached per process (10 s) so repeated commands do not re-shell `lms`.
- `COWCAT_AI_WAKE_LOCAL_MODELS=0|false|off|no` disables; unset means enabled.
- No new dependencies; no model is explicitly loaded (JIT does that on inference).
- New test flags must be registered in CI; release gate enforces.

## Review Focus

1. `lms` present but server start fails/imes out — dispatch must proceed and report unavailable, not hang.
2. Server already up — no `lms` process may be spawned.
3. Setting off — no probe, no start, no cache writes.
4. Concurrent dispatcher processes starting the server — second start must be harmless.
5. Gemini-only call — never wakes local models.

---

### Task 1: Dispatcher wake core

**Files:** Modify `Dispatcher/router.py`; Test `Dispatcher/tests/test_router.py`.

**Interfaces (produces):**
- `wake_local_enabled(environment=None) -> bool`
- `wake_local(environment=None, start_timeout=25) -> dict` — `{"status": "ready"|"unavailable"|"disabled", "reason"?: str}`
- `_lms_path(environment=None) -> str|None`

- [ ] Steps: tests for enabled semantics (`0/false/off/no/1`), `ready` against a stub `/v1/models`, start path with a fake `LMS_BIN` writing a marker while the port is closed, missing-`lms` (HOME/PATH sandboxed), and disabled; watch RED, implement, GREEN, commit.

### Task 2: Wire into dispatch paths

**Files:** `Dispatcher/router.py`; `Dispatcher/SKILL.md`; tests.

- [ ] `cmd_dispatch`, `cmd_interact`, `cmd_queue_run` (after the lock) and `cmd_openai_call` (only `local:`/`cloud:`) call `wake_local()`; dispatch/interact results gain `"local_wake"`. Test: dispatch result contains `local_wake`; `openai-call` for a Gemini model does not create the fake-`lms` marker. SKILL.md documents the behavior. Commit.

### Task 3: App toggle + env propagation

**Files:** `Sources/CowcatAI/RouterControlSettings.swift`, `Sources/CowcatAI/DispatcherClient.swift`, `Sources/CowcatAI/ContentView.swift` (SettingsView), `Sources/CowcatAI/SelfTest.swift`.

**Interfaces:**
- `RouterControlSettings.wakeLocalModels` (`@Published`, default true; key `pre-renameWakeLocalModels` for consistency with existing keys)
- `nonisolated static func wakeLocalModelsEnabled(defaults: UserDefaults = .standard) -> Bool`
- `RouterClient.dispatcherEnvironment(_ base: [String: String], wakeLocal: Bool) -> [String: String]` setting `COWCAT_AI_WAKE_LOCAL_MODELS` to `"1"`/`"0"`

- [ ] Selftest: default true on an empty suite; false after storing false; environment helper sets `"1"`/`"0"`. Toggle row in Settings ("Wake local models before dispatch"). Both Process spawn sites use the helper. Commit.

### Task 4: Docs + release

- [ ] GUIDE (Settings paragraph, revision 20), README (Workspaces/Dispatcher mention), DEVELOPING env table; dispatcher 0.6.8 / app 0.47.4 changelogs; gate, bundle tests, dist, Drive upload (`dist/0.47.4`). No GitHub release.
