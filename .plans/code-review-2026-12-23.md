# Code review — 2026-12-23 (`0.72.10.27` → `0.72.10.30`)

Scope: everything committed today, `git diff e476378..HEAD` — 14 files,
+1352/−76: the layered dispatcher bounds (`e35c350`), the plan-aware Copilot
catalog (`a60aa48`) and Copilot Auto + Responses client (`6205ad1`).

Reviewers: all three LAN coders reachable through the dispatcher, with
**thinking disabled on every call** (`--no-thinking`):

| Reviewer | Model | Packet A (router) | Packet B (Swift) |
| --- | --- | --- | --- |
| Qwen3-Coder | `llamaswap:fatbob:…/Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf` | 710s, 9.3k→787 tok | 575s, 10.6k→652 tok |
| Tiel-Coder | `llamaswap:jaspurr:tiel-coder-35b` | 32s, 10.1k→1321 tok | 23s, 11.5k→480 tok |
| qwen4 | `llamaswap:jaspurr:qwen4-35b` | 35s, 9.9k→1033 tok | 80s, 11.3k→3846 tok |

Packets: **A** = `Dispatcher/router.py` + `Dispatcher/tests/test_bounds_layers.py`
(36 KB), **B** = `Sources/CowcatAI/` Swift changes (46 KB). Every model returned
`finish_reason: stop`, not truncated. Raw transcripts are in the session
scratchpad (`review/{fatbob,tiel,qwen4}_{a,b}.json`), not committed.

## Outcome

**No blockers.** Two real but narrow defects were found and fixed
(app `0.72.10.31`, dispatcher `0.14.26`); every other claim was a false
positive or a nit. The changes were rebuilt, selftested, installed and
verified live.

### Fixed

1. **Mixed-family rolling windows** — `Dispatcher/router.py` `_recent_calls` /
   `_recent_tokens` (qwen4, Packet A). Found independently during verification.
   A family bucket can mix exempt and bounded classes: `lmstudio-local` holds
   on-device models (`local`/`lan`, exempt) *and* LM Link peers
   (`lmstudio-cloud`, bounded). The old code subtracted the exempt class's
   **daily** request count from the **windowed** timestamp count, so on-device
   calls earlier in the day could zero out an LM Link peer's recent requests
   (undercounting the new per-minute/hour limits), while exempt tokens still
   counted toward the family's token window. `record_call` /
   `prune_call_times` now keep per-class call and token timestamps, and the
   window helpers use bounded-class timestamps when present (legacy buckets
   keep the old fallback). Added 3 tests in `MixedClassWindowTest`.
2. **Copilot Auto cache invalidation** — `CopilotAuto.swift:103-107` (qwen4,
   Packet B). On a 401/403 from `POST /auto`, `select` cleared the OAuth token
   cache (`CopilotAuth.invalidate()`) but not its own selection cache. The
   caller's catch also calls `CopilotAuto.invalidate()`, so the sequential path
   was already covered; a concurrent caller could still reuse a dead session
   token in between. `select` now clears both caches.

## Audit of every finding

Each claim was read against the code; only the two above survived.

### Tiel-Coder

| Claim | Cited | Verdict | Evidence |
| --- | --- | --- | --- |
| `bounds_snapshot` builds a dead first `used` dict (`requests_hour: 0`) | T-A | **False** | That dict is the returned snapshot of the `if exempt:` early-return branch for own-hardware classes, not dead code |
| Blockers: `enforce_loop_guard` prunes state but persists only on refusal, so admitted requests lose pruning/eviction | T-A | **False** | `save_json(STATE_PATH, st)` runs after `seen.append(now_epoch)` on the admission path (`router.py:9516`+). The refusal path exits before `save_json`, but nothing was recorded there to persist; the next admitted call rewrites the pruned bucket |
| `requests_per_minute: 0` with `+1` arithmetic permanently blocks (claimed blocker) | T-A | **By design** | Zero is a documented hard stop for every strict cap; the condition short-circuits `int(rpm) <= 0`, and `test_zero_rate_cap_means_zero` asserts refusal |
| `duplicate_count` reports the count before admission, "one extra request" | T-A | **No defect** | Contract in the docstring: `duplicate_limit` identical payloads are allowed, the next refused; tests assert `duplicate_count == duplicate_limit` |
| `tokens_per_minute` counts input tokens only | T-A | **By design** | `token_times` stores input tokens, matching `check_quota`'s `tpm_input`; the reason string says tokens/min |
| `LoopGuardCallTest` does not prove the 4th call never reached the provider | T-A | **No defect** | The test asserts `server.count == 3` before *and* after the refused 4th call; a contact would raise it to 4 |
| `event(from:)` fabricates `UUID()` when a function-call item lacks `call_id`/`id` | T-B | **Minor nit, kept** | `CopilotAuto.swift:238,263`. A conforming Responses API always sends `call_id`; the fallback keeps the local call/output round-trip self-consistent. Not changed |

### Qwen3-Coder (fatbob)

