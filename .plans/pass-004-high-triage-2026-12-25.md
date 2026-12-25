# Pass-004 external review — high-severity triage — 2026-12-25

Source: four independent shard reviews over the hash-pinned archive
`review-input-pass-004.tar.gz` (SHA256 `44c9ef22…a5875`, HEAD `59bdc99b`,
221 files / 100,194 text lines). All four shards report COMPLETE with
221/221 file-hash verification. Full candidate list (116: 5 high, 29 medium,
80 low, 2 info): `pass-004/CONSOLIDATED-TRIAGE.md` in the review scratchpads.

This plan files the five high-severity candidates for fix. Verdicts below
were re-checked against the live tree at HEAD `59bdc99b` on 2026-12-25.
No fix has been applied yet; each item lists the minimal fix the reviewers
proposed. Do not treat an item as done without re-verifying its verdict.

## H1. Workspace state folder names diverge: `.cowcat.ai` vs `.cowcat.ai`

- Status: **VERIFIED OPEN** (shard 4, C2).
- Evidence: `Sources/CowcatAI/ChatModel.swift:2639` and
  `CowcatAIPaths.swift:25` write `.cowcat.ai`;
  `LmStudioImporter.swift:293,703` write `.cowcat.ai`; skip lists in
  `MarkdownViewer.swift:39` and `ResearchServices.swift:278` cover only
  `.cowcat.ai`. The migration helper at `ChatModel.swift:2662-2670` renames
  `.cowcat.ai` to `.cowcat.ai`, so legacy trees are adopted, but the
  importer keeps creating the second folder.
- Impact: one workspace carries two private dot-folders whose skip lists do
  not cover each other; backup/delete of "the app's folder" gets half the
  state; research/markdown scans may ingest the other folder.
- Minimal fix: one constant (`CowcatAIPaths.workspaceStateFolderName`)
  consumed by ChatModel, LmStudioImporter, LmStudioImportView,
  MarkdownViewer, ResearchServices, SSHWorkspace, SkillMarketplace; extend
  both skip lists to cover the legacy name until the migration marker says
  the rename completed.
- Test: a selftest that opens a session, imports an LmStudio session, and
  asserts exactly one state folder exists per workspace.

## H2. `Mobile/wsk.py` file tools expose secrets the sync design excludes

- Status: **VERIFIED OPEN** (shard 4, C8).
- Evidence: `safe_path` (`Mobile/wsk.py:693-700`) confines to the workspace
  root but has no denylist; `tool_read_file`, `tool_write_file`,
  `tool_search` therefore expose `.env`, `id_*`, `credentials.json`,
  `.ssh/` contents to the LM Studio server and the model. The desktop
  workspace-sync design lists these names in a non-overridable denylist
  (`docs/superpowers/plans/2026-12-18-workspace-sync-w1.md:32-36`);
  `SECURITY.md:20-24` frames the agent file tools as the security surface.
- Minimal fix: apply the same denylist in `safe_path` (or in the three tool
  handlers) and document the exception for the approval-gated `run_command`.
- Test: `read_file .env` refuses; `search` results exclude denied names;
  `write_file id_ed25519` refuses.

## H3. Queue read-isolation boundary is unpinned (partially fixed)

- Status: **PARTIALLY FIXED** (shard 4, C5). Mutation isolation is now
  pinned — `Dispatcher/tests/test_queue_ownership.py` covers
  `queue_not_owner`, operator `--force`/`COWCAT_AI_OPERATOR=1`, and
  cross-workspace cancel/retry/purge. Cross-workspace **reads**
  (`queue list/get/wait/updates/watch`) still have no test.
- Evidence: `router.py:9070-9140` implements the read boundary; no test
  class exercises a cross-workspace read refusal or the operator override
  on the read path.
- Minimal fix: add `QueueIsolationTest(_Harness)` — submit as workspace A;
  `queue get/list/wait/updates` as B succeed-with-empty or refuse per the
  contract; `--force` and `COWCAT_AI_OPERATOR=1` open the view.
