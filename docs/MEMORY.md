# Memory system

This is the applied, in-repo statement of the **core operational mandate for
memory** (user, 2026-12-24). The portable rulebook lives in the master memory
store as `memory-rules.md`; the app injects the same rules into every agent's
context from `AgentContext.memoryGuidance`. Code is the authority for
enforcement; this document explains the contract.

## Mandate

1. **All memory stores live in `~/Documents/Master-Memory`** (the user's
   Documents folder).
2. **Per-workspace memory is a folder under Master-Memory**:
   `~/Documents/Master-Memory/workspaces/<name>-<hash>/`.
3. **Master Memory files reside in Master-Memory itself**: `MEMORY.md` and the
   master notes sit directly at the root.
4. **All memory rules and directives are consolidated** here, in the injected
   guidance, and in the store's `memory-rules.md`.
5. **No unencrypted PII data is ever stored** in any memory store.

## On-disk layout

```
~/Documents/Master-Memory/
  MEMORY.md                      master index (pointers only)
  <slug>.md                      master notes (shared by every workspace)
  workspaces/
    <name>-<8 hex>/              one private store per workspace
      MEMORY.md
      <slug>.md
  archive/                       retired notes + ARCHIVE.md
  polls/                         poll ballots for promotion/deletion
  .gitignore                     contains "*" (the store self-ignores)
```

- `CowcatAIPaths.masterMemoryRoot` is the single authority for the root.
  `COWCAT_AI_MEMORY_ROOT` overrides it for tests.
- A workspace folder name is the workspace basename simplified to lowercase
  `[a-z0-9-]` (max 40 chars) plus the first 8 hex digits of
  `SHA-256(canonical workspace path)` — readable and collision-free.
- No memory store lives inside a workspace checkout or a repository. A legacy
  `<workspace>/.cowcat-memory` or `~/Documents/cowcat.ai/Master-Memory` store is
  migrated automatically (at launch and on first workspace access), moved — never
  copied — into the new layout. A store created by an earlier build under a
  symlinked (unresolved) path hash is migrated to the canonical folder the same
  way. Migration is idempotent and skipped when `COWCAT_AI_MEMORY_ROOT` is set.

## Tiers and access

| Tier | Location | Access |
|---|---|---|
| Workspace memory | `workspaces/<name>-<hash>/` | Always readable/writable by an agent in that workspace; private to it |
| Master memory | root (`MEMORY.md` + notes) | Granted per workspace, off by default (`CowcatAIMasterMemoryWorkspaces`) |

- Memory tools default to `scope=workspace`. For a granted workspace, reads and
  searches also see master; `scope=master` / `scope=workspace` pin one store.
- Any master route without a grant returns `MASTER_MEMORY_APPROVAL_REQUIRED`;
  the chat prompt asks the user once per turn whether to allow *that* workspace.
  The gate covers `scope=master` and every master-wide tool (`memory_validate`,
  `memory_due`, `memory_compact`, `memory_archive`, `memory_poll`,
  `memory_promote`, `memory_delete`).
- Grants follow the workspace, not the model: local, LAN, cloud and remote
  agents inherit the same answer.
- A master grant allows reading master files at the root and the agent's own
  store, but **not another workspace's private store** under `workspaces/`
  (`WorkspaceBackend`, `DispatcherTools.inputRoots/resolvePath`,
  `MemoryAccess.isAnotherWorkspaceStore`).

## No unencrypted PII

`MasterMemory.write` (and therefore promotion, which goes through it), archive
reasons and poll topics refuse content matching high-confidence PII/credential
shapes. `memory_validate` reports existing hits in notes, the index, `archive/`
and `polls/`:

- email addresses (scp remotes like `git@github.com:org/repo` and
  `user@host.local`/`.lan` machine references are excluded),
- phone numbers,
- government IDs (SSN shape),
- payment card numbers (13–19 digits, confirmed by Luhn),
- private key blocks,
- API keys (`ghp_…`, `github_pat_…`, `sk-…`, `AIza…`, `AKIA…`, `xox…`),
- explicitly labeled personal names (`full name: …`, `my name is …`;
  `user name:` is deliberately not a label because it is a common field in
  technical notes),
- numbered street addresses (`123 Main Street`).

Refusals name only the category, never the matched value. Generic names,
addresses and other personal details are forbidden by the same rule even where
no detector can catch them without false positives. Sensitive facts belong in the Keychain or an
encrypted bundle, with only a pointer or ciphertext in memory (for example
`api-keys-encrypted.md`). Operational identifiers needed for shared-hardware
runbooks (hostnames, LAN addresses, local usernames, service account labels)
are permitted only when general and no more specific than the runbook needs.

## Write rules and curation

- One durable fact per note: `name` (kebab-case slug), `description` (one line,
  ≤ 320 bytes), `type` (`user | feedback | project | reference`), dates,
  optional `scope`/`review`.
- Body ≤ 12,000 bytes (one subject per note; split a timeline). A runbook
  (`type: reference` with `review:`) may exceed it while it stays one subject.
- Index: soft caps 150 lines / 20 KB, hard caps 200 lines / 25 KB. Pointers are
  maintained automatically on write; replacing a note updates its pointer and
  moving a note between types re-files it.
- `memory_validate` lints frontmatter, duplicate descriptions, orphan/dangling
  pointers, size and index caps, dangling `[[links]]` and PII.
- `memory_due` lists notes whose `review: YYYY-MM-DD` has passed.
- Promotion (workspace → master) and deletion (master) are **poll-gated**:
  `memory_poll` writes a unique ballot under `polls/` with unchecked `- [ ]`
  lines. The operation is refused unless the user changes the exact slug's
  approve line to `- [x] slug — approve`; an exact `Action:` line and a bare,
  generated poll ID are also required. Archive (`memory_archive`) retires a
  note to `archive/`, removes its pointer, repoints inbound `[[links]]` and
  records why in `archive/ARCHIVE.md`.
- Legacy-layout migration removes the old directory only after every child
  moved. Destination collisions and failed moves leave the legacy source in
  place for reconciliation instead of deleting it.

## Content placement

- Master holds general knowledge shared by all workspaces, plus operational
  references about shared hardware/network/access carrying a `review:` date.
- Workspace stores hold project state, drafts, session detail and anything
  true only in that workspace.
- Repo docs hold the applied form; memory holds the portable principle.

## Tools

`memory_index`, `memory_search`, `memory_read` (`mode=digest|full|path`),
`memory_write`, `memory_validate`, `memory_due`, `memory_compact`,
`memory_archive`, `memory_poll`, `memory_promote`, `memory_delete` — schemas and
dispatch in `MasterMemoryTools` (`Sources/CowcatAI/MasterMemory.swift`).

## Tests

- `--memory-tool-test` (`LmStudioSessionImportSelfTest.memoryToolTest`): store
  rules, scopes, grants, poll gates, PII guard/classifier, new layout and legacy
  workspace migration, read isolation.
- `--memory-approval-test`: in-chat approval prompt per workspace.
- `--agent-context-test`: memory guidance (layout + PII mandate) and prompt
  blocks.
- `--memory-report`: live store health, validation, workspace stores.
