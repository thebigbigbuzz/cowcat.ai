# W1 Workspace Sync Implementation Plan

> **Status: NOT SHIPPED — historical; do not re-run.** The files and flags it
> describes (e.g. `WorkspaceSync*.swift`, `--workspace-sync-test`) are not in
> the tree; it predates the current code and is kept for the audit trail only.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship per-workspace, opt-in, bidirectional file sync between the active local workspace folder and any explicitly selected SSH workspace over the existing OpenSSH setup, with three-way conflict handling, secret exclusions, and deletion tombstones.

**Architecture:** A pure, offline-testable three-way planner computes actions from local and remote SHA-256 manifests plus a persisted local baseline; an SSH transport applies the actions with rsync (byte-hashed fallback). A main-actor controller owns FSEvents/timers per root, shared app-wide across panes and windows, and exposes share/unshare + sync-now through Settings. SSH workspace records (already in `Workspace`) supply peer addresses, so no credentials are duplicated.

**Tech Stack:** Swift 5.10, SwiftUI, macOS 14+, Foundation, CryptoKit, CoreServices (FSEvents), system `/usr/bin/ssh`, `/usr/bin/rsync`, the SSH transport in `SSHWorkspace.swift`. No SwiftPM deps; no dispatcher code changes.

**Spec:** [2026-12-18-dispatcher-universal-parity-design.md](../specs/2026-12-18-dispatcher-universal-parity-design.md) (Workstream 1) and [2026-12-17-dispatcher-v2-mesh-broker-design.md](../specs/2026-12-17-dispatcher-v2-mesh-broker-design.md).

## Global Constraints

- Sync is **off by default** and touches only explicitly selected `.ssh` workspaces; never blanket replication.
- **Secret exclusions always apply and are not agent-overridable.** Denied path names/subtrees: `.git/`, `.build/`, `dist/`, `node_modules/`, `.bionic-metal/`, `.metal-bionic/`, `.cowcat.ai-conflicts/`, `.cowcat.ai-sync-state/`, `.ssh/`, `.aws/`, `.gnupg/`, `.config/gcloud/`, `Dispatcher/state/`, and any file named `.env`, `.env.*` (except `.env.example`), `.netrc`, `.npmrc`, `.pypirc`, `id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519`, `credentials.json`, or suffixed `.pem`, `.p12`, `.key`.
- Only regular files sync. Symlinks are skipped with an issue; relative paths are `/`-normalized; `..`, absolute components, control characters, and anything outside the root are refused.
- Transport is **SSH only**: `/usr/bin/ssh` with `BatchMode=yes`, `StrictHostKeyChecking=yes`, `UserKnownHostsFile=~/.ssh/known_hosts`, `IdentitiesOnly=yes`, `ConnectTimeout=6`, connection multiplexing. No new listeners, no public WAN sync.
- Last-writer-wins by content change: mtime, then a deterministic SHA-256 lexical tiebreak; the losing file is preserved to `.cowcat.ai-conflicts/<UTC>-<shortid>/<path>` (`.cowcat.ai-conflicts/` is excluded from sync). Deletions propagate only when the opposing replica is unchanged since the common baseline.
- Baseline/config/state are machine-local, never replicated, written atomically (temp + fsync + rename, 0600); corrupt state is quarantined to a `.corrupt-<timestamp>` sibling and treated as empty.
- No per-second chatter: local FSEvents coalesce to 2 s, remote reconciliation every 30 s while reachable, unreachable backoff 10 → 60 → 300 s; at most two peers sync concurrently, a peer never overlaps itself.
- **No network push, tag, publish, or Drive upload in this plan.** App-minor bump only; dispatcher core untouched.
- Every new selftest flag is registered in `CowcatAIApp.swift` and run by CI or listed in `release_check.sh` `EXCLUDED`; changelog, GUIDE, and ROADMAP are updated before the plan counts as complete.

## Review Focus

Inputs/failure modes a person would reasonably expect, and the test in the owning task that pins each:

