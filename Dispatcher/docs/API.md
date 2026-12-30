# cowcat.ai Dispatcher Core — API Reference

**Version:** 0.14.38 (dispatcher `VERSION`)
**Protocol:** `dispatcher`
**Status:** local-first, stdlib Python core bundled in the app

The dispatcher is the model-selection, quota, accounting, queueing, and task-dispatch layer used by the cowcat.ai app. It exposes two protocols:

- **single model** — the caller chooses a model directly.
- **dispatcher** — the dispatcher selects, ranks, filters, queues, and tracks work.

---

## 1. Installation and layout

| Item | Path |
|---|---|
| Python CLI | `router.py` |
| Skill instructions | `SKILL.md` |
| Model/policy registry | `registry.json` |
| Shared provider contracts | `provider_contracts.json` |
| Runtime state | `state/` |
| Swift bridge | `Sources/CowcatAI/DispatcherClient.swift` |
| App bundle copy | `cowcat.ai.app/Contents/Resources/Dispatcher/` |
| Runtime home (app / skill install) | `~/.cowcat.ai/dispatcher/` |
| Runtime home (checkout) | this directory (`MODEL_ROUTER_HOME` overrides) |

The Python core is stdlib-only and requires Python 3.9+.

### Environment

| Variable | Purpose |
|---|---|
| `GEMINI_API_KEY` | Gemini key override |
| `MODEL_ROUTER_WORKSPACE` | Stable workspace attribution |
| `MODEL_ROUTER_SCRIPT` | Explicit `router.py` path for the Swift bridge |
| `MODEL_ROUTER_PYTHON` | Explicit Python interpreter |
| `MODEL_ROUTER_HOME` | Override the dispatcher home (state + `config.json`) |
| `MODEL_ROUTER_KEYCHAIN` | `1` enables the opt-in login Keychain Gemini fallback (off by default — macOS prompts for access) |
| `COWCAT_AI_SENSITIVE` | `1` enforces the Sensitive-mode on-device/LAN-only privacy boundary |
| `COWCAT_AI_LAN_TIMEOUT` | Default per-job timeout for local/LAN work (seconds) |
| `COWCAT_AI_AUTO_REVIEW` | `0` disables the silent post-job review and interaction review |
| `COWCAT_AI_LAN_PEERS` | `0` disables LAN dispatcher peer sharing |

`config.json` may contain `api_key` for Gemini and is always written mode 0600.
The repository copy is intentionally sanitized; the live copy lives in the
dispatcher home. Precedence is `GEMINI_API_KEY`, then the login Keychain only
when `MODEL_ROUTER_KEYCHAIN=1` (off by default), then `config.json` — the app
passes no key on the command line and never reads the config file.

---

## 2. CLI commands

```text
router.py list status connector-status link blacklist note-running call stream http
          openai-call embed log authorize bounds cost optimize dispatch announce decision
          feedback quality compact capabilities sync-local llamaswap refresh paid key
          probe-open-net probe-copilot scan-keys probe-endpoint endpoint-key interact queue
          auto-review record-interaction interaction-review peers
```

### Read / discovery

