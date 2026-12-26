# M2 Import Fidelity Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Imported Bionic sessions round-trip faithfully (reasoning, hidden entries, tool stdout/stderr/exit/cancel, source ordering) and resume cleanly.

**Architecture:** Extend `StoredMessage` with optional fields (additive, backward-compatible) and stop flattening-and-dropping those entry types in `BionicImporter.parseEntries`. Test-first via new self-test fixtures under `--import-bionic-test`, wired into `release_check.sh`.

**Tech Stack:** Swift 5.10, Foundation, SQLite3 (read-only snapshot). No new SwiftPM deps; no LM Studio/LM Link code.

**Spec:** [`docs/superpowers/specs/2026-12-18-m2-import-fidelity-design.md`](../specs/2026-12-18-m2-import-fidelity-design.md)

## Global Constraints

- **No LM Studio or LM Link code/resources — ever** (standing 2026-12-18). LM Studio *endpoints* are allowed as a model server; none of their code/libraries/CLI/resources may be used on any path, including import and tests.
- Import is read-only on Bionic data: snapshot copy replayed to a plain journal; source `ng-sessions.sqlite`/WAL never opened for write by SQLite.
- All `StoredMessage` additions are **optional** with defaults; existing stored sessions must decode unchanged (no migration).
- `order` is a render/source-order concern only — it is **not** sent to the model payload.
- Every new selftest flag registered in `CowcatAIApp.swift` and run by CI or listed in `release_check.sh`; CHANGELOG, GUIDE, ROADMAP updated.
- Attachments/images stay `[attachment omitted]` in this milestone.

## Review Focus

1. **Cancelled/interrupted tool calls** must import as `cancelled`, not as clean success or error → Task 3 test asserts `cancelled == true` and normal `exitCode`/`isError` semantics.
2. **Parallel multi-tool interleave** in one assistant message must keep exact source order, not collapse/split → Task 2 test asserts per-message `order` sequence matches fixture.
3. **Byte-exact tool payloads** (no whitespace/CRLF/pretty-print mutation) across imports → Task 4 Corpus Round-Trip asserts tool payload strings identical byte-for-byte.
4. **Hidden entries stay hidden and consistent with context** (included/excluded identically to source visibility) → Task 2 test asserts `hidden` flag preserved, and Task 5 resumability payload does not leak hidden entries.
5. **Re-import idempotency with new fields** — re-running import on the same session yields zero diffs, no duplicate entries, no ID churn → Task 4 asserts idempotent second import with the expanded model.

---

### Task 1: Expand `StoredMessage` with optional fidelity fields

**Files:**
- Modify: `Sources/CowcatAI/ChatModel.swift` (`struct StoredMessage`, line ~4)
- Test: covered by existing `--import-bionic-test` decode + new fixture in later tasks (this is data-model only; no new behavior to assert beyond Codable round-trip)

**Interfaces:**
- Produces: `StoredMessage` gains `order: Int = 0`, `reasoning: String? = nil`, `hidden: Bool = false`, `toolStdOut: String? = nil`, `toolStdErr: String? = nil`, `exitCode: Int? = nil`, `cancelled: Bool = false`, `isError: Bool = false`. All Codable, all with defaults.

- [x] **Step 1: Write the failing decode/round-trip test** — a fixture JSON containing **none** of the new fields decodes into `StoredMessage` with default values; a fixture containing all new fields decodes and re-encodes losslessly.
- [x] **Step 2: Run to verify it fails** — run: `swift build && .build/debug/CowcatAI --import-bionic-test`; currently no new fields exist so decode of them fails. Expected: FAIL.
- [x] **Step 3: Implement the field additions** on `StoredMessage` in `Sources/CowcatAI/ChatModel.swift` (optional + defaults as listed in Interfaces).
- [x] **Step 4: Run to verify it passes** — expected: PASS (old fixtures still decode; new fields round-trip).
- [x] **Step 5: Commit**

```bash
git add Sources/CowcatAI/ChatModel.swift
git commit -m "feat(import): optional fidelity fields on StoredMessage"
```

---

### Task 2: Carry reasoning, hidden, and ordering in `parseEntries`

**Files:**
- Modify: `Sources/CowcatAI/BionicImporter.swift` (`parseEntries`, `entryChain`, `ParsedMessages`)
- Modify: `Sources/CowcatAI/BionicImportSelfTest.swift` (fixture + assertions)
- Test: `--import-bionic-test`

**Interfaces:**
- Consumes: `StoredMessage.order/reasoning/hidden` from Task 1.
- Produces: `parseEntries` now sets `order` (0-based source index) on every message, `reasoning` from the `reasoning` part, `hidden` from entry visibility.

