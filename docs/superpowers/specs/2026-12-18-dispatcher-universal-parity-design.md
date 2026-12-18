# Universal dispatcher parity + workspace sync — design

Date: 2026-12-18 · Status: **APPROVED by user 2026-12-18** (brainstorming gate passed)
Supersedes/extends: `2026-12-17-dispatcher-v2-mesh-broker-design.md` (v2). C0/C1 are already
merged. This revision reflects the **LM Studio pivot** and three new requirements:
universal provider parity, a self-service dispatcher data-plane, and per-workspace SSH sync.
Priorities (user): **speed, token efficiency, security.**

## Intent and why

The dispatcher's north star is **optimal user interaction time for the primary agent**: the primary
stays light and responsive while it fans work out to many small and large models, then is notified
(or interrupted) when results arrive. Until now, only LM Studio-hosted models could fully drive the
dispatcher (tools + delivery were gated on `provider == .lmstudio`, and Gemini streaming took no
tools). The user wants **every API-compatible model at full parity**, plus a dispatcher that
**independently tracks, queries, updates records and reports condensed findings** back to agents.

## Expected workflow (user-specified, authoritative)

1. Agent is notified of the dispatcher + its capabilities at session start (injection OK; minimize
   tokens but **clarity first**).
2. User gives the agent a task.
3. Agent knows available models/capabilities, **or can query the dispatcher**.
4. Knowing (3), the agent divides up the work.
5. Agent dispatches pieces through the dispatcher.
6. Agent releases and can interact with the user until —
7. a job returns and the dispatcher notifies the agent, **or**
8. the job times out (timeout must also surface to the agent, not just expire).

## Topology (resolved with user)

- **No LM Studio product dependency.** The app no longer requires the LM Studio server/`lms` CLI to
  reach local models. (LM Studio **migration/re-integration** is a planned workstream — see below.)
- **Primary agent (user-resolved 2026-12-18):** the primary agent is an **API-driven orchestrator**,
  selected as **local (any OpenAI-compatible API), LAN-peer, or API/WAN cloud**. It is reached via its
  API and **is never an incoming-dispatch target and never an SSH-exec job.** Only *dispatched*
  LAN-local work runs over SSH-exec + synced workspace. This corrects the earlier "full pivot"
  assumption: the primary's own chat is API streaming (OpenAI-compatible or cloud), not SSH-exec.
- **LAN local models** run on LAN machines and are reached via **`ssh <peer> <entrypoint>`** against a
  **synced workspace** (see Workspace sync). GUI orchestrates.
- **Network-discovered models** (Ollama, llama.cpp, vLLM, other OpenAI-compatible servers) stay in
  scope via **OpenAI-compatible HTTP** (`ModelEndpointDiscovery` already exists).
- **WAN / open LLM pools** stay in scope via OpenAI-compatible HTTP + key. **User-resolved: ship the
  three most popular open endpoints with auto-discovery and key slots:** **OpenRouter**
  (`https://openrouter.ai/api/v1`, `OPENROUTER_API_KEY`; 600+ models, free tier), **Groq**
  (`https://api.groq.com/openai/v1`, `GROQ_API_KEY`; fast, rate-limited free tier), **Together AI**
  (`https://api.together.ai/v1`, `TOGETHER_API_KEY`; broad open-model catalog, paid-only $15 deposit).
  **DeepInfra** (`https://api.deepinfra.com/v1/openai`) and **Hugging Face Router**
  (`https://router.huggingface.co/v1`, `HF_TOKEN`) are config-ready alternates. Auto-discovery probes
  each endpoint's `/models` with its key and ingests entries into the (currently empty) `open-net`
  pool; empty key slot = endpoint listed but idle. This builds on the existing
  `open_networks`/`_open_net_allowed`/`cmd_probe_open_net` machinery.
- **Cloud APIs** (Gemini and other API-compatible providers) via provider API / OpenAI-compat.
- **Workspaces sync on demand** between all SSH-accessible clients, **per-workspace opt-in**, and stay
  synced through the tunnel whenever the peer is reachable.

