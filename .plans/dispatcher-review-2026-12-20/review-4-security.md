### Findings

### F1 [critical] `cmd_openai_call` bypasses admission quota reservation and rate limits
Invariant: A1, B2
Where: `cmd_openai_call (lines 3424-3630)`
What: `cmd_openai_call` executes requests without reserving quota via `check_quota` or recording pending reservations in `reservations.json`, allowing concurrent calls to bypass RPD/RPM limits.
Fix: Call `check_quota` under `state_lock` and create a reservation before network I/O, settling success/failure/unknown on completion.

### F2 [critical] `cmd_authorize` issues call leases for paid/gated models without gate verification
Invariant: A2
Where: `cmd_authorize (lines 8168-8263)`
What: `cmd_authorize` verifies bounds and per-family quota but omits `gate_check`, granting session leases for paid/gated models even when `paid_enabled()` is false or billing is unverified.
Fix: Call `gate_check(reg, model, family, getattr(args, "approval_topic", None), load_state())` before issuing the lease.

### F3 [high] `cmd_openai_call` omits billing activation and approval topic checks
Invariant: A2, D2
Where: `cmd_openai_call (lines 3446-3450)`
What: `cmd_openai_call` enforces a simple `paid_enabled()` check but skips `gate_check`, allowing execution of gated models without checking `billing_active` or requiring `--approval-topic`.
Fix: Replace the inline `paid_enabled()` check with a full `gate_check(...)` invocation.

### F4 [high] `llamaswap` execution in `cmd_openai_call` leaks bearer keys on redirects
Invariant: D2, A4
Where: `cmd_openai_call (lines 3560-3563)`
What: `cmd_openai_call` uses standard `urllib.request.urlopen` for `llamaswap` endpoints instead of `_NO_REDIRECT_OPENER`, forwarding `Authorization` headers if HTTP redirects occur.
Fix: Execute `llamaswap` requests through `_NO_REDIRECT_OPENER.open(req, timeout=args.timeout)`.

### F5 [high] Startup subprocess execution of `lms link status` degrades CLI performance
Invariant: H4
Where: `main (lines 9945-9966)`
What: Every execution of commands in `_LINK_COMMANDS` invokes `link_clients()`, triggering a 15-second blocking subprocess `lms link status` whenever the 60s cache expires.
Fix: Restrict synchronous `link_clients()` calls to discovery commands or run them asynchronously.

### F6 [medium] TOCTOU race condition in `cmd_authorize` quota and bounds checking
Invariant: A1, B2
Where: `cmd_authorize (lines 8213-8234)`
What: `enforce_bounds`, `check_quota`, and `record_call` separately acquire and release `state_lock`, allowing concurrent processes to over-admit requests.
Fix: Wrap bounds evaluation, quota checking, and usage recording inside a single `state_lock()` context.

### Updates

1. Cache `_lms_path()` binary resolution in memory in `_lms_path (lines 507-520)` to eliminate repeated PATH and filesystem scans.
2. Consolidate repetitive file permission repair logic across state writers into a single helper function to reduce drift.
3. Align HTTP error taxonomy in `cmd_openai_call (lines 3564-3575)` with `cmd_call` exit codes for transient vs terminal errors.
4. Prune stale entries in `_LLAMASWAP_LAST_GOOD` cache periodically in `_llamaswap_ordered_urls (lines 846-854)` to prevent unbounded growth.

### New features

1. Add `--dry-run` flag to `cmd_queue_purge` allowing operators to inspect terminal jobs to be removed before deletion (`router.py queue purge --dry-run`).
2. Add `--no-wait` flag to `cmd_openai_call` to fail immediately on rate limits instead of blocking during queue execution.
3. Expose `router.py bounds check --family F` CLI command returning machine-readable JSON headroom without issuing a lease.

### Open questions

1. Is there an external daemon or Swift app process that reconciles orphaned pending reservations in `reservations.json` if `compact` is not run regularly?
2. Are tool calls returned by `cmd_openai_call` expected to undergo argument sanitization before being logged to `dispatch_log.json`?
3. How are multi-modal image inputs passed via `--body-file` accounted for in estimated input token counts during queue admission?