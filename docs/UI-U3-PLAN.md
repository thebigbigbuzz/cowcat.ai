# Milestone U3 "Tools" Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans.
> Spec: `docs/UI-REQUIREMENTS.md` R1 (Tools) + R6; exit criterion in
> `docs/ROADMAP.md`. Reviewer corrections applied (see Self-review):
> `Window(_:id:)` needs a `@Bindable`-free value binding or the id-based
> overload — use `Window(title, id:)` content-closure form; the seven tool
> views receive their stores via `@EnvironmentObject`/`@StateObject` inside
> the scene content, NOT from ContentView (scenes are siblings, not
> children); MobileChatView/RemoteFilesView min sizes must be audited, not
> assumed; RouterApprovalSheet + LM Studio import stay sheets (R1.4).

**Goal:** The seven long-lived tools become single-instance, titled,
resizable windows with declared minimum sizes and workspace naming; forced
dark is removed from tool views; only tool-approval and LM Studio import
remain sheets.

**Repo notes (verified):** ContentView hosts `.sheet(isPresented:)` × 7 for
the tools, driven by UIState flags set from NotificationCenter receivers.
CowcatAIApp has one WindowGroup + Settings scene. Forced dark appears in 5
tool files (baseline counts 3 — reconcile in 5b). Existing minimums:
ModelServer 680×620, Router 760×580, Shortcuts 520×460, Skills 940×600,
Markdown 780×520; Research/Mobile/RemoteFiles to audit.

## Global Constraints

- macOS 14 floor; no new dependencies; tool behavior unchanged after
  conversion (same stores, same notifications).
- Every task: build clean; `release_check.sh` OK; `--selftest`,
  `--shell-state-test`, `--menu-test`, `--ui-compliance-test` exit 0; lint
  ≤ baseline until 5b lowers it.

---

### Task 5a: Tool sheets → single-instance Window scenes

**Files:**
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (8 `Window(_:id:)` scenes)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove 7 sheets; route
  notifications to openWindow)
- Modify: `Sources/CowcatAI/ShellSetup.swift` (UIState: drop show* flags
  that become unused)
- Modify: tool view files only if a scene needs a store injection point

**Interfaces:**
- Scene IDs: `tool.modelServer`, `tool.research`, `tool.router`,
  `tool.shortcuts`, `tool.skills`, `tool.markdown`, `tool.mobile`,
  `tool.remoteFiles`.
- Each scene: standard chrome; `.windowToolbarStyle(.unified)` where the
  tool has a toolbar; `.defaultSize` ≥ current minimum; content owns its
  stores (`@StateObject` inside the scene content closure) or reads
  `@EnvironmentObject` ShellState for the workspace name.
- ContentView keeps `.sheet` ONLY for the router-approval sheet and the
  LM Studio import flow (R1.4).

- [ ] **Step 1:** Audit MobileChatView/RemoteFilesView minimum sizes;
  record them.
- [ ] **Step 2:** Add the 8 Window scenes to CowcatAIApp with titles,
  chrome, and min sizes.
- [ ] **Step 3:** Replace ContentView's 7 tool `.sheet`s with
  `.onReceive` → `openWindow(id:)`; keep the approval/import sheets.
- [ ] **Step 4:** Remove now-unused UIState show* flags (grep-verify each
  before deleting).
- [ ] **Step 5:** Verify: build, `--menu-test`, `--shell-state-test`,
  `--ui-compliance-test`, release_check. Commit
  `ui(u3): tool sheets become single-instance windows (Task 5a)`.

### Task 5b: Remove forced dark from tool views

**Files:**
- Modify: `ModelServerView.swift`, `ResearchView.swift`,
  `RouterApprovalSheet.swift`, `RouterDashboardView.swift`,
  `ShortcutsView.swift`
- Modify: `scripts/ui_lint_baseline.json` (dark → 0)

- [ ] **Step 1:** Reconcile the 5 grep hits vs baseline 3 (the baseline
  counts only ContentView-adjacent files? record the actual rule scope).
- [ ] **Step 2:** Remove `.preferredColorScheme(.dark)` from the 5 sites.
- [ ] **Step 3:** Verify the tools render acceptably in light mode (no
  new hex hits; use AppTheme tokens).
- [ ] **Step 4:** Update baseline dark→0; ratchet exit 0. Commit
  `ui(u3): forced dark removed from tool views (Task 5b)`.

### Task 5c: Workspace naming + tool identifiers (R1.3)

**Files:**
- Modify: the 8 tool view files (title/header + accessibilityIdentifier)

- [ ] **Step 1:** Each tool window shows the active workspace name in its
  title or a labeled header (read the name from ShellState/PaneStore via
  environment; no new globals).
- [ ] **Step 2:** Add `.accessibilityIdentifier("tool.<name>")` to each
  tool root view.
- [ ] **Step 3:** Verify gates. Commit
  `ui(u3): tool windows name their workspace; tool ids (Task 5c)`.

### Task 5d: Compliance + evidence + ROADMAP

**Files:**
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (R1.1–R1.4 judged)
- Modify: `docs/ROADMAP.md` (U3 → Done)

- [ ] **Step 1:** Add structural checks: 8 Window scenes in CowcatAIApp;
  exactly 2 `.sheet(` in ContentView (approval + import); every tool view
  has a tool.* identifier; no `.preferredColorScheme(.dark)` in the 5 tool
  files.
- [ ] **Step 2:** Run `--ui-compliance-test`; evidence updated; all gates.
- [ ] **Step 3:** Commit `ui(u3): R1.1–R1.4 judged; U3 done (Task 5d)`.

## Self-review notes

- Worker's plan used `Window(_ title: String, id: String)` correctly for
  macOS 14 single-instance semantics; the content-closure form is required
  (no `@Bindable` binding needed since scenes own their state).
- Reviewer correction: tool views must NOT receive ContentView's
  `panes`/`discovery` StateObjects across the scene boundary — each scene
  creates or reads its own stores; where a tool needs the live pane list
  (Model Server, Skills), read it from a shared registry or environment
  object, and say so in the code.
- R1.4 sheet allowlist: exactly two sheets remain (router approval, LM
  Studio import); the compliance check asserts the count.
- Lint arithmetic: 5b drops dark 3→0 (or 5→0 after reconciliation); total
  baseline drops accordingly.
- U3 exit criterion: windows are real, single-instance, titled, min-sized,
  workspace-named; only two sheets remain; evidence updated.