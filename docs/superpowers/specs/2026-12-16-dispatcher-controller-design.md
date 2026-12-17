# Dispatcher as a general controller — design

Date: 2026-12-16 · **Revised 2026-12-17** per external review
(`.plans/review-report-2026-12-17-dispatcher-controller.md`, Kimi K3.1 Pro)
Status: Revised, awaiting approval
Approach: **1 — extend the existing queue as the controller substrate** (approved in conversation; reconfirmed by review)

## Intent and why

The dispatcher core currently routes and queues single calls; the issuing agent
must poll for results (`dispatcher_result` / `queue wait`). This redesign turns it
into a *general controller*: one primary agent fans out several independent
**handoffs**, keeps working on its own turn, and receives results either by being
**interrupted when the work completes** or by **collecting output when it asks**.
The delivery behavior is chosen by the agent **at dispatch time** from the options
that are actually available *that moment*. The standing orchestration context
reaches every agent in cowcat.ai cheaply whenever the dispatch selector is on.

Why now: the primitives we need already exist (durable queue, kqueue idle-watch,
an inbox-injection loop, a compact capability manifest). We are adding the
controller layer on top, not building a parallel system.

## Goals

- A single primary agent can own several independent in-flight handoffs at once
  and keep working instead of blocking.
- Completion reaches the primary via a **delivery mode chosen at dispatch time**:
  `notify`, `inject`, or `push` (later stages).
- Delivery options presented to the agent are the **live-available set** at the
  moment it dispatches; the chosen mode degrades via a defined fallback if it
  becomes unavailable before completion.
