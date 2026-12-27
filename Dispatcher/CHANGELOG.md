# Changelog

All notable changes to the cowcat.ai dispatcher core are documented here.
Versioning: SemVer, maintained independently from the cowcat.ai app.

## v0.14.35 — 2026-12-26
### Added
- **Shared provider wire contracts.** `provider_contracts.json` is the single
  source of truth for truncated finish reasons, `chat_template_kwargs`-capable
  providers, open-net `max_completion_tokens` endpoints and tool/JSON feature
  keys, and Copilot `max_completion_tokens` policies. `router.py` loads it with
  an embedded fallback; the Swift app consumes the same file through
  `ProviderContracts.swift` and both test suites assert parity.
- **GitHub Copilot is a first-class dispatcher provider.** `probe-copilot`,
  `list`, `dispatch`, `capabilities`, `connector-status` and `openai-call`
  (chat-completions and Responses-only models) all support `copilot:<model>`,
  including `max_completion_tokens` for GPT/reasoning ids, Responses
  translation and `response.incomplete` truncation handling.
- **DeepInfra is an open-network provider.** Metadata from
  `/v1/openai/models?filter=with_meta`, context/limit fields and per-million
  pricing are normalized like every other endpoint.
- **Providers learn and re-evaluate their quirks.** Measured capability
  outcomes are recorded in `state/capability_observations.json`; fresh
  measurements override registry claims, expire after 14 days and active
  observations refresh daily. Open-net metadata is re-probed on a 6-hour TTL
  and `connector-status` reports staleness.

### Fixed
- **Gemini HTTP 400 hardening.** Trailing unanswered `functionCall` turns get a
  synthetic error `functionResponse`; body-file calls honor output/thinking
  caps; empty schema keys and empty assistant turns are omitted; transcripts
  cannot begin with a function-call turn, end on a model turn or carry an
  orphan function response. Auto-provider learning records only real parameter
  rejections and re-evaluation expires stale facts.
- **Provider 400 hardening and capability parity.** Unsupported
  `chat_template_kwargs` are never sent to open-network/Copilot calls,
  including body-files and queued jobs; Groq/Cerebras retries and body-files
  use `max_completion_tokens`; all three cap keys lock caller budgets; absent
  local/llama-swap capability metadata is unknown; open-net
  `supported_features` no longer raises `NameError`.
- **OpenAI-compatible response quirks normalized.** Legacy `function_call`,
  `reasoning_details`, object-valued arguments, missing tool-call ids,
  `input_tokens`/`output_tokens` usage and every truncation spelling are
  normalized.
- **`probe-open-net` honors per-endpoint catalog paths and shapes.** Includes
  OpenAI-style bases (`/v1/openai`), `{data:[...]}`/`{models:[...]}`/bare
  arrays/single objects, and reports a 200 non-JSON body as `bad_response`.

### Changed
- **Centralized no-redirect keyed HTTP.** Every provider request goes through
  the module-level no-redirect opener (`_http_open`), so Authorization/bearer
  keys cannot be replayed to a redirect target; redirects are refused and
  reported.
- **Leaner WAN requests and stricter interface handling.** Open-network catalog
  normalization covers every endpoint shape (OpenRouter, Groq, Cerebras,
  Mistral, Together, Hugging Face Router, DeepInfra, NVIDIA); OpenRouter tool
  requests set `provider.require_parameters`; models that cannot call tools
  receive no tool specs or workspace tool context; Gemini/OpenAI truncation
  guards drop partial tool calls.
- **GitHub Models retired as an open-network endpoint.** Old configs still
  resolve their catalog path through a legacy `models_path` mapping.
- **Faster, leaner test suite.** Regression duplicates were consolidated,
  `test_router.py` was split by domain with shared fixtures in
  `_router_support.py`, subprocess wake is opt-in so stub tests no longer sleep
  on LM Studio, and `run_tests.py` runs cases in parallel with scrubbed env.

## v0.14.34 — 2026-12-24
### Fixed
- **Queue read isolation.** Queue list/get/wait/updates/watch are restricted to
  the submitting workspace (ownerless legacy records stay readable); operator
  access requires `--force` or `COWCAT_AI_OPERATOR=1`. Queue status returns
  metadata-only rows, list puts active jobs ahead of newer terminal records,
  and list/status counts match the caller's visible workspace rows.
- **Queue worker deadlock and runaway output.** Child stdout/stderr are drained
  concurrently on reader threads into a 16M-character bounded buffer; excess
  output is discarded with a visible truncation marker instead of deadlocking
  the pipe or filling disk.
- **Queue auto-review setting.** Auto-review can be disabled from the app
  Settings (`COWCAT_AI_AUTO_REVIEW=0`) or config.json
  (`{"auto_review": false}`); each submitted job snapshots the setting at
  submission.

### Changed
- **Queue efficiency.** Heartbeats write every 10 s instead of per poll tick;
  queue directory permission repair runs once per process; inline prompt
  content is written to an owner-only prompt file instead of process arguments.

## v0.14.33 — 2026-12-24
### Added
- **Master rule: code dispatches default to no thinking.** `resolve_thinking_budget`
  sets `thinking_budget: 0` when the classified task is `code` (interact, queue
  submit, queue batch, dispatch, direct `call`/`openai-call` prompts) unless
  `--thinking-budget` / `--no-thinking` is explicit. Jobs record `task_class`,
  `thinking_budget` and `thinking_explicit`; `_queue_job_command` forwards the
  budget to `call`/`openai-call` and passes the job `--timeout` to the worker.
- **Batch/interact thinking controls.** `queue submit`, `queue batch` and
  `interact` accept `--thinking-budget N` and `--no-thinking`; batch output
  includes the applied budget.
- **Dispatch reports the thinking policy** (`thinking_budget`,
  `thinking_default`) and the capability prompt tells agents code tasks default
  to no thinking and how to override it.

### Fixed
- **`call --no-thinking` was ignored** (flag accepted, budget not applied);
  `explicit_thinking_budget` now handles both thinking verbs.
- **Gemini flash-lite / Gemma zero-budget guard.** They reject
  `thinkingBudget: 0` with HTTP 400, so the config is omitted instead of
  failing; the automatic OpenAI-compatible default is only sent to LM Studio
  and llama-swap providers.

### Changed
- **Task class recorded and prompt-file aware.** `job_task_class` prefers the
  stored class and classifies from `dispatch_task` plus the prompt-file head;
  file-only submissions get a `dispatch_task` fallback for autoswitch. Legacy
  queued jobs without a `thinking_budget` field are backfilled on claim.
- **Claim-time timeout recompute:** queued jobs with no explicit timeout take
  the runner's current LAN/local timeout default when claimed.

## v0.14.32 — 2026-12-24
### Added
- **Configurable LAN/local default timeout.** `COWCAT_AI_LAN_TIMEOUT` (clamped
  60..604800 s) raises the default per-job timeout for local/LAN models from
  1 h to as much as 7 days; the app exports it from its Settings picker (up to
  24 h). Explicit `--timeout` values are clamped to 10 s..604800 s. Queue
  workers inherit the variable.
- **`timeout_explicit` on queue jobs.** When autoswitch moves a job to another
  location class, its timeout is recomputed from the new class's default unless
  the caller set an explicit timeout, which is preserved.

### Fixed
- **Stale error cleared on claim.** `_queue_claim` now moves a prior attempt's
  `error` to `last_error` and clears `error`, so running/queued jobs no longer
  report an obsolete first-hop failure. `queue get` and `queue status` print
  `error` only for `failed`/`cancelled` jobs.
- **Verified-empty local inventory fails closed.** `sync_local_inventory` marks
  its snapshot `verified: true` when `lms ls` answered. A fresh verified
  inventory with no chat entries is trusted as an empty live set, so dispatch
  rejects local models with `no local chat model loaded` (instead of
  `device disconnected` / failing open) and `openai-call` reports the same
  detail. Unverified fixtures keep the historical fail-open.

