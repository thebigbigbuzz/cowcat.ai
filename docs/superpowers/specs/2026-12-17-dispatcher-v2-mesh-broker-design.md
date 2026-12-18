# Dispatcher v2 — LAN-side mesh broker — design

Date: 2026-12-17 · Status: **draft v2, awaiting user approval** (brainstorming gate)
Supersedes: v1 controller roadmap stages 3–5; prior v2 draft superseded by this revision
Approach: **extend the v1 controller (queue + claim/ack) into a mesh broker over SSH remote-exec,
with a proxy-job model and an explicit distributed submission/reconciliation protocol.**

Revision note: this version folds in two independent reviews — gemini-3.8-flash and Kimi K3.1 Pro —
plus adjudication. The reviews agreed the v1/v2 direction is sound but the prior draft was not
**implementation-ready**: it lacked the distributed-systems contract. Resolved here: transport **Option A
(SSH remote-exec, stdin JSON)**, proxy-job ownership, `local-only` peer ingress, catalog/observation
separation, resource/failure taxonomy, and an explicit distributed state machine.

## Intent and why

The dispatcher's ultimate goal (user directive) is **optimal user interaction time for the local primary
agent**: keep it light while heavy or specialized work is queued or directed to local-minor, LAN-peer, or
remote/paid models, with results delivered by a mode the agent chooses at dispatch time.

v1 shipped a *general controller*: one primary fans out handoffs, keeps working, receives results via
`notify` (with `inject`/`push` staged; **`interrupt`** added in v2). v2 turns it into a **LAN-side mesh broker**: the primary submits
**job descriptions + requirements**; the dispatcher owns selection, balancing, and delivery across local,
LAN-peer, and WAN pools. Strict path: **user → primary agent → dispatcher → job out → results →
dispatcher → primary agent**. When dispatch is enabled, all agent sessions are automatically directed.

Why now: v1 is merged and gives us the substrate (canonical job record, claim/ack, controller identity,
per-model load). The parity gap (Gemini) and reachability gap (session-less LM Link) are verified. The two
reviews confirm the architecture and pin down the distributed contracts this revision now specifies.

## Goals

- **Requirement-first submission.** The primary submits needs (complexity, privacy, capability, priority),
  not a model choice. The dispatcher selects model + route. `--model` is a documented escape hatch.
- **One mesh catalog** across pools — gemini (WAN), lmstudio-local, lmstudio-cloud, open-net, LAN peers —
  where every entry carries model info, **capability verification**, **load**, and **token budget**,
  enough to balance dozens of small and large models. **Static facts and observed facts are separate.**
- **Access routes per model**, including **peer routes reached over LAN SSH remote-exec**, so a LAN/LM
  Link model is reachable **without an active LM session** (the local `lms` daemon is never a single point
  of failure for peer routing).
- **Gemini at feature parity** on the primary side: tool transport through the Gemini stream + ungated
  delivery/injection (`supportsTools` = model **and** transport capability).
- **Agent control verbs:** dispatch-and-continue until interrupted/notified (`notify`/`inject`/`push`/
  `interrupt`); **queue-for-later** (hold/schedule via `run_after`); **priority-override** as
  dispatcher-honored metadata; and **one self-rescan verb** to update the dispatcher's internal arrays.
- **Active interrupt:** an urgent `priority` completion can **preempt the live primary turn** (cooperative
  cancel-and-restart via the primary-turn controller) — the highest delivery tier, gated by priority +
  safety hysteresis + cost, with the controller holding veto.
- **Cross-host interoperability over LAN SSH tunnels only, maximum security, no LAN-bound ports**, using a
  proxy-job model with idempotent submission, at-least-once execution, and effectively-once delivery.
- Delivery options shown to the agent are the **live-available set at dispatch time**; standing instructions
  stay **token-lean with measured byte ceilings**.

## Non-goals

- No distributed transaction or shared database. **Each host exclusively owns its local records.**
- No change to `lms` as the model-management control plane; the dispatcher remains router/ledger/queue/catalog
  owner.
