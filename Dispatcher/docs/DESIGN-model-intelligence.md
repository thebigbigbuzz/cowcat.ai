# Design — dispatcher model intelligence and LAN coordination

Status: implemented in stages (dispatcher 0.14.x), with peer snapshot sharing
shipped; peer job offload and shared-ledger quota are not implemented.
Principle: **no model ever selects another model.** Selection is deterministic,
explainable, and auditable. A language model may describe a task; it may not
rank candidates.

## 1. Why

The dispatcher routes work but originally learned only from humans: `feedback`
was typed by an agent or a person, while success and latency the queue already
observed were thrown away. Model capability metadata was hand-written and only
as complete as the last person who edited `registry.json`. Discovery was
Gemini-only, and nothing knew what another cowcat.ai instance on the LAN had
loaded or was running.

## 2. Capability and limitation model

Each model carries one record, built from four sources, in increasing trust:

| Source | Provides | Trust |
|---|---|---|
| Static registry | family, tier, price, context, modalities, tools, strengths, class | declarative |
| Provider discovery | existence, id, context window, modality flags, retirement | authoritative for existence |
| Local probes | reachability, load time, max concurrency, tokens/sec | authoritative for availability |
| Observed outcomes | success, quality, latency, empty/truncated rate per task class | authoritative for fitness |

Fields the selector consumes:

- **envelope** — context in, max out, modalities, tool calling, JSON mode, streaming, reasoning tokens.
- **limits** — max concurrency, rate limits, known failure modes (e.g. `truncates_long_output`, `weak_arithmetic`, `no_tool_calling`), retirement date.
- **economics** — tier (free/paid), in/out price per Mtok, notional cost.
- **fitness** — per task class: n, success rate, mean quality, p50/p95 latency, empty rate, truncation rate, retries — exponentially decayed (half-life 7 days).

Limitations are first-class data, not prose: a model known to truncate gets a
truncation penalty before it gets a chance to fail, and the OpenAI-compatible
adapter's empty/truncated detection supplies that evidence automatically.
Measured provider quirks are recorded in `state/capability_observations.json`
(fresh measurements override registry claims and expire after 14 days).

## 3. Discovery and reconciliation

Discovery is a set of idempotent per-provider probes, each updating only what it
owns:

- **Gemini** — `refresh [--probe] [--update-registry]` re-fetches the live
  `/v1beta/models` list with the configured key; `--update-registry` merges new
  models (with optional `--assist-model auto` classification), retires models
  Google no longer serves, and keeps hand-written prices/notes intact.
- **GitHub Copilot** — `probe-copilot [--if-stale S]` caches the Copilot
  `/models` catalog for the first-class `copilot` provider.
- **Open-network endpoints** — `probe-open-net [--update-registry]` probes each
  configured endpoint's catalog with one free `/models` GET and normalizes each
  vendor's JSON shape (OpenRouter, Groq, Cerebras, Together, Mistral, DeepInfra,
  Hugging Face Router, NVIDIA).
- **llama-swap** — `llamaswap sync` refreshes the inventory overlay from
  configured servers.
- **LM Studio / LM Link** — `sync-local` and the dispatcher's own wake/local
  queries keep the local and LM Link inventory caches current (the app also
  runs `lms link` status for the Models window).

Reconciliation rules: new models are added with `discovered: true` and a
capability class from provider metadata; retired models are kept as `retired`
(not deleted — their fitness history is evidence); blacklists, prices and
hand-written notes always win; API keys never enter `registry.json` (they live
in env or `config.json`, mode 0600).

## 4. Selection

Deterministic, two stages, always explainable:

1. **Hard filters** — capability floor for the task class, required modalities,
   context fit for the prompt, privacy domain / `private_only`, retirement,
   open circuit, quota headroom, and concurrency saturation.
2. **Score** — weighted sum over expected quality (observed, shrunk to neutral
   priors), success probability, latency, cost, queue load, privacy, and
   track-record penalties for empty replies, truncation and connection drops.

Every candidate carries its score breakdown and rationale, so "why this model"
is answerable from the dispatch response alone — no second model, no guessing.

## 5. Automatic telemetry

The queue worker is the sensor. On every terminal transition it records
success/failure, wall-clock latency, tokens, cost, and whether the completion
was empty or truncated, keyed by (model, task class) in `state/fitness.json`.
Manual `feedback` remains and is weighted above automatic signal.

Two background reviewers add curated signal without user-visible jobs:

- **Silent post-job review** (on by default; Settings → Dispatcher toggle,
  `config.json` → `auto_review`, `COWCAT_AI_AUTO_REVIEW=0`) grades a successful
  job's answer 1–5 with a separate free model and records it in
  `state/evals.json` as routing feedback.
- **Interaction review** turns compact completed chat-turn records
  (`state/interactions.jsonl`) into bounded *learned instructions*
  (`state/learned_instructions.json`) that the app injects into future agent
  turns. It shares the auto-review switch and runs on local/LAN models for
  sensitive records.

## 6. LAN coordination between cowcat.ai instances

What ships today is **read-only peer snapshot sharing** (`router.py peers ...`),
not a network service:

- **Transport** — SSH remote-exec only (stdin JSON / stdout JSON). No port is
  bound, nothing is advertised over Bonjour, and no filesystem is shared.
  Targets must be a loopback/private literal or a LAN-only name that resolves to
  a LAN address; a WAN hostname is refused before any lookup, and the connection
  is pinned to that IP with proxies, jumps and forwarding disabled.
- **Snapshot** — schema-1 `cowcat-lan-peer/1`: model inventory (`id`,
  `api_model`, `context`, capabilities, provider/class, device/server),
  aggregate usage totals, decayed fitness per model and task class, queue
  counts, and quality reviews. Prompts, task text, conversation data, workspace
  labels, task ids, notes, API keys, file paths and LM Link device names are
  never included.
- **Receive** — `ingest` validates schema/protocol, re-sanitizes to the
  allowlist, caps lists and bytes (512 KiB), drops this node's own snapshot, and
  stores the peer in `state/lan_peers.json`. Received snapshots never change
  local registry, inventory, usage, evals or routing.
- **Discovery** — `lan_peers.hosts` in `config.json` plus plain-shell
  `~/.ssh/config` aliases that resolve to a LAN address; the watcher runs every
  60 s by default for the installed app home only (`lan_peers.enabled: false`
  or `COWCAT_AI_LAN_PEERS=0` disables it).

Not implemented (kept as future options): peer job offload, a shared queue
across machines, and cross-machine ledger leadership. Each machine's queue and
usage ledger stay local; peer snapshots are advisory telemetry only.

## 7. Phasing

1. **Fitness** — implemented: decayed `state/fitness.json` store, automatic
   queue recording, review feedback, selection terms and capability output.
2. **Discovery** — implemented as per-provider probes and registry
   reconciliation (`refresh`, `probe-copilot`, `probe-open-net`, `llamaswap
   sync`, `sync-local`), plus measured capability observations.
3. **LAN** — implemented as SSH snapshot sharing (inventory, statistics,
   reviews); offload and shared-ledger quota are deferred.

Each phase ships with regression tests that fail on the old behaviour.
