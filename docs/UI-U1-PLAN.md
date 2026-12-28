# Milestone U1 "Native Shell" Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans or
> subagent-driven-development. Checkbox (`- [ ]`) steps for tracking.
> Spec: `docs/UI-REQUIREMENTS.md` R1–R3; exit criterion in `docs/ROADMAP.md`.

**Goal:** Replace the custom dark/amber chrome with the native macOS shell —
NavigationSplitView + system toolbar, List(selection:) sidebar, inspector,
no custom app bar or bottom status strip, no forced dark on chrome — without
changing chat, dispatcher, or workspace behavior.

**Architecture:** Extract shell state into a headless-testable `ShellState`
type first; then swap the window chrome; then build the split-view shell;
then split the ContentView monolith; then close out concurrency ownership and
gates. Each task leaves the app buildable and all gates green.

**Tech Stack:** SwiftUI (macOS 14 floor), existing `SelfTest.swift` flag
pattern (no XCTest target exists — `Package.swift` is a single
executableTarget; tests are app flags), Metal transcript renderer unchanged.

**Repo notes (verified):** `Package.swift` has one `.executableTarget`; there
is no `Tests/` directory — headless tests are registered app flags run by CI.
`CowcatAIApp.swift` forces `.preferredColorScheme(.dark)` at line 222 and
posts `.showSettingsSheet` via NotificationCenter. `ContentView.swift` builds
the app bar from `AppBarAction` (6 lint hits) plus a bottom `statusStrip`.
Lint baseline: 33 violations (23 hex / 4 dark / 6 app-bar); U1 must shrink
the app-bar count to 0 and the dark count toward 0 (CowcatAIApp +
RouterApprovalSheet; ShortcutsView/RouterDashboardView stay allowlisted,
ModelServerView/ResearchView get judged at U3/U4 or allowlisted with reason).

## Global Constraints

- macOS 14 floor; no new dependencies; no chat/dispatcher/workspace behavior
  changes.
- Every task: build clean, `release_check.sh` OK, `--selftest` and
  `--ui-compliance-test` exit 0, lint baseline does not grow.
- New test flags must be registered in `CowcatAIApp.swift` AND run by CI (or
  listed in `release_check.sh` EXCLUDED with a reason).
- Transcript keeps its own theme (amber, 1.2× scale) via the allowlisted
  subtree; shell chrome goes semantic.

## Review Focus

- ShellState must be testable headless (no SwiftUI rendering) — pure state +
  intents.
- The NavigationSplitView swap must not regress the three transcript panes'
  independent scroll state.
- Removing forced dark must not break the Metal transcript's assumed
  background (renderer clears to its own color; verify contrast in light mode).
- Lint baseline shrinks; never grows. Evidence file updated at U1 exit.

---

### Task 3a: ShellState + headless behavior-preservation tests

**Files:**
- Create: `Sources/CowcatAI/ShellState.swift`
- Modify: `Sources/CowcatAI/SelfTest.swift` (new `--shell-state-test` flag)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (register flag)
- Modify: `.github/workflows/ci.yml` (run the flag)

**Interfaces:**
- Produces: `@MainActor final class ShellState: ObservableObject` with
  `selection: ShellSelection?` (sidebar item), `columnVisibility`,
  `inspectorVisible: Bool`, and intent methods `select(_:)`,
  `toggleInspector()`, `reset()`; persistence via `@AppStorage`-compatible
  keys with injectable defaults for tests. `--shell-state-test` asserts
  initial state, selection changes, inspector toggle, and reset.

- [ ] **Step 1:** Write `--shell-state-test` assertions (failing).
- [ ] **Step 2:** Run `.build/debug/CowcatAI --shell-state-test` → FAIL.
- [ ] **Step 3:** Implement `ShellState.swift`; register the flag; wire CI.
- [ ] **Step 4:** Verify: flag exits 0; `release_check.sh` OK.
- [ ] **Step 5:** Commit `ui(u1): shell state with headless tests (Task 3a)`.

### Task 3b: Window chrome + forced-dark removal (R1.1, R7.1)

**Files:**
- Modify: `Sources/CowcatAI/CowcatAIApp.swift`
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (R7.1 judged state)
- Test: `--ui-compliance-test` R7.1 row flips to PASS when shell count is 0.

- [ ] **Step 1:** Remove `.preferredColorScheme(.dark)` from the app root
  (line ~222); keep the allowlisted transcript/identity views.
- [ ] **Step 2:** Verify the Metal transcript still renders correctly in
  light mode (renderer clears to its own MTLClearColor; confirm the amber
  theme subtree sets its own background).