## v0.14.31 — 2026-12-24
### Changed
- **Capability prompt explains that workers have no tools.** The built-in
  protocol prompt now states that queue workers are plain model calls with no
  tools, shell or filesystem, that a prompt must never tell a worker to open
  a path, and that files should be sent as a `{path, instruction}` task
  (file inside the workspace folder, up to 256 KB; raise `max_prompt_chars`,
  default 6000, max 100000) or `{ref: memory:<slug>}`.

### Fixed
- **The primary's llama-swap server is reserved for the primary.** Only the
  exact primary model id was excluded from routing, so other models on the same
  llama-swap server (e.g. `llamaswap:jaspurr:tiel-coder-35b` while the primary
  ran `llamaswap:jaspurr:qwen4-35b`) were recommended as workers. llama-swap
  loads one model at a time per server, so each worker call swapped out the
  conversation model and stalled the chat turn. When `MODEL_ROUTER_PRIMARY_MODEL`
  is `llamaswap:<server>:<model>`, every model on that server is now excluded
  from `dispatch` and `auto_review_pick`, refused on explicit submission
  (`queue submit`, `queue batch`, `interact`, `queue retry`: `model_reserved`),
  skipped by autoswitch, and dropped from fallback chains. Jobs record the
  `primary_model` they were submitted under so a long-lived runner re-ranks with
  the right reservation.
- **Queue runner survives a transient registry failure.** `load_registry_strict()`
  fails closed with `SystemExit`; when that happened inside the runner's claim
  loop (e.g. while an app update was replacing the bundle), it escaped through
  `ThreadPoolExecutor` shutdown, which waited on long in-flight LAN workers
  while the runner lock stayed held. Every queued job then stalled until those
  workers timed out. The claim loop now logs the refusal and retries after a
  short backoff, and an unexpected error stops active workers before exit so
  the lock is released promptly.
- **Inbox is scoped to the reading controller.** `queue inbox --controller X`
  returns only rows owned by X's handoffs plus legacy (no-envelope) rows, and
  annotates each row with `_handoff` so the app can resolve legacy rows without
  a doomed `queue claim` each. This stops foreign rows from spawning claim
  subprocesses on every poll and from pushing a fresh completion past the
  consumer's scan window; `--mark-read` with a controller clears only the rows
  that controller was shown.

### Added
- **`queue handoffs --controller X --json`** lists non-delivered handoffs owned
  by one controller, so the app's idle watcher can re-adopt pending work after
  a restart or session switch and still wake the primary when it lands.
- **`queue ensure-runner`** starts the queue runner only when none holds the
  lock. The app calls it when re-adopting pending handoffs, so a runner that
  died with a previous app instance or crash is restarted under the app's own
  lifecycle and Local Network permission instead of leaving jobs stalled.


## v0.14.30 — 2026-12-24
### Changed
- **Capability prompt allows variable verbosity.** The built-in dispatcher
  protocol prompt now tells the primary model to match verbosity to the task:
  answer simple questions briefly, but while working say in a line what it is
  doing, what came back and what is next so the user can follow along, and not
  go silent through a long tool or delegation sequence.

## v0.14.29 — 2026-12-24
### Fixed
- **LAN/local models get a much longer default timeout.** A model call's
  per-attempt `--timeout` defaulted to 600 s for everyone, so a LAN model
  (LM Studio on This Mac or an LM Link device, llama-swap on a private host)
  generating a long reply or processing a large prompt could be killed at
  10 minutes. The default is now location-aware: 600 s for hosted providers
  and 3600 s for LAN/local models (`local:`, `llamaswap:`, families
  `lmstudio-local`/`llamaswap`). Applies to `openai-call`, `interact`,
  `queue submit`, `queue batch` and the queue worker fallback; an explicit
  `--timeout` always wins. `interact` and `queue batch` no longer forward
  the old 600 s/900 s parser defaults when the caller did not ask for one.

## v0.14.28 — 2026-12-24
### Fixed
- Queue job ids are validated before they are joined into the queue directory.
  `queue get --id ../../usage` (and other queue commands) could read any JSON
  file next to the state directory, and a crafted id in a job record could
  write outside it; ids must now match `[A-Za-z0-9][A-Za-z0-9._-]{0,63}` and
  contain no `..`. Invalid ids surface as the normal `queue_not_found` error,
  and orphan-inbox trimming treats a bad id as an orphan instead of raising.

## v0.14.27 — 2026-12-24
### Fixed
- Session-managed token accounting: `authorize` now books the request into the
  caller's workspace (`by_ws`), and `log --tokens-only` classifies the model
  into `by_class` and stamps the rolling `token_times` window. Previously a
  turn could show tokens with zero requests per workspace and per class, and
  the bounded per-class daily/minute token windows undercounted every
  session-managed call.
- `log --family copilot` is accepted (it was rejected as `unknown_family` when
  the app logged a Copilot turn that had no lease); `copilot` is priced at $0
  (included in the GitHub subscription) instead of unpriced.
- `settle_success` replaces the admission-time input estimate in
  `token_times` with the provider's actual prompt tokens, so the TPM window
  counts what was really sent.
- `status` reports real limits only for families with a configured quota entry
  (`quota_configured`, `tpd_input`, `input_percent`) and stops inventing a
  generic 20-requests/day allowance for `copilot`/`open-net`.
- Shared `resolve_model_class` for `authorize` and `log`, so both halves of a
  session-managed turn classify a model identically.

## v0.14.26 — 2026-12-24
### Fixed
- Rolling minute/hour windows on a family that mixes exempt and bounded
  classes (`lmstudio-local`: on-device models plus LM Link peers) now use
  per-class call/token timestamps. Previously the exempt class's *daily*
  request count was subtracted from the windowed family stamps, which could
  cancel a bounded LM Link peer's recent calls (undercounting the rate limit),
  while exempt tokens still counted toward the family's token window.
- `record_call` and `prune_call_times` maintain the per-class timestamps;
  legacy buckets without them keep the old fallback.

## v0.14.25 — 2026-12-23
### Added
- Layered admission bounds: `daily_requests`, `hourly_requests`,
  `requests_per_minute`, `daily_tokens` and `tokens_per_minute` now apply to
  each provider family's own bounded usage (per-family envelopes), so one
  family's burn cannot lock out the others; `monthly_spend_usd` remains a
  shared wallet cap.
- Rolling `requests_per_minute` (30) and `tokens_per_minute` (100000) windows
  in `bounds_snapshot`, with `retry_after_s` on refusal.
- Duplicate-request loop guard: `duplicate_limit` (3) identical payloads per
  `duplicate_window_s` (120) per family, refused as `loop_guard` before any
  provider I/O. Fingerprints are opaque hashes stored in `usage.json`
  (`recent_requests`); `duplicate_limit: 0` disables the guard; local/LAN
  remain exempt.
- `bounds` reports the new caps and per-family hour/minute usage.

## v0.14.24 — 2026-12-23
### Added
- `authorize` grants a lease for the hosted `copilot` family without a static
  registry row (Copilot's model catalog is fetched per GitHub account by the
  app), under the standard hosted bounds. Every other unknown model still
  fails closed with `unknown_model`.

## v0.14.23 — 2026-12-23
### Fixed
- Mobile queue jobs resolve the 700-token hosted-provider cap at execution
  time instead of materializing it at `interact` time. A hosted-to-LAN
  autoswitch or fallback (`lmstudio-local`, `llamaswap`) therefore runs
  uncapped; an explicit `--max-output-tokens` still wins on every provider.
- Queue workers receive `--mobile` for mobile jobs, so the terse instruction is
  added exactly once at execution time for both `interact` and direct
  `queue submit --mobile` jobs.
- The Swift open-network client no longer injects the desktop 4096-token
  default while mobile mode is enabled; the dispatcher applies its hosted-only
  700-token cap and leaves LAN/local routes uncapped.
- `openai-call` no longer widens a caller-specified, body-file, or
  mobile-default `max_tokens` during the empty-reply reasoning retry.
- `stream` reports `cloud:`/`local:` session-managed models and `open:` models
  with the same clear errors as `call`, and includes `idempotency.json` in its
  corrupt-state fail-closed check.
- `_auto_review_slot` reads a slot's holder pid with a context manager so the
  file descriptor is closed on every attempt.

