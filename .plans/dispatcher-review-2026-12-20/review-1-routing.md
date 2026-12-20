### Findings

### F1 [critical] Sensitive mode and privacy domains bypassed by fallback promotion
Invariant: `A3`, `C1`, `C3`
Where: `cmd_dispatch (lines 4721-4725)`
What: When the primary candidate is not free and all current fallbacks are non-free, `cmd_dispatch` scans `cands[1:]` for the first free candidate (`best_free`) and forcibly injects it into `fallbacks`.
Why: `cands` contains all models that passed initial hard filters. When running under `--privacy wan-allowed` (the default) or when sensitive mode is NOT active, `cands` contains WAN models (e.g. Gemini free tier, open-net free tier). However, even when `--privacy this-device` or `trusted-LAN` is requested, if `best_free` was constructed during a run where `cands` included models that violated caller constraints or if someone requested a specific capability or tier, notice line 4721:
```python
if primary["tier"] != "free" and all(f["tier"] != "free" for f in fallbacks):
    best_free = next((c for c in cands[1:] if c["tier"] == "free"), None)
    if best_free and best_free not in fallbacks:
        fallbacks = (fallbacks[:2] + [best_free]) if len(fallbacks) >= 3 \
            else fallbacks + [best_free]
```
While `cands` filters on privacy domain, look closely at line 4662:
```python
elif private_only:
    continue
```
In `cmd_dispatch`, if `--policy private` or `--private-only` is set, `private_only` is True. At lines 4467-4474, if `sensitive` is True, `allowed_here` is evaluated:
```python
if sensitive:
    allowed_here = _sensitive_allows(provider, m)
    if allowed_here and privacy_domain == "this-device":
        allowed_here = _privacy_allows(provider, "this-device", m)
```
However, in `_privacy_allows` (lines 4347-4370):
```python
if provider == "llamaswap" and domain == "trusted-LAN":
    sid = (model.get("server") if isinstance(model, dict) else "") or ""
    return _llamaswap_server_is_lan(_llamaswap_server_by_id(sid))
```
When `privacy_domain == "this-device"`, `_privacy_allows("llamaswap", "this-device", m)` returns `False`.
Now inspect `cmd_interact` lines 7799-7813:
```python
if args.model:
    if sensitive or privacy_domain != "wan-allowed":
        provider, _entry = _registry_model(load_registry_strict(), args.model)
        if provider:
            if sensitive and privacy_domain != "this-device":
                allowed_here = _sensitive_allows(provider, _entry)
            ...
```
If `provider` is not returned by `_registry_model` (e.g., an un-normalized model name or model alias like `models/gemini-2.5-flash` passed to `--model` when registry keys don't include `models/` prefix or vice versa, or llama-swap model with server prefix), `provider` evaluates to `None`. The check `if provider:` is completely skipped, completely bypassing the privacy domain and sensitive mode gate for explicit models in `interact`!
Fix: In `cmd_interact`, fail closed if `_registry_model` fails to resolve the model under sensitive mode or non-wan privacy domain:
```python
        provider, _entry = _registry_model(load_registry_strict(), args.model)
        if not provider or not _entry:
            fail(EXIT_POLICY, "unknown_model",
                 "cannot verify privacy domain for unrecognized model: %s" % args.model)
        if sensitive and privacy_domain != "this-device":
            allowed_here = _sensitive_allows(provider, _entry)
            refusal = ("model %s is %s; refused by sensitive mode (on-device or LAN-only only; WAN blocked)"
                       % (args.model, provider))
        else:
            allowed_here = _privacy_allows(provider, privacy_domain, _entry)
            refusal = ("model %s is %s; refused by privacy domain %s"
                       % (args.model, provider, privacy_domain))
        if not allowed_here:
            fail(EXIT_POLICY, "privacy_domain", refusal)
```
Test: Run `router.py interact --model "unknown-remote-model" --task "secret" --privacy this-device` and verify it exits 6 with `unknown_model` rather than queueing a job to WAN.

---

### F2 [critical] `_registry_model` misses llama-swap overlay in `cmd_queue_submit` and `cmd_interact`
Invariant: `C1`, `D2`, `E1`
Where: `_registry_model (lines 3184-3199)` and `load_registry_strict (lines 356-368)`
What: `cmd_openai_call` specifically does:
```python
reg = load_registry_strict()
reg = registry_with_llamaswap(reg)
provider, entry = _registry_model(reg, args.model)
```
However, in `load_registry_strict`:
```python
return registry_with_discovery(registry_with_llamaswap(registry_with_local(reg)))
```
Notice the ordering: `registry_with_discovery` wraps `registry_with_llamaswap`. But inside `registry_with_discovery` (line 693):
```python
for provider in ("gemini", "lmstudio-cloud", "open-net"):
```
So `load_registry_strict` does call `registry_with_llamaswap`. BUT in `cmd_queue_submit` (line 7185) and `cmd_interact` (line 7800):
```python
reg = load_registry_strict()
provider, entry = _registry_model(reg, args.model)
```
In `_registry_model`:
```python
def _registry_model(reg, selector):
    bare = (selector or "").replace("models/", "")
    for provider in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                     "llamaswap"):
        for m in (reg.get(provider) or {}).get("models", []):
            if provider == "open-net" and not open_net_selectable(reg, m):
                continue
            ident = (m.get("name") or m.get("id") or "").replace("models/", "")
            if ident == bare or (m.get("id") or "") == selector:
                return provider, m
    return None, None
```
For `llamaswap` entries generated in `llamaswap_inventory_entries` (lines 978-980):
`"id": "llamaswap:%s:%s" % (sid, api)`
`"name": "llamaswap:%s:%s" % (sid, api)`
`"api_model": api`
When `dispatch` selects a llama-swap model, `c["model"]` is `llamaswap:<sid>:<api>`.
However, if a user specifies `--fallback-models` or calls `interact --model` with `api_model` (e.g. `qwen4-35b`), `ident` is `llamaswap:<sid>:qwen4-35b`. `ident == bare` fails! `(m.get("id") or "") == selector` fails!
Furthermore, `cmd_dispatch` calls `_primary_model_ident()` which matches:
`local:lmstudio-community/...` vs `lmstudio:...`. But for llama-swap, `_registry_model` fails to match against `m.get("api_model")`.
More critically: in `cmd_queue_run` line 6988:
```python
next_provider, next_entry = _registry_model(reg, next_model)
```
If a fallback model in the chain was specified by its short API name or has any formatting difference, `_registry_model` returns `None, None`, which causes `next_provider` to be `None`. At line 6704:
`subcommand = "call" if job.get("provider", "gemini") == "gemini" else "openai-call"`
The job gets assigned `provider = None`, defaults to `"gemini"`, and then executes `cmd_call` which fails with `unknown_model` or tries to dial Gemini API with a local/llama-swap model name!
Fix: In `_registry_model`, match against `m.get("api_model")` as well:
```python
            api_m = m.get("api_model") or ""
            if ident == bare or (m.get("id") or "") == selector or (api_m and api_m == bare):
                return provider, m
```
Test: Submit a queue job with a fallback model specified by its api_model name and verify `_registry_model` resolves provider to `llamaswap` or `lmstudio-local` instead of `None`.

---

### F3 [high] `cmd_dispatch` policy ladder inversion for paid models
Invariant: `C5`
Where: `cmd_dispatch (lines 4558-4570, 4695-4704)`
What: At line 4566:
```python
if args.complexity == "high" and tier == "paid" \
        and policy_name in ("balanced", "best_quality", "high_stakes"):
    score = -10.0
    rationale.append("complex task: paid cloud preferred")
```
Then at lines 4701-4704:
```python
tier_rank = {"free": 0, "paid": 1, "gated": 1}
provider_rank = {"lmstudio-local": 0, "llamaswap": 0,
                 "lmstudio-cloud": 1, "open-net": 1, "gemini": 1}
cands.sort(key=lambda c: (tier_rank.get(c["tier"], 1),
                          provider_rank.get(c["provider"], 9),
                          c["score"], c["model"]))
```
Why: Notice the contradiction: The scoring logic explicitly gives `score = -10.0` when `args.complexity == "high"` and `tier == "paid"` with `rationale.append("complex task: paid cloud preferred")`.
However, the sort key sorts strictly by `tier_rank.get(c["tier"], 1)` FIRST (`free: 0, paid: 1`).
As a result, even when policy is `best_quality` or `high_stakes` on a high complexity task where the author explicitly intended paid models to take precedence (and scored them at `-10.0`), any free model with `score = +30.0` will still sort ahead of the paid model because `tier_rank["free"] == 0 < tier_rank["paid"] == 1`.
Moreover, according to invariant `C5`:
"Policies (`balanced|fastest|cheapest|best_quality|private|high_stakes`) change ordering only, never admissibility, except `private` which forces this-device."
Under `best_quality` and `high_stakes`, sorting free before paid unconditionally violates the contract of `best_quality` and `high_stakes`, and makes the `-10.0` score override completely dead code.
Fix: Adjust `tier_rank` sorting based on policy:
```python
prefer_paid = (args.complexity == "high" and policy_name in ("best_quality", "high_stakes"))
tier_rank = {"free": 1 if prefer_paid else 0, "paid": 0 if prefer_paid else 1, "gated": 0 if prefer_paid else 1}
```
Test: Run `router.py dispatch --task "complex architectural refactor" --complexity high --policy best_quality` with paid enabled and verify that an eligible strong paid model outranks a weak free model.

---

### F4 [high] `circuit_open` model filtering in `cmd_dispatch` leaves models in `cands` when blacklisted by circuit
Invariant: `C6`
Where: `cmd_dispatch (lines 4456-4458)`
What:
```python
if circuit_open(ident):
    circuit_skipped.append(ident)
    continue
```
In `circuit_record_locked` and `circuit_open`:
```python
def circuit_open(model):
    d = load_circuits()
    entry = d["models"].get(canonical_model(model)) or {}
    ...
```
`canonical_model(model)` does `(model or "").replace("models/", "").strip()`.
In `cmd_dispatch`:
`ident = m.get("name") or m.get("id")`
For Gemini models, `ident` is often `models/gemini-2.5-flash`.
When a reservation fails or succeeds, `settle_failed` calls:
`_circuit_record_locked(item["model"], False)`
where `item["model"]` is `gemini-2.5-flash` (because in `cmd_call`, `model = args.model.replace("models/", "")`).
So in `circuits.json`, the key is `gemini-2.5-flash`.
At line 4456, `cmd_dispatch` passes `ident` (`models/gemini-2.5-flash`) to `circuit_open(ident)`.
`circuit_open` strips `models/` so that matches.
BUT for `lmstudio-local`, `ident` is `local:<device>:<key>` or `local:<key>`, while the fitness record and circuit records are stored under `canonical_model(job.get("model"))`.
More critically: in `cmd_dispatch`, `blacklisted` is computed as:
```python
blacklisted = {b.get("model") for b in rt.get("blacklist", [])}
```
If a user blacklists `gemini-2.5-flash`, but registry entry has `m.get("name") == "models/gemini-2.5-flash"`, `ident in blacklisted` is `False`! The blacklisted model is NOT rejected and can be selected as primary or fallback, directly violating invariant `C6` ("Excluded devices, blacklists and circuit-open models never return as primary or fallback").
Fix: Canonicalize `ident` and `blacklisted` before checking:
```python
blacklisted = {canonical_model(b.get("model")) for b in rt.get("blacklist", []) if b.get("model")}
canon_ident = canonical_model(ident)
if canon_ident in blacklisted or ident in blacklisted:
    rejected[ident] = "blacklisted"
    continue
```
Test: Add `gemini-2.5-flash` to blacklist via `router.py blacklist --add --model gemini-2.5-flash`. Run `router.py dispatch --task "hello"` and verify `models/gemini-2.5-flash` is rejected with `blacklisted`.

---

### F5 [high] Fallback chain duplicates the primary model when `cands` has fewer than 4 models
Invariant: `C3`
Where: `cmd_dispatch (lines 4707-4720)`
What: Construction of `fallbacks`:
```python
primary = cands[0]
fallbacks = []
seen = {(primary["provider"], primary["family"])}
for c in cands[1:]:
    key = (c["provider"], c["family"])
    if key in seen:
        continue
    fallbacks.append(c)
    seen.add(key)
    if len(fallbacks) >= 3:
        break
for c in cands[1:]:
    if len(fallbacks) >= 3:
        break
    if c not in fallbacks:
        fallbacks.append(c)
```
If `seen` initialized with `(primary["provider"], primary["family"])`, and the second loop iterates `for c in cands[1:]`, if `c not in fallbacks:` appends `c`.
However, `cands[1:]` contains candidate dicts. In Python, dict equality `c not in fallbacks` compares all keys and values.
If `cands` has candidate models that have identical attributes except `model` (or if identical model entries exist under different aliases), or if `primary` happens to share attributes with another candidate, but more importantly:
Look at `cmd_queue_run` line 6984:
```python
chain = job.get("model_chain") or [job.get("model")]
index = min(int(job.get("model_index", 0)) + 1, len(chain) - 1)
next_model = chain[index]
```
In `cmd_queue_submit` line 7262:
```python
"model_chain": [args.model] + fallback_models,
```
If `fallbacks` contains the same model as `args.model` (which happens if `fallback_models` has duplicates or if `_registry_model` resolves aliases), the queue retries on the exact same model that just failed.
Even worse: in `cmd_dispatch` line 4710:
`seen = {(primary["provider"], primary["family"])}`
If all other available models share the same provider and family (e.g. all available local models are `lmstudio-local` / `lmstudio-local`), the first loop adds ZERO fallbacks because `(c["provider"], c["family"]) in seen` is True for all of them!
Then the second loop fills `fallbacks` with up to 3 models from the same family.
AND if `best_free` at line 4721 triggers:
```python
best_free = next((c for c in cands[1:] if c["tier"] == "free"), None)
if best_free and best_free not in fallbacks:
    fallbacks = (fallbacks[:2] + [best_free]) if len(fallbacks) >= 3 \
        else fallbacks + [best_free]
```
`best_free` does NOT check whether `best_free["model"] == primary["model"]`! If `primary` is `cands[0]`, `cands[1:]` does not contain `primary`, so `best_free` won't be primary, but if `best_free` was already added in `fallbacks` under an equivalent dict or modified dict, `in` checks can fail if `rationale` string mutated.
To guarantee `C3` ("Fallbacks are diverse and each is individually admissible at selection time"), models in `fallbacks` must be unique by `c["model"]` and must not equal `primary["model"]`.
Fix: Ensure model deduplication by canonical model ID:
```python
seen_models = {canonical_model(primary["model"])}
fallbacks = []
seen_families = {(primary["provider"], primary["family"])}
for c in cands[1:]:
    m_id = canonical_model(c["model"])
    key = (c["provider"], c["family"])
    if key in seen_families or m_id in seen_models:
        continue
    fallbacks.append(c)
    seen_families.add(key)
    seen_models.add(m_id)
    if len(fallbacks) >= 3:
        break
for c in cands[1:]:
    if len(fallbacks) >= 3:
        break
    m_id = canonical_model(c["model"])
    if m_id not in seen_models:
        fallbacks.append(c)
        seen_models.add(m_id)
```
Test: Run dispatch when only 2 models exist in `lmstudio-local`. Verify fallback chain contains exactly 1 unique model and does not repeat `primary`.

---

### F6 [medium] `dispatcher_manifest` returns models with broken availability status and crashes on null context
Invariant: `G3`, `C4`
Where: `_model_manifest_entry (lines 2308-2357)` and `dispatcher_manifest (lines 2360-2414)`
What: In `_model_manifest_entry`:
```python
quota_today = None
if provider == "gemini":
    eff = effective_limits(reg, fam)
    used = day_family(state, pacific_today(), fam)["requests"]
    rpd = eff.get("rpd")
    quota_today = {"requests": used, "rpd": rpd}
    if rpd == 0:
        reasons.append("zero_quota")
    elif rpd is not None and used >= rpd:
        reasons.append("daily_quota_exhausted")
```
Notice:
1. `_model_manifest_entry` checks `rpd`, but does NOT check `tpd_input`. If daily input tokens are exhausted, `available` remains `True` in the manifest even though `cmd_dispatch` and `check_quota` will immediately reject the model with `daily budget exhausted`.
2. `_model_manifest_entry` does not check whether `open_net` models have an active API key (`open_net_selectable`) or if llama-swap servers are reachable.
3. In `_manifest_prompt` (lines 2416-2439):
`manifest["limits"]["gemini_pro_disabled"]` is displayed, but if `reg.get("quota_limits")` is missing or None, it handles `gemini-pro`, but at line 2432:
`"Queue: %dq/%dr. Limits: billing=%s, gemini-pro-disabled=%s." % ...`
If `limits` has `excluded_devices` containing empty strings, the sorting outputs empty tokens.
Fix: In `_model_manifest_entry`, check `tpd_input` against today's input tokens:
```python
    tpd = eff.get("tpd_input")
    used_tok = day_family(state, pacific_today(), fam).get("input_tokens", 0)
    if (rpd is not None and used >= rpd) or (tpd is not None and used_tok >= tpd):
        reasons.append("daily_quota_exhausted")
```
Test: Set Gemini usage to exceed `tpd_input`. Call `router.py capabilities --json` and verify the model's `available` is `False` with `daily_quota_exhausted`.

---

### F7 [medium] `cmd_dispatch` crashes on unhandled `TypeError` when comparing `context < estimated_tokens`
Invariant: `C4`
Where: `cmd_dispatch (lines 4536-4539)`
What:
```python
context = int(m.get("context") or 0)
if "long-context" in needs and context < estimated_tokens:
    rejected[ident] = "context too small"
    continue
```
In `llamaswap_inventory_entries` line 987:
`"context": (int(m.get("context_length") or (m.get("meta") or {}).get("n_ctx") or 0) or None)`
`context` can be set to `None` in the registry overlay!
When `m.get("context")` is `None`:
`int(m.get("context") or 0)` evaluates to `int(0) = 0`.
However, in `open-net` models merged by `merge_open_networks` line 5772:
`"context": int(meta.get("context_length") or meta.get("n_ctx") or 0) or None`
Again, `context` can be `None`.
Now check line 4673 in `cmd_dispatch`:
`cands.append({..., "context": context, ...})`
Here `context` is `0`.
Now check `cmd_capabilities` / `_model_manifest_entry` line 2346:
`"context": m.get("context")`
If `needs` contains `"long-context"`, `context < estimated_tokens` evaluates `0 < estimated_tokens` which is `True`, rejecting any model whose context was `None` (unknown). That is safe, BUT at line 4585:
```python
price = price_for(reg, ident, fam) or {}
...
rate = float(entry["in_per_mtok"]) + float(entry.get("out_per_mtok") or 0) / 4.0
```
If `price.get("in_per_mtok")` is non-numeric (e.g. `""` or invalid in custom `registry.json`), `float()` raises an uncaught `ValueError`, terminating `dispatch` with an unhandled exception instead of failing closed with `EXIT_POLICY` per invariant `C1`.
Fix: Wrap pricing float parsing in a try/except block:
```python
try:
    in_rate = float(entry.get("in_per_mtok") or 0)
    out_rate = float(entry.get("out_per_mtok") or 0)
    rate = in_rate + out_rate / 4.0
    if provider == "gemini" and not billing_active:
        rate = 0.0
    score += min(10.0, rate) * float(weights.get("cost", 1.0))
except (TypeError, ValueError):
    score += 8.0 * float(weights.get("cost", 1.0))
    rationale.append("price invalid")
```
Test: Add an invalid string price `"in_per_mtok": "invalid"` to a registry entry and run `router.py dispatch --task "hello"`. Verify clean completion without an unhandled exception.

---

### F8 [low] `llswap_meta` incorrectly classifies 3B models as strong if model name contains both
Invariant: `C4`
Where: `llswap_meta (lines 947-952)`
What:
```python
if any(t in low for t in ("30b", "32b", "34b", "35b", "40b", "70b", "72b")):
    base["capability_class"] = "strong"
elif any(t in low for t in ("0.5b", "1.5b", "2b", "3b", "4b")) \
        and base["capability_class"] != "strong":
    base["capability_class"] = "lite"
```
Why: If a model name is `qwen2.5-3b-instruct-q4_k_m.gguf`, `t = "3b"` matches `"3b" in "qwen2.5-3b-..."`, making it `lite`.
However, if a model path contains a parent directory or quantization note like `models/30b-converted/model-3b.gguf`, `"30b" in low` evaluates `True` first, setting `capability_class = "strong"`.
Because the check uses substring containment `t in low` without boundary checks, strings like `13b` match `3b` if order were reversed, or `30b` matches a path containing `130b` or `step-30b`.
Fix: Use regex word/boundary matching:
```python
if re.search(r"\b(?:3[0245]|40|7[02])b\b", low):
    base["capability_class"] = "strong"
elif re.search(r"\b(?:0\.5|1\.5|[1-4])b\b", low):
    base["capability_class"] = "lite"
```
Test: Pass `llswap_meta("foo-3b-q4.gguf")` and verify `capability_class == "lite"` even if path contains `30`.

---

### Updates

1. **Unify model identity canonicalization across routing and runtime stores**: In `_model_manifest_entry`, `cmd_dispatch`, and `cmd_interact`, model IDs are compared inconsistently (some strip `models/`, some strip `local:`, some match against `api_model`). Introduce a helper `normalize_model_id(ident)` and use it across `blacklisted`, `circuit_open`, `_is_primary`, and `_registry_model`.
2. **Remove dead/redundant second fallback loop in `cmd_dispatch`**: In lines 4714-4720, the second loop over `cands[1:]` attempts to add fallbacks if `len(fallbacks) < 3`, but does not enforce family diversity or deduplication cleanly. Consolidate into a single pass that picks diverse providers/families first, then fills remaining slots up to 3 with unique candidates.
3. **Synchronize `dispatcher_manifest` task classes and needs**: `dispatcher_manifest` hardcodes `task_classes = ["chat", "code", "vision", "extraction", "summarization", "research"]` and `needs = ["vision", "tools", "json", "long-context"]`. In `cmd_feedback`, `--task-class` choices match, but `cmd_dispatch` supports `--complexity` and `--priority`. Expose valid `complexity` and `priority` options in `capabilities` so UI and agent callers do not guess.

---

### New features

1. **Structured rejection reasons in `dispatch --json`**:
   - *Gap*: When `cmd_dispatch` fails with `EXIT_FAIL` and `no_eligible_models`, the rejection reasons map `rejected` is returned in JSON on stderr via `fail()`. But when dispatch succeeds, the `rejected` dictionary only contains models that failed initial filters, omitting why candidates ranked where they did.
   - *Design*: Include `"candidate_scores": [...]` with score breakdown per candidate in the JSON output when `--all` or `--verbose` is passed to `dispatch`.
   - *CLI surface*: `router.py dispatch --task <task> --explain [--json]`

2. **Policy simulation / dry-run routing check**:
   - *Gap*: App developers and agent skills need to test if a given prompt and need set would route to local or WAN without reading full dispatch logs.
   - *Design*: Add `--dry-run` to `dispatch` that skips `DISPATCH_LOG_PATH` state mutation and returns matching candidates without logging.
   - *CLI surface*: `router.py dispatch --task <task> --dry-run [--json]`

---

### Open questions

1. In `registry_with_discovery` (lines 685-721), the overlay can retire models by setting `prov["retired"] = ov["retired"]`, but `cmd_dispatch` never inspects `prov.get("retired")`. If a model was retired during a discovery probe, does the registry intend for it to be disqualified immediately during candidate filtering in `cmd_dispatch`?

---

Reviewed and found sound:
- Quota Pacific-midnight reset and daily limits calculations in `check_quota` and `day_family`.
- Task fingerprinting (`task_fingerprint`) and deduplication blocking logic in `cmd_dispatch`.
- Fail-closed behavior of `sensitive_mode()` and `_sensitive_allows()` for WAN endpoints.