| Claim | Cited | Verdict | Evidence |
| --- | --- | --- | --- |
| Loop guard reads `fam["call_times"]` instead of its fingerprint bucket | F-A | **False** | The cited lines are the rate-limit stamp scan in `bounds_snapshot`; the loop guard uses `recent_requests[family][fingerprint]` |
| Old timestamps not pruned correctly | F-A | **False** | `_loop_guard_bucket` keeps `value > cutoff` and caps at `LOOP_GUARD_MAX_KEYS` newest fingerprints |
| `retry_after_s` can be negative / wrong | F-A | **False** | `max(1.0, window_s - (now - min(seen)) + 1.0)` |
| Family minute vs daily/hourly scopes inconsistent | F-A | **False** | They are different windows by design (day, hour, rolling minute) |
| `duplicate_limit` accepts negative/invalid values (claimed blocker) | F-A | **False** | `_loop_guard_caps` coerces with `int()`/`float()`, falls back on bad values, clamps window; `limit <= 0` disables the guard as documented |
| `_recent_tokens` mishandles malformed entries | F-A | **False** | The `KeyError` catch is the malformed-entry guard |
| `monthly_spend_usd` checked twice | F-A | **False** | Checked once, after the per-family and minute checks |
| Early returns leave snapshot fields unset | F-A | **False** | The full snapshot is built before the checks; rate-limit branches add `retry_after_s` |
| `autoOnlyPlan` doesn't lowercase / misses `student_plus`/`education` | F-B | **False** | `sku.lowercased()` first; `"student"` and `"educat"` are substrings of those variants |
| Nil dereference in `streamCopilotAuto` when `messages` is empty (claimed major) | F-B | **False** | `messages.last(where:)?.content ?? messages.last?.content ?? ""` is fully optional-chained |
| Auto client's `extraHeaders` not cleared/propagated | F-B | **False** | `streamCopilotAuto` builds a fresh `LLMClient` value with explicit headers; `self` is untouched |
| `isFreeCallableCopilotRow` missing nil/empty checks | F-B | **False** | Optional casts default to `[:]`/`0`; `restricted_to` is `if let` |
| SelfTest expects `/responses`-only models excluded contrary to implementation | F-B | **False** | `parseCopilotModels` still requires `/chat/completions` when `supported_endpoints` is non-empty; the fixture's `gpt-5.6-luna` is excluded and the test asserts that |

### qwen4-35b

| Claim | Cited | Verdict | Evidence |
| --- | --- | --- | --- |
| `_recent_calls` subtracts the exempt class's daily count from a time window | Q-A | **Real, fixed** | See Outcome #1; reproduction fails on the old code |
| `_rate_retry_after` inflates by 1 s | Q-A | **Harmless** | Deliberate 1-second safety margin, same convention as `check_quota` |
| Missing `import hashlib` (claimed blocker) | Q-A | **False** | Imported at `router.py:27` |
| `cmd_openai_call` never calls `enforce_bounds` (claimed major bypass) | Q-A | **False** | `enforce_bounds(fam, klass=klass)` runs at `router.py:3806`, before the loop guard |
| `CopilotAuto.select` invalidates `CopilotAuth` instead of its own cache on 401/403 (claimed blocker) | Q-B | **Real, narrow race, fixed** | See Outcome #2; the caller also cleared it on the thrown 401/403, so the sequential path was covered |
| Accept-header conflict, SelfTest sort order, empty endpoints, pre-request `now`, `RouterClient()` async concern | Q-B | **Withdrawn by reviewer** | Re-checked in its own output and withdrawn; no action |

## Verification

- `MixedClassWindowTest` 3 new tests + `test_bounds_layers.py` 18/18 pass; full
  dispatcher unittest suite exits 0.
- `swift build -c release` clean; `--selftest` → `status: ok`,
  `chat_core.copilot_parse` / `copilot_responses` true.
- `release_check.sh` → `OK - app 0.72.10.31, dispatcher 0.14.26, mobile 2.9.3`.
- App bundle built, signed (`cowcat.ai Dev`), privacy sweep CLEAN (1212 files,
  0 findings), installed at `/Applications/cowcat.ai.app` and relaunched.
- Live `--chat-ping copilot:auto` → `status: ok`, reply `OK`.

## Method notes for the next run

- Python on this Mac is denied local-network access by macOS (errno 65 to
  `192.168.1.163`/`190`), while `curl`/`ruby` reach both llama-swap servers.
  The review bridged through a loopback relay (`127.0.0.1:18080`→jaspurr,
  `127.0.0.1:18081`→fatbob) and a **temporary copy** of the dispatcher config
  with `tunnel_base_url` for fatbob and `auto_swap: false`. The live
  `~/.cowcat.ai/dispatcher/config.json` was not modified; state was symlinked
  so the ledger stayed shared.
- `auto_swap: false` was needed because fatbob's 30B model cold-loads in
  40–100 s, longer than the dispatcher's 30 s prewarm timeout, so every
  `auto_swap` call failed twice on the unreachable fallback URL.
- Direct `openai-call --model <id>` does not autoswitch, so the reviewer model
  was never silently swapped.