So there are **three execution transports**: SSH-exec (LAN local), OpenAI-compatible HTTP
(network/WAN/open pools), and provider API (Gemini et al.). LM Studio-the-app is dropped, but
OpenAI-compatible HTTP remains the workhorse for network/WAN/open models.

## Goals

- **G1 — Universal parity.** Any API-compatible model can be a full primary agent: query the catalog,
  dispatch, receive delivery, be interrupted — regardless of native tool-calling support.
- **G2 — Self-service data-plane.** The dispatcher independently tracks/queries/updates its records
  (jobs, ledger, registry, evals, fitness, quota) and returns **condensed findings** to agents.
- **G3 — Workspace sync.** Per-workspace, on-demand + live sync over the existing SSH tunnel.
- **G4 — Token efficiency.** Capped session manifest, condensed reports, compact command grammar.
- **G5 — Speed.** Local-first routing, cached manifest, batched/long-poll reconciliation, no
  per-second polling.
- **G6 — Security.** Dispatcher-owned credentials, privacy domains enforced on every transport, strict
  parsing of any model-emitted command, LAN SSH only (no open ports/mDNS), no argv secret leaks.

## Non-goals / anti-goals

- Not rebuilding the LM Studio local server manager as a dependency; it is retired.
- Not a public internet listener; LAN SSH only.
- Not silent data loss on sync conflicts; never drop a user's or agent's edits without a record.
- Not per-token/per-second network chatter; batch and long-poll.
- Not a token-bloated system prompt; the manifest is a fixed small budget.

## Approaches (resolved)

- **Universal parity mechanism.** Two considered: (A) capability-gated parity (tool-less models become
  dispatch-targets-only) vs (B) universal parity with a **compact text/JSON command protocol**. Chose
  **B**, staged: the command protocol is the fallback for primary models without native tool calling;
  native function-calling is used where the provider supports it. The SSH peer wire protocol remains
  app-to-app JSON job control and is never model-visible. Rationale: user requires *all* primary models
  at parity, and the command protocol is the token-cheapest universal interface.
- **Workspace sync mechanism.** Chose **rsync-over-SSH (or hashed file-diff fallback)** inside the
  existing tunnel; per-workspace peer list + `shared` flag; last-writer-wins with a
  `.cowcat.ai-conflicts/` sidecar for diverged files. Alternatives (git-based sync, a shared network FS)
  rejected: git imposes commit semantics on live agent edits; a network FS adds a mount/server and a
  new failure domain.

## Design

### Workstream 1 — Workspace sync over SSH (foundational)

Everything else assumes a coherent shared workspace, so this lands first.

- **Share model:** a workspace gains `shared: true` and a peer list (machine ids from the SSH/peer
  config). Off by default; the user toggles sharing per workspace in the GUI.
- **Sync triggers:** on-demand (open/switch/manual "Sync now") and a watcher while the peer is
  reachable; coalesced, not per-keystroke.
- **Mechanism:** `rsync -az --partial` over the existing SSH tunnel; fallback to a manifest-diff
  (size/mtime/sha256) copy when rsync is unavailable on a peer. Bidirectional with a per-workspace
  authoritative-side hint; both sides converge.
- **Conflicts:** last-writer-wins by mtime; any file diverged on both sides during an offline window is
  preserved — loser copied to `.cowcat.ai-conflicts/<timestamp>-<name>` and an event logged. Never
  silently discard.
- **Excludes:** `.build`, `dist`, `.git` internals, node_modules, large binary/model caches — a fixed
  ignore list to keep sync fast and cheap.
- **Privacy boundary (my call, derived from maximum security):** sharing authorizes ordinary project
  content to reach only the explicitly selected `trusted-LAN` peers; it is **not** blanket replication
  rights. `.env`/`.env.*` (except `.env.example`), private keys, credential stores, dispatcher state,
  and `this-device` prompts/results/attachments are denied by default and cannot be included by an
  agent. Sharing never widens a job's privacy domain or sends workspace content to WAN automatically.
