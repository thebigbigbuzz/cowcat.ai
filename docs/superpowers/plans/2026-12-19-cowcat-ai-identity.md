# cowcat.ai Identity Rename Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eliminate the retired identity from every reachable repository object and the live GitHub project while shipping a tested cowcat.ai tree.

**Architecture:** Work in an isolated clone with a ref bundle and binary WIP patch as recovery points. Use compatible `git filter-repo` filename and blob callbacks for all refs, then rebuild artifacts and publish the verified result with destructive Git updates and the GitHub API.

**Tech Stack:** Swift 5.10/SwiftUI, Python 3 stdlib, shell, Git/git-filter-repo, GitHub CLI/API.

**Spec:** `docs/superpowers/specs/2026-12-19-cowcat-ai-identity-design.md`

## Global Constraints

- Product/display/repository name is exactly `cowcat.ai`; code prefixes are `CowcatAI`, `cowcatAI`, `cowcat_ai`, and `COWCAT_AI` as context requires.
- Bundle identifiers use `ai.cowcat`.
- No compatibility aliases or fallback names.
- Never run history rewriting in the original checkout.
- Preserve the pre-existing uncommitted source, documentation, and image changes.
- Do not change version numbers or create a new release.

## Review Focus

- Context-sensitive spelling: a valid Swift module must not receive a dotted product name; Task 2 transformation fixtures and Task 3 build cover this.
- Binary assets: text scans cannot see product names rendered into pixels; Task 4 regenerates screenshots and inspects app/distribution contents.
- Hidden history: a clean current tree can conceal old blobs or tag messages; Task 2 scans every reachable object and ref.
- Dirty-work preservation: the rename must not discard pre-existing edits; Task 1 compares the checkpoint against the binary patch.
- Partial remote publication: rewritten SHAs and release assets must agree; Task 5 queries live refs and release metadata after every mutation group.

---

### Task 1: Recovery Points and Isolated Baseline

**Files:**
- Create: scratch ref bundle and binary WIP patch
- Create: `docs/superpowers/specs/2026-12-19-cowcat-ai-identity-design.md`
- Create: `docs/superpowers/plans/2026-12-19-cowcat-ai-identity.md`

**Interfaces:**
- Produces: an isolated branch containing all original local refs and the preserved working state.

- [ ] **Step 1: Back up all refs and the complete binary working diff**
Run `git bundle create <scratch>/original-refs.bundle --all` and `git diff --binary > <scratch>/pre-rename-wip.patch`.
Expected: both files are non-empty and the bundle verifies.
- [ ] **Step 2: Clone into scratch, materialize every local branch, and apply the WIP patch**
Expected: `git diff --binary` in the isolated clone matches the original patch and no original-checkout file changes.
- [ ] **Step 3: Run baseline checks**
Run dispatcher tests, mobile tests, and `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build`.
Expected: 223 dispatcher tests, 29 mobile tests, and Swift build all exit 0.
- [ ] **Step 4: Checkpoint the preserved work and this design/plan**
Commit `chore: preserve working state before identity rename`, then `docs: design cowcat.ai identity rename`.

### Task 2: Identity Guard and All-Ref Rewrite

**Files:**
- Create: `scripts/check_project_identity.py`
- Modify: `scripts/release_check.sh`
- Modify: `.github/workflows/ci.yml`
- Modify: every identity-bearing tracked file/path on every ref

**Interfaces:**
- Produces: `python3 scripts/check_project_identity.py [--all-refs]`, exiting nonzero on any retired spelling in refs, paths, remote URLs, messages, or blobs.

- [ ] **Step 1: Write the identity guard before renaming**
Construct the retired spelling at runtime so the guard itself does not violate the invariant. Check tracked paths/content and require the new package/product markers; add `--all-refs` for every reachable object, commit/tag message, and ref name.
- [ ] **Step 2: Watch the guard fail**
Run `python3 scripts/check_project_identity.py --all-refs`.
Expected: nonzero exit with current-tree historical identity findings.
- [ ] **Step 3: Test context-sensitive transformation fixtures**
Verify Swift identifiers become `CowcatAI`, prose becomes `cowcat.ai`, environment keys become `COWCAT_AI`, and bundle identifiers become `ai.cowcat` before running the rewrite.
- [ ] **Step 4: Rewrite every branch/tag in the isolated clone**
Use `git filter-repo --force --filename-callback <callback> --blob-callback <callback> --message-callback <callback>`; never run it in the original checkout.
Expected: command exits 0 and all original local branches/tags remain present with rewritten object IDs.
- [ ] **Step 5: Watch the guard pass**
Run `python3 scripts/check_project_identity.py --all-refs`.
Expected: zero findings.
- [ ] **Step 6: Integrate the guard and commit**
Add the current-tree guard to release consistency and the all-ref guard to CI. Commit `refactor: rename project to cowcat.ai`.

