# Changelog

All notable changes to cowcat.ai are documented here. Releases before
v0.40.0 shipped as "pre-rename"; entries below use the current name.
Format: [Keep a Changelog](https://keepachangelog.com/) · Versioning: SemVer.

## v0.72.10.63 — 2026-12-31
### Fixed
- **Every turn now reaches the model, not just the ones that ended with a
  written answer.** `ChatModel.completedHistory` kept a stored turn only when
  it held a tool-call-free assistant text, so a turn abandoned on a tool round
  (Stop, a superseded run, a rate limit) contributed nothing at all: not the
  query, not its tool rounds, not its conclusions. In a live session 12 of 18
  turns — every repo-work turn — never reached the model, so a follow-up like
  "continue" arrived with no antecedent and the same facts were re-derived
  (21 repeated shell commands in one transcript). Model history is now built
  per turn (`ChatModel.Turn` + `modelHistory`'s turn walker): an unfinished
  turn travels as its query plus one line naming what happened to it, a long
  turn is capped to its newest rounds (`turnTokenBudget`, 24k) so one loop
  cannot crowd out the rest, and the newest turn is never dropped. When even
  that does not fit the request budget the escalation shrinks caps, then
  stubs, then drops oldest-first — always with an omission note, so a gap is
  never read as continuity. A request can no longer end on a tool call with
  no result. `--ui-test` covers the unfinished-turn stub, the cap, the
  call/result pairing under a tight budget and the orphaned-call case.

### Changed
- **Status-strip and router-dashboard tooltips now state their behaviour in one
  line.** The cloud-context pulldown, Mobile routing and Paid toggles, and the
  cache-hit counter each carried a multi-sentence `.help()` string that wrapped
  across a macOS tooltip and buried the control's purpose. Each now reads as a
  single sentence: cloud context caps the prompt tokens sent to cloud models
  (local and LAN models unaffected); Mobile routing is latency-biased with a
  700-token output cap; Paid is the global paid-model switch, with free models
  tried first; cache hits are served from the dispatcher's response cache at
  zero tokens and quota. No behaviour changes.

## v0.72.10.62 — 2026-12-31
### Fixed
- **Daily token cap of 0 now means unlimited.** `bounds.daily_tokens = 0` in
  the dispatcher config no longer refuses every call with "daily token cap
  reached"; daily request and daily token caps both treat 0 as unlimited,
  matching `duplicate_limit: 0`. Per-class switches
  (`bounds.daily_token_caps`) and the per-minute rate / monthly spend caps
  are unchanged (those still treat 0 as zero).
- **Routed reasoning models get their published output ceiling.** Open-network
  models now pass the provider-published `max_output_tokens` from the router
  catalog as the reply ceiling, instead of the 4096-token transport default
  that a reasoning model could spend entirely on thinking and return an
  empty, truncated reply.
- **Sidebar telemetry no longer crowds the edge.** The token counter (+ model
  memory badge), the context gauge, and the cloud-context pulldown each get
  their own List row instead of sharing one.

### Changed
- **Auto prompt sizing now uses each model's true context window, for every
  provider and model type.** Gemini rows carry the registry's input limit,
  open-network rows their provider's context, and local/LAN rows their
  inventory's `maxContextLength`; the request fills that window minus room for
  the model's published reply ceiling. The old per-provider constants (200k
  Gemini, 20k for everything else) are gone, so the context meter, the trimmer
  and the provider agree on one number. Only a model whose window no catalog
  publishes falls back to a 32k default, still keeping room for the reply. The
  cloud context pulldown keeps working as a cap below the window, and local and
  LAN models remain exempt from it.

## v0.72.10.61 — 2026-12-30
### Fixed
- **Rapid Settings changes stay in order.** Daily-token-cap writes are
  serialized and stale responses can no longer undo a newer choice or briefly
  re-enable controls after the master switch is turned off.
- **Provider refreshes are protected against concurrent access.** Gemini and
  Copilot model-cache replacement and readers now share locks, preventing the
  crash seen when model activity and a catalog refresh overlapped.
- **Sidebar tools open and reopen reliably.** Every tool row can reopen its
  single-instance window after it closes, and provider rows again expose their
  accessibility identifiers. Settings footer sizing, Skills initial loading,
  and Research window updates were also corrected.

### Changed
- **The guide matches the current app.** The README, user guide, dispatcher
  guide, and roadmap were rewritten around the native sidebar, Settings scene,
  and tool windows. Six screenshots now use friendly fictional Project Atlas
  content instead of real user data.
- **Release testing is more isolated and exhaustive.** The shared headless
  runner discovers every CI self-test, sanitizes inherited credentials, and
  gives each test temporary state. New window-targeting, sidebar-reopen,
  screenshot, and runner regressions cover this release's fixes.

## v0.72.10.60 — 2026-12-30
### Fixed
- **No hourly request cap on hosted provider families.** The strict bounds
  no longer enforce `hourly_requests` (previously a default of 80 per family),
  so sustained work no longer fails with `hourly request cap reached`. Hourly
  counts stay visible in `bounds` output for information only; daily request,
  per-minute rate, daily token, spend and loop-guard caps still apply.
- **Blank chats no longer pile up as "New Chat" rows.** A new chat is a
  window-local draft until its first message is sent, so pressing **New chat**
  repeatedly, opening another window, or deleting the open chat no longer adds
  empty `New Chat` entries to the chat menu or session index. Legacy empty
  placeholders already on disk are hidden and pruned on load.
- **Settings opens from every entry point again.** **Manage workspaces…**,
  **Skills…** (⇧⌘K), and the Settings tools buttons now use SwiftUI's
  `openSettings` action instead of legacy selectors that silently did nothing
  on current macOS. Cancel/Done discard unsaved drafts, the toolbar title
  tracks New Chat/session/workspace changes immediately, and File > New Chat
  reliably targets the window the command came from.
- **UI harness matches the real shell.** The automation, usage-journey, and
  exhaustive suites now drive the Settings scene and single-instance tool
  windows instead of the removed app-bar sheet flow, and the UI automation
  suite always launches an isolated workspace instance without touching the
  live app.

## v0.72.10.59 — 2026-12-28

### Changed
- **The app follows the system appearance.** Forced dark was removed from the
  chrome; light, dark, Increase Contrast, and Reduce Transparency all render
  correctly (R7.1).
- **System chrome throughout.** NavigationSplitView shell, system toolbar,
  inspector, composer, and a 1 pt split divider (R1); Settings is a real
  Settings scene at ⌘, with six panes and last-pane restore (R4).
- **Single-instance tool windows.** Model Server, Data Mining, Dispatcher,
  Skills, Markdown, Mobile, and Remote Files are durable windows with standard
  chrome and declared minimum sizes; each names its workspace (R1.1–R1.3).
- **Transcript selection, copy, and find.** ⌘C copies a drag-selected range,
  ⌘F opens an in-transcript find bar, and VoiceOver reads each transcript
  entry separately with role and status (R11.1–R11.3).
- **Approval needs an explicit action.** The router approval sheet has no
  Return-key approve; it is a click or ⌘↩ (R6.1), and sheets never stack more
  than one deep (R6.3).
- **About and Help.** The About panel shows name, version, copyright, and
  links; the Help menu item opens the documentation (R12.2).
- **Semantic colour tokens.** Chrome surfaces read the AppTheme token sheet;
  the only remaining hex are the allowlisted transcript theme (R8.1).

### Added
- **UI compliance selftest.** `--ui-compliance-test` records 24 pass /
  6 pending / 0 fail against the R1–R12 matrix; evidence is written to
  `docs/ui-compliance-evidence.md`.
- **New test flags.** `--modal-test` (sheet guard), `--transcript-test`
  (selection/copy/find/VoiceOver), and `--menu-test` (U2 catalog) run in CI.
- **Accessibility audit.** `scripts/ui_automation_tests.py` audits the main
  shell for unlabeled interactive controls and focusable-control coverage.

## v0.72.10.58 — 2026-12-27
### Fixed
- **Entering one provider's API key no longer overwrites another provider's
  key.** The key field in **Settings → Models** used to write every pasted key
  into Gemini's `api_key` slot, so pasting a DeepInfra key replaced the Gemini
  key. The field now has a provider picker (Google Gemini, each open-network
  provider including DeepInfra, and each llama-swap server) and saves only the
  chosen provider's own slot (`api_key`, `open_net_keys.<id>`, or
  `llamaswap_keys.<id>`). The status line names the chosen provider, and the
  Clear button clears only that provider's key. `router.py key set`, `clear`,
  and `status` accept `--provider <id>` (default `gemini`); keys still travel
  on stdin, never argv, and unknown or env-only providers are rejected.
  `--discovery-test` covers the provider picker order and the `--provider`
  argument, and the dispatcher suite covers the separate slots and the
  Gemini-key regression.

