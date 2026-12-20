# Dispatcher core 0.14.2 — consolidated review

Four independent review passes over `Dispatcher/router.py` (9,982 lines) plus a
line-by-line verification of every claim against the source. Claims that did
not survive verification are listed separately so they are not re-litigated.

## Method

- Package: `TECHNICAL-SUMMARY.md`, `EXPECTED-FUNCTION.md`, `REVIEW-BRIEF.md`,
  full line-numbered source.
- Passes: routing/selection, quota/accounting, queue/delivery/peers,
  execution/security/robustness.
- Model: cloud only (`gemini-3.8-flash`, then `gemini-3.6-flash`), no LAN model.
- Spend: 6 requests, 1,013,609 input / 15,025 output tokens on the free Gemini
  tier (OpenRouter paid credit was exhausted; free OpenRouter pools returned
  429/503, so Gemini was used).
- Every finding below was re-read in the code before being accepted.

## Confirmed — fix these

### C1 (high, financial) Monthly spend cap silently collapses to 7 days
`load_state (lines 1371-1381)` deletes every day except the last seven on every
read. `month_spend (lines 7980-7989)` sums `state["days"]` for the current
month, so from day 8 onward the monthly cap only sees a rolling week.
Evidence: pruning loop `for d in sorted(days.keys())[:-7] ... del days[d]`.
Impact: `bounds.monthly_spend_usd` can be exceeded by a large multiple, and
`cost --days 30` loses history.
Fix: never prune in `load_state`; keep retention in `cmd_compact` only.

### C2 (high) Reservation leaks when `enforce_bounds` refuses a call
`cmd_call (lines 2690-2790)` and `cmd_stream` reserve quota in `usage.json` and
`reservations.json` first (`# Atomic admission...`, lines ~2733-2758) and call
`enforce_bounds(fam)` afterwards. `fail(EXIT_QUOTA)` raises immediately, so the
reservation is never settled; it becomes `unknown` after the TTL, charging the
request and consuming an RPD slot. An idempotency key is also left unfinished.
Fix: run `enforce_bounds` before reserving, or settle the reservation as failed
in a `finally`.

### C3 (high) `openai-call` and `embed` skip the approval gate
`gate_check` is called only in `cmd_call (line 2678)` and `cmd_stream (line
2955)`. `cmd_openai_call` checks `paid_enabled()` and `enforce_bounds` only;
`cmd_embed` checks neither tier nor approval. A gated model invoked explicitly
through `openai-call` therefore runs without `billing_active` verification or a
`--approval-topic` poll, and neither command even accepts those flags.
Fix: call `gate_check(...)` in both, and add `--approval-topic` /
`--allow-self-approval` to their parsers.

### C4 (high) Blacklist is defeated by the `models/` prefix
`cmd_dispatch (line 4389)` builds `blacklisted` from raw strings and compares it
to `ident = m.get("name")` (line 4451), which for Gemini is
`models/<name>`. `blacklist --add --model gemini-flash-latest` stores the bare
name, so the registry row is never rejected. `auto_review_pick` already
canonicalizes, which proves the intended behaviour.
Fix: canonicalize both sides (`canonical_model`) in `cmd_dispatch` and
`_model_manifest_entry`.

### C5 (high, security) llama-swap bearer key follows redirects
`cmd_openai_call (lines 3560-3562)` uses `_NO_REDIRECT_OPENER` only for
`open-net`; llama-swap calls use plain `urlopen` while carrying
`Authorization: Bearer <server key>`. A 3xx from the server forwards the key to
the redirect target.
Fix: use `_NO_REDIRECT_OPENER.open` for every provider.

### C6 (medium) Auto-review can select the judged model across device prefixes
`auto_review_pick (line ~5030)` compares `canonical_model(ident) == judged`, and
`canonical_model` only strips `models/`. A job run as `local:<device>:qwen3-14b`
can be reviewed by `local:qwen3-14b` — the same weights — violating "never the
judged model".
Fix: compare the trailing model path (and `api_model`) as well as the full id.

### C7 (medium) 13B-class llama-swap models are classified `lite`
`llswap_meta (line ~947)` uses substring tests: `"3b" in "qwen2.5-13b"` is true,
so 13B (and 23B/33B/43B/73B) inherit `capability_class: lite`. A lite model is
then refused for high-complexity floors it could serve.
Fix: match size tokens with boundaries (`\b\d+(?:\.\d+)?b\b` and an explicit
size list).

### C8 (medium) Manifest ignores daily *token* exhaustion
`_model_manifest_entry (lines 2310-2340)` reports `daily_quota_exhausted` only
from `rpd`; `cmd_dispatch` rejects on `tpd_input`. During a token-bound day the
manifest advertises models as `available: true` while dispatch refuses them.
Fix: add the `tpd_input` check to the reasons list.

### C9 (medium) `_registry_model` ignores `api_model`
`_registry_model (lines 3184-3199)` matches only `name`/`id`. Callers that hold
the LM Studio or llama-swap key (`qwen3-14b-mlx`, `qwen4-35b`) resolve to
`(None, None)`, so `interact --model <key>` and short fallback names fail
validation or get executed as Gemini. `cmd_authorize` already matches
`api_model`, so the two resolvers disagree.
Fix: include `m.get("api_model")` in the match (exact, and as a tail match).