1. **Secret/symlink/odd names never sync or escape.** `WorkspaceSyncScannerTest` (Task 2) asserts `.env`, `id_ed25519`, `credentials.json`, `Dispatcher/config.json`, a `.ssh/` dir, and every symlink are skipped (including a unicode+newline filename), while `source.json`, `.env.example`, and `Config.json` are included and an escape path throws.
2. **Delete-vs-edit and offline divergence preserve content.** `WorkspaceSyncPlannerTest` (Task 3) asserts delete-only/edit-only propagate, delete-vs-edit keeps the edit at the original path with a conflict, and both-deleted is a no-op.
3. **Partial transport failure must not poison the baseline.** `WorkspaceSyncEngineTest` (Task 5) fails one of three paths and asserts only the two succeeded paths update the baseline and a rerun retries the failed one.
4. **Equal-mtime divergence converges deterministically without loss.** `WorkspaceSyncPlannerTest` (Task 3) gives both peers equal mtimes and different content and asserts both runs choose the same winner and schedule the loser for `.cowcat.ai-conflicts/`.
5. **Watchers coalesce and stop cleanly; unreachable peers back off.** `WorkspaceSyncControllerTest` (Task 6) injects fake runner/delays and asserts ≤1 run from two rapid local events, unshare stops scheduling, and backoff is non-decreasing (10→60→300) with later recovery.

---

### Task 1: Configuration model + persistence

**Files:** Create `Sources/CowcatAI/WorkspaceSync.swift`; modify `Sources/CowcatAI/Workspace.swift`; test in `Sources/CowcatAI/WorkspaceSyncSelfTest.swift` (offline flag case 1).

**Interfaces:**
```swift
struct WorkspaceSyncConfiguration: Codable, Equatable { var shared: Bool; var peerWorkspaceIDs: [String] }
enum WorkspaceSyncStore {
    static var storageURL: URL                      // ~/Library/Application Support/cowcat.ai/workspace-sync.json
    static func configuration(for root: URL) -> WorkspaceSyncConfiguration
    static func save(_ c: WorkspaceSyncConfiguration, for root: URL) throws
}
enum WorkspaceSyncPeers { static func resolve(_ ids: [String], in workspaces: [Workspace]) throws -> [Workspace] }
```
`Workspace` gains optional `syncConfiguration` (decode-if-present so existing stored records decode). `WorkspaceStore.localWorkspace(root: URL = WorkspaceLocation.resolve())` attaches the config recorded for `root`. Configurations are keyed by SHA-256 of the canonicalized root (`resolvingSymlinksInPath().standardizedFileURL`); per-folder sharing is independent.

- [ ] **Step 1: Write the failing offline test**

`WorkspaceSyncStoreTest` (with an injected temporary `storageURL`, restored after): save a `shared=true` config for one root and assert it loads back, another root defaults `shared=false`; `WorkspaceSyncPeers.resolve` accepts only existing `.ssh` workspaces with a non-nil `sshConfig` and throws for `local`/missing ids; a corrupt `storageURL` yields the off default (and a `.corrupt-*` sibling) rather than a crash.

- [ ] **Step 2: Run to see it fail**

Run: `swift build; .build/debug/CowcatAI --workspace-sync-test`
Expected: FAIL — types undefined.

- [ ] **Step 3: Implement `WorkspaceSyncConfiguration`, `WorkspaceSyncStore`, `WorkspaceSyncPeers` in `WorkspaceSync.swift`**

`WorkspaceSyncStore` mirrors `DevicePolicyStore` (JSON `[rootHash: WorkspaceSyncConfiguration]`, atomic owner-only write, corrupt quarantine). `save` throws `WorkspaceSyncError.invalidPeer` unless every id maps to an `.ssh` workspace with valid `sshConfig`.

- [ ] **Step 4: Add the optional `syncConfiguration` to `Workspace` and use it in `WorkspaceStore.localWorkspace(root:)`**