## v0.72.10.57 — 2026-12-27
### Added
- **Rename a chat.** The chat menu now offers **Rename this chat…** for the
  open chat, and every chat row in the menu has **Open / Rename… / Delete…**,
  so any chat can be renamed without opening it first (including chats in
  other workspaces on the same machine). The typed name is trimmed and capped
  at the existing 20-character title budget, rejected when empty, written to
  both the transcript and the index, and marked as a generated title so the
  background AI naming scan can never overwrite it. `SessionFiles.rename`
  updates both files and leaves other chats untouched; `--ui-test` and
  `--session-delete-test` cover the title rules and the file contract.
- **Remaining-token traffic light in the model picker.** The model picker now
  shows a small red/yellow/green dot — never a number — when the dispatcher
  knows the model's remaining daily input-token quota: green from half the
  budget left, yellow from a fifth, red below that or when the request quota
  is spent. The dot appears on each model row, the provider submenu label and
  the selected-model capsule; providers without a reported token quota (local,
  LAN, Copilot, open-network, LM Studio Cloud, Gemma) show no dot. The Models
  window (⇧⌘L) uses the same style of dot next to a model when its context
  window is known, reflecting how much of the current chat's context remains.
  `TokenQuota.swift` holds the pure thresholds, parser and family mapping;
  `--ui-test` covers them.

