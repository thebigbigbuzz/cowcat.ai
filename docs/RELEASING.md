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
5. **Refresh `docs/ROADMAP.md`:** move completed items out of the pending table.
6. **Build and verify:** `./scripts/make_app.sh`, install to `/Applications`,
   then run the selftests from the installed bundle and smoke test chat,
   workspaces and the model server.
6b. **Privacy sweep (automatic).** `make_app.sh` bundles a sanitized registry
   (no LM Link device ids) and both `make_app.sh` and `make_dist.sh` run
   `scripts/scan_release_privacy.py`. The build fails on provider keys, private
   keys, `/Users/<name>` paths, emails, real device identifiers, or known
   device/host names. Never upload an artifact that fails the sweep.
7. **Build the installer and publish it (every version change):**

   ```sh
   ./scripts/make_dist.sh        # dist/cowcat.ai-<version>.{pkg,sha256,txt}
   COWCAT_AI_NOTARIZE=1 ./scripts/make_dist.sh   # + Developer ID sign + notarize + staple
   ./scripts/sign_notarize.sh cowcat.ai.app      # standalone: sign + notarize + staple a built app
   ```

   Developer ID signing is opt-in: set `COWCAT_AI_NOTARIZE=1` (and, if your
   notarytool profile isn't named `cowcat.ai-Notary`, `NOTARY_PROFILE=<name>`). It
   requires a `Developer ID Application` certificate in the login keychain and a
   stored notarytool profile (see the header of `scripts/sign_notarize.sh`).

   Upload the three files to Google Drive, folder `dist/<version>` in the
   maintainer account (drive id `9990c181`, `dist` folder id
   `1svpAeKAzYC2h-9CQii-cqGuxntsXaONB`). The Drive connector cannot read the
   repository directory, so copy the files to the session scratchpad first and
   upload from there. Create `dist/<version>` if it does not exist; never
   overwrite a published version folder.
8. **Tag and push:** `git tag -a v<version>-rcN -m "..."` and
   `git push origin main --tags`. Promote to a final tag on the user's
   sign-off.

   A GitHub release (with the installer attached) is published **only on the
   user's direct order** — never automatically as part of this flow. When
   ordered: `gh release create v<version>
   dist/cowcat.ai-<version>.{pkg,sha256,txt} --title "cowcat.ai v<version>"
   --notes-file <the CHANGELOG entry>`. GitHub marks *Latest* by publish
   time, so when backfilling several versions publish oldest first.
9. **Confirm CI:** the Actions run for the pushed commit must be green.