- [x] **Step 1: Write the failing test** — extend the fixture with: (a) one assistant message containing **two parallel** `toolCallRequest` parts; (b) a `reasoning` part on an assistant message; (c) one `hidden == true` entry. Assert: message `order` sequence is `0,1,2,...` matching source entry order (parallel calls stay within one assistant message with both toolCalls); `reasoning` string captured; hidden message has `hidden == true` and is still present in `stored.messages` with correct role/text.
- [x] **Step 2: Run to verify it fails** — expected: FAIL (reasoning skipped, hidden dropped, no order field).
- [x] **Step 3: Implement** in `parseEntries`: assign sequential `order` as entries are appended; set `reasoning` from `reasoning` part; stop `continue`-skipping `hidden` messages — import them with `hidden = true`; retain the `skipped` counters only for genuine non-message/unparsed types.
- [x] **Step 4: Run to verify it passes** — expected: PASS.
- [x] **Step 5: Commit**

```bash
git add Sources/CowcatAI/BionicImporter.swift Sources/CowcatAI/BionicImportSelfTest.swift
git commit -m "feat(import): preserve reasoning, hidden entries, source ordering"
```

---

### Task 3: Tool execution fidelity (stdout/stderr/exit/cancel)

**Files:**
- Modify: `Sources/CowcatAI/BionicImporter.swift` (`parseEntries` tool case + `resultText`→`resultDetail`)
- Modify: `Sources/CowcatAI/BionicImportSelfTest.swift`
- Test: `--import-bionic-test`

**Interfaces:**
- Produces: `StoredMessage.toolStdOut`, `.toolStdErr`, `.exitCode`, `.cancelled`, `.isError` populated from `toolCallResult` parts; `text` remains the concatenated human view.

- [x] **Step 1: Write the failing test** — fixture `toolCallResult` with a structure carrying stdout text, stderr text, exit code, and a cancel/interrupt marker; plus an error-flagged result. Assert per-message: `toolStdOut == "out..."`, `toolStdErr == "err..."`, `exitCode == <n>`, `cancelled == true` for the interrupted one, `isError == true` for the error one.
- [x] **Step 2: Run to verify it fails** — expected: FAIL (fields nil/absent — currently one glued block, no cancel/error split).
- [x] **Step 3: Implement** — parse the `toolCallResult` payload to split stdout/stderr, capture `exitCode`, `isError`, and an interrupted/cancelled marker into the corresponding fields. Preserve backward behavior for results that carry only free text (stdout=text, stderr=nil).
- [x] **Step 4: Run to verify it passes** — expected: PASS.
- [x] **Step 5: Commit**

```bash
git add Sources/CowcatAI/BionicImporter.swift Sources/CowcatAI/BionicImportSelfTest.swift
git commit -m "feat(import): preserve tool stdout/stderr/exit/cancel state"
```

---

### Task 4: Corpus round-trip + re-import idempotency with new fields

**Files:**
- Modify: `Sources/CowcatAI/BionicImportSelfTest.swift`
- Test: `--import-bionic-test`

**Interfaces:**
- Consumes: Task 1–3 field population.
- Produces: evidence that a re-import of the same fixture DB produces zero diffs/duplicates and byte-identical tool payloads.

- [x] **Step 1: Write the failing tests** — (a) run import twice on the same fixture DB; assert second import is `importedCount == 0 && skippedExisting == 1`, and that the stored session file bytes and `index.json` are byte-identical to the first run; (b) byte-compare a known `toolStdOut` argument string against the fixture expectation (exact bytes, no appended/trimmed whitespace).
- [x] **Step 2: Run to verify it fails** — expected: FAIL where any new-field encoding differs between runs or payload bytes are mutated (only meaningful once Tasks 2–3 landed).
- [x] **Step 3: Implement** — ensure `JSONEncoder` output is deterministic (already `.sortedKeys`) and idempotent skip logic covers sessions regardless of new fields; assert exact-bytes behavior of tool payloads (no whitespace/line-ending translation in `parseEntries`).
- [x] **Step 4: Run to verify it passes** — expected: PASS.
- [x] **Step 5: Commit**

```bash
git add Sources/CowcatAI/BionicImportSelfTest.swift
git commit -m "test(import): corpus round-trip byte fidelity + idempotent re-import"
```

---

### Task 5: Resumability + context-diff (Option A) + hidden-consistency

**Files:**
- Modify: `Sources/CowcatAI/BionicImportSelfTest.swift`
- Modify: `Sources/CowcatAI/ChatModel.swift` (only if the LLM payload builder must consult `hidden`)
- Test: `--import-bionic-test`

**Interfaces:**
- Consumes: expanded `StoredMessage`.
- Produces: a check that a fresh tool-executing turn after import yields a valid completion, that the emitted prompt payload excludes hidden entries, and that no import-time metadata leaks into the raw payload.

- [x] **Step 1: Write the failing tests** — (a) build the request payload for one turn over a session that has a `hidden` message; assert the payload contains no hidden message content; (b) for an already-imported session, serialize a follow-up prompt and assert byte-for-byte the text of a carried assistant message and its tool arguments appear verbatim (no injected `order`/timestamps). Assert a valid `StoredSession` accepts constructing a `ChatModel` and appending a tool-executing turn without throw.
- [x] **Step 2: Run to verify it fails** — expected: FAIL where payload leaks hidden content or injects metadata.
- [x] **Step 3: Implement** — in the payload-building path, filter out `hidden` messages and ensure `order` is never serialized into the model request; fix any place that injects import timestamps/ids into the payload.
- [x] **Step 4: Run to verify it passes** — expected: PASS.
- [x] **Step 5: Commit**