### C10 (medium) `interact` skips privacy validation for unresolved models
`cmd_interact (lines ~7812-7830)` wraps the privacy check in `if provider:`.
When `_registry_model` returns `None` (unknown id, or C9), no privacy check runs
and the job is queued with an unverified model. It fails later, so nothing leaks
to WAN today, but validation fails open.
Fix: fail closed with `unknown_model` when the domain is not `wan-allowed`.

### C11 (medium) Peer snapshot includes LM Link device names
`_lan_peer_sanitize_model (lines ~8434-8440)` allow-lists `device` (100 chars),
so `lan_peer_self_snapshot` shares user-visible hardware names with LAN peers.
Fix: drop `device`, or replace it with a stable hash.

### C12 (medium) Every CLI call may block on `lms link status`
`main (line 9963)` calls `link_clients()` for `list/status/link/dispatch/
interact/openai-call/queue/sync-local/capabilities`; the cache is per process
(60 s), and `_run_lms_json` allows 15 s. On a busy or wedged LM Studio every
short command pays that timeout.
Fix: only refresh for discovery commands, or use a short timeout plus a
persisted cache.

### C13 (low) Retrying a job shares its prompt/body file with the original
`cmd_queue_retry` clones the job dict, keeping `prompt_file`/`body_file`;
`cmd_queue_purge` unlinks those files when it removes the terminal original,
breaking the queued clone.
Fix: copy the payload files under the new job id on retry.

### C14 (low) Naive `run_after` values are treated as ready
`_queue_claim (lines ~6645-6648)` catches `TypeError` from naive/aware
comparison and sets `ready = True`. `queue submit` normalizes with
`_parse_aware`, so this only hits hand-written or legacy job files — but it
fails open.
Fix: treat an unparsable/naive timestamp as not ready and log it.

### C15 (low) Unguarded `float()` on registry pricing
`cmd_dispatch (lines ~4578)` does `float(entry["in_per_mtok"])`. A malformed
price string raises `ValueError` and aborts dispatch with a traceback instead of
a policy error.
Fix: wrap in `try/except (TypeError, ValueError)` and treat as price-unknown.

### C16 (low) Paid-preference score is dead code
`cmd_dispatch (line 4564)` sets `score = -10.0` for paid models on high
complexity, but the sort key puts `tier_rank` first (`free: 0, paid: 1`), so a
free model always wins. The stated cost policy is free-first, so the ranking is
right and the line/rationale are misleading.
Fix: delete the `-10.0` override (or make it tier-local) and keep the
"complex task" note out of rationale.

### C17 (low) `authorize` checks bounds, quota and usage under separate locks
`cmd_authorize (lines ~8213-8234)` calls `enforce_bounds`, then `check_quota`
under one `state_lock`, then `record_call` under another. Two concurrent
sessions can both pass the headroom check.
Fix: take one lock around check + record.

## Refuted (do not "fix")

- **Interact default jobs are unclaimable** (pass 3 F1): by design. Jobs without
  a controller have no handoff envelope and are delivered through
  `queue inbox`; `queue claim` is for controller-scoped handoffs. The docs
  should say so, but there is no defect.
- **Auto-review sends private jobs to WAN** (pass 3 F2): impossible by
  construction. A `this-device`/`trusted-LAN` submission cannot select a WAN
  model, and `stay_local` covers `lmstudio-local` and `llamaswap`.
- **Late ack causes duplicate delivery** (pass 3 F3): the behaviour is
  documented in the command docstring (re-claim, never ack blind). It is a
  trade-off, not a bug; hardening is optional.
- **Fallback chain can duplicate the primary** (pass 1 F5): `cands[1:]` cannot
  contain the primary; the family-diversity logic is intentional.
- **`load_state` crash / null context** (pass 1 F7 first half): `int(x or 0)` is
  safe; only the price cast (C15) is real.
- **`dispatch` mutates spend while selecting** (implied by pass 1 F1): it does
  not; `enforce_bounds` is read-only, and the privacy filters run before any
  candidate is admitted.

## Updates worth making

1. One canonical id resolver used by dispatch, authorize, review, blacklist and
   circuit lookups (prevents C4/C6/C9 class bugs).
2. Document the claim/ack contract explicitly: default `interact` → inbox;
   `queue claim` requires `--controller`.
3. Manifest should report per-model `available` from the same predicate dispatch
   uses (`_reject_reason()`), not a second copy of the rules (C8).
4. Make `enforce_bounds` a pre-reservation step in `call`, `stream` and
   `openai-call` (C2), with one shared helper so the order cannot drift.
5. Add a `--dry-run` to `queue purge` (safe operations).

## New features worth adding

1. `dispatch --explain`: include per-candidate score components in `--json` so a
   wrong pick is diagnosable without reading code.
2. `bounds check --family F --json`: headroom without issuing a lease (useful to
   the app's bottom bar and to agents).
3. `queue claim --block --timeout S`: blocking claim for consumer loops.
4. `cost --days N` reading a compacted monthly rollup instead of raw days, once
   C1 is fixed (keeps history without unbounded growth).
5. `doctor`: one command that verifies registry overlays, keys, state locks,
   reservations and queue lock, and prints a single JSON verdict.

## Suggested order of work

1. C1, C2 (money correctness), then C3, C4, C5 (gate/policy/secret).
2. C6, C8, C9, C10 (routing correctness), C7 (classification).
3. C11-C17 (hardening), then the updates; features last.