## v0.14.22 — 2026-12-22
### Fixed
- Corrupt non-UTF8 state is quarantined instead of raising a traceback, and
  unreadable state (`OSError`) fails closed with a warning instead of crashing
  every command that touches shared state.
- RFC 3339 `Z` timestamps parse on Python 3.9 for retention and purge.
- Delivered-handoff retries copy their payload files, fail cleanly on a copy
  error without leaving a partial clone, and reset stale cancel owner/note
  fields.
- `interact --prompt-file` keeps the mobile instruction when `--mobile` is set.

## v0.14.21 — 2026-12-20
### Fixed
- **The queue inbox no longer drops completions under pressure.** Trimming now
  removes a hint only when its job record is gone (read rows immediately, unread
  after an hour so an in-flight save is not raced), caps read rows, keeps unread
  rows, and coalesces overflow into one `truncated: N` row.
- **Terminal jobs and prompt bodies are retained.** The runner applies retention
  at startup: terminal jobs older than 14 days or beyond 2000 records, with
  bodies, then trims the inbox. `COWCAT_AI_QUEUE_RETENTION_DAYS` and
  `COWCAT_AI_QUEUE_MAX_JOBS` override the limits; failures never block a start.

## v0.14.20 — 2026-12-20
### Security
- `cmd_auto_review` validates `COWCAT_AI_AUTO_REVIEW_SLOT` with
  `_auto_review_slot_is_ours` (a `slot-*` file inside the slot directory) before
  unlinking it, closing an arbitrary-file-delete primitive reachable through the
  environment.
- `_AUTO_REVIEW_SLOT_DIR` is created/forced to 0700.
- `_pid_alive` rejects 0, negative and out-of-range values before `os.kill`, so a
  crafted slot file cannot probe a process group.

## v0.14.19 — 2026-12-20
### Fixed
- `registry_with_local` attributes a registry "local" entry to the link device
  that actually serves its api_model (device_id + `privacy: cloud`, class
  `lmstudio-cloud`) and drops it when that device is not connected, instead of
  letting the local entry win the dedupe and masquerade as on-device hardware.

## v0.14.18 — 2026-12-20
### Fixed
- `model_class` maps an LM Link device model to `lmstudio-cloud` (a relay can
  cross the internet), and `local_inventory_entries` gives it `privacy: cloud`
  instead of `remote`/`lan`.
- `prune_inactive_link_models` drops link-device models whose peer is not
  connected, on every registry read; the device id comes from the entry id
  (`local:<device>:<model>`) because `entry["device"]` is only a display name.
  `COWCAT_AI_LOCAL_INVENTORY_FIXTURE` keeps the historical view for tests.

## v0.14.17 — 2026-12-20
### Fixed
- `sync_llamaswap_inventory` performed the per-server HTTP catalogue scan while
  holding `_LLAMASWAP_SYNC_LOCK` (up to 5 s per server). The scan now runs before
  the lock and only the overlay read-merge-write is serialized.

## v0.14.16 — 2026-12-20
### Added
- `_llamaswap_model_concurrency` reads `llamaswap.model_concurrency` from the node
  config (`{api_model: slots}` or full model ids) and applies it to the overlay
  entry's `max_concurrency` (clamped 1..16). The overlay previously hardcoded 1,
  so llama.cpp slots started with `--parallel N` were unreachable by the queue.

## v0.14.15 — 2026-12-20
### Fixed
- `_auto_review_launch` is bounded: one detached reviewer per finished job was
  unbounded fan-out, so a burst of successes spawned a reviewer each, every one
  calling a model. Slots are exclusive files holding the reviewer pid
  (`COWCAT_AI_AUTO_REVIEW_MAX`, default 2), stale slots are reclaimed, and the
  reviewer deletes its slot on exit. Gated after the full-app review.
- `queue retry` resets `capacity_retries` (both the in-place and the cloned
  handoff path), so a retried job is not punished for capacity waits it already
  spent.
- `_ssh_peer_exec` rejects peer aliases that start with `-` or contain
  whitespace and inserts `--`, so an ssh alias can never be parsed as an option.
- `cache_path` validates the key (`[A-Za-z0-9_-]{8,96}`) instead of concatenating
  it into a path.
- `_WORKER_ENV_KEYS` no longer forwards `PYTHONPATH`/`PYTHONHOME` to node workers.

## v0.14.14 — 2026-12-20
### Fixed
- **Cross-workspace queue mutation.** `queue cancel`, `queue retry` and
  `queue purge` accepted any job id, so any agent on the shared node could stop
  another workspace's jobs. `_queue_assert_owner` now requires the caller's
  workspace to match the job's, exits 3 `queue_not_owner` with `owner`/`caller`
  in the envelope, and appends a "refused <action> by workspace" event to the
  job so the attempt is auditable. `--force` / `COWCAT_AI_OPERATOR=1` is the
  operator override; accepted cancels record `cancel_requested_by`.

## v0.14.13 — 2026-12-20
### Changed
- `queue worker timeout after Ns` is now the familiar
  `{"error": "worker_timeout", "code": 1, "detail": ...}` envelope, so a job's
  failure can be classified without string matching. Retry/autoswitch behavior
  is unchanged.

## v0.14.12 — 2026-12-20
### Fixed
- `call` (Gemini) treated an empty candidate as success: a thinking model that
  stopped on `MAX_TOKENS` before emitting text produced a `succeeded` job with
  no content. `_empty_reply_kind` now classifies it (`truncated` when it hit the
  output limit, `empty_reply` otherwise), settles the reservation as failed and
  exits 1 so the queue retries or autoswitches. Matches the OpenAI path.

## v0.14.11 — 2026-12-20
### Added
- `--attach-runner` (and `COWCAT_AI_RUNNER_ATTACHED=1`) on `queue submit`,
  `queue retry` and `interact`: `_queue_ensure_runner` spawns the runner in the
  caller's session instead of detaching, because macOS drops Local Network
  access for a runner reparented to launchd. `queue submit` reports
  `runner_attached` and warns when a detached runner will fail LAN work over to
  WAN models.

## v0.14.10 — 2026-12-20
### Fixed
- **Inventory retention.** `sync_llamaswap_inventory` used to replace the
  overlay with whatever answered during that sync. A single unreachable server
  emptied the LAN inventory, `dispatch` then returned no LAN candidates and
  queued jobs failed with `unknown_model`. Servers that cannot be catalogued
  now keep their last known entries (`_llamaswap_inventory_scan` reports them),
  a total outage never wipes the overlay, a server removed from config does
  drop its entries on an explicit `--force` sync, an unreadable/partial config
  never wipes it (`_llamaswap_config_readable`), and `llamaswap sync` prints
  `(stale: ...)`.
- **Reachability is not capacity.** `_is_capacity_error` no longer matches
  `unreachable`; `_is_unreachable_error` classifies ENETUNREACH, EHOSTUNREACH,
  connection-refused and DNS failures. Those get `_UNREACHABLE_WAITS` (2) short
  retries and then a normal attempt failure so autoswitch rotates the job,
  instead of 60 capacity backoffs hiding the outage.
- **Context honesty.** `openai-call` warns when prompt tokens exceed the
  registry context for the model, and a provider rejection that names a context
  overflow is reported as `context_exceeded` instead of a generic `http_400`.
  (Noted in 0.14.11: llama-swap does enforce the limit. The jobs that looked
  like a 16k model accepting 37k tokens had been autoswitched to a 98k model.)

## v0.14.9 — **2026-12-20**
### Fixed
- `_manifest_prompt` scopes model naming to actual handoffs, tells the model to
  answer direct questions directly, forbids routing/model/policy talk for
  undelegated work, and forbids printing dispatcher JSON or tool syntax as
  text. Fixes models that echoed a fake `{"tasks":[...]}` call or discussed
  model choice instead of answering.

## v0.14.8 — **2026-12-20**
### Fixed
- `_lan_peer_sanitize_snapshot` round-trips the capped snapshot through
  `json.dumps(..., allow_nan=False)` and refuses it on `TypeError`/`ValueError`,
  so a truncated peer record that cannot be decoded is never persisted.