## v0.72.10.56 — 2026-12-27
### Fixed
- **Longer default command timeout for the agent's shell tool.** `run_shell`
  now defaults to 300 s (five minutes; previously 120 s), so builds and full
  test suites finish without an explicit timeout. The `timeout_seconds`
  parameter still accepts 1–600 s, `COWCAT_AI_SHELL_TIMEOUT` still overrides
  the default, and the tool description the model sees advertises the new
  default. `--shelltimeout` now asserts that the default is strictly longer
  than 120 s, no more than the 600 s cap, and matches the schema text.

## v0.72.10.55 — 2026-12-27
### Fixed
- **Failed turns no longer answer out of sequence.** A turn that failed (error
  notice), was stopped before any reply, or was cut off mid tool loop left its
  user message in the transcript with no final answer. Model history filtered
  out the error notice but kept the dangling query (and any partial tool
  rounds), so the next request sent consecutive unanswered user turns and the
  model answered the old query during a later interaction — seen live when a
  failed “Reply with BANANA.” test came back at the top of the next reply.
  `ChatModel.modelHistory(from:turnStartIndex:)` now sends only completed turns
  (a real user query followed by a final, non-error, tool-call-free assistant
  reply) plus the current turn and its tool rounds; incomplete turns stay
  visible in the transcript for the user. Dispatcher user notices are still
  delivered in order, and a notice wake never resurrects a failed query.
  Regenerate still re-sends the last query. New `--ui-test` checks cover the
  live scenario, stopped turns, current-turn tool rounds and notice ordering.

## v0.72.10.54 — 2026-12-27
### Fixed
- **Interactive Gemini chats no longer fail on the free-tier rate window.**
  A multi-round agent turn on Gemini Flash-Lite can issue more than the free
  tier's 15 requests/minute (a Google-side cap; raising the local limit would
  only trade router exit 2 for provider 429s). The app's interactive Gemini
  `stream` and `call` requests now pass the router's `--wait`: when the rolling
  minute window (RPM or input-TPM) is full, admission sleeps for the next slot
  and retries instead of failing the turn. Daily exhaustion still fails fast,
  and a single request whose input alone exceeds the per-minute token budget
  now fails immediately instead of waiting out five windows.
- **Live wait status in chat.** While `stream --wait` sleeps, the router emits
  an out-of-band `data: {"cowcatStatus": "..."}` frame; the app shows it in the
  status line (e.g. `Rate limit hit; retry shortly - waiting 12s for the Gemini
  quota window`) and restores the previous status when the reply starts.
  Older SSE consumers ignore the frame because it carries no candidates.
- **`stream` retries transient provider failures.** `stream` accepts
  `--retries` (default 2) and `--max-backoff` (default 30s) and retries a
  transient provider 429/5xx raised on open, only when no JSON data frame was
  relayed yet so output is never duplicated; a daily-quota 429 is never retried
  and its reservation is reclaimed. Retry hints are read from `Retry-After` or
  a body `retryDelay` / `retry in Ns` value. Interactive `call` now passes
  `--wait --retries 2` as well.
- **Paid-tier limits ready for billing.** The registry now carries
  `paid_rpm`/`paid_rpd` for the flash families (flash 1,000 RPM / 10,000 RPD;
  flash-lite 4,000 RPM / 150,000 RPD, Tier 1 readings). They apply only when
  `billing_active` is set to true after verifying the paid tier in AI Studio;
  free-tier values are unchanged.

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
