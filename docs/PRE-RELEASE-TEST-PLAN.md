# cowcat.ai pre-release test plan (automatic bug search + capability)

**Purpose.** One repeatable gate that exercises every major feature before a
release: static/release consistency, security/PII, dispatcher unit + adversarial
tests, mobile tests, clean debug and release Swift builds, and every headless
selftest. It is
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
| L0 Release consistency | versions agree, changelog + docs name the current version, provider-contract keys complete, CI covers every selftest, skill snapshot matches | `scripts/release_check.sh` |
| L1 Security / PII | no keys, private keys, `/Users` paths, emails, device ids/names in the built app, and no non-allow-listed code-signing identity | `scripts/scan_release_privacy.py cowcat.ai.app` |
| L1b Commit identity | author/committer addresses across all refs are GitHub *noreply* or placeholders | `scripts/scan_release_privacy.py --git-history .` |
| L2 Dispatcher | routing, quota, privacy, queue, handoffs, cache, idempotency, corruption, fuzz, provider contracts, no-redirect keyed HTTP | `python3 Dispatcher/tests/run_tests.py` (parallel; `--jobs 1` or `python3 -m unittest discover -s Dispatcher/tests` for serial) |
| L3 Mobile | render, tools, queue, models, context budget, visibility, width, sessions | `python3 -m unittest discover -s Mobile/tests` |
| L4 Swift selftests | UI state, research, skills, model server, LM Studio import, discovery, import, workspaces, streams | `.build/debug/CowcatAI --<flag>` |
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
| OpenAI adapter / open networks | `OpenNetTest`, `RouterTest` stub modes, `test_provider_contracts` (shared contracts, HTTP, capability provenance) | Python |
| Key storage / paths | `KeyStoreTest`, `HomePathTest`, `LegacyKeyMigrationTest` | Python |
| Model control / selection | `--model-server-test`, `--model-selection-test` | Swift |
| **LM Studio import (lms CLI → app)** | **`--lmstudio-import-test`** (58 checks, fake `lms`) | Swift |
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

## Advanced-model review (Google Gemini 3.5 Flash, 2026-12-18)

Source search: LM Link — all peers disconnected; LM Studio remote instances — only
the local `qwen3-14b-mlx`; LM Studio cloud — 0 models; Google — 12 free models
(Pro gated/paid disabled). The most advanced reachable model was
**`gemini-3.5-flash`** (3.8 and 3.6 failed with SSL/503).

| Finding | Disposition |
|---|---|
| L1 misses runtime temp/crash/log leakage | Documented as a manual dynamic check; static sweep stays. |
| Notarization/Gatekeeper/TCC not automated | `codesign --verify --deep --strict` + `plutil` added to integrity; notarization/TCC remain manual. |
| Performance threshold too permissive | Documented; a percentile-based benchmark is on the roadmap. |
| Quota/paid gate only static stubs | Stub coverage retained; live rate-limit/backoff validation is a gap. |
| Mid-session model swap/server disconnect | Documented gap; model-selection selftest covers flags only. |
| No schema-drift migration/zero-data-loss upgrade tests | Documented gap; corrupt-state quarantine is covered. |
| Mobile lacks dynamic type/viewport/device perf | Documented gap; logic tests only. |
| No streaming truncation/socket-dropout/timeout recovery | Empty/truncated/5xx stubs exist; timeout/partial-loss remains a gap. |
| Data Mining approval UI gating/context boundary not automated | Manual smoke item. |
| No rollback-on-failed-migration test | Documented gap. |

**Bug found by this review and fixed:** malformed UTF-8 `--prompt-file` crashed
`call` and `queue submit` with a traceback. `_read_text_file()` now fails with a
clean JSON error; regression test `test_malformed_utf8_prompt_fails_cleanly`.

## UI/UX responsiveness & usability (2026-12-18)

`--ui-ux-test` (registered in the app, CI, and this runner) covers:

- **Scroll math** (`ScrollWindow`): clamping, fraction↔offset round-trip, ends.
- **Text flow**: the transcript window keeps the newest message and drops the
  oldest when over budget.
- **Typeface settings**: the size list is monotonic and includes 12 pt; the
  selected font family is a valid choice.

Scrolling architecture at this revision: a **2× viewport overscan texture** with
a cached CoreText framesetter, so scrolling samples a sub‑rect instead of
re‑rasterising each step; scroll‑only redraws bypass the 30 Hz text throttle;
each pane has a hover overlay `NSScroller`.