- [ ] **Step 5: Run the test**

Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/WorkspaceSync.swift Sources/CowcatAI/Workspace.swift Sources/CowcatAI/WorkspaceSyncSelfTest.swift
git commit -m "feat(workspace-sync): per-root sharing configuration and peer resolution"
```

---

### Task 2: Local scanner + secret/symlink policy

**Files:** Create `Sources/CowcatAI/WorkspaceSyncPlanner.swift` (manifest + scanner now, planner next); test flag case 2.

**Interfaces:**
```swift
struct WorkspaceFileFingerprint: Codable, Equatable { var path: String; var size: Int; var modifiedAt: Date; var sha256: String }
struct WorkspaceSyncManifest: Codable, Equatable { var files: [String: WorkspaceFileFingerprint] }
enum WorkspaceSyncPolicy {
    static func relativePath(from root: URL, url: URL) throws -> String   // containment + normalization
    static func denied(_ components: [String], name: String) -> Bool
}
enum WorkspaceSyncScanner { static func scan(_ root: URL) throws -> WorkspaceSyncManifest }
```

- [ ] **Step 1: Write the failing offline tests**

`WorkspaceSyncScannerTest` stages a temp root containing `source.json`, `.env.example`, `Config.json`, `.env`, `id_ed25519`, a `.ssh/` dir, and a symlink whose target is outside the root. Assert the manifest contains only the three allowed names, hashes real SHA-256, and includes a unicode+newline filename; and that `relativePath` from the root to `/tmp/../etc` type escapes throws `unsafePath`.

- [ ] **Step 2: Run to see it fail**

- [ ] **Step 3: Implement `relativePath`, `denied` (exact/denylist per Global Constraints), and `scan`**

`scan` recursion skips directory symlinks before enumeration and file symlinks; hashes via a streaming 64 KiB `FileHandle` read (never whole-file); a file that fails to hash throws `invalidFingerprint`.

- [ ] **Step 4: Run the tests**

- [ ] **Step 5: Commit**

```bash
git add Sources/CowcatAI/WorkspaceSyncPlanner.swift Sources/CowcatAI/WorkspaceSyncSelfTest.swift
git commit -m "feat(workspace-sync): secret/symlink-safe manifest scanner"
```

---

### Task 3: Three-way planner + conflicts + tombstones

**Files:** modify `WorkspaceSyncPlanner.swift`; test flag case 3.

**Interfaces:**
```swift
enum SyncOperation: Equatable { case pushLocal(String); case pullRemote(String); case deleteLocal(String); case deleteRemote(String) }
struct SyncConflict: Equatable { var path: String; var loser: LocalVsRemote }
enum WorkspaceSyncPlanner { static func plan(baseline: WorkspaceSyncManifest?, local: WorkspaceSyncManifest, remote: WorkspaceSyncManifest) -> SyncPlan }
```
`contentEqual` = same SHA-256 and size; mtime only ranks content-different files.

- [ ] **Step 1: Write the failing offline test**

`WorkspaceSyncPlannerTest` with a deterministic `fp(path, sha, mtime)`/`manifest([...])` helper:
- baseline nil, new files → `pushLocal`/`pullRemote`; identical files → no-op.
- baseline `x=base`; local `x=L` and remote `x=base` → `pushLocal("x")`; local `x=base`, remote `x=R` → `pullRemote`.
- baseline `x=base`; local `x=L`, remote absent → `deleteRemote` + no `push`.
- baseline `x=base`; local `x=L`, remote deleted → `deleteRemote` is not issued; operation carries the edit to the deleted side AND records `conflicts == [.path("x", loser: .local)]`.
- both deleted → no-op.
- both edited with equal mtime/different content → two planner runs with local/remote swapped must produce identical operations and exactly one conflict (deterministic tiebreak), winner pushed to the loser's side, so neither replica silently loses.

- [ ] **Step 2: Run to see it fail**

- [ ] **Step 3: Implement `plan` (three-way, content-based)**

Union of baseline/local/remote paths; rules: content-equal → skip; unchanged-on-one-side → other side authoritative (delete or transfer); both changed → delete-vs-edit keeps the edit (other side receives it, conflict on the deleted side) or LWW by `(mtime, sha256)` with the loser preserved; both-deleted → no-op; new-only → transfer. Deduplicate and sort operations by path.

- [ ] **Step 4: Run the tests**

- [ ] **Step 5: Commit**

```bash
git add Sources/CowcatAI/WorkspaceSyncPlanner.swift Sources/CowcatAI/WorkspaceSyncSelfTest.swift
git commit -m "feat(workspace-sync): three-way planner with tombstones and conflicts"
```

---

### Task 4: SSH transport (manifest, rsync, byte-hashed fallback)

**Files:** Create `Sources/CowcatAI/WorkspaceSyncTransport.swift`; modify `Sources/CowcatAI/SSHWorkspace.swift`; offline fixture test flag case 4; live coverage in Task 8.

**Interfaces:**
```swift
struct WorkspaceSyncTransferResult: Equatable { var completed: Set<String>; var failures: [String: String] }
protocol WorkspaceSyncPeerTransport {
    func manifest() throws -> WorkspaceSyncManifest
    func pull(_ paths: [String], into localRoot: URL) throws -> WorkspaceSyncTransferResult
    func push(_ paths: [String], from localRoot: URL) throws -> WorkspaceSyncTransferResult
    func deleteRemote(_ paths: [String]) throws -> WorkspaceSyncTransferResult
    func preserveRemote(_ paths: [String], conflictID: String) throws -> WorkspaceSyncTransferResult
}
final class SSHWorkspaceSyncTransport: WorkspaceSyncPeerTransport, @unchecked Sendable { init(config: SSHConfig) }
final class HashedWorkspaceSyncTransport: WorkspaceSyncPeerTransport, @unchecked Sendable { init(config: SSHConfig) }
```

- [ ] **Step 1: Write the failing offline fixture**

`HashedWorkspaceSyncTransport` against a localhost-staged root with a genuinely binary file: `manifest()` returns its exact size, `push`/`pull` round-trip the bytes byte-for-byte, and a missing source remote path yields `.failures["p"]` (not a thrown error).

- [ ] **Step 2: Run to see it fail**

- [ ] **Step 3: Add binary-safe primitives to `SSHClient`**

Add `runData` returning `(Int32, Data, Data)` (move the existing drain logic to Data; keep `run` as a String wrapper). Add `IdentitiesOnly=yes` to `hostArguments()` and expose an internal `transportArguments()` (same switches) for rsync `-e`.

- [ ] **Step 4: Implement `SSHWorkspaceSyncTransport.manifest()`**

Bounded `/bin/zsh -f` over `find -print0` + `stat -f '%z %m'` + `shasum -a 256`, base64-encoded relative paths, 32 MiB cap → `tooLarge`. Re-run `WorkspaceSyncPolicy` denials and containment locally before trusting any decoded path; non-zero status/unparseable line → `commandFailed`.

- [ ] **Step 5: Implement rsync transfer + base64 fallback**

Push/pull probe `command -v rsync` both ends; when present use `/usr/bin/rsync -az --partial --files-from=- --from0` with `-e transportArguments()` and the remote root shell-escaped by the existing `shellPath`/`sq` rules (never interpolate an unvalidated path). Per-path results map to `WorkspaceSyncTransferResult`; a single file failure is not a whole-transfer throw. If rsync is absent either end, `HashedWorkspaceSyncTransport` streams each file via `runData` base64 with atomic remote `mv` (mirroring `SSHClient.write`'s containment/atomicity). Re-validate every requested path against the local root and policy before transfer.

- [ ] **Step 6: Run the test**

- [ ] **Step 7: Commit**

```bash
git add Sources/CowcatAI/WorkspaceSyncTransport.swift Sources/CowcatAI/SSHWorkspace.swift Sources/CowcatAI/WorkspaceSyncSelfTest.swift
git commit -m "feat(workspace-sync): SSH rsync transport with byte-hashed fallback"
```

---

### Task 5: Sync engine — apply, atomic baseline, partial failure

**Files:** Create `Sources/CowcatAI/WorkspaceSyncEngine.swift`; test flag case 5 with an injected fake transport.

**Interfaces:**
```swift
struct WorkspaceSyncReport: Equatable { var peerID: String; var copied = 0; var deleted = 0; var conflicts = 0; var failures: [String: String]; var issues: [String] }
final class WorkspaceSyncEngine {
    static func sync(root: URL, peer: Workspace, transport: WorkspaceSyncPeerTransport) throws -> WorkspaceSyncReport
}
enum WorkspaceSyncBaselineStore { static func load(for root: URL, peerID: String) -> WorkspaceSyncManifest?; static func save(...) throws }
```

- [ ] **Step 1: Write the failing offline test**

`WorkspaceSyncEngineTest` with a `SplittingTransport` whose `push` completes `a`/`b` and fails `c`. Drive `sync` against a temp root with all three files and assert: `report.failures == ["c.txt": "injected"]`, the persisted baseline contains only `a`/`b`, and a second `sync` with no failing path completes all three (retry works).

- [ ] **Step 2: Run to see it fail**

- [ ] **Step 3: Implement `WorkspaceSyncBaselineStore`**

One manifest per `(rootHash, peerID)` under `~/Library/Application Support/cowcat.ai/workspace-sync-state/`, owner-only atomic writes, corrupt quarantine.

- [ ] **Step 4: Implement `WorkspaceSyncEngine.sync`**

Scan local; fetch remote (fail immediately, no baseline change if unreachable); `WorkspaceSyncPlanner.plan`. Before each operation re-verify the source fingerprint still matches what it was planned from (else record an `issue` "changed during sync" and skip). Preserve conflict losers first (local → `.cowcat.ai-conflicts/<UTC>-<shortid>/<path>`; remote → `preserveRemote`). Apply batches by kind, merge `WorkspaceSyncTransferResult` into `failures`, and advance the baseline **only** for paths that reached a terminal state this run (applied or already-converged); a skipped/failed path keeps its old baseline row so the next run retries it. Sum `copied`/`deleted`/`conflicts`, add scanner `issues`.

- [ ] **Step 5: Run the test**

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/WorkspaceSyncEngine.swift Sources/CowcatAI/WorkspaceSyncSelfTest.swift
git commit -m "feat(workspace-sync): atomic baseline engine with partial-failure recovery"
```