| Command | Purpose |
|---|---|
| `list [--provider P] [--tier T] [--name S] [--all] [--json]` | Unified model catalog and quota headroom; `P` is a family (`open-net`, `llamaswap`, …) or a provider class (`huggingface`, `gemini`, `openrouter`, …); each row carries its provider `class` |
| `connector-status [--json]` | Uniform per-provider availability snapshot (schema 2 `providers` array: local, lan, gemini, copilot, lmstudio-cloud, and every open-network endpoint with key/probe/model counts) |
| `probe-copilot [--if-stale S] [--timeout S] [--json]` | Refresh the GitHub Copilot `/models` catalog cached for the first-class `copilot` provider (`copilot:<model>`; chat and Responses-only models) |
| `bounds [--daily-token-cap CLASS=ON\|OFF] [--json]` | Strict-bounds caps and headroom per family; Local and LAN print as **EXEMPT**. Hourly counts are informational and uncapped. `--daily-token-cap` toggles one class or `all=on\|off` |
| `link [--json]` | LM Link clients and remote cloud LM hosts |
| `scan-keys [--json]` | Which provider keys exist (never their values) |
| `probe-endpoint --url URL [--timeout S] [--json]` | Free `/models` GET against one OpenAI-compatible endpoint with its configured key |
| `endpoint-key --url URL [--json]` | Resolve the configured bearer key for an endpoint |
| `probe-open-net [--update-registry] [--if-stale S] [--timeout S] [--json]` | Probe every `open_networks.endpoints` catalog with one free `/models` GET (honors per-endpoint `models_path`; accepts `data`, `models`, bare-array or single-row JSON; non-JSON 200 reported as `bad_response`). With a key present, models join the `open-net` provider, normalized across OpenRouter, Groq, Cerebras, Together, Mistral, DeepInfra, Hugging Face Router and NVIDIA metadata shapes |
| `status [--workspace W] [--json]` | Quota, workspaces, tasks, reservations, queue, circuits |
| `capabilities [--json|--prompt] [--model M]` | Dispatcher capability manifest |
| `refresh` | Refresh Gemini model cache |
| `cost [--days N] [--json]` | Actual vs notional spend |
| `optimize [--json]` | Quota/latency/cache/reservation/circuit recommendations |
| `quality [--json]` | Aggregate model quality/success feedback |
| `key status\|set\|clear\|list [--provider P] [--json] [--reveal]` | Per-provider keys: `set` reads stdin into the selected slot in `config.json` (0600, default provider `gemini`); `status` names its source (`env`/`config`/`none`); `list` returns every provider key and source, omitting values unless `--reveal` is passed |

### Model execution

| Command | Purpose |
|---|---|
| `call --model M [...]` | Non-streaming Gemini call with quota reservation (`--wait` sleeps out a full rolling minute window instead of exiting 2) |
| `stream --model M [...]` | Gemini SSE passthrough (`--wait` + a `cowcatStatus` wait frame; retries a transient provider 429/5xx on open, default `--retries 2`) |
| `openai-call --model M [...]` | OpenAI-compatible call covering LM Studio cloud/local, `llamaswap`, GitHub Copilot (chat and Responses-only models) and open-network endpoints including DeepInfra |
| `authorize [--family F] [--model M] [--tokens N] [--json]` | Grant one session-managed turn under strict bounds |
| `llamaswap sync [--force] [--json]` | Refresh the llama-swap inventory overlay from configured servers |
| `llamaswap status [--json]` | Live load status (`loaded`/`unloaded`) per llama-swap model |
| `llamaswap load MODEL [--server ID]` | Force-load a llama-swap model (manual override) |
| `llamaswap list [--json]` | List configured llama-swap models |
| `embed --input T [--model M] [--json]` | Open-net embeddings (auto-selects an embedding model) |
| `http --method GET\|POST --path v1beta/...` | Narrow Gemini API proxy |
| `log --model M --tokens-in N --tokens-out N [...]` | Record session-managed LM Studio usage |

`call`/`stream` accept `--prompt`, `--prompt-file`, or `--body-file`. `body-file` accepts a full Gemini request object.

**Interactive quota waiting.** With `--wait`, an admission refusal caused by the
rolling one-minute window (RPM or input-TPM) sleeps until the oldest call leaves
the window and retries admission (up to 5 windows) instead of exiting 2. Daily
exhaustion (`RPD`/`TPD`) still fails immediately. The app passes `--wait` for
its interactive `call` and `stream` requests, because a multi-round agent turn
on free-tier flash-lite (Google cap: 15 RPM) routinely exceeds one minute's
requests. While `stream --wait` sleeps it emits an out-of-band SSE frame
`data: {"cowcatStatus": "Rate limit hit; retry shortly - waiting Ns for the Gemini quota window"}`;
the frame carries no candidates, so SSE consumers that do not know the field
ignore it, and the app shows it in the live status line until content arrives.
`stream` retries a transient provider 429/5xx raised before any SSE bytes are
relayed (`--retries`, default 2; `--max-backoff`, default 30s), honoring
`Retry-After` or a `retryDelay`/`retry in Ns` hint in the error body; a daily
quota 429 is never retried and its reservation is reclaimed.