- llama-swap vision models are no longer gated out of `--needs vision` tasks.
  llama-swap frequently reports a null `architecture`/`input_modalities` even for
  genuine VLMs, so `"image" in modalities` alone marked real vision models as
  non-vision. `llamaswap_inventory_entries` now also treats a curated `vision`
  strength (name inference / `_LLAMASWAP_META`) as vision-capable, and
  `gemma-4-26b-vision` is added to `_LLAMASWAP_META`. Covered by
  `test_llamaswap_vision_survives_null_architecture`.

## v0.14.7 — **2026-12-20**
### Fixed
- Signal deaths (negative exit codes) are retryable transport failures. A
  runner restart or supervisor kill no longer marks the in-flight job failed;
  it requeues with the normal backoff.

## v0.14.6 — **2026-12-20**
### Added
- `_capacity_key` reads `llamaswap.servers[].max_concurrency` from
  `config.json`, so a server with more llama.cpp slots (or a second instance)
  can accept that many concurrent jobs. The default stays one slot per server,
  and the registry `max_concurrency` remains the per-model fallback.

## v0.14.5 — **2026-12-20**
### Added
- **Capacity-aware queue.** `_queue_claim` respects per-model
  `max_concurrency` (four by default for LM Studio, one for other providers)
  and groups every model on one llama-swap server into a single slot. Batches
  of payloads no longer exceed what a server can accept.
- **`queue batch --payload-dir`** with repeatable `--model`: the dispatcher
  fans a payload directory out across models itself.
- A capacity wait (busy, loading, unreachable, 503) requeues with jittered
  backoff and does not consume an attempt; after 60 waits it reverts to the
  normal retry path. New `capacity_retries` field and events.

## v0.14.4 — **2026-12-20**
### Fixed
- **Ledger:** `load_state` no longer prunes days, so `bounds.monthly_spend_usd`
  (and `cost --days N`) see the calendar month instead of a rolling week.
- **Admission:** quota and configured bounds are evaluated before a reservation
  is written; a refusal can no longer leave a pending reservation that settles
  as unknown and burns an RPD slot. `authorize` checks and books under one lock.
- **Gates:** embeddings enforce the shared paid toggle. LM Studio Cloud and
  open-network paid models answer to that toggle, not to Gemini's
  `billing_active`/approval-poll controls.
- **Security:** `openai-call` uses the no-redirect opener for every provider, so
  a llama-swap bearer key cannot be replayed to a redirect target.
- **Routing:** blacklist matching is canonical (`models/` insensitive) in
  `dispatch` and the manifest; `_registry_model` resolves `api_model`;
  llama-swap size classes use number boundaries (13B is not "lite"); the
  manifest reports `daily_token_quota_exhausted`; `interact` fails closed when a
  private domain cannot be verified; malformed prices are treated as unknown
  instead of crashing `dispatch`.
- **Queue:** a retried job copies its prompt/body files (purging the original no
  longer breaks it); an unreadable or naive `run_after` is never claimed early.
- **Peers/review:** snapshots drop LM Link `device` names; auto-review compares
  the trailing model identity so the same weights under another device prefix
  cannot grade themselves; `lms link status` at startup uses a 4 s budget.


## v0.14.3 — **2026-12-20**
### Added
- **Autoswitch on model errors.** A retryable failure no longer re-runs the
  model that just failed after a backoff: the runner re-dispatches the same
  payload to the next most suitable model and continues at once. Selection is
  the remaining ranked chain, then a fresh `dispatch --exclude <tried>` using
  the job's recorded task/complexity/policy/needs/risk, so current circuits,
  quotas and loaded models decide the replacement. Jobs carry
  `tried_models`/`autoswitches` and an `autoswitch` event; `max_attempts`
  bounds the sequence. `queue submit` now stamps `privacy` (validated against
  the domain), and every switch re-checks it, so a `this-device`/sensitive job
  can never move to WAN. Opt out with `--no-autoswitch` or
  `COWCAT_AI_AUTOSWITCH=0`.

## v0.14.2 — **2026-12-20**
### Changed
- **Vendor-neutral execution contract.** `dispatch` now returns
  `execution: gemini-call|openai-compatible` plus a `transport` object naming
  the subcommand (`call` / `openai-call`) and endpoint (`lmstudio`, `llamaswap`,
  `open-net`), and every dispatched model reports `router_callable: true`. The
  old `openai-call` label and the "primary executes through the LM Studio OpenAI
  adapter" warning implied that non-Gemini models could only run through LM
  Studio; `openai-call` resolves its endpoint per model from the registry, so
  llama-swap and open-network models never touch LM Studio. The capability
  manifest's `gateway` block now lists execution commands rather than
  vendor-labelled paths, and SKILL.md / API.md match.

## v0.14.1 — 2026-12-20
### Changed
- **Leaner silent reviews.** The automatic post-job review prompt and answer
  excerpts cap at 4,000 characters each instead of 6,000, roughly halving the
  review tokens per job while keeping enough context to grade. Selection,
  privacy rules, silence and idempotence are unchanged.

## v0.14.0 — 2026-12-20
### Added
- **Silent post-job reviews (hardcoded).** Every queue job that finishes with
  an answer is graded 1-5 by a separate free chat model in a detached
  background process, and the rating is recorded in `state/evals.json` (the
  same feedback store dispatch scores from, and LAN peers share as reviews).
  The reviewer is never the judged model or the primary conversation model;
  self-hosted on-device/LAN models are preferred, and when the judged job ran
  on this machine or the LAN (or was sensitive) the reviewer must be local/LAN
  too. The review creates no queue job, no inbox notification and never touches
  the job record: the user is never notified. `COWCAT_AI_AUTO_REVIEW=0` is a
  break-glass off switch (tests/checkouts never spawn it); internal command
  `auto-review --id JOB`.

## v0.13.0 — 2026-12-19
### Added
- **LAN dispatcher node sharing (`peers`).** `router.py peers
  status|sync|snapshot|ingest|watch` shares sanitized model inventory,
  statistics (usage totals, decayed fitness, queue counts) and reviews
  (ratings/outcomes) between dispatcher nodes on the LAN, in the background.
- Transport is **SSH remote-exec only** (stdin JSON / stdout JSON); no
  dispatcher port is bound. Targets are LAN-only by construction: LAN-only name
  or private literal, resolved to a LAN address, pinned with `HostName=` and
  `ProxyCommand=none` / `ProxyJump=none` / forwarding disabled; WAN hostnames
  are refused before any name lookup.
- Snapshots are allowlist-sanitized on both send and receive; received
  snapshots live in `state/lan_peers.json` and never mutate local registry,
  inventory, usage, evals or routing. Config `lan_peers` + `COWCAT_AI_LAN_PEERS=0`.
- `status --json` carries `lan_peers`; the background watcher auto-starts from
  the installed app home (never from a checkout/test home) and backs off failed
  hosts for 15 minutes.
### Changed
- `fitness_stats` computation factored into `_fitness_stats_entry` (same results).

## v0.12.1 — 2026-12-19
### Added
- **Per-provider classes.** `model_class()` returns `local`, `lan`, `gemini`,
  `lmstudio-cloud`, or the open-network endpoint id (`huggingface`,
  `openrouter`, `nvidia`, `groq`, …). HF is no longer singled out as `hf` and
  other endpoints are no longer pooled as `provider`. Legacy `this-mac` usage
  remains recognised as the local class.
- **Uniform `connector-status` schema 2.** A `providers` array reports the same
  fields (`id`, `name`, `class`, `kind`, `configured`, `has_key`, `enabled`,
  `probe`, `models`, `available`) for Local, LAN, Gemini, LM Studio Cloud and
  every open-network endpoint; the old aggregate keys stay for compatibility.
- `list --provider` accepts a provider family or a provider class
  (`huggingface`, `openrouter`, `gemini`, …); `log --class` accepts any
  provider class.
### Changed
- Hosted providers share one default dispatch rank; model score decides
  between them.
- Queue worker environments forward open-network `key_env` variables and
  `COWCAT_AI_ENABLE_OPEN_NET`, matching the Gemini and llama-swap key paths.
