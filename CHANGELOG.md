# Changelog

All notable changes to cowcat.ai are documented here. Releases before
v0.40.0 shipped as "pre-rename"; entries below use the current name.
Format: [Keep a Changelog](https://keepachangelog.com/) · Versioning: SemVer.

## v0.72.10.53 — 2026-12-27
### Fixed
- **Hermetic routing tests.** The new own-hardware warning test and slow-model
  routing test now point LM Studio at a local `/v1/models` stub, so CI no
  longer depends on an LM Studio server running on the runner (both passed
  locally only because the build Mac's server was reachable). App and
  dispatcher behavior are unchanged from v0.72.10.52.

## v0.72.10.52 — 2026-12-27
### Added
- **Credits-exhaustion auto-fallback.** Provider payment failures (HTTP 402,
  e.g. OpenRouter `weight_exceeds_budget`, and credit/quota markers such as
  `insufficient_quota`) now fail with exit 4, error `credits`, and a `fallback`
  model id. The fallback prefers free/local/LAN models fitted to the task and
  skips blacklisted, circuit-open, disconnected, excluded, saturated and
  primary-server models; Sensitive mode never suggests WAN models. Chat retries
  the turn once on the fallback with a visible `NOTICE` and keeps using it for
  the remaining tool rounds; the notice never travels to the model. New tests
  cover the 402 path, generic HTTP errors, Sensitive mode and disconnected local
  models.
- **llama-swap prompt-cache hint.** `openai-call` sends `cache_prompt: true` to
  llama-swap models only, so repeated long agent rounds reuse the KV prefix
  instead of re-prefilling; the field is stripped for providers that reject
  unknown body keys.
- **Auto-compaction and watchdog supervision.** The queue runner and peers
  watcher run the compact pass every 6 h (stale tasks/reservations plus fitness
  entries for models the registry can no longer route), and
  `scripts/watchdog.py` (with opt-in `install_watchdog.sh`) supervises the app,
  peers watcher, LAN endpoints, queue runner and pending depth.

### Fixed
- **Slow LAN models no longer keep primary.** Observed p95 latency now carries
  a steeper penalty (cap 40 × the policy latency weight, rationale at ≥600 s),
  so a many-minute tail loses to a model that actually finishes.
- **Stale fitness pruning.** `compact` removes fitness entries for models the
  registry can no longer route, keeps entries with events in the last ≥7 days,
  skips the prune when the registry is unavailable, and writes nothing on
  `--dry-run`.
- **Memory notes accept a `.md` suffix.** Read and write strip a trailing `.md`
  from slugs instead of rejecting them.
- **LAN-timeout selftest is hermetic.** Selftests pin built-in LAN/local timeout
  defaults so a stored 2 h preference no longer fails `--selftest`, and assert
  that a longer configured timeout extends the stall allowance.
- **High-complexity warning noise.** The free-tier warning is suppressed for
  own hardware (LM Studio local / llama-swap) and strong-class models; it had
  fired on 95/200 recent routes.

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
