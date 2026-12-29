# Milestone U5 "Identity & verification" Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans.
> Spec: `docs/UI-REQUIREMENTS.md` R12 + §9 matrix; exit criterion in
> `docs/ROADMAP.md`. Final milestone; U0–U4 are Done.

**Goal:** About/Help/copyright identity lands; the U5 matrix is automated
where headless and recorded as PENDING with instructions where manual;
evidence and docs close the workstream.

**Repo notes (verified):** No About command, no Help menu item, no
NSHumanReadableCopyright. make_app.sh already builds a complete iconset
(16/32/128/256/512 + @2x) from --export-icon via sips/iconutil — R12.1 is
already satisfied; verify, don't rebuild. ShortcutsView generates from
MenuCatalog (R12.3 done). check_project_identity.py exists and passes.
Compliance 22 pass / 3 pending / 0 fail. Lint baseline 0.

## Global Constraints

- macOS 14 floor; no new dependencies; chat/dispatcher behavior unchanged.
- Every task: build clean; `release_check.sh` OK; all test flags exit 0;
  lint ≤ baseline (0).
- PENDING is recorded, never faked: manual GUI items stay PENDING with
  one-line instructions.

---

### Task 7a: R12.2 identity (About, Help, copyright) + R12.1 verification

**Files:**
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (commands)
- Modify: `scripts/make_app.sh` (Info.plist copyright)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (R12 checks)

**Interfaces:**
- `CommandGroup(replacing: .appInfo)` → About panel (name, version,
  copyright, links)
- `CommandGroup(replacing: .help)` → "cowcat.ai Help" opening documentation
- `NSHumanReadableCopyright` in the generated Info.plist

- [ ] **Step 1:** Add failing R12 checks to the compliance selftest:
  About command present, Help menu item present, copyright string present,
  iconset completeness (the make_app.sh sips/iconutil path lists all sizes).
  Run — expect failure.
- [ ] **Step 2:** Implement the About panel (orderFrontStandardAboutPanel
  with options: applicationName, version, copyright, credits/links) and the
  Help menu item (opens GUIDE.md via NSWorkspace, or a bundled help URL).
- [ ] **Step 3:** Add NSHumanReadableCopyright to the Info.plist heredoc in
  make_app.sh.
- [ ] **Step 4:** Verify R12.1: the iconset path is complete — record as
  already-satisfied.
- [ ] **Step 5:** R12 checks pass; full gates. Commit
  `ui(u5): About/Help/copyright identity; R12.1 verified (Task 7a)`.

### Task 7b: U5 matrix automation

**Files:**
- Modify: `scripts/ui_automation_tests.py` (AX audit, keyboard audit)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (U5 rows)

- [ ] **Step 1:** Extend ui_automation_tests.py: (a) AX audit — zero
  unlabeled interactive controls in the main shell; (b) key-equivalent /
  focus-chain reachability audit for Full Keyboard Access.
- [ ] **Step 2:** Run the script against the built bundle; verify the new
  checks execute and report accurately.
- [ ] **Step 3:** Update --ui-compliance: automatable U5 rows judge PASS;
  manual-only rows (VoiceOver traversal; Light/Dark/Increase Contrast/Reduce
  Transparency screenshots in empty/loading/error states) stay PENDING with
  one-line instructions.
- [ ] **Step 4:** Full gates. Commit
  `ui(u5): U5 matrix automation (Task 7b)`.

### Task 7c: Evidence, docs, workstream close

**Files:**
- Modify: `docs/ui-compliance-evidence.md`, `GUIDE.md`, `README.md`,
  `CHANGELOG.md`, `docs/ROADMAP.md`

- [ ] **Step 1:** Record the full U5 matrix evidence: R12.1 iconset, R12.2
  About/Help/copyright, R12.3 ShortcutsView, AX audit output, keyboard audit
  output, explicit PENDING entries with instructions.
- [ ] **Step 2:** Update GUIDE.md (Help/About/keyboard/accessibility notes),
  README.md (redesign complete), CHANGELOG.md (U5 release notes).
- [ ] **Step 3:** Mark ROADMAP U5 done and the workstream complete.
- [ ] **Step 4:** Final gates: check_project_identity, lint 0, compliance
  0 fail. Commit `ui(u5): evidence and docs; U5 done — workstream complete
  (Task 7c)`.

## Self-review notes

- R12.1 is already satisfied (complete iconset via make_app.sh); verify and
  record, do not rebuild.
- R12.3 is already satisfied (ShortcutsView from MenuCatalog).
- PENDING stays: VoiceOver traversal, appearance screenshots, R2.2 Full
  Keyboard Access manual confirmation, R8.3 measured contrast.
- U5 exit criterion: layered icon + About/Help/plist; matrix pass; evidence
  and GUIDE/README/CHANGELOG updated.