- [ ] **Step 3:** Update R7.1 in the compliance selftest: shell violations 0
  → PASS (allowlist unchanged).
- [ ] **Step 4:** Run lint: `preferred-color-scheme-dark` count drops from 4
  to ≤2 (CowcatAIApp cleared); shrink the baseline JSON accordingly.
- [ ] **Step 5:** Commit `ui(u1): remove forced dark from shell chrome (Task 3b)`.

### Task 3c: NavigationSplitView shell, sidebar, system toolbar (R2, R3)

**Files:**
- Create: `Sources/CowcatAI/Shell/SidebarView.swift`
- Create: `Sources/CowcatAI/Shell/AppToolbar.swift`
- Modify: `Sources/CowcatAI/ContentView.swift`
- Test: `--shell-state-test` extended with toolbar-action→state mapping.

- [ ] **Step 1:** Extend `--shell-state-test`: every current AppBarAction
  (stop, regenerate, binoculars, chart, gearshape, status-strip actions) maps
  to a ShellState intent or a ChatModel call; assert the mapping table.
- [ ] **Step 2:** Implement `NavigationSplitView` shell: `List(selection:)`
  sidebar bound to `ShellState.selection`; `.toolbar` with SF Symbol items +
  help tags replacing the app bar; remove `statusStrip` and
  `ResizeHandleView` chrome substitutes.
- [ ] **Step 3:** Verify at 980×640 (manual + screenshot via `--render-ui`).
- [ ] **Step 4:** Lint: `custom-app-bar` count 6 → 0; shrink baseline;
  `--ui-compliance-test` evidence updated.
- [ ] **Step 5:** Commit `ui(u1): native split-view shell with toolbar (Task 3c)`.

### Task 3d: Split ContentView monolith + inspector (R3.2, review row 1)

**Files:**
- Create: `Sources/CowcatAI/Shell/ChatPaneView.swift`
- Create: `Sources/CowcatAI/Shell/InspectorPaneView.swift`
- Modify: `Sources/CowcatAI/ContentView.swift` (reduce to coordinator)
- Modify: `Sources/CowcatAI/ChatModel.swift` (expose action surface only)

- [ ] **Step 1:** Headless tests: chat-pane actions (stop/regenerate/scroll)
  delegate to ChatModel without view rendering; inspector toggle shows/hides
  the trailing column.
- [ ] **Step 2:** Extract transcript+composer into `ChatPaneView`; binoculars
  / chart metrics into `InspectorPaneView` (`.inspector` modifier).
- [ ] **Step 3:** Confirm the three panes keep independent scroll state
  (existing `ScrollWindow`/pane-scroll code paths untouched).
- [ ] **Step 4:** Full Keyboard Access check; `--render-ui` screenshots at
  980×640 in empty/loading states.
- [ ] **Step 5:** Commit `ui(u1): split shell into panes with inspector (Task 3d)`.

### Task 3e: Concurrency ownership + U1 exit gate

**Files:**
- Modify: `docs/concurrency-inventory.md` (rows #1, #10, #11 owners)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (R1–R3 rows judged)
- Modify: `docs/ROADMAP.md` (U1 → Done)

- [ ] **Step 1:** Assign owners: #1 Coordinator → folded into ShellState
  (main-actor); #10 MetalRenderer → single-thread MTKViewDelegate ownership
  documented; #11 ChatModel → split state per Task 3d, main-actor.
- [ ] **Step 2:** Flip R1.1/R2/R3 compliance rows from PENDING to PASS where
  structurally verifiable; record manual items in the evidence file.
- [ ] **Step 3:** Full gate run: `swift build`, `--selftest`,
  `--ui-compliance-test`, `--shell-state-test`, `release_check.sh`, lint
  baseline shrink verified.
- [ ] **Step 4:** Commit `ui(u1): ownership assignments and exit gate
  (Task 3e)`; mark U1 Done in ROADMAP.

## Self-review notes

- Spec coverage: R1.1 (3b), R2.1–R2.3 (3c), R3.1–R3.3 (3c/3d), R7.1 (3b);
  review-integration row 1 (3d); concurrency rows (3e).
- Test strategy: no XCTest target exists; all new tests are app flags run by
  CI, matching the repo's established pattern.
- Lint arithmetic is explicit per task so the baseline only shrinks.
- Worker-plan corrections applied: `CowcatAI/Shell/...` paths →
  `Sources/CowcatAI/Shell/...`; `swift test` → app-flag tests;
  `docs/ConcurrencyInventory.md` → `docs/concurrency-inventory.md`;
  task numbering aligned to ROADMAP (U1 tasks 3–6).