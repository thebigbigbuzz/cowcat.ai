### Findings

### F1 [high] Default `interact` submissions create unclaimable jobs without a handoff envelope
Invariant: E6, G4
Where: `cmd_interact (lines 7891–7894)` & `cmd_queue_submit (lines 7274–7277)`
What: `cmd_interact` only passes `--controller` and `--delivery` CLI flags to `queue submit` if either flag was explicitly supplied by the caller (`if getattr(args, 'controller', None) is not None or getattr(args, 'delivery', None) is not None:`). When invoked with default CLI flags, `cmd_queue_submit` receives neither flag and omits the `job["handoff"]` envelope dictionary entirely.
Why: Any default invocation of `python3 router.py interact --task "..."` creates a durable queue job lacking a `handoff` envelope. When a consumer later calls `router.py queue claim --id JOB`, `cmd_queue_claim` fails at line 7374 with `EXIT_TASK` (`"job 'q...' carries no handoff envelope"`), rendering the queued work unclaimable and breaking the delivery protocol.
Fix:
```python
# In cmd_interact (lines 7891-7894):
    qargs += ["--controller", _submit_controller(args),
              "--delivery", args.delivery or "notify"]
```
Test: Run `router.py interact --task "ping"` with default CLI flags, wait for job completion, and verify `router.py queue claim --id <job_id>` succeeds and returns a claim token.

---

### F2 [high] Auto-review sends prompts and completions of private/LAN jobs to public WAN models
Invariant: A3, E8
Where: `auto_review_pick (lines 5026–5030)` & `auto_review_job (lines 5195–5205)`
What: `auto_review_pick` sets `stay_local` using `bool(job.get("sensitive")) or sensitive_mode() or jprov in ("lmstudio-local", "llamaswap") ...`. Jobs submitted under `--privacy this-device` or `--privacy trusted-LAN` do not store `sensitive=True` on the job object unless global `COWCAT_AI_SENSITIVE=1` was set at submission time. If a job ran under a private domain on a non-local model, `stay_local` evaluates to `False`.
Why: The silent background auto-review selects a free WAN model (e.g. Gemini or OpenRouter) and transmits the prompt and completion text over the public internet, violating the caller's explicit privacy boundary (`--privacy this-device` / `trusted-LAN`).
Fix: Store `privacy_domain` on the job dict in `cmd_queue_submit` (line 7246: `"privacy_domain": getattr(args, "privacy", None)`), and in `auto_review_pick`:
```python
    pdom = job.get("privacy_domain") or getattr(args, "privacy", None)
    stay_local = (bool(job.get("sensitive")) or sensitive_mode()
                  or pdom in ("this-device", "trusted-LAN")
                  or jprov in ("lmstudio-local", "llamaswap")
                  or jclass in ("local", "lan"))
```
Test: Submit a job with `--privacy this-device`, let it complete, and verify `auto_review_pick` never returns a WAN provider (`gemini` or `open-net`).

---

### F3 [medium] Late `ack` with a matching token fails on expired lease, causing duplicate delivery
Invariant: E6
Where: `cmd_queue_ack (lines 7436–7442)`
What: `cmd_queue_ack` checks `expires > now` as a requirement for validity. If a consumer delivers a result into its destination database but calls `ack` after `claim_expires` has elapsed, `cmd_queue_ack` fails with `claim_expired`, even when no rival consumer has re-claimed the job (`handoff["claim_token"] == args.token`).
Why: The result has already been written to the caller's destination database. Because `ack` fails, `delivery_state` remains `"claimed"`. Subsequent recovery scans or polling cycles treat the expired claim as unacknowledged and re-deliver the payload to the destination store, causing duplicate delivery.
Fix:
```python
        valid = (handoff.get("delivery_state") == "claimed"
                 and handoff.get("claim_token") == args.token)
```
Test: Claim a job, let `claim_expires` pass without invoking `claim` again, execute `queue ack --id JOB --token TOKEN`, and verify the state transitions to `delivered` instead of raising `claim_expired`.

---

### F4 [medium] Auto-review allows models to judge their own outputs when device prefixes differ
Invariant: E8
Where: `auto_review_pick (lines 5046–5047)`
What: `auto_review_pick` checks `key == judged` using `canonical_model(ident)`. However, local inventory entries embed device segments (e.g. `local:macbook:qwen2.5-7b`), whereas registry or llama-swap entries use `local:qwen2.5-7b` or `llamaswap:server1:qwen2.5-7b`.
Why: `canonical_model` returns the string unchanged including device prefixes. `key == judged` evaluates to `False` for the same underlying model weights across different provider/device prefixes, allowing a model to act as its own reviewer.
Fix:
```python
    judged_norm = _norm_model(judged_raw.split(":")[-1].split("/")[-1])
    # Inside the candidate loop (line 5046):
    key_norm = _norm_model(ident.split(":")[-1].split("/")[-1])
    if not key_norm or key_norm == judged_norm:
        continue
```
Test: Run `auto_review_pick` on a job executed by `local:macbook:qwen2.5-7b` and verify `local:qwen2.5-7b` is excluded from candidate reviewer models.

