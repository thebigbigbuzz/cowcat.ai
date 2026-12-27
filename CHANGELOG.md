# Changelog

All notable changes to cowcat.ai are documented here. Releases before
v0.40.0 shipped as "pre-rename"; entries below use the current name.
Format: [Keep a Changelog](https://keepachangelog.com/) · Versioning: SemVer.

## v0.72.10.51 — 2026-12-27
### Added
- **Google Drive connector (Settings → Connectors).** Native, standards-compliant
  Google Drive integration with no third-party dependencies: OAuth 2.0 for
  Desktop Apps (PKCE S256, `127.0.0.1` loopback redirect, system browser,
  offline/consent, login-Keychain tokens, single-flight refresh, revoke on
  disconnect) and a Drive API v3 REST client (My Drive + shared drives,
  multipart and resumable uploads, exports and partial reads, permissions,
  comments, replies, revisions, changes, shared-drive CRUD, empty trash).
  Three model tools — `google_drive`, `google_drive_permissions`,
  `google_drive_activity` — are offered only when an OAuth client is
  configured and the account is connected, and follow the normal tool policy.
  Drive results are tagged sensitive: a chat that has read Drive data is
  pinned to on-device/LAN models, dispatcher delegation is refused for that
  chat, and Sensitive mode blocks the connector entirely. New
  `--google-drive-test` selftest (235 offline checks) runs in CI. See
  [docs/GOOGLE-DRIVE.md](docs/GOOGLE-DRIVE.md).

### Fixed
- **Drive selftest fixtures and the release privacy sweep.** The Drive selftests
  assemble their synthetic email addresses at runtime (like the discovery
  fixtures), so the compiled binary carries no email-like literal and the
  release privacy sweep passes.
- **Drive content-taint gaps in background calls.** A Drive-tainted chat now
  pins every chat-derived background call local: the dispatcher
  interaction-review record carries the sensitive flag, the chat-title scan and
  dispatcher push wake refuse to run on a WAN model, and the Model-check tool
  reviewer only picks on-device/LAN candidates (LM Link excluded).
- **Google Drive connector edge cases.** `list` keeps its default
  `trashed = false` clause when the word "trashed" only appears inside a
  quoted query literal; `update` rejects empty `content`/`source_path` (which
  silently became a metadata-only no-op), refuses `mime_type`/`convert_to`
  without media, and treats a Google MIME passed as `mime_type` as a
  conversion target; `download` only applies `export_mime_type` to Google
  Workspace documents and includes the file's web link in the not-text error;
  `save_to` refuses a clipped export instead of writing a partial file;
  `save_to`/`source_path` resolve symlinks before the workspace containment
  check (matching the workspace file tools).
- **OAuth loopback listener race and Connectors busy state.** The callback
  timeout task is now synchronized under the listener lock, and Connect marks
  the model busy before its first await so a second click cannot start a
  parallel OAuth flow.

## v0.72.10.50 — 2026-12-26
### Distribution
- **Signed and notarized `.pkg` installers.** The v0.72.10.50 installers for
  Apple silicon (arm64) and Intel (x86_64) are signed with Developer ID
  Application (the app) and Developer ID Installer (the package) certificates,
  notarized by Apple, and stapled; Gatekeeper accepts them with no bypass.
  The GitHub release assets are now `{pkg,sha256,txt}` per architecture; the
  unsigned `.pkg` and development-signed `.zip` were replaced.

### Fixed
- **Flaky CI selftest.** `stream drains stderr concurrently` used a bare
  `/usr/bin/python3` child on the GitHub runner, which timed out on a cold or
  stub interpreter even though stderr draining worked. The probe now fills
  stderr with POSIX `head`/`tr` and allows 10 seconds.

---

Earlier release notes are kept in the Git history (`git log -- CHANGELOG.md`).