```bash
git add Sources/CowcatAI/ChatModel.swift Sources/CowcatAI/BionicImportSelfTest.swift
git commit -m "feat(import): resumability + hidden-exclusion in prompt payload"
```

---

### Task 6: Skill import (newer or missing, into cowcat.ai)

**Files:**
- Create: `Sources/CowcatAI/SkillImporter.swift`
- Modify: `Sources/CowcatAI/Skills.swift` (source enum helper for "imported")
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (new `--import-skills` flag)
- Modify: `Sources/CowcatAI/BionicImportSelfTest.swift` (fixture + assertions)
- Test: `--import-skills-test`

**Interfaces:**
- Consumes: `SkillFrontMatter.parse` (already in `Skills.swift`) for name/version/description.
- Produces: `SkillImporter.importIfNeeded(_ skills: [SkillSource], into: URL) -> SkillImportReport` returning per-skill `{name, action: .imported|.skipped_newer|.skipped_present, version}`, and a `--import-skills` CLI path listing/importing existing skills.

**Goal:** When moving the workflow in, also bring existing skills (from the previous harness) into cowcat.ai **if they are newer or not already present.** Never overwrite a cowcat.ai skill with an older copy.

- [x] **Step 1: Write the failing test** — fixture: (a) a skill present in cowcat.ai at version 2.0 with a source copy at 3.1 (newer) → action `.imported` (or `.skipped` if cowcat.ai' is 3.1 and source is 2.0); (b) a skill absent in cowcat.ai → `.imported`; (c) a skill present at the same version → `.skipped_present` with no files changed (compare hashes). Assert the newer-or-absent rule and that an older source never overwrites a newer cowcat.ai copy.
- [x] **Step 2: Run to verify it fails** — expected: FAIL (`--import-skills-test` undefined / function missing).
- [x] **Step 3: Implement `SkillImporter`** in `Sources/CowcatAI/SkillImporter.swift` — enumerate source SKILL.md folders; for each, check target presence; import (copy folder) when absent or when the source's declared version (parsed from front matter, else file mtime) is newer than the installed copy's. Skip and record when present-and-current or source-older. Never overwrite a newer installed copy.
- [x] **Step 4: Run to verify it passes** — expected: PASS on all three action cases and the no-overwrite guard.
- [x] **Step 5: Register and run** — add `--import-skills` to `CowcatAIApp.swift`; run `swift build && .build/debug/CowcatAI --import-skills-test` — expected PASS.
- [x] **Step 6: Commit**

```bash
git add Sources/CowcatAI/SkillImporter.swift Sources/CowcatAI/Skills.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/BionicImportSelfTest.swift
git commit -m "feat(import): bring newer or missing skills into cowcat.ai"
```

---

### Task 7: Constraint test (no LM Studio/LM Link code) + release wiring

**Files:**
- Modify: `Sources/CowcatAI/BionicImportSelfTest.swift`
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (flag registration if adding a distinct flag)
- Modify: `scripts/release_check.sh` (registration)
- Modify: `CHANGELOG.md`, `GUIDE.md`, `docs/ROADMAP.md` (M2 state)

**Interfaces:**
- Consumes: all prior tasks.
- Produces: a test that runs the whole import path with no LM Studio/LM Link binaries present in `PATH` and asserts success; and release-gate registration of the fidelity coverage.

- [x] **Step 1: Write the failing constraint test** — run the import fixture with a scrubbed `PATH` that contains no `lms`/`lmstudio`/lm-link binaries and a `BIONIC_IMPORT_NO_LMSTUDIO=1` guard; assert the full scan→parse→write succeeds and no LM Studio code is invoked.
- [x] **Step 2: Run to verify it fails** — expected: FAIL only if the importer currently shells out to an LM Studio/LM Link binary (it should not; confirm). If it passes unmodified, record that the constraint already holds and the test becomes the regression guard.
- [x] **Step 3: Implement/wire** — add the test to the suite; register any new selftest flag in `CowcatAIApp.swift`; add the fidelity coverage to `scripts/release_check.sh`.
- [x] **Step 4: Run to verify it passes** — run the full pre-release suite: `./scripts/pre_release_test.sh` — expected: all steps PASS, report written to `dist/`.
- [x] **Step 5: Update CHANGELOG/GUIDE/ROADMAP** — note M2 fidelity and the standing constraint; mark M2 progress.
- [x] **Step 6: Commit**

```bash
git add Sources/CowcatAI/BionicImportSelfTest.swift Sources/CowcatAI/CowcatAIApp.swift scripts/release_check.sh CHANGELOG.md GUIDE.md docs/ROADMAP.md
git commit -m "feat(import): constraint guard + release wiring for M2 fidelity"
```
