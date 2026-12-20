# cowcat.ai Dispatcher Core

Shared model-dispatch layer used by the cowcat.ai app.

## Contents

- `router.py` / `SKILL.md` / `registry.json` — the `model-router` skill: quota
  reservations, paid gate, dispatch, cost ledger, task leases and the narrow
  Gemini HTTP proxy.
- `Sources/CowcatAI/DispatcherClient.swift` — the Swift process bridge used by
  cowcat.ai for `call`, `stream`, `http`, `list`, `dispatch`, `announce`,
  `decision`, `status`, `cost`, blacklist and usage logging.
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
- Async interaction broker: `interact` dispatches and enqueues external-model
  work, returning immediately; `queue updates/watch/inbox` provide progress and
  completion notifications.
- OpenAI-compatible LM Studio cloud/local adapter (`openai-call`).
- `llamaswap` provider family: one or more llama-swap servers as routing models
  with catalog metadata and hot/cold load control (`llamaswap sync/status/load`;
  family visible only when a server is configured with a key).
- Durable request queue under `state/queue/` with multi-worker execution,
  retries/backoff, model fallback rotation, attempts, heartbeats, cancellation,
  status/results, retry and purge.
- `tests/test_router.py` — stdlib regression tests for router hardening and
  queue concurrency.
- `review/` — the multi-model review, QA evidence and remediation report.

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

Runtime state and the API key live *outside* the bundle. Inside an app bundle the
home is `~/Library/Application Support/cowcat.ai/dispatcher/` (`config.json`,
`state/`); from a checkout it is this directory. `MODEL_ROUTER_HOME` overrides
both. Existing state and keys are adopted from a legacy skill copy or the old
standalone checkout on first run. The pre-rename `pre-rename/dispatcher` folder
is merged once — missing files only, the canonical ledger always wins — and then
archived. The key lives in `config.json` mode 0600 and is written from stdin by
`router.py key set`, so it never appears in argv.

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

## cowcat.ai control mode

The Router Dashboard exposes **Dispatcher controls routing**. When enabled,
chat and Deep Research let the dispatcher choose models; the dashboard also
shows queue counts/jobs with cancel and retry controls.

## Verify

```bash
swift build
cd tests && python3 -m unittest -v
```

cowcat.ai builds with the full Xcode toolchain:

```bash
cd ..   # repository root
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
.build/debug/CowcatAI --selftest
.build/debug/CowcatAI --router-models
```