### Fixed
- HF/open-network model counts in `connector-status` were always 0; they now
  count the registry's selectable models per endpoint.

## v0.12.0 — 2026-12-19
### Added
- **Sensitive mode (`COWCAT_AI_SENSITIVE=1`).** A hard privacy boundary set by
  cowcat.ai’s top-bar Sensitive button. It admits on-device models
  (`lmstudio-local`, `privacy: local`) and **fully LAN-only** llama-swap
  servers (every configured URL loopback, private-range, or
  `.local`/`.lan`/`.home.arpa`); everything WAN — Gemini, LM Studio Cloud,
  open-network, public endpoints, LM Link peers (relay-capable), and llama-swap
  servers with any tunnel/public URL — fails with `privacy_domain` (exit 6) and
  is never contacted. `dispatch` clamps to trusted-LAN regardless of
  `--privacy` (explicit `--privacy this-device`, `--private-only`, or
  `--policy private` stays stricter) and adds a warning when the primary is on
  the LAN. `interact` validates `--model` the same way; `queue submit` validates
  the model + fallback chain, records `sensitive: true`, and workers receive
  `COWCAT_AI_SENSITIVE=1` for that job only. `llamaswap status|sync|list|load`
  operate on LAN-only servers only.
- `dispatch --json` reports `"sensitive": true|false` and a LAN warning in
  `warnings` when the primary is not on-device.
- `_host_is_lan` accepts literal loopback/RFC1918/link-local/IPv6 ULA addresses
  plus `.local`/`.lan`/`.home.arpa` names; DNS names are never resolved and
  tunnels/overlays (ngrok, Cloudflare, Tailscale 100.64/10) stay WAN.
### Fixed
- Import-time legacy home migration runs after `load_json` is defined, so a
  machine with a legacy dot-home no longer crashes every invocation.
### Tests
- `Dispatcher/tests/test_router.py` (`SensitiveModeTest`) covers trusted-LAN
  clamping, explicit private-only, refusal of cloud and LM Link models, blocked
  cloud/open-net execution, queue marking and validation, sensitive `interact`,
  and worker environment propagation.
- `Dispatcher/tests/test_llamaswap.py` (`SensitiveLlamaswapTest`) covers LAN
  host rules, LAN-in-Sensitive dispatch with warning, queue/execution of a LAN
  model, private-only exclusion, and no contact with a WAN/tunnel server.

## v0.11.1 — 2026-12-19
### Added
- **Key-aware endpoint probing for scans.** `probe-endpoint --url URL [--timeout S] [--json]` probes an OpenAI-compatible `/v1/models` and attaches the configured Bearer key when the origin matches a llama-swap server or open-network endpoint. Redirects are refused, plain `http` is limited to loopback/private hosts, and the key is never returned.
- **`scan-keys [--json]`** reports a presence-only snapshot (Gemini, llama-swap servers, open-network endpoints) with no secret values.
- **`endpoint-key --url URL [--json]`** resolves a key for the app's remote-workspace HTTP client.
### Changed
- **One-time migration from the pre-rename dot-home.** On first app launch, a keyed config and state left in the retired home are merged into `~/.cowcat.ai/dispatcher` (canonical files win; an empty canonical key yields to a legacy one) and the old folder is removed.

### Tests
- `Dispatcher/tests/test_discovery_keys.py` covers origin matching, authenticated probing, missing-key behavior, insecure/invalid URLs, secret-free snapshots, and the CLI commands.
- `HomePathTest` covers the dot-home migration (config yield, canonical state wins, old folder removed).

## v0.10.0 — 2026-12-18
### Added
- **Metadata-driven routing.** The open-net probe now stores each model's real metadata (context_length, input/output modalities, pricing, supported parameters). Ingest builds entries with real context/vision/tools/pricing and a `kind` (chat | embedding); unsupported kinds (rerank/audio/image/tts/moderation) are tagged but not routed.
- **Embeddings execution.** `router.py embed --input TEXT [--input-file F] [--model M] [--json]` posts to `/embeddings`, auto-selecting an embedding model by metadata (free -> cheaper -> larger context), `--model` override validated against `kind`. Chat paths exclude non-chat models.
- **Code-specialty routing.** Code specialists (`*-coder`, `starcoder`) carry `specialty: code` and are preferred for `task_class=code`.
- **LAN llama.cpp hosts.** Self-hosted llama.cpp/llama-swap servers register via the OpenAI-compatible family; trusted-LAN admits loopback/private-LAN hosts; llamaswap ranks alongside lmstudio-local.
### Tests
- Dispatcher/tests/test_open_embed.py (probe metadata, kind mapping, merge, embed call/parse, wrong-kind, bad-response). 212 tests; only the pre-existing SIGTERM test fails.

## v0.9.0 — 2026-12-18
### Added
- **`llamaswap` provider family.** The dispatcher can host work on one or more
  llama-swap servers (OpenAI-compatible llama.cpp front-ends, e.g. JaspurrOS) as
  a first-class routing family. The family **appears only when a server is
  configured with a resolvable API key** (config.json `llamaswap.servers` +
  `llamaswap_keys` or a per-server `key_env`).
- **Catalog + routing metadata.** `llamaswap sync` reads each server's
  `GET /v1/models` into a state overlay and registers the models
  (`llamaswap:<server>:<model>`) with context, vision/tool capabilities, and
  curated routing metadata (capability class / speed / strengths), so the router
  can pick the right model for a task. The family merges via
  `registry_with_llamaswap` and participates in `list`, `capabilities`, dispatch
  and queue fallback.
- **Hot/cold swap control.** `llamaswap status` reports each model's live load
  status; `llamaswap load <model>` force-loads a model (manual override); when
  `llamaswap.auto_swap` is true, the call path prewarms the target model right
  before dispatching to it so the job never waits on a cold load.
- **Reach resolution.** Each server may define `base_url` (LAN) and an optional
  `tunnel_base_url`; the tunnel is preferred when reachable, else LAN.
- **Swift bridge:** `DispatcherClient.llamaswapStatus()`, `syncLlamaswap()`,
  `llamaswapLoad(model:)`.
### Notes
- llama-swap unloads models only via its idle TTL (no REST unload endpoint); the
  dispatcher controls load and reflects live status but cannot force-evict.

## v0.8.2 — 2026-12-18
### Fixed
- **Open-network models were silently unroutable.** The `open_net_selectable`
  guard sat above the per-model loop, so it read a stale `m` from the previous
  provider instead of the current model; open-net was skipped in listing,
  manifest, model resolution, and dispatch whenever that stale model lacked a
  key. The guard now runs per model inside the loop, so a keyed open-net model
  resolves and routes correctly.

## v0.8.1 — 2026-12-18
### Added
- **LM Link client lifecycle.** LM Link clients are elucidated at process start
  (`lms link status`), refreshed on a 60 s TTL (and on every idle tick of the
  queue runner), snapshotted to `state/link_clients.json`, and cleared at close
  via `atexit`. `sync-local` now skips models whose peer is not connected, so a
  disconnected device no longer contributes live overlay entries.
- **`link` command.** `router.py link [--json]` examines the LM Link clients
  (per-peer status, loaded models, active count) and the remote cloud LM hosts
  (`lmstudio-cloud` models, retired count, last probe verdicts).

### Fixed
- **`refresh --probe` no longer looks hung.** The probe phase was unbounded and used a
  45 s per-attempt timeout, so a long model list meant minutes of silence with no output
  and no way to distinguish progress from a wedged socket. It now accepts
  `--probe-budget SECONDS` (default 120, `0` = unbounded) and `--probe-timeout SECONDS`
  (default 20), prints `probe <model> -> <kind>` to stderr as it
  goes, and records unprobed models as `skipped_budget` plus a `probe_skipped` count in the
  result.
- **Probe classification no longer calls a slow model a broken one.** Socket timeouts were
  reported as the catch-all `error`, and only 503 counted as `busy`, so a busy or slow
  afternoon produced a catalog that looked mostly unusable. Timeouts now report `timeout`,
  every 5xx (`500/502/503/504`) reports `busy`, and only 4xx verdicts still read as access
  outcomes (`quota`, `not_found`, `modality`).

