# Session Memory & Skills Continuity (M1) — Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A cowcat.ai chat session in a workspace that carries `.engramory-memory/`
applies the standing rules recorded there without being told where memory lives,
and knows which skills exist — so an agent workflow survives moving from another
harness into cowcat.ai.

**Architecture:** New pure builder `AgentContext.build(workspaceURL:) -> String`
reads `<workspace>/.engramory-memory/MEMORY.md`, caps it to a byte budget, and
appends a bounded index of discovered skills (`SkillStore.discover`).
`ChatModel.send()` prepends the result as one **system** message per request;
it is never appended to `messages`, so transcripts and session files stay clean.
Both transports already carry system messages: the OpenAI-compatible path maps
every message through `jsonObject()`, and `LLMClient.geminiBody` folds them into
`systemInstruction`.

**Tech Stack:** Swift 6 / SwiftUI, Foundation; existing self-test harness.

**Spec:** `.plans/cowcat.ai-Session-Migration.md` (milestone M1), verified by V3.

## Global Constraints

- Never fail a send: missing folder, unreadable file or empty index yields `""`.
- Hard budget on injected text (default 4 KiB); truncate at a line boundary and
  say so in the block itself rather than cutting mid-sentence.
- Deterministic ordering: memory first, then skills sorted by name; no timestamps.
- No new settings key in v1 — always on when `MEMORY.md` exists, capped.
- The injected text is not persisted to session files and not shown as a message.
- New test flags must be registered in CI; the release gate enforces this.

## Review Focus

1. Workspace without `.engramory-memory/` — no system message at all (not an empty one).
2. Oversized `MEMORY.md` — truncated to budget, still valid markdown, no partial line.
3. Skills index — capped entry count; a workspace with 50 skills must not blow the budget.
4. Session round-trip — after sending, the stored session file contains only user/assistant/tool rows.
5. Gemini path — system text reaches `systemInstruction`, not a user turn.

---

### Task 1: AgentContext builder

**Files:** Create `Sources/CowcatAI/AgentContext.swift`; Test in `Sources/CowcatAI/SelfTest.swift`.

**Interfaces (produces):**
- `enum AgentContext { static func build(workspaceURL: URL, memoryBudgetBytes: Int = 4096, skillLimit: Int = 25) -> String }`

- [x] Steps: write failing checks in a new `--agent-context-test` selftest — missing folder → `""`; plain index returned verbatim; oversized file truncated at a line boundary with an explicit marker; skills listed by name and description, capped at `skillLimit`; ordering deterministic across runs. Watch RED, implement, GREEN, commit.

### Task 2: Inject into the chat request

**Files:** Modify `Sources/CowcatAI/ChatModel.swift` (`send()`), Test in `SelfTest.swift`.

- [x] Steps: expose a pure helper that returns `[ChatMessage]` for a given history plus context (so it is testable without a server); assert the system message is first, absent when empty, and never appended to the stored history; wire `send()` to use it. Watch RED, implement, GREEN, commit.
  Done as `AgentContext.apply(prefixes:to:)`; `ChatModel.runAgent` now builds its
  prefixes (context, capabilities, dispatcher hints) through it.

### Task 3: Register the gate

**Files:** Modify `Sources/CowcatAI/CowcatAIApp.swift`, `.github/workflows/ci.yml`.

- [x] Steps: register `--agent-context-test`; add the CI step; run `./scripts/release_check.sh` and confirm it passes with the new flag wired. Commit.
  Registered in `CowcatAIApp.swift` and `.github/workflows/ci.yml`; gate reports
  `OK - app 0.49.0, dispatcher 0.6.10, mobile 2.9.0, CI current`.

### Task 4: Verify against the real workspace (M0/V3)

- [ ] Steps: open this repository in cowcat.ai, ask "read `.engramory-memory/MEMORY.md` and list the standing rules" **without** naming a path; confirm it names *always ask before email*, *installer to Drive on every version change* and *publish releases only on direct order*. Record the result in the migration plan.
  Deferred by decision (2026-12-16): GUI verification is out of scope for now.
  The headless equivalent passes - `--agent-context-test` proves injection, budget
  handling and ordering, and this workspace's `MEMORY.md` (1,673 B) fits the 4 KiB
  budget with room to spare.

## Out of scope for M1

- Writing memory back (read-only injection); skill invocation from chat;
  per-workspace toggles; importing rules from outside `.engramory-memory/`.