- No second public ID space, no speculative index. Peer **executor** job IDs are internal.
- Not an RPC mesh for arbitrary messages — only model-resource distribution and job routing.
- Peers never re-delegate received job to another peer (`max_hops: 1`).
- No peer is ever a paid/WAN proxy for foreign work: peer ingress is `local-only`, and B never routes
  foreign work to paid/WAN on B's billing.

## Anti-goals

- Do not let the primary's token cost grow with the catalog; byte ceilings asserted in tests.
- Do not drop results because a route/model became unavailable; every terminal proxy job stays collectible.
- Do not let budget fields relax hard gates (RPD/RPM/TPM/billing stay fail-closed); budgets are soft inputs
  layered over gates.
- Never route the primary's own model as worker duty; a push/interrupt turn is the primary *receiving* its
  result.
- Never advertise `inject`/`push`/`interrupt` to a model+transport that can't take it.
- Never interrupt a live primary stream **except** for a `priority` completion passing an urgency/cost/
  hysteresis gate, requested through the primary-turn controller (which holds the veto); never hard-abort
  a turn or interrupt mid-tool-loop/mid-user-typing (degrade to `inject`/`notify`).
- Never keep a live generation under a delivery-style lease that can blindly requeue/fail it (leases are
  separated; execution survives SSH/A failure for recovery).

## Constraints

- Stdlib-only Python core; same state-home, flock, temp+fsync+atomic-rename; never commit `config.json`/
  `state/`/`*.pyc`.
- Dispatcher and app versions stay in sync (selftest asserts it).
- All delivery-state mutations go through router commands; watchers/injection never write core JSON directly.
- **Peer transport is SSH remote-exec only, stdin JSON.** No dispatcher port is ever bound to the LAN.
- Peer SSH is locked down: dedicated key, `authorized_keys command=` pinned to a fixed entrypoint, never
  execute `SSH_ORIGINAL_COMMAND`, `restrict`/no-forwarding/no-pty, known-hosts, `BatchMode`,
  `IdentitiesOnly`, timeouts, scrubbed remote env.
- **Lock hygiene:** no network I/O under `state_lock`; bounded lock acquisition with measured backoff;
  batch/throttle heartbeats; split execution vs submission vs delivery leases.
- Token budget is a hard goal: measured UTF-8 byte ceiling for the standing prompt and tool schemas, in tests.

## Approaches (resolved)

- **Transport: Option A — SSH remote-exec over stdin** (recommended by both reviewers). B is invoked as
  `ssh <peer> <fixed-entrypoint> <subcommand>` with the payload on stdin and exactly one `schema:1` JSON on
  stdout (logs to stderr). No HTTP ingress daemon; reuses every existing gate on B; LAN port surface stays
  SSH-only. Option B (localhost HTTP behind tunnel) rejected: daemon supervision/port lifecycle not justified
  and contradicts the no-daemon core.
- **Ownership: proxy-job model.** A owns a public proxy job (conversation dedup, primary-facing claim/ack);
  B owns a private executor job + local admission/execution. A persists B's terminal result into the proxy,
  then A-side claim/ack proceeds. B never exposes its executor IDs publicly and never consumes B's WAN/paid
  for foreign work.
- **Catalog: static vs observed.** Signed registry/static policy stays immutable; peer manifests, reachability,
  load, and probes live in mutable state overlays (async, TTL-cached).
- **Build order (adopted — Kimi):** C0+contracts → (B1 tool transport ∥ C1 local verbs) → B2a inject →
  A1 mesh → B2b push → B3 interrupt.

## Design

### 0. v1 pre-requisite (Critical — land first)
- **Make queue idempotency atomic.** Today the dedupe check (`router.py:4851`) and the insert (`router.py:4909`)
  are separate lock scopes; concurrent same-key submissions double-submit (reproduced 5/5). Check-and-insert
  becomes **one locked transaction** with a uniqueness constraint on `(controller, idempotency_key)`.
  Required before SSH retries can rely on idempotency.
