# cowcat.ai Identity Rename Design

## Intent

Replace the retired project identity with **cowcat.ai** across the complete repository and its live GitHub presence. Backward compatibility and stable commit IDs are explicitly out of scope.

## Goals

- Use `cowcat.ai` for product, display, documentation, application-bundle, archive, and repository naming.
- Use `cowcat.ai` for Swift modules and upper-camel identifiers, `cowcatAI` for lower-camel identifiers, `cowcat_ai` for lowercase code identifiers, and `COWCAT_AI` for environment keys.
- Use `ai.cowcat` for bundle identifiers.
- Rewrite all local branches, remote branches, tags, file paths, reachable blob contents, commit messages, and annotated-tag messages.
- Rename the GitHub repository to `thebigbigbuzz/cowcat.ai` and update its metadata and default-branch references.
- Update existing GitHub release titles, notes, and assets, rebuilding assets whose embedded application identity changed.
- Preserve all work that was uncommitted when the rename began.
- Add an automated guard that fails if the retired identity returns.

## Non-goals and anti-goals

- No compatibility aliases, migration shims, fallback environment keys, or dual naming.
- No unrelated feature work, version bump, or new release.
- No modification of external backups or personal application data outside the confirmed repository/GitHub scope.
- No rewrite in the original checkout; a previous history operation damaged that checkout.
- No claim of completion while reachable Git objects, tracked paths, repository metadata, or release metadata still contain the retired identity.

## Approaches

1. **Current-tree rename only.** Lowest risk, but leaves the old identity throughout history and release metadata. Rejected because it does not meet the requested scope.
2. **In-place history rewrite.** Fewer moving parts, but risks the dirty checkout and repeats a previously damaging operation. Rejected.
3. **Isolated full rewrite.** Back up refs and uncommitted work, clone into scratch space, checkpoint the work, rewrite all refs, verify, publish destructive updates, then move the verified checkout into the new local path. Selected.

## Implementation decisions

- Keep the SwiftPM executable target and module as `cowcat.ai`; name the application bundle `cowcat.ai.app` and distribution assets `cowcat.ai-<version>.*`.
- Rename `Sources` to `Sources/CowcatAI` and rename identity-bearing Swift types/files with the `cowcat.ai` prefix.
- Use `~/Documents/cowcat.ai`, `~/.cowcat.ai`, and `Application Support/cowcat.ai` in new paths and documentation.
- Replace the former hand-tool artwork with a drawn cat mark in both the SwiftUI view and exported application icon on every rewritten ref.
- Rewrite binary blobs only when their buildable source changes; do not perform byte replacement inside signed binaries or compressed images.
- Regenerate tracked screenshots from the renamed application so visible chrome, artwork, and copy use cowcat.ai.
- Keep release version numbers and tag names unchanged; their identities and contents change, their versions do not.
- Publish only after a clean isolated verification. Preserve the original checkout and ref bundle until remote and local verification both pass.

## Verification

- Run the identity guard against the current tree and every reachable object/ref.
- Run dispatcher, mobile, release-consistency, Swift debug/release, and all CI self-test commands.
- Inspect app bundles and distribution filenames for the new identity.
- Query GitHub after publication to verify repository, refs, release metadata, and asset names.
- Repeat the identity scan after moving the renamed checkout into place.
