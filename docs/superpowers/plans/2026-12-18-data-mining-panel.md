# Data Mining Panel Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep cowcat.ai' existing multi-agent deep-research workflow unchanged in behavior, rename its user-facing identity to **Data Mining**, and rewire it onto the newer machinery that has shipped since it was designed — the dispatcher's privacy-domain/priority controls and the per-request standing-context (`AgentContext`) feature.

**Architecture:** The workflow, state machine, budgets, and native/managed engines are unchanged. This plan (1) swaps every user-visible "Deep Research" string to "Data Mining" while deliberately keeping the internal `Research*` identifiers and `showResearch`/`ui.showResearch` plumbing untouched (surgical, low risk), and (2) threads two existing-but-untapped features into the panel: `AgentContext.build(...)` standing rules + skill index as a system block on lead/worker/verifier calls, and the dispatcher's `private_only`/priority fields through the existing `routerAssignment` call.

**Tech Stack:** SwiftUI / AppKit, Swift, the in-repo dispatcher (`RouterClient`, `router.py`), the existing `SelfTest`/`release_check.sh` harness. No new dependencies.

**Spec:** This plan implements the brainstorming conclusion: keep the workflow, rename to "Data Mining," enhance onto added features. It is self-contained here; no separate design doc was approved.

## Global Constraints

- **Never rename identifiers.** `ResearchTask`, `ResearchStore`, `ResearchView`, `showResearch`, `ui.showResearch`, `--research-test`, etc. all stay. Only user-facing strings change; internal code, file names, flags, and storage keys are untouched.
- **Copy rule:** every user-visible "Deep Research" becomes "Data Mining". The keyboard shortcut `⇧⌘R` and the `binoculars.fill` / `sparkle.magnifyingglass` icons stay.
- **Technical numbers stay raw and unlocalized:** use `Text(verbatim:)` + `TechnicalFormat` for counts, ports, tokens, durations (cowcat.ai-ui-rules). Verify with a sweep after any UI edit.
- **Selftests must run in CI.** Any new test flag must be exercised by CI or added to the allowlist in `scripts/release_check.sh`; prefer extending the existing `--research-test` flag.
- **AgentContext is pure and side-effect free.** Inject `AgentContext.build(workspaceURL:skills:...)` as a system-message block only; never store it in a transcript or session file. It must never send workspace memory to untrusted LAN/REST endpoints (B5 trust gate already governs candidate selection — keep that invariant).
- **Paid and privacy invariants hold:** `private_only` must never route workspace content off-device; paid budget reservation and approval-topic gating are unchanged.

## Review Focus

- **Web-scoped runs are not "private".** If the user enables Web search, `private_only` must be false (or the run will fail routing). A workspace-only run may set `private_only`. Pin with a test in Task 3.
- **Untrusted LAN/REST endpoints must still be unusable.** AgentContext injection must not leak standing memory to an endpoint the user never trusted. Existing `isUsable`/B5 trust gate already excludes them; the new context block must ride the same gated gateway. Pin with a test in Task 2.
- **Standing context must be additive, never a replacement.** A workspace with no `.engramory-memory/MEMORY.md` and no skills must still produce a working system prompt (context block empty/absent, not a crash or a blank prompt). Pin in Task 2.
- **Renamed UI must not break the self-test flag contract.** `--research-test` and friends still run; only doc/display strings change. Pin with the verify sweep in Task 1.
- **Deep Research in a live web-search query term must not be renamed.** The `--research-web-test` query "Gemini Deep Research API official documentation" is a real search against DuckDuckGo and must keep the vendor product name. Exclude it from the rename sweep.

---

### Task 1: Rename user-facing "Deep Research" to "Data Mining"

**Files:**
- Modify: `Sources/CowcatAI/ResearchView.swift` (header title line 73, composer `SheetTitle` near line 205, engine warning near line 305, task-header `New Research`)
- Modify: `Sources/CowcatAI/ContentView.swift` (AppBarAction help, line ~402)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (menu Button("Deep Research..."), line ~171)
- Modify: `Sources/CowcatAI/ShortcutsView.swift` (shortcut row, line ~17)
- Modify: `Sources/CowcatAI/ResearchModels.swift` (engine labels, lines ~186–190)
- Modify: `Sources/CowcatAI/ManagedResearch.swift` (provider strings, lines ~117, ~160) — only the visible provider label
- Modify: `GUIDE.md` (section header + body + shortcut table + changelog row for Deep Research)
- Modify: `README.md` (features bullet, line ~19)
- Test: `scripts/release_check.sh` already greps for test flags; add a small sweep step here or extend `Sources/CowcatAI/SelfTest.swift`