- **Never rewrite the signed bundled registry** during refresh/probe (`router.py:3736/3970/4085`); route all
  mutable discoveries to state overlays. Fix before A1's catalog work.
- **Locked, fenced runner recovery** (`router.py:5134`): recovery uses `state_lock` read-modify-write and an
  attempt/fencing token checked on worker completion.

### A. Mesh catalog & routes

**Separation of facts.** The signed `registry.json` holds **static** policy + model *capabilities/limits* and is
immutable in-place. All **observed** mesh facts (peer manifests, reachability, load, budget residual, probe
results) live in mutable state overlays, keyed and **bound to the authenticated peer instance** and schema/
protocol-version validated.

**Access routes.** Each model entry carries routes; `local` is a direct endpoint on this host. A **peer route**
is an SSH remote-exec target, not an `http://` endpoint:

```
{"routes": [
  {"kind": "local", "endpoint": "http://127.0.0.1:<port>/v1/chat/completions"},
  {"kind": "peer-ssh", "peer": "<peer_id>",
   "ssh": "user@peer.lan", "entrypoint": "/abs/path/router.py",
   "alive": true, "last_seen": "..."}
]}
```

Routing to a peer = `ssh <peer> <entrypoint>` with an envelope on stdin; no dependency on this host's `lms`
daemon being up. `lms ls` still seeds local inventory where available.

**Async TTL manifest cache.** Peer capabilities are refreshed **asynchronously** (background rescan), never
synchronously inside a primary turn. **Split freshness:** static capabilities cache long; volatile load/budget
expire fast (TTL `~5 min`). Expiry means **unknown**, neither live nor dead; B remains authoritative at
admission; a stale cache only ranks candidates. Add per-peer in-flight caps, backoff, and circuit breakers so
a saturated peer isn't thundering-herded.

**Load & budget as soft inputs.** `load` (queue depth/concurrency/running) and token-budget residual are soft
balancing signals layered **over** hard gates (RPD/RPM/TPM/billing still fail closed). Note: residual-budget
bookkeeping per model is net-new work (v1 tracks per-(day,family) only).

**One self-rescan verb.** Consolidate `sync_local`/`refresh(+probe)`/`probe_open_net`/`dispatcher_refresh_registry`
into one `dispatcher refresh [--pools ...]` + one tool. Legacy flags alias.

**Resource bounds.** Cap envelope/result sizes, concurrent SSH sessions, manifest probes, and auto model-load
probes. **Failure taxonomy:** `rejected_before_acceptance` | `accepted` | `terminal` | `unknown`. Only
`rejected_before_acceptance` permits another destination; `unknown` never fails over silently.

### B. Delivery completeness + parity

- **B1 — Gemini tool transport.** `streamGemini` accepts tool definitions and routes tool calls through the
  dispatcher envelope. The `provider == .lmstudio` gates (ChatModel ~1126/1149) become a **model+transport**
  capability (`supportsTools`), not a provider literal. Delegate (queue/call/handoff/paid gate) stays neutral.
  `inject` is advertised to Gemini only after parity lands.
- **B2 — passive notification (`inject`, then `push`).** Provider-neutral; the proxy-job handoff makes
  injection **route-independent** (works whether the executor is local or a peer). `inject` = natural-round
  injection honoring claim/ack; `push` = idle watcher (startup/wake scans, main-actor rechecks, persist-before-
  ack, coalescing, never preempt a stream). Staged behind B2a.
