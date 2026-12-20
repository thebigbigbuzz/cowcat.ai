### Findings

### F1 [critical] Unhandled `enforce_bounds` failure leaks quota reservation and locks idempotency
Invariant: A1, A2
Where: `cmd_call (lines 2735–2773)` and `cmd_stream (lines 2965–2998)`
What: Quota is admitted and reserved in `usage.json` and `reservations.json` (incrementing `fe["requests"]`, appending `call_times` and `token_times`, creating a `pending` reservation) before calling `enforce_bounds(fam)`.
Why: When `enforce_bounds` fails (e.g. daily request bound, hourly request bound, or monthly spend cap reached), `fail(EXIT_QUOTA, ...)` raises `SystemExit(2)`. Execution terminates immediately: `settle_failed(rid)` is never invoked, and if `--idempotency-key` was supplied, `idem_finish` is skipped. The reservation stays permanently `pending` until reconciled 15 minutes later to `unknown`, irreversibly burning a daily request slot and blocking any subsequent idempotent call with `EXIT_CONFLICT`.
Fix: Call `enforce_bounds` *before* reserving quota in `st` and `rf`, or wrap `enforce_bounds` in a try/except that settles the reservation as failed:
```python
    # Run bounds enforcement under state_lock before reserving
    enforce_bounds(fam, est_tokens=estimated_input)
    # ... then enter the quota reservation block
```
Test: Set `bounds.daily_requests: 0`, invoke `router.py call --model gemini-2.5-flash --prompt hi`, assert exit code 2, and verify `usage.json` requests counter is 0 and `reservations.json` has 0 items.

---

### F2 [critical] `load_state` purges history older than 7 days, corrupting `month_spend` and resetting monthly spend bounds
Invariant: A1, B1
Where: `load_state (lines 1371–1382)`
What: On every call to `load_state()`, any day older than the last 7 recorded days is deleted (`for d in sorted(days.keys())[:-7]: if d != today: del days[d]`), and the pruned state is written back to `usage.json` on the next state mutation.
Why: `month_spend(state)` (line 7980) iterates over `state["days"]` matching `today[:7]` (e.g. `2025-05`). Because `load_state` keeps at most 7 days, all spend from days 1–17 of a month is permanently erased by day 25. As a result:
1. `month_spend` reflects only a rolling 7-day spend rather than calendar month spend, completely evading `bounds.monthly_spend_usd` caps (allowing callers to spend multiples of the configured cap).
2. `cmd_cost --days 30` can never inspect more than 7 days of history, resulting in silent ledger data loss.
Fix: Do not prune days in `load_state()`. Leave retention compaction exclusively to `cmd_compact`:
```python
def load_state():
    state = load_json(STATE_PATH, {"version": 1, "days": {}})
    if not isinstance(state, dict) or not isinstance(state.get("days"), dict):
        state = {"version": 1, "days": {}}
    state.setdefault("days", {})
    return state
```
Test: Seed `usage.json` with 10 consecutive calendar days containing $0.50 cost each in the current month; run `load_state()` and verify `month_spend()` returns $5.00 and all 10 days remain in `state["days"]`.

---

### F3 [critical] `openai-call` and `embed` bypass `gate_check`, billing check, and approval topic gates
Invariant: A2
Where: `cmd_openai_call (lines 3424–3450)` and `cmd_embed (lines 3656–3680)`
What: `cmd_openai_call` only checks `entry.get("tier") in ("paid", "gated") and not paid_enabled()`. It completely omits calling `gate_check(reg, model, fam, approval_topic, state, tier=...)`. `cmd_embed` performs no gate or tier checks whatsoever.
Why: When `paid_enabled()` is true on the machine, any paid or gated OpenAI-compatible model (e.g. gated `lmstudio-cloud`, paid endpoints on `open-net`, or gated embedding models) executes without:
1. Verifying `reg.get("billing_active")`.
2. Requiring `--approval-topic`.
3. Verifying the recorded multi-party majority approval poll.
4. Enforcing workspace self-approval restrictions.
Furthermore, `cmd_openai_call`'s CLI parser in `main()` does not even declare `--approval-topic` or `--allow-self-approval`, making it impossible for CLI users to satisfy the gate contract.
Fix: Add `--approval-topic` and `--allow-self-approval` to the `openai-call` and `embed` argument parsers, and execute `gate_check` before dispatching requests:
```python
    ok, code, detail = gate_check(
        reg, api_model, fam, getattr(args, "approval_topic", None),
        load_state(), tier=entry.get("tier"),
        caller_ws=args.workspace or workspace_label(),
        allow_self_approval=getattr(args, "allow_self_approval", False)
    )
    if not ok:
        fail(code