# Dispatcher core — technical summary (for external review)

Version under review: dispatcher core **0.14.2** (single file `Dispatcher/router.py`, 9,982 lines).
Consumer: **cowcat.ai**, a macOS SwiftUI app, plus any agent that loads the skill (`Dispatcher/SKILL.md`).

## 1. What it is

A single-process, single-user Python 3 CLI that owns model **routing, admission,
quota accounting, and background execution** for every model call an agent makes.
It is not a server: it is invoked as a subprocess (`python3 router.py <command>`),
reads/writes JSON state under a home directory, and prints JSON or text.
There is no network listener, no daemon required for core calls, and no database.

Three kinds of caller exist:

1. The app's chat loop, which calls `stream` / `call` / `openai-call` and asks
   `authorize` for a lease before streaming a session-managed local model.
2. Agent tools, which call `dispatch` (pick a model), `interact` (pick + enqueue
   + return immediately), and `queue` verbs to collect results.
3. A detached queue runner (`queue run`) executing jobs it has claimed.

## 2. Module layout inside the one file

| Area | Key functions | Notes |
|---|---|---|
| Home/state | `_home_dir`, `_migrate_legacy_home`, `save_json`, `load_json`, `state_lock` | `.app` bundles move state to `~/.cowcat.ai/dispatcher`; repo runs keep state beside the script |
| Registry | `load_registry_strict`, `registry_with_local`, `registry_with_discovery`, `registry_with_llamaswap` | base `registry.json` + three overlays |
| Discovery | `sync_local_inventory`, `local_inventory_overlay`, `load_discovery_overlay` | `lms ls`/LM Link inventory, LAN scan results |
| llama-swap | `_llamaswap_*`, `cmd_llamaswap_*` | LAN llama.cpp servers, key per server, URL candidates |
| Open networks | `open_net_*`, `_open_net_key`, `probe`, `endpoint-key` | OpenRouter/HF/NVIDIA/Groq/... behind an opt-in |
| Quota | `check_quota`, `apply_usage`, `record_call`, `day_family`, `pacific_today` | per-family RPM/RPD/TPM/TPD, Pacific reset |
| Ledger | `load_state`, `settle_success`, `settle_failed`, `settle_unknown`, reservations | reserve → settle lifecycle for retries |
| Cache/idempotency | `cache_get/put`, `idem_begin/finish`, `request_cache_key` | gate runs **before** cache |
| Tasks/leases | `announce`, `add_activity`, `open_tasks`, `authorize`, `load_leases` | long-running task visibility + 180 s call leases |
| Routing | `cmd_dispatch`, `_model_manifest_entry`, scoring block | policy ladder, privacy domains, risk, latency, fitness |
| Manifest | `dispatcher_manifest`, `_manifest_prompt`, `cmd_capabilities` | model-facing contract + compact prompt |
| Execution | `cmd_call`, `cmd_stream`, `cmd_openai_call`, `cmd_embed`, `cmd_http` | Gemini native vs OpenAI-compatible |
| Queue | `cmd_interact`, `cmd_queue_*`, runner, `_queue_claim`, delivery envelope | durable jobs, claims, retries, inbox |
| Review | `auto_review_*` | silent post-job grading, local/LAN only when the job was |
| Peers | `cmd_peers_*` | LAN-only SSH snapshot exchange |
| Housekeeping | `cmd_compact`, `cmd_refresh`, `cmd_optimize`, `cmd_cost`, `cmd_quality` | state pruning, probes, advice |

## 3. State model

All state is JSON under `STATE_DIR` (`usage.json`, `reservations.json`,
`idempotency.json`, `runtime.json`, `tasks.json`, `evals.json`, `fitness.json`,
`circuits.json`, `dispatch_log.json`, `leases.json`, `lan_peers*.json`,
`cache/`, `queue/`, plus overlay files). Writes go through `save_json`
(temp file + `os.replace`) under `state_lock()` (an advisory lock file) where
mutation is read-modify-write. Corrupt files are quarantined (`CORRUPT_PATHS`)
and admission fails closed until reset.