---

### F5 [medium] Naive ISO timestamps in `run_after` cause held queue jobs to be claimed immediately
Invariant: E4
Where: `_queue_claim (lines 6645–6648)`
What: `_queue_claim` attempts `datetime.fromisoformat(job.get("run_after", "")) <= now`. When `run_after` contains an offset-naive ISO timestamp, comparing naive and timezone-aware `now` (`ZoneInfo("America/Los_Angeles")`) raises a `TypeError`.
Why: The `except (TypeError, ValueError):` block catches `TypeError` and sets `ready = True`. Deferred jobs holding future timestamps (or Python 3.9/3.10 formatted strings) evaluate as immediately ready and are claimed early.
Fix:
```python
            parsed = _parse_aware(job.get("run_after", ""))
            ready = (parsed <= now) if parsed is not None else True
```
Test: Enqueue a job with `--run-after "2030-01-01T00:00:00"`, call `_queue_claim()`, and verify `ready` is `False` and the job is not claimed.

---

### F6 [low] Peer snapshots leak local LM Link device names and identifiers
Invariant: F2
Where: `_lan_peer_sanitize_model (lines 8434–8438)`
What: `_lan_peer_sanitize_model` passes through the `device` key from local inventory entries (e.g. `"John's MacBook Pro (m-macbook-12345)"`).
Why: `lan_peer_self_snapshot()` transmits this field in the peer payload (`models[].device`), exposing user-identifying hardware names over the LAN exchange.
Fix: Omit `device` from the sanitized dictionary output:
```python
    for key, limit in (("api_model", 200), ("name", 200),
                       ("provider", 40), ("capability_class", 30),
                       ("speed", 30), ("privacy", 30), ("tier", 30),
                       ("server", 64), ("class", 30)):
```
Test: Generate `lan_peer_self_snapshot()` on a machine with LM Link active and verify no `device` keys exist in `models`.

---

### F7 [low] Retry of delivered queue jobs creates orphan prompt/body references on purge
Invariant: H1
Where: `cmd_queue_retry (lines 7701–7717)` & `cmd_queue_purge (lines 7741–7756)`
What: When retrying a delivered job, `cmd_queue_retry` clones the job dict (`clone = dict(job)`). The new job points to the original job's `prompt_file` and `body_file` in `QUEUE_BODIES_DIR`.
Why: When `cmd_queue_purge` runs on the original job, it unlinks the shared prompt/body file from disk, leaving the retried job referencing a missing path.
Fix: Re-write a dedicated body/prompt file for the new cloned job ID in `cmd_queue_retry`:
```python
            for key_file in ("prompt_file", "body_file"):
                if job.get(key_file):
                    ext = ".json" if key_file == "body_file" else ".prompt"
                    new_path = os.path.join(QUEUE_BODIES_DIR, new_id + ext)
                    shutil.copy2(job[key_file], new_path)
                    clone[key_file] = new_path
```
Test: Retry a finished job, purge old jobs via `queue purge --days 0`, and verify the cloned job's `prompt_file` remains readable on disk.

---

### Updates

1. **Standardize timestamp parsing across all queue verbs**: Use `_parse_aware()` consistently across `_queue_claim`, `_resolve_run_after`, and `_queue_delivery_recovery` to prevent naive vs aware timezone comparison errors.
2. **Safe file deletion in job purge**: Verify file existence before unlinking `prompt_file` and `body_file` in `cmd_queue_purge` to suppress unnecessary OS errors.
3. **Clean temp files on `cmd_interact` failure**: Wrap process execution in `cmd_interact` with `try...finally` to guarantee temporary prompt files created for large tasks are unlinked if child process spawning raises an exception.

---

### New features

1. **Blocking queue claim (`queue claim --block`)**:
   - **Gap**: Consuming agents must continuously poll `queue claim` or `queue inbox` to collect ready handoff tasks.
   - **Design**: Add `--block` and `--timeout` flags to `queue claim`. When specified, if no job is immediately claimable, `cmd_queue_claim` sleeps using `QueueWatcher` until a job transitions to ready or the timeout expires.
   - **CLI Surface**: `python3 router.py queue claim --controller CTRL --block --timeout 30`

---

### Open questions

*None. The single-file source listing fully covers the implementation of queue, runner, delivery state machine, auto-review, and peer snapshot exchange.*

---

Reviewed and found sound: State locking (`state_lock`), worker process termination handling (`_install_termination_handler`, `_terminate_worker`), and SSH LAN target isolation (`_resolve_lan_ssh_target`).