---

### Task 6: Main-actor controller — scheduling, coalescing, shared across windows

**Files:** Create `Sources/CowcatAI/WorkspaceSyncController.swift`; modify `Sources/CowcatAI/Panes.swift`, `Sources/CowcatAI/ChatModel.swift`, `Sources/CowcatAI/ContentView.swift`; test flag case 6 with injected runner/delays.

**Interfaces:**
```swift
@MainActor final class WorkspaceSyncController: ObservableObject {
    static let shared = WorkspaceSyncController()
    static let coalesceInterval: TimeInterval = 2
    static let reconcileInterval: TimeInterval = 30
    static let unreachableBackoff: [TimeInterval] = [10, 60, 300]
    @Published private(set) var roots: [SyncRootStatus]
    init(runSync: @escaping @Sendable (URL, Workspace, WorkspaceSyncPeerTransport) async throws -> WorkspaceSyncReport,
         transportFactory: @escaping (Workspace) -> WorkspaceSyncPeerTransport?)  // test injection seam
    func reload(workspaces: [Workspace])
    func setSharing(_ shared: Bool, peerIDs: [String], for root: URL)
    func syncNow(root: URL, peerID: String)
    func stop()
}
```
`SyncRootStatus` is `ObservableObject`-friendly (`lastSync`, `running`, `conflicts`, `failures`, `reachable`) per root.

