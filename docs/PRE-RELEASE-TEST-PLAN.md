# cowcat.ai pre-release test plan (automatic bug search + capability)

**Purpose.** One repeatable gate that exercises every major feature before a
release: static/release consistency, security/PII, dispatcher unit + adversarial
tests, mobile tests, a clean Swift build, and every headless selftest. It is
designed to *find bugs*, not just confirm happy paths.

**Run it**

```sh
./scripts/pre_release_test.sh
```

It writes `dist/pre-release-report-<timestamp>.md` and exits nonzero on any
failure. CI runs the subset in `.github/workflows/ci.yml` on every push.

## Layers

| Layer | What it proves | Command |
|---|---|---|
| L0 Release consistency | versions agree, changelog entry, CI covers every selftest, skill snapshot matches | `scripts/release_check.sh` |
| L1 Security / PII | no keys, private keys, `/Users` paths, emails, device ids/names in the built app | `scripts/scan_release_privacy.py cowcat.ai.app` |
| L2 Dispatcher | routing, quota, privacy, queue, handoffs, cache, idempotency, corruption, fuzz | `python3 -m unittest discover -s Dispatcher/tests` |
| L3 Mobile | render, tools, queue, models, context budget, visibility, width, sessions | `python3 -m unittest discover -s Mobile/tests` |
| L4 Swift selftests | UI state, research, skills, model server, discovery, import, workspaces, streams | `.build/debug/CowcatAI --<flag>` |
| L5 Manual smoke | live cloud, LM Link/SSH, GUI visuals, Data Mining approval | see *Manual checks* |

## Feature × automated coverage

| Feature | Automated coverage | Kind |
|---|---|---|
| Chat, streaming, split transcript | `--selftest`, `--ui-test`, `--stream-tail-test` | Swift |
| Agent tools + approvals | `--selftest`, `--shelltimeout`, `--always-allow-test` | Swift |
| Workspace memory / skills context | `--agent-context-test`, `--skills-test` | Swift |
| Data Mining / research | `--research-test`, `--web-search-test` | Swift |
| Dispatch routing + policy | `RouterTest`, `PrivacyDomainTest`, `PriorityOverrideTest`, `--dispatch-catalog-test` | Python/Swift |
| Device policy | `DevicePolicyTest`, `--device-policy-test` | Python/Swift |
| Queue durability + workers | `QueueRunnerSignalTest`, `WorkerEnvironmentTest`, `WorkerReapingTest`, `RunnerRecoveryFencingTest` | Python |
| Handoffs / delivery | `HandoffEnvelopeTest`, `ClaimAckTest`, `DeliveryRecoveryTest`, `TerminalTransitionTest` | Python |
| Quota / cost / paid gate | `TokenBudgetTest`, `PaidToggleTest`, `SettlementIdempotencyTest` | Python |
| Cache / retries / idempotency | `RouterTest` (stub modes), `IdempotencyAtomicTest` | Python |
| Schedule / hold | `ScheduleVerbTest` + pre-release hold test | Python |
| Large payloads | `InteractLargePayloadTest` + pre-release file-payload test | Python |
| OpenAI adapter / open networks | `OpenNetTest`, `RouterTest` stub modes | Python |
| Key storage / paths | `KeyStoreTest`, `HomePathTest`, `LegacyKeyMigrationTest` | Python |
| Model control / selection | `--model-server-test`, `--model-selection-test` | Swift |
| Workspaces / discovery / import | `--ws-switch-test`, `--discovery-test`, `--import-bionic-test` | Swift |
| Mobile chat | Mobile suite, `--mobile-test` | Python/Swift |
| Release + installer | `release_check`, privacy sweep, pkg build | Shell |

## Adversarial bug-search layer (`Dispatcher/tests/test_prerelease.py`)