- **Deletion semantics (my call):** use three-way sync state and tombstones, not blanket `rsync
  --delete`. A deletion propagates when the other replica is unchanged since the common baseline. A
  delete-vs-edit divergence keeps the edited file at its original path, preserves the pre-delete copy
  in `.cowcat.ai-conflicts/` when available, and emits a conflict event; no side silently loses content.
- **Security:** reuses authorized peers + key/agent auth; no new listeners; paths confined to the
  workspace root (symlink-escape guarded). Secret exclusions and privacy checks apply to on-demand and
  watched sync alike.

### Workstream 2 — Universal dispatcher transports + parity

- **Capability model (user-resolved: trust self-report + quality tracking).** Replace
  `provider == .lmstudio` literals (ChatModel.swift:1126/1149/1206/1267, Providers.swift) with a
  per-model capability set: `supportsTools`, `supportsDispatcher`, `supportsStream`, `supportsInterrupt`.
  **Trust the model's self-reported capabilities** (no expensive probing at discovery), and maintain a
  **quality registry + agent post-reports** to gauge real effectiveness over time. This maps to the
  dispatcher's existing `fitness_record` / `quality` / `evals` stores; selection blends self-reported
  capability with observed quality. The primary agent's capability set always includes full dispatcher
  access; it is excluded from the dispatch-eligible target pool.
- **Capability provenance and defaults (my call):** authenticated peer manifests, provider metadata,
  and explicit user configuration supply self-reported task capabilities (for example code, reasoning,
  context size); they are stored as labelled claims, not silently treated as measurements. Adapter-owned
  transport facts remain authoritative: `supportsTools` requires both model support and an implemented
  native-tool adapter, `supportsDispatcher` describes the app-provided native/fenced interface, and
  `supportsInterrupt` belongs to the primary-turn controller rather than a model's text claim. Missing
  claims remain `unknown`; only baseline text generation is assumed, unknown capabilities cannot satisfy
  a hard routing requirement, and quality/post-report observations accumulate separately. No expensive
  discovery probe is added.
- **Transport 1 — SSH-exec (LAN local):** `ssh <peer> <pinned-entrypoint> <subcommand>`, job JSON on
  stdin, one `schema:1` JSON result on stdout, logs on stderr. Bounded long-poll (`queue wait
  --timeout`) or batched per-peer reconciliation — no per-second polling. **Includes the still-unbuilt
  v2 A1/§D mesh and proxy-job contract**, not merely an SSH call: peer manifests, pinned entrypoint,
  idempotent submission, private executor IDs, unknown-timeout reconciliation, durable result retention,
  fencing, and `max_hops:1` are all required.
- **SSH worker authority (my call, from the shared-workspace requirement):** a dispatched SSH worker is
  an agent session, not prompt-only inference. The pinned entrypoint launches the peer's configured
  runner with the assigned synced workspace as its root. It may read/write regular files inside that
  root and return progress/result through the peer protocol; it cannot escape through symlinks, read
  dispatcher credentials/state, re-delegate, mutate registry/quota/ledger, or issue another dispatch.
  Workspace edits return through normal sync and conflict handling. The model never receives raw SSH or
  arbitrary shell control through the dispatcher entrypoint.
- **Transport 2 — OpenAI-compatible HTTP (network/WAN/open):** native function-calling where the
  endpoint supports it; otherwise the model emits the compact command protocol (below) and the app
  parses it. This is what gives WAN/open-pool models dispatcher parity.
- **Transport 3 — Gemini/provider API:** add tool transport to `streamGemini` (B1) and ungate delivery.
- **Compact command protocol (universal primary fallback):** a single fenced block the model can emit
  and the app can parse deterministically. Fixed minimal grammar (verb + JSON args), e.g.
  `query capabilities`, `dispatch {task, needs, privacy, priority, delivery, schedule}`,
  `report {scope}`, `status {id}`, `cancel {id}`. Strictly parsed and sandboxed; unknown verbs fail
  closed; no shell interpolation. This is the token-cheap universal interface.