- [ ] **Step 1: Write the failing offline test**

`WorkspaceSyncControllerTest` (injected) asserts: two local FSEvents within the coalesce window produce ≤1 run; `setSharing(false,_:)` stops further scheduling; an unreachable transport produces backoff transitions `[10, 60, 300]` and then a later reachable call runs and resets; `stop()` cancels timers.

- [ ] **Step 2: Run to see it fail**

- [ ] **Step 3: Implement `WorkspaceSyncController`**

One `SyncRootWorker` per shared root (keyed by root hash): an FSEvents stream (CoreServices) with 2 s coalescing, a 30 s reconciliation timer while reachable, and non-decreasing `[10, 60, 300]` backoff that resets on success. At most two workers run concurrently; a peer never overlaps itself (pending rerun coalesced). Work runs off the main actor (`runSync` is async and calls `WorkspaceSyncEngine.sync` on a background task) and publishes `SyncRootStatus`. `setSharing` persists then reloads; `stop` cancels timers/tasks and invalidates FSEvents so an unshared root stops scheduling (an in-flight SSH is bounded by its timeout, not interrupted).

- [ ] **Step 4: Wire one shared controller through panes and windows**

`WorkspaceSyncController` is a `shared` singleton created once in production; `PaneStore`/`ChatModel` accept an injected controller for tests but default to `shared`, so split panes and multiple windows never run duplicate syncs for the same root. `PaneStore.changeWorkspaceFolder` and `refreshAll` call `workspaceSync.reload(workspaces:)`; `ContentView` `.task` calls `reload(workspaces: panes.primary.workspaces)` after `refreshAll`.