`observed` is what the dispatcher has measured itself (see *Fitness* below);
`samples`/`avg_quality`/`success_rate` are human `feedback` only. Both feed the
score, and both are reported so a routing decision never has to be taken on
faith. `queue_load` is the number of queued or running jobs on that model.

`openai-call --json` also returns `"reasoning"`: the provider's
`message.reasoning_content` (or `reasoning`) text, empty when the model did not
think or the provider does not expose it. `openai-call` returns
`finish_reason` and treats empty content as a failure: reasoning models can
exhaust `max_tokens` while thinking and emit no message.
The adapter re-issues with a wider budget (doubling, capped at 8192) before
failing with exit `1` and error `truncated` (hit the cap) or `empty_reply`. The
queue treats both as retryable, so it rotates to the next fallback model rather
than reporting a silent success.

**Credits exhaustion is its own failure.** HTTP 402 (the standard
Payment Required signal, e.g. OpenRouter `weight_exceeds_budget`) and
credit/quota markers such as `insufficient_quota` fail with exit `4` and error
`credits`, plus a `fallback` field naming a free or local model that can run
the request (fitted to the task class, own hardware first, never the primary's
llama-swap server, blacklisted/circuit-open models, or WAN models in sensitive
mode). Other HTTP 4xx/5xx responses remain `http_<code>` at exit 1 and never
claim to be a credits failure.

**Prompt-cache hint for llama-swap.** Requests sent to `llamaswap` models
include `"cache_prompt": true`, llama.cpp's KV-cache prefix-reuse hint. It is
sent only to llama-swap: generic WAN providers reject unknown body keys with
400, and LM Studio manages prefix caching itself.

### Dispatch and coordination

| Command | Purpose |
|---|---|
| `dispatch --task "..." [...]` | Recommend primary + fallbacks (`--privacy`, `--private-only`) |
| `announce --event start\|heartbeat\|finish\|fail\|note` | Task lifecycle/lease |
| `decision --topic T --approves N --denies M` | Record paid-model approval poll |
| `feedback --model M --success true\|false --quality 1..5` | Record outcome telemetry |
| `blacklist --add\|--remove --model M` | Hide models from dispatch |
| `note-running --model M [--device D]` | Record observed running model |
| `interact --task "..." [--policy …] [--privacy …] [--private-only] [--priority …] [--schedule …] [--prompt\|--prompt-stdin\|--prompt-file] [--delivery …] [--controller …]` | Dispatch + enqueue an async external-model interaction |
| `auto-review --id J` | Internal: silent post-job quality review of a succeeded job |
| `record-interaction --data JSON [--json]` | Record one compact completed chat turn for background review |
| `interaction-review [--if-due\|--force] [--json]` | Internal: turn pending interaction records into learned instructions |
| `peers status\|sync\|snapshot\|ingest\|watch` | LAN dispatcher peer snapshots (see §6) |
| `queue claim --id J [--controller C] [--lease S]` | Atomically claim a ready handoff for delivery |
| `queue ack --id J --token T [--via MODE]` | Acknowledge durable delivery of a claimed handoff |
| `compact [--dry-run]` | Expire/prune state manually (including fitness entries for models the registry can no longer route); the queue runner and peers watcher also run the same pass automatically every 6 h (stamp: `state/compact.stamp`) |

---

## 3. Exit codes

| Code | Meaning |
|---:|---|
| 0 | Success |
| 1 | Request/IO/provider failure |
| 2 | Quota refused |
| 3 | Task conflict (missing/closed/duplicate/not-owner) |
| 4 | Gated model but billing unverified, or provider credits exhausted (`error: credits`) |
| 5 | Gated model but no approving poll |
| 6 | Policy/registry/state unreadable |
| 7 | Idempotency conflict (same key in flight) |

