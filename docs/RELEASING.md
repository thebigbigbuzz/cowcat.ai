# Releasing cowcat.ai

Run these steps in order. The release gate enforces most of them automatically.

1. **Release gate:** `./scripts/release_check.sh` must pass. It verifies that
   versions agree, the changelog has an entry for the current `VERSION`, and
   that **every registered selftest is run by CI** (network/live flags are
   allowlisted in the script).
2. **Add a selftest?** Register its flag in `CowcatAIApp.swift`, add a CI
   step for it, and only then bump. The gate fails the release otherwise.
3. **Bump versions:** `VERSION` (app) and, if the dispatcher changed,
   `Dispatcher/VERSION` plus `DispatcherCoreInfo.version` in
   `DispatcherClient.swift`.
4. **Changelog:** add `## v<app version> — <date>` to `CHANGELOG.md`; note
   dispatcher changes in `Dispatcher/CHANGELOG.md`. Headings use an em dash.
5. **Refresh docs:** update the download links and version markers in
   `README.md` and `GUIDE.md`, update capabilities/status in `SECURITY.md`,
   `docs/WHAT-IS-THE-DISPATCHER.md`, `docs/GOOGLE-DRIVE.md` and
   `docs/ROADMAP.md` as needed, and move completed items out of the roadmap's
   pending table. The release gate checks that README, GUIDE, ROADMAP and
   DEVELOPING name the current `VERSION`.
6. **Build and verify:** `./scripts/make_app.sh`, install to `/Applications`,
   then run the selftests from the installed bundle and smoke test chat,
   workspaces and the model server.
6b. **Privacy sweep (automatic).** `make_app.sh` bundles a sanitized registry
   (no LM Link device ids) and both `make_app.sh` and `make_dist.sh` run
   `scripts/scan_release_privacy.py`. The build fails on provider keys, private
   keys, `/Users/<name>` paths, emails, real device identifiers, or known
   device/host names. Never upload an artifact that fails the sweep.

   The sweep also reads the code signature, because `Contents/_CodeSignature/`
   is opaque to a byte scan and macOS shows the certificate's common name to
   every user who opens the app. A `Developer ID` signer whose name is not
   allow-listed fails the build: pass
   `--allow-signing-identity "<name>"` or set
   `COWCAT_ALLOWED_SIGNING_IDENTITIES="Name One,Name Two"`. Unsigned builds are
   unaffected, so `make_app.sh` before signing stays green.

   `--git-history <repo>` applies the same rule to `git log` across all refs
   (author and committer addresses that are not GitHub *noreply* or
   `localhost`/`example.invalid`). It is not part of the build gate because it
   reports historical commits that only a history rewrite can fix.
7. **Build the installer and publish it (every version change):**

   ```sh
   COWCAT_AI_NOTARIZE=1 ./scripts/make_dist.sh   # Developer ID sign + notarize + staple -> .pkg
   ./scripts/make_dist.sh        # unsigned .pkg + app .zip: dist/cowcat.ai-<version>-<arch>.{pkg,zip,sha256,txt}
   ./scripts/sign_notarize.sh cowcat.ai.app      # standalone: sign + notarize + staple a built app
   ```

   Releases ship the signed, notarized, and stapled `.pkg`; build them from the
   release tag (e.g. in a temporary `git worktree` at the tag) so the artifact
   matches `VERSION` and the changelog exactly. With `COWCAT_AI_NOTARIZE=1`
   and both certificates present, `make_dist.sh` deep-signs the app with
   `Developer ID Application`, notarizes and staples it, signs the `.pkg` with
   `Developer ID Installer`, notarizes and staples the `.pkg`, and writes only
   `{pkg,sha256,txt}` — a signed `.pkg` ships alone, with no `.zip` beside it.
   The standalone `make_dist.sh` path is unsigned: it produces an app `.zip`, a
   development-signed app, and an unsigned `.pkg` that Gatekeeper refuses; do
   not publish those.

   Artifact names carry the architecture (`arm64`, `x86_64`, or `universal`)
   read from the built binary, so both officially supported architectures
   (Apple silicon `arm64` and Intel `x86_64`) publish from one `VERSION`.
   Intel (x86_64) artifacts are cross-built on Apple silicon:

   ```sh
   COWCAT_ARCH=x86_64 COWCAT_APP=cowcat.ai-x86_64.app ./scripts/make_app.sh
   COWCAT_APP=cowcat.ai-x86_64.app COWCAT_AI_NOTARIZE=1 ./scripts/make_dist.sh
   ```

   Without Rosetta 2 the cross-built binary cannot run on the build host: the
   icon export falls back to the existing bundle's `AppIcon.icns` and the
   in-app LM Studio import test is skipped with a warning. Run the selftests on
   real Intel hardware before shipping an Intel build; LM Studio does not
   support Intel Macs, so the release notes point Intel users at Ollama /
   llama.cpp / LM Link peers / Gemini.

   Developer ID signing requires a `Developer ID Application` certificate and a
   `Developer ID Installer` certificate in the login keychain plus a stored
   notarytool profile (see the header of `scripts/sign_notarize.sh`); set
   `NOTARY_PROFILE=<name>` if the profile isn't named `cowcat.ai-Notary`, and
   allow-list the signer's common name for the privacy sweep via
   `COWCAT_ALLOWED_SIGNING_IDENTITIES="<name>"`. Without the certificates,
   `make_dist.sh` still works but produces unsigned artifacts.

   Verify before uploading: `pkgutil --check-signature`, `xcrun stapler
   validate`, and `spctl -a -vv -t install` must all accept each `.pkg`, and
   `shasum -a 256 -c` must pass.

   Keep the generated files in `dist/` until a GitHub release is explicitly
   ordered in step 8. Never upload artifacts automatically or publish account,
   drive, or folder identifiers in public documentation.
8. **Tag and push:** `git tag -a v<version>-rcN -m "..."` and
   `git push origin main --tags`. Promote to a final tag on the user's
   sign-off.

   A GitHub release (with the installer attached) is published **only on the
   user's direct order** — never automatically as part of this flow. When
   ordered: `gh release create v<version>
   dist/cowcat.ai-<version>-<arch>.{pkg,sha256,txt} --title "cowcat.ai v<version>"
   --notes-file <the CHANGELOG entry>`, attaching both supported architectures
   (`arm64` and `x86_64`) for every release. The signed, notarized `.pkg` is the
   only install artifact — no `.zip` is attached. GitHub marks *Latest* by
   publish time, so when backfilling several versions publish oldest first.
9. **Confirm CI:** the Actions run for the pushed commit must be green.
