# Developing cowcat.ai

Contributor documentation. User-facing docs live in [GUIDE.md](../GUIDE.md)
and [README.md](../README.md); release steps in
[RELEASING.md](RELEASING.md); the agent delegation protocol in
[DELEGATION-PROTOCOL.md](DELEGATION-PROTOCOL.md); dispatcher internals in
[Dispatcher/docs/API.md](../Dispatcher/docs/API.md).

## Requirements

- A Mac on macOS 14+ (Apple silicon, or an Intel Mac for the `intel` branch
  build). The transcript renderer is Metal; it compiles its shader source at
  runtime, so it works on Intel GPUs too.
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
| `Dispatcher/` | Python model router: capability/policy routing, quota, cost ledger, durable queue, dispatch broker, narrow Gemini proxy |
| `scripts/` | Build, packaging, and the release consistency gate |
| `docs/` | ROADMAP, DEVELOPING, RELEASING, DELEGATION-PROTOCOL, THIRD-PARTY, screenshots, license texts |
| `.github/workflows/ci.yml` | CI: release gate, dispatcher tests, debug build, self-tests, release build |

Key runtime pieces:

- **Transcript** — custom Metal renderer (`Renderer.swift`, `Panes.swift`):
  CoreText layout, ANSI SGR emulation (16/256/24-bit), viewport-windowed
  rasterisation on a background queue. Not a terminal emulator; escapes other
  than colour are stripped.
- **Chat and streaming** — `LLMClient.swift` (OpenAI-compatible streaming for
  LM Studio local/LM Link/remote endpoints; Gemini through the dispatcher).
- **Dispatcher bridge** — `DispatcherClient.swift` shells out to `router.py`
  with JSON contracts. Auto-approved `dispatcher_*` tools let a model delegate
  work and keep going (`DispatcherTools.swift`).
- **Model control plane** — `LMSServer.swift` wraps `lms` (server start/stop,
  load/unload with context/GPU/TTL options, LM Link device status).

## Build and run

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release
./scripts/make_app.sh     # assembles cowcat.ai.app (release + icon + ad-hoc signature)
open cowcat.ai.app
```

Intel (x86_64) build from the `intel` branch — cross-compiles on Apple silicon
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
python3 -m unittest discover -s Dispatcher/tests
```

App self-tests run headlessly, print JSON, and exit non-zero on failure. CI
runs the full registered set:

```sh
.build/debug/CowcatAI --selftest            --skills-test
.build/debug/CowcatAI --model-server-test   --ui-test
.build/debug/CowcatAI --research-test       --shelltimeout
.build/debug/CowcatAI --ws-switch-test      --model-selection-test
.build/debug/CowcatAI --dispatch-catalog-test
.build/debug/CowcatAI --device-policy-test  --import-lmstudio-test
.build/debug/CowcatAI --always-allow-test   --dispatcher-log-test
.build/debug/CowcatAI --discovery-test      --stream-tail-test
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
`DispatcherCoreInfo.version` disagrees with `Dispatcher/VERSION`, when
`MobileCoreInfo.version`, `Mobile/VERSION` and the client's own `VERSION`
disagree, when a registered self-test is not wired into CI, or when CI runs a
flag the app no longer registers.

## Change policy

**Feature freeze (2026-12-20).** The product is frozen at app 0.72.9.36 /
dispatcher 0.14.8. Changes are limited to blocking-bug fixes:

- a crash or hang in a core flow,
- data loss or corruption,
- a security or privacy escape,
- spend or quota charged wrongly,
- the app or queue being unusable.

No new features, settings, UI, dispatcher capabilities, speculative refactors,
or "while we are here" edits. Maintenance that keeps the project shippable
(dependency and security updates, CI/release plumbing, corrections to materially
wrong documentation) is allowed when it fixes something broken. Anything that
does not clearly meet this bar needs the maintainer's explicit approval first.

Blocking fixes keep patch-level bumps (0.72.9.xx; dispatcher 0.14.x) and run the
normal tests.

**Deploys are mini-only (since 2026-12-20).** Local app updates are on hold: do
not rebuild or replace the repo-root `cowcat.ai.app` in place. Build in a
temporary copy or worktree, rsync that bundle to
`mini:/Applications/cowcat.ai.app`, and relaunch it there. Commits, tests,
release packaging, and GitHub pushes are unaffected.

## Versioning

`VERSION` (app), `Dispatcher/VERSION` and `Mobile/VERSION` move independently;
the dispatcher version is shown in the app's status strip, and the self-test
plus release gate enforce that each Swift constant matches its version file.

## Environment overrides

| Variable | Purpose |
| --- | --- |
| `COWCAT_AI_WORKSPACE` | Default workspace folder |
| `COWCAT_AI_BASE_URL` | LM Studio server URL |
| `COWCAT_AI_SHELL_TIMEOUT` | `run_shell` wall clock (default 30 s) |
| `COWCAT_AI_DISABLE_LAN_SCAN` | Skip LAN model-endpoint discovery |
| `COWCAT_AI_ENABLE_MANAGED_RESEARCH` | Opt in to managed Gemini/OpenAI research adapters |
| `COWCAT_AI_OPENAI_RESEARCH_MODEL` | Managed research model override |
| `COWCAT_AI_DEVICE_POLICY` | Dispatcher device policy path |
| `COWCAT_AI_WAKE_LOCAL_MODELS` | Start the LM Studio server and query local/LM Link models before dispatch (default on; `0` disables) |
| `MODEL_ROUTER_SCRIPT` / `_PYTHON` / `_HOME` / `_WORKSPACE` | Dispatcher resolution and state |

The legacy `PRE_RENAME_*` / `PRE_RENAME_*` and `PRE_RENAME_*` env names
have been removed; `COWCAT_AI_*` is authoritative. Persisted contracts that still
carry historical names are migrated once via `DefaultsMigration`.

## On-disk layout

- **Non-secure data** (default + added workspaces, sessions, markdown memory,
  research, the skill import target) lives under `~/Documents/cowcat.ai` (see
  `CowcatAIPaths.dataRoot`). The default workspace is
  `~/Documents/cowcat.ai/Workspace`.
- **Secure items** (credentials and state) live under the user's home in
  `~/.cowcat.ai` (`CowcatAIPaths.secureRoot`): the dispatcher home is
  `~/.cowcat.ai/dispatcher/` with `config.json` (0600, holds the Gemini key) and
  `state/` (queue, ledger); the device policy is `~/.cowcat.ai/device-policy.json`.
  `MODEL_ROUTER_HOME` overrides the dispatcher home.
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

- Never commit API keys or personal paths. The dispatcher owns the Gemini key
  and writes it from stdin (`router.py key set`); the app never reads the
  secret.
- Files the app writes under the support folder must be created 0600 inside
  0700 directories.
- Peer/LAN features are LAN-only by design; do not add internet-facing
  listeners.
- Never let Python write `__pycache__` inside the app bundle: it invalidates
  the code signature. The Swift bridge passes `-B` and sets
  `PYTHONDONTWRITEBYTECODE=1`; the router propagates it to child processes.
- Release builds use `-O` (bounds checks stay on); do not switch to
  `-Ounchecked`.