Errors are emitted as one JSON object on stderr:

```json
{"error":"kind","code":6,"detail":"...","warnings":[]}
```

Some failures add fields: a `credits` failure (exit 4) carries
`"model"` and `"fallback"` — the best free/local model that can serve the same
request — so callers can retry the turn instead of failing.

---

## 4. Dispatch API

```bash
router.py dispatch --task "write a Swift parser and tests" \
  --complexity high --priority high \
  --policy best_quality --needs tools --privacy this-device --risk high --json
```

### Policy modes

`balanced`, `fastest`, `cheapest`, `best_quality`, `private`, `high_stakes`.

### Task profile

The dispatcher classifies the task as `chat`, `code`, `vision`, `extraction`, `summarization`, or `research`, estimates tokens, and applies requirements:

- `--needs vision,tools,json,long-context`
- `--privacy this-device|trusted-LAN|wan-allowed` (default `wan-allowed`; `--private-only` forces `this-device`)
- `--private-only` (legacy alias for this-device privacy)
- `COWCAT_AI_SENSITIVE=1` (hard privacy boundary: on-device or fully LAN-only only — llama-swap servers whose every URL is loopback/private/LAN-only; WAN APIs, WAN models and LM Link peers are refused; a LAN primary adds a warning; queue jobs are stamped `sensitive: true`)
- `--risk low|normal|high`
- `--latency-sensitive`
- `--priority normal|high` (queue-jump + cost-ladder override; hard gates still apply)

### Response shape

```json
{
  "schema": 1,
  "protocol": "dispatcher",
  "policy": "best_quality",
  "profile": {
    "task_class": "code",
    "needs": ["tools"],
    "estimated_tokens": 12,
    "private_only": false,
    "risk": "high"
  },
  "primary": {
    "model": "cloud:deepseek-ai/DeepSeek-V4-Flash-0731",
    "provider": "lmstudio-cloud",
    "family": "lmstudio-cloud",
    "tier": "paid",
    "score": -8.2,
    "speed": "balanced",
    "context": 131072,
    "privacy": "cloud",
    "strengths": ["code", "reasoning", "research", "tools"],
    "avg_quality": 3.1,
    "success_rate": 0.67,
    "samples": 4,
    "observed": {"n": 12, "success": 0.91, "empty_rate": 0.0,
                 "truncation_rate": 0.08, "p50_latency": 6.4, "p95_latency": 18.2},
    "queue_load": 1,
    "rationale": "policy best_quality; code fit; quality 3.1 success 67% n=4; observed 91% ok n=12 p95 18s"
  },
  "fallbacks": [],
  "candidates_considered": 7,
  "circuit_open": [],
  "rejected": {}
}
```

Hard filters run before scoring: capabilities, context, privacy, blacklist, excluded devices, quota, circuit state.

### Learned priors and circuits

- Quality and success are Bayesian-shrunk toward neutral priors.
- Repeated recent failures open a per-model circuit for 5 minutes.
- Open circuits are excluded from dispatch and surfaced by `status`/`optimize`.

---

## 5. Capabilities API

```bash
router.py capabilities --json
router.py capabilities --prompt [--model M]
```

The JSON manifest contains:

- protocol/version
- policy modes and weights
- task classes and requirement names
- gateway execution commands (`call`, `openai-call`)
- operational limits
- queue state
- per-model capabilities, context, strengths, privacy, pricing, quota, circuit state, availability, and blocking reasons

`--prompt` returns compact Markdown suitable for model context. cowcat.ai injects this into chat system context and Data Mining (deep research) role prompts when the dispatcher protocol is selected.

---

## 6. Queue API