- **B3 — active interrupt (primary-turn controller).** An urgent `priority` completion may **preempt the
  live primary turn** — cooperative cancel-and-restart of the streaming Task (`guard ... !Task.isCancelled`),
  keep-or-discard partial per policy, inject a compact urgent notice, start a fresh turn re-injecting the
  user's ongoing context. The controller (ChatModel, the primary's owner) holds **veto**: it declines while
  the user is mid-typing / mid-tool-loop / an interrupt fired too recently, degrading to `inject`/`notify`.
  Gated by priority + safety hysteresis (never rapid-fire) + provider cost (a started Gemini/OpenAI request
  is already billed; partial output is forfeited). Works across the mesh (a peer's urgent result can preempt)
  and is advertised in the live-available set only when the controller can preempt.
- **Delivery guarantees preserved explicitly:** deleted/inactive-controller → orphaned workspace notification;
  durable conversation insertion **before** ack; coalescing of simultaneous completions; retry/purge
  interaction defined; push stays staged.

### C. Job verbs (requirements-first)

`dispatcher_interact` (and `cmd_interact`) move from selection args to **requirements**:

```
needs       complexity/capability hints (reasoning, code, json, long-context)
privacy     this-device | trusted-LAN | wan-allowed      (explicit domains, not ambiguous local/private/remote)
priority    normal | priority     (queue-jump + cost-ladder override; safety gates always apply)
delivery    live-available set at dispatch (notify → inject → push → interrupt as built)
schedule    run_now | run_later | at:<ISO>              (exposes existing run_after)
```

Selection (model + route) is the dispatcher's job using load + budget + capability + policy + privacy domain.
`--model` stays an escape hatch, still barred from dispatch duty.

**Priority-override** = job-description metadata honored by the dispatcher (queue-jump + cost-ladder),
with hard safety gates (billing, duplicate-work, primary refusion) unchanged.

**Hold / schedule** exposes `run_after` (already honored in `_queue_claim`) as a first-class UX.

**stdin JSON.** Migrate large local `interact` payloads to stdin/files (not argv). The peer protocol is
stdin-JSON-only.

### D. Cross-host distributed submission protocol (centerpiece)

**Transport.** A calls `ssh <peer> <fixed-entrypoint> <subcommand>`; payload/ids/cancel/wait all over stdin;
one `schema:1` JSON on stdout; logs on stderr. No per-second/per-job SSH polling: use bounded long-poll
(`queue wait --timeout`) or a **batched per-peer background reconciliation**.

**Authenticated entrypoint.** The peer's `authorized_keys` line for the mesh key is pinned via `command=` to a
fixed absolute entrypoint with the `peer_id` bound; `restrict`, no-forwarding/no-pty; `SSH_ORIGINAL_COMMAND`
never executed. Known-hosts, `BatchMode`, `IdentitiesOnly`, connection/read timeouts, scrubbed env, bounded
stdout/stderr. The entrypoint exposes **narrow peer-only verbs** (submit/get/wait/cancel/result), never generic
remote queue administration. Each dispatch carries an authenticated origin; the peer verifies it.

**Proxy-job state machine.** A persists its public proxy job **and idempotency key before** any SSH. B
atomically deduplicates on `(authenticated_peer, origin_job_id)` (idempotent submission). A persists B's
executor ID (`executor:<peer>:<B-job-id>`, kept **internal** to A and B — the public ID space stays single).
Result transfer: B retains the terminal result **until A confirms a durable fetch** (explicit pull/long-poll,
not an undefined push); A atomically persists the result into the proxy job, **then** normal A-side
claim/ack begins (A does not claim/ack B's delivery directly). Purge exempts unconfirmed peer executor jobs.

**Timeout/reconciliation.** A timeout after possible acceptance is **`unknown`**, never immediate failure or
failover; reconciliation retries the *same* `(peer, origin_id)` and checks for an existing executor job.
Definite rejection (`rejected_before_acceptance`) may fall back to another destination. Restart recovery is
defined: A reconciles each in-flight proxy against its peer. Cancellation-vs-terminal race is explicit in the
crash matrix (`cancel-wins` if not yet terminal; otherwise result is retained).

**Security & privacy domains.** Explicit meanings: `this-device` (never leaves host), `trusted-LAN` (SSH-tunnel
peers, `local-only`), `wan-allowed` (only A's own credentials buy WAN). **Encryption does not make B a trusted
prompt recipient** — so peer ingress is **`local-only`** for the *model*, and this is enforced on **initial
selection and every fallback/retry**. B's primary exclusion uses **B's own authenticated active-primary
registry or a conservative peer-model allowlist** — never A's environment. Specify key→peer ACLs, allowed
models, per-peer concurrency/quota, prompt/result byte limits, and retention.

**Namespaced IDs + hop budget.** `max_hops: 1`; a peer never re-delegates received work. Job IDs are high-
entropy; provenance (origin fingerprint) rides along but is **not** authorization; uniqueness is enforced
atomically on `(origin_peer, origin_job_id)`.

**Honest guarantees.** **Idempotent submission; at-least-once execution (deduped by B); effectively-once
conversation delivery (A's proxy + claim/ack + conversation dedup).** Not "exactly-once remote execution."

**Lease/fencing discipline.** Execution, remote-submission, and delivery leases are **separate**. A live
generation is never requeued by a delivery-style expiry. Stale-execution detection uses PID/liveness checks +
an attempt/fencing token; B's runner supervises execution and the B job **survives SSH/A failure** so A can
recover it after restart. A reaps its SSH clients and B's abandoned wait requests, not live inference.

Locking: bounded acquisition (evidence-chosen, not blanket sub-second), no network under the lock, batched
heartbeats, and a plan to move per-worker per-second fsync writes to a batched/throttled cadence for dozens
of workers.

### API-surface change summary

| Surface | v1 | v2 |
| --- | --- | --- |
| `dispatcher_interact` | task/prompt + selection args, delivery=notify | **requirements-first** (`needs`,`privacy` domain,`priority`,`delivery`,`schedule`); selection moved behind broker; `--model` = escape hatch |
| `delivery` enum | notify | grows **notify→inject→push→interrupt** as each lands; live-available set projected at dispatch |
| `dispatcher_result/updates/jobs/inbox/cancel` | stable | **stable** — id-based; job record canonical |
| `dispatcher_refresh_registry` | refresh existing entries | **one self-rescan verb** (models/capabilities/tests/routes); legacy flags alias |
| catalog/mesh + peers | none | **new**: ssh remote-exec routes; async TTL peer manifests; load/budget/residual + privacy-domain views |
| internal CLI (router.py) | submit/claim/ack/dispatch/call/stream/... | **peer-only entrypoint verbs** (`submit/get/wait/cancel/result`, stdin JSON) + refresh/hold/schedule/priority wrappers; no broad new public CLI family |
| cross-host protocol | — | **proxy-job + distributed submission/reconciliation** (idempotent submit, unknown-timeout reconciliation, result retention) |

### Versioning, tests, shipping

- Dispatcher version bump on merge (exact number vs 0.7.0 to confirm at plan time). Bump `VERSION`,
  `DispatcherCoreInfo.version`, run `bump_version.sh`; selftest asserts match.
- Full dispatcher unittest suite + app selftests; `release_check.sh`.
- **Required acceptance tests (extended):**
  - **v1 pre-req:** concurrent same-key submission → exactly one job (the former race); registry refresh
    never mutates the signed bundle; recovery fenced (no surviving worker commits after requeue).
  - **A:** peer route works over SSH remote-exec with `lms` down; dispatcher port never LAN-bound
    (unauthenticated tunneled call rejected by pinned entrypoint); static registry never mutated by probes;
    stale/`unknown` manifest not treated as live; load/budget are soft inputs over hard gates; self-rescan
    updates observations only.
  - **B:** Gemini tool transport through `streamGemini`; `supportsTools` is model+transport; inject advertised
    to Gemini only after parity; claim/ack + recovery (re-run v1 matrix); push idle-only, persist-before-ack,
    coalescing; interrupt preempts a live turn only for gate-passing `priority` (veto + hysteresis + cost
    tested; mid-typing/mid-tool-loop declines).
  - **C:** requirements-first selection (no `--model` needed; primary refused; privacy domains respected);
    priority honors queue-jump + cost-ladder while billing/dup gates still fire; hold/schedule honors
    `run_after`; legacy string batch items decode; large payloads migrate to stdin/files.
  - **D (distributed):** idempotent submit (concurrent retries → one remote job); `unknown`-timeout reconciles
    to the same `(peer,origin)` not a second job; A persists B terminal result then claims/acks; B retains
    result until A's durable-fetch confirm; cancel-vs-terminal race explicit; `max_hops=1` (peer never
    re-delegates); foreign work never routed to paid/WAN on B; B uses its own primary-exclusion source;
    SSH entrypoint pinned (no `SSH_ORIGINAL_COMMAND`, no arbitrary shell); SSH client/zombie reaping;
    prompt/result/byte + concurrency limits enforced.
  - Standing-prompt and tool-schema byte ceilings (worst-case policy lists).

### Recommended build order (adopted — Kimi)

- **C0 — contracts + v1 pre-reqs:** requirements schema, privacy domains, wire/proxies/ownership/security
  contracts written down; implement the **atomic idempotency**, **signed-registry separation**, and **fenced
  recovery** fixes first (Critical v1 work).
- **B1 ∥ C1:** B1 = Gemini tool transport (`supportsTools`); C1 = local requirements-first verbs, priority,
  hold/schedule, stdin-JSON migration — independent, can run in parallel.
- **B2a — inject** (route-independent via proxy job).
- **A1 — mesh:** catalog/observation separation, peer manifests, ssh remote-exec transport, requirements-
  based route selection across pools.
- **B2b — push** (idle watcher), after cross-host payload delivery is stable.
- **B3 — interrupt** (primary-turn controller / preemption), last, once push is stable.

## What's left to the builder (planning decisions)

- Exact new field/flag names on `cmd_interact`/queue-submit and refresh/hold/priority/peer verbs (conventions:
  success JSON to stdout `schema:1`; failures one JSON on stderr).
- The peer wire envelope schema (submit/get/wait/cancel/result) and protocol version negotiation.
- `authorized_keys` provisioning flow for mesh keys and the `peer_id` binding convention.
- Whether residual-budget bookkeeping is per-model (A1 sizing).
- The exact version string.

## Decisions log

Confirmed in conversation / reviews (2026-12-17):

- Workflow approved: brainstorm → design doc → approval → writing-plans → build. **This doc is the pending gate.**
- Mesh-broker north star; strict user → primary → dispatcher path.
- **Peer transport: SSH remote-exec only (Option A), max security, no LAN-bound ports; stdin-JSON; pinned
  entrypoint.** (User: "real cross host ... ONLY via LAN SSH tunnel. MAXIMUM SECURITY.")
- **Proxy-job model; A delivers (claim/ack after persisting B's result), B executes + retains until durable
  fetch; B never re-delegates (`max_hops:1`).** (Kimi-adjudicated.)
- **Peer ingress `local-only`** (strengthened from `tier=free` per Kimi), enforced on selection + all
  fallbacks; B uses its own primary-exclusion source; B never spends WAN/paid on foreign work.
- **Build order = C0+contracts → (B1 ∥ C1) → B2a inject → A1 → B2b push** (Kimi's corrected order adopted).
- Priority-override = job-description metadata (queue-jump + cost-ladder), safety gates always apply.
- Delivery priority: `inject` first, `push` staged (my call).
- **Active interrupt = option (b): fourth delivery tier + primary-turn controller, priority-gated, ChatModel
  veto (user approved 2026-12-17).** Amends the "never interrupt a live stream" anti-goal with a deliberate,
  gated exception; `interrupt` is advertised only when the controller can preempt.
- **v1 Critical pre-reqs to land first:** atomic idempotency (5/5 race), signed-registry separation, fenced
  recovery.
- Review adjudication calls recorded in `.plans/review-synthesis-2026-12-17-dispatcher-v2.md`.