1. **CLI fuzz** — 10 malformed invocations; no traceback, only documented exit codes.
2. **Corrupt state** — garbage `usage.json`/`reservations.json`/`idempotency.json`
   must fail closed (exit 6) and quarantine.
3. **Corrupt registry** — read commands must fail closed (this caught a real bug:
   `list`/`status`/`cost`/`optimize` used a non-strict loader; fixed).
4. **Routing invariants** — primary is never a fallback; privacy domains never
   select WAN.
5. **Cross-workspace duplicate lease** — second `announce start` is refused.
6. **Owner-only finish** — another workspace cannot close a task.
7. **Held job** — `--schedule at:<future>` is never claimable.
8. **Large prompt** — a 200 KB prompt file is accepted (never passed via argv).
9. **Oversized task** — clean failure, no traceback.
10. **Unknown model** — `openai-call` returns a JSON `unknown_model` error.
11. **Installer hygiene** — the built app passes the privacy sweep.

## Manual checks before tagging

- Live cloud call (Gemini flash-lite) and one paid/gated refusal.
- LM Link/SSH peer: connect, run a model, disconnect; confirm refresh/clear.
- Data Mining end-to-end with plan approval and a cited report.
- GUI: window chrome, panes, Markdown/ANSI, keyboard shortcuts.
- Installer: `make_dist.sh`, install to `/Applications`, launch, smoke chat.
- Notarization/Developer ID (when enabled) and Gatekeeper behavior.

## Known gaps (not automated)

- Live network providers (Gemini/OpenRouter/LM Link/SSH), notarization, GUI
  visual/Metal correctness, accessibility, long-running soak/performance,
  macOS native UI compliance (U0–U5), mobile on a physical device.

## Evidence

Each run produces a Markdown report with PASS/FAIL per step and captured output.
Attach it to the release review; never publish when any layer fails.

## Review findings incorporated (2026-12-18)

Reviews: `gemini-3-flash-preview` and local `Qwen3-14B` (saved under `.plans/`).

| Finding | Disposition |
|---|---|
| No automated provider-failure integration tests | `RouterTest` already stubs `fail_once`, empty, truncated, 5xx, wrong-model; the plan now names this as the provider-failure matrix. Timeout/partial-packet modes remain a documented gap. |
| No performance/latency regression benchmark | Added **L6 performance smoke**: 10 dispatch calls must finish within 120 s; recorded in the report. |
| Static-only security scan | Privacy sweep remains static; dynamic analysis (leaks/temp-file handling) is documented as a manual pre-release check. |
| No state-migration/schema tests | `LegacyKeyMigrationTest`/`HomePathTest` cover key/home migration; schema drift is covered by `load_json` quarantine. A versioned-state migration test is listed as a gap. |
| No mobile cross-size/OS UI tests | Documented as a manual/device gap; mobile unit tests cover logic, not pixels. |
| No timeout/partial-loss recovery test | Documented as a gap; retry/backoff is covered by stub modes. |
| Exit codes/error JSON schema not verified | Added `test_failure_payload_is_json_schema` (asserts `error`/`code`/`detail` on failures). |
| No concurrent-session/thread-safety test | Added `test_concurrent_queue_submits_are_unique` (8 parallel submits, unique ids). |
| TCC/permissions (Files, Local Network, Accessibility) | Added to **Manual checks**; Local Network usage string is verified by Info.plist lint. |
| Data Mining approval+citations end-to-end | `--research-test`/`--web-search-test` cover planning/citations; the approval UI flow stays a manual smoke item. |
| Key storage at rest | `KeyStoreTest` asserts 0600 and no echo; documented in the matrix. |

## New automated checks added during review

- `test_failure_payload_is_json_schema` — machine contract on failures.
- `test_concurrent_queue_submits_are_unique` — 8 parallel submissions, unique ids.
- Installer **integrity** step — `codesign --verify --deep --strict` + `plutil -lint`.
- **Performance smoke** — 10 dispatch calls under 120 s.