```bash
router.py queue submit --model M [--prompt P|--prompt-file F|--body-file B] \
  [--fallback-models M1,M2] [--priority normal|high] \
  [--max-attempts 3] [--timeout 600] [--retry-backoff 10] \
  [--idempotency-key K] [--no-start] [--json]
router.py queue list [--limit N] [--json]
router.py queue get --id JOB [--json]
router.py queue wait --id JOB [--timeout S] [--json]
router.py queue status [--json]
router.py queue updates --id JOB [--since N] [--wait S] [--json]
router.py queue watch --id JOB [--since N]
router.py queue inbox [--workspace W] [--mark-read] [--json]
router.py queue cancel --id JOB
router.py queue retry --id JOB [--no-start]
router.py queue purge [--days N]
router.py queue run [--workers 4] [--idle-timeout 120]
```

### Job lifecycle

```text
queued → running → succeeded
                  ↘ failed
queued/running → cancelled
failed/cancelled → retry → queued
```

A queued job is claimed only when its model has a free capacity slot
(`max_concurrency`; four by default for LM Studio, one otherwise, and one shared
slot per llama-swap server). A busy or loading server requeues the job without
consuming an attempt. `queue batch --payload-dir DIR --model M --model N`
enqueues one job per payload file per model in a single call.

Jobs are durable JSON files. The runner is single-owner with a thread pool; interrupted jobs are requeued after restart or failed after `max_attempts`.

**Silent post-job review (on by default).** When a job reaches `succeeded` with
a non-empty reply, the runner spawns a detached `auto-review --id JOB` process:
a separate free chat model (never the judged model, never the primary
conversation model; local/LAN only when the judged job was sensitive or ran on
own hardware) grades the answer 1-5 and the rating is appended to
`state/evals.json` with `source: "auto"`, `reviewer`, `success: true` and the
job's task class. It creates no queue job, no inbox notification and leaves the
job record untouched; failures are silent and skipped. It can be turned off in
Settings → Dispatcher, with `config.json` → `auto_review: false`, or with
`COWCAT_AI_AUTO_REVIEW=0`; each job snapshots the setting at submission. It
only runs for the installed app home. The command is internal:
`router.py auto-review --id JOB`.

**Interaction review -> learned instructions (background).** cowcat.ai records a
compact, bounded record of each completed chat turn (`record-interaction`:
request, outcome, error text, tool errors, model/provider, workspace, session)
in `state/interactions.jsonl` (200 records max, secrets redacted, fields
clipped). When due, the dispatcher spawns a detached `interaction-review`
process (single slot, 120 s minimum interval, idle-runner hook too). A separate
free model - picked with `auto_review_pick`, so local/LAN only when the record
is sensitive or `COWCAT_AI_SENSITIVE=1` - reviews the pending records against
the current rules and replies with strictly validated JSON:
`{"add": [...], "update": [{"id": ..., "text": ...}], "remove": [...]}`.
Changes are bounded (30 rules, 280 chars each, 8 KB store, secrets/emails
rejected, duplicates collapsed) and written to `state/learned_instructions.json`
(`version`, `updated`, `instructions`, `reviewed`). cowcat.ai reads that file in
`AgentContext` and injects the rules plus the **Interaction review** core rule
into every agent turn, so corrections stick across sessions without a manual
skill edit. The review is silent (no queue job, no inbox notice, no transcript
stored) and shares the Settings auto-review switch;
`COWCAT_AI_INTERACTION_REVIEW=0` disables only this loop. Manual commands:
`router.py record-interaction --data JSON [--json]`,
`router.py interaction-review [--if-due|--force] [--json]`.

Retryable failures retry under `--max-attempts`. On a model error the runner **autoswitches**: it re-dispatches the same payload to the next most suitable model right away (remaining `--fallback-models` first, then a fresh `dispatch` with `--exclude` of the tried models), records an `autoswitch` event, and continues on the same job. `queue submit --no-autoswitch` (or `COWCAT_AI_AUTOSWITCH=0`) restores same-model backoff retries. Queue submission is idempotent when the same `--idempotency-key` matches a queued/running/succeeded job.

