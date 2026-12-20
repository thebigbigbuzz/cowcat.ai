# Dispatcher core — expected function report (contract)

This is what the dispatcher **must** do. Judge the code against these
statements; anything that violates one is a finding, and anything that makes one
of them impossible to guarantee is at least a high-severity design finding.

## A. Global invariants

A1. **Single source of truth for spend.** No model call may consume quota or
    money without a matching ledger record. Reserve before dialing; settle
    exactly once; a retry must not double-charge and a failure must not leak a
    reservation.
A2. **Never bypass the gate.** Cache, idempotency, fallbacks, retries and queue
    execution must all pass the paid/approval/quota gate that a first attempt
    would pass.
A3. **Privacy is fail-closed.** Under `--privacy this-device`, `trusted-LAN` or
    Sensitive mode, no request may leave the allowed domain, including
    fallbacks, prewarm, probes, reviews and peer sync. A model whose locality is
    unknown is treated as WAN.
A4. **No secrets at rest in the clear beyond `config.json`**, never in logs,
    dispatch records, queue records, peer snapshots, or error text.
A5. **Crash safety.** A killed process must not corrupt state; a restart must
    reconcile reservations, leases and running jobs deterministically.
A6. **Idempotence where promised.** Repeating the same `--idempotency-key`
    returns the previous outcome rather than re-executing.
A7. **Backwards compatibility.** Existing CLI flags and JSON keys keep working;
    new keys are additive.

## B. Quota and accounting

B1. Per-family RPM/RPD/TPM/TPD are enforced against Pacific-day counters.
B2. Reserved tokens are counted at admission, so concurrent requests cannot
    over-admit a daily cap.
B3. A definite failure refunds; an unknown outcome charges conservatively.
B4. Stale reservations older than their TTL are reconciled on the next run.
B5. Cache hits never consume quota and are reported separately.
B6. Spend accounting prefers reported usage over estimates and marks unpriced
     models rather than silently charging zero.

## C. Routing

C1. `dispatch` returns a primary that passes every hard filter; if none exists
    it fails with a machine-readable reason, never a silent fallback to a
    disallowed model.
C2. The primary conversation model is never selected as the delegate.
C3. Fallbacks are diverse and each is individually admissible at selection time.
C4. Capability floors and `needs` are enforced against registry/live inventory,
    not guessed from names.
C5. Policies (`balanced|fastest|cheapest|best_quality|private|high_stakes`)
    change ordering only, never admissibility, except `private` which forces
    this-device.
C6. Excluded devices, blacklists and circuit-open models never return as
    primary or fallback.
C7. `dispatch` never mutates spend.

## D. Execution

D1. `call` rejects models it cannot execute (session-managed cloud/local ids)
    explicitly instead of attempting them.
D2. `openai-call` resolves the endpoint per provider (LM Studio, llama-swap,
    open-network) and never sends an open-network key to a different origin.
D3. Empty or truncated completions are surfaced as failures, not successes.
D4. Timeouts and transport errors are classified retryable vs terminal.
D5. `--max-output-tokens` is honored; mobile mode caps output deliberately.
D6. Tool calls and usage are returned intact to the caller.

## E. Queue and delivery

E1. Submission is atomic; a job is either fully recorded or not at all.
E2. A job reaches `succeeded` only with non-empty content (or tool calls).
E3. Exactly one runner owns the queue; concurrent runners cannot double-execute
    a job.
E4. Retries respect `max_attempts`, backoff and `run_after`; holds are never
    claimed early.
E5. Cancellation is terminal and observable.
E6. Delivery state transitions are monotonic and a claim lease cannot deliver
    the same result twice.
E7. Notifications are advisory; the job record remains the source of truth.
E8. Auto-review is silent, idempotent per job, never self-judging, and respects
     the job's privacy domain.

## F. Peers (LAN sharing)

F1. Peer exchange is SSH-only (no listening port) and LAN-only; a WAN or tunnel
    address is refused.
F2. Shared payloads are sanitized: no keys, prompts, results or device ids that
    could identify a user.
F3. Ingest validates schema and bounds, and a malicious peer cannot poison the
    registry, quota state or fitness beyond its own rows.

## G. CLI and manifest

G1. Exit codes are stable: 0 ok, 1 fail, 2 quota, 3 task, 4 billing, 5 approval,
    6 policy, 7 conflict.
G2. `--json` output is valid JSON on stdout, single object, no log noise.
G3. `capabilities` describes the live contract (providers, policies, limits,
    transport commands) and its prompt stays compact enough to inject per turn.
G4. Help text and SKILL.md/API.md agree with the implementation.

## H. Operational behaviour

H1. State files stay bounded (compaction, capped logs, capped leases).
H2. Startup migration is idempotent and never overwrites newer state with older.
H3. Failure messages name the cause (quota, key, unreachable, policy) and the
    next action, without leaking internals.
H4. Runtime is acceptable for CLI use: no call should spend seconds on work the
    answer does not need (e.g. repeated subprocess probes per invocation).

## I. Explicit non-goals

- Not a multi-tenant server; no authentication beyond filesystem ownership.
- Does not execute tools, edit files, or run user code.
- Does not guarantee provider-side idempotency for non-cached calls.
- Not a model server: it never hosts weights.