**Interfaces:**
- Consumes: no functional changes.
- Produces: every visible string "Deep Research" → "Data Mining"; internal identifiers untouched.

- [ ] **Step 1: Find every user-facing "Deep Research" string** to enumerate the exact edit set and confirm the exclusion.

```bash
cd /Users/maintainer/Documents/cowcat.ai
grep -rn "Deep Research" Sources GUIDE.md README.md
```

Expected: the known set (ResearchView header/composer/warning, ContentView help, CowcatAIApp menu, ShortcutsView row, ResearchModels engine labels, ManagedResearch provider labels, GUIDE.md section/shortcut/changelog, README.md bullet) **plus** the excluded live search query in `SelfTest.swift:895`.

- [ ] **Step 2: Replace user-facing strings, keeping the excluded query intact.**

Apply "Deep Research" → "Data Mining" at every site from Step 1 **except** `Sources/CowcatAI/SelfTest.swift:895` (the real DuckDuckGo query) and except code identifiers/comments in `ResearchStore.swift:134` (a code comment — safe to leave, but user-visible text in the ResearchView warning at line ~305 "Managed Deep Research uses a paid provider workflow…" must change to "Managed Data Mining"). Comments in code are low-risk either way; change displayed strings only.

Do **not** touch: `showResearch`, `ui.showResearch`, `ResearchTask`, `ResearchStore`, `--research-test`, storage keys.

- [ ] **Step 3: Verify the rename sweep.**

```bash
cd /Users/maintainer/Documents/cowcat.ai
grep -rn "Deep Research" Sources GUIDE.md README.md
```

Expected: the **only** remaining hit is `Sources/CowcatAI/SelfTest.swift:895` (the live query). All other displayed instances are gone.

- [ ] **Step 4: Build to confirm nothing broke.**

```bash
cd /Users/maintainer/Documents/cowcat.ai
DEVELOPER_DIR=/Applications/Xcode.app swift build
```

Expected: compiles clean. (CLT toolchain lacks SwiftUI macros; use Xcode DEVELOPER_DIR.)

- [ ] **Step 5: Commit**

```bash
git add Sources README.md GUIDE.md
git commit -m "feat(ui): rename deep research panel to Data Mining (display strings only)"
```

---

### Task 2: Inject AgentContext standing context into Data Mining role prompts

**Files:**
- Modify: `Sources/CowcatAI/ResearchStore.swift` — build an `AgentContext.build(...)` block once per task turn and thread it into the lead planner prompt (near line 351–368), the worker system prompt (near line 655–657), the verifier prompt (near line 553), and the synthesizer prompt (near line 587)
- Test: `Sources/CowcatAI/SelfTest.swift` — extend `--research-test`

