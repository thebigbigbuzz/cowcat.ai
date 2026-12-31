---
name: dispatcher
display-name: Dispatcher
description: Hand delegated work to free, local, and cloud models through one shared quota, cost, queue, and task ledger.
---

# Dispatcher

**Where this copy runs.** This folder is the canonical source for the cowcat.ai
Dispatcher skill: `Dispatcher/SKILL.md`, `router.py`, `registry.json`,
`provider_contracts.json`, `docs/`, and `VERSION` all match the dispatcher
release. A release snapshot installs the
same files as the global LmStudio skill `~/.lmstudio/skills/dispatcher` (via
`scripts/sync_dispatcher_skill.sh`, which also writes a `bundle.json` of content
hashes so the release gate can detect drift). Inside cowcat.ai.app, the bundle's
`Resources/Dispatcher` is authoritative; from a checkout, `Dispatcher/` here is.
A copy under `~/.lmstudio/skills/` always uses the app's single canonical home
(`~/.cowcat.ai/dispatcher/`), so a skill run and the app share one key, quota
ledger and queue. `MODEL_ROUTER_HOME` overrides.

**Local inventory.** `lms ls` and `lms link status` are synced into an overlay
(`state/local_inventory.json`) that every registry read merges, so local and
LM Link models appear in `list`/`dispatch`/`openai-call` without editing the
(signed, bundle-resident) registry. `sync-local` refreshes it on demand;
`list` and `dispatch` refresh it automatically (30 s throttle). Removed models
are recorded under `retired`. The inventory carries `verified: true` only when
`lms ls` actually answered; a fresh verified inventory with no chat entries
means LM Studio has no chat LLM loaded (e.g. only embedding models), so local
models are rejected with `no local chat model loaded` instead of failing open
onto a guaranteed `http_400`. Hand-written fixtures without `verified` keep the
old fail-open. Device-policy exclusions apply. LM Link peers are
elucidated at start, refreshed on a 60 s TTL (and by the queue runner while
idle), and the active-client set is cleared at close; models on a peer that is
not connected are skipped. `router.py link [--json]` shows the client set and
the remote `lmstudio-cloud` hosts.

**Local models before dispatch.** Before any dispatch decision (`dispatch`,
`interact`, `queue run`, and `openai-call` for `local:`/`cloud:` models) the
router wakes the LM Studio server when it is down (`lms server start`) and
queries `GET /v1/models`. With JIT loading on, that listing covers every
downloaded local and LM Link model, and inference loads the chosen one on the
right device. This is best-effort — a dead server never blocks dispatch — and
can be turned off with `COWCAT_AI_WAKE_LOCAL_MODELS=0` (the app's **Wake local
models** switch sets exactly that). No model is preloaded here.

Single source of truth for choosing and budgeting LLM calls across **all workspaces**. Replaces the `google-gemini-connector` functions (list/filter/call Gemini) and adds LM Studio cloud + local models, atomic quota reservations, cost accounting, latency telemetry, a cross-workspace task store with duplicate-work leases, quality feedback, caching, and compaction. Stdlib-only Python:

```bash
python3 <this-skill-folder>/router.py <command> [options]
```

All state lives in the dispatcher home's `state/` — beside the script from a checkout, or `~/.cowcat.ai/dispatcher/` when bundled in the app or installed as a skill (`MODEL_ROUTER_HOME` overrides) — so every session on every project shares one ledger. Writes are serialized by an advisory `flock` on `state/.lock`; files are written via unique per-PID temp files, `fsync`, then atomic rename. Corrupt state files are quarantined (`*.corrupt-<ts>`) with a loud warning instead of being silently overwritten.

## Cost policy (user directives)