**Execution scope:** Gemini jobs run through `call`; every OpenAI-compatible
provider (LM Studio local/cloud, llama-swap servers, open-network endpoints)
runs through `openai-call`, which resolves the endpoint per model from the
registry and applies its request quirks (e.g. `max_completion_tokens` for
Groq, Cerebras and Copilot GPT/reasoning ids; Responses-only Copilot models).
`LMSTUDIO_BASE_URL` (default `http://127.0.0.1:1234/v1`) affects only
LM Studio models. A primary agent with its own client for a provider may call
it directly; the dispatcher still owns routing, admission and accounting.

### Truncated replies

A completion that stopped at the token limit is returned with `"truncated": true`
and a human-readable `warnings` array. The text is usable, but it is not a whole
answer: the queue copies the flag onto the job and records it in fitness, which
penalises models that keep truncating. An *empty* truncated reply still fails
(`truncated` error, retryable) so callers never get a silent blank success.

### Async interaction protocol

```bash
router.py interact --task "review this design" --policy best_quality --json
```

Returns `interaction_id`/`job_id` and the current `status` (mirrored as `state`
for backward compatibility) immediately. The issuing model continues other work
and later calls:

- `queue updates --id JOB --since N --wait S`
- `queue watch --id JOB`
- `queue inbox --workspace W`
- `queue wait --id JOB`

Completion notifications are written to `state/queue/inbox.json`. Every job
carries durable `events` with state transitions and errors.

A job reaches `succeeded` only when the provider returned non-empty content (or
tool calls). `failed` jobs carry the adapter error kind in `error`, e.g.
`empty_reply`, `truncated`, `network`, `http_429`.

---

### Fitness (observed outcomes)

The queue worker writes one record per finished job to `state/fitness.json`,
keyed by model and task class: success, latency, `empty`, `truncated`,
`retries`, `cost_usd`. Reads are exponentially decayed (7-day half-life), so a
model that worked last month but truncates today loses to one that works today.
Sparse models shrink toward neutral priors and receive an exploration bonus.

Inspect it with `python3 router.py dispatch --task ... --json` (the `observed`
block) or read the file directly. No model participates in scoring.

The observed `p95_latency` is the timeout statistic and carries a steeper,
wider cap (`min(40, p95/5)` × the policy latency weight, plus a
`very slow observed p95` rationale at ≥600 s) so a model with a many-minute
tail loses primary instead of burning a worker timeout.

`compact` prunes fitness entries for models the current registry can no
longer route (retired Gemini ids, removed llama-swap models, …). Entries with
any event in the last `max(keep_days, 7)` days are kept in case the model is
only temporarily offline; if the registry cannot be loaded the prune is
skipped rather than risking live history.

### Handoffs and delivery (claim/ack)

`interact` / `queue submit` accept `--delivery notify|inject|push` and
`--controller ID`. Stamped submissions carry a `handoff` envelope on the job
record — the single canonical state:

```json
{"handoff": {"controller": "ws/sess", "requested_delivery": "notify",
             "delivery_state": "waiting", "delivered_via": null,
             "events": [{"ts": "...", "kind": "fallback|ready|claim|ack"}]}}
```

`delivery_state` moves `waiting → ready → claimed → delivered`, independently of
execution status. `ready` is set in the same save as every terminal transition.
`queue claim --id J [--controller C] [--lease S]` atomically claims a ready
handoff (token + lease, default 120 s) and returns
`{"state":"claimed","token":...,"lease_s":N}` — or `{"state":"delivered"}` as a
skip signal. `queue ack --id J --token T [--via MODE]` marks it delivered.

Failure kinds (all exit 3): `claim_conflict` (live lease held),
`controller_mismatch` (another conversation owns it), `not_claimable`
(non-terminal or no envelope), `claim_expired` (wrong/stale ack token).
Availability comes from `available_deliveries()`: `notify` always; `inject` /
`push` gated by the app's consumer flags, with a recorded `fallback` event when
a requested mode is unavailable. Inbox entries are derived hints: a recovery
scan at runner startup and on every inbox read rebuilds missing ones from
canonical jobs; corrupt job files warn and skip (fail closed). Queue
idempotency keys are controller-scoped.

