# Milestone U4 "Modality & content" Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans.
> Spec: `docs/UI-REQUIREMENTS.md` R6–R11; exit criterion in `docs/ROADMAP.md`.
> Reviewer corrections applied: the 23 hex violations live in Markdown.swift
> (18) + MarkdownViewer.swift (5) — these are the TRANSCRIPT/content model
> files, so R8.1's "transcript theme" exception likely covers them; the plan
> must decide convert-vs-justify and record it, not silently re-baseline.
> SheetCoordinator must be the single owner of sheet presentation (one
> authority per piece of state). R11.4 is a hard gate with a pre-budgeted
> TextKit 2 fallback branch.

**Goal:** Approval sheets never stack and Return never approves; the Metal
transcript gains selection, copy, find, and VoiceOver; chrome is audited for
materials, semantic color, and system type; compliance evidence records the
hex and spike decisions.

**Repo notes (verified):** ContentView has exactly one `.sheet`
(showLmStudioImport) after U3. RouterApprovalSheet.swift has three Buttons
and no `.defaultAction`/`onSubmit` (verify again in 6a). Transcript is the
Metal renderer (Renderer.swift, TranscriptRendering.swift ScrollableMTKView,
MetalResources.swift, Shaders.swift). Markdown.swift is the shared parser
(verify R11.5 single parser). Compliance 14 pass / 3 pending / 0 fail.
Lint baseline 23 (23 hex, 0 dark, 0 app-bar).

## Global Constraints

- macOS 14 floor; no new dependencies; chat/dispatcher behavior unchanged.
- Every task: build clean; `release_check.sh` OK; `--selftest`,
  `--shell-state-test`, `--menu-test`, `--ui-compliance-test` exit 0; lint
  ≤ baseline until 6c lowers it.
- No requirement is claimed PASS without its check running (R11.4 hard gate).

---

### Task 6a: R6.1 approval sheet + R6.3 sheet-stack guard

**Files:**
- Modify: `Sources/CowcatAI/ShellSetup.swift` (UIState: SheetCoordinator)
- Modify: `Sources/CowcatAI/ContentView.swift` (route the import sheet
  through the coordinator)
- Modify: `Sources/CowcatAI/RouterApprovalSheet.swift` (⌘↩ approve, no
  plain Return)
- Create: `--modal-test` flag path in `SelfTest.swift` + CowcatAIApp

**Interfaces:**
- `enum SheetKind { case lmStudioImport, routerApproval }`
- `SheetCoordinator.present(_:) -> Bool` (false + log when a sheet is
  active), `.dismiss()`, `@Published activeSheet: SheetKind?`

- [ ] **Step 1:** Write `--modal-test`: (a) presenting while active returns
  false; (b) dismissing clears; (c) RouterApprovalSheet source contains no
  `.keyboardShortcut(.defaultAction)` and its approve button carries
  `.keyboardShortcut(.return, modifiers: .command)`. Run — expect failure.
- [ ] **Step 2:** Implement SheetCoordinator in UIState; route the
  lmStudioImport sheet and the router-approval presentation through it.
- [ ] **Step 3:** Make "Use approval" ⌘↩-only; verify plain Return does
  not trigger it.
- [ ] **Step 4:** `--modal-test` passes; full gates. Commit
  `ui(u4): R6.1 no-Return approval and R6.3 sheet guard (Task 6a)`.

### Task 6b: R11.4 hard gate — transcript selection, copy, find, VoiceOver

**Files:**
- Modify: `Sources/CowcatAI/TranscriptRendering.swift`,
  `Sources/CowcatAI/Renderer.swift`, `Sources/CowcatAI/Markdown.swift`
- Modify: `docs/transcript-engine-memo.md` (record the spike decision)
- Create: selection/find/VoiceOver checks in the compliance selftest

**Interfaces:**
- Selection overlay: hit-test → attributed-text range → `NSPasteboard`
  (⌘C), OR an embedded `NSTextView` sibling for selection only.
- Find: ⌘F bar over the stored attributed string; highlight ranges via the
  same overlay.
- VoiceOver: one `NSAccessibilityElement` per transcript entry with role
  and status.

- [ ] **Step 1:** Confirm R11.5: Markdown.swift is the single parser for
  transcript and Markdown viewer (grep both call sites).
- [ ] **Step 2:** Time-boxed spike: (A) overlay hit-test vs (B) NSTextView
  sibling. Record the decision in the memo. If (A) fails, take the
  TextKit 2 fallback branch (full slice budget).
- [ ] **Step 3:** Write failing compliance checks for selection-range
  extraction, ⌘F highlight matching, and VoiceOver element exposure; run —
  expect failure.
- [ ] **Step 4:** Implement the winning approach; R11.1–R11.3 checks pass.
  Real VoiceOver pass stays PENDING (manual).
- [ ] **Step 5:** Full gates. Commit
  `ui(u4): transcript selection, copy, find, VoiceOver (Task 6b)`.

### Task 6c: R7/R8/R9 chrome audit + the 23-hex decision

**Files:**
- Modify: `Sources/CowcatAI/Markdown.swift` (18 hex),
  `Sources/CowcatAI/MarkdownViewer.swift` (5 hex), chrome views as found
- Modify: `scripts/ui_lint_baseline.json` only if hex is converted

- [ ] **Step 1:** Verify R7.1 (0 forced-dark hits) and audit R7.2–R7.4
  (standard materials; `accessibilityReduceTransparency` honored).
- [ ] **Step 2:** Decide the 23 hex: convert non-theme/non-amber hexes to
  semantic tokens, OR justify Markdown.swift/MarkdownViewer.swift as the
  transcript-theme exception and record the decision in §9 evidence. Do
  NOT silently re-baseline.
- [ ] **Step 3:** Verify R8.2 (every status pairs icon/text with color)
  and R9.1 (no `.font(.system(size:` in chrome; 1.2× scale only in the
  transcript theme).
- [ ] **Step 4:** Update baseline only if converted; ratchet exit 0.
  Commit `ui(u4): R7/R8/R9 chrome audit and hex decision (Task 6c)`.

### Task 6d: Compliance, evidence, ROADMAP close

**Files:**
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (R6.1, R6.3,
  R7.x, R8.x, R9.x, R11.x judged)
- Modify: `docs/ROADMAP.md` (U4 → Done)

- [ ] **Step 1:** Add structural checks for 6a/6b/6c outcomes.
- [ ] **Step 2:** Run all gates; record pass/pending/fail and lint totals
  in evidence (including the hex decision and R11 spike decision).
- [ ] **Step 3:** Commit `ui(u4): R6-R11 judged; U4 done (Task 6d)`.

## Self-review notes

- Reviewer correction: the 23 hex are in the content-model files, so the
  R8.1 transcript-theme exception probably covers them — 6c must decide and
  record, not silently re-baseline.
- SheetCoordinator is the single authority for sheet presentation (one
  authority per piece of state); both sheet call sites route through it.
- R11.4 is a hard gate: no PASS claim until selection, copy, find, and
  VoiceOver checks all pass; the TextKit 2 fallback is pre-budgeted.
- PENDING stays: R2.2, R5.x manual, R8.3 measured contrast, R11.3 real
  VoiceOver pass.
- U4 exit criterion: no-Return approval; transcript selection/copy/find/
  VoiceOver; system type/controls in chrome; lint ≤ baseline.