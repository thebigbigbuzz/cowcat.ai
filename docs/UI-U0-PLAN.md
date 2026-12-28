# UI U0 Foundation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans
> or subagent-driven-development to implement this plan task-by-task. Steps
> use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Land the U0 foundation for the native macOS UI conversion: a UI lint
ratchet in CI, a `--ui-compliance-test` selftest wired to R1–R12, and a
transcript-engine benchmark memo with a migration decision.

**Architecture:** Three independent deliverables that share one evidence file
(`docs/ui-compliance-evidence.md`). The lint ratchet is a Python script over
the Swift sources; the compliance selftest is a Swift app flag that asserts
structural properties and writes evidence; the transcript memo is a written
decision (Task 15) based on a benchmark harness added to the existing Metal
renderer path. No layout rework; chat/dispatcher behavior unchanged.

**Tech Stack:** Swift 5.9+/SwiftUI (macOS 14 floor), Python 3 (scripts/),
existing `release_check.sh` + `.github/workflows/ci.yml` gates, Metal
(existing `Renderer.swift`, `Shaders.swift`).

**Spec:** `docs/UI-REQUIREMENTS.md` (R1–R12, §9 verification matrix) and the
U0 row of `docs/ROADMAP.md` ("Next up: native macOS UI").

## Global Constraints

- Deployment floor macOS 14; no new third-party dependencies.
- Every phase leaves the app buildable and the current test suite green.
- No behavior changes to chat, dispatcher, workspace, memory, skills, mobile.
- Lint baseline may only shrink; never grows (enforced, not advisory).
- Amber remains the accent; R-requirement text lives in UI-REQUIREMENTS.md,
  not duplicated in code comments.
- `scripts/release_check.sh` must still pass: every registered test flag is
  run by CI or explicitly excluded.

## Review Focus

- The lint ratchet must not false-pass when a violation is introduced inside
  an allowlisted file (allowlist is per-line, not per-file).
- `--ui-compliance-test` must fail loudly when the evidence file is missing or
  stale, not silently pass.
- The benchmark memo must state a decision, not just numbers; U4 is blocked on
  it either way.
- CI must run the new selftest on both the arm64 and x86_64 lanes that already
  exist, or the exclusion list must say why not.
- The transcript benchmark must run without a live model server (synthetic
  transcript) so CI can execute it.

---

### Task 1: UI lint ratchet script + baseline

**Files:**
- Create: `scripts/ui_lint.py`
- Create: `scripts/ui_lint_baseline.json`
- Modify: `.github/workflows/ci.yml` (add ratchet step)
- Test: `scripts/test_ui_lint.py`

**Interfaces:**
- Produces: `ui_lint.py` exits 0 when the count of violations in
  `Sources/**/*.swift` is ≤ the baseline count, 1 otherwise; JSON output on
  `--json` with `{"violations": N, "by_rule": {...}, "new": [...]}`.
  Baseline JSON schema: `{"schema": 1, "violations": N, "rules": {...}}`.