### LAN dispatcher peers (`peers`)

SSH-only, LAN-only sharing between dispatcher nodes. No listening port.

```bash
router.py peers status [--full] [--json]
router.py peers sync [--host H] [--json]
router.py peers snapshot [--json]
router.py peers ingest --json < snapshot.json
router.py peers watch [--once]
```

- `snapshot` prints this node's schema-1 `cowcat-lan-peer/1` snapshot: model
  inventory (`id`, `api_model`, `context`, `capabilities`, `provider`,
  `capability_class`, `device`/`server`), statistics (`statistics.usage`
  per-family totals, `statistics.fitness` decayed per model + task class,
  `statistics.queue` counts) and `reviews` (`ts`, `model`, `task_class`,
  `success`, `quality`). Prompts, notes, workspace labels, task ids, API keys
  and file paths are never included.
- `ingest` validates `schema`/`protocol`, re-sanitizes to the allowlist, caps
  lists and bytes (`512 KiB`), drops this node's own snapshot, and stores the
  peer in `state/lan_peers.json`. It never mutates any other state file.
- `sync` resolves each candidate from `config.json` `lan_peers.hosts` plus
  plain-shell `~/.ssh/config` aliases whose hostname is a LAN name/literal and
  resolves to a LAN address. It runs `ssh` with `BatchMode=yes`,
  `StrictHostKeyChecking=yes`, `HostName=<validated LAN IP>`,
  `HostKeyAlias=<hostname>`, `ProxyCommand=none`, `ProxyJump=none`,
  `ClearAllForwardings=yes`, `ForwardAgent=no`, `RequestTTY=no`,
  `RemoteCommand=none`. A WAN hostname is refused before any name lookup.
- `watch` is the background loop (default 60 s; config
  `lan_peers.enabled/interval_seconds/auto_discover`; env `COWCAT_AI_LAN_PEERS=0`
  disables). It auto-starts for the installed app home and never in a checkout
  or test home.
- `status --json` is included in `router.py status --json` under `lan_peers`.

---

## 7. State

| Path | Contents |
|---|---|
| `config.json` | API key + paid toggle (mode 0600) |
| `state/usage.json` | Daily quota/cost ledger |
| `state/reservations.json` | Quota reservation journal |
| `state/idempotency.json` | Idempotency journal |
| `state/fitness.json` | Observed per-(model, task class) outcomes |
| `state/circuits.json` | Circuit breakers for failing models |
| `state/tasks.json` | Task leases |
| `state/activity.json` | Cross-workspace feed |
| `state/dispatch_log.json` | Dispatch decisions |
| `state/evals.json` | Quality feedback |
| `state/interactions.jsonl` | Compact chat-turn records for background review (200 max) |
| `state/learned_instructions.json` | Learned behavior rules injected into agent turns |
| `state/interaction_review.json` | Last interaction-review launch timestamp |
| `state/cache/` | Response/idempotency cache |
| `state/queue/` | Queue index, jobs, bodies, runner log |
| `state/gemini_models.json` | Refreshed Gemini catalog |
| `state/copilot_models.json` | Cached GitHub Copilot model catalog |
| `state/open_net_probe.json` | Latest open-network endpoint probe results |
| `state/capability_observations.json` | Measured provider quirks (per-model, 14-day expiry) |
| `state/local_inventory.json`, `state/discovery_overlay.json`, `state/link_clients.json`, `state/llamaswap_inventory.json` | Local, LAN/LM Link and llama-swap inventory caches |
| `state/session_usage.json`, `state/leases.json` | Session-managed usage log and private research task leases |
| `state/lan_peers.json` | Received LAN peer snapshots + host sync status |
| `state/lan_peer_node.json` | Stable opaque id for this dispatcher node |
| `state/lan_peer_node.tmp` / `lan_peers.lock` / `lan_peers.pid` | Atomic node id / watcher singleton / watcher pid |
| `state/lan_peers.log` | Background watcher log (stderr) |

Writes are serialized with `flock`; files use temp-file + `fsync` + atomic rename and mode `0600`.