### Manual UI/UX checklist (before tagging)

- Trackpad momentum in all three panes: pointer‑follow, no blank bands, no stalls.
- Hover shows the scrollbar; drag tracks; knob proportion matches content; auto‑hides.
- Resize and split while scrolled: text reflows, nothing clips.
- Load a **>1 MB session**: scroll top→bottom; no multi‑hundred‑ms stalls.
- Dispatcher/Thinking header size menus change only that pane.
- Settings → Font family changes all panes live with no misalignment.
- Banners stay one row; composer never covers text; minimal top gap.

## Connector, task-matrix, and UI audits (2026-12-18)

- **Connector matrix** (`scripts/connector_matrix.py`): probes Gemini (flash-lite
  + catalog), Gemma API, LM Studio local (models + a tiny call), LM Studio cloud,
  all open-network endpoints, LM Link peers, and SSH host inventory. Records
  reachability, auth, and latency per connector.
- **Mock user task matrix** (`scripts/pre_release_matrix.py`): 5 fabricated jobs
  × 6 policies × privacy domains × complexity (75 routing permutations), plus a
  capped live sample across Gemini flash-lite, local Qwen, local Gemma, and
  Gemma 4 26B. Asserts primary≠fallback, privacy domains, and paid-model gating.
- **UI interactable audit** (`scripts/ui_interactable_audit.py`): static inventory
  of buttons, menus, pickers, fields, toggles, sliders, steppers, links, tap
  gestures, and keyboard shortcuts; flags icon/gesture controls without an
  accessibility label or help text and duplicate shortcuts.

**Reporting:** every run writes a Markdown report plus `connector_matrix.json`,
`task_matrix.json`, and `ui_audit.json`. The full report is emailed to the Gmail
account after the run.

## API / tool-call contract suite (2026-12-18)

`Dispatcher/tests/test_api_tool.py` runs 11 stub-backed contract tests:

- **Gemini**: request-body shape (`contents`/`generationConfig`), success parsing,
  SSE stream assembly, cache hit (one provider request for two identical calls),
  timeout, and the full error matrix (400/401/403/404/429/500/503).
- **OpenAI-compatible**: request body (`messages`/`max_tokens`), tool-call
  parsing, error matrix, empty-reply detection, and truncated reasoning.
- **Gates**: a paid LM Studio cloud model is refused while the paid toggle is
  off; an open-network model requires its key and succeeds with one.

`--api-tool-test` (app/CI/runner) checks the 12 tool specs: unique names,
parameters present, core workspace/web tools, and strict workspace⇄dispatcher
separation.

**Fix found by the suite:** `openai-call --json` parsed `tool_calls` but omitted
them from its JSON result; it now returns `tool_calls` (raw OpenAI shape).

## Screen automation framework (2026-12-18)

- **Helper:** `scripts/ax_helper.swift` compiles **once** to a stable path
  (`~/.cache/cowcat.ai/ax_helper`, never `dist/` — `make_dist` wipes `dist/`) and
  exposes the AX tree, element press/set-value, key events, scroll events, and
  window screenshots.
- **Driver:** `scripts/ui_automation_tests.py` verifies stable accessibility
  identifiers, split-pane toggling, Settings/Dispatcher/Model Server/Data Mining
  sheets, composer text entry, the dispatcher font-size menu, scroll delivery,
  optional before/after screenshots, and that the app stays alive.
- **Identifiers added:** `appbar.research|dispatcher|split|models|settings`,
  `composer`, `send`, `banner.conversation|dispatcher|activity`,
  `fontsize.conversation|dispatcher|activity`.
- **Permissions:** macOS **Accessibility** is required for the compiled helper;
  **Screen Recording** is optional. The preflight requests **Accessibility only**
  and records **SKIP** with the helper path if denied — it never prompts for
  Screen Recording or opens System Settings automatically, and it never reports
  a false pass.
- **Run:** `python3 scripts/ui_automation_tests.py` (also a gate step).
  `--rebuild-helper` recompiles the helper (this resets the Accessibility grant
  once); `--ask-screen` requests Screen Recording for the screenshot section.

### Why the Accessibility grant finally sticks

