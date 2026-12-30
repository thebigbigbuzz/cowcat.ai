# cowcat.ai Dispatcher Core

Shared model-dispatch layer used by the cowcat.ai app.

## Contents

- `router.py` / `SKILL.md` / `registry.json` / `provider_contracts.json` — the
  `dispatcher` skill: quota reservations, paid gate, dispatch, cost ledger,
  task leases, durable queue, LAN peer sharing and the narrow Gemini HTTP
  proxy.
- `Sources/CowcatAI/DispatcherClient.swift` — the Swift process bridge used by
  cowcat.ai for `list`, `call`, `stream`, `openai-call`, `http`, `dispatch`,
  `interact`, `queue`, `announce`, `decision`, `status`, `bounds`, `cost`,
  `peers`, key management, blacklist and usage logging.
- **LAN dispatcher node sharing (`peers`)** — nodes on the same LAN share
  sanitized model inventory, statistics and quality reviews in the background.
  SSH remote-exec only (stdin JSON / stdout JSON): no dispatcher port is bound
  to any interface, targets must resolve to a loopback/private/LAN address and
  the connection is pinned to that IP with relaying disabled. Shared snapshots
  exclude prompts, task text, workspace labels, API keys and file paths.
- Model-facing `capabilities` manifest (`--json` or `--prompt`) describing
  policies, requirements, gateway paths, limits, queue state, and every model's
  context/modality/tool/privacy/speed/cost capabilities.
- Capability/policy routing: task profiling, vision/tools/context filters,
  `balanced/fastest/cheapest/best_quality/private/high_stakes` policies,
  Bayesian quality/success priors, circuit breakers, and diverse fallbacks.
  Hourly usage is informational and uncapped; daily request, rolling-minute,
  token, spend, and duplicate-loop bounds remain.
- Async interaction broker: `interact` dispatches and enqueues external-model
  work, returning immediately; `queue updates/watch/inbox` provide progress and
  completion notifications.
- OpenAI-compatible provider adapter (`openai-call`) covering LM Studio
  cloud/local, llama-swap, GitHub Copilot (first-class `copilot:<model>`, chat
  and Responses-only models) and open-network endpoints including DeepInfra.
- Shared provider wire contracts (`provider_contracts.json`), measured
  capability observations with expiry, and no-redirect keyed HTTP.
- `llamaswap` provider family: one or more llama-swap servers as routing models
  with catalog metadata and hot/cold load control (`llamaswap sync/status/load`;
  family visible only when a server is configured with a key).
- Durable request queue under `state/queue/` with multi-worker execution,
  retries/backoff, model fallback rotation, attempts, heartbeats, cancellation,
  status/results, retry and purge.
- `tests/` — stdlib regression tests for router hardening, queue concurrency,
  read isolation, output draining, provider contracts, and the review fixes
  (`test_router_*.py`, split by domain with shared fixtures in
  `_router_support.py`; `test_review_fixes.py`, and related suites).
- `docs/` — the CLI/API reference (`API.md`) and the model-intelligence design
  note.

## API reference

See [docs/API.md](docs/API.md) for the full CLI, JSON, queue, capability, and Swift API.

## Where this lives

The dispatcher is part of the cowcat.ai repository. There is no separate
checkout and no SwiftPM package: `Sources/CowcatAI/DispatcherClient.swift`
is the Swift bridge, and `scripts/make_app.sh` copies this directory into
`cowcat.ai.app/Contents/Resources/Dispatcher/`, so a shipped app is
self-contained and does not depend on a skill folder being installed.

Script resolution order: `MODEL_ROUTER_SCRIPT`, the app bundle's
`Resources/Dispatcher/router.py`, `./Dispatcher/router.py` (running from a
checkout), then any legacy `~/.lmstudio/skills/model-router/` copy.

Runtime state and the API key live *outside* the bundle. The canonical home is
`~/.cowcat.ai/dispatcher/` (`config.json`, `state/`); from a checkout it is
this directory unless `MODEL_ROUTER_HOME` overrides it. Existing state and keys
are adopted from a legacy skill copy or the old standalone checkout on first
run. A pre-rename legacy dispatcher folder is merged once — missing files only,
the canonical ledger always wins — and then archived. The key lives in
`config.json` mode 0600 and is written from stdin by `router.py key set`, so it
never appears in argv.

## Queue

```bash
python3 router.py queue submit --model models/gemini-flash-lite-latest \
  --prompt "review this" --no-start
python3 router.py queue run --workers 4 --idle-timeout 120
python3 router.py queue status --json
python3 router.py queue get --id <job> --json
```

Jobs are durable files, support priorities, idempotency keys, retries and
cancellation. The runner is single-owner with a thread pool; restarting it
requeues interrupted jobs (or fails them after `max_attempts`).

- **Workspace ownership.** Jobs belong to the workspace that submitted them.
  `queue list/get/wait/updates/watch` are scoped to that workspace unless an
  operator passes `--force` or sets `COWCAT_AI_OPERATOR=1`; status returns
  metadata-only rows, and list shows active jobs before newer terminal records.
- **Bounded worker output.** Child stdout/stderr are drained on reader threads
  into a 16M-character buffer per stream; excess output is discarded with a
  visible truncation marker instead of blocking the pipe or filling disk.
- **Thinking and timeout defaults.** Code dispatches default to thinking off
  unless `--thinking-budget`/`--no-thinking` says otherwise. Local/LAN jobs use
  a long default timeout (`COWCAT_AI_LAN_TIMEOUT`, one hour by default) that an
  explicit `--timeout` overrides.
- **Optional auto-review.** After a successful job a second model can grade the
  answer as routing feedback; disable with `COWCAT_AI_AUTO_REVIEW=0`, **Settings
  → Dispatcher → Review finished queue jobs**, or `config.json` →
  `auto_review: false`. Each job snapshots the setting at submission.
- **Queue hygiene.** Heartbeats write every 10 s, queue directories/bodies are
  owner-only (`0700`/`0600`), inline prompts travel through owner-only prompt
  files, and queue directory permissions are repaired once per process.

## cowcat.ai control mode

The Dispatcher dashboard’s **Protocol** picker selects **Single model** or
**Dispatcher**. When Dispatcher is selected, chat and Data Mining let the
dispatcher choose models; the dashboard also shows queue counts/jobs with
cancel and retry controls.

## Verify

```bash
swift build
cd Dispatcher && python3 -m unittest discover -s tests
```

cowcat.ai builds with the full Xcode toolchain:

```bash
cd ..   # repository root
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
.build/debug/CowcatAI --selftest
.build/debug/CowcatAI --router-models
```