Rules (each a named check; the list is the ratchet's vocabulary):
- `hex-color-in-chrome`: `Color(hex:` outside `SheetChrome.swift`'s AppTheme
  and transcript-theme files.
- `preferred-color-scheme-dark`: `.preferredColorScheme(.dark)` outside
  allowlisted transcript views.
- `custom-app-bar`: views named `*AppBar*` or the bottom status strip view.
- `sheet-count`: count of `.sheet(` call sites; baseline records the current
  number, U2/U3 shrink it, U4 asserts exactly two remain (R1.4).

- [ ] **Step 1: Write the failing test** — `scripts/test_ui_lint.py` asserts
  the rule detectors fire on synthetic Swift snippets (one violation each) and
  pass on clean snippets; asserts baseline-shrink semantics (baseline 5 + 1 new
  violation → exit 1; baseline 5 + 0 new → exit 0).

- [ ] **Step 2: Run to verify failure** —
  `python3 scripts/test_ui_lint.py` → FAIL (module missing).

- [ ] **Step 3: Implement `scripts/ui_lint.py`** — regex/AST-lite scanners per
  rule; per-line allowlist via `// ui-lint: allow <rule>` comments; writes
  `dist/ui_lint.json`.

- [ ] **Step 4: Generate the baseline** — run against the current tree, write
  `scripts/ui_lint_baseline.json`; record the current counts in the commit
  message.

- [ ] **Step 5: Wire CI** — add a step to `.github/workflows/ci.yml` running
  `python3 scripts/ui_lint.py --baseline scripts/ui_lint_baseline.json`;
  confirm `scripts/release_check.sh` still passes.

- [ ] **Step 6: Commit** — `git add scripts/ui_lint.py scripts/test_ui_lint.py
  scripts/ui_lint_baseline.json .github/workflows/ci.yml && git commit -m
  "ui(u0): lint ratchet with frozen baseline (Task 1)"`.

### Task 2: `--ui-compliance-test` selftest (R1–R12 structural checks)

**Files:**
- Create: `Sources/CowcatAI/UIComplianceSelfTest.swift`
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (register flag)
- Create: `docs/ui-compliance-evidence.md`
- Test: the flag itself (exit code + evidence output); registered in CI via
  `release_check.sh` rule 3.

**Interfaces:**
- Produces: app flag `--ui-compliance-test` that runs structural assertions
  (no network, no model server): menu-bar command coverage from the command
  catalog (R4.2), single Settings item (R4.3), sheet call-site census (R1.4),
  forced-appearance census (R7.1), status-dot icon/text pairing (R8.2 via
  source scan of the status view), and writes
  `docs/ui-compliance-evidence.md` with per-requirement PASS/PENDING/FAIL and
  the app version. Exit 0 only when no requirement marked "verified by this
  version" fails; PENDING is allowed for future milestones.

- [ ] **Step 1: Write the failing check** — add a temporary assertion that the
  evidence file exists and parses; run `--ui-compliance-test` → FAIL.

- [ ] **Step 2: Implement the selftest** — assertions above; evidence writer;
  PENDING states reference the owning milestone (U1–U5).

- [ ] **Step 3: Register the flag** in `CowcatAIApp.swift` next to the other
  selftests; confirm `release_check.sh` accepts it (CI must run it or list it
  in EXCLUDED with a reason).

- [ ] **Step 4: Run and verify** — `--ui-compliance-test` exits 0 with
  R1.4/R4.3/R7.1 census recorded and future items PENDING; evidence file
  committed.

- [ ] **Step 5: Commit** — `git commit -m "ui(u0): ui-compliance selftest and
  evidence file (Task 2)"`.

### Task 15: Transcript-engine benchmark + migration memo (hard gate for U4)

**Files:**
- Create: `scripts/transcript_bench.py`
- Modify: `Sources/CowcatAI/Renderer.swift` (benchmark hook, no behavior change)
- Create: `docs/transcript-engine-memo.md`
- Test: benchmark runs headless and reports frames/CPU.

**Interfaces:**
- Produces: `transcript_bench.py` drives the app with a synthetic transcript
  (no model server), records median frame time and CPU% at 1k/10k/100k
  entries, writes `dist/transcript_bench.json`; the memo records the decision
  (TextKit 2 migration vs. Metal+selection work) with measured numbers and the
  performance floor it was judged against.

**Performance floor (decision criterion, pinned here):** the chosen engine
must hold ≥30 fps at 10k entries on the reference dev machine with the window
at 980×640, and must support selection/copy/find/VoiceOver (R11.1–R11.3)
without a custom accessibility bridge. A Metal fallback that fails the
selection requirement cannot satisfy R11.4 (hard gate).

- [ ] **Step 1: Add the benchmark hook** — a `--transcript-bench` app flag that
  loads N synthetic entries and reports frame timing; no UI changes.

- [ ] **Step 2: Write `scripts/transcript_bench.py`** — launches the hook at
  1k/10k/100k, parses output, writes JSON; runs in CI's exclusion list if the
  runner cannot host a GUI (documented reason).

- [ ] **Step 3: Run the benchmark** on the dev machine; record numbers.

- [ ] **Step 4: Write the memo** — decision + numbers + floor comparison +
  what U4 must build under each branch; commit.

- [ ] **Step 5: Commit** — `git commit -m "ui(u0): transcript benchmark and
  engine memo (Task 15)"`.

### Task 16 (plan-level): Concurrency inventory stub

The 2026-12-25 review requires a concurrency inventory in U0/U4 ("each shared
mutable state object names its owner, actor/queue, and lock rationale"). U0
lands the stub so U1's decomposition starts from it.

**Files:**
- Create: `docs/concurrency-inventory.md`

- [ ] **Step 1: Inventory pass** — list every `@unchecked Sendable`, `NSLock`,
  global cache in `Sources/` (grep-verified), each with current owner and a
  PENDING owner assignment for U1/U4.

- [ ] **Step 2: Commit** — `git commit -m "ui(u0): concurrency inventory stub"`.

## Self-review notes

- Spec coverage: U0 exit criteria map to Tasks 1, 2, 15; the review-integration
  concurrency row maps to Task 16. R-requirements definitions live in
  `docs/UI-REQUIREMENTS.md`, referenced, not duplicated.
- Type consistency: evidence-file name, flag names, and JSON schemas are fixed
  above and reused across tasks.
- The lint baseline is frozen at first landing; later tasks only shrink it.