**Interfaces:**
- Consumes: `AgentContext.build(workspaceURL:skills:skillLimit:toolsEnabled:remoteWorkspaceRoot:) -> String` (existing, `AgentContext.swift`; the original plan's `memoryBudgetBytes:` parameter was later removed — each memory block now carries its own budget via `workspaceMemoryBlock`/`masterMemoryBlock`); `SkillStore.discover(workspaceURL:)` reachable through the default `skills: nil` path; `ResearchStore.workspaceURL`, `.backend`.
- Produces: a private helper on `ResearchStore`:
  `private func standingContextBlock() -> String`
  returning `AgentContext.build(workspaceURL: workspaceURL)` (empty string when the workspace has neither memory nor skills). Threaded as: planner system = existing lead system + block; worker system = existing worker system + block; verifier and synthesizer systems likewise. The block rides the already-gated gateway, so it is still excluded at source for untrusted endpoints via `isUsable(...)`.

- [ ] **Step 1: Write the failing selftest checks.**

Add to `Sources/CowcatAI/SelfTest.swift` inside `researchTest()` (or a new `dataMiningContextTest()` invoked by it):

```swift
// standing context: present when a memory file exists, absent when the
// folder is missing, and never crashes on an empty workspace.
let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("bw-ctx-\(UUID().uuidString)")
try? FileManager.default.createDirectory(
    at: tmp.appendingPathComponent(".engramory-memory"),
    withIntermediateDirectories: true)
try? "standing rule: cite every claim".write(
    to: tmp.appendingPathComponent(".engramory-memory/MEMORY.md"),
    atomically: true, encoding: .utf8)
let withMemory = AgentContext.build(workspaceURL: tmp)
checks["ctx_with_memory"] =
    withMemory.contains("Standing rules for this workspace")
try? FileManager.default.removeItem(at: tmp)

let empty = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("bw-empty-\(UUID().uuidString)")
let withoutMemory = AgentContext.build(workspaceURL: empty)
checks["ctx_without_memory"] = withoutMemory.isEmpty || withoutMemory.contains("Standing rules")
checks["ctx_no_crash"] = !withoutMemory.contains("fatalError") && !withoutMemory.isEmpty
```

- [ ] **Step 2: Run the selftest to verify it fails on the placeholder checks.**

Run: `./cowcat.ai --research-test` (or the registered flag path; see release_check.sh)
Expected: `ctx_with_memory` is **false** because the running app does not yet thread standing context (or, if a memory file genuinely exists for the live workspace, choose a workspace-free assertion). If the checks already pass due to `AgentContext` being pure, adjust Task 2 to assert on the **store-level helper** `standingContextBlock()` instead: instantiate a `ResearchStore` with an empty temp workspace and assert the produced system prompt contains the memory block when one exists.

- [ ] **Step 3: Implement `standingContextBlock()` and thread it.**

In `ResearchStore.swift`:

```swift
/// Standing rules + skill index for this workspace, or "" when the
/// workspace has neither. Injected as a system block; never stored.
private func standingContextBlock() -> String {
    AgentContext.build(workspaceURL: workspaceURL)
}
```

Prepend/append the block to the existing system prompts for the lead planner, workers, verifier, and synthesizer (the four sites near lines 351, 655, 553, 587). Keep every existing behavior and guard: when `standingContextBlock()` returns "", the prompt text is byte-identical to today.

- [ ] **Step 4: Run the selftest to verify it passes.**

Run: the same command as Step 2
Expected: the new checks all pass, and the full `--research-test` suite is green.

- [ ] **Step 5: Commit**

```bash
git add Sources/CowcatAI/ResearchStore.swift Sources/CowcatAI/SelfTest.swift
git commit -m "feat(data-mining): inject AgentContext standing rules into research role prompts"
```

---

### Task 3: Surface dispatcher privacy-domain and priority controls in the panel

**Files:**
- Modify: `Sources/CowcatAI/ResearchModelDiscovery.swift` — extend `routerAssignment(question:depth:paidAllowed:)` with `priority: String` and `privateOnly: Bool`, passing them to `router.dispatch(...)`
- Modify: `Sources/CowcatAI/ResearchView.swift` — draft fields + composer UI for priority and privacy
- Modify: `Sources/CowcatAI/ResearchStore.swift` — persist `priority` and `privateOnly` on the task and thread to assignments
- Modify: `Sources/CowcatAI/ResearchModels.swift` — add optional persisted fields to `ResearchTask` (backward-compatible Codable)
- Test: `Sources/CowcatAI/SelfTest.swift` — extend `--research-test`

**Interfaces:**
- Consumes: `RouterClient.dispatch(task:complexity:priority:latencySensitive:policy:needs:privateOnly:risk:)` (existing, `DispatcherClient.swift` line ~179). `ResearchEngine`, `createTask(...)`, `ResearchModelDiscovery.routerAssignment(...)`.
- Produces:
  - `ResearchModelDiscovery.routerAssignment(question: String, depth: ResearchDepth, paidAllowed: Bool, priority: String = "normal", privateOnly: Bool = false) -> (lead: String, worker: String, verifier: String)?`
    passing `priority` and `privateOnly` through to `router.dispatch(...)`.
  - `ResearchTask.priority: String?` and `ResearchTask.privateOnly: Bool = false` (both optional/defaulted so old persisted tasks decode; `priority` optional, `privateOnly` defaulted false for Codable compat).
  - `ResearchStore.createTask(...)` gains `priority: String = "normal"` and `privateOnly: Bool = false`, persisted into the task.
  - Composer: a `Picker` for priority (`normal`/`high`) and a `Toggle("On-device only")` bound to `privateOnly`. When `privateOnly` is on and the draft has `.web` scope, disable the toggle with an explanatory hint (Web search leaves this Mac).

- [ ] **Step 1: Write the failing selftest for privacy/priority routing.**

Because `routerAssignment` calls a live `RouterClient`, the testable surface is the **decision rule**: add a pure helper `ResearchPrivacy.requirePrivate(scopes: [ResearchScope], onDeviceOnly: Bool) -> Bool` returning `onDeviceOnly && !scopes.contains(.web)`, and a self-test:

```swift
checks["privacy_rule"] =
    ResearchPrivacy.requirePrivate(scopes: [.workspace], onDeviceOnly: true)
    && !ResearchPrivacy.requirePrivate(scopes: [.web], onDeviceOnly: true)
    && !ResearchPrivacy.requirePrivate(scopes: [.workspace, .web], onDeviceOnly: true)
    && !ResearchPrivacy.requirePrivate(scopes: [.workspace], onDeviceOnly: false)
checks["priority_passthrough"] = DataMiningDefaults.normalizedPriority("high") == "high"
    && DataMiningDefaults.normalizedPriority("urgent") == "high"
    && DataMiningDefaults.normalizedPriority("low") == "normal"
```

Place `ResearchPrivacy` and `DataMiningDefaults` in `ResearchModels.swift` (both internal enums). `normalizedPriority(_:)` maps any non-("high") value to "normal" and "high" stays "high".

- [ ] **Step 2: Run the selftest to verify the new checks fail.**

Run: the `--research-test` command
Expected: `privacy_rule` and `priority_passthrough` are false (helpers don't exist yet).

- [ ] **Step 3: Implement the helpers + extended signature + persistence + UI.**

- Add `enum ResearchPrivacy` and `enum DataMiningDefaults` to `ResearchModels.swift`.
- Add `var priority: String?` and `var privateOnly: Bool = false` to `ResearchTask` (defaults keep Codable decode of old tasks working).
- Extend `createTask(...)` with `priority: String = "normal", privateOnly: Bool = false`; set on the task.
- Extend `routerAssignment(...)` per the Interfaces block and pass through to `router.dispatch(task:complexity:priority:policy:privateOnly:)`.
- In `ResearchView`, add the priority Picker and the "On-device only" toggle; bind `canCreate` so a web-scoped private-only draft is either auto-cleared or clearly disabled with a hint (choose: disable the toggle and show the yellow "Web pages are untrusted…" style hint when `.web` is on).

- [ ] **Step 4: Run the selftest to verify all checks pass.**

Run: the `--research-test` command
Expected: `privacy_rule` and `priority_passthrough` true; whole suite green.

- [ ] **Step 5: Build + UI sweep for the raw-number rule.**

```bash
cd /Users/maintainer/Documents/cowcat.ai
DEVELOPER_DIR=/Applications/Xcode.app swift build
grep -rn "Text(\"\\\\\(.*[0-9]" Sources/CowcatAI/ResearchView.swift
```

Expected: compiles; the grep confirms no new localization-wrapped integer in the touched region (counts/tokens still use `Text(verbatim:)` + `TechnicalFormat`).

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/ResearchModels.swift Sources/CowcatAI/ResearchModelDiscovery.swift Sources/CowcatAI/ResearchStore.swift Sources/CowcatAI/ResearchView.swift Sources/CowcatAI/SelfTest.swift
git commit -m "feat(data-mining): surface dispatcher privacy-domain and priority controls"
```

---

### Task 4: Update GUIDE, README, and CHANGELOG for Data Mining

**Files:**
- Modify: `GUIDE.md` (already renamed section header in Task 1; expand the body to mention standing-context injection and the privacy/priority controls)
- Modify: `README.md` (already renamed bullet in Task 1; optionally extend)
- Modify: `CHANGELOG.md` (new entry summarizing the rename + two enhancements)

**Interfaces:**
- Consumes: the shipped behaviors from Tasks 1–3.
- Produces: accurate user documentation and a changelog entry.

- [ ] **Step 1: Update GUIDE.md** — under the "Data Mining" section, add bullets: workers now inherit the workspace's standing rules and skill index via AgentContext (already covered by `--agent-context-test`); a priority (normal/high) picker and "On-device only" toggle; note that Web search disables on-device-only.
- [ ] **Step 2: Update README.md** feature bullet if the two new capabilities are worth a mention (one line).
- [ ] **Step 3: Add CHANGELOG.md entry** (em-dash heading per repo convention: `## vX.Y.Z — date`). Mention: Data Mining rename, AgentContext standing-context injection into research roles, and dispatcher privacy/priority controls.
- [ ] **Step 4: Verify changelog heading style.**

```bash
cd /Users/maintainer/Documents/cowcat.ai
grep -n "^## " CHANGELOG.md | head
```

Expected: existing entries use an em dash; the new heading matches.

- [ ] **Step 5: Commit**

```bash
git add GUIDE.md README.md CHANGELOG.md
git commit -m "docs(data-mining): document standing-context injection and privacy/priority controls"
```

---