- **Exactly-once durable insertion into a conversation** (not "exactly-once model
  consumption"): a handoff's completion is inserted into its owning conversation
  once, survives crashes and restarts, and is never lost or duplicated.
- Orchestration state is communicated to every agent in cowcat.ai in the background,
  at low per-request token cost, when the dispatch selector is enabled.
- All state stays in the dispatcher's file-backed, flock-serialized, 0600 store.

## Non-goals

- No distributed, multi-machine, or multi-user task system.
- No change to the single-machine/`lms`-thin control-plane boundary (memory:
  queue/resume/state ownership stays in the dispatcher).
- No app-owned queue state; **all delivery-state mutations go through router
  commands** — the app never writes core JSON directly.

## Anti-goals

- **Never interrupt a live stream.** An in-progress generation cannot and must not
  be preempted; `push` fires only when the primary is idle, and falls back to
  `inject` while busy.
- Do not bloat the standing per-request context or tool schemas. Token budget is a
  hard goal with **measured byte ceilings** in tests.
- Do not silently drop a handoff result because a mode became unavailable; every
  terminal handoff stays explicitly collectible regardless of chosen mode.
- No second public ID space, no parallel CLI family, no speculative index (all cut
  by review for v1).

## Constraints

- Stdlib-only Python core; same state-home, flock, temp-file+fsync+atomic-rename
  conventions; never commit `config.json` / `state/` / `*.pyc`.
- Dispatcher and app version strings must stay in sync (selftest asserts they do).
- The capability prompt is paid for on every request: a **measured UTF-8 byte
  ceiling** for the rendered standing prompt, plus a separate ceiling/snapshot for
  tool schemas, both asserted in tests (worst-case policy lists included).
- `lms` stays the model-management control plane; the dispatcher remains the
  router/ledger/queue owner.

## Approaches considered

1. **Extend the existing queue as the controller substrate** (chosen). A handoff is
   a queue job stamped with delivery metadata; the job record is the single
   canonical state. Reuses quota, retries, idempotency, kqueue, inbox, and cost
   settlement. Smallest delta; consistent with "optimize this core."
2. **Dedicated `controller` store, queue stays pure execution.** Cleaner separation
   of "what to run" vs "who owns/delivers," but two stores track overlapping
   lifecycles and must stay consistent — net cost on a single-machine file store.
3. **Inbox-stream model.** Delivery as a stream of completion events to
   per-controller inboxes. Elegant for background communication but over-abstracts
   an already-file-backed system.

We chose **1**. Rejection reasons: 2 buys a consistency tax; 3 adds design surface
for the same result. The review additionally rejected the *mirrored index* variant
of 1 (`state/handoffs.json`) for v1 — see Handoff model.

## Design (v2)

### Handoff model — job-only canonical state

A **handoff** is a queue job carrying delivery metadata. There is **no second
store**: `job.id` *is* the handoff id; results/errors live only on the job.
(`state/handoffs.json` is cut from v1: batches cap at 8, `queue_all()` already
lists/summarizes, and a mirrored index is not crash-atomic with the job file. If
profiling later justifies an index it must be fully rebuildable, hold no
authoritative delivery state or payload, and never gate claims.)

New fields on the queue job:

```json
{
  "handoff": {
    "controller": "<workspace>/<session>",
    "requested_delivery": "inject",
    "delivery_state": "waiting",
    "delivered_via": null,
    "events": []
  }
}
```

- **Execution status stays `job.status`** (`queued/running/succeeded/failed/cancelled`) — the sole execution truth.
- **Delivery state is independent**: `waiting → ready → claimed → delivered`.
  - `ready` is set **in the same job save** as the terminal execution status, so a
    crash can never leave a terminal job without durable delivery state (the
    current inbox write is a second atomic-file operation and *can* be lost — see
    Completion path).
  - `claimed` carries a claim token + short lease via an atomic core
    compare-and-swap under `state_lock`; an expired claim returns to `ready`.
  - `delivered` is set only after the app acknowledges a durable conversation
    insertion. A replay of an already-`delivered` handoff never re-fires.
- **`requested_delivery` is immutable** (the agent's durable request). What actually
  happened is recorded as timestamped events with reasons (`fallback`, `claim`,
  `ack`) plus `delivered_via` — not a scalar "honored" field computed at submit
  time, which cannot describe a later fallback.
- **Controller identity** is an app-generated stable `workspace_id/session_id` —
  never the global mutable workspace id alone (a workspace-scoped completion could
  inject into a *different session* of the same workspace). A model-supplied
  `--controller` may not retarget an app handoff. List/await/cancel/claim/result
  collection are scoped to the issuing controller, following the ownership
  precedent in `cmd_announce`. If the originating session is inactive, results stay
  pending for that controller; if deleted, they surface as orphaned
  workspace-level notifications — never substituted into whichever session happens
  to be active. The push watcher's pane id is ephemeral capability state, not a
  durable identity.

### Delivery guarantee — claim/ack (core-owned)

The v1 `delivered` boolean was rejected by review: read-then-set across Swift and
Python can both observe `delivered=false`, and the existing injection path marks
the inbox read **before** the model request completes (`DispatcherTools.swift`
`pendingNotifications`) — a Stop, session switch, router error, or crash loses the
notice. The protocol is therefore:

1. Consumer calls a core command that atomically transitions `ready → claimed`,
   returning a claim token + lease (single compare-and-swap under `state_lock`).
2. Consumer inserts the completion into the conversation **durably** and persists
   a record containing `handoff_id` + delivery generation.
3. Consumer acknowledges through the core; state moves to `delivered`.
4. Expired claim → retry. If the conversation already contains that
   handoff/generation id, acknowledge without inserting again (idempotent replay).

This handles crash-after-claim and crash-after-insert. The guarantee is stated as
**exactly-once durable insertion into a conversation**; model-side consumption
after insertion is at-least-once by nature and deduped conversation-side. All
delivery-state mutations go through router commands; the watcher and injection
loop never write JSON directly (this also reconciles the non-goal above).

### Completion path — one terminal transition, derived hints

- A single core helper performs every terminal transition (success, failure,
  cancellation, **and runner-restart exhaustion** — today that path calls
  `queue_save` directly and skips the inbox append) and sets delivery state to
  `ready` in the same job save.
- Inbox entries and push-event files are **derived hints**, never the durable
  floor. Runner/app startup and kqueue wakeups scan canonical terminal jobs to
  recover missing notifications; kqueue is a wakeup optimization, not an event log.
- Corrupt delivery state **fails closed**: block automatic redelivery and surface
  an error — never interpret corrupt/reset state as "undelivered" (today's generic
  `load_json` quarantine-to-default would silently reopen delivered work).

### Delivery modes and availability semantics

| Mode | Meaning | Advertised when (capability) |
| --- | --- | --- |
| `notify` | Completion notice in the controller inbox; primary collects with existing tools. | Always. Universal floor. |
| `inject` | Notice placed into the primary's context on its next natural model round via the existing loop. | Selector on **and** provider/tool-loop compatible (the injection path runs for LM Studio providers only — a Gemini primary must not be offered `inject`) **and** an injection consumer is running. |
| `push` | A new turn starts in the same conversation when the handoff completes and the primary is idle. | A push watcher is running and capable. **Idle/busy is a delivery-time decision, not an admission filter** — it cannot be known at dispatch and must not gate advertising. |

Three concepts are kept distinct: **capability** (selector enabled, provider
compatible, consumers running), **transient state** (idle/busy, session active),
and the **durable request** (`requested_delivery`, immutable). A long-lived queue
runner never decides delivery from environment flags captured at its start; it
persists `ready` and the current app consumer decides what it can do.

Fallback semantics (all recorded as events):

- `push` while busy → leave a pending `inject` for the **next natural round**; it
  cannot modify a request whose prefixes were already built, and it never
  preempts a stream.
- Normal agent-loop termination is **not** a failed injection loop: completions
  stay pending until a later natural round of the same controller (a job that
  completes after the final round waits for the user's return — expected `inject`
  latency, not loss). Only a stopped/incompatible consumer downgrades to `notify`.
- Every terminal handoff remains explicitly collectible via existing tools
  regardless of mode; `cancelled`, watcher death, selector disablement, provider
  incompatibility, inactive/deleted sessions, app backgrounding and relaunch are
  all defined: nothing is lost, everything recoverable by scan.

### Completion notice payload

The notice carries **id / state / model / bounded excerpt + error**, and instructs
the model to call `dispatcher_result` for full data (correcting the v1 claim that
`pendingNotifications` already carries result data — it emits id/state/model/error
only). "Completion notice delivered" is distinct from "all result bytes consumed";
the canonical result always stays on the job regardless of truncation. Simultaneously
ready `push` completions for one controller are **coalesced into a single new turn**
where possible, so an 8-job batch cannot cause an auto-turn storm.

### Command and tool surface — cut before building (v1)

- **No new general CLI family.** Extend `interact`/queue submission internally with
  handoff metadata (`--delivery`, controller scoping); no second command accepting
  every routing option. `handoff`, `controller list|await|cancel` are cut from v1.
- **Fold waiting into `dispatcher_result`** (batch wait uses one overall deadline,
  not `timeout × ids`). No `dispatcher_await` tool unless real model use proves
  `dispatcher_result` inadequate. Reuse `dispatcher_jobs` / `dispatcher_cancel`
  with handoff metadata and controller scoping.
- **Cut `urgency`** until it changes behavior: existing `priority` already affects
  scheduling; an urgency field that only nudges the model is untestable prompt
  furniture. (Revises the v1 "locked decision".)
- **Batch schema migration:** `tasks[]` items become objects with at least
  `prompt` and `delivery`, while the decoder still accepts legacy strings. Execution
  returns **one result per input item** — including validation/admission errors and
  any honored fallback — never silently skipping a failed item; partial batch
  success is explicit, not atomic-looking. Today's batch hardcodes balanced/medium
  routing and drops failures; both are fixed here.

### Model-visible availability path (the real one)

The v1 plan ("agent reads `capabilities --json`") fails because the bridge exposes
only a **300 s-cached** capability prompt and there is no manifest query tool —
cached prose cannot be live. The compliant design:

- At tool-schema build time, project a **freshly fetched delivery-only snapshot**
  (small: available modes + current controller's in-flight count) into the `delivery`
  enum of `dispatcher_interact`; the core still validates and falls back at
  submission. No full JSON manifest is ever injected; no unbounded per-controller map.
- The standing prompt line then only needs to explain **fallback semantics**, not
  repeat the option set.
- If the schema must retain a static enum, an explicit on-demand capability query
  tool replaces the projection — decided in planning against measured byte cost.

### Interaction with existing core behavior (must be preserved and tested)

- **Primary-model exclusion:** reuse `interact`/queue submit so automatic dispatch
  excludes the primary and every fallback is checked; add handoff-path tests for
  both. A push turn is the primary *receiving its own result*, not dispatch duty,
  and must never be routed as a worker.
- **Idempotency:** queue dedupe compares only the raw key today; scope it at least
  to controller. A replay returns the original envelope without changing its
  controller/mode or causing another delivery. Cross-controller dedupe is
  incompatible with one-envelope-per-job unless execution and delivery are
  deliberately separated — do not share a result across controllers by accident.
- **Duplicate-work gates:** preserve the refusal; expose it per batch item. No
  handoff record exists before admission succeeds.
- **Fail-closed admission:** quota/idempotency corruption gates fire during model
  calls, not as a handoff side effect. A queued handoff that later fails admission
  becomes a terminal failed handoff with a durable notification; never create state
  for a submission that itself failed.
- **Cancellation / retry / purge:** all three get delivery semantics. Cancellation is
  a third terminal outcome (missing from v1's enum). In v1, retrying a delivered
  handoff creates a new handoff with `retry_of` rather than resetting delivery in
  place; purge must not be the only cleanup path for canonical state.

### App-side changes (`Sources/CowcatAI`) — staged

- **Stage A (with core):** fix the `pendingNotifications` mark-read-before-request
  bug as part of adopting claim/ack; wire stable controller/session identity.
- **Stage B:** natural-round injection through the existing loop, honoring claims;
  verify session switching cannot inject into the wrong conversation and app restart
  reconciles pending jobs without relying on a past kqueue event. `inject` is
  advertised only after these tests pass.
- **Stage C (`push`, behind `COWCAT_AI_PUSH_WATCH` + dispatch-selector gate):** the
  watcher is a *hint consumer* with startup/wake scans; immediately before starting
  a turn it rechecks controller, active session, and `!isStreaming` on the main
  actor; it persists the completion **before** acknowledging; coalesces ready
  completions; falls back without preempting a stream.

### Versioning, tests, shipping

- Dispatcher → **0.7.0**. Bump `Dispatcher/VERSION`,
  `DispatcherClient.swift DispatcherCoreInfo.version`, run `bump_version.sh`;
  selftest asserts they match. Full dispatcher unittest suite + all app selftests
  before shipping; `release_check.sh` gate applies.

### Required acceptance tests (fault injection, per review)

1. Crash after terminal job save before generic inbox save → recovery scan repairs.
2. Runner restart exhausting attempts → exactly one durable ready failure.
3. Two concurrent consumers claiming the same handoff → exactly one wins.
4. Crash after claim / after durable insertion / after acknowledgement → correct
   retry or idempotent ack at each boundary.
5. App relaunch with no completion event present → canonical scan still recovers.
6. Busy push, watcher loss, selector disablement, incompatible provider (Gemini
   primary), and normal loop termination → defined fallbacks, nothing lost.
7. Workspace switch, session switch, deleted originating session, two windows →
   no cross-conversation injection; orphans surface correctly.
8. Idempotent replay after delivery; same key used by different controllers.
9. Cancellation, retry policy (`retry_of`), purge, partial batch failure, and
   per-item delivery fallback.
10. Primary and primary-as-fallback refusal through every new submission path.
11. Corrupt job/delivery state fails closed rather than resetting to undelivered.
12. Rendered standing-prompt **and tool-schema byte ceilings** (worst-case policy
    lists included).

### Recommended build order (adopted)

- **0. Contract revision** — this document; crash matrix written before code. ✔ done by revision.
- **1. Core durability + delivery primitives** — handoff metadata on `interact`
  submission (job id = handoff id); atomic `ready` on every terminal transition
  including restart exhaustion; recovery scanning; claim/ack with leases. All
  routing/quota/duplicate/idempotency/primary gates preserved. **Ship and test with
  `notify` + explicit collection only.** No watcher, no index, no new CLI family.
- **2. Existing-tool integration + batch correctness** — extend
  `dispatcher_interact/result/jobs/cancel`; backward-compatible object batch items
  with per-item delivery and explicit per-item errors; await folded into result
  collection. No urgency, no controller CLI.
- **3. App-side natural-round injection** — stable controller/session identity,
  durable completion insertion (claim/ack), real live-capability read path
  (provider compatibility + selector state). `inject` advertised only after tests pass.
- **4. `push`, behind the flag** — watcher as hint consumer with startup/wake scans;
  main-actor rechecks; persist-before-ack; coalescing; crash-tested at every
  claim/insert/ack boundary.
- **5. Optional optimizations, only after measurement** — a rebuildable index if
  queue scans demonstrably hurt; new commands/tools only if existing ones fail a
  real use case.

## What's left to the builder (planning decisions)

- Exact CLI flags for handoff metadata on `interact`/queue submit and the internal
  claim/ack command names (conventions established: success JSON to stdout with
  `"schema": 1`; failures one JSON object on stderr).
- Whether live availability is projected into the tool enum or served by an
  on-demand query — decide against measured byte ceilings.
- The delivery-generation format and where conversation-side dedup records persist
  (session store vs core state) — must survive app restart.
- Exact event-file location for push hints if stage C keeps one (a small
  `state/queue/notify/` dir is the leaning); it is a hint, never authoritative.

## Decisions log

Locked in conversation (2026-12-16), revised by external review (2026-12-17):

- The agent chooses the delivery mode **at dispatch time** from the live-available
  set — kept; but availability must reach the model through a real read path
  (tool-schema projection or on-demand query), not cached prose. *(revised)*
- Standing instructions stay token-lean — kept and strengthened: measured byte
  ceilings for prompt **and tool schemas** in tests.
- Batch submissions carry **per-task delivery** — kept, via object batch items with
  legacy-string compatibility and per-item error reporting. *(revised shape)*
- App passes capability flags into the manifest; core computes availability — kept,
  refined: capability vs transient state separated; idle is a delivery-time
  decision, not an admission filter. *(revised)*
- One shared `delivered` mark prevents double-delivery — **superseded**: a boolean
  cannot be crash-safe across two apps and a model request; replaced by core-owned
  claim/ack with leases + conversation-side dedup (exactly-once durable insertion).
- `urgency` as an optional hint — **cut from v1** until it changes behavior.
- Mirrored `state/handoffs.json` index — **cut from v1**; job record is canonical.
- New `handoff`/`controller list|await|cancel` CLI family — **cut from v1**; extend
  existing commands and tools instead.