---

## 8. Swift API

Package: the in-repo Swift app target (`Sources/CowcatAI/`), which wraps this dispatcher core

```swift
RouterClient()
RouterClient.isAvailable
RouterClient.locateScript()
RouterClient.locatePython()
RouterClient.workspaceID

listGeminiModels(includeBlacklisted:)
hasGeminiKey()
capabilities()
capabilitiesPrompt(model:)
dispatch(task:complexity:priority:latencySensitive:policy:needs:privateOnly:risk:)
call(model:body:maxOutputTokens:approvalTopic:timeout:)   # passes --wait
streamEvents(model:body:maxOutputTokens:approvalTopic:)   # passes --wait; yields .status notices
streamText(model:body:maxOutputTokens:approvalTopic:)
http(method:path:body:timeout:)
logUsage(...)
logUsageSync(...)
announce(...)
decision(...)
blacklistRemove(model:)
status()
cost(days:)
interact(task:prompt:model:policy:complexity:workspace:noStart:)
queueSubmit(...)
queueUpdates(id:since:wait:)
queueInbox(workspace:markRead:)
queueWait(id:timeout:)
queueStatus()
queueList(limit:)
queueGet(id:)
queueCancel(id:)
queueRetry(id:)
```

Errors decode to `RouterClient.Failure` with `code`, `kind`, and `detail`.

---

## 9. cowcat.ai integration

- **Single model** protocol uses the selected model.
- **Dispatcher** protocol overrides model choice in chat and Data Mining.
- Capability manifest is injected into model context when dispatcher mode is active.
- The Dispatcher dashboard shows quota, models, tasks, queue, circuits, cost, and policy selection.
- Data Mining uses dispatcher role assignment and private task leases.
- Gemini chat/research and managed Gemini research route through the dispatcher; Swift never handles the Gemini key. Interactive `call`/`stream` pass `--wait` so a multi-round agent turn waits out the free-tier rolling quota window instead of failing; `cowcatStatus` frames update the chat status line while it waits.
- Chat turns record compact interaction summaries (`record-interaction`); the background interaction review writes `learned_instructions.json`, which the app injects into agent turns.
- Session-managed turns request a bounded lease (`authorize`) before execution and report usage afterwards (`log --tokens-only`).

---

## 10. Bionic session usage logging

`log --session <project>/<session>` reads the Bionic session store, estimates
input/output tokens from the user/assistant/tool text, and records only the
delta since the previous `--session` log. Explicit `--tokens-in` / `--tokens-out`
override the estimate. Supply `--model`/`--family` for accurate pricing.

Session introspection ergonomics: `wait_for_session` requires
`--timeout-seconds`; `read_session` truncates long messages; use
`read_message --project <id> --offset <n>` to page, not `--session`.

## 11. Security and limits

- API keys remain in Python/config or the environment; the dispatcher config
  is mode 0600 and `key set` reads the secret from stdin, never argv.
- State and cache files are private (`0600`).
- Paid Gemini requires billing verification and an approval poll.
- `gemini-pro` is currently disabled by registry directive.
- Proton/Lumo is not supported.
- Dispatcher capability manifests contain no credentials.
- Queue and calls are local to the machine sharing `state/`.
- **LAN peer sharing is SSH remote-exec only and LAN-only**: no socket is ever
  bound, WAN hostnames fail before any lookup, and SSH connects only to the
  validated LAN IP with proxies, jumps and forwarding disabled. Shared
  snapshots are allowlist-sanitized on both send and receive, and received
  snapshots are isolated in `state/lan_peers.json` — they never change local
  routing, usage or evals.
- **Keyed HTTP never follows redirects**: every provider request goes through
  the module-level no-redirect opener (`_http_open`), and a provider key is
  attached only to its matching configured origin, so a bearer token cannot be
  replayed to another host.
- **Sensitive mode**: with `COWCAT_AI_SENSITIVE=1` all WAN providers, LM Link
  and non-LAN servers are refused before any request is made (see §4).