The original helper lived in `dist/`, which `make_dist` deletes on every release
build; the gate then recompiled it into a new binary. macOS keys the
Accessibility grant to the compiled binary's code signature, so each recompile
changed the binary, and the grant you had already given ceased to apply — the
prompt returned on every run even though one was already on. Building the helper
once into `~/.cache/cowcat.ai/ax_helper` (outside every build output) and never
recompiling it automatically keeps the binary identical across runs, so a single
grant covers all future sessions. The suite also stopped asking for Accessi
bility *and* Screen Recording at once and stopped auto-launching the Settings
panes, both of which added to the feeling of an endless nag.

## Scroll direction, output-end indicator, and three-pane sync (2026-12-18)

- **Reversed default wheel direction** in the Metal transcript panes.
- **Shared scroll state** on `ChatModel`: `scrollFraction` (0…1) and
  `followsOutput`. All three panes apply the same position.
- **Manual scroll** from any pane moves all three panes to that normalized
  position and stops auto-following new output; returning to the bottom (or
  pressing Latest) resumes follow mode.
- **Output-end indicator**: every transcript ends with a dim
  `── end of output ──` marker; a **Latest ↓** button appears in all three pane
  banners whenever the view is detached from the end.
- `--ui-ux-test` now asserts manual scroll detaches and Latest resumes.

## Bottom status bar: context + connectors (2026-12-18)

- **Context badge:** `used / length` tokens for the active model with a progress
  bar (green → orange at 70% → red at 90%) and a tooltip with exact counts.
  The length comes from the LM Studio inventory (`maxContextLength`) or the
  Gemini window; selected-model changes update it immediately.
- **Connector chips:** Gemini, Local, Cloud, Link, Open, Remote, SSH.
  - Green dot = available, red = unavailable.
  - The connector used by the active model/workspace is highlighted (accent
    capsule).
  - **Hover tooltip (multi-line):** connector name, `Available`/`Unavailable`,
    `Active in this pane`/`Inactive`, `Error: …` when the last probe failed
    (missing key, empty catalog, unreachable host), a per-connector report
    (models and billing for Gemini; model/loaded counts for Local and Cloud;
    per-peer status for Link; reachable and key-missing hosts for Open; count
    of remote/SSH workspaces), and `Checked HH:MM:SS.ss`. The tooltip text is
    also the chip's accessibility label.
  - Refreshes every 20 s, on model/workspace change, and on launch.
  - Covered by `--ui-test` checks `connector_tooltip_present`,
    `connector_tooltip_names_label`, `connector_tooltip_availability`,
    `connector_tooltip_active_state`, `connector_tooltip_reports_error`,
    `connector_tooltip_reports_check_time`, `connector_tooltip_includes_report`
    and `connector_all_cases` (all seven connector ids exercised).
- **Chat titles:** capped at 20 characters including the ellipsis
  (`ChatTitle.short`, unit-checked by `chat_title_*` in `--ui-test`).
- **Dispatcher API:** `router.py connector-status --json` returns Gemini key +
  catalog, LM Studio cloud model count, and the last open-network probe
  (ok/auth/unreachable). Covered by `test_connector_status_contract`.

## Chrome conventions and the visual check (2026-12-18)

The app bar, pane headers, bottom strip and Settings sheet now share one set of
rules; anything added to those surfaces is expected to follow them.

- **The mark.** `CowcatAIMark` draws a cat head (pointed ears, bright eyes, and a nose) instead of using
  an SF Symbol. The app bar is the only place that wears it; the previous
  `bolt.fill` said "power", not the product the app is named for.
- **One capsule per concept.** The app bar had two workspace capsules side by
  side (one for the machine, one for the folder), both showing the same name.
  There is now one capsule whose menu holds the machine-grouped workspace list
  and a `Folder: …` submenu for Bionic projects.
- **One readout per number.** Context usage lives only in the bottom strip; the
  input bar no longer repeats it in a second format.
- **Pickers look like pickers.** The model menu uses the same capsule as the
  chat and workspace menus, and icon-only actions use `AppBarAction` so every
  one of them keeps a 28 pt hit target.
- **Status pills never squash.** `StatusPill` is `.fixedSize()` and the version
  badge is compact (`v0.62.4 · d0.8.2`), so a narrow window truncates chips
  rather than the version readout.
