# UI Cleanup and Current-Release Documentation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fix the confirmed sidebar accessibility regression, remove confirmed dead UI code, and make the user documentation and screenshots match cowcat.ai v0.72.10.60.

**Architecture:** Keep the native sidebar and existing tool-window architecture intact. Fix the rendered provider row rather than restoring the obsolete bottom-strip chip, then document the UI users actually see. Capture screenshots from isolated, seeded demo workspaces so documentation never exposes real conversations, credentials, or private paths.

**Tech Stack:** SwiftUI, Python accessibility/UI test harnesses, Markdown, macOS window screenshots.

**Spec:** Maintainer request dated 2026-12-30: app bugfix/UI cleanup first, then a user-friendly documentation rewrite and updated screenshots for the current release.

## Global Constraints

- Current release remains cowcat.ai v0.72.10.60 and dispatcher 0.14.38; do not bump versions.
- Do not commit, push, publish a release, or replace the installed app without a direct order.
- Preserve `/Users/bunger/Documents/cowcat.ai/Workspace` and all real credentials and conversations.
- Use isolated temporary workspaces and friendly fictional demo content for UI automation and screenshots.
- Do not treat live-provider failures caused by unavailable models as app regressions.
- Do not convert blocking Skills safety sheets merely to reduce the sheet count.

## Review Focus

- Provider status must remain understandable through VoiceOver and UI automation after the old chip is removed; Task 1 exercises the real AX tree.
- Compact windows must retain composer and pane controls; Task 1 runs the main-window resize check.
- Documentation must not instruct users to find removed bottom-strip controls; Task 3 checks all user-facing references.
- Screenshots must show the current native shell without secrets, real user data, lorem ipsum, or probe copy; Task 4 includes visual review and privacy scanning.
- Verification must distinguish environmental live-provider gaps from reproducible app failures; Task 4 records only fresh evidence and named limitations.

---

### Task 1: Restore Provider-Row Accessibility and Remove Dead Status UI

**Files:**
- Modify: `Sources/CowcatAI/ConnectorStatus.swift`
- Test: `scripts/ui_exhaustive_tests.py` (existing `connector_chips_present` regression check)

**Interfaces:**
- Consumes: `ConnectorStatus.id`, `ConnectorStatus.tooltip`, and the existing `connector.<id>` AX contract.
- Produces: `ProviderStatusRow` exposes the same provider identifiers that automation and assistive tooling expect.

- [ ] **Step 1: Run the existing regression test before editing**
  Run `python3 scripts/ui_exhaustive_tests.py --only main`; expect 29/30 checks with `connector_chips_present — []`.
- [ ] **Step 2: Implement the minimal fix**
  Add `.accessibilityIdentifier("connector.\(status.id)")` to the rendered `ProviderStatusRow`; preserve its existing label and native sidebar styling.
- [ ] **Step 3: Verify the fix**
  Re-run the same command; expect 30/30 checks and no failures.
- [ ] **Step 4: Remove confirmed dead code as a behavior-neutral refactor**
  Remove the unreferenced `ConnectorChip`, its stale bottom-strip comment, and the unreferenced `verticalRule`/`horizontalRule` properties. Re-run the main phase and UI lint.

### Task 2: Verify the App Cleanup

**Files:**
- Modify only if fresh evidence requires it: `docs/ui-compliance-evidence.md`
- Refresh generated evidence: `dist/ui_exhaustive.json`, `dist/ui_automation.json`, `dist/ui_audit.json`

**Interfaces:**
- Consumes: the corrected native provider rows from Task 1.
- Produces: fresh build, headless, accessibility, and UI evidence for the unchanged release version.

- [ ] **Step 1: Run focused static and UI checks**
  Run `python3 scripts/ui_lint.py`, `python3 scripts/ui_automation_tests.py`, and the main exhaustive phase; require zero lint violations and no reproducible UI regressions.
- [ ] **Step 2: Build and run registered headless tests**
  Use the repository's debug build and self-test commands; record exact pass/fail counts and investigate any failure before changing code.
- [ ] **Step 3: Update compliance evidence only for changed behavior**
  Refresh the provider-row accessibility evidence and test date/results without rewriting unrelated requirements.

### Task 3: Rewrite User Documentation for v0.72.10.60

**Files:**
- Modify: `README.md`, `GUIDE.md`, `docs/WHAT-IS-THE-DISPATCHER.md`
- Review and modify where stale: `docs/ROADMAP.md`, `docs/DEVELOPING.md`, `docs/SENSITIVE.md`, `docs/GOOGLE-DRIVE.md`, `Dispatcher/README.md`, `Dispatcher/docs/API.md`

**Interfaces:**
- Consumes: current native sidebar, Settings scene, single-instance tool windows, uncapped router bounds, and window-local blank-draft behavior.
- Produces: task-oriented user instructions with consistent current-release terminology.

- [ ] **Step 1: Inventory user-facing drift**
  Search for bottom-strip/provider-chip wording, obsolete window/sheet instructions, hourly caps, old New Chat behavior, and version mismatches.
- [ ] **Step 2: Rewrite the primary user docs**
  Lead with install, first chat, choosing a model/workspace, Status controls, tools, Sensitive mode, dispatcher use, troubleshooting, and privacy. Keep contributor/release detail in contributor docs.
- [ ] **Step 3: Align supporting docs and image references**
  Update stale terminology and ensure every referenced screenshot exists and has useful alt text.
- [ ] **Step 4: Check documentation accuracy**
  Run the release consistency/documentation checks without tagging or releasing; manually compare instructions against the current UI.

### Task 4: Replace Screenshots and Run Final Verification

**Files:**
- Replace: `docs/images/main.png`, `settings.png`, `modelserver.png`, `router.png`, `research.png`, `skills.png`
- Create only if needed for reproducible capture: a focused helper under `scripts/`

**Interfaces:**
- Consumes: isolated launch and seeded demo helpers in `scripts/ui_automation_tests.py`, `scripts/ax_helper.swift`, and `scripts/ui_usage_journey.py`.
- Produces: six current-UI screenshots containing friendly fictional content and no private data.

- [ ] **Step 1: Capture the six current UI surfaces**
  Use an isolated app/workspace, consistent window size and appearance, and seeded content suitable for public documentation.
- [ ] **Step 2: Visually review every screenshot**
  Check clipping, focus, readable text, current native controls, demo-copy quality, and absence of keys/private paths/real conversations; recapture any failures.
- [ ] **Step 3: Run final verification**
  Run UI lint, UI automation, main exhaustive phase, build/self-tests, documentation consistency checks, and the release privacy scanner as applicable. Do not claim unavailable live-provider coverage passed.
- [ ] **Step 4: Restore the user's app state**
  Quit isolated test instances and relaunch `/Applications/cowcat.ai.app` without replacing its installed v0.72.10.60 build. Review the final diff and report changed files, verification evidence, and any limitations.
