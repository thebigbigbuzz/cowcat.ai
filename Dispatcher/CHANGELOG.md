# Changelog

All notable changes to the cowcat.ai dispatcher core are documented here.
Versioning: SemVer, maintained independently from the cowcat.ai app.

## v0.14.39 — 2026-12-31
### Fixed
- **`bounds.daily_tokens = 0` means unlimited.** `bounds_snapshot`'s daily
  token branch still treated 0 as a hard stop ("daily token cap reached
  (N of 0)") even though `daily_requests = 0` was already unlimited. Both
  now use a `> 0` guard; `bounds.daily_token_caps` stays the per-class off
  switch, and per-minute rates / monthly spend keep 0 = zero.
- **Documented the 0 = unlimited rule** in SKILL.md (daily requests, daily
  tokens, `duplicate_limit`). Regression tests cover both zero-cap cases.

## v0.14.38 — 2026-12-30
### Fixed
- **No hourly request cap on hosted provider families.** `DEFAULT_BOUNDS` and
  `BOUND_KEYS` drop `hourly_requests` (previously 80 per family), so admission
  no longer refuses calls with `hourly request cap reached`. The `bounds`
  snapshot still reports `requests_hour` / `family_requests_hour` for
  visibility; daily request, per-minute rate, daily token, spend and
  loop-guard bounds remain enforced.

## v0.14.37 — 2026-12-27
### Added
- **Quota-wait status frames on `stream --wait`.** While admission sleeps for a
  full rolling minute window, `stream` writes a
  `data: {"cowcatStatus": "Rate limit hit; retry shortly - waiting Ns for the
  Gemini quota window"}` line to stdout before the Gemini SSE passthrough. The
  frame carries no candidates, so SSE consumers that do not know the field
  ignore it; the app shows it in the live status line.
- **Transient provider retries on `stream`.** `stream` now accepts `--retries`
  (default 2) and `--max-backoff` (default 30s) and retries a transient 429/5xx
  raised when opening the provider stream, only when no JSON data frame has
  been relayed yet (no duplicated output). Daily-quota 429s stay definite and
  their reservation is reclaimed.
- **Retry-delay hints.** `_retry_after_seconds` takes the `Retry-After` header,
  else a `retryDelay` or "retry in Ns" value in the error body (used by `call`
  and `stream` backoff).
- **Paid-tier limits for the flash families.** `registry.json` gains
  `paid_rpm`/`paid_rpd` for `gemini-flash` (1,000 / 10,000) and
  `gemini-flash-lite` (4,000 / 150,000, Tier 1 readings). They apply only when
  `billing_active` is true.

### Fixed
- **`--wait` no longer spins on impossible requests.** When one request's
  estimated input alone exceeds `tpm_input`, `check_quota` returns retry 0
  with an explanatory reason, so admission fails immediately instead of
  sleeping out five 65s windows.
- **`--wait` help text** states that it waits for the rolling quota window
  (both `call` and `stream`); interactive app callers pass `--wait`.

## v0.14.36 — 2026-12-27
### Added
- **Credits-exhaustion fallback.** `openai-call` reports HTTP 402 / credit
  exhaustion (OpenRouter `weight_exceeds_budget`, 429 `insufficient_quota`, …)
  as exit 4 with error `credits` plus a `fallback` model id: a free/local/LAN
  model fitted to the task. It filters disconnected local models, excluded
  devices, unselectable llama-swap models, blacklist, circuits, the primary's
  llama-swap server and Sensitive mode (WAN blocked), and ranks saturated
  models lower. Other HTTP errors stay `http_<code>` at exit 1.
- **llama-swap prompt cache.** `openai-call` sends `cache_prompt: true` to
  llama-swap models; the field is stripped for every other provider.
- **Auto-compaction hooks.** The queue runner and peers watcher run the compact
  pass every 6 h (stamp `state/compact.stamp`); failures are swallowed so
  housekeeping can never take a runner down.

### Fixed
- **Observed p95 latency penalty** steepened to `min(40, p95/5)` × the policy
  latency weight (rationale `very slow observed p95` at ≥600 s) so a model with
  a many-minute tail loses primary instead of burning a worker timeout.
- **`compact` prunes stale fitness** entries for models the registry can no
  longer route, retaining entries with events in the last ≥7 days and skipping
  the prune when the registry is unavailable; dry-run writes nothing.
- **High-complexity warning** is suppressed for own-hardware and strong-class
  models (it fired on 95/200 recent routes).

## v0.14.35 — 2026-12-26
### Added
- **Shared provider wire contracts.** `provider_contracts.json` is the single
  source of truth for truncated finish reasons, `chat_template_kwargs`-capable
  providers, open-net `max_completion_tokens` endpoints and tool/JSON feature
  keys, and Copilot `max_completion_tokens` policies. `router.py` loads it with
  an embedded fallback; the Swift app consumes the same file through
  `ProviderContracts.swift` and both test suites assert parity.
- **GitHub Copilot is a first-class dispatcher provider.** `probe-copilot`,
  `list`, `dispatch`, `capabilities`, `connector-status` and `openai-call`
  (chat-completions and Responses-only models) all support `copilot:<model>`,
  including `max_completion_tokens` for GPT/reasoning ids, Responses
  translation and `response.incomplete` truncation handling.
- **DeepInfra is an open-network provider.** Metadata from
  `/v1/openai/models?filter=with_meta`, context/limit fields and per-million
  pricing are normalized like every other endpoint.
- **Providers learn and re-evaluate their quirks.** Measured capability
  outcomes are recorded in `state/capability_observations.json`; fresh
  measurements override registry claims, expire after 14 days and active
  observations refresh daily. Open-net metadata is re-probed on a 6-hour TTL
  and `connector-status` reports staleness.

### Fixed
- **Gemini HTTP 400 hardening.** Trailing unanswered `functionCall` turns get a
  synthetic error `functionResponse`; body-file calls honor output/thinking
  caps; empty schema keys and empty assistant turns are omitted; transcripts
  cannot begin with a function-call turn, end on a model turn or carry an
  orphan function response. Auto-provider learning records only real parameter
  rejections and re-evaluation expires stale facts.
- **Provider 400 hardening and capability parity.** Unsupported
  `chat_template_kwargs` are never sent to open-network/Copilot calls,
  including body-files and queued jobs; Groq/Cerebras retries and body-files
  use `max_completion_tokens`; all three cap keys lock caller budgets; absent
  local/llama-swap capability metadata is unknown; open-net
  `supported_features` no longer raises `NameError`.
- **OpenAI-compatible response quirks normalized.** Legacy `function_call`,
  `reasoning_details`, object-valued arguments, missing tool-call ids,
  `input_tokens`/`output_tokens` usage and every truncation spelling are
  normalized.
- **`probe-open-net` honors per-endpoint catalog paths and shapes.** Includes
  OpenAI-style bases (`/v1/openai`), `{data:[...]}`/`{models:[...]}`/bare
  arrays/single objects, and reports a 200 non-JSON body as `bad_response`.

### Changed
- **Centralized no-redirect keyed HTTP.** Every provider request goes through
  the module-level no-redirect opener (`_http_open`), so Authorization/bearer
  keys cannot be replayed to a redirect target; redirects are refused and
  reported.
- **Leaner WAN requests and stricter interface handling.** Open-network catalog
  normalization covers every endpoint shape (OpenRouter, Groq, Cerebras,
  Mistral, Together, Hugging Face Router, DeepInfra, NVIDIA); OpenRouter tool
  requests set `provider.require_parameters`; models that cannot call tools
  receive no tool specs or workspace tool context; Gemini/OpenAI truncation
  guards drop partial tool calls.
- **GitHub Models retired as an open-network endpoint.** Old configs still
  resolve their catalog path through a legacy `models_path` mapping.
- **Faster, leaner test suite.** Regression duplicates were consolidated,
  `test_router.py` was split by domain with shared fixtures in
  `_router_support.py`, subprocess wake is opt-in so stub tests no longer sleep
  on LM Studio, and `run_tests.py` runs cases in parallel with scrubbed env.

---

Earlier release notes are kept in the Git history (`git log -- Dispatcher/CHANGELOG.md`).