## v0.8.0 — 2026-12-17
### Added
- **Schedule/hold verb.** `queue submit` accepts `--schedule`
  (`run_now | run_later | at:<ISO>`) and `--run-after <ISO>`; a held/scheduled
  job is first-class (`run_after` on the record) and `_queue_claim` never claims a
  future hold early. Naive future timestamps are normalized to aware.
- **Explicit privacy domains.** `this-device | trusted-LAN | wan-allowed` via
  `--privacy`, with `--private-only` as a legacy alias. On-device routing
  (`this-device`/`trusted-LAN`) now requires a model that is actually installed
  locally — provider `lmstudio-local` **and** `privacy: local` on the registry
  entry — so a remote/LM-Link member of `lmstudio-local` is no longer admitted.
  `interact --model` cannot bypass a privacy domain; `--policy private` forces
  `this-device`.
- **Priority cost-ladder override** on job submission, hard-gated against
  billing/quota/primary/`run_after` misuse.
- **Large `interact` payloads** via `--prompt-stdin` or a prompt file (never argv);
  the mobile path keeps its instruction; an oversized `--task` in the no-model
  path fails cleanly (`task_too_large`).

### Changed
- Schedule resolution now happens before any payload file is written (no orphan
  body files).
- Test harness is non-inflating (235 → 155 tests, ~280s → ~127s).

## v0.7.0 — 2026-12-17
### Added
- **Controller v1: handoffs with claim/ack delivery.** `interact` and
  `queue submit` accept `--delivery notify|inject|push` and `--controller ID`;
  submissions carry a handoff envelope on the job record (the single canonical
  state): immutable `requested_delivery`, independent `delivery_state`
  (`waiting → ready → claimed → delivered`), `delivered_via`, event log.
- `available_deliveries()` reports the live mode set from app consumer flags
  (`COWCAT_AI_DELIVERY_INJECT`, `COWCAT_AI_PUSH_WATCH`); an unavailable mode falls
  back to `notify` with a recorded `fallback` event. Idle-vs-busy is a
  delivery-time decision, never an admission filter.
- `queue claim` / `queue ack`: core-owned delivery protocol — atomic claim with
  token + lease (default 120 s), controller-scoped, idempotent delivered-skip;
  exactly-once durable insertion into a conversation when combined with the
  app-side delivery log. Failure kinds: `claim_conflict`,
  `controller_mismatch`, `not_claimable`, `claim_expired` (all exit 3).
- Delivery recovery scan at runner startup and on every inbox read: missing
  inbox hints are rebuilt from canonical terminal jobs; corrupt job files fail
  closed (warn + skip, never reset to undelivered); expired claims count as
  ready-equivalent.
- Controller-scoped queue idempotency: the same key under a different
  controller is a separate handoff. `queue submit` now refuses the primary
  conversation model — and the primary as a fallback (exit 1 `primary_model`).

### Changed
- Every terminal transition (success, failure, cancellation, runner-restart
  exhaustion) sets `delivery_state=ready` in the same job save; restart
  exhaustion no longer bypasses the inbox hint.
- App side: notifications are claim-gated instead of mark-read-gated (the old
  flow could lose a notice on crash/Stop/session switch); controller identity
  is `<workspace>/<session>` so completions land in one conversation, never
  merely one workspace; batch `tasks[]` items accept `{prompt, delivery}`
  objects with per-item error lines and an overall-deadline batch wait.

### Verified
- 20 new dispatcher tests (envelope + availability fallbacks, terminal
  transitions incl. restart exhaustion, claim/ack races + lease expiry,
  recovery scan + corrupt fail-closed, controller-scoped idempotency, primary
  refusal, duplicate gate); Swift offline dispatcher checks grew from 4 to 26
  (identity sanitization, delivery-log prune, notification classification,
  batch decoding, overall-deadline waits). Full suites green.

## v0.6.11 — 2026-12-16
### Added
- Mobile mode: `COWCAT_AI_MOBILE_MODE=1` (set by the mobile chat client for every
  dispatcher call) or `--mobile` on `dispatch`, `call`, `stream`, `openai-call`
  and `interact`. Dispatch forces latency-sensitive scoring and reports
  `"mobile": true`; `call`, `stream` and `openai-call` cap output at 700 tokens
  unless the caller sets a budget, and add one terse-reply instruction to the
  system prompt; `interact` applies both. Desktop behaviour is unchanged.

## v0.6.10 — 2026-12-16
### Fixed
- Missing/corrupt registry reports the exact path in the failure detail;
  `registry_with_local` ignores a non-dict local provider and never appends an
  overlay model already present by id or `api_model`.
- The capability prompt (`capabilities --prompt`) is compact: protocol only
  (no per-model catalog), ~700 B vs ~4.8 KB before, paid on every request.

### Verified
- Capability-prompt budget test, missing-registry error-path test, and overlay
  dedupe test.

## v0.6.9 — 2026-12-16
### Added
- **Local inventory sync.** `lms ls` and `lms link status` feed a registry
  overlay in `state/local_inventory.json` merged by `load_registry_strict` and
  `list`, so local and LM Link models are routable without writing the
  signed bundle's `registry.json`. Entries carry id, api_model, context,
  vision/tools capabilities, privacy, device name and capability class
  (lite < 8B, strong ≥ 30B). Device-policy exclusions and non-LLM types are
  skipped; removed models are recorded as retired.
- New `sync-local [--force] [--json]`; `list` and `dispatch` auto-sync with a
  30 s throttle. Failures are non-fatal.

### Verified
- Five inventory tests plus a CLI-to-`list` end-to-end test; live run indexed
  the local Qwen3-14B and a peer's Qwen3.5-4B over LM Link, skipping a
  policy-excluded device.

## v0.6.8 — 2026-12-16
### Added
- **Wake local models before dispatch.** `dispatch`, `interact`, `queue run`,
  and `openai-call` for `local:`/`cloud:` models call `wake_local()` first: it
  probes `GET /v1/models`, runs `lms server start` when nothing answers, then
  re-probes. JIT loading does the rest on inference.
- `COWCAT_AI_WAKE_LOCAL_MODELS` (`0`/`false`/`off`/`no` disables; unset = on).
  The outcome is cached for 10 s per process and never fails a dispatch;
  `dispatch`/`interact` results carry `local_wake`.

### Verified
- Six wake tests (default, disabled values, ready, start attempt, missing lms,
  disabled no-op) plus wiring tests for dispatch and openai-call.

## v0.6.7 — 2026-12-16
### Fixed
- `QueueWatcher.__init__` leaked the directory file descriptor (and the kqueue
  object) when `kqueue()` or the initial `control()` raised: ownership was
  assigned only after setup succeeded, so teardown had nothing to close.
  Handles are now released in a `finally` block unless the watcher took them.

### Verified
- New regression test forces `select.kqueue` to raise and asserts the fd count
  is unchanged; 86 dispatcher tests green.

## v0.6.6 — 2026-12-16
### Changed
- The idle queue runner blocks on a kqueue watch of the jobs directory instead
  of polling every 0.5 s; a submit wakes it immediately. Non-macOS hosts (or an
  unwatchable directory) fall back to the bounded sleep.
- Queue workers receive a whitelisted environment: PATH/HOME/TMPDIR/locale,
  Python settings, the router's own `MODEL_ROUTER_*` settings, and provider
  overrides (`GEMINI_API_KEY`, `LMSTUDIO_BASE_URL`, `LMSTUDIO_API_KEY`).
  Unrelated variables (other tokens, proxy overrides) no longer reach workers.

### Fixed
- `queue run` handles SIGTERM/SIGINT: active workers are terminated (then
  killed after a grace period) and the runner exits 0.
- A worker orphaned by a crashed runner is stopped on the next runner start —
  only after `ps` confirms the pid is a router worker — before its job is
  requeued.

### Verified
- Six new tests (environment whitelist, orphan reaping, watcher wake/fallback,
  SIGTERM shutdown); 85 dispatcher tests green.