- Note: shard 2's S2-42 (claim/ack state machine untested) is superseded —
  the full repo pins it in `test_router.py` (`ClaimAckTest`,
  `DeliveryRecoveryTest`) and `test_prerelease.py:126-134`.

## H4. Tracked plans described as current contradict the shipped code

- Status: **OPEN** (shard 4, C4). Plans are the audit trail a release cites;
  several describe APIs or files that no longer exist.
- Evidence: `docs/superpowers/plans/2026-12-18-data-mining-panel.md:43-66`
  pins assertions on `AgentContext.build(...)` output that was replaced
  (`memoryGuidance`/`workspaceMemoryBlock`; the `memoryBudgetBytes:`
  parameter was removed per `.plans/chat-pipeline-review-2026-12-22.md:49`);
  `2026-12-18-workspace-sync-w1.md` adds `WorkspaceSync*.swift` and a
  `--workspace-sync-test` that do not exist in the tree and have no
  CHANGELOG entry. Corroborated by shard 2's S2-15/S2-16 (the consolidated
  dispatcher review's C1/C2 are refuted by shipped `router.py` while the
  plan records them "Confirmed — fix these (high)") and shard 3's SH3-04
  (stale destructive identity-rename plan).
- Minimal fix: mark every unexecuted/superseded plan with a
  `Status: NOT SHIPPED — historical; do not re-run` banner and correct the
  two specific contradictions above before the next release audit cites the
  plan corpus.
- Test: a release-check grep that no plan without a status banner claims a
  file that is absent from the tree.

## H5. Device-segment registry rows relabel to "cloud" on an empty peer list

- Status: **VERIFIED, downgraded high to medium** (shard 2, S2-01). Kept in
  the high list only because it is the shard's sole high and sits on the
  privacy decision path; the fix is small.
- Evidence: `active_device_ids()` (`router.py:567-578`) returns `None` when
  the snapshot is absent, so a total `lms` failure is safe (prune skipped,
  `router.py:736-737`). The real gap: a *successful but empty* peer list
  (`_run_lms_json(..., timeout=4)` returning `{}` under a busy LM Studio)
  yields `active=[]`, so every `local:devicea:*` / `local:deviceb:*` row is
  pruned or relabelled `privacy: "cloud"`, `provider: "lmstudio-cloud"`
  (`prune_inactive_link_models`, `router.py:725-758`). Under `this-device`
  the user's own hardware is then refused; under `wan-allowed` it is
  admitted as a vendor cloud.
- Minimal fix: distinguish "device reported disconnected" (explicit
  `status: disconnected` peer entry) from "peer list unavailable/empty"
  (skip pruning and relabelling); require two consecutive snapshots or an
  explicit disconnected status before changing `privacy`.
- Test: fixture with `active=[]` plus a `devicea` row — row survives with
  its shipped privacy; fixture with an explicit disconnected peer — row
  pruned.

## Related medium-severity items worth batching with H1–H5

- S2-04 / SH3-01 (corroborated across shards 2 and 3): `sync_dispatcher_skill.sh`
  and `pre_release_test.sh`/`release_check.sh` never run
  `sanitize_registry.py`, so device-id-bearing registries ship outside the
  privacy sweep. One-line sanitize step in each.
- S2-03 / S2-06: CI never builds the `.app` or runs the artifact privacy/UI
  gates, and `test_prerelease.py:222` skips the privacy test in CI. Add a
  CI job: `make_app.sh` (ad-hoc) then `scan_release_privacy.py`, and fail
  the privacy test when no `.app` exists under `CI=1`.
- SH3-03: `MasterMemory.promote` copies `type`/`description` from the source
  note without running `piiFindings` on the description. Four-line guard.

## Suggested order of work

1. H1 (folder divergence) — data-integrity, user-visible state split.
2. H2 (wsk denylist) — security surface, small.
3. H5 (empty-peer-list prune) — privacy decision path, small.
4. H3 (read-isolation test) — pins a shipped security claim.
5. H4 (plan banners) — release-record hygiene; do before the next audit.