- **Settings rows line up.** `SettingsSectionHeader`, `SettingsRow` (one 150 pt
  label column) and `SettingsNote` replace the mix of `.caption`, `.subheadline`
  and hand-tuned widths. The sheet scrolls, so Cancel/Save are always reachable,
  and all three panes now have a size picker (the dispatcher pane was missing).
- **Icons come from the model.** `Workspace.systemImage` is the single source for
  the machine glyph; the duplicate switches in the app bar and Settings are gone.

**Visual check: `--render-ui <dir>`.** Screen Recording is often denied to the
test host, so the chrome cannot be screenshotted from an agent session. This
command renders the mark (16/32/96 pt), an app-bar composition, a settings
section and the status strip to PNG at 4× and reports the ink coverage of each
tile. It fails if any tile is blank or if the mark's coverage leaves the sane
band — a view that silently stops drawing still produces a valid PNG, so
existence of the file proves nothing. Snapshots are written outside the repo
(`.artifacts/`, git-ignored).

## LM Studio import path: mandatory on every pre-release and release build
(2026-12-18)

**Why this is its own gate.** Every other cowcat.ai feature is tested against
cowcat.ai' own code. The LM Studio import path is the one that depends on another
application's command-line tool (`lms`), its JSON shapes, and its failure modes.
It is also the first thing a new user touches: the Model Server sheet, the
workspace list, and the model pickers are all populated from it. A regression
here does not look like a crash — it looks like "cowcat.ai found no models".

**Where it runs**

| Build | Enforcement |
|---|---|
| CI (every push) | `.github/workflows/ci.yml` → *Verify LM Studio import path* step |
| Pre-release gate | `scripts/pre_release_test.sh` selftest list → `--lmstudio-import-test` |
| Release artifact | `scripts/make_dist.sh` runs it against the **built `.app`** and aborts before `pkgbuild` on any failure |

`scripts/release_check.sh` fails if the flag is ever registered but dropped from
CI, so the gate cannot silently disappear.

**How it works.** The suite installs a fake `lms` shell script in a temp folder
and switches its behaviour with a mode file, so the real
`LMSServerStore.refreshAll()` / `refreshRuntime()` / `LMSInventory.load()` code
runs unmodified. The fake appends every invocation to a log, which is what makes
"the 10 s cache prevented a re-read" and "Refresh really re-read" assertable.
No LM Studio, no network, no LM Link, no user models are involved; runtime is
~5 s.

**Covered (58 checks)**

| Area | What is proven |
|---|---|
| Healthy import | models, loaded models, preferred device, peer names, per-peer loaded models, sorted titles, context/size/tool-use fields, `hasLoadedInventory`, `executablePath` |
| Command wiring | exactly one pass of `server status --json`, `ls --json --llm`, `ps --json`, `link status --json` |
| Cache | second open inside the TTL shells out **zero** times and keeps the inventory; forced refresh re-reads all four |
| Empty catalog | `[]` is a success, not an error (`models` and `loaded` both empty) |
| Malformed JSON | error surfaces, previously imported models are preserved, inventory flag stays set |
| Failing CLI | error names the command and exit status, models preserved |
| No LM Link | broken `link status` still imports the catalog and degrades to local-only |
| Runtime refresh | the sheet's 3 s timer updates loaded models without touching the catalog |
| Inventory import | `LMSInventory.load` returns models + sources; nil on malformed/failing/missing executable; survives a dead link read |
| Runner contract | stdout/status passthrough, `failed(...)` payload, and the hang guard (`timedOut(seconds:)`) against a wedged CLI |
| Endpoint import | `normalizedBase` adds `/v1`, rejects blanks/credentials/ftp, keeps public hosts on https and **LAN names on http** |
| Discovery block | configured endpoints are hidden (no double import), all-hidden and all-visible cases, kind sorting, `lmLinkHint` text |

**Bug this gate found on introduction.** The scheme resolver sent every host
without a private IP or `.local` suffix to **https**. Typing `studio.lan:1234`
in *Add remote* therefore became `https://studio.lan:1234/v1` — a URL no LM
Studio server serves, so importing a LAN machine by name failed before the
connection attempt. `.lan`, `.home`, `.home.arpa`, `.localdomain` and `.internal`
now classify as local domains (plaintext), with `--selftest` covering the same
cases.

**Not covered (deliberately).** A live `lms` install, real LM Link peers, and
real downloads/loads: those need a machine with LM Studio and are listed under
*Manual checks*. The fake covers the contract, not the vendor binary.