## v0.6.5 — 2026-12-16
### Fixed
- Reservations settle exactly once. `settle_success`, `settle_failed` and
  `settle_unknown` now ignore any reservation that is no longer `pending`, so a
  late provider success after `reconcile_stale_reservations` can no longer
  double-count usage, and a late failure can no longer release a slot that an
  ambiguous outcome deliberately kept counted.
- `save_json` fsyncs the containing directory after `os.replace`, so a power
  loss cannot leave an atomically renamed state file unlinked on APFS.

### Verified
- Three new regression tests (SettlementIdempotencyTest); 78 dispatcher tests
  green.

## v0.6.4 — 2026-12-16
### Changed
- Device-policy env override renamed to `COWCAT_AI_DEVICE_POLICY`; the legacy
  `PRE_RENAME_DEVICE_POLICY` name is still accepted.
- Docs, comments and the dispatch protocol header now say cowcat.ai instead of
  the former project codename.

## v0.6.3 — 2026-12-16
### Fixed
- **One canonical support folder.** Inside an app the dispatcher used
  `Application Support/pre-rename/dispatcher` while the app's Swift code
  (device policy, key migration, the rename migration) used `cowcat.ai`. After
  the rename that split the ledger, queue, dispatch log, fitness and circuit
  state in two and reset the Gemini quota counters the dispatcher uses to
  refuse over-budget calls. Everything now uses `cowcat.ai`, and the pre-rename
  folder is merged once — missing files only; canonical history wins — then
  archived rather than deleted.
- **The device policy is read from the folder the app writes**, so exclusions
  configured in the app actually reach `dispatch`.
- **`key clear` is durable.** The legacy skill-copy config is adopted only on
  the very first run, so a cleared key is not resurrected on the next launch.
- **`MODEL_ROUTER_HOME` is inert for machine-wide state.** An override (or a
  test) no longer triggers the app-folder merge or the device-policy move.
- **The app home is 0700 and the adopted legacy config is moved aside**
  (`config.json.imported`), so a stale skill copy can never restore a key.
- **State files are created 0600 from the first byte.** The temp file used by
  `save_json` no longer exists at the process umask before `fchmod` runs.
- **Child processes never write bytecode into a signed bundle.** `main()` sets
  `PYTHONDONTWRITEBYTECODE=1`, covering the queue runner and `interact`.
- **Truncated replies are labelled.** A non-empty reply that stopped at
  `max_output_tokens` / `MAX_TOKENS` returns `truncated: true` plus a warning
  instead of an unqualified success. The queue copies the flag onto the job.
### Added
- `router.py key status|set|clear`: the dispatcher owns the Gemini key in its
  0600 `config.json`. `set` reads stdin (never argv), never echoes the value,
  and takes the same lock as the paid toggle. This lets the app stop reading
  the login Keychain, which macOS re-prompts for after every ad-hoc rebuild.

## v0.6.2 — 2026-12-15
### Added
- API keys may live in the login Keychain (checked after the environment and
  before config.json); the app passes the key it owns via GEMINI_API_KEY.
### Security
- Queue prompt bodies, lock files and runner logs are repaired to 0600 on
  every run, covering files written by builds that predate `_write_private`.

## v0.6.0 — 2026-12-15
### Changed
- **The primary interaction model owns the conversation.** The app exports
  `MODEL_ROUTER_PRIMARY_MODEL`; `dispatch` rejects that model as "primary
  conversation model" so delegated subtasks never bounce back to the model the
  user is talking to. The dispatcher is now strictly a delegation backend.
- SKILL documents the contract: Single mode = the primary model executes
  everything (dispatcher tools unavailable); Dispatch mode = the primary model
  splits the task and submits subtasks, which the queue runner executes
  concurrently (ThreadPoolExecutor, `--workers`).
- New test: dispatch honours the primary-model exclusion.

## v0.5.6 — 2026-12-15
### Fixed
- Dispatch no longer selects LM Studio models when the local server is not
  answering: one cached `/v1/models` probe per run marks them
  "LM Studio offline" and the waterfall continues (live: primary moves to
  gemini-3.1-flash-lite with gemma fallbacks while LM Studio is down).
- App-side failover (0.28.6): router `local:` ids embed the indexed model path
  while the catalog keys models by modelKey, so the local pick never matched
  and the app silently fell back to the old Gemini model even when it was
  token-exhausted. Local ids now resolve to a usable LM Studio model id, and a
  dispatcher pick that fails before producing text is retried once with the
  dispatcher's next candidate.
- New selftest `--dispatch-catalog-test` covers router-id resolution
  (path ids, device-prefixed ids, modelKey ids, gemini ids).

## v0.5.5 — 2026-12-15
### Changed
- Quota warnings are short and human: daily exhaustion now reads
  "Tokens exhausted until Dec 16, 12:00 AM PT" (request-limit and rate-limit
  messages shortened the same way). Exact usage numbers stay in the ledger;
  the message is sized for the app's status strip. The app also renders that
  strip at 12 pt instead of shrinking long text to ~7 pt.

## v0.5.4 — 2026-12-15
### Fixed
- **Daily input-token budgets are now enforced.** Gemini's free tier also caps
  input tokens per day (1,000,000 for the flash families), which the dispatcher
  did not track: four large review calls consumed the whole flash budget and
  every later call surfaced a provider 429 ("token limit") to the app.
  `check_quota` now refuses before the network call with a precise message
  (used+requested > limit, reset time, suggested route), and dispatch skips
  families whose daily request or token budget is spent, falling through the
  waterfall to flash-lite, gemma or local models instead.
- Registry quota limits gain `tpd_input` (1M) and `tpm_input` (250K) for both
  flash families, matching the observed provider limits.

## v0.5.3 — 2026-12-15
### Changed
- Default candidate order now prefers models that are locally available
  through LM Studio (this Mac and linked devices), then LM Studio cloud, then
  open networks, then Gemini; the free-before-paid ladder still applies first,
  and score breaks ties. Locally served models are the default choice for
  everyday work, with remote free models as fallbacks.

## v0.5.2 — 2026-12-15
### Security
- Key-bearing open-network requests now refuse redirects: urllib copies request
  headers on redirect, which would forward a bearer token to another host.
  Probes classify 3xx as `redirect`; chat calls fail instead of following.
- Open-network endpoints must be https (plain http only for loopback/tests),
  enforced at probe and call time (`insecure_url`).
- Queue prompt/body files are written 0600 and state/queue directories are
  chmod 0700, so prompt text is never world-readable.

## v0.5.1 — 2026-12-15
### Added
- **Shared paid-model toggle (default off).** One machine-local setting in
  `config.json` (0600) governs every pre-rename instance: the Router Dashboard
  switch, `router.py paid enable|disable|status`. While off, paid/gated models
  are rejected (`paid disabled`), hidden from `list` unless `--all`, marked
  `paid_disabled` in capabilities, and refused by `call`, `openai-call`, and the
  queue; `gate_check` fails closed with a clear message.
- **Priority ladder made explicit:** free → free-complex → paid → paid-complex.
  Candidate ranking now sorts free models ahead of paid ones before score, so
  complexity changes the capability floor but never the tier order.
- **Paid usage always reported:** `call` and `openai-call` JSON include
  `tokens_in`, `tokens_out`, `paid`, `cost_usd`, and `notional_usd`; queue
  results pass them through.
### Fixed
- `refresh --update-registry` without `--probe` could resurrect listed-but-dead
  Gemini models; probes now treat 429 as transient for ordinary free models
  (kept selectable, note recorded) and structural only for premium models.
- Registry re-reconciled: gemini-2.5-pro/flash/flash-lite and gemini-4-argon
  retired again (listed but 404 for this key).
- `status --json` now includes `paid_enabled`.

## v0.5.0 — 2026-12-15
### Added
- **Open-network discovery.** `probe-open-net` checks OpenAI-compatible public
  endpoints (OpenRouter, Groq, Cerebras, Together, Mistral, Hugging Face,
  NVIDIA NIM, GitHub Models — configurable in `registry.open_networks`) with one
  free `/models` GET each: no generation, no tokens, ~1 s total. Reachable
  endpoints with a configured key (env var or local `open_net_keys`) contribute
  chat models to a new `open-net` provider (`open:<endpoint>:<model>`), usable by
  `list`, `dispatch`, the queue, and `openai-call` with the endpoint's own base
  URL and bearer key. Keyless endpoints are reported but never made selectable.