## 4. Routing pipeline (`dispatch`)

1. Estimate input tokens from task length; classify task class
   (`chat|code|vision|extraction|summarization|research`) and needs.
2. Build candidates from the merged registry: gemini, lmstudio-cloud,
   lmstudio-local (incl. LM Link), open-net, llamaswap.
3. Reject: primary conversation model, excluded devices, paid-disabled models,
   exhausted Gemini quota, unreachable llama-swap/LM Studio, capability floor,
   unmet needs (vision/tools/json/long-context), circuit-open models, and
   privacy-domain violations.
4. Score with policy weights (quality/latency/price/privacy), specialty match,
   observed fitness, queue load, trusted-LAN bonus.
5. Sort: free before paid, own hardware before hosted, then score; primary +
   up to three diverse fallbacks.
6. Emit: primary, fallbacks, warnings, rejected reasons, in-flight workspaces,
   duplicates, `transport {subcommand, endpoint}`, `execution`
   (`gemini-call|openai-compatible`), `router_callable`.

## 5. Admission, quota, billing

- Quotas are per family (`gemini-flash`, `gemini-flash-lite`, …), counted in
  Pacific days, with RPM/RPD/TPM/TPD and optional spend caps.
- A request is **reserved** before dialing, then **settled** as success
  (actual usage), definite failure (refund), or unknown (conservative charge);
  stale reservations are reconciled at start-up.
- Paid/gated models require the shared paid toggle; gated Gemini Pro is
  disabled by registry limit plus blacklist per a user directive.
- Cache lookups happen only after the gate, so a cached paid answer cannot
  bypass approval; cache hits are recorded separately.

## 6. Execution paths

- `call` / `stream`: Gemini native API (`generateContent` / SSE), key from env
  or `config.json`, body can be supplied as `--body-file`, retries and cache
  supported, `--max-output-tokens` and thinking budget forwarded.
- `openai-call`: OpenAI chat API for `lmstudio-cloud`, `lmstudio-local`,
  `open-net` (per-endpoint https + bearer key) and `llamaswap` (per-server key,
  URL rotation, optional prewarm). It rejects empty/truncated replies, widens
  the token budget once, and returns usage/tool calls.
- `embed`, `http` (narrow POST proxy), `stream` (SSE passthrough).
- Sensitive mode (`COWCAT_AI_SENSITIVE=1`) clamps every path to on-device or
  fully-LAN endpoints and never contacts WAN.

## 7. Queue and delivery

`interact` = dispatch + submit + return id. Jobs are durable JSON files with
`state` (`queued|running|succeeded|failed|cancelled`), attempts, heartbeat,
priority, `run_after`, result/error, events, and a handoff envelope
(`requested_delivery`, `delivery_state`, `delivered_via`). A single runner owns
the queue (advisory lock), executes up to N jobs in `router.py call|openai-call`
subprocesses, retries retryable failures with backoff, requeues jobs after a
crash, and moves terminal jobs to `delivery_state=ready`. Consumers claim with a
lease token, insert into their conversation, then ack.

Every successful job spawns a **silent** `auto-review --id JOB`: a separate free
model grades 1–5 and appends to `evals.json`; no queue entry, no inbox notice,
never the judged/primary model, local/LAN reviewer when the job was sensitive or
on own hardware; failures are swallowed.

## 8. Security posture

- No listener. Child processes get a scrubbed, allow-listed environment.
- Keys live in `config.json` (mode 0600) or env; never printed (except `--reveal`).
- Open-network endpoints must be https (http only for loopback), redirects
  refused, origin checked before sending a key.
- Sensitive mode is a hard privacy boundary; LAN peers are SSH-only and
  LAN-only, never WAN.
- Tool calls are not executed here: the dispatcher only routes model requests.

## 9. Known assumptions of the reviewer

- Python 3.9+ standard library only (no third-party imports).
- Single user, single machine, but multiple agent workspaces execute
  concurrently, so cross-process locking matters.
- Backwards compatibility of CLI flags and JSON fields is expected.
- `router.py` must remain one file (it ships inside an app bundle and is
  invoked by path).