### Task 3: Source and Build Verification

**Files:**
- Modify: only files shown broken by Task 2 verification

**Interfaces:**
- Consumes: the rewritten `CowcatAI` Swift target and cowcat.ai product paths.

- [ ] **Step 1: Run focused Python and release checks**
Run dispatcher/mobile suites and `scripts/release_check.sh` with an isolated skill directory.
Expected: all exit 0.
- [ ] **Step 2: Build debug and release**
Run both configurations with the documented Xcode `DEVELOPER_DIR`.
Expected: both exit 0 and produce the `CowcatAI` executable.
- [ ] **Step 3: Run every CI self-test**
Execute each project self-test listed in `.github/workflows/ci.yml` against `.build/debug/CowcatAI`.
Expected: all exit 0.
- [ ] **Step 4: Commit any rename-specific fixes**
Each fix must be preceded by its failing check. Commit `fix: complete cowcat.ai build integration` if needed.

### Task 4: Application, Screenshots, and Release Assets

**Files:**
- Regenerate: `docs/images/*.png`
- Regenerate: ignored app and distribution artifacts

**Interfaces:**
- Produces: cowcat.ai-named application and historical prerelease assets matching rewritten tag content.

- [ ] **Step 1: Build the renamed app**
Run `scripts/make_app.sh`; inspect bundle executable, Info.plist, resources, and user-visible strings.
Expected: `cowcat.ai.app` with `ai.cowcat` bundle identity and no retired spelling.
- [ ] **Step 2: Regenerate tracked screenshots**
Use the project's UI rendering/automation flow and preserve the five pre-existing screenshot updates.
Expected: all five screenshots show cowcat.ai and remain valid PNGs.
- [ ] **Step 3: Rebuild the existing prerelease assets from its rewritten tag**
Use an isolated detached worktree at `v0.62.2-prealpha.2`; generate cowcat.ai-named package/checksum/notes assets and inspect archive contents.
Expected: no retired path or name inside the produced application/package payload.
- [ ] **Step 4: Commit regenerated tracked images**
Commit `docs: regenerate cowcat.ai screenshots`.

### Task 5: Destructive GitHub Publication

**Files:**
- Modify: GitHub repository metadata, remote refs, and existing release

**Interfaces:**
- Consumes: locally verified rewritten refs and rebuilt release assets.

- [ ] **Step 1: Rename the repository and update metadata**
Use authenticated GitHub API/CLI to rename to `thebigbigbuzz/cowcat.ai` and set cowcat.ai copy/homepage.
Expected: API `full_name` is `thebigbigbuzz/cowcat.ai`.
- [ ] **Step 2: Force-publish rewritten main and all tags**
Update the isolated remote URL, force-push main and every remote tag, and delete any remote ref not present in the verified rewritten set.
Expected: live ref tips exactly equal local rewritten refs.
- [ ] **Step 3: Update the existing release**
Rewrite title/body, remove old assets, and upload the verified cowcat.ai assets.
Expected: release metadata and every asset name use cowcat.ai.
- [ ] **Step 4: Verify the live project**
Query repository, refs, release, and workflow metadata independently.
Expected: no retired identity remains in any returned field.

### Task 6: Install the Renamed Checkout and Final Audit

**Files:**
- Rename: local checkout and identity-bearing generated/ignored project files

**Interfaces:**
- Produces: the verified repository at the selected local checkout path with its origin pointing to the renamed GitHub repository.

- [ ] **Step 1: Move the verified checkout into place**
Retain a recovery copy until the final audit; remove the empty old parent directory and set the new origin URL.
Expected: the old checkout path no longer exists.
- [ ] **Step 2: Rename project-owned local artifacts and curated memory**
Update identity-bearing memory filenames/content and generated app/dist paths without touching unrelated user data or external backups.
Expected: no retired spelling in the renamed project directory, including ignored files and `.git` reachable content.
- [ ] **Step 3: Run final fresh verification**
Run the all-ref identity guard, both Python suites, release consistency, debug/release builds, all self-tests, and live GitHub queries.
Expected: every command exits 0 and scans report zero findings.
- [ ] **Step 4: Perform a separate whole-diff review and finish**
Review the complete transformation for accidental behavior changes, record any rulings, and remove only this plan's scratch workspace after recovery points are no longer needed.