- **Stale cloud-ID detection.** `refresh --probe-cloud` sends a 1-token call per
  `lmstudio-cloud` entry through the local server and, with `--update-registry`,
  retires IDs the server reports as `model_not_found`.
- **Dispatch transparency.** Every dispatch says where and why: `queue submit`
  gains a `dispatch` block (`model`, `why`, `fallbacks`, `provider`) and
  `--dispatch-why`; `interact` returns `why` next to the chosen model.
- Tests: open-network probe classification (ok/auth/http/unreachable), merge
  eligibility and idempotency, keyless-endpoint exclusion, open-net catalog
  listing, dispatch transparency, and cloud-ID probe classification.

## v0.4.1 — 2026-12-15
### Added
- `refresh --update-registry` reconciles `registry.json` with the live Gemini
  catalog: adds newly served chat models (family/tier/capability inferred, or
  supplied by `--assist-model auto`), retires models the API no longer serves
  into a `retired` list, and records the change date. `refresh --probe` makes
  one minimal live call per eligible model and classifies access
  (ok/quota/not_found/busy/modality); probes are cached in state. `--dry-run`
  reports the diff without writing.
- Model assistance for new entries: the chosen active model returns strict
  JSON that is validated field-by-field against a whitelist; invalid or
  hallucinated entries are ignored and deterministic defaults remain.
- Tests: registry-sync suite (eligibility filters, family heuristics,
  merge/retire, probe-driven retirement, dry-run, assist-model selection).

## v0.4.0 — 2026-12-15
### Added
- **Automatic fitness telemetry.** The queue worker records every outcome —
  success/failure, latency, empty and truncated completions, retries, cost —
  per (model, task class) in `state/fitness.json`, exponentially decayed with a
  7-day half-life. Routing no longer depends on someone remembering to call
  `feedback`; the queue itself is the sensor.
- **Observed-outcome selection terms.** Dispatch now penalises models that
  fail, return empty content, or truncate on that kind of work, weights p95
  latency, and adds a UCB-style exploration bonus for under-sampled models so a
  new model is tried rather than starved.
- **Load-aware selection.** Candidates carry live `queue_load`; models at their
  concurrency ceiling are pushed down the ranking instead of being handed work
  they cannot start.
- Dispatch candidates expose `observed` and `queue_load` so every choice is
  explainable from the response alone.
- `docs/DESIGN-model-intelligence.md` — capability/limitation model, discovery
  and reconciliation, deterministic selection, and the LAN coordination plan.
### Changed
- Selection remains deterministic: no model ranks other models.
- Regression suite expanded to 35 tests.

## v0.3.1 — 2026-12-15
### Fixed
- `openai-call` no longer reports a zero-length completion as success. A model
  that stops at `max_output_tokens` during reasoning emits no content, which the
  queue previously recorded as `succeeded` with an empty reply — indistinguishable
  from a real answer to the issuing model. Empty content now fails with a
  retryable `empty_reply`/`truncated` error so fallback rotation engages.
### Added
- Bounded budget recovery: when a completion is truncated before producing any
  content, the adapter re-issues once or twice with a wider `max_tokens`
  (doubling, capped at 8192) before failing. Verified live against LM Studio:
  a 40-token cap that previously returned `""` now returns real content.
- `openai-call` success envelopes include `finish_reason`.
- `interact` responses include `status` alongside `state`, so callers use one
  lifecycle vocabulary across interact and queue commands.
- Regression suite expanded to 31 tests.

## v0.3.0 — 2026-12-15
### Added
- Async interaction broker: `interact` dispatches and enqueues external-model
  work and returns an interaction id immediately.
- OpenAI-compatible LM Studio cloud/local adapter (`openai-call`); queue jobs now
  execute both Gemini and LM Studio models.
- Durable job `events`, `queue updates`, `queue watch`, and per-workspace
  completion notifications in `queue inbox`.
- Dispatcher capability prompt now documents the async interaction protocol.
### Changed
- Queue submit accepts all registry providers and rotates provider/family when
  fallback models cross provider boundaries.
- Regression suite expanded to 28 tests.

## v0.2.1 — 2026-12-15
### Fixed
- Dispatch candidates now declare `execution`, `router_callable`, and
  `capability_class`; `--callable-only` excludes session-managed models and
  session-managed primaries produce explicit warnings. `call` explains that
  cloud/local ids require a Bionic session.
- High-complexity code/research/vision tasks enforce a `standard` capability
  floor; lite models require `--allow-lite-high`. Free-tier high-complexity
  primary choices emit a quality warning.
- Feedback and quality aggregation are task-class aware (`feedback
  --task-class`), so a model's code-review failures no longer hide behind its
  global average.
- `log --session <project>/<session>` estimates input/output token deltas from
  the Bionic session store, with explicit token overrides.
- Documented Bionic session introspection: `wait_for_session` timeout,
  `read_session` truncation, and `read_message --offset/--project`.
### Changed
- Device exclusions are now machine-local configuration: the dispatcher merges
  `registry.policy.excluded_devices` with the shared pre-rename device policy
  file (`~/Library/Application Support/pre-rename/device-policy.json`) used by
  the app. Exclusion rules carry an `identifier` (matched against local model
  IDs) and a case-insensitive `name_pattern`; missing or corrupt policy files
  fall back to registry defaults without crashing.
- Registry no longer hardcodes deployment-specific device names; local model
  entries identify their source device only through the ID segment.
- Regression suite expanded to 26 tests.

## v0.2.0 — 2026-12-15
### Added
- Durable multi-worker request queue: `queue submit/list/get/wait/status/
  cancel/retry/purge/run`, priorities, idempotency keys, per-job attempts and
  timeouts, retry/backoff, heartbeats, and restart recovery.
- Fixed the double-claim runner bug so claimed jobs are executed by the worker
  that claimed them.
- Capability/policy dispatch: task profiling, capability filters, six policy
  modes, Bayesian quality/success priors, circuit breakers, diverse fallbacks,
  and richer decision logs.
- Queue fallback-model rotation and configurable retry backoff.
- `capabilities` manifest and prompt form, injected into pre-rename chat and
  Deep Research context when the dispatcher protocol is active.
- Dispatcher control mode for pre-rename: chat model override, Deep Research
  role override, and queue visibility in the Router Dashboard.
- `docs/API.md`: full CLI, JSON, queue, capability, state, and Swift API reference.
### Changed
- Regression suite expanded to 19 tests covering queue concurrency, fallback
  rotation, policy profiles, capability filters, circuit breakers, idempotency,
  quota, gates, streaming, and JSON contracts.
- Proton/Lumo provider support was evaluated and removed; no Proton/Lumo code,
  registry entries, or documentation remain.

## v0.1.0 — 2026-12-14
### Added
- Standalone repository for the dispatcher layer, extracted from the app tree:
  `router.py` (dispatch, quota reservations, cost ledger, task leases, Gemini
  HTTP proxy), `SKILL.md`, `registry.json`, and the `pre-renameDispatcherCore`
  Swift package (`RouterClient` bridge, `DispatcherCoreInfo.version`).
- Local Swift-package linkage: pre-rename declares
  `.package(path: "../pre-rename-dispatcher-core")`.
- Stdlib regression suite (`tests/test_router.py`, 11 tests) covering quota
  admission, gate enforcement, dispatch selection, and the HTTP proxy.
- Multi-model review evidence and redaction report under `review/`.
- `config.json` sanitized and git-ignored; the live key stays only in the
  installed skill at `~/.lmstudio/skills/model-router/`.
### Changed
- Paid gate is registry-driven: `policy.ungated_families` in `registry.json`
  can bypass the billing/approval-poll gate per family.
- `gemini-pro` disabled per user directive: all three pro models blacklisted,
  zero local quota, fail-closed gate restored; best available = `gemini-flash`
  then LM Studio cloud.