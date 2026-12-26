# De-Bionic + Storage-Relocation Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Migrate cowcat.ai from the legacy "Bionic/pre-rename" naming and Application-Support storage to a cowcat.ai-native layout: non-secure data defaults to `~/Documents/cowcat.ai/`, secure credentials live only in `~/.cowcat.ai/` under the user's home, and every `bionic`/`pre-rename`/`pre-rename` reference is removed from the codebase.

**Architecture:** A one-shot migration moves existing non-secure data into the new Documents root and the secure key into `~/.cowcat.ai/` (never deleting keys). Constant-driven path resolution (single `CowcatAIPaths` authority) replaces hardcoded paths. The de-Bionic rename is a mechanical, identifier/token rewrite across Swift, `router.py`, `wsk.py`, scripts, and docs, driven by tests and `release_check.sh` gate.

**Tech Stack:** Swift 5.10 / SwiftUI / macOS 14+, Foundation, CryptoKit, SQLite3; Python 3 (dispatcher `router.py`, `wsk.py`); zsh build scripts; git. No new SwiftPM dependencies.

**Spec:** This plan. Related: `docs/superpowers/specs/2026-12-18-m2-import-fidelity-design.md` (M2 import), `GUIDE.md` "Skills", `docs/ROADMAP.md`.

**Source repo home (after task 2):** `~/cowcat.ai`
**App data root (non-secure):** `~/Documents/cowcat.ai/`
**Secure root:** `~/.cowcat.ai/`

---

## File Structure

- **`Sources/CowcatAI/CowcatAIPaths.swift`** (new) — single authority for `/Documents/cowcat.ai` data root and `~/.cowcat.ai` secure root, with env overrides preserved (`COWCAT_AI_WORKSPACE` stays; `PRE_RENAME_WORKSPACE`/`PRE_RENAME_WORKSPACE` removed).
- **`Sources/CowcatAI/WorkspaceLocation.swift`** — default workspace → `~/Documents/cowcat.ai/Workspace`; drop legacy env aliases.
- **`Sources/CowcatAI/DefaultsMigration.swift`** — replace `migrateSupportDirectory` (Application Support) with a `migrateToDocumentsAndHome()` that moves non-secure data and preserves the key.
- **Rename (mechanical, token-level):**
  - Path `.pre-rename` → `.cowcat.ai`; `pre-rename` → `cowcat_ai`.
  - Identifier/prefix `pre-rename`/`pre-rename` → `cowcat.ai`/`cowcat_ai`.
  - Type/method/var `Bionic*` (Swift) → `LmStudio*` for the LM-Studio import compatibility surface (`BionicImporter`→`LmStudioImporter`, `BionicProjects`→`LmStudioProjects`, `BionicSessionReader`, `BionicImport*`, etc.); `bionic_projects_dir`→`lmstudio_projects_dir`.
  - CLI flags `--import-bionic*` → `--import-lmstudio*`.
  - UserDefaults keys `pre-rename*` → `cowcat.ai*`; legacy `PreRename*` read only for migration.
  - Env `PRE_RENAME_WORKSPACE`/`PRE_RENAME_WORKSPACE` → removed (only `COWCAT_AI_WORKSPACE`).
  - `Dispatcher/router.py` `APP_HOME` / `PRE_RENAME_HOME` → `~/.cowcat.ai/dispatcher` / legacy migration from old; `DEVICE_POLICY_PATH`, `STATE_DIR` under `~/.cowcat.ai`; `.pre-rename` in worker/registry paths.
  - `Mobile/wsk.py` `_dispatcher_home()` → `~/.cowcat.ai/dispatcher`.
  - `DispatcherDeliveryLog.swift`, `DevicePolicy.swift`, `APIKeyStore.swift` paths → `~/.cowcat.ai`/Documents as appropriate.
  - docs (GUIDE, README, SECURITY, CHANGELOG, ROADMAP, DEVELOPING) updated.

## Task List

### Task 1 — Safeguard current state (lossless)
- [ ] `git add -A && git commit` the uncommitted import-skills work in `~/Documents/cowcat.ai`.
- [ ] Upload a fresh `cowcat.ai-current-YYYY-MM-DD-HHMM.tar.gz` snapshot of the repo to thebigbigbuzz Drive (`cowcat.ai-backups` folder).

### Task 2 — Relocate source repo
- [ ] Create `~/cowcat.ai`; move the repo there (preserving `.git`).
- [ ] Verify git log + `--import-skills-cli-test` still present/passing after move.

### Task 3 — Restore `~/Documents/cowcat.ai` from the frozen backup
- [ ] Restore the 00:44 `cowcat.ai-frozen-backup-2026-12-18.tar.gz` contents into `~/Documents/cowcat.ai/` (this becomes the app data root).
- [ ] Confirm API key file is NOT in the restored documents (key lives only in `~/.cowcat.ai` after migration).

### Task 4 — Add `CowcatAIPaths` + repoint non-secure data root
- [ ] RED: write `CowcatAIPathsTest` asserting data root = `~/Documents/cowcat.ai`, secure root = `~/.cowcat.ai`.
- [ ] GREEN: implement `CowcatAIPaths`; update `WorkspaceLocation.defaultWorkspaceURL()`.
- [ ] Update `DefaultsMigration` to `migrateToDocumentsAndHome()` (preserve key).

### Task 5 — Relocate secure data to `~/.cowcat.ai`
- [ ] RED: test asserting dispatcher `CONFIG_PATH`/`STATE_DIR`/`DEVICE_POLICY_PATH` resolve under `~/.cowcat.ai` and legacy path migrated; key preserved.
- [ ] GREEN: update `Dispatcher/router.py` home resolution + migration; `Mobile/wsk.py`; Swift delivery-log/device-policy/APIKeyStore.
- [ ] Run dispatcher + mobile tests.

### Task 6 — De-Bionic rename (token rewrite + tests)
- [ ] RED: rename tests reference new names; assert no `bionic` left in Sources/Dispatcher/Mobile/scripts.
- [ ] GREEN: rename `.pre-rename`→`.cowcat.ai`, all identifiers/env/UserDefaults/flags; update scripts (`ci.yml`, `pre_release_test.sh`, `release_check.sh`, `make_*.sh`) and docs.
- [ ] Update docs: GUIDE, README, SECURITY, CHANGELOG, ROADMAP, DEVELOPING; CHANGELOG entry.

### Task 7 — Install-path purge (preserve API key)
- [ ] Back up old key path; migrate key into `~/.cowcat.ai`; remove old App Support install **without deleting the key**.
- [ ] `--import-skills` default source updated to `~/.cowcat.ai/skills`-less global source (unchanged) and skill target → data root.

### Task 8 — Verification gate
- [ ] `swift build` clean; run `--selftest`, `--import-skills-test`, `--import-skills-cli-test`, dispatcher + mobile tests.
- [ ] `scripts/release_check.sh` passes.
- [ ] `grep -rIi 'bionic'` over `.swift`/`.py`/`.sh` returns nothing (except history/docs references that are intentionally retained as migration notes).
- [ ] Commit per task; final commit with full message.
