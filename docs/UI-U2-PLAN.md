# Milestone U2 "Commands & Settings" Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans.
> Spec: `docs/UI-REQUIREMENTS.md` R4–R5; exit criterion in `docs/ROADMAP.md`.
> Reviewer corrections applied (see Self-review): SettingsTab enum lives in
> SettingsPane.swift; version content moves into a General section, memory
> into Connectors; R4.3 is satisfied by removing BOTH the custom menu button
> and the toolbar Settings button; `--menu-test` runs headless via
> `MainActor.assumeIsolated` with NSApplication initialized in the flag path.

**Goal:** Every toolbar/menu action has a unique standard shortcut; Settings
is a real `Settings` scene at ⌘, with six panes, last-pane restore, and a
single Settings entry point; no nested sheets inside Settings.

**Architecture:** Consolidate SettingsTab 8→6, move SettingsView into a real
`Settings` scene, persist the selected pane in ShellState, add a headless
menu-catalog test, judge R4/R5 compliance rows.

**Repo notes (verified):** `SettingsTab` enum is defined in SettingsPane.swift
(8 cases: general/models/connectors/dispatcher/tools/skills/memory/version);
SettingsView renders `versionPane` and a `tab == .memory` branch. The custom
"Settings..." menu button posts `.showSettingsSheet`; ContentView hosts the
sheet and a toolbar Settings button. UIState lives in ShellSetup.swift.

## Global Constraints

- macOS 14 floor; no new dependencies; chat/dispatcher behavior unchanged.
- Every task: build clean; `release_check.sh` OK; `--selftest`,
  `--shell-state-test`, `--ui-compliance-test` exit 0; lint ≤ baseline (26).
- New test flags registered in CowcatAIApp.swift AND run by CI.

---

### Task 4a: Settings scene + 6-pane consolidation + last-pane restore

**Files:**
- Modify: `Sources/CowcatAI/ShellState.swift` (selectedSettingsTab)
- Modify: `Sources/CowcatAI/SettingsPane.swift` (6 cases; fold version→General
  section, memory→Connectors section)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (`Settings { ... }` scene)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove sheet + toolbar
  Settings button + .showSettingsSheet receiver)
- Modify: `Sources/CowcatAI/ShellSetup.swift` (drop showSettings from UIState)
- Modify: `Sources/CowcatAI/SelfTest.swift` (extend --shell-state-test)

**Interfaces:**
- `SettingsTab`: 6 cases (general, models, connectors, dispatcher, tools,
  skills); `version` content becomes a "Version" section inside General;
  `memory` content becomes a section inside Connectors.
- `ShellState.selectedSettingsTab: SettingsTab` persisted via the defaults
  store; `--shell-state-test` asserts default `.general` + round-trip.
- CowcatAIApp gains `Settings { SettingsRootView().environmentObject(shellState) }`;
  the standard App-menu Settings item (⌘,) is the ONLY entry point.

- [ ] **Step 1:** Extend `--shell-state-test` with selectedSettingsTab
  default + round-trip assertions (failing).
- [ ] **Step 2:** Run `--shell-state-test` → FAIL.
- [ ] **Step 3:** Implement ShellState persistence; collapse SettingsTab;
  fold version/memory content; add SettingsRootView; add the Settings scene;
  remove the sheet, the toolbar Settings button, the custom menu Settings
  button, and UIState.showSettings.
- [ ] **Step 4:** Verify: `--shell-state-test` OK; build clean; ⌘, opens the
  Settings scene (manual); release_check OK.
- [ ] **Step 5:** Commit `ui(u2): real Settings scene, 6 panes, last-pane
  restore (Task 4a)`.

### Task 4b: Menu catalog + --menu-test (R4.1, R4.2)

**Files:**
- Create: `Sources/CowcatAI/MenuCatalog.swift`
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (register --menu-test; add
  View menu items: Toggle Sidebar ⌃⌘S, Toggle Inspector ⌥⌘I via Commands)
- Modify: `.github/workflows/ci.yml` (run --menu-test)

**Interfaces:**
- `MenuCommandCatalog`: static table of `(id, title, key, modifiers)` for
  every menu/toolbar action; `--menu-test` asserts no duplicate
  (key, modifiers) pairs and that every toolbar accessibility action has a
  catalog entry. Headless: NSApplication.shared initialized, assertions run
  via MainActor.assumeIsolated.

- [ ] **Step 1:** Write MenuCatalog + --menu-test (failing where gaps exist).
- [ ] **Step 2:** Implement catalog entries for all existing items
  (New Chat ⌘N, New Window ⇧⌘N, New Tab ⌘T, Markdown ⇧⌘M, Skills ⇧⌘K,
  Models ⇧⌘L, Mobile ⇧⌘B, Data Mining ⇧⌘R, Dispatcher ⇧⌘D, Shortcuts ⌥⌘/)
  plus new View items (Toggle Sidebar ⌃⌘S, Toggle Inspector ⌥⌘I).
- [ ] **Step 3:** Verify --menu-test OK; CI wired; release_check OK.
- [ ] **Step 4:** Commit `ui(u2): menu catalog with headless shortcut
  uniqueness test (Task 4b)`.

### Task 4c: Nested-sheet audit inside Settings (R5.4)

**Files:**
- Modify: `Sources/CowcatAI/SettingsPane.swift` (verify zero `.sheet(`/
  `.popover(`; the onManageWorkspaces path already closes Settings before
  opening a tool — keep with an explicit comment, or convert if a nested
  sheet exists)

- [ ] **Step 1:** `grep -n '\.sheet(\|\.popover(' SettingsPane.swift` —
  record the count; convert any nested sheet to the close-then-open pattern.
- [ ] **Step 2:** Verify build + gates.
- [ ] **Step 3:** Commit `ui(u2): Settings nested-sheet audit (Task 4c)`.

### Task 4d: Compliance rows + evidence + ROADMAP

**Files:**
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (R4.1–R4.3,
  R5.1–R5.4 judged)
- Modify: `docs/ROADMAP.md` (U2 → Done)
- Modify: `.github/workflows/ci.yml` if --menu-test added

- [ ] **Step 1:** Add structural compliance checks: Settings scene exists in
  CowcatAIApp.swift; SettingsTab has exactly 6 cases; SettingsPane.swift has
  0 `.sheet(`; exactly one Settings entry (no custom menu Settings button,
  no toolbar Settings button); ShellState persists selectedSettingsTab.
- [ ] **Step 2:** Run `--ui-compliance-test`; evidence updated; all gates.
- [ ] **Step 3:** Commit `ui(u2): R4/R5 compliance judged; U2 done
  (Task 4d)`.

## Self-review notes

- Reviewer corrections to the worker plan: SettingsTab location (worker said
  SettingsPane.swift correctly but listed ShellState.swift for the enum —
  enum stays in SettingsPane.swift); R4.3 removes BOTH the custom menu button
  AND the toolbar Settings button (worker kept the toolbar one — wrong: the
  toolbar gear duplicates the App-menu Settings item); version pane folds
  into General (worker's mapping kept it separate — R5.2 says six panes).
- Test strategy: --menu-test is headless (NSApplication init + static
  catalog); no GUI needed. --shell-state-test extended, not replaced.
- Lint arithmetic: no new hex/dark/app-bar expected; baseline stays 26.
- U2 exit criterion check: menu coverage (4b), Settings scene + 6 panes +
  restore + single entry (4a), nested sheets (4c), evidence (4d).