# Developing cowcat.ai

Contributor documentation. User-facing docs live in [GUIDE.md](../GUIDE.md)
and [README.md](../README.md); release steps in
[RELEASING.md](RELEASING.md); the agent delegation protocol in
[DELEGATION-PROTOCOL.md](DELEGATION-PROTOCOL.md); dispatcher internals in
[Dispatcher/docs/API.md](../Dispatcher/docs/API.md).

## Requirements

- A Mac on macOS 14+ (Apple silicon, or an Intel Mac with the x86_64 build).
  The transcript renderer is Metal; it compiles its shader source at runtime,
  so it works on Intel GPUs too.
- Xcode 15+ with the Swift 5.10 toolchain. SwiftUI macros need the full Xcode
  installation — CommandLineTools alone fails with "SwiftUIMacros plugin not
  found".
- [LM Studio](https://lmstudio.ai) for manual testing. The model-server panel
  drives the installed `lms` CLI.
- Python 3.9+ only when running the dispatcher from a checkout. Shipped builds
  bundle CPython 3.12 (`scripts/fetch_python.sh` caches it per architecture
  under `.build/python-runtime-<arch>`); dispatcher code is standard library
  only.

## Layout

| Path | Purpose |
| --- | --- |
| `Sources/CowcatAI/` | SwiftUI app and Metal transcript renderer (one app target, no SwiftPM dependencies) |
| `Dispatcher/` | Python model router: capability/policy routing, quota, cost ledger, durable queue, dispatch broker, narrow Gemini proxy (API reference in `Dispatcher/docs/`) |
| `Mobile/` | SSH/screen mobile chat client (`wsk.py`, tested by `Mobile/tests/`; version in `Mobile/VERSION`) |
| `scripts/` | Build, packaging, QA gates, and the release consistency gate |
| `docs/` | ROADMAP, DEVELOPING, RELEASING, SENSITIVE, MEMORY, GOOGLE-DRIVE, DELEGATION-PROTOCOL, WHAT-IS-THE-DISPATCHER, THIRD-PARTY, screenshots, license texts |
| `.github/workflows/ci.yml` | CI: identity + privacy checks, release gate, dispatcher and mobile tests, debug build, self-tests, release build and Intel cross-compile |

Key runtime pieces:

- **Transcript** — custom Metal renderer (`Renderer.swift`, `Panes.swift`):
  CoreText layout, ANSI SGR emulation (16/256/24-bit), viewport-windowed
  rasterisation on a background queue. Not a terminal emulator; escapes other
  than colour are stripped.
- **Chat and streaming** — `LLMClient.swift` (OpenAI-compatible streaming for
  LM Studio local/LM Link/remote endpoints and open-network providers; Gemini
  through the dispatcher; GitHub Copilot via `CopilotAuth.swift` /
  `CopilotAuto.swift` and the OpenAI-compatible and Responses API client,
  including the server-side Auto router). Shared provider wire contracts live
  in `ProviderContracts.swift` / `Dispatcher/provider_contracts.json`.
- **Data Mining** — `ResearchStore.swift`, `ResearchModels.swift`,
  `ResearchServices.swift`, and `ResearchView.swift` (plan review, workers,
  citation audit, resumable checkpoints).
- **Mobile chat** — `MobileSession.swift` / `MobileView.swift` drive the
  detached `screen` session, and `Mobile/wsk.py` is the phone-side client.
- **Dispatcher bridge** — `DispatcherClient.swift` shells out to `router.py`
  with JSON contracts. Auto-approved `dispatcher_*` tools let a model delegate
  work and keep going (`DispatcherTools.swift`).
- **Model control plane** — `LMSServer.swift` wraps `lms` (server start/stop,
  load/unload with context/GPU/TTL options, LM Link device status).
- **Memory** — `MasterMemory.swift` (store, ballots, PII guard, index lock,
  `memory_*` tools) and `MemoryAccess.swift` (layout under
  `~/Documents/Master-Memory`, workspace stores, per-workspace grants,
  migration). See [MEMORY.md](MEMORY.md).
- **Google Drive connector** — `GoogleDriveAuth.swift` (OAuth 2.0 desktop flow,
  PKCE, `127.0.0.1` loopback listener, Keychain token store),
  `GoogleDriveClient.swift` (Drive API v3 REST, multipart/resumable uploads,
  exports, retries), `GoogleDriveTools.swift` (`google_drive`,
  `google_drive_permissions`, `google_drive_activity`), and
  `ConnectorsSettingsView.swift` (Settings → Connectors). Drive results are
  tagged sensitive and gated by `SensitiveContentGate`. See
  [GOOGLE-DRIVE.md](GOOGLE-DRIVE.md).

## Build and run

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release
./scripts/make_app.sh     # release + icon + stable signing (ad-hoc fallback)
open cowcat.ai.app
```

Intel (x86_64) build from `main` — cross-compiles on Apple silicon
and embeds the matching x86_64 CPython; artifacts are named with the arch so
both builds can ship from the same `VERSION`:

```sh
COWCAT_ARCH=x86_64 COWCAT_APP=cowcat.ai-x86_64.app ./scripts/make_app.sh
COWCAT_APP=cowcat.ai-x86_64.app ./scripts/make_dmg.sh
COWCAT_APP=cowcat.ai-x86_64.app ./scripts/make_dist.sh
```

Generating the app icon and the in-app LM Studio import test both execute the
built binary; on a host without Rosetta for the other arch they are skipped
(icon falls back to the existing bundle's `AppIcon.icns`, the make_dist test is
skipped with a warning). Run the selftests on real Intel hardware before
shipping an Intel build.

Packaging helpers: `make_dmg.sh` (drag-to-Applications DMG), `make_dist.sh`
(pkg + sha256 + manifest for distribution), `bump_version.sh`,
`fetch_python.sh` (bundled runtime), `build_metallib.sh`,
`verify_intel_build.sh` (CI cross-compile check).

Supervision helper: `watchdog.py` watches a running app on LAN models (app and
peers-watcher liveness, AppleEvent responsiveness, LAN endpoint probes, plus
queue-runner and pending-depth reporting). Its status file carries its own
state and heartbeat; `watchdog.py --status` exits 2 when the heartbeat is stale
(killed without cleanup). `install_watchdog.sh` optionally installs it as a
KeepAlive LaunchAgent — that keeps cowcat.ai running and relaunches it after a
quit, so it is opt-in; `install_watchdog.sh --uninstall` removes it.
`scripts/sync_dispatcher_skill.sh` installs the canonical `Dispatcher/` snapshot
(router, registry, SKILL, docs, VERSION) as the global LmStudio skill
`~/.lmstudio/skills/dispatcher` and writes a `bundle.json` of content hashes.
`make_dist.sh` refreshes it on release and `release_check.sh` runs
`sync_dispatcher_skill.sh --check` to fail a release whose installed skill is out
of sync; `COWCAT_AI_SKILL_DIR` overrides the destination for tests.

The dispatcher is copied into `cowcat.ai.app/Contents/Resources/Dispatcher/` at
build time; a shipped app never depends on a skill folder or a source checkout.

## Tests

Dispatcher (standard library, no dependencies):

```sh
python3 Dispatcher/tests/run_tests.py        # parallel (default: min(8, cpu_count))
python3 Dispatcher/tests/run_tests.py --jobs 1   # or: python3 -m unittest discover -s Dispatcher/tests
```

Each worker runs independent tests over private temp homes; `-v` passes
unittest verbosity through and `--pattern 'test_router_*.py'` narrows the run.

App self-tests run headlessly, print JSON, and exit non-zero on failure. Run
the complete CI-registered set with:

```sh
swift build
python3 scripts/headless_selftests.py
```

The runner discovers the flags from `.github/workflows/ci.yml`, so the local
gate cannot drift behind CI. Each test gets its own temporary
`COWCAT_AI_WORKSPACE`, `COWCAT_AI_MEMORY_ROOT`, `COWCAT_AI_STORAGE_ROOT`,
`COWCAT_AI_DEVICE_POLICY`, and dispatcher home/workspace. Inherited provider
credentials are removed; Copilot, LAN scanning/peers, and automatic local-model
wake are disabled. Every flag runs
even after a failure; a timeout or nonzero exit fails the gate, including the
informational-only compliance step in CI. Results go to
`dist/headless-selftests.json` and `dist/headless-selftests/`.

To debug one flag directly, use the same temporary environment variables plus
`COWCAT_AI_DISABLE_COPILOT=1`, then run for example:

```sh
.build/debug/CowcatAI --selftest
.build/debug/CowcatAI --session-draft-test
```

Live/networked checks are allowlisted in `scripts/release_check.sh` and run
locally only: `--server-launcher-test` (stops and starts a real LM Studio
server), `--agent-ping`, `--chat-ping`, `--dispatcher-ping`,
`--remote-browser-test`, `--research-web-test`, `--ssh-test`, `--ws-state`.

Release gate — run before tagging, and by CI on every push:

```sh
./scripts/release_check.sh
```

It fails a release when `VERSION` has no `## v<version>` changelog entry, when
README/GUIDE/ROADMAP/DEVELOPING drift from the current `VERSION`, when
`Dispatcher/provider_contracts.json` is missing required contract keys, when
`DispatcherCoreInfo.version` disagrees with `Dispatcher/VERSION`, when
`MobileCoreInfo.version`, `Mobile/VERSION` and the client's own `VERSION`
disagree, when a registered self-test is not wired into CI, or when CI runs a
flag the app no longer registers.

The provider wire contracts in `Dispatcher/provider_contracts.json` are shared
by the Python dispatcher and the Swift app (`ProviderContracts.swift`); both
test suites assert the loaded JSON matches their embedded fallback. The
pre-release gate also runs a release Swift build.

Heavier local QA gates are also available: `./scripts/pre_release_test.sh` runs
the static/release checks, privacy sweep, dispatcher and mobile tests, a clean
Swift build, and every headless selftest, writing a report under `dist/`;
`./scripts/qa_lock.sh` repeats the full verification battery (including the
AX-driven UI suite and end-to-end journey) until consecutive clean loops pass.
Both need a built app and local models and are not part of CI.

## Change policy

**Pre-release development (2026-12-30).** The app is at 0.72.10.62 and the
dispatcher at 0.14.39. The 2026-12-20 feature freeze is no longer in force:
maintainer-directed features, settings, UI, and dispatcher capabilities ship as
patch-level bumps (0.72.10.xx; dispatcher 0.14.xx) and run the normal tests.
Anything not directly directed by the maintainer still needs their explicit
approval first.

**Local installs.** Rebuilding the repo-root `cowcat.ai.app` and replacing
`/Applications/cowcat.ai.app` is allowed when the maintainer asks for a local
update; quit the running app first, then relaunch after installing. Commits,
tests, release packaging, and GitHub pushes are unaffected.

## Versioning

`VERSION` (app), `Dispatcher/VERSION` and `Mobile/VERSION` move independently;
the dispatcher version is shown under **Settings → General → Version**, and
the self-test plus release gate enforce that each Swift constant matches its
version file.

## Environment overrides

| Variable | Purpose |
| --- | --- |
| `COWCAT_AI_WORKSPACE` | Default workspace folder |
| `COWCAT_AI_BASE_URL` | LM Studio server URL |
| `COWCAT_AI_MEMORY_ROOT` | Override the `~/Documents/Master-Memory` root (tests) |
| `COWCAT_AI_STORAGE_ROOT` | Override Application Support storage, including the skill library (tests/documentation captures) |
| `COWCAT_AI_DISABLE_COPILOT` | `1` prevents Copilot token/login discovery (tests/documentation captures) |
| `COWCAT_AI_SHELL_TIMEOUT` | `run_shell` default wall clock (default 300 s, max 600 s per call) |
| `COWCAT_AI_SENSITIVE` | Force Sensitive mode for a dispatcher subprocess (`1` = on-device/LAN only) |
| `COWCAT_AI_LAN_TIMEOUT` | Default per-job timeout for local/LAN dispatcher jobs (seconds) |
| `COWCAT_AI_AUTO_REVIEW` | `0` disables silent post-job quality reviews (same as Settings toggle) |
| `COWCAT_AI_LAN_PEERS` | `0` disables LAN dispatcher node sharing |
| `COWCAT_AI_DISABLE_LAN_SCAN` | Skip LAN model-endpoint discovery |
| `LMS_BIN` | Override the `lms` CLI path used for local model control |
| `COWCAT_AI_ENABLE_MANAGED_RESEARCH` | Opt in to managed Gemini/OpenAI research adapters |
| `COWCAT_AI_OPENAI_RESEARCH_MODEL` | Managed research model override |
| `COWCAT_AI_DEVICE_POLICY` | Dispatcher device policy path |
| `COWCAT_AI_WAKE_LOCAL_MODELS` | Start the LM Studio server and query local/LM Link models before dispatch (default on; `0` disables) |
| `MODEL_ROUTER_SCRIPT` / `_PYTHON` / `_HOME` / `_WORKSPACE` | Dispatcher resolution and state |

The legacy `PRE_RENAME_*` env names have been removed; `COWCAT_AI_*` is
authoritative. A few older aliases are still read for compatibility where noted
in code, but new code and docs use `COWCAT_AI_*` only. Persisted contracts that
still carry historical names are migrated once via `DefaultsMigration`.

## On-disk layout

- **Non-secure data** (default + added workspaces, sessions, research, the
  skill import target) lives under `~/Documents/cowcat.ai` (see
  `CowcatAIPaths.dataRoot`). The default workspace is
  `~/Documents/cowcat.ai/Workspace`.
- **Memory** lives in its own root, `~/Documents/Master-Memory`
  (`CowcatAIPaths.masterMemoryRoot`): master notes and `MEMORY.md` directly at
  the root, and each workspace's private store under
  `workspaces/<name>-<hash>/`. Never inside a workspace or a repo. No
  unencrypted PII is ever stored. See [MEMORY.md](MEMORY.md) for the full
  contract and migration.
- **Secure items** (credentials and state) live under the user's home in
  `~/.cowcat.ai` (`CowcatAIPaths.secureRoot`): the dispatcher home is
  `~/.cowcat.ai/dispatcher/` with `config.json` (0600, holds provider keys) and
  `state/` (queue, ledger); the device policy is `~/.cowcat.ai/device-policy.json`.
  `MODEL_ROUTER_HOME` overrides the dispatcher home. Google Drive OAuth tokens
  live in the login Keychain; the OAuth client ID/secret and connection flag
  live in UserDefaults (`GoogleDriveOAuthClientID`, `GoogleDriveOAuthClientSecret`,
  `GoogleDriveConnected`, `GoogleDriveConnectedEmail`).
- Logs: `~/Library/Logs/cowcat.ai`.
- Never commit `Dispatcher/config.json`, `Dispatcher/state/`, or `*.pyc`.

## Skill import on first launch

`SkillStorage.bootstrapIfNeeded()` runs at startup (and from
`DefaultsMigration.migrateSkillsOnce()`), copying skills once from the legacy
locations - `~/.lmstudio/skills`, `~/.lmstudio/apps/lmstudio/.internal/skills`,
`~/Documents/cowcat.ai/Skills`, and a workspace's `skills/` - into the app
storage directory (`~/Library/Application Support/cowcat.ai/skills`) with the
newer-or-absent rule. It then writes `.skill-import.json`, and after that marker
nothing outside the storage directory is read. `--import-skills` performs the
same import on demand, and `--skills-storage-test` asserts the contract.

## Security notes for contributors

- Never commit API keys or personal paths. The dispatcher owns every provider
  key and writes it from stdin (`router.py key set --provider <id>`, one slot
  per provider: `api_key`, `open_net_keys.<id>`, `llamaswap_keys.<id>`); the
  app never reads the secret.
- Files the app writes under the support folder must be created 0600 inside
  0700 directories.
- Peer/LAN features are LAN-only by design; do not add internet-facing
  listeners.
- Never let Python write `__pycache__` inside the app bundle: it invalidates
  the code signature. The Swift bridge passes `-B` and sets
  `PYTHONDONTWRITEBYTECODE=1`; the router propagates it to child processes.
- Release builds use `-O` (bounds checks stay on); do not switch to
  `-Ounchecked`.