- **Tool-less follow-up loop (my call, required for parity):** after a valid fenced command, the app
  executes it and automatically returns a compact synthetic result to the same primary for another
  turn, just as it does for native tool calls. This repeats until the model answers without a command,
  the user cancels, or the existing turn's command/deadline/cost bound is reached. Commands are
  idempotency-keyed where appropriate, malformed/unknown commands return a structured error, and an
  exhausted bound surfaces an explicit error rather than looping or charging indefinitely.

### Workstream 3 — Session lifecycle + condensed reporting

- **Start-of-session manifest (workflow step 1/3).** One short injected block per session when dispatch
  is enabled: model counts by capability class, the 4–5 verbs, the privacy/priority/schedule/delivery
  flags, and "call `capabilities`/`report` for detail." Hard token budget (target ≤ ~120 tokens),
  clarity over brevity where they conflict. Cached; refreshed on catalog change, not per request.
- **Condensed reporting (`report` verb).** New `dispatcher report` returning a tight digest — open
  jobs + states, tokens/cost this session, quota headroom by family, and top capability findings —
  instead of raw ledger dumps. JSON for the app, a 5-line text form for small models.
- **Record mutation authority (my call, least privilege):** agents never edit store files directly. A
  primary may create/schedule/cancel jobs it owns, query condensed views, request refresh/eval, and
  append a post-report linked to one of its completed jobs. Execution alone writes usage ledger facts;
  refresh writes validated observation overlays rather than the signed static registry; the dispatcher
  owns eval scoring and aggregates post-reports into quality/fitness. Agents cannot rewrite ledger,
  quality, fitness, eval results, signed policy, another controller's jobs, or quota. Quota and static
  policy changes remain local-user operations. Every accepted mutation is validated, controller-scoped,
  and audited.
- **Delivery ladder (step 6/7).** `notify` → `inject` (next natural round, claim/ack) → `push` (idle
  watcher) → `interrupt` (urgent; primary-turn controller holds veto with hysteresis + cost guard).
  Provider/route-independent via the proxy-job model (works whether the executor is local, LAN, or WAN).
- **Timeout = notify (step 8).** A timed-out job emits a completion-style event through the same ladder
  so the agent learns of it without polling.

## API-surface change summary

- `Provider` enum is retired as a *gating* mechanism; models carry a capability set instead.
  (Network/WAN/Gemini providers remain; only the LM Studio *dependency* is removed.)
- New dispatcher verbs: `report` (condensed), and a stable `capabilities` manifest for session start.
- `interact`/`queue submit` requirements-first (already C1): `needs/privacy/priority/delivery/schedule`.
- Workspace model gains `shared` + peer list; new sync commands (`sync now`, share/unshare).
- Peer protocol is stdin-JSON-only; large local payloads already use stdin/file (C1).

## Versioning, tests, shipping

- App minor bump per workstream; dispatcher `VERSION` + `DispatcherCoreInfo.version` bump with
  data-plane/transport changes; changelog + GUIDE revision each release.
- Tests: capability-gating unit tests (parity matrix across providers), command-protocol parser
  (valid/malformed/injection), condensed-report shape/size cap, sync conflict + symlink-escape +
  offline-window tests, delivery-ladder and timeout-notify tests. Keep suites fast (the `_Harness`
  pattern from C1).

### Workstream 4 — LM Studio migration (user-requested plan)

