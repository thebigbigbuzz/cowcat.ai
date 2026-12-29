# Milestone U3 "Tools" Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans.
> Spec: `docs/UI-REQUIREMENTS.md` R1, R6; exit criterion in `docs/ROADMAP.md`.
> Reviewer corrections: `Window(_:id:)` single-instance scenes (macOS 14);
> keep RouterApprovalSheet + LM Studio import as sheets (R1.4); the dark
> count discrepancy (5 grep sites vs baseline 3) must be reconciled BEFORE
> the baseline moves; tool views keep their internal layout — only the
> hosting window changes.

**Goal:** All seven long-lived tools become single-instance, standard-chrome
windows with declared minimum sizes and workspace-named titles; forced dark
is removed from tool views; only tool approval and LM Studio import remain
sheets.

**Architecture:** `Window(_:id:)` scenes in CowcatAIApp keyed by tool id;
NotificationCenter triggers re-routed to `openWindow(id:)`; UIState sheet
flags removed where unused; compliance rows judged.

## Global Constraints

- macOS 14 floor; no new dependencies; tool behavior unchanged.
- Every task: build clean; release_check OK; --selftest, --shell-state-test,
  --menu-test, --ui-compliance-test exit 0; lint ≤ baseline.

---

### Task 5a: Tool sheets → single-instance Window scenes

**Files:** `CowcatAIApp.swift`, `ContentView.swift`, `ShellSetup.swift` (UIState), tool view files (root view modifiers only)

**Interfaces:** `Window(_:id:)` ids: tool.modelServer, tool.research, tool.router, tool.shortcuts, tool.skills, tool.markdown, tool.mobile, tool.remoteFiles. Each scene: standard chrome, declared min size ≥ current (ModelServer 680×620, Router 760×580, Shortcuts 520×460, Skills 940×600, Markdown 780×520, Research 850×580, Mobile/RemoteFiles per audit).

- [ ] Audit MobileChatView/RemoteFilesView current minimum sizes; add missing ones.
- [ ] Add the eight `Window` scenes to CowcatAIApp with @Environment(\.openWindow)-compatible triggers; tool views embedded via the same view types the sheets used.
- [ ] ContentView: remove the seven tool `.sheet(isPresented:)` modifiers; re-route `.showMarkdownViewer/.showSkillsViewer/.showModelServer/.showMobile/.showResearch/.showRouter/.settingsOpenRemoteFiles` to openWindow(id:).
- [ ] Remove now-unused UIState show* flags (verify zero readers first).
- [ ] Keep RouterApprovalSheet and LM Studio import as sheets (R1.4 allowlist, documented).
- [ ] Gates; commit `ui(u3): tool sheets to single-instance windows (Task 5a)`.

### Task 5b: Remove forced dark from tool views

**Files:** `ModelServerView.swift`, `ResearchView.swift`, `RouterApprovalSheet.swift`, `RouterDashboardView.swift`, `ShortcutsView.swift`, `scripts/ui_lint_baseline.json`

- [ ] Reconcile: grep non-selftest `.preferredColorScheme(.dark)` sites; explain 5 vs baseline 3 (likely baseline predates RouterApprovalSheet).
- [ ] Remove `.preferredColorScheme(.dark)` from all tool-view sites; fix any hardcoded dark-only colors that break in light mode (no new hex hits).
- [ ] Update lint baseline dark 3→0; ratchet exit 0.
- [ ] Commit `ui(u3): remove forced dark from tool views (Task 5b)`.

### Task 5c: Workspace naming + accessibility identifiers (R1.3)

**Files:** tool view files, `CowcatAIApp.swift`

- [ ] Each tool window title or persistent labeled header includes the active workspace name (via the existing workspace store; tool views already receive panes/workspace context — verify per tool).
- [ ] `.accessibilityIdentifier("tool.<name>")` on each tool root view.
- [ ] Gates; commit `ui(u3): tool window naming and identifiers (Task 5c)`.

### Task 5d: Compliance + evidence + ROADMAP

**Files:** `Sources/CowcatAI/UIComplianceSelfTest.swift`, `docs/ROADMAP.md`, `docs/ui-compliance-evidence.md`

- [ ] Judge R1.1 (window scenes + standard chrome), R1.2 (declared minimum sizes), R1.3 (workspace naming), R1.4 (sheet allowlist = approval + LM Studio import only).
- [ ] Run all gates; evidence updated; ROADMAP U3 → Done.
- [ ] Commit `ui(u3): R1 compliance judged; U3 done (Task 5d)`.

## Self-review notes

- Single-instance: macOS 14 `Window(_:id:)` gives native single-instance
  semantics; no duplicate guards needed. Worker's choice accepted.
- The five dark sites vs baseline-3 discrepancy is a real finding (baseline
  was captured before RouterApprovalSheet existed or the rule counted only
  main-window files) — Task 5b reconciles before moving the baseline.
- R1.4 allowlist must be documented in the compliance check so future sheets
  are caught.
- Lint arithmetic after 5b: 23 hex + 0 dark + 0 app-bar = 23.