1. **FREE first** for bulk/routine work and polling votes: `gemini-flash-lite-*`, `gemma4-api`, LM Studio **local** models.
2. **LM Studio cloud** (DeepSeek V4.x, GLM-5.x, Kimi K3.x, Muse Spark, Beam): credit-based but **use freely at any level — no gating**. Invoke via Bionic sessions, then record: `router.py log --model cloud:... --tokens-in N --tokens-out N --duration-s S`.
3. **Gemini paid/pro**: high-priority issues only. Fail-closed gate: requires `billing_active: true` in `registry.json` (verify at https://aistudio.google.com/rate-limit) **and** `--approval-topic T` naming a poll recorded today via `decision` with `approves >= 2`, `denies >= 0`, and a majority. Paid-tier limits (`paid_rpm`/`paid_rpd`) switch on automatically with billing.
4. **Priority override is never a billing bypass.** `--priority high` queue-jumps and may exceed the free→paid ladder cost threshold, but hard gates (billing, quota, primary-refusal, `run_after`) still apply.

## Mobile mode (speed and tokens first)

The caller says the user is on a phone by setting `COWCAT_AI_MOBILE_MODE=1` in the
environment (the mobile chat client sets it for every dispatcher call) or by
passing `--mobile`.

- `dispatch` forces latency-sensitive scoring, so `fast` models beat slower ones
  of equal quality, and the JSON result carries `"mobile": true`.
- `call` and `openai-call` cap output at 700 tokens when the caller does not set
  `--max-output-tokens`, and add one instruction to the system prompt: answer
  first, a few short lines, plain ASCII, no markdown or preamble, one command
  over several. Local/LAN routes (`lmstudio-local`, `llamaswap`) are never
  given that default cap; an explicit `--max-output-tokens` still applies.
- `interact` marks the queued job mobile. The worker receives `--mobile`, so
  the terse instruction is added exactly once at execution time. The
  700-token default is resolved when the job runs against its current
  provider, so a hosted primary is capped while an autoswitch or fallback to a
  local/LAN model runs uncapped.
- `stream` gets the same hosted-only cap and instruction as `call`.
- `queue submit --mobile` (or `COWCAT_AI_MOBILE_MODE=1`) records the marker so
  both runtime cap resolution and the terse instruction reach jobs submitted
  outside `interact`.

Do not enable mobile mode for desktop work - terseness there reads as a worse
answer, not a faster one. Mobile mode never changes what is asked, only how
much is said and how fast the model is picked.

## Command reference

```bash
router.py dispatch --task "DESC" [--complexity low|medium|high] [--priority normal|high]
                   [--policy balanced|fastest|cheapest|best_quality|private|high_stakes]
                   [--needs vision,tools,json,long-context] [--privacy this-device|trusted-LAN|wan-allowed]
                   [--private-only] [--risk low|normal|high] [--latency-sensitive]
                   [--allow-duplicate] [--workspace W] [--json]
router.py call --model M [--prompt P|--prompt-file F|--body-file B] [--system S]
               [--max-output-tokens N] [--thinking-budget 0] [--wait] [--timeout S]
               [--retries N] [--max-backoff S] [--cache-ttl S] [--idempotency-key K]
               [--approval-topic T] [--allow-self-approval] [--allow-corrupt-reset] [--json]
router.py stream --model M [--prompt P|--prompt-file F|--body-file B] [--system S]
                 [--max-output-tokens N] [--thinking-budget 0] [--wait] [--timeout S]
                 [--retries N] [--max-backoff S]
                 [--approval-topic T] [--allow-self-approval] [--allow-corrupt-reset]
                 # Gemini SSE to stdout; key/quota/gate stay in Python
router.py openai-call --model M [--prompt P|--prompt-file F|--body-file B]
                 [--max-output-tokens N] [--thinking-budget N|--no-thinking] [--timeout S]
router.py interact --task "DESC" [--model M] [--prompt P|--prompt-stdin|--prompt-file F|--body-file B]
                  [--thinking-budget N|--no-thinking]
                  [--policy ...] [--needs ...] [--complexity ...]
                  [--priority normal|high] [--privacy this-device|trusted-LAN|wan-allowed]
                  [--private-only] [--schedule run_now|run_later|at:<ISO>]
                  [--risk low|normal|high] [--delivery notify|inject|push] [--controller ID]
                  [--max-attempts N] [--timeout S] [--retry-backoff S] [--idempotency-key K]
                  [--workspace W] [--no-start] [--json]
router.py http --method GET|POST --path v1beta/... [--body-file B] [--timeout S]
                 # narrow Gemini API proxy for the optional managed-research adapter
router.py log --model M [--family F] [--tokens-in N --tokens-out N --requests N]
              [--duration-s S] [--workspace W] [--json]
router.py list [--provider …] [--tier free|paid|gated] [--name S] [--all] [--json]
              # --provider accepts a family or a provider class (huggingface, gemini, …)
              # blacklisted rows carry "manual_only": true; --all adds paid/excluded/offline
router.py connector-status [--json]  # uniform per-provider availability (schema 2; includes copilot)
router.py status [--workspace W] [--json]  # usage, totals, feed, open tasks, reservations
router.py cost [--days N] [--json]         # actual vs notional spend, cache hits, unpriced markers
router.py optimize [--json]                # quota/latency/cache/reservation/dispatch recommendations
router.py announce --event start --task "…" [--model M] [--private] [--json]
router.py announce --event heartbeat --id T [--json]                # extend 4h lease
router.py announce --event finish|fail --id T [--force] [--note N] [--json]
                 # --private stores no task text in shared views
router.py blacklist [--add|--remove] --model ID [--workspace W]
router.py note-running --model ID [--device D] [--state running|loaded|idle]
router.py decision --topic T --approves N --denies M [--used] [--note N] [--json]
router.py feedback --model M|--task-id T [--success true|false] [--quality 1..5] [--note N]
router.py quality [--json]              # aggregate per-model score/success
router.py compact [--dry-run] [--task-days 30] [--keep-days 7]  # manual; runner/watcher auto-run every 6h (also prunes fitness for un-routable models)
router.py refresh [--probe] [--probe-cloud] [--update-registry] [--assist-model auto]
router.py sync-local [--force] [--json]  # push lms local + LM Link inventory into the overlay
router.py link [--json]  # LM Link clients (status/loaded) + remote cloud LM hosts
router.py llamaswap sync [--force] [--json]   # refresh llama-swap inventory overlay
router.py llamaswap status [--json]           # live load status of llama-swap models
router.py llamaswap load MODEL [--server ID]  # force-load a llama-swap model (manual override)
router.py llamaswap list [--json]             # list configurable llama-swap models
                 # llama-swap family appears only when config.json `llamaswap.servers`
                 # has a server with a resolvable key; `llamaswap sync` populates it.
                 # Reach: tunnel_base_url preferred over base_url. auto_swap prewarms
                 # the chosen model before dispatch; unload is llama-swap TTL only.
router.py embed --input TEXT [--input-file F] [--model M] [--json]
                 # open-net embeddings; auto-selects an embedding model by metadata
router.py peers status [--full] [--json]   # LAN dispatcher nodes: known peers, counts, hosts
router.py peers sync [--host H] [--json]   # one-shot pull+push with LAN peers (SSH-only)
router.py peers snapshot [--json]          # this node's shareable snapshot (models/stats/reviews)
router.py peers ingest --json < peer.json  # merge a snapshot from stdin (SSH-only path)
router.py peers watch [--once]             # background sync loop (auto-started by the app)
router.py capabilities [--json|--prompt] [--model M]
                                        # dispatcher protocol manifest
router.py key status|set|clear|list [--json] [--reveal]
                 # set reads stdin into config.json 0600, never echoes
                 # list: every provider key + source; values omitted unless --reveal
router.py paid status|enable|disable [--json]  # shared machine-local paid toggle (off by default)
router.py probe-open-net [--update-registry] [--timeout S] [--json]
                 # probe registry.open_networks.endpoints' /models; ingest with a key
router.py probe-copilot [--if-stale S] [--timeout S] [--json]
                 # refresh the GitHub Copilot model catalog (free /models GET);
                 # models become a first-class `copilot` provider (chat + responses)
router.py scan-keys [--json]   # presence-only API-key snapshot for scans (no secrets)
router.py probe-endpoint --url URL [--timeout S] [--json]
                 # probe one endpoint's /models with its configured Bearer key
router.py endpoint-key --url URL [--json]
                 # resolve the configured Bearer key for a remote workspace
router.py queue submit --model M [--prompt P|--prompt-file F|--body-file B]
                  [--thinking-budget N|--no-thinking]
                  [--fallback-models M1,M2] [--priority normal|high] [--mobile]
                  [--max-attempts 3] [--timeout S] [--retry-backoff S]
                  [--idempotency-key K] [--schedule run_now|run_later|at:<ISO>] [--run-after <ISO>]
                  [--delivery notify|inject|push] [--controller ID]
                  [--workspace W] [--no-start] [--json]
router.py queue batch --payload-dir DIR [--pattern GLOB] --model M [--model M2 ...]
                  [--max-output-tokens N] [--thinking-budget N|--no-thinking]
                  [--priority normal|high] [--max-attempts N]
                  [--timeout S] [--privacy this-device|trusted-LAN|wan-allowed]
                  [--private-only] [--no-autoswitch] [--workers N] [--workspace W]
                  [--attach-runner] [--json]
                  # one job per payload file per model; prints the job ids and returns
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
router.py queue claim --id JOB [--controller C] [--lease S]
                  # atomically claim a ready handoff; returns token + lease
router.py queue ack --id JOB --token T [--via MODE]
                  # acknowledge durable delivery of a claimed handoff
```

**Exit codes:** 0 ok · 1 request/IO failure · 2 quota refused · 3 task conflict (missing/closed/duplicate-work/not-owner/controller-mismatch/claim) · 4 gated but billing unverified · 5 gated but no approving poll · 6 policy/registry/state unreadable · 7 idempotency conflict (same key in flight).

**Machine contract:** read commands accept `--json`; success payloads go to stdout (with `"schema": 1` where applicable), and every failure is one JSON object on stderr: `{"error": KIND, "code": N, "detail": "…"}`. Use `stream` when a client needs SSE but must not hold the Gemini key.

## Privacy domains

C1 added explicit data-locality domains instead of ambiguous local/private/remote words:

- `--privacy this-device|trusted-LAN|wan-allowed` on `dispatch` and `interact` (default `wan-allowed`). `--private-only` is a legacy alias that forces `this-device`.
- **On-device routing is strict:** `this-device` (and `--private-only`) require a model actually installed locally — provider `lmstudio-local` **and** a `privacy: local` registry field. `trusted-LAN` additionally admits LM Link peers (`lmstudio-local`, `privacy: remote`) and llama-swap servers whose every configured URL is a loopback, private-range, or LAN-only (`.local`/`.lan`/`.home.arpa`) address.
- `interact --model` **cannot bypass** a privacy domain; the selected model is validated against the domain and refused (exit 6 `privacy_domain`) otherwise.
- `--policy private` forces `this-device`.
- **Sensitive mode (`COWCAT_AI_SENSITIVE=1`)** is a hard privacy boundary set
  by the app's top-bar Sensitive button. It admits exactly two things: an
  on-device LM Studio model (`lmstudio-local`, `privacy: local`) and a fully
  LAN-only model (llama-swap server whose EVERY configured URL is loopback,
  private-range or `.local`/`.lan`/`.home.arpa`). `dispatch` clamps to an
  on-device + LAN-only policy regardless of `--privacy` (an explicit
  `--privacy this-device` / `--private-only` / `--policy private` stays
  stricter), reports `"sensitive": true`, and adds a warning when the chosen
  primary runs on the LAN rather than This Mac. WAN is never admitted: Gemini
  (`call`, `stream`), LM Studio Cloud, open-network providers, public endpoints,
  LM Link peers (they can relay over the internet), and llama-swap servers with
  any tunnel or public URL fail with `privacy_domain` (exit 6) and are never
  contacted. `interact --model` and `queue submit` validate the model and
  fallback chain the same way; queued jobs are stamped `sensitive: true` and
  run their worker with `COWCAT_AI_SENSITIVE=1`. `llamaswap status|sync|list`
  only see LAN-only servers under Sensitive mode.

## Priority override

`--priority normal|high` on `dispatch`, `interact`, and `queue submit`. A
`high` job queue-jumps and may raise the cost-ladder threshold, but it is
still hard-gated against billing/quota/primary-refusal/`run_after` misuse —
priority is honored routing metadata, not a policy bypass.

## Schedule & hold

`queue submit` accepts `--schedule run_now|run_later|at:<ISO>` and
`--run-after <ISO>`; `interact` accepts `--schedule`. A held/scheduled job is
first-class (`run_after` on the record) and `_queue_claim` never claims a
future hold early. Naive future timestamps are normalized to aware. The schedule
is resolved/validated **before** any payload file is written, so an invalid
schedule never leaves an orphan body file.

## Large payloads

`interact` (and `call`/`stream`/`openai-call`/`queue submit`) accept
`--prompt-stdin` and `--prompt-file` in addition to `--prompt`; `--body-file`
carries a full provider request JSON. Large prompts travel by file/stdin,
never by argv. In the no-model path an oversized `--task` fails cleanly with
`task_too_large` instead of a truncated argv.

## Role of the dispatcher in cowcat.ai

The **app's chat pane owns the primary interaction model**: the user picks it
from the model dropdown and it always answers the conversation. Dispatch mode
only adds delegation tools to that model — it never swaps the model.

- **Single mode** — the primary model executes every step itself. Dispatcher
tools are not exposed.
- **Dispatch mode** — the primary model keeps the conversation and splits the
work into independent subtasks, calling `dispatcher_interact` once per
subtask. Consecutive calls run **in parallel** (each is a queued job); the
model polls `dispatcher_result` / `dispatcher_updates` and synthesises.
- The app exports `MODEL_ROUTER_PRIMARY_MODEL`; `dispatch`, `interact`,
  `queue submit` (including `--fallback-models` and `--model`) reject that
  model as "primary conversation model" (exit 1, `"error": "primary_model"`),
  so subtasks never bounce back to the model that is already talking to the
  user. The capability prompt names it as `Primary (you): <id> - it is never a
  dispatch target.`
- **The primary's llama-swap server is reserved too.** llama-swap serves one
  model at a time per server, so a worker on `llamaswap:<server>:...` would
  swap out the conversation model of `llamaswap:<server>:<primary>`. While the
  primary is a llama-swap model, `dispatch` and the silent auto-review omit
  every model on that server, `queue submit` / `interact` / `queue batch` /
  `queue retry` refuse them (`"error": "model_reserved"`), autoswitch skips
  them, and reserved `--fallback-models` are dropped.
- The UI-selected model is always the primary. Selecting a model never changes
  the mode, and no delegate ever runs on the primary.

## Standard dispatch workflow

1. `status` → see other workspaces' usage/activity/open tasks.
2. `dispatch` → primary + fallbacks with rationale. Exhausted families and (unless `--priority high` + billing) paid Gemini are **excluded**, not merely penalized. Exact-fingerprint duplicate work in another workspace **blocks with exit 3**; override with `--allow-duplicate`.
3. `announce --event start` → task id; keep it alive for long jobs with `--event heartbeat`.
4. Execute: Gemini via `call`; LM Studio via Bionic sessions + `log`.
5. `feedback --model … --quality 1..5 --success true|false` → quality telemetry (≥3 samples adjusts dispatch scoring). Every completed queue job is also reviewed automatically: a separate free model grades the answer 1-5 in the background and the rating is appended to `evals.json` (silent: no queue entry, no notification).
6. `announce --event finish --id T` (owner only; `--force` to override another workspace's task).
7. Periodically: `optimize`, `cost` (stale-state compaction is automatic every 6 h in the queue runner / peers watcher; `compact` is the manual override). Compaction also prunes `fitness.json` entries for models the registry can no longer route (entries with an event in the last ≥7 days are kept; a corrupt/missing registry skips the prune). Observed p95 latency carries a steep latency penalty (cap 40 points × the policy latency weight, rationale `very slow observed p95` at ≥600 s), so a many-minute tail loses primary.

## Durable reservations & retries

`call` builds and validates the request **before** admission, then reserves the quota slot atomically under the lock (`state/reservations.json`, pinned to the Pacific day, status `pending`). Outcomes:
- **succeeded** — tokens/cost/latency/workspace finalized against the reserved day (midnight-safe).
- **failed** — definite rejection (HTTP 4xx, daily-quota 429, provable pre-delivery connection failure) → slot reclaimed.
- **unknown** — ambiguous (timeout, reset mid-send, malformed 200, interrupt): the slot stays counted because the provider may have billed it. `compact` (manual or the automatic 6 h pass) reconciles stale `pending` entries to `unknown`.

`--retries N` retries only transient failures (per-minute 429, 5xx, pre-delivery connection errors) with exponential backoff + jitter, honoring `Retry-After` (and a `retryDelay`/`retry in Ns` hint in the error body when the header is absent). Never retries daily-quota 429 or ambiguous timeouts. The 429 classifier parses daily (`per_day`/`daily`/`rpd`) vs minute (`per_minute`/`tpm`/`rpm`/`Retry-After`) signals; an unrecognized 429 fails closed. `stream` defaults to `--retries 2`, retrying only failures raised before any SSE bytes are relayed so output is never duplicated.

**`--wait` (interactive quota waiting):** when admission finds the rolling one-minute window full (RPM or input-TPM), `--wait` sleeps until the oldest call leaves the window and retries admission (up to 5 windows) instead of exiting 2. Daily exhaustion (`RPD`/`TPD`) still fails immediately because no wait can help. The cowcat.ai app passes `--wait` for its interactive `call` and `stream` requests, since a multi-round agent turn on free-tier flash-lite (15 RPM) regularly exceeds the window. While `stream --wait` sleeps it writes an out-of-band SSE frame `data: {"cowcatStatus": "Rate limit hit; retry shortly - waiting Ns for the Gemini quota window"}` on stdout; the app shows it in the status line and older SSE consumers ignore it (it carries no candidates).

**State integrity:** `usage.json`, `reservations.json`, and `idempotency.json` are fail-closed for admission. If any was corrupt and quarantined, `call`/`stream` exit 6 until the operator inspects `state/` and explicitly passes `--allow-corrupt-reset`. Registry corruption is always exit 6. State and cache files are written mode 0600.

**TPM:** when a family defines `tpm_input`, admission checks the rolling one-minute input-token total (estimated from the request body) in addition to RPM/RPD.

## Cache & idempotency

- `--cache-ttl S` caches identical (model+prompt+system+generation config) successful responses under `state/cache/`; hits cost $0, consume no quota, and are tallied as `cache_hits`. Cache hits still pass the paid gate before replaying.
- `--idempotency-key K` returns the first successful result for that key (default TTL 86400s) and is **workspace-scoped** since v0.7 (controller-scoped on `interact`/`queue submit`). The key is registered as `pending` in `state/idempotency.json` under the state lock *before* provider I/O. A concurrent caller gets exit 7 (`idempotency` conflict) unless it passes `--wait`, in which case it waits for the in-flight result and replays the cache. Ambiguous outcomes remain pending for 900s to prevent double billing.

## Inter-workspace interconnect

1. **Identity** — cwd basename or `--workspace` / `MODEL_ROUTER_WORKSPACE`. Ledger entries carry `by_ws` attribution.
2. **Task store** (`state/tasks.json`) — lifecycle with unique ids, `fingerprint` (SHA-256 of normalized text), `heartbeat`, `lease_expires` (4h). Expired leases drop out of `open_tasks`; `compact` (manual or the automatic 6 h pass) marks them `expired`. Legacy activity-feed tasks are migrated automatically.
3. **Duplicate-work gate** — exact fingerprints of open tasks from other workspaces block dispatch (exit 3) until `--allow-duplicate`. `announce --event start` also refuses a duplicate unless `--force` is passed, so the gate cannot be bypassed by skipping `dispatch`.
4. **Status monitoring** — per-family quota, per-workspace totals, activity feed, open tasks with ids, and reservation health (pending/unknown).

## Runtime awareness (user directives)

- **Note running models:** record any model observed running/loaded at request time: `note-running --model ID [--device D]`. Shows in `status`.
- **Blacklist the workspace-self model:** `blacklist --add --model ID --workspace W`. The blacklist is a routing gate, not a UI hide: `list` still shows blacklisted models flagged `"manual_only": true` so the user can pick them manually in chat, while `dispatch`, `interact`, `queue submit`/`batch`/`retry`, fallback chains, autoswitch, auto-review and queued jobs never delegate work to them.

## Quota facts (reported free-tier readings; verify in AI Studio)

| Family | RPM | RPD | Notes |
|---|---|---|---|
| gemini-flash | 5 | 20 | hard tasks within free quota; Tier 1 paid 1,000 RPM / 10,000 RPD (`paid_rpm`/`paid_rpd`) |
| gemini-flash-lite | 15 | 500 | default workhorse; Tier 1 paid 4,000 RPM / 150,000 RPD (`paid_rpm`/`paid_rpd`) |
| gemma4-api | 30 | 14,400 | near-unlimited; good for polls |
| gemini-pro | 0 (free) | 0 (free) | paid ~1000 RPM / 10k RPD once billing_active |

Limits are per project (extra keys don't help), reset midnight Pacific. On daily-quota 429 never retry-loop — switch provider/tier. `paid_rpm`/`paid_rpd` take over automatically when `billing_active` is set to true in `registry.json` (verify the project's paid tier in AI Studio first); a free-tier key is capped by Google at 15 RPM on flash-lite regardless of the local limit, so interactive callers wait (`--wait`) rather than raise the local RPM.

## Pricing (registry `pricing`, checked 2026-12-13)

Gemini flash-lite $0.30/$2.50, flash $0.75/$3.75 per Mtok — **both double 2027-01-01**. LM Studio cloud: DeepSeek V4 Flash $0.13/$0.26 (cheapest), GLM-5.3 $1.40/$4.40, Kimi K3 $3/$15 (priciest). `billing_active: false` → Gemini actual = $0 (free tier); LM Studio cloud credits are ALWAYS real spend. Unpriced models are flagged (`notional incomplete`) and receive a conservative dispatch penalty. Update `registry.json pricing.models` as rates are confirmed.

## Capability & policy routing

Dispatch now profiles the task (`code`, `vision`, `extraction`, `summarization`,
`research`, `chat`), applies hard capability filters, then ranks the remaining
models under a policy:

- `balanced` — quality/success/cost/latency balance
- `fastest` — latency-weighted
- `cheapest` — cost-weighted
- `best_quality` — quality/success-weighted
- `private` — local-only privacy filter
- `high_stakes` — quality/success plus provider/family diversity

Filter flags: `--needs vision,tools,json,long-context`, `--privacy
this-device|trusted-LAN|wan-allowed`, `--private-only`, `--risk low|normal|high`.
The result includes the task profile, primary, diverse fallbacks, rejected
models, and open-circuit models.

Learned priors are Bayesian-shrunk per model from `feedback` quality/success
samples. A per-model circuit breaker opens for 5 minutes after repeated recent
failures and removes that model from dispatch. Queue submit can carry
`--fallback-models`; retryable failures rotate to the next model.

## Durable request queue

The queue is a file-backed, multi-worker request broker under `state/queue/`:

- `queue submit` snapshots the prompt/body and returns a job id. With
  `--no-start`, the caller starts `queue run` itself; otherwise a detached
  runner is started automatically.
- `queue run --workers N` owns a single runner (advisory lock) and executes up
  to N jobs concurrently. Each job runs in its own `router.py call` subprocess,
  so quota admission, paid gate, idempotency, cache, and cost settlement still
  apply.
- **Capacity-aware claiming.** The runner claims a job only when its model has a
  free slot: `max_concurrency` from the registry, defaulting to four for LM
  Studio and one for everything else. Every model on one llama-swap server
  shares a single slot, because the server serves one model at a time. A batch
  of large payloads therefore spreads across models instead of stampeding a
  single server. A server that runs more llama.cpp slots can declare
  `llamaswap.servers[].max_concurrency` in `config.json`; absent, one slot is assumed.
- **Capacity waits are not failed attempts.** A busy/loading/unreachable server
  requeues the job after a short jittered delay and restores its attempt count;
  after 60 waits it falls back to a normal retry.
- `queue batch --payload-dir DIR --model M [--model M2]` enqueues one job per
  payload file per model, so the dispatcher owns fan-out as well as capacity.
- Jobs track `queued`, `running`, `succeeded`, `failed`, and `cancelled`,
  attempts, heartbeat, priority, run-after, and result/error.
- Definite failures (gate/policy) are terminal. Quota/transport/unknown errors
  retry until `--max-attempts`, then fail.
- **Autoswitch (on by default).** When a retryable error comes back from the
  model that was working, the runner re-dispatches the same payload to the
  next most suitable model and continues immediately (no backoff on the model
  that just failed). It prefers the remaining `model_chain`, then a fresh
  `dispatch` with the job's recorded task/complexity/policy/needs/risk and
  `--exclude` of every model already tried, so the replacement is re-ranked
  for current availability (circuits, quotas, loaded models) instead of being
  a stale list. The switch keeps the job id and payload, records an
  `autoswitch` event plus `tried_models`/`autoswitches`, and honours the job's
  privacy domain (a `this-device` or sensitive job can never switch to WAN).
  Disable per job with `queue submit --no-autoswitch`, or globally with
  `COWCAT_AI_AUTOSWITCH=0`.
- Runner crashes are recoverable: a restart requeues running jobs (or fails
  them after the attempt limit).
- `queue get` returns the full job/result; `queue wait` waits for completion;
  `queue list/status` show counts and recent jobs; `queue retry` requeues
  failed/cancelled jobs; `queue purge` removes old terminal jobs.
- **Timeouts are location-aware.** A per-attempt `--timeout` defaults to
  600 s for hosted providers but 3600 s for LAN/local models (`local:`,
  `llamaswap:`, LM Studio local/LM Link, llama-swap servers), which can spend
  many minutes on prompt processing and long replies. Applies to `openai-call`,
  `interact`, `queue submit` and `queue batch`; an explicit `--timeout` always
  wins (clamped to 10 s..604800 s, 7 days). For very slow local servers, the
  LAN/local default can be raised with `COWCAT_AI_LAN_TIMEOUT=<seconds>`
  (clamped to 60..604800) — the app exports it from **Settings → Dispatcher →
  LAN/local timeout** (up to 24 h) — or per call/job with `timeout_seconds` /
  `--timeout`. When a job autoswitches to a model in another location class,
  its timeout is recomputed from the new class's default unless the timeout was
  explicit (`timeout_explicit`). A queued job with no explicit timeout is
  recomputed again when claimed, so changing the LAN/local timeout applies to
  jobs that are still waiting.
- **Master rule: code dispatches default to no thinking.** Any dispatch whose
  task class is `code` (classified from the task text plus the prompt/file head)
  gets `thinking_budget: 0` unless the caller passed an explicit
  `thinking_budget` / `--thinking-budget N` / `--no-thinking`. This covers
  `interact`, `queue submit`, `queue batch`, `dispatch`, and direct `call` /
  `openai-call` code prompts. `0` disables thinking: OpenAI-compatible
  LM Studio / llama-swap requests get `chat_template_kwargs.enable_thinking:
  false`; Gemini requests get `thinkingBudget: 0`, except flash-lite / Gemma
  models which reject 0 (the config is omitted for them instead of failing).
  `chat_template_kwargs` is never sent to generic open-network endpoints or
  Copilot (they reject unknown fields with HTTP 400); a budget recorded for
  those providers is reported but does not add a non-portable body field. Jobs
  record `task_class`, `thinking_budget` and `thinking_explicit`; pass
  `thinking_budget > 0` to allow reasoning for a code task. `dispatch` reports
  the recommended `thinking_budget` / `thinking_default`; `interact` and
  `queue submit` report the applied fields. The capabilities prompt and app
  tool specs tell agents the same rule.
- **llama-swap prompt caching.** `openai-call` sends `"cache_prompt": true` to
  `llamaswap` models (llama.cpp's KV-cache prefix-reuse hint) so repeated agent
  rounds over a long unchanged prefix skip a full prefill. The field is never
  sent to other providers (unknown keys get HTTP 400) and is stripped from
  explicit body-files for them.
- **Credits exhaustion is a named failure.** HTTP 402 (OpenRouter
  `weight_exceeds_budget`) and credit/quota markers (`insufficient_quota`, …)
  fail with exit `4` and error `credits` instead of a generic `http_402`; the
  stderr JSON also carries `fallback`: the best free/local model for the same
  request (fitted to the task class, own hardware first, never the primary's
  llama-swap server, blacklisted, circuit-open, or WAN in sensitive mode).
  cowcat.ai chat retries the turn once on that fallback with a visible NOTICE
  and keeps using it for the rest of the turn. Other 4xx/5xx errors remain
  `http_<code>` at exit 1.
- **Submission returns ids, never results.** `queue submit`, `queue batch` and
  `interact` print the job ids and exit immediately; they do not block. Collect
  with `queue wait --id JOB --timeout S` (blocks, polls internally at 0.5 s,
  exits 0 with the reply and 1 with the job's error) or with
  `queue updates --id JOB --wait S` for incremental events. `queue status` and
  `queue list` are dashboards for humans: a shell `sleep`/re-poll loop over them
  duplicates work the dispatcher already owns and hides per-job failures.
- **`--attach-runner` is about the network, not about blocking.** It keeps the
  queue runner inside the caller's session instead of detaching it. On macOS a
  detached runner inherits no Local Network permission, so every llama-swap call
  fails with ENETUNREACH and the job autoswitches to a WAN model — pass
  `--attach-runner` for LAN work and keep that session open. The runner still
  runs in the background; waiting is always `queue wait`.
- Queue submission and `interact` are idempotent when `--idempotency-key`
  matches a queued/running/succeeded job.

The queue executes jobs with the dispatcher's own commands: `call` for the
Gemini API, `openai-call` for every OpenAI-compatible provider (LM Studio
local/cloud, llama-swap servers, open-network endpoints). `openai-call`
resolves the endpoint per model from the registry, so no provider is pinned to
LM Studio: `LMSTUDIO_BASE_URL` (default `http://127.0.0.1:1234/v1`) affects
LM Studio models only. A primary agent is never required to use LM Studio's
adapter — if it already has a client for a provider it may call that provider
directly, while the dispatcher keeps ownership of routing, admission and
accounting.

For async model work use `interact`: it dispatches, enqueues, and returns an
interaction id and current `status` immediately. The issuing model can continue
other tasks, then poll `queue updates`, stream `queue watch`, or read completion
notifications from `queue inbox`.

A job is only `succeeded` when the provider returned content. Empty completions
fail loudly with `empty_reply` or `truncated` (a reasoning model that hit
`max_tokens` before answering) so you never receive a silent empty "success";
the adapter first retries with a wider token budget, then rotates to a fallback
model. Read the job's `error` field to see why — but only for terminal
(`failed`/`cancelled`) jobs: a `running` or `queued` job has no current error
(`error: null`); the previous attempt's failure is kept in `last_error` for
diagnostics, and `queue get`/`queue status` print it only when the job failed
or was cancelled.

Code jobs (including `queue batch` payloads) now default to no thinking, so a
reasoning model no longer spends `--max-output-tokens` reasoning before it
answers. If you explicitly allow reasoning (`thinking_budget > 0`) or run a
non-code task on a thinking model, size the cap for it (a 35B reviewer can spend
~11k tokens reasoning about one 400-line slice) or the job ends as `truncated`.

## Handoffs & delivery (controller v1)

`interact` and `queue submit` accept `--delivery notify|inject|push` and
`--controller ID`; the submission is stamped with a handoff envelope on the job
record — the single canonical state, no second store:

- **Envelope**: immutable `requested_delivery`, independent `delivery_state`
  (`waiting → ready → claimed → delivered`), `delivered_via`, event log.
- **Availability** (`available_deliveries()`): `notify` is always available;
  `inject`/`push` require the app's consumer flags (`COWCAT_AI_DELIVERY_INJECT`,
  `COWCAT_AI_PUSH_WATCH`). An unavailable mode falls back to `notify` with a
  recorded `fallback` event. Idle-vs-busy is a delivery-time decision, never an
  admission filter.
- **Claim/ack**: every terminal transition (success, failure, cancellation,
  runner-restart exhaustion) sets `delivery_state=ready` in the same job save.
  A consumer claims atomically (`queue claim`, token + lease defaulting to
  120 s), durably inserts the result into its conversation, then acknowledges
  (`queue ack`). Expired claims are re-claimable; delivered jobs return a skip
  signal. Controller mismatches are rejected (exit 3) — completions land in one
  conversation, never merely one workspace.
- **Recovery**: inbox entries and push events are derived hints. Runner startup
  and every inbox read rebuild missing hints from canonical terminal jobs;
  corrupt job files fail closed (warn + skip) and are never treated as
  undelivered.
- **Idempotency** is controller-scoped: the same key under a different
  controller is a separate handoff. The primary conversation model (and the
  primary as a fallback) is refused on every submission path (exit 1
  `primary_model`).

## cowcat.ai dispatcher control

cowcat.ai exposes a persisted Single/Dispatch protocol setting
(`CowcatAIDispatcherControlsRouting`) chosen with the **Protocol** picker in the
Dispatcher dashboard (⇧⌘D) or the Single/Dispatch toggles in the thinking menu
(**EXECUTION** section). When Dispatcher is selected:

- Every chat and Data Mining request carries the dispatcher protocol block
  (`capabilities --prompt`) as a per-request system message, so each session
  knows how to delegate without reading this file first.
- Chat keeps the model the user selected as the primary conversation partner
  and adds delegation tools; it never swaps the model.
- Data Mining uses the dispatcher’s primary/fallback assignment
  for Lead, Workers, and Verifier, and threads the composer's **Priority**
  (`normal`/`high`) and **On-device only** controls through routing.
- Research tasks continue to mirror into private router leases.
- The dashboard shows live queue counts, jobs, attempts, and cancel/retry
  controls.

## Capability manifest

`capabilities` is the model-facing contract of the dispatcher protocol. It
returns:

- protocol and dispatcher version
- policy modes and weights
- task classes and requirement names
- gateway execution commands (`call`, `openai-call`), queue, optional LM Studio
  sessions, managed HTTP
- operational limits (billing, disabled Pro, excluded devices, blacklist, paid toggle)
- queue state
- per-model capability records: context, vision/tools/JSON/streaming, speed,
  strengths, privacy, pricing, quota, circuit availability

`capabilities --prompt` returns a compact Markdown context. cowcat.ai injects
this context into chat system messages and all Data Mining lead/worker/
verifier calls whenever the dispatcher protocol is enabled. The model is
told that model selection is automatic and must state missing capabilities
instead of assuming it can switch models mid-task.

## Bionic session introspection

When checking session-driven work (LM Studio cloud/local):

- `introspection.wait_for_session` requires `--project`, `--session`, and
  `--timeout-seconds`.
- `introspection.read_session` truncates long messages in the middle
  (`<...N char skipped>`).
- Page within a message using
  `introspection.read_message --project P --message ID --offset N --limit M`.
  `read_message` takes `--project` (and `--device` if remote), **not**
  `--session`.
- Session IDs accept unique prefixes; ambiguous prefixes must be re-resolved.
- Use `introspection.list_projects` / `list_sessions` to resolve identifiers
  before reading.

## Interaction review (learned instructions)

Every completed cowcat.ai chat turn records a compact, bounded interaction
(`record-interaction`: request, outcome, error and tool-error text, model,
provider, workspace, session) in `state/interactions.jsonl` — at most 200
records, secrets redacted, fields clipped, no transcript or successful tool
output. When due (at least one unreviewed record, 120 s since the last launch,
single detached slot), a separate free model reviews the pending batch with
`interaction-review` and returns strictly validated JSON
(`{"add": [...], "update": [{"id", "text"}], "remove": [...]}`). Learned
rules are bounded (30 rules, 280 chars each, 8 KB store; secrets/emails
rejected; duplicates collapsed) and stored in `state/learned_instructions.json`.
cowcat.ai injects them, plus its **Interaction review** core rule, into every
agent turn via `AgentContext`, so corrections persist without editing a skill.

The reviewer is chosen by `auto_review_pick`: own hardware first, never the
judged or primary model, and local/LAN only when the record is sensitive or
Sensitive mode is on. The loop is silent (no queue job, no inbox notice) and
shares the Settings auto-review switch; `COWCAT_AI_INTERACTION_REVIEW=0`
disables only interaction review. The idle queue runner also triggers it when
due. `record-interaction` and `interaction-review` are internal commands;
`--json` on either prints a small summary for manual inspection.

## cowcat.ai integration

cowcat.ai must use `RouterClient.swift`, which launches this CLI with `MODEL_ROUTER_WORKSPACE` set to the project id:

- model discovery → `list --provider gemini --json`
- chat streaming → `stream --model M --body-file B` (SSE passthrough; Swift never sees the key)
- research calls → `call --model M --body-file B --json`
- dispatch → `dispatch --json`
- LM Studio usage → `log --model … --tokens-in … --tokens-out …`
- research leases → `announce … --json`
- async handoffs → `interact --delivery … --controller …` then `queue wait/updates/inbox/watch`
- durable delivery → `queue claim` → insert result → `queue ack`
- interaction review → `record-interaction` after each completed turn; learned rules are read from `state/learned_instructions.json`

`status --json` exposes `gemini_key_present`, `billing_active`, per-family quota, workspaces, open tasks, blacklist, and reservation health for the app dashboard. cowcat.ai also uses this for its Dispatcher dashboard, dispatch-driven research roles, paid-approval poll, private research leases, and the managed-research `http` proxy.

## Paid models: shared toggle and priority ladder

- **Default priority (top to bottom): free → free-complex → paid → paid-complex.**
  Dispatch always ranks free models ahead of paid ones; complexity only changes
  the capability floor (complex tasks require a strong enough model), never the
  tier order. `--priority high` may raise the cost-ladder threshold but never
  removes the hard gates above.
- **Paid toggle: off by default.** One machine-local setting in the dispatcher
  `config.json` (0600), shared by every cowcat.ai instance on the Mac — the
  **Paid** switch in the Dispatcher dashboard or
  `router.py paid enable|disable|status` flips all instances at once. While off, paid/gated models are rejected with
  `paid disabled`, hidden from `list` (unless `--all`), flagged `paid_disabled`
  in the manifest, and refused by `call`/`openai-call`/the queue.
- **Reporting:** paid calls always return `tokens_in`, `tokens_out`, `paid`,
  `cost_usd`, and `notional_usd` (Gemini `call` and OpenAI-compatible
  `openai-call`), and the queue result passes the same fields through.

## Open networks and registry upkeep

- `refresh --probe --update-registry [--assist-model auto]` reconciles the Gemini
  catalog. `refresh --probe-cloud --update-registry` checks
  every `lmstudio-cloud` entry with a 1-token call and retires stale IDs.
- Security: open-network endpoints must be https (loopback may use http);
  key-bearing requests never follow redirects, so a token cannot be bounced
  to another host.
- Scan helpers: `scan-keys` returns which keys exist (never their values);
  `probe-endpoint` does the free `/models` GET with the matching llama-swap or
  open-network Bearer key (origin must match, redirects refused); `endpoint-key`
  deliberately returns a key for the app's keyed remote-workspace client.
- `probe-open-net [--update-registry]` probes OpenAI-compatible public endpoints
  from `registry.open_networks.endpoints` with a single free `/models` GET (no
  generation, no tokens). Endpoints whose catalog is readable but cannot be used
  without a key are reported but not added. With a key present (named env var or
  `config.json open_net_keys.<id>`) their chat models are added to the
  `open-net` provider as `open:<endpoint>:<model>` and become dispatch choices.
  Active endpoints: OpenRouter, Groq, Cerebras, Together, Mistral, DeepInfra,
  Hugging Face Router and NVIDIA (GitHub Models was retired upstream on
  2026-07-30; use the first-class `copilot` provider). Each endpoint may declare
  `models_path` and `max_tokens_field`; the probe accepts `data`/`models`/bare
  array/single-row catalogs and normalizes each provider's metadata shapes
  (OpenRouter `supported_parameters`, Groq `supported_features`, Cerebras
  `capabilities`/`limits`, Mistral `capabilities`/`max_context_length`,
  Together bare arrays, HF Router `providers[]` aggregation, DeepInfra
  `metadata`) with pricing stored as USD per token. Groq/Cerebras calls send
  `max_completion_tokens`.
- `probe-copilot` refreshes the GitHub Copilot catalog from the account's
  `/models` (token from `GH_TOKEN`/`GITHUB_TOKEN` or `gh auth token`; no
  generation). Models are listed, dispatched and called as `copilot:<model>`;
  chat-completions and Responses-only rows are both supported, GPT/reasoning
  ids get `max_completion_tokens`, and the idle queue runner re-probes the
  catalog on a 6-hour TTL.
- Quota guards: `check_quota` enforces RPD, RPM, input-TPM and the daily
  input-token cap (`tpd_input`, 1M/day on the free flash families); dispatch
  skips families whose daily budget is spent and falls through the waterfall.
- Daily token cap switches share one rule: `bounds.daily_token_caps` in
  `config.json` maps each model class (and `all`) to true/false. Missing = on;
  false turns off both `tpd_input` and the strict `bounds.daily_tokens` check
  for that class, while request, per-minute, spend and loop caps remain in
  force. Local/LAN are always exempt. `router.py bounds --daily-token-cap
  CLASS=on|off` (repeatable, `all=on|off` for the master) writes it;
  `bounds --json` and `status --json` expose `daily_token_caps` and each
  family's `daily_token_cap_enabled` (true while any bounded class remains
  capped). Mixed `open-net` usage counts only classes whose cap is enabled.
  A `bounds.daily_requests` or `bounds.daily_tokens` of 0 means unlimited
  (the same rule as `duplicate_limit: 0`); per-minute rates and monthly spend
  keep 0 = zero.
- Every dispatch names the chosen model and why: `queue submit` returns a
  `dispatch` block (`model`, `why`, `fallbacks`, `provider`), `interact` returns
  `why` alongside the model, and `dispatch` returns per-candidate rationale.
  Relay the model and reason to the user.

## LAN dispatcher node sharing (`peers`)

Dispatcher nodes on the same LAN share **model information, statistics and
reviews** in the background. Transport is the user's SSH client only (stdin
JSON in, stdout JSON out); **no dispatcher port is ever bound**, on LAN or
otherwise. Every target must be a loopback/private literal or a LAN-only name
(`.local`, `.lan`, `.home.arpa`), must resolve to a LAN address, and the
connection is pinned to that validated IP with `ProxyCommand`/`ProxyJump`/
forwarding disabled. WAN hostnames are refused before any lookup.

What is shared:

- **Models** — ids, `api_model`, context, capabilities, class/privacy/speed,
  server label. Never LM Link device names, local file paths or URLs: device
  names identify a user's hardware and are dropped from the snapshot.
- **Statistics** — per-family usage totals (requests, tokens, cost/notional),
  decayed fitness per model + task class (n, success, empty/truncation rates,
  retries, p50/p95 latency), and queue counts.
- **Reviews** — `evals.json` entries reduced to `ts`, `model`, `task_class`,
  `success`, `quality`. Never the free-text note, workspace label or task id.

Never shared: prompts, task text, conversation data, API keys, config values,
file paths, per-call timestamps, workspace labels.

Behaviour:

- Peers come from `config.json` → `lan_peers.hosts` (explicit SSH aliases/hosts)
  plus plain-shell `~/.ssh/config` `Host` aliases that resolve to LAN addresses
  (`auto_discover`, default true). Aliases that define a proxy/jump/forward/
  `RemoteCommand` and aliases that log in as another account are skipped.
- A sync pulls each peer's snapshot and pushes this node's snapshot over the
  same authenticated SSH channel. Received snapshots are re-sanitized to the
  allowlist and cached in `state/lan_peers.json`; they never modify local
  registry, inventory, usage, evals or routing state.
- The watcher auto-starts when the dispatch runs from the installed app home
  (`~/.cowcat.ai/dispatcher`), syncs every `lan_peers.interval_seconds`
  (default 60), backs off failed hosts for 15 minutes, and exits if the bundle
  is replaced or sharing is disabled. It never starts in a repo checkout, a
  test home, or when `COWCAT_AI_LAN_PEERS=0`.
- Config: `config.json` → `"lan_peers": {"enabled": true, "hosts": [],
  "auto_discover": true, "interval_seconds": 60, "name": ""}`.

## Notes

- **Device exclusions:** machine-local configuration. The dispatcher merges `registry.policy.excluded_devices` (keep empty) with the shared cowcat.ai device policy file at `~/.cowcat.ai/device-policy.json` (legacy Application Support files are migrated once); `list`, `dispatch`, and `capabilities` honor both. Exclusion rules carry an `identifier` (matched against local model IDs, which embed their source-device segment) and a case-insensitive `name_pattern`. Nothing deployment-specific is hardcoded in this repo.
- API keys: `GEMINI_API_KEY`/provider `key_env` env vars, else the dispatcher's `config.json` (mode 0600) under `api_key`, `open_net_keys.<id>`, and `llamaswap_keys.<id>`. Each provider has its own slot. Store a key with `router.py key set --provider <id>` (reads stdin; default provider is `gemini`), inspect with `key status --provider <id>`, clear with `key clear --provider <id>`, and list every provider with `key list --json` (values are omitted unless `--reveal` is passed). Only Python reads the config; Swift calls `stream`/`call`.
- Re-run `refresh` weekly; re-scan LM Studio via `sync-local` and update `registry.json` when the catalog changes.
- Thinking: code dispatches default to no thinking (override with `thinking_budget` / `--thinking-budget`; `--no-thinking` forces it off). Gemini flash-lite and Gemma reject `thinkingBudget: 0` (HTTP 400); the router omits the thinking config for them instead of failing, while flash/pro accept 0.