LM Studio is dropped as a **required dependency**, but the user wants a **migration/re-integration
plan**, not a permanent removal. Plan: keep LM Studio as one optional OpenAI-compatible local endpoint
among others (Ollama, llama.cpp, vLLM). Provide a migration that (a) imports existing LM Studio model
lists/server settings into the new endpoint+workspace model, (b) maps the retired `lms`-CLI wake/load
helpers onto the generic OpenAI-compatible transport, and (c) reuses the LM Studio model files on disk
so no re-download is needed. **My runtime/format call:** inventory both GGUF and MLX files without
converting weights; serve them through an explicitly configured compatible external OpenAI-compatible
runtime (for example llama.cpp for GGUF, an MLX server for MLX, or the optional LM Studio server). W4
does not introduce another runtime manager. A model whose format has no configured compatible runtime
remains inventoried but unavailable with an explicit reason; migration never silently converts or
re-downloads it. Until migrated, an existing LM Studio install keeps working as a generic local
endpoint. This is deliberately **last** in the build order so it does not block parity.

### Standing item — frozen Drive backup

Preserve a **frozen copy of the entire cowcat.ai (bionic) dataset on Google Drive** as a backup:
a timestamped snapshot (source, Dispatcher, Mobile, docs, `.engramory-memory`, `.plans`, registry/state
minus secrets) uploaded to the maintainer Drive account. Keys/tokens are excluded from the snapshot.

## Build order (approved dependency order; builder-check correction applied)

1. **W1 workspace sync** (foundation; secret exclusions + deletion tombstones).
2. **W2a capability model + manifest** (session-start block; retires provider gating).
3. **W2b OpenAI-compatible tool transport + compact command protocol** (universal parity).
4. **W2c Gemini tool transport** (B1 parity).
5. **W2d LAN mesh + proxy jobs** (the unimplemented v2 A1/§D layer; explicit prerequisite for
   route-independent cross-host delivery).
6. **W2e open-net ingestion** (OpenRouter/Groq/Together auto-discovery + key slots) — may parallel
   W2d/W3a once W2b supplies the common HTTP transport.
7. **W3a `report` + condensed data-plane.**
8. **W3b delivery ladder** (inject → push) + timeout-notify, after proxy-job reconciliation is stable.
9. **W3c interrupt** (urgent preempt with veto/hysteresis).
10. **W4 LM Studio migration** (last; non-blocking).

## Decisions log

- Universal parity with a compact command protocol (user: *all* models at parity) — approach B.
- Three transports; OpenAI-compatible HTTP retained for network/WAN/open pools (user scope correction
  2026-12-18); only the LM Studio *product dependency* is dropped.
- Workspace sync = per-workspace opt-in, rsync-over-SSH, last-writer-wins + `.cowcat.ai-conflicts/`.
- Manifest token-capped but clarity-first (user step 1).
- Timeout notifies through the delivery ladder (user step 8).
- **User-resolved 2026-12-18:** (1) primary agent = local/LAN-peer/API-WAN orchestrator, **never an
  incoming-dispatch target, never SSH-exec** (corrects the earlier full-pivot assumption); (2) open-net
  = OpenRouter/Groq/Together auto-discovery + key slots (DeepInfra/HF alternates); (3) primary runs
  local, LAN-peer, or API/WAN; (4) trust self-reported capabilities + quality registry/agent
  post-reports; (5) frozen Drive backup of the dataset (executed as a standing item); (6) LM Studio
  migration added as a planned workstream.
- **Builder-check triage (Kimi K3.1 Pro, 2026-12-18):** all eight questions resolved without
  reopening user decisions. The mesh/proxy-job layer was already implied by approved cross-host scope
  and is now explicit as W2d. The remaining resolutions above are my calls: secret/`this-device`
  exclusions, three-way deletion tombstones, workspace-capable but least-privilege SSH workers,
  automatic bounded tool-less follow-up turns, capability provenance/unknown defaults, controller-
  scoped record mutations, and GGUF+MLX import through external compatible runtimes.
- **My calls (defaults, can override):** rsync sync engine with hashed-diff fallback; last-writer-wins
  conflict policy + `.cowcat.ai-conflicts/` sidecar; manifest token budget ~120; "API-compatible" =
  OpenAI-compatible; one umbrella design doc for the interlocking workstreams; the three open-endpoint
  picks (OpenRouter/Groq/Together) and their key env var names; all builder-check resolutions listed
  immediately above.