- [ ] **Step 5: Run the test**

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/WorkspaceSyncController.swift Sources/CowcatAI/Panes.swift Sources/CowcatAI/ChatModel.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/WorkspaceSyncSelfTest.swift
git commit -m "feat(workspace-sync): shared coalescing controller with reachability backoff"
```

---

### Task 7: Settings UI — share/unshare, peer selection, sync now, status

**Files:** Create `Sources/CowcatAI/WorkspaceSyncSettingsView.swift`; modify `ContentView.swift` (embed in `SettingsView` Workspaces section); pure selection test flag case 7.

**Interfaces:** `WorkspaceSyncSettingsView(panes: PaneStore)` — sharing toggle, a checkbox list of existing `.ssh` workspaces, `Sync now`, and per-peer `SyncRootStatus` line.

- [ ] **Step 1: Write the failing offline test**

`WorkspaceSyncSettingsTest`: sharing cannot be enabled with zero chosen SSH workspaces; choosing at least one persists via `WorkspaceSyncStore`; a later unresolvable stored peer id surfaces as a red error rather than crashing.

- [ ] **Step 2: Run to see it fail**

- [ ] **Step 3: Implement the view**

For the active local root: toggle disabled unless ≥1 `.ssh` workspace exists; multi-select list reusing `Workspace.subtitle`; `Sync now`; one status line per peer (last sync, running, conflicts, failures, reachable); secret-exclusion and LAN-trust caption. Toggle/selection changes call `setSharing` immediately (no separate Save needed).

- [ ] **Step 4: Run the test**

- [ ] **Step 5: Commit**

```bash
git add Sources/CowcatAI/WorkspaceSyncSettingsView.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/WorkspaceSyncSelfTest.swift
git commit -m "feat(workspace-sync): settings UI for sharing, peers, sync now and status"
```

---

### Task 8: Registration, live localhost test, docs, version, verification

**Files:** `Sources/CowcatAI/CowcatAIApp.swift`, `Sources/CowcatAI/SelfTest.swift`, `scripts/release_check.sh`, `.github/workflows/ci.yml`, `docs/DEVELOPING.md`, `GUIDE.md`, `CHANGELOG.md`, `docs/ROADMAP.md`, `VERSION`.

- [ ] **Step 1: Register flags**

Register `--workspace-sync-test` (offline) and `--workspace-sync-ssh-test` (live localhost). Add the offline flag to CI; add the live flag to `EXCLUDED=(...)` in `release_check.sh` and to the live-checks list in `docs/DEVELOPING.md`.

- [ ] **Step 2: Write the live localhost test**

`workspaceSyncSSHTest()` mirrors `sshTest`: two temp roots, peer = `SSHConfig(user: NSUserName(), host: "localhost", ...)`. Stage files and run `WorkspaceSyncEngine.sync` both directions; assert: trees converge, `.env`/`id_ed25519` never arrive on the peer, a delete-with-no-other-change propagates, delete-vs-edit yields a conflict and preserves the edit, symlinks are skipped, and binary bytes round-trip exactly — once in rsync mode and again under `COWCAT_AI_SYNC_FORCE_HASHED=1`.

- [ ] **Step 3: Bump version and docs**

`scripts/bump_version.sh minor` (→ 0.63.0). Fill the `## v0.63.0 — 2026-12-18` CHANGELOG (Added: W1 workspace sync; security note). Add a **Workspace sync** GUIDE section (opt-in, peer selection, Sync now, `.cowcat.ai-conflicts/`, secrets never sync) and bump the GUIDE revision number. Set Peer workspace access to **In progress (W1)** in ROADMAP.

- [ ] **Step 4: Full verification**

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./scripts/release_check.sh
python3 -m unittest discover -s Dispatcher/tests
swift build
.build/debug/CowcatAI --workspace-sync-test
.build/debug/CowcatAI --selftest
.build/debug/CowcatAI --workspace-sync-ssh-test
COWCAT_AI_SYNC_FORCE_HASHED=1 .build/debug/CowcatAI --workspace-sync-ssh-test
```
Expected: release gate OK (0.63.0 / 0.8.0 / 2.9.2), dispatcher suite green, offline sync green, live sync green in both transports.

- [ ] **Step 5: Commit**

```bash
git add Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/SelfTest.swift scripts/release_check.sh .github/workflows/ci.yml docs/DEVELOPING.md GUIDE.md CHANGELOG.md docs/ROADMAP.md VERSION
git commit -m "release(workspace-sync): document W1, register tests, bump app to 0.63.0"
```

- [ ] **Step 6: Report, do not ship**

Do not push, tag, publish, run `make_dist.sh`, or upload to Drive. Report the exact commands and their verified outputs and stop.
