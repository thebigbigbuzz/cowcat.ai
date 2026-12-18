# M2 Import Fidelity — design (preserve + continue)

Status: Draft for approval · Date: 2026-12-18 · Scope: cowcat.ai macOS app
Plan owner: agent · Reviewer: user (approval gate)

## Goal

Moving the user's workflow into cowcat.ai is the top priority. M2 makes an
imported Bionic session round-trip **faithfully** and lets it **resume** —
a new turn runs correctly without context corruption. Approach chosen: **A.
Preserve + continue** (trust recorded tool outputs; do not re-run them).

## Hard constraint (standing, 2026-12-18)

LM Studio **endpoints** are allowed (talk to it as an OpenAI-compatible model
server). **No LM Studio or LM Link code or resources — ever**, on any path
(import, tests, runtime). The import path is cowcat.ai self-contained: pure
Foundation/SQLite read + cowcat.ai serialization.

## In scope (added 2026-12-18)

- **Skill import (newer or missing).** When moving the workflow in, also bring
  existing skills into cowcat.ai if they are newer or not already present. Rule:
  never overwrite a cowcat.ai skill with an older copy. Source vs installed
  version compared via declared front-matter version (else file mtime). New
  `--import-skills` path, test `--import-skills-test`.

## Out of scope now

- Attachments / images (stays `[attachment omitted]`).
- Re-executing historical tool calls (Option B parity).
- Workspace file sync (W1 — deferred behind the move).
- Native UI (U0–U5 — deferred behind the move).

## Session model expansion (`ChatModel.swift`)

Extend `StoredMessage` with **optional** fields (old stored sessions still
decode; `StoredSession` unchanged):

```swift
struct StoredMessage: Codable {
    var role: String
    var text: String
    var toolCallId: String?
    var toolName: String?
    var toolCalls: [ToolCall]?
    // --- M2 additions (all optional, so existing files decode) ---
    var order: Int = 0                 // source interleaving order
    var reasoning: String? = nil       // per-message reasoning/thought
    var hidden: Bool = false           // preserved system/context visibility
    var toolStdOut: String? = nil      // tool stdout (separate from stderr)
    var toolStdErr: String? = nil      // tool stderr
    var exitCode: Int? = nil           // tool exit status
    var cancelled: Bool = false        // interrupted/cancelled call (not clean failure)
    var isError: Bool = false          // recorded result flagged an error
}
```

Rationale: all additive and optional → backward compatible, no migration.

## Importer changes (`BionicImporter.swift` — `parseEntries`)

Replace the "drop-and-count" mapping for these entry types with faithful carry:

- `reasoning` part → `message.reasoning` (was skipped).
- `hidden == true` entries → import with `hidden = true` (was dropped). They
  remain hidden in UI and are excluded/included from LLM context identically
  to their source visibility.
- `toolCallResult` → split `toolStdOut`/`toolStdErr`, capture `exitCode`,
  `isError`, and an interrupted/cancelled marker when present (was one glued
  text block).
- Preserve source `order` for every message so assistant/tool rows keep their
  interleaving incl. parallel calls (was serialization-order dependent).
- Keep `[attachment omitted]` for attachments now.
- Keep the read-only snapshot + workspace-only writes and the idempotent
  skip of existing sessions. No LM Studio/LM Link code added.

## Fidelity tests (`--import-bionic-test` / new flags)

1. **Reorder-interleave test.** A multi-turn session with N parallel tool
   calls in one assistant message and out-of-order results keeps exact
   ordering; no collapse into sequential turns (per-message `order`).
2. **Context-Diff test (Gemini#2).** Import a session, trigger one immediate
   turn, assert the raw LLM prompt payload matches the source payload
   byte-for-byte (no injected metadata inflating context / corrupting cache).
3. **Corpus Round-Trip-Diff test (Gemini#2).** Bulk import over a fixture
   archive; assert tool payload strings (`toolStdOut`/`toolStdErr`/arguments)
   survive byte-exact (no whitespace/CRLF/pretty-print mutation).
4. **Cancellation-preserved test.** A cancelled tool call imports as
   `cancelled = true`, not as a clean success/failure.
5. **Resumability test.** Imported session accepts a new tool-executing turn
   and produces a valid completion with no context corruption (Option A).
6. **Constraints test.** Assert import runs with no LM Studio/LM Link CLIs or
   libraries available/invoked (self-contained path).

Every new flag registered in `CowcatAIApp.swift` and wired into
`scripts/release_check.sh`; CHANGELOG + GUIDE + ROADMAP updated.

## Sequencing / dependencies

- `StoredMessage` expansion is additive; UI rendering should ignore new fields
  on old messages and (later) display reasoning/hidden per existing patterns.
- Test-first: write the failing fidelity tests on a fixture DB before the
  importer changes (per the TDD workflow in the plan).

## Open questions for the plan stage

- Rendering details for hidden/reasoning in the three panes (existing model
  has no per-message reasoning field; plan how it is shown without breaking
  the custom transcript).
- Whether `order` needs to be emitted when serializing to the model payload
  (likely not — it is a render/source-order concern only).
