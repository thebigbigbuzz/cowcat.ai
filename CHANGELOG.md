# Changelog

All notable changes to cowcat.ai are documented here. Releases before
v0.40.0 shipped as "pre-rename"; entries below use the current name.
Format: [Keep a Changelog](https://keepachangelog.com/) · Versioning: SemVer.

## Unreleased
### Added
- **Google Drive connector (Settings → Connectors).** Native, standards-compliant
  Google Drive integration with no third-party dependencies: OAuth 2.0 for
  Desktop Apps (PKCE S256, `127.0.0.1` loopback redirect, system browser,
  offline/consent, login-Keychain tokens, single-flight refresh, revoke on
  disconnect) and a Drive API v3 REST client (My Drive + shared drives,
  multipart and resumable uploads, exports and partial reads, permissions,
  comments, replies, revisions, changes, shared-drive CRUD, empty trash).
  Three model tools — `google_drive`, `google_drive_permissions`,
  `google_drive_activity` — are offered only when an OAuth client is
  configured and the account is connected, and follow the normal tool policy.
  Drive results are tagged sensitive: a chat that has read Drive data is
  pinned to on-device/LAN models, dispatcher delegation is refused for that
  chat, and Sensitive mode blocks the connector entirely. New
  `--google-drive-test` selftest (235 offline checks) runs in CI. See
  [docs/GOOGLE-DRIVE.md](docs/GOOGLE-DRIVE.md).

### Fixed
- **Drive content-taint gaps in background calls.** A Drive-tainted chat now
  pins every chat-derived background call local: the dispatcher
  interaction-review record carries the sensitive flag, the chat-title scan and
  dispatcher push wake refuse to run on a WAN model, and the Model-check tool
  reviewer only picks on-device/LAN candidates (LM Link excluded).
- **Google Drive connector edge cases.** `list` keeps its default
  `trashed = false` clause when the word "trashed" only appears inside a
  quoted query literal; `update` rejects empty `content`/`source_path` (which
  silently became a metadata-only no-op), refuses `mime_type`/`convert_to`
  without media, and treats a Google MIME passed as `mime_type` as a
  conversion target; `download` only applies `export_mime_type` to Google
  Workspace documents and includes the file's web link in the not-text error;
  `save_to` refuses a clipped export instead of writing a partial file;
  `save_to`/`source_path` resolve symlinks before the workspace containment
  check (matching the workspace file tools).
- **OAuth loopback listener race and Connectors busy state.** The callback
  timeout task is now synchronized under the listener lock, and Connect marks
  the model busy before its first await so a second click cannot start a
  parallel OAuth flow.

## v0.72.10.50 — 2026-12-26
### Fixed
- **Flaky CI selftest.** `stream drains stderr concurrently` used a bare
  `/usr/bin/python3` child on the GitHub runner, which timed out on a cold or
  stub interpreter even though stderr draining worked. The probe now fills
  stderr with POSIX `head`/`tr` and allows 10 seconds.

## v0.72.10.49 — 2026-12-26
### Added
- **Intel (x86_64) build support, integrated into `main`.** `scripts/fetch_python.sh`,
  `make_app.sh`, `make_dist.sh` and `make_dmg.sh` accept `COWCAT_ARCH` and
  `COWCAT_APP`, cross-compile x86_64 on Apple silicon, verify the bundled Python
  runtime matches the target architecture, and name artifacts
  `cowcat.ai-<version>-<arch>.{zip,pkg,sha256,txt}` so arm64 and x86_64 publish
  from one version. `scripts/verify_intel_build.sh` adds an x86_64 cross-compile
  check to CI. Release notes for x86_64 call out that LM Studio does not run on
  Intel Macs (use Ollama, llama.cpp, vLLM, an LM Link / LAN peer, or Gemini).
- **arm64 and x86_64 release artifacts** for this version; both are published on
  the GitHub release.

## v0.72.10.48 — 2026-12-26
### Added
- **Shared provider wire contracts (Python + Swift).** `Dispatcher/provider_contracts.json`
  is the single source of truth for provider quirks: truncated finish
  reasons, `chat_template_kwargs`-capable providers, open-net token-field
  endpoints and tool/JSON feature keys, Copilot `max_completion_tokens`
  policies, and chat-stream capability gates. `router.py` and the Swift
  `ProviderContracts.swift` both load it with embedded fallbacks (so minimal
  installs keep working), and both test suites assert JSON/fallback parity.

- **Background interaction review updates learned instructions.** A core rule
  (`AgentContext.interactionReviewGuidance`) now travels with every agent turn.
  Each completed chat turn records a compact, bounded interaction (request,
  outcome, error/tool-error text, model, workspace; secrets redacted, 200-record
  log) via `record-interaction`. When due (single detached slot, 120 s minimum
  interval, idle-runner hook), a separate free model picked by
  `auto_review_pick` (own hardware first; local/LAN only when the interaction is
  sensitive or Sensitive mode is on) reviews pending records with
  `interaction-review` and returns strictly validated JSON (`add`/`update`/
  `remove`). Rules are capped (30 rules, 280 chars each, 8 KB store;
  secrets/emails rejected, duplicates collapsed) in
  `state/learned_instructions.json` and injected into future agent turns by
  `AgentContext`. The review is silent (no queue job or inbox notice), shares
  the Settings auto-review switch, and can be disabled separately with
  `COWCAT_AI_INTERACTION_REVIEW=0`.

- **GitHub Copilot is a first-class dispatcher provider.** `probe-copilot`
  (or the idle runner's 6-hour TTL) fetches the account's `/models` catalog
  with the `gh` login / `GH_TOKEN`; Copilot models then appear in `list`,
  `dispatch`, `capabilities` and the connector strip as `copilot:<model>` with
  their real context, tool/vision and transport metadata. `openai-call` (and
  therefore the queue/research worker pool) calls both chat-completions and
  Responses-only Copilot models: GPT/reasoning ids receive
  `max_completion_tokens`, Responses requests translate messages, tools,
  images and `response_format` and set `store: false`, `response.incomplete`
  truncation is reported and content filters fail with `provider_error`.
- **DeepInfra is an open-network provider.** `registry.open_networks.endpoints`
  now includes DeepInfra (`https://api.deepinfra.com/v1/openai`, metadata from
  `/v1/openai/models?filter=with_meta`, `DEEPINFRA_API_KEY`); its `metadata`
  tags, context/limit fields and per-million pricing are normalized like every
  other endpoint, and the Swift picker/taxonomy orders it as its own model
  class (`ModelClass.deepInfra`).
- **Providers learn and re-evaluate their quirks.** The dispatcher records
  measured capability outcomes (a request with `tools`/`response_format`/
  image input that succeeded, or a provider 400 that rejected it) in
  `state/capability_observations.json`; a fresh measurement overrides the
  registry claim and expires after 14 days so facts are re-checked. Open-net
  provider metadata is re-probed on a 6-hour TTL by the idle queue runner
  (off the claim path), `probe-open-net --if-stale SECONDS` supports explicit
  TTL refreshes, and `connector-status` reports probe staleness.

### Fixed
- **Capacity-aligned token/context limits and long waits.** The router no longer
  imposes a generic tokens/minute default: its throughput depends on the
  destination provider and model. Explicit global or per-family TPM settings
  still enforce when configured. Removed the live 250,000 TPM override while
  preserving the other live bounds. Copilot Auto now sizes to the model's
  advertised context window (up to 1.05M in the current catalog), and cloud
  context choices now include 256k, 512k and 1M. Explicit `dispatcher_result`
  waits may run up to 10 minutes, matching the batch wait ceiling, but still
  default to zero; background jobs may run for up to 7 days and use push
  delivery rather than parking the conversation.
- **Copilot context windows and reply reserves.** Copilot models now use the
  per-model context window and `max_output_tokens` published by GitHub's
  catalog instead of the 20k local fallback. Cloud Auto budgets are bounded by
  the model window even without an explicit cloud limit, so a 16k Copilot model
  is no longer overfilled and a 400k/1M model is not artificially capped at
  20k. Copilot Auto resolves its selection before sizing the request, and the
  cached selection's window/reply ceiling drives the context meter too.
- **Daily token cap status and Settings errors.** A mixed `open-net` family no
  longer reports its cap as wholly off when only one class is disabled; the
  remaining capped classes still count. A failed Settings toggle now restores
  the stored value without losing the error that explains the rollback.
- **PII validation no longer matches across line breaks.** Postal-address and
  phone patterns now stay on one line, so a date or count ending a line cannot
  pair with a following word like Drive and raise a false positive. The
  personal Google Drive sibling note was reworded to point at
  `[[google-drive-local-mount]]`, and `memory_validate` now reports clean.
- **Generic dispatcher token-rate default removed.** Supersedes the earlier 250,000 TPM default:
  the router now leaves global TPM unset by default because it has no single
  inference-throughput capacity; operators can configure a measured global or
  per-family limit. Request, hourly/daily, spend and loop-guard bounds remain.
- **Blacklisted models stay selectable by the user without being dispatched.**
  The dispatcher blacklist is now a routing gate instead of a picker filter:
  `router.py list` still lists blacklisted models (flagged `manual_only`), so
  the app's model menu keeps them for manual chat. Delegated work still never
  reaches them: `dispatch`, `interact`, `queue submit`/`batch`/`retry`,
  fallback chains, autoswitch, auto-review, and jobs queued before the change
  all refuse a blacklisted model (error `model_blacklisted`, telling the agent
  to leave the model unset), and the Router Dashboard labels the list as
  manual-only.
- **Thinking & tools pane bottom no longer clips.** The transcript viewport is
  now measured from the pane's visible bounds (backing pixels) instead of the
  Metal drawable, so a layout/resize can never make the scroll window taller
  than the pane and push the last lines below its lower edge. The CoreText
  layout is also verified to cover the whole transcript and grows if the
  suggested height comes up short, so the final line is never dropped.
- **Long tool output is no longer cut off at 4,000 characters.** The Thinking
  & tools pane renders the full tool message (the activity window budget still
  bounds how much is kept) and honours the pane's text-size setting.
- **Shell parse errors explain themselves.** When a command fails with a shell
  parse/syntax error, the `run_shell` result appends a hint naming the usual
  causes (unbalanced quotes/parentheses, unterminated heredoc, or placeholder
  text such as `***` or `…` inside the command). Built-in agent guidance now
  states that `run_shell` executes command text verbatim and placeholders must
  not replace command substitutions or arguments.

- **Capability metadata is tri-state, so providers without parameter
  metadata are not locked out.** Open-network entries now keep `tools` /
  `json` / `vision` as `true`/`false`/`null` and record their source; absent
  `/models` metadata (Groq, Hugging Face, NVIDIA) is unknown, not false, and
  `dispatch --needs tools|json|vision` rejects only an explicit false (unknown
  candidates are admitted but ranked below verified ones). Gemini flash-lite
  and Gemma registry entries no longer claim `tools: false`, which had made
  `dispatch --needs tools` refuse models whose live function calling works.
- **OpenAI-compatible response quirks normalized.** Legacy `function_call`
  responses become `tool_calls`, `reasoning_details` (text/summary) joins the
  reasoning fallbacks, object-valued `arguments` are stringified, missing
  tool-call ids are synthesized, `input_tokens`/`output_tokens` usage is
  read, and every truncation spelling (`length`, `max_tokens`,
  `max_output_tokens`, `MAX_TOKENS`) is treated as truncated.
- **GitHub Copilot quirks accommodated.** GPT/reasoning Copilot models send
  `max_completion_tokens` instead of `max_tokens` (bare-400 fix); Responses
  requests set `store: false` and handle `response.incomplete` / `status:
  incomplete` (truncated turns keep text and drop partial tool calls;
  content filters surface as errors); streaming reasoning parses
  `reasoning`, `reasoning_content` and `reasoning_details`; tool-call guard
  covers all truncation spellings.
- **Gemini no longer returns HTTP 400 on long tool-loop chats.** When the
  request was trimmed to the Gemini prompt budget, the oldest kept unit could
  be an assistant tool-call turn, so the transcript opened with a function call
  and Gemini rejected it ("Please ensure that function call turn comes
  immediately after a user turn or after a function response turn"). The
  trimmed window now opens with a short user turn when the cut lands on a
  call/result unit. It now seeds a user turn before any leading non-user turn,
  and empty assistant placeholders are skipped.
- **Every open-network catalog shape is normalized on ingest.** OpenRouter
  (`supported_parameters`, architecture/modalities, pricing), Groq
  (`supported_features`, `context_length`/`context_window`,
  `max_completion_tokens`), Cerebras (`capabilities`, `limits`), Mistral
  (`capabilities`, `max_context_length`), Together (bare JSON array,
  per-million pricing), Hugging Face Router (`providers[]` aggregated
  conservatively: minimum context window, minimum max-output tokens, minimum
  input/output price, authoritative tool/structured-output flags), DeepInfra
  (`metadata` tags, context, max tokens, pricing, discount) and NVIDIA (bare
  `/models` stays tri-state unknown). Pricing is stored internally as USD per
  token; `metadata.max_tokens` equal to the context length is treated as a
  context restatement, not an output cap. `_open_model_kind` judges by the
  output side of the modality, so OpenRouter vision-chat rows
  (`text+image->text`) are kept as chat instead of being dropped. Together's
  base URL is the current `https://api.together.ai/v1`.
- **Groq and Cerebras send `max_completion_tokens`.** Both registry endpoints
  declare `max_tokens_field: max_completion_tokens`; `_open_net_tokens_field()`
  applies the same default for those ids and `openai-call` translates
  `max_tokens`, avoiding the bare HTTP 400 those providers return for
  `max_tokens`.
- **`probe-open-net` honors per-endpoint catalog paths and shapes.** It uses an
  endpoint's `models_path` (including OpenAI-style bases like `/v1/openai`),
  accepts `{data:[...]}`, `{models:[...]}`, bare arrays and single-row objects,
  and reports a 200 non-JSON body as `bad_response` instead of `unreachable`.

- **Gemini 400 hardening for tool schemas.** Gemini schema conversion now
  handles JSON Schema union types (`anyOf`/`oneOf`, including nullable
  branches), `type` arrays (`["string", "null"]`), null enum members and
  implicit object/array/string types, converting them to Gemini's OpenAPI
  subset with `nullable` preserved.
- **Copilot `reasoning_effort` gating.** Non-reasoning Copilot models no
  longer receive `reasoning_effort` (a bare HTTP 400); the field is gated by
  the catalog's `supports.reasoning_effort` capability with a model-id
  contract fallback. `stream_options` is contract-gated as well.
- **No key-bearing HTTP redirects.** Every dispatcher provider request now
  goes through one no-redirect opener, and Swift provider requests use a
  shared no-redirect `URLSession`, so bearer/API keys can never be replayed
  to a redirect target. `chat_template_kwargs` supplied by a body-file or
  queued job is stripped for providers that reject it.

### Changed
- **Mobile client 2.9.4.**
- **Daily token caps can be switched off per model class or for all.**
  Settings → Dispatcher now has an **Enforce daily token caps** master switch
  and per-class checkboxes for Gemini, Copilot, LM Studio Cloud, HF,
  OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral, GitHub, Provider and
  llama-swap. Turning a class (or all) off disables both the provider
  `tpd_input` guard and the strict `bounds.daily_tokens` ceiling for that
  class while request/day, hourly, per-minute, monthly-spend and loop-guard
  caps stay in force; local and LAN remain exempt. Mixed open-net usage counts
  only classes whose cap is on. CLI: `router.py bounds --daily-token-cap
  gemini=off` / `all=off` (repeatable); `bounds --json` and `status --json`
  expose the switches and per-family `daily_token_cap_enabled`, and the Router
  Dashboard shows **daily token cap off** when a class is switched off.
- **Leaner standing context and tool schemas.** Tool descriptions, memory and
  communication guidance, the workspace block, dispatcher guidance and the
  compact memory index were tightened without dropping tools, parameters,
  defaults, enums, ranges or memory notes/slugs. Tool specs drop from ~5,480
  to ~5,140 estimated tokens per request, and the dispatcher protocol prompt
  stays under its 1,200-character cap.

- **Provider 400 hardening and capability parity.** Unsupported llama.cpp
  `chat_template_kwargs` are no longer sent to open-network or Copilot calls
  when a thinking budget is recorded (including queued code jobs' default 0).
  Groq/Cerebras retries now write `max_completion_tokens` and every body-file
  cap key (`max_tokens`, `max_completion_tokens`, `max_output_tokens`) locks
  the budget; Copilot Responses maps all three cap keys and Copilot chat drops
  llama.cpp-only fields. Absent capability metadata from `lms ls` and
  llama-swap is unknown (`None`) with provenance, open-net `supported_features`
  metadata resolves without a `NameError`, active capability observations
  refresh daily instead of expiring after 14 days, Copilot scores as known $0,
  auto-review can pick LM Studio Cloud, workers inherit `GH_TOKEN`/
  `GITHUB_TOKEN`, and the interactions log is fsynced. Gemini bodies with a
  trailing unanswered `functionCall` now append a synthetic error
  `functionResponse` (one per call) instead of plain `"(continue)"` text, and
  Swift truncation detection matches Python (`MAX_TOKEN`).
- **Leaner WAN requests and stricter WAN interface handling.** Gemini
  `--body-file` calls now honor `--max-output-tokens` / `--thinking-budget`
  (so title scans, research and approval review actually stop at their cap);
  empty schema keys (`required: []`, `properties: {}`, `enum: []`) and empty
  assistant turns are omitted from Gemini bodies. A Gemini transcript can no
  longer begin with a function-call turn, end on a model turn, or carry an
  orphan function response (the remaining HTTP 400 shapes reproduced against
  the API), and empty user turns are preserved because Gemini accepts them.
  Open-network catalog
  entries now supply their context window and authoritative tool-calling
  metadata (OpenRouter `supported_parameters`, Copilot
  `capabilities.supports.tool_calls`); models that cannot call tools receive
  no tool specs or workspace tool context. OpenRouter tool requests set
  `provider.require_parameters` so a routed provider cannot silently ignore
  `tools`. Truncated (`length` / `MAX_TOKENS`) Gemini stream turns drop partial
  tool calls, and provider block reasons surface as errors.
- **GitHub Models retired as an open-network endpoint.** GitHub retired the
  service on 2026-07-30, so it is no longer an active
  `open_networks.endpoints` entry; GitHub access is the first-class Copilot
  provider. Old configs still resolve their catalog path through a legacy
  `models_path` mapping.
- **Faster, leaner dispatcher test suite.** Duplicated regression cases were
  removed or consolidated (cross-workspace queue read isolation now lives only
  in `test_queue_ownership`, pre-release no longer repeats privacy-domain,
  announce-gate, schedule-hold, oversized-task, corrupt-state, unknown-model
  or built-app privacy checks already covered elsewhere, worker-env checks
  merged, and the duplicate paid-gate/auto-review/capacity classifications
  dropped): 522 tests instead of 533. Test subprocesses now disable
  local-model wake by default (wake-specific tests opt in), so stub-backed
  tests no longer try to start LM Studio and sleep; queue-run idle waits are
  shortened; idempotency tests wait for the pending record instead of racing
  a fixed sleep. `Dispatcher/tests/run_tests.py` runs the suite across worker
  processes with scrubbed inherited dispatcher state (~50s on 8 workers vs
  ~375s serial) and is now used by CI, `pre_release_test.sh` and `qa_lock.sh`;
  serial `unittest discover` still works. Inherited dispatcher env is also
  scrubbed by the link-cloud router fixture so shell state cannot change
  results.

- **Chat transport and concurrency cleanup.** `ChatModel` provider stream
  selection is centralized in `primaryStream`, `CopilotAuto` lock handling is
  async-safe, and Swift provider HTTP uses the shared no-redirect session.
- **Tests split by domain and deduplicated.** `test_router.py` was split into
  `test_router_core`, `test_router_providers`, `test_router_queue`,
  `test_router_harness`, `test_router_review` and `test_router_servers` with
  shared fixtures in `_router_support.py`; duplicate probe-URL and
  thinking-control assertions were removed, and two test classes previously
  defined after the `__main__` guard are now discovered. The pre-release gate
  now also runs a release Swift build, and `release_check.sh` fails on
  doc/version drift and missing provider-contract keys.


## v0.72.10.47 — 2026-12-24
### Fixed
- **Poll approval integrity.** Fresh unchecked `- [ ]` ballots no longer
  authorize promotion or deletion; an explicit checked `- [x]` line, exact
  action line and validated bare poll ID are required. Ballots now use unique
  names so same-day polls cannot overwrite each other. Archive reasons and poll
  topics are PII-guarded, and validation covers `archive/` and `polls/`.
- **Memory migration safety.** Destination collisions or move failures leave
  legacy source files in place instead of deleting unmoved notes.
- **Memory consistency.** Unknown scopes are refused; symlinked workspaces share
  one canonical store folder and a store created under the earlier unresolved
  path hash is migrated to it; index transactions use an interprocess file
  lock; PII detection adds labeled names and numbered street addresses.
- **Queue read isolation.** Reads, updates, waits and watches are restricted to
  the submitting workspace unless an operator explicitly uses `--force`; queue
  status returns metadata only, queue counts match the visible workspace rows,
  and active jobs stay visible ahead of newer terminal records.
- **Dispatcher process reliability.** Queue workers drain child stdout/stderr
  concurrently into a bounded buffer (16M characters per stream), preventing
  both the pipe-full deadlock and unbounded disk spooling; Gemini streaming
  drains stderr concurrently; inline prompts use owner-only files instead of
  process arguments.
- **Referenced prompt caps.** Path/memory references now obey
  `max_prompt_chars`, including batch items; oversized notes are checked before
  a truncated read; clipping is reported back to the dispatcher (`:clipped`
  batch marker or `warnings` entry) so a partial review is never mistaken for
  a full one.

### Changed
- **Dispatcher 0.14.34.** Bumped for the queue isolation, bounded output drain,
  scoped counts and auto-review setting changes below.
- **Dispatcher efficiency.** Queue heartbeats write every 10 s, permission
  repair runs once per process, batch polling uses a one-second cadence,
  planning/batch submission use bounded ordered concurrency, and the new
  Settings toggle “Review finished queue jobs” can disable silent post-job
  reviews to save model calls/tokens.

## v0.72.10.46 — 2026-12-24
### Changed
- **One memory root (core operational mandate).** All memory stores now live
  under `~/Documents/Master-Memory`: master notes and `MEMORY.md` directly at
  the root, and each workspace's private store in
  `workspaces/<name>-<hash>/` (readable name + SHA-256 of the canonical
  workspace path). No memory store lives inside a workspace or a repo.
- **Automatic migration.** Launch (and first workspace access) moves the legacy
  `~/Documents/cowcat.ai/Master-Memory` and every `<workspace>/.cowcat-memory`
  into the new layout, idempotently; skipped when `COWCAT_AI_MEMORY_ROOT` is
  set. Settings → Memory shows the new workspace store path.
- **Read isolation.** A master grant opens master notes at the root and the
  workspace's own store, but not another workspace's store under `workspaces/`
  (`WorkspaceBackend`, `DispatcherTools` path/ref resolution, promote source).
- **Rules consolidated.** `AgentContext.memoryGuidance` now carries one
  consolidated rule block (storage, recall, write, PII, scope, placement,
  curation, poll gates); the store's governing notes were merged into
  `memory-rules.md` and the four old notes archived; `docs/MEMORY.md` is the
  applied in-repo contract ([MEMORY.md](docs/MEMORY.md)).
- **No unencrypted PII, ever.** `memory_write` (and promotion) refuses notes
  matching email addresses, phone numbers, SSN-shaped government IDs,
  Luhn-valid payment card numbers, private key blocks and API keys; refusal
  names only the category. `memory_validate` reports PII in existing notes and
  in the index. Machine references (`git@github.com:…`, `user@host.local`) are
  not misclassified as email.
- Memory helper scripts (`memory-poll.sh`, `memory-backup.sh`) now use the
  memory root and `workspaces/` layout.

### Added
- `--memory-tool-test`: assertions for the new layout, stable workspace folder
  names, legacy workspace migration, PII classifier/refusal, and promote-source
  scoping; `--memory-report` reports `workspaces_root` and the stores under it.
- `--agent-context-test`: asserts the injected guidance carries the memory
  mandate.

## v0.72.10.45 — 2026-12-24
### Added
- **Code dispatches default to no thinking.** The dispatcher now classifies every
  dispatch (`interact`, `queue submit`, `queue batch`, `dispatch`, direct
  `call` / `openai-call` prompts) and sets `thinking_budget: 0` for code tasks
  unless the caller passes an explicit budget. `dispatcher_interact` gained
  `thinking_budget` (top-level and per `tasks[]` item; 0 disables, >0 allows
  reasoning, inherited by items), plus a compact `thinking_budget` line in
  single-submit replies.
- **Agents are told the rule.** The capabilities prompt, `dispatcher_interact`
  tool description/schema, and usage hint state that code work runs with
  thinking off and how to override it. `dispatch` reports `thinking_budget` and
  `thinking_default`; `interact`/`queue submit` report the applied fields and
  `task_class`.
- **Thinking flags everywhere.** `interact`, `queue submit` and `queue batch`
  accept `--thinking-budget` / `--no-thinking` and forward the budget to queue
  workers (`--thinking-budget`); `queue batch` reports each job's
  `thinking_budget` / `thinking_default`.

### Fixed
- **`call --no-thinking` was advertised but ignored** on the Gemini verb; it
  now maps to thinking budget 0 like `openai-call`.
- **Gemini flash-lite/Gemma no longer get a zero thinking budget.** Those
  models reject `thinkingBudget: 0` with HTTP 400; the router omits the
  thinking config for them (and the automatic default is not sent to generic
  open-network endpoints that may reject unknown fields).
- **Queue workers honor the job timeout in their own HTTP request.** The
  worker command now passes `--timeout` from the job, so an explicit timeout
  above the environment default no longer fails inside the worker first.

### Changed
- **Task class is recorded on queue jobs** from the task, prompt and prompt-file
  head (a code review submitted as a file is now classified code), and
  `job_task_class` prefers the recorded class. File-only submissions also get a
  `dispatch_task` fallback so autoswitch re-ranking has a descriptor. Legacy
  queued jobs are backfilled with the code-thinking default when claimed, so
  already-queued review work also stops burning its budget thinking.
- **Queued LAN/local jobs recompute their default timeout when claimed**, so a
  changed LAN/local timeout setting applies to jobs still waiting in the queue
  (explicit timeouts are preserved).

## v0.72.10.44 — 2026-12-24
### Added
- **LAN/local timeout option for very slow servers.** Settings → Dispatcher →
  **LAN/local timeout** (1 h default, 2 h, 4 h, 8 h, 24 h) sets the default
  per-job timeout for local/LAN models such as llama-swap hosts. It is exported
  as `COWCAT_AI_LAN_TIMEOUT` to every dispatcher subprocess; the router clamps it
  to 60 s..7 days. `dispatcher_interact` gained a `timeout_seconds` argument
  (10..604800; explicit wins over the location default), and the Swift LAN
  client's request and stall timeouts scale with the setting.
- **Autoswitch recomputes the timeout for the new location class.** A hosted
  job that autoswitches onto a LAN/local model now gets the LAN default instead
  of staying capped at the hosted 600 s. A job's explicit timeout is never
  overwritten (tracked as `timeout_explicit`).

### Fixed
- **Stale `error` no longer shown for running/queued jobs.** A job that failed
  its first hop (e.g. a local model with nothing loaded) kept that `error` when
  the queue claimed it for retry/autoswitch, so dashboard/tool output showed
  `running` jobs with an `http_400` error that no longer applied. `_queue_claim`
  moves the prior failure to `last_error` and clears `error`; the app and
  `queue get`/`queue status` only show `error` for terminal (`failed`/
  `cancelled`) jobs.
- **Local models fail closed when LM Studio has no chat model.** A fresh
  `lms ls` inventory with zero chat entries (e.g. only embedding models) now
  yields an empty live set instead of failing open, so dispatch/call report
  `no local chat model loaded` (`device_disconnected`) rather than routing a
  guaranteed `http_400` and wasting a hop on every job. Hand-written fixtures
  without `verified: true` keep the old fail-open behavior.

## v0.72.10.43 — 2026-12-24
### Fixed
- **Dispatcher push wake actually wakes the agent — and survives restarts.**
  After a job completed, the idle watcher could silently fail to resume the
  primary for several reasons, all fixed:
  - The tracked job set was memory-only and was lost on app relaunch or a
    session switch, so completions landed with nobody watching. The app now
    re-adopts non-delivered handoffs for the conversation's controller identity
    (`queue handoffs`) whenever a session loads, and makes sure a queue runner
    is alive (`queue ensure-runner`) so re-adopted work actually progresses
    under the app's own lifecycle and Local Network permission.
  - The idle watcher scanned only the first 50 unread inbox rows for the
    workspace and tried to claim every one, including rows owned by other
    sessions. A backlog could hide a fresh completion, and every poll spawned
    dozens of doomed `queue claim` calls. Inbox reads are now controller-scoped
    (`queue inbox --controller`) and legacy rows resolve without a subprocess.
  - If the user had any draft text in the composer when a `push` notice
    arrived, the wake was dropped forever. The notice is still inserted and
    acknowledged, but the wake is now held and fires on the next idle tick once
    the composer is clear.
  - The batch `dispatcher_interact` result's trailing `next:` hint line was
    parsed as a job id, so the tracked set never emptied and the watcher polled
    forever. It is now skipped (as is any prose without an id).
- **Queue runner no longer wedges on a transient registry error.** A registry
  read failure during the runner's claim loop (for example while the app bundle
  was being replaced during an update) killed the runner via `SystemExit` while
  in-flight workers were still running, holding the runner lock until those
  workers timed out; queued jobs stalled with no results for up to an hour. The
  runner now retries the claim after a short backoff and never exits without
  stopping its active workers.
- **Delegation failures are diagnosable instead of `invalid_item`.** A
  `tasks[]` packet that cannot be resolved now reports
  `error:<i>:<kind>: <detail>` with the reason (`outside_roots` tells you to
  copy the file into the workspace folder, `too_large` names the size limit,
  `bad_ref`, conflicting `prompt`+`path`, …). A `{path, instruction}` object
  that arrived as a JSON-encoded string is decoded instead of being sent to
  the model as literal JSON, and `max_prompt_chars` can now go up to 100,000
  for large review packets.
- **Agents are told workers have no tools.** Tool specs, usage hints and the
  dispatcher protocol prompt now state that queue workers are plain model
  calls with no tools, shell or filesystem: never tell a worker to open a
  path — embed the content or pass `{path, instruction}` (inside the
  workspace folder) / `{ref: "memory:<slug>"}`.
- **Batch `dispatcher_result` no longer hides finished replies behind "all
  done".** When every requested id was already terminal and `include_done`
  was false, the batch returned a bare `all done`, so the primary never saw
  the replies (e.g. workers answering "no source was provided"). It now names
  the ids and says to pass `include_done: true` or read one id.
- **Workers no longer use the primary model's llama-swap server.** The
  dispatcher excluded only the exact primary model id, so `dispatcher_plan`
  kept recommending sibling models on the same llama-swap server (the
  primary chat ran on `llamaswap:jaspurr:qwen4-35b`, workers were sent to
  `llamaswap:jaspurr:tiel-coder-35b`). Because llama-swap serves one model at a
  time per server, every worker job swapped the conversation model out and
  stalled the chat turn. The server hosting the primary model is now reserved:
  `dispatch` / auto-review omit all of its models, explicit submissions
  (`queue submit`, `interact`, `queue batch`, `queue retry`) refuse with
  `model_reserved`, autoswitch skips it and reserved fallbacks are dropped.
- **Dispatcher 0.14.31** ships the runner resilience fix, controller-scoped
  inbox reads, `queue handoffs` discovery, the worker-capability protocol
  prompt and the primary llama-swap server reservation.


## v0.72.10.42 — 2026-12-24
### Fixed
- **Dispatcher dashboard now updates while open.** The Dispatcher sheet
  fetched once on open and stayed stale while work ran. It now auto-refreshes
  every 3 s with active jobs/tasks and every 10 s when idle, guards against
  overlapping refreshes, and shows `updated HH:mm:ss` in the header.
- **Green pane bars pulse slowly while thinking.** The Agent mode, Dispatcher
  and Thinking & tools header bars breathe (1.5 s ease-in-out) while a turn is
  actively running, so a long tool sequence still reads as live. Disabled when
  Reduce Motion is on.
- **Built-in agent instructions allow variable verbosity.** The agent context
  now carries communication rules: match detail to the task, say what you are
  about to do / what came back / what is next, and do not go silent through a
  long tool sequence. The tool-round prompt no longer says "reply with
  nothing" (it still forbids restating earlier text) and the dispatcher
  protocol prompt (0.14.30) carries the same guidance.


## v0.72.10.41 — 2026-12-24
### Fixed
- **LAN/local sessions get a much longer default timeout.** Model calls
  defaulted to 600 s everywhere, so a LAN coder processing a large prompt or
  generating a long reply was killed at 10 minutes. Per-attempt timeouts are
  now location-aware: **3600 s for LAN/local models** (This Mac or linked
  LM Studio, LM Link, llama-swap; `local:`/`llamaswap:`), 600 s for hosted
  providers. Applies to `openai-call`, `interact`, `queue submit`, `queue
  batch` and the queue worker; an explicit `--timeout` always wins.
- **The app's stream watchdog no longer kills healthy LAN sessions.** Direct
  streaming to LAN/loopback model servers now allows 900 s of silence (was
  120 s) and a 3600 s request timeout (was 600 s); hosted providers keep the
  old thresholds. This covers long prompt processing and reasoning pauses on
  slow local models.
- **Dispatcher 0.14.29** ships the location-aware default timeout.


## v0.72.10.40 — 2026-12-24
### Added
- **"Unlimited tool rounds" toggle.** The agent's per-message tool-round cap
  (8 rounds) can now be removed from the tool menu (AGENT LOOP section) or
  Settings → Tools → Agent loop. Off by default; when on, the agent keeps
  calling tools until it produces a final answer. The preference is persisted
  and read live, so flipping it mid-turn lifts or restores the cap on the next
  round. Stop, session changes and workspace switches still end the turn.


## v0.72.10.39 — 2026-12-24
### Fixed
- **Session switch, New Chat and Delete during a live stream now stop it.**
  Switching sessions mid-answer left the old stream running and appending into
  the newly opened chat; every session-changing action now cancels the active
  turn first, matching workspace switch.
- **Copilot Auto cache is keyed by the prompt.** The Auto selection was cached
  on the token alone, so a later, different turn reused the model chosen for
  the first one; the cache now requires the same token *and* the same prompt
  tail (a multi-step tool loop still stays on one model).
- **Responses-only Copilot models appear in the model picker and work.**
  Catalog rows that list only `/responses` (e.g. unmetered `gpt-5.4-nano` on
  Free, `gpt-6-sol`) were dropped from the picker; they are now listed and
  routed to the Responses API instead of `/chat/completions`.
- **Sensitive mode blocks the `web_search` tool.** The tool always dialled out
  even with sensitive mode on; it now refuses with a clear message.
- **Truncated or cancelled turns no longer dispatch partial tool calls.**
  `finish_reason: "length"` and cancellation in chat/completions, plus an
  interrupted Responses stream, drop half-built tool calls rather than
  executing a tool with incomplete arguments.
- **SSH user/host are validated before spawning `ssh`.** A value starting with
  `-` (or containing whitespace, quotes or `@`) would be parsed by OpenSSH as
  an option such as `-oProxyCommand=...`; such endpoints are now rejected.
- **Dispatcher 0.14.28: queue job ids are validated.** `queue get --id
  ../../usage` could read any JSON file outside the queue directory; ids must
  now be bare filenames and invalid ids return the normal `queue_not_found`.


## v0.72.10.38 — 2026-12-24
### Changed
- **`run_shell` no longer times out a normal build or test run.** The default
  timeout is now 120 s (was 30 s, below even a release build), and the tool
  takes an optional `timeout_seconds` (1–600, default 120) so the agent can
  ask for longer on builds or full test suites — local and SSH workspaces
  alike. A timeout now tells the model the elapsed limit and how to retry
  with a larger `timeout_seconds` instead of a bare "timed out". The env
  override used by tests still wins when no per-call value is given.
  GUIDE and the roadmap's M3 self-maintenance prerequisites updated.

## v0.72.10.37 — 2026-12-24
### Fixed
- **`invalid request body` / "No tool output found for function call" on
  Copilot Auto and other strict providers.** When a model issued parallel tool
  calls and one output was larger than the remaining prompt budget, prompt
  trimming dropped that single tool result while keeping its call and sibling
  results, so the request was rejected with HTTP 400. Trimming now treats an
  assistant tool-call turn and all of its results as one unit: an oversized
  newest turn has each body head-truncated with calls and results kept paired,
  older turns are dropped whole, and already-broken history (missing result or
  orphan result) is repaired before sending. Verified against the live
  Copilot Auto model (`mai-code-2-flash`, Responses API): HTTP 200 where it
  previously returned 400.

## v0.72.10.36 — 2026-12-24
### Fixed
- **The agent can see the rest of the machine again.** Models were told only
  that the file tools work "inside the workspace", so with an empty default
  workspace a Copilot (or any) model ran `list_dir .`, saw `(empty)`, and told
  the user the system/Ext 1TB was inaccessible even though `run_shell` is a
  normal shell on this Mac. The prompt now carries the workspace folder path
  and the real boundary: `list_dir`/`read_file`/`write_file` stay inside the
  folder, while `run_shell` starts there as the user and is not confined to
  it (external drives mount under `/Volumes`). Tool descriptions say the same,
  and an SSH workspace names its host root instead of "this Mac".
  GUIDE's safety rules now state the shell boundary accurately.

## v0.72.10.35 — 2026-12-24
### Changed
- **Master memory index is 30% smaller in the prompt, with the same cues.**
  The prompt now renders each pointer as `slug — description` instead of the
  Markdown link and drops the index's title/blockquote preamble, which moves
  into the injected memory rules (`review:` date and Drive mirror). A hook
  title is dropped only when every word in it already appears in the slug or
  description, so names like `"Fat Bob"` survive; malformed lines and hooks
  that add a cue pass through verbatim. The on-disk `MEMORY.md`, the
  `memory_index` tool output, the settings page and the Drive mirror are
  unchanged; budget truncation and its `memory_index scope=master` notice
  still apply to the rendered text.

## v0.72.10.34 — 2026-12-24
### Fixed
- **A workspace allowed master (global) memory now actually sees it.** With
  "Allow this workspace" granted, the agent prompt carries the full master
  index up to the store's soft cap (20,000 bytes) instead of a 3,000-byte
  slice that silently hid 11 of 37 notes, and the truncation notice now says
  to call `memory_index` with `scope=master`. `memory_read`, `memory_search`
  and `memory_index` fall back to master when no scope is given and the
  workspace is allowed (workspace hits stay first, master-only hits are tagged
  `[master]`); explicit `scope=workspace` or `scope=master` still pins one
  store, and master remains gated. Master-wide tools now check the workspace
  passed to them rather than whichever workspace happens to be active, the
  sandbox lets an allowed workspace read master memory files (read-only), and
  the workspace memory header no longer says master is unavailable when it is
  allowed.

## v0.72.10.33 — 2026-12-24
### Fixed
- **Token accounting for session-managed turns is accurate again.** A turn
  split between `authorize` and the post-turn usage log now counts the request
  once and its tokens once, in the family, workspace and class ledgers; the
  rolling token window gets the provider's real prompt tokens instead of the
  pre-request estimate. Copilot turns made with Dispatch off no longer show
  tokens with zero requests, and `log --family copilot` is accepted.
- **No invented token/request allotments in the Dispatcher page.** Families
  without a configured quota (`copilot`, `open-net`) no longer display a
  generic "/ 20 requests" allowance. Configured families show both their
  request allowance and daily input-token allowance with percentages.
### Changed
- **Cleaner Dispatcher page.** Usage is grouped into one card per active model
  family (requests / allotment on the first line, tokens in / allotment and
  output on the second), idle families collapse into a single line, and
  workspace/cost rows spell out `in` / `out` instead of the ambiguous
  `tok X/Y`. Dispatcher 0.14.27.

## v0.72.10.32 — 2026-12-24
### Fixed
- **No more identical rows in model dropdowns.** Dropdown rows now use a
  descriptive name instead of the 20-character capsule label: Gemini 3.5
  Flash and 3.5 Flash Lite no longer both read "3.5 Flash"; OpenRouter and
  Hugging Face rows keep their publisher, version, variant, dates and
  `:free`/`:batch`/`:tee` tags (no more five rows called "DeepSeek
  Deepseek"); local rows keep quant and mode (`Qwen 3 Coder 30B A3B Instruct
  Q4_K_M`, `Qwen 3 14B MLX`). Any remaining collision within a menu is
  qualified by context or raw id, then numbered as a backstop, so two rows
  can never read the same.
- **Descriptive model names in the research role pickers** (Lead / Workers /
  Verifier), with duplicate candidates disambiguated by raw model id. The
  main model capsule and hover tooltips also show the richer name, and
  tooltips now include the context window and exact provider id.
- **One row per model id.** The catalog merge (live `/v1/models`, `lms ls`
  inventory and the dispatcher overlay) dedupes ids before the picker renders.

## v0.72.10.31 — 2026-12-24
### Fixed
- **Copilot Auto drops a rejected selection immediately.** A 401/403 from the
  Auto router now clears the cached selection as well as the token cache, so a
  concurrent turn cannot reuse an expired session token. (Found in the
  LAN-coder code review of 0.72.10.27–30.)
- **Mixed-family rolling windows count only bounded traffic.** In a family that
  holds both exempt and bounded classes (`lmstudio-local` serves on-device
  models and LM Link peers), per-class timestamps now drive the minute/hour
  request and token windows, so on-device traffic neither cancels nor consumes
  an LM Link peer's caps. Dispatcher 0.14.26.

## v0.72.10.30 — 2026-12-23
### Added
- **Copilot Auto and a Responses API client.** Copilot Free/Student (auto-only)
  plans now offer **Auto (Copilot chooses)** in the Copilot section. cowcat.ai
  asks Copilot's server-side Auto router (`POST /auto`) which model should
  answer, keeps the scoped session token briefly so a tool-call loop stays on
  one model, and streams the pick on the endpoint it supports: the new
  `/responses` client (text and reasoning deltas, function calls and outputs,
  usage booked to the `copilot` family) or the existing `/chat/completions`
  path. Expired or rejected selections are re-picked on the next turn. The
  unmetered direct chat models remain available alongside Auto.

## v0.72.10.29 — 2026-12-23
### Fixed
- **Copilot no longer lists models your plan cannot call.** The Copilot
  catalog now requests the richer model metadata (`X-GitHub-Api-Version:
  2026-08-01`) and checks the account's plan. On Copilot Free/Student
  auto-only plans, metered models (`billing.token_prices.batch_size > 0`) and
  models restricted to paid plans are hidden, so the picker shows only the
  unmetered chat models the account can actually use (GPT-4.1, GPT-4o,
  GPT-4o mini, their dated snapshots, and search agents) instead of rows that
  fail with *"The requested model is not supported."* Non-chat capability
  types are filtered too. Copilot requests now send the standard
  integration/editor/API-version headers, and a `model_not_supported`
  refusal explains that the model is outside the account's Copilot plan.

## v0.72.10.28 — 2026-12-23
### Changed
- **Dispatcher 0.14.25 — layered admission bounds.** Bounds no longer draw
  every provider from one global daily pool: `daily_requests`,
  `hourly_requests`, `requests_per_minute` (30), `daily_tokens` and
  `tokens_per_minute` (100000) now apply per provider family, so one family's
  burn cannot lock out the others; `monthly_spend_usd` stays a shared wallet
  cap. New rolling minute windows refuse bursts with `retry_after_s`, and a
  duplicate-request loop guard refuses the same payload after
  `duplicate_limit` (3) attempts within `duplicate_window_s` (120s) as
  `loop_guard` (`duplicate_limit: 0` disables it; local/LAN stay exempt).
  `router.py bounds` reports per-family hour/minute usage against the new caps.

## v0.72.10.27 — 2026-12-23
### Added
- **GitHub Copilot models.** cowcat.ai lists and chats with GitHub Copilot
  models using the token from an existing `gh auth login` (or `GH_TOKEN` /
  `GITHUB_TOKEN`); nothing is stored by the app. Copilot appears under its own
  picker section and bottom-strip chip, and supports streaming, tool calls,
  title scan and model-check review. Only models served by Copilot's
  `/chat/completions` endpoint are listed (GPT-5/6 `/responses`-only models
  are excluded), and Copilot is blocked while Sensitive mode is on, like
  Gemini. Dispatcher `authorize` grants the hosted `copilot` lease family under
  the standard hosted bounds.

### Changed
- **Dispatcher 0.14.24.** `authorize` accepts the hosted `copilot` family for
  dynamically fetched Copilot models under the standard hosted bounds; every
  other unknown model still fails closed with `unknown_model`.

## v0.72.10.26 — 2026-12-23
### Fixed
- **LAN/local models no longer receive a default token cap.** Chat and
  dispatcher routes to LAN or local models no longer apply the desktop
  4096-token default or a router cap; an explicit `--max-output-tokens` or
  per-request limit still wins. Mobile's 700-token hosted-provider default is
  resolved at execution time, so a hosted-to-LAN autoswitch or fallback runs
  uncapped.
- **Stop cancels routed and LAN calls.** `DispatcherClient.run(_:)` is now
  cancellation-aware and terminates the routed `router.py` child instead of
  leaving `openai-call` running; cancellation is no longer recorded as a
  provider error.
- **Deep research survives transient provider failures and cancels cleanly.**
  Transient 503/429/timeout/empty responses retry with bounded backoff while
  auth, policy, and 404 failures fail fast; pause/cancel no longer race runner
  tasks or record cancellation as failed workers; retired Gemini 2.5 aliases
  and exhausted families are filtered from discovery and auto-assignment.
- **The File menu exposes New Chat (⌘N), New Window (⇧⌘N), and New Tab (⌘T)**,
  replacing SwiftUI's default New Window; only the source window starts a new
  chat.
- **Menu and approval flows are harder to trip.** Accessibility labels and
  identifiers were added to dashboard, settings, and research controls, and
  the menu/approval UI automation paths retry around sheet transitions.

### Added
- **Exhaustive UI and QA coverage.** Added the per-element UI suite
  (`scripts/ui_exhaustive_tests.py`), the user-level UI journey
  (`scripts/ui_usage_journey.py`), the key-gated five-loop harness
  (`scripts/qa_lock.sh`), and the routed-subprocess cancellation selftest
  (`--cancel-test`), with expanded AX automation support.

### Changed
- **Dispatcher 0.14.23.** Mobile queue jobs resolve the hosted-only 700-token
  cap at execution time, queue workers receive `--mobile`, empty-reply retries
  preserve explicit/body-file/mobile caps, `stream` error handling matches
  `call`, and `idempotency.json` is checked for corrupt state.
- **Roadmap and milestones** now track full-time operation, self-maintenance,
  and the GUI-only operational boundary.

### Mobile
- Mobile client 2.9.3.

## v0.72.10.25 — 2026-12-22
### Fixed
- **Keyboard Shortcuts opens from the keyboard.** `Cmd+?` is reserved by macOS
  Help search, so the menu item now uses `Option+Cmd+/` (shown in the Shortcuts
  sheet and the command catalog); the UI automation gate covers the chord.
- **Mobile Chat Start reports why it failed.** When the detached chat cannot
  start (for example LM Studio is not listening on `127.0.0.1:1234`), the app
  now shows the child's real error (`cannot reach LM Studio server… Start it
  with: lms server start`) instead of the generic "chat did not take the lock".
  Startup errors are recorded privately in `~/.wsk/mobile-start-error.txt`,
  cleared on launch/stop, and the start wait returns as soon as the child exits.
- **Mobile tests no longer touch the real config.** The test sandbox isolates
  `WSK_CONFIG` alongside `WSK_HOME`, so test model choices stop leaking into
  `~/.wsk/workspaces.json`.

### Mobile
- Mobile client 2.9.3.

## v0.72.10.24 — 2026-12-22
### Fixed
- **Settings validation errors stay inline.** Invalid endpoint URLs and workspace
  forms are rejected in place instead of overwriting the live connection status,
  and the sheet stays open. Save & Reconnect from another tab now switches to
  Models.
- **The 8-round tool cap ends visibly.** A turn stopped by the cap shows an error
  row, and per-round state resets so a final answer on round 8 is not flagged.
- **Context budgeting no longer assumes a window it does not know.** A local model
  with an unknown context window keeps the 20k default; a known window spends the
  window minus the reply reserve. The context meter updates while streaming, says
  when history is trimmed, and clears cached estimates across same-length session
  switches.
- **Duplicate session-index ids merge safely** instead of trapping.
- **Model-check review prompts fit the reviewer's real budget.**
- **Accessibility:** Settings Memory/Skills identifiers propagate correctly, the
  approval card is an accessibility container with labelled buttons, and pickers
  and inline validation anchors have labels.

### Dispatcher
- Dispatcher 0.14.22: non-UTF8 state is quarantined without a traceback and
  unreadable state fails closed; RFC 3339 `Z` timestamps parse on Python 3.9 for
  retention and purge; delivered-handoff retries copy their payload files, fail
  cleanly on a copy error, and reset stale cancel owner/note fields; `interact
  --prompt-file` keeps the mobile instruction.

### Release tooling
- **`make_dist.sh` no longer aborts after building a signed `.pkg`.** It produced
  no zip when the installer certificate is available, and the bare `[ -f zip ] &&`
  check returned 1 under `set -e` before the checksum file and release notes were
  written.
- **`make_dist.sh` re-runs the privacy sweep after Developer ID signing** on the
  staged app and on the signed `.pkg`, so the certificate legal name must be
  allow-listed instead of escaping the pre-sign sweep.

### Tests
- `ax_helper` and UI automation now cover key codes/modifiers, segment presses,
  click/focus, ASCII keys, resize and move, Send state, Settings tab navigation,
  cross-tab invalid URLs, menu shortcuts, the Latest jump, compact layout, and
  activation waits.

## v0.72.10.23 — 2026-12-21
### Fixed
- **A model served through LM Link no longer claims to run on this Mac.** Its
  class and privacy were already `cloud`, but the provider label stayed
  `lmstudio-local`, so dispatch, capabilities and the UI read "This Mac" for a
  model on another machine. The row now carries `provider: lmstudio-cloud`,
  the device label and `served_by`, and every surface prefers those over the
  registry section.
- **`--policy private` explains itself** when the only models are link-served:
  "no model is hosted on this Mac — N model(s) are served by LM Link device(s): …"
  instead of a bare "no eligible models".
- **A cold JIT endpoint gets one retry.** `openai-call` re-walks the llama-swap
  URLs after 2 s before reporting `unreachable`, so the first call after an idle
  unload no longer looks like a network failure.

### Notes
- Usability run on the mini (38 app surfaces, 6×6 routing matrix, live jobs):
  after loading a model, putting `lms` on PATH and authorizing bunger's key for
  `ssh localhost`, 38/38 surfaces pass; the six `private` misses are the
  link-only model above.

## v0.72.10.22 — 2026-12-21
### Fixed
- **The 0.72.10.21 artifacts were not notarized** while the release notes said they
  were. `make_dist.sh` branched the install text on the pkg signature alone; it now
  distinguishes signed-and-notarized, app-notarized-only, and development-signed.
  0.72.10.22 ships a Developer ID-signed, notarized, stapled app.
- Release notes for a development-signed build no longer claim notarization and
  describe the right-click > Open path instead.

## v0.72.10.21 — 2026-12-21
### Added
- **Memory rules live in the context, not in a skill.** `AgentContext` injects
  one short block (recall before acting, one durable fact per note, workspace
  scope by default, master behind the grant, note size and review cadence),
  built from the same constants the tools enforce. The imported `agent-memory`
  skill documented a CLI the app does not ship and a store layout it retired.
- **`dispatcher_interact` takes files and memory by reference.** An item may be
  `{"path": …}` or `{"ref": "memory:<slug>"}`: the app reads it, writes a `0600`
  prompt file in a `0700` directory and hands that to the router, so the bytes
  are paid for in the worker's context instead of the primary's. Reads are
  contained to the workspace and its memory stores (master only when granted),
  and capped at 256 KB.
- **`dispatcher_result` returns a handle by default.** `mode=digest` gives id,
  state, size, sha256, record path and a short head; `dispatcher_slice` pages
  the rest. `mode=inline` keeps the old behaviour.

### Changed
- `memory_read` has `mode=digest|full|path`; the slug is validated before any
  mode answers.
- `queue status --json` reports `home` and `state_dir`, so clients find a job
  record without re-deriving the router's home rules.

### Fixed
- **Master memory was readable by an ungranted workspace** through the new
  path/ref channel. The master root is only an input root when the workspace has
  the grant, and `memory:master:` refuses with the grant prompt.
- **`memory_promote` copied a note from any directory.** The source must resolve
  inside the active workspace.
- **The memory index could corrupt or lie.** Long descriptions injected a
  newline into the Markdown link; replaced notes kept stale descriptions; a type
  change left the pointer under the wrong heading; concurrent writes, deletes and
  archives were unlocked read-modify-write cycles; a missing note file could add
  a duplicate pointer.
- **Batch dispatch was misleading.** Prompts were cut at 6,000 characters with
  no marker and `max_prompt_chars` was ignored; polling ran serially and could
  overrun its deadline; an unresolvable id spun until the deadline; cancellation
  was swallowed.
- **An inbox short-circuit could drop notices.** Bulk mark-read now requires that
  every unread row was examined.
- **The workspace was a process global.** Tool calls now receive it explicitly
  from both dispatch sites, so two windows cannot redirect each other's reads,
  grants, writes or inbox.
- **A ballot for `master-config` approved `config`.** Approval matches a whole
  slug on its own ballot line.
- **The privacy sweep reported CLEAN on artifacts that carried a Developer ID
  name.** It now reads the signature, and the tool descriptions no longer claim
  master for workspace-default tools.
- **`sync_dispatcher_skill.sh` deleted `config.json`** (this machine's keys) on
  every sync; it is now preserved across the reinstall.
- **Hosts without a dispatcher looked like broken SSH links.** Exit 127 with the
  probe marker is classified `no_dispatcher`; `peers status` says
  `not_a_dispatcher`.
- Router: `call` with an `open:` id now points at `openai-call`.

### Tests
- Dispatcher tests no longer inherit `MODEL_ROUTER_*`/`COWCAT_AI_*` from the
  shell (`tests/_support.py`), which is what made a dozen tests depend on
  whether the app had run in that terminal.
- New coverage: path containment, prompt-file permissions and cleanup, batch
  truncation markers, result digest/handle/slice, memory modes, index
  invariants, ballot matching, peer classification, and the open-net verb.
- Privacy scanner refuses a non-`.app`/`.pkg` target with a clear message.

## v0.72.10.20 — 2026-12-21
### Added
- **Every chat in the session list can be deleted, not just the open one.** Each row
  is now its own submenu with Open and Delete…, and Delete goes through the same
  confirmation dialog and the same `SessionFiles.delete` path.

### Changed
- **Chats are named immediately.** The title is set from the first message the moment
  it is sent and saved at once, so the list stops showing placeholders right away; the
  tiny naming scan then runs after the first completed reply to improve it.
- The naming scan survives models that think before answering: a 32-token budget was
  entirely consumed by `reasoning_content`, so the scan got an empty answer and never
  retried. It now asks with a 400-token budget (96 for Gemini), retries on a later turn
  when a scan yields nothing, and stops after three attempts per chat.

### Fixed
- **`probe-endpoint` reported GitHub Models as dead for a valid key.** It built
  `…/v1/models` for every base, but GitHub Models serves its catalogue at
  `…/catalog/models`. Registry endpoints can now declare `models_path` (GitHub does),
  and a `200` with a plain-text body is reported as `no_catalogue` instead of `-1`.
- **A freshly added API key still showed as not connected.** The strip marks a provider
  available only when the dispatcher knows one of its models, so a key alone was not
  enough. Settings → Models → Refresh now probes keyed providers with
  `probe-open-net --update-registry` and reports how many answered.
- **Models a provider gained never appeared until relaunch.** Refresh now re-lists the
  catalog after that scan, and the strip's 20 s poll reloads it whenever the provider
  set changes (throttled to one reload per 15 s, skipped mid-stream), so LAN and
  open-net models appear and disappear with no manual step.
- `--agent-context-test` seeds a temp master root, so a build machine without a master
  store no longer fails the master-before-skills ordering check.

Dispatcher 0.14.21. `--session-delete-test` 6 checks, `--ui-test` 72, dispatcher suite
361 tests (including `test_probe_urls.py`). App 0.72.10.20.

## v0.72.10.19 — 2026-12-21
### Fixed
- **Deleting a chat could do nothing.** The confirmation dialog read
  `sessionPendingDelete` inside its Delete action, but dismissing a dialog clears
  that state through the binding, and when the dismissal runs first the action sees
  nil: the dialog closes and the chat stays. The dialog now hands the session to
  the action with `presenting:`, the same pattern the skill-install dialog already
  used, so the value cannot be cleared underneath it.
- Chat deletion moved into `SessionFiles.delete` (the transcript plus every index
  entry naming it), so the disk contract is testable: `--session-delete-test`
  covers a normal delete, other chats surviving, a repeated delete, an index entry
  whose transcript is already gone, and an unreadable index.

`--session-delete-test`: 6 checks. App 0.72.10.19; dispatcher 0.14.21 unchanged.

## v0.72.10.18 — 2026-12-21
### Fixed
- **The dispatcher could drop a real completion without saying so.** The inbox cap
  was a blind `inbox[-1000:]` slice, so a burst of newer rows evicted older ones
  that were still unread. Trimming now drops a hint only when its job record is
  gone (read rows at once, unread rows after an hour, so an in-flight save is not
  raced), caps read rows, keeps unread rows, and turns any overflow into one
  coalesced `truncated: N` row: "you missed completions" survives as a signal.
- **Queue state grew without bound.** Nothing pruned terminal job records or their
  prompt bodies; one stress day produced 1296 records and 22 MB of payloads that
  stayed until purged by hand, and purging left 1000 dangling hints behind. The
  runner now applies retention at startup: terminal jobs older than 14 days or
  beyond 2000 records are removed with their bodies, and the inbox is trimmed in
  the same pass. Overridable per node with `COWCAT_AI_QUEUE_RETENTION_DAYS` and
  `COWCAT_AI_QUEUE_RETENTION_MAX_JOBS`; housekeeping failures never block a start.

### Fixed (tests)
- `--agent-context-test` required a master store on the build machine to prove that
  master context precedes the skill index; a machine without one (the authoring copy
  lives on the mini) failed the check. It now seeds a temp master root.

Dispatcher 0.14.21. `Dispatcher/tests/test_queue_retention.py`: 11 cases (orphan
hints, in-flight grace, read cap, unread coalescing, idempotence, retention by age
and cap, non-terminal jobs untouched, inbox trimmed with the purge).

## v0.72.10.17 — 2026-12-20
### Fixed
- **Self-tests no longer write into the user's preferences.** Three suites used
  `UserDefaults(suiteName:)` for isolated settings, which creates a real plist in
  `~/Library/Preferences`; `removePersistentDomain` does not reliably remove it, so
  runs left `cowcat_ai.discovery.test`, `cowcat_ai.wake.test` and
  `cowcat.ai-sensitive-test-<uuid>` behind. They now use an in-memory
  `VolatileDefaults`, same API, no file. The stale domains on this Mac were removed
  by hand.

`--ui-test` 72 checks, `--discovery-test` 46 checks, both clean with no preference
files created. App 0.72.10.17.

## v0.72.10.16 — 2026-12-20
### Fixed
- **Master-wide memory tools skipped the per-workspace grant.** `memory_validate`,
  `memory_due`, `memory_compact`, `memory_archive`, `memory_poll`, `memory_promote` and
  `memory_delete` all act on the shared store, and none of them checked whether this
  workspace was allowed to use it. A workspace the user had refused could read
  master's lint, write ballots, and archive, promote or delete master notes. They now
  go through the same gate as `scope=master`, so the call is refused with
  `MASTER_MEMORY_APPROVAL_REQUIRED` and the in-chat prompt can grant it. Found by
  running a real memory job through the app, not by the unit tests.

`--memory-tool-test`: 49 checks (43 before), including one refusal per master-wide
tool. App 0.72.10.16.

## v0.72.10.15 — 2026-12-20
### Added
- **The in-chat master-memory prompt.** When a memory tool asks for the shared store
  and this workspace has no grant, the transcript now shows a card instead of a bare
  refusal: "Allow master memory for this workspace?" with the workspace name, what
  allowing covers, and Not now / Allow this workspace. Allowing writes the same grant
  Settings → Memory writes and retries the refused call once, so the work continues.
  Denying leaves the grant off and says workspace memory still works. One prompt per
  workspace per turn, and "Always allow" is not offered because a grant is not a tool.

### Fixed
- **The cross-domain preference migration never ran.** `DefaultsMigration.run()` set
  its marker before `migrateAllKeys()` checked it, so the copy from the legacy
  `cowcat.ai` domain was dead code on every install. One entry point now copies first
  and records the marker after, under a new key (`CowcatAICrossDomainMergeDone`) so
  existing installs get one real attempt. The current domain is no longer listed as
  its own source, which is what hid the bug.
- **The UI gate failed a healthy app on an empty conversation.** The scroll check
  compared two screenshots and called an unchanged frame a failure; with no
  transcript there is nothing to scroll. The pane hints ("Awaiting input",
  "No activity yet", "Dispatcher is off") are now announced to accessibility with
  identifiers instead of being hidden, so the harness can tell an empty pane from a
  stuck one and reports a skip with a reason.

`--memory-approval-test`: 15 checks (prompt raised and scoped, allow grants only that
workspace and retries, deny keeps the grant off and writes nothing, no second prompt
in a turn, a second workspace gets its own prompt). `--defaults-migration-test`:
5 checks. App 0.72.10.15.

## v0.72.10.14 — 2026-12-20
### Changed
- **Master-memory access is granted per workspace and defaults to off.** The single
  app-wide switch from 0.72.10.13 is replaced by a per-workspace grant
  (Settings → Memory → "Allow this workspace"). Granting one workspace does not
  grant another, and the tab reports how many other workspaces are allowed. Every
  agent and model running inside a granted workspace inherits that grant, so local,
  LAN and cloud still get the same answer for the same workspace.
- A refused `scope=master` tool call now names the workspace at fault and points at
  that one toggle (`MASTER_MEMORY_APPROVAL_REQUIRED`).
- One-time cleanup on launch drops the two superseded key forms: the app-wide
  `CowcatAIMasterMemory` switch and the earlier `CowcatAIMasterMemory.<path>` form,
  which had accumulated scratch paths in the app's preferences. No grant is carried
  over, so every workspace starts off after the upgrade.

`--memory-tool-test`: 42 checks (default off, a grant covers one workspace,
canonical paths, revoke isolation, legacy keys dropped). `--agent-context-test`:
16 checks. App 0.72.10.14.

## v0.72.10.13 — 2026-12-20
### Changed
- **Memory access is one user decision, applied to every agent and model.**
  Master-memory sharing is a single switch (Settings → Memory → "Share master
  memory with agents"). It is no longer scoped per workspace, so a remote
  workspace, a LAN model and a cloud model get exactly the same answer as the
  local one - the user decides once, and no agent class is special-cased.
- Storage stays isolated by design: each workspace keeps its own
  `.cowcat-memory/` store and tools default to it. Isolation is about where notes
  live, not who is allowed to read them.

`--memory-tool-test`: 36 checks, including that the gate is global rather than
per workspace. App 0.72.10.13.

## v0.72.10.12 — 2026-12-20
### Fixed
- **The master-memory sync is one-way and authoritative.** The previous two-way
  `--update` merge resurrected the project notes that had just been moved into
  their workspaces, because a note deleted on one side survived on the other.
  `memory-sync.sh` now pushes master (and every workspace store) from this Mac to
  the mini with `--delete`; pulling a change made on the node is a deliberate
  manual step, never a background merge.
- The store's own `memory-storage.md` documents that rule, and `--memory-report`
  lists workspace stores by their real folder (`.cowcat-memory/`) with note counts.

Master memory on the mini: 35 general notes, index 52 lines, lint clean. Each
workspace keeps its own isolated store (Enterprise 9 notes, Commodore 2).
App 0.72.10.12.

## v0.72.10.11 — 2026-12-20
### Changed
- **Workspaces are isolated from master memory by default.** Each workspace keeps
  its own store in `<workspace>/.cowcat-memory/` with its own index. `memory_*`
  tools default to `scope=workspace`; the shared master store is neither injected
  into the context nor readable until the user allows it - Settings → Memory →
  "Allow this workspace to use master memory" - and a tool call that targets
  `scope=master` without permission is refused with an approval marker the app can
  turn into a prompt (`MASTER_MEMORY_APPROVAL_REQUIRED`).
- The project notes imported during the engramory consolidation moved back into
  their own workspaces (Commodore, Enterprise) as `.cowcat-memory/` stores, so
  master holds general knowledge again. Settings → Memory now shows the workspace
  store, its note count and the approval switch above the master section.

`--memory-tool-test`: 35 checks (workspace default, master refused, approved
write, context gating). App 0.72.10.11.

## v0.72.10.10 — 2026-12-20
### Changed
- **Engramory is retired; the app's store is the only one.** Every note from the
  three workspace stores (Commodore, Enterprise, Node) was imported into master
  memory with a workspace prefix (`enterprise-worker-roster`), its `scope:`
  preserved, provenance recorded in the body, and its archive copied into
  `archive/`. The skill folder and all `.engramory-memory` directories are gone
  (a tarball is kept in the `cowcat.ai Master` Drive folder). The workspace
  memory block is removed from the agent context: memory now travels from one
  store.
- `memory-backup.sh` replaces `engramory-backup.sh` (same tool, honest name).
- The Settings → Memory backup button follows the renamed script.
- Curation from the merge: the completed M19 phase log and a duplicated
  "master memory location" note were retired into `archive/` with reasons.
- `memory_validate` honours the runbook exception (a `reference` with a `review:`
  date may exceed 12 KB) and reports a `[[link]]` with no note as information,
  since the discipline allows it. The description cap is 320 bytes, which is what
  the store's own notes use (longest 256).

### Added
- `--memory-report`: JSON proof that the app's memory layer serves the real store
  (counts, index health, live searches, a read, lint, and confirmation that the
  engramory tier is gone).

46 notes, 63-line index. App 0.72.10.10.

## v0.72.10.09 — 2026-12-20
### Added
- **Settings → Memory.** The master-memory store now has its own tab: folder and
  reveal button, index size against both cap levels, note and due-review counts,
  and the operations that keep it honest - Validate, Compaction report, Back up
  now, Sync with mini. Below that, a filterable note list (type, name,
  description) where a row opens the note. It reads the same `MasterMemory` API
  the agent tools use, so the tab shows what the agents get.
- `--memory-settings-render <path>` renders the tab offscreen for review on a
  headless node (ImageRenderer cannot lay out AppKit controls or ScrollView
  content; it uses an NSHostingView).

### Changed
- **Settings condensed from eight tabs to seven** without losing anything:
  *API Keys* folded into **Models** (provider credentials for those models), and
  *Workspaces* folded into **General** (the same "where does this app work"
  question as the folder row). Tabs are now General, Models, Dispatcher, Tools,
  Skills, Memory, Version.

### Fixed
- The memory store resolves the app home first and falls back to
  `~/Documents/Master-Memory`, so a machine that authors the store outside the
  app home no longer shows "not installed".
- The note list's type column no longer wraps ("reference" clipped to "referenc/e").

## v0.72.10.08 — 2026-12-20
### Added
- **`memory_promote`**: copy a workspace note into master memory, gated by a
  written ballot exactly like deletion. The source note is never moved, and the
  tool refuses without a poll that names it, so promotion keeps its paper trail.

### Changed
- **Master memory policy is now internally consistent.** Operational references
  (machine runbooks, SSH/network registries, dispatcher behaviour notes) are an
  explicit, dated exception in `master-memory-governance.md`: allowed when they
  concern shared hardware, stay general across workspaces, and carry a `review:`
  date that `memory_due` enforces. The 12 KB note ceiling documents the runbook
  exception (one machine is one topic, not a timeline).
- The index uses the four type headings; the ad-hoc `## machines` section is
  merged into `## reference`, and 13 volatile notes now carry review dates.

`--memory-tool-test`: 28 checks.

## v0.72.10.07 — 2026-12-20
### Added
- **The memory discipline is now the app's, written fresh in Swift** (no skill
  code reused). Alongside index/search/read/write:
  - `memory_validate` lints frontmatter, duplicate descriptions, missing and
    dangling index pointers, note-size limits, the index caps and `[[links]]`
    that point at nothing.
  - `memory_due` lists notes whose `review:` date has passed, and the context
    block now names them so a stale fact is re-checked instead of trusted.
  - `memory_compact` reports what compaction would do (index prose, duplicates,
    orphans, oversized notes, notes untouched 90+ days) without changing anything.
  - `memory_archive` retires a note: moves it to `archive/`, removes the pointer,
    repoints inbound `[[links]]`, and records the reason in `archive/ARCHIVE.md`.
  - `memory_poll` writes the ballot for a gated change; `memory_delete` refuses
    without a ballot that names the note, so deletion keeps its paper trail.

### Fixed
- **Index lines use the store's own format**: `- [hook](note.md) — description`
  (they were `- [description (slug)](note.md)`).
- **Soft caps warn instead of being ignored** (150 lines / 20 KB), while the hard
  caps still refuse with a compaction hint.
- **`replace=true` repairs a note that has no index pointer** instead of leaving
  it orphaned.
- **Descriptions are bounded** (160 bytes) so prose cannot leak into the index.

`--memory-tool-test` now covers 26 cases and runs in CI.

## v0.72.10.06 — 2026-12-20
### Added
- **Master memory is part of the app, reachable by primary agents.** The store in
  `~/Documents/cowcat.ai/Master-Memory` (the app home) is now injected as a
  bounded context block (index only, ~3 KB) and exposed through four tools:
  `memory_index`, `memory_search`, `memory_read`, `memory_write`. Agents read and
  record directly; the tools add frontmatter and the index pointer for them.
- The store's own rules are enforced by the interface: one fact per note,
  kebab-case names, the four types, one-line descriptions, the 12 KB note limit,
  and the index caps (200 lines / 25 KB) with a refusal that asks for compaction
  instead of silently growing. Overwriting needs `replace=true`; the index file
  itself cannot be overwritten; promotion from a workspace store and deletion stay
  poll-gated and are refused by the tool.
- `--memory-tool-test` covers all of it (14 checks) and runs in CI.

## v0.72.10.05 — 2026-12-20
### Changed
- **The skill library's home is permanent:**
  `~/Library/Application Support/cowcat.ai/skills`. The `.lmstudio` (and legacy
  Documents/workspace) folders are only a first-run seed; their contents were
  copied once and the import marker makes sure they are never read again.
- Removed the last outside lookups: the dispatcher-script fallback no longer
  probes `~/.lmstudio/skills/model-router`, `./skills` or `.agents/skills`, and
  the mobile client looks for `wsk.py` in the storage skill library instead of
  `~/.lmstudio/skills/mobile`.
- `--skills-test` now asserts the opposite of the old behaviour (a skill left in
  a workspace is *not* discovered); `GUIDE.md` and `docs/DEVELOPING.md` document
  the permanent location and the one-time import.

## v0.72.10.04 — 2026-12-20
### Changed
- **Skills live in one place: the app's storage directory.** The loader used to
  read four roots (`~/Documents/cowcat.ai/Skills`, `~/.lmstudio/skills`,
  `~/.lmstudio/apps/lmstudio/.internal/skills`, and `<workspace>/skills`). It now
  reads only `~/Library/Application Support/cowcat.ai/skills`; installs go there
  too, and the tool sandbox may open nothing else.
- **One-time import instead of permanent scanning.** On first launch the app
  copies skills from those legacy locations (the `.lmstudio` folders, the old
  Documents library, and the workspace's `skills/`) using the existing
  newer-or-absent rule, then writes `.skill-import.json` in the storage
  directory. Once that marker exists nothing outside the storage directory is
  read again - a skill added to `.lmstudio` later is deliberately ignored.
- `--skills-storage-test` proves it: one root, import once, marker written,
  late outside skill not imported, sandbox roots storage-only.

## v0.72.10.03 — 2026-12-20
### Security
Sweep of the dispatcher changes in this release line.
- **`auto-review` no longer deletes an arbitrary file.** The reviewer releases its
  launch slot by unlinking the path it was handed in
  `COWCAT_AI_AUTO_REVIEW_SLOT`; any caller could point that at a file of their
  choosing and have it removed. The path is now validated to be a `slot-*` file
  inside the slot directory before it is unlinked (proven fixed: the same command
  that deleted `/tmp/dcx_victim.txt` before now leaves it alone).
- Auto-review slot files live in a 0700 directory.
- A slot file's pid is only probed when it is a plain positive pid; `0`/`-1`
  addressed a process group rather than a process.
- The dispatcher shim writes request bodies to `mktemp` paths on the node instead
  of a predictable `/tmp/dcx-body-<ms>.json`, which a pre-created symlink could
  have redirected. Dispatcher 0.14.20; shim 1.4.3.

## v0.72.10.02 — 2026-12-20
### Fixed
- **A model served by a linked device is no longer reported as this Mac's own.**
  When the registry also carried a same-name local entry, dedupe kept the local
  one, so an LM Link model appeared as `local`/`privacy: local` and could be
  chosen for on-device or sensitive work it cannot satisfy. The overlay knows
  which device serves an api_model: such an entry is now attributed to the device
  (class `lmstudio-cloud`, `privacy: cloud`) while it is connected, and dropped
  when it is not. Dispatcher 0.14.19.

## v0.72.10.01 — 2026-12-20
### Fixed
- **LM Link models are cloud models, and dead devices are no longer listed.**
  They were classified `lan` with `privacy: remote` even though a linked peer is
  reached through LM Studio's relay and can traverse the internet. They are now
  `lmstudio-cloud` with `privacy: cloud`, so sensitive/on-device routing refuses
  them (correctly) and they never appear as local-network capacity.
- **Disconnected link devices leave the inventory.** The shipped registry carries
  `local:<device>:<model>` entries; with every peer offline they were still
  advertised, and choosing one produced a bare 400 "invalid model identifier"
  that reads like a broken model. The device id is now taken from the entry id
  (`entry["device"]` is only a display name), and a model whose peer is not
  connected is dropped from the read. The link snapshot's fixture seam opts out
  so tests can declare their own inventory. Dispatcher 0.14.18.

## v0.72.10 — 2026-12-20
Patch release: the findings of a full application review, and LAN inference servers
retuned so the dispatcher can actually use their capacity.

### Fixed (dispatcher 0.14.15 – 0.14.17)
- **Auto-review fan-out is bounded.** One detached reviewer per succeeded queue job
  had no cap, so a burst of finishes spawned a reviewer each and every one made a
  silent model call. Reviewers now take one of `COWCAT_AI_AUTO_REVIEW_MAX`
  (default 2) exclusive slots; stale slots are reclaimed and each reviewer frees
  its own slot on exit.
- **`queue retry` resets `capacity_retries`** in both the cloned-handoff and the
  in-place path, so a retried job gets its full capacity budget back.
- **Peer SSH aliases cannot become options:** a leading `-`, whitespace or an
  empty alias is refused and `--` guards the positional argument.
- **Cache keys are validated** (`[A-Za-z0-9_-]{8,96}`) instead of being
  concatenated into a path.
- **Workers no longer inherit `PYTHONPATH`/`PYTHONHOME`**, which could shadow
  stdlib modules inside a node's worker process.
- **LAN inventory sync no longer holds its lock across the network:** the
  catalogue scan runs before `_LLAMASWAP_SYNC_LOCK`, so other threads do not wait
  on HTTP.

### Added
- **Per-model LAN slots.** `llamaswap.model_concurrency` in the node config sets a
  model's `max_concurrency` in the inventory overlay (clamped 1-16), so a
  llama-swap model started with `--parallel N` can serve N queued jobs at once.
  The overlay previously hardcoded one slot, leaving the extra slots unreachable.

### Changed (LAN inference hosts, not in this repo)
- jaspurr: model idle-unload 20 s -> 600 s (it was reloading between back-to-back
  calls), qwen4-35b now runs two slots of 49k context each. Verified: four
  concurrent jobs to one model complete in 2.7 s.
- fatbob: context 16384 -> 32768 with KV cache in RAM (6 GB VRAM had ~1.4 GB
  free). A 20,019-token prompt now succeeds; throughput 20.9 vs 25.5 tok/s.

332 dispatcher tests pass.

## v0.72.9.47 — 2026-12-20
### Fixed
- **LAN inventory sync no longer holds its lock across the network.** The scan
  calls each server's `/v1/models` with up to a 5 s timeout while holding
  `_LLAMASWAP_SYNC_LOCK`, so any other thread that needed the overlay waited on
  HTTP. The catalogue is now fetched outside the lock and only the read-merge-write
  is serialized. Dispatcher 0.14.17.

## v0.72.9.46 — 2026-12-20
### Added
- **Per-model LAN slot support.** `llamaswap.model_concurrency` in the node config
  now sets a model's `max_concurrency` in the inventory overlay (clamped to 16),
  so a llama-swap model started with `--parallel N` can actually serve N queued
  jobs at once instead of one. Default stays 1 for every model without an entry.
  Dispatcher 0.14.16.

## v0.72.9.45 — 2026-12-20
### Fixed
Five findings from the full application review, all verified against the code:
- **Auto-review fan-out is capped.** One detached reviewer per succeeded job had
  no bound, so a burst of finishes spawned a reviewer each, every one making a
  silent model call (quota burn exactly when the queue is busiest). Reviewers
  now take one of `COWCAT_AI_AUTO_REVIEW_MAX` (default 2) exclusive slots; stale
  slots from crashed reviewers are reclaimed and the reviewer releases its slot
  on exit. Dispatcher 0.14.15.
- **`queue retry` resets `capacity_retries`**, in place and in the cloned-handoff
  path, so a retried job gets its full capacity-wait budget back.
- **Peer SSH aliases cannot become options**: a leading `-`, whitespace or an
  empty alias is refused and `--` guards the positional.
- **Cache keys are validated** (`[A-Za-z0-9_-]{8,96}`), so `cache_path` can no
  longer be talked into traversing out of the cache directory.
- **Workers no longer inherit `PYTHONPATH`/`PYTHONHOME`**, which let a caller
  shadow stdlib modules inside the node's worker process.

## v0.72.9.44 — 2026-12-20
### Fixed
- **A job belongs to the workspace that submitted it.** The queue is shared by
  every agent in the mesh, and `queue cancel`, `queue retry` and `queue purge`
  acted on any job id, so one primary agent could stop another agent's work (a
  stress run lost 20 queued jobs this way). Those commands now refuse a job from
  another workspace with exit 3 `queue_not_owner`, record the refusal on the job,
  and name the caller. The node operator keeps an override (`--force` or
  `COWCAT_AI_OPERATOR=1`); the app's dashboard cancel passes it, the
  model-callable `dispatcher_cancel` tool never does. Dispatcher 0.14.14.

## v0.72.9.43 — 2026-12-20
### Changed
- A queue worker timeout is recorded with the same JSON envelope as provider
  failures (`worker_timeout`), so tooling can classify it instead of parsing
  bare text. Behavior is unchanged: the attempt is retried or autoswitched.
  Dispatcher 0.14.13.

## v0.72.9.42 — 2026-12-20
### Fixed
- **An empty answer is never a success, on either provider path.** A full
  inventory sweep (76 models) found five Gemini jobs marked `succeeded` with an
  empty reply: thinking models had stopped at `MAX_TOKENS` after producing no
  text, and the Gemini path settled them as success while the OpenAI path
  already failed them. Empty replies now fail retryably as `truncated` or
  `empty_reply`, so the queue retries or autoswitches instead of handing back
  nothing. Dispatcher 0.14.12.

## v0.72.9.41 — 2026-12-20
### Added
- **`--attach-runner`** on `queue submit`, `queue retry` and `interact` (env
  `COWCAT_AI_RUNNER_ATTACHED=1`). On macOS, Local Network permission follows the
  responsible process, so a detached queue runner can reach the internet but
  never a LAN server. An attached runner keeps LAN access for as long as its
  session lives. `queue submit` now also reports `runner_attached` and warns,
  before the job runs, that detached llama-swap work will fail over to a WAN
  model.
### Fixed
- **Corrected context claim from 0.72.9.40.** llama-swap does enforce its
  advertised context (`exceed_context_size_error`); the oversized prompts that
  appeared to succeed on a 16k model had actually been autoswitched to a 98k
  model. The 0.14.10 `context_exceeded` kind and the warning stay, but the
  wording that said the provider silently accepts oversized prompts was wrong.
  Dispatcher 0.14.11.

## v0.72.9.40 — 2026-12-20
### Fixed
- **LAN models no longer vanish when a server blips.** One failed `/v1/models`
  fetch rewrote the llama-swap inventory without that server, so `dispatch`
  saw no LAN candidates and queued jobs died with `unknown_model` while both
  servers were answering again seconds later (observed in a stress test: three
  jobs lost). A server that cannot be catalogued now keeps its last known
  entries, the overlay is never emptied by a total outage, and the sync reports
  which servers are stale. Dropping the cache now requires an explicit forced
  sync of a config that parses and genuinely lists no servers, so a half-written
  or unreadable config cannot erase every LAN model either.
  Dispatcher 0.14.10.
- **An offline server is no longer treated as a busy one.** `unreachable` used
  to count as capacity, so a job could sit through 60 backoffs (~20 minutes)
  before it was allowed to try another model. It now gets two short
  reachability retries and then fails the attempt so autoswitch moves the work
  to a model that answers.
- **Context overflows are typed.** A provider rejection for an oversized prompt
  now surfaces as `context_exceeded` instead of a generic `http_400`, so
  autoswitch can move the work to a wider model, and a result whose prompt
  tokens exceed the model's context carries a warning.

## v0.72.9.39 — 2026-12-20
### Fixed
- **Direct questions get direct answers.** The injected dispatcher protocol
  used to say "tell the user which model got the job", which made some models
  narrate routing decisions and even print a fake dispatcher JSON call instead
  of answering. The prompt now scopes that to real handoffs, forbids routing or
  model talk for work that was not delegated, and forbids printing dispatcher
  JSON as text. Verified against Qwen3-Coder: a direct question now returns
  only the answer. Blocking-bug fix under the freeze; dispatcher 0.14.9.
## v0.72.9.38 — 2026-12-20
### Fixed
- **One prompt, one answer.** Some LAN models restarted their whole answer
  after every tool round, which surfaced as several replies to a single prompt.
  Continuation rounds now carry a short instruction to continue the answer in
  progress, and a round that reproduces an earlier answer verbatim is dropped
  instead of appended. Blocking-bug fix under the feature freeze.
## v0.72.9.37 — 2026-12-20
### Changed
- **Feature freeze.** cowcat.ai is frozen at this release. Only blocking bugs
  (crash or hang in a core flow, data loss, security or privacy escape, wrong
  spend or quota, unusable app or queue) may be fixed from here. No new
  features, settings, UI, dispatcher capabilities, or speculative refactors.
- Release packaging for 0.72.9.37 folds in the fixes since the published
  0.72.9.10: the token-lean agent path and silent dispatcher reviews, local
  OpenAI routing with an always-on dispatcher lease, dispatcher autoswitch and
  capacity-aware queues with `queue batch`, pane-bar job timers, the end-user
  dispatcher guide, the reviewed dispatcher hardening (monthly ledger,
  reservation order, gate scope, no-redirect keys, canonical blacklist, size
  classes, manifest token quota, peer snapshot validation), bounded workspace
  ids, and the signal-retry fix for queue workers.
## v0.72.9.36 — 2026-12-20
### Fixed
- Workspace state directories reject an empty or overlong sanitized id: the
  value is bounded to 64 characters and falls back to `default` when nothing
  survives sanitization, so a session can never collapse to the workspaces
  root or exceed path limits. Found by the strict second review pass.
## v0.72.9.35 — 2026-12-20
### Fixed
- **LAN peer snapshots are validated after truncation.** A reduced snapshot is
  round-tripped through JSON with NaN/infinity rejected before it is stored, so
  a peer can never leave an undecodable record in the local cache.
- **Security note:** `docs/SENSITIVE.md` now states that Sensitive mode governs
  model traffic, not the mobile bridge's `run_command` shell tool, which runs
  authenticated commands in its workspace root by design.
## v0.72.9.34 — 2026-12-20
### Fixed
- A queue worker killed by a signal (runner restart, supervisor kill) is now
  retried instead of being recorded as a failed job. Previously a restart during
  a long slice lost that slice with a bare "job failed". Dispatcher 0.14.7.
## v0.72.9.33 — 2026-12-20
### Added
- **Configurable server slots.** A llama-swap server that runs more than one
  llama.cpp slot can declare `llamaswap.servers[].max_concurrency` in
  `config.json`; the queue then schedules that many jobs against it instead of
  one. Absent the key, one slot is still assumed. Dispatcher core 0.14.6.
## v0.72.9.32 — 2026-12-20
### Added
- **Capacity-aware dispatcher queue.** The runner claims a job only when its
  model has a free slot: `max_concurrency` from the registry, four by default
  for LM Studio and one otherwise, with one shared slot per llama-swap server.
  Large payload batches now spread across models instead of stampeding a
  single-slot server.
- **`queue batch`.** One call enqueues a directory of payloads against one or
  more models, so fan-out belongs to the dispatcher rather than the caller.
- Busy, loading or unreachable servers requeue a job after a short jittered
  delay without consuming an attempt (60 waits, then normal retry).
  Dispatcher core 0.14.5.
## v0.72.9.31 — 2026-12-20
### Added
- **“What is the Dispatcher?”** An end-user guide at
  `docs/WHAT-IS-THE-DISPATCHER.md`, linked from the dispatcher-off pane and the
  README. It explains what the dispatcher is, how a request flows, how a model
  is chosen, the three privacy domains and Sensitive mode, the queue and
  autoswitch, costs and limits, and the places in the app where all of it is
  visible. Three diagrams (request flow, selection, job lifecycle) and three
  screenshots are included.
- The page was written by a cloud model from a verified fact sheet and checked
  by a separate cloud model in four review rounds until it passed; the fact
  sheet was extended only where a flagged claim was confirmed in the source.
  The review trail is recorded in `.plans/what-is-dispatcher-review-2026-12-20.md`.
- The dispatcher-off hint now carries a small amber link, “What is the
  Dispatcher?”, to the GitHub copy of the page.
## v0.72.9.30 — 2026-12-20
### Fixed
- **Review fixes across the dispatcher core** (dispatcher 0.14.4): the monthly
  spend cap no longer collapses to seven days (the ledger is not pruned on
  read); quota/bounds refusals happen before a reservation exists, so a refused
  call cannot leak a pending reservation; embeddings enforce the paid toggle;
  llama-swap can no longer follow a redirect with its bearer key; a blacklist
  entry now matches the registry's `models/` form; llama-swap size classes use
  size boundaries (13B is no longer "lite"); the capability manifest reports
  token exhaustion; `_registry_model` resolves `api_model`; `interact` fails
  closed when a privacy domain cannot be verified; peer snapshots no longer
  ship LM Link device names; `lms link status` gets a 4 s startup budget;
  retried jobs own their payload files; naive/unreadable holds are never
  claimed early; malformed prices no longer crash dispatch; `authorize` checks
  and books under one lock; and the auto-review never grades the same model
  under a different device prefix.
- **Timer bar layout.** The deep-research lamp and dispatcher timers moved from
  a centered overlay into the row's layout, between two flexible spacers, so
  they can no longer overlap the dropdowns or each other. Chips are fixed-size
  and the compact bar shows one timer plus a "+N" chip.

## v0.72.9.29 — 2026-12-20
### Added
- **Autoswitch.** When a queued job's model returns a retryable error, the
  runner re-dispatches the same payload to the next most suitable model and
  continues immediately instead of waiting out a backoff on the model that
  just failed. It consults the job's ranked chain first, then a fresh
  `dispatch` using the job's recorded task, complexity, policy, needs and risk
  with `--exclude` of every model already tried, so a circuit-open, quota-hit
  or now-unloaded model is skipped for a model that can actually run. The job
  id and payload are unchanged; the switch is recorded as an `autoswitch`
  event with `tried_models` and `autoswitches`. The job's privacy domain is
  stamped at submission and re-checked on every switch, so private work never
  moves to WAN. Off per job with `queue submit --no-autoswitch`, or globally
  with `COWCAT_AI_AUTOSWITCH=0` (dispatcher core 0.14.3).
## v0.72.9.28 — 2026-12-20
### Added
- **Dispatcher timers in the pane bar.** The second bar now shows a small timer
  chip per dispatcher job that is running or waiting, centered beside the
  deep-research lamp. Running jobs are amber with a bolt icon; waiting jobs are
  muted with a clock. Timers tick every second (`m:ss`, `h:mm:ss` past an
  hour) and the queue is polled every 5 s while work is in flight, 20 s when
  idle, and not at all when no pane is open. Hovering a chip explains the job
  id, its state, the model and provider serving it, the workspace it belongs
  to, elapsed time and the attempt number; the group tooltip lists every active
  job and warns when no runner process is alive.

## v0.72.9.27 — 2026-12-20
### Changed
- **The dispatcher no longer pins primary agents to LM Studio's OpenAI
  adapter.** `dispatch` reports a provider-neutral transport (`gemini-call` or
  `openai-compatible`) plus the exact `transport.subcommand`/`transport.endpoint`
  the router would use, and every model it selects is `router_callable`. The
  blanket warning "primary executes through the LM Studio OpenAI adapter, not
  router.py call" is gone: `openai-call` already speaks the OpenAI chat API to
  LM Studio, llama-swap and open-network endpoints, so naming one vendor's
  adapter was wrong for LAN and hosted models. The capability manifest's
  gateway block lists execution commands instead of vendor-labelled paths
  (dispatcher core 0.14.2).
- **Local models prefer local OpenAI routing.** A `local:` model installed on
  This Mac now streams straight from the workspace's OpenAI-compatible
  endpoint (`streamChat`, same server, per-turn streaming) instead of spawning
  a `router.py openai-call` subprocess. The dispatcher route stays for LM Link
  models (it owns the device mapping) and for llama-swap/open-network models,
  and it is kept as the fallback whenever the workspace client is not a
  loopback endpoint.
- **Local turns are dispatcher-authorized even with routing off.** The lease
  gate (`router.py authorize`) now runs for every LM Studio chat against This
  Mac whether or not "Dispatcher controls routing" is on, so choosing the local
  OpenAI transport cannot become an authorization bypass. With routing on,
  behaviour is unchanged and refusal is final; with it off, only models the
  dispatcher can resolve are gated and an unknown local model is allowed, so
  arbitrary OpenAI-compatible servers keep working. LM Studio Cloud (`cloud:`
  ids) and non-loopback workspaces keep the toggle-only gate.

## v0.72.9.26 — 2026-12-20
### Changed
- **Token-lean agent path.** The chat request budget now covers the whole
  request: system prefixes (memory, skills, dispatcher protocol, notices) and
  the serialized tool specs are charged first, then history is trimmed into
  what is left. Small local windows keep room for the reply (`window - 20%`,
  capped at 8k), a trimmed conversation keeps a 300-character anchor of the
  original request so the task intent survives, and on a tiny window whose
  fixed prefix + tool-spec overhead would overflow, the workspace context block
  is dropped before the history is trimmed.
- Dispatcher tool results are compact: single submits drop profile/fallback
  blobs, progress polls show only the last 8 state lines, results omit usage
  and timestamps, and the protocol hints are shorter. The inbox poll is skipped
  once no jobs are in flight (the first round of a session still checks).
- Skill-index descriptions cap at 120 characters, and the dispatcher's silent
  job review reads at most 4k prompt + 4k answer characters (dispatcher 0.14.1).

## v0.72.9.25 — 2026-12-20
### Changed
- **Short names everywhere.** Chat titles are always stored at 20 characters
  or fewer (pane bar, chat dropdown, delete prompt), and after five user turns
  one tiny background scan asks the model for a 2-4 word title. The scan is
  silent, runs once per chat, and leaves the capped first-message title in place
  if it fails. Model names in the model menu and capsule are cleaned the same
  way: no paths, dashes or quantization noise, and capped at 20 characters
  (`Qwen4-35B-A3B-UD-Q4_K_M` shows as `Qwen 4 35b`).

## v0.72.9.24 — 2026-12-20
### Added
- **Silent job reviews.** The dispatcher (core 0.14.0) now automatically
  reviews every completed queue job's answer with a separate free model and
  records the 1-5 rating as routing feedback. The review runs in the background
  and is silent: no queue entry, no notification, nothing shown in the app.

## v0.72.9.23 — 2026-12-20
### Changed
- **Skills tab.** The Skills manager is now its own tab in Settings (between
  Tools and Version) instead of a separate sheet. The Tools tab no longer has a
  Skills button; the Skills menu item (⇧⌘K) opens Settings on the Skills tab.

## v0.72.9.22 — 2026-12-19
### Added
- **Dispatcher planning step.** A new `dispatcher_plan` tool lets the primary
  declare the job types it needs (`code`, `research`, `vision`, `tools`, ...);
  the dispatcher answers with the models available now for each type, its
  recommended pick, and up to three alternatives.
- **Idle completion watcher.** When a dispatcher job finishes while the pane is
  idle, the app claims the handoff, appends a `DISPATCHER` completion notice to
  the conversation, and - for the default `push` delivery - starts a new turn so
  the primary is notified and can accept the result.

### Changed
- **Dispatcher jobs no longer hold the conversation.** Tool guidance now tells
  the primary to report job ids and end its turn; `dispatcher_result` waits are
  capped at 30 seconds; reading a terminal result acknowledges the handoff.
  Delivery defaults to `push`, and the app now sets
  `COWCAT_AI_DELIVERY_INJECT` / `COWCAT_AI_PUSH_WATCH` so `inject` and `push` are
  actually available.

## v0.72.9.21 — 2026-12-19
### Changed
- **Models page copy cleaned up.** The server pill says "Serving" instead of
  "Running"; a loaded model that is actively generating says "running"; idle
  and `queued 0` noise is hidden from model rows; the LM Link explanation no
  longer mentions "running records".

## v0.72.9.20 — 2026-12-19
### Fixed
- **Model list context shown once.** The Models window row stats no longer
  print `ctx` twice; a running model shows its loaded context length, and an
  unloaded model shows its maximum context length.

## v0.72.9.19 — 2026-12-19
### Fixed
- **LAN models are not capped.** LAN-only models are now an own-hardware tier
  like local models: no shared request, token or spend cap applies, and their
  usage never counts against the caps for hosted providers. llama-swap models
  on a LAN-only server are now classified as `lan` on the call path (previously
  `openai-call` recorded them under the bounded `llamaswap` class), and
  `router.py bounds` prints both local and LAN tiers as EXEMPT.

## v0.72.9.18 — 2026-12-19
### Changed
- **Reply notes right-justified.** The small completion-time and total
  work-time note under each assistant reply now sits flush against the far
  right edge of the conversation pane; labels and message bodies stay left-
  aligned.

## v0.72.9.17 — 2026-12-19
### Fixed
- **Thinking now appears for routed Local/LAN/open models.** Dispatcher-routed
  models (`llamaswap:`, `local:`, `open:`) go through the non-streaming
  `openai-call` adapter, which dropped the provider's reasoning text. The
  dispatcher now returns `message.reasoning_content` (or `reasoning`) as
  `"reasoning"` in its JSON result, and the app feeds it to the Thinking &
  tools pane just like the direct LM Studio streaming path.

## v0.72.9.16 — 2026-12-19
### Changed
- **Plain user text.** Removed the amber background fill behind the user's
  message text in the conversation transcript. Messages remain distinguished
  by the amber `YOU` label and complementary-colour `COWCAT` label.

## v0.72.9.15 — 2026-12-19
### Added
- **Deep-research activity lamp.** A small lamp centered in the second UI row
  lights amber with a soft glow while a Data Mining (deep research) project is
  running and stays dark and recessed when idle. It reflects every active
  research store app-wide (planning, running, managed runs and follow-ups)
  and keeps updating when the Data Mining sheet is closed.
- `--render-ui` now also renders `research-lamp.png` (idle vs active) for
  visual review.

## v0.72.9.14 — 2026-12-19
### Fixed
- **Transcript alignment.** Role labels, body text and reply notes now all use
  explicit paragraph styles with the same left edge and fixed line boxes;
  assistant bodies are no longer indented 12 pt relative to the user's, and
  streaming plain-text lines share the final Markdown metrics so text does not
  shift when a reply completes.

### Changed
- **Complementary role names.** YOU keeps the warm amber accent; COWCAT uses
  its complementary cool blue (coral/pink in the alternative themes), so the
  two names read as distinct at a glance.
- **Reply timestamp and total work time.** Each completed reply carries a
  small note under it with its completion time and the total work time for
  the turn (including tool rounds and approval waits), e.g.
  `10:11 PM · total 4.2s`. Both values persist with the session; older
  sessions without timing data keep rendering cleanly.
- `--render-ui` now renders a `transcript.png` fixture so transcript alignment
  and role colours can be reviewed visually.

## v0.72.9.13 — 2026-12-19
### Fixed
- **LAN chat on strict llama.cpp templates.** OpenAI-compatible requests now
  fold every injected system prefix into one leading system message, so
  models such as qwen3.5-9b no longer fail with
  `Jinja Exception: System message must be at the beginning`.
- **Chat errors are visible and persisted.** A failed turn now renders an
  inline red `ERROR` notice with the provider detail, the Thinking & tools
  banner shows the same detail, and the notice is saved with the session but
  excluded from later model requests. Regenerate clears it.
- **Sensitive mode provider chips.** With Sensitive on, every WAN provider
  chip (Gemini, HF, OpenRouter, NVIDIA, Groq, ...) is marked blocked with
  warning styling instead of `Available`.
- **Active provider in remote workspaces.** The active chip is derived from
  the workspace kind and endpoint host (private address = LAN), so a LAN
  workspace no longer marks Local active and LAN inactive.
- **Stale tool name in the streaming banner.** The banner only reads tools
  from the current turn.
- **Idle banner no longer says Offline with a cloud model selected.** A
  selected Gemini or open-network model classifies as Ready while LM Studio
  is offline.

### Changed
- API key rows: unconfigured providers show `no key configured` and
  `Not configured` instead of duplicate `not set`.
- Open-network model labels read `Hugging Face · model` instead of
  `[open · huggingface] model`.
- Removed em dashes from menus, tooltips, sheet titles and help text.
- Network discovery empty state now says no unconfigured servers were found
  and points at Workspaces for configured endpoints.
- Data Mining worker rows show each failed worker's error inline; upstream
  rate limits (503 / high demand) are labelled retryable.

## v0.72.9.12 — 2026-12-19
### Added
- **Settings tabs.** Settings is split by section into General, Models, API
  Keys, Dispatcher, Workspaces, Tools, and Version tabs instead of one long
  General scroll.
- **API key listing.** The API Keys tab lists every provider the dispatcher can
  call (Gemini, open-network providers, llama-swap servers, LM Studio) with its
  key source. Values are masked by default and only come from the dispatcher
  when **Show key values** is switched on; `router.py key list --json` omits
  values unless `--reveal` is passed.

## v0.72.9.11 — 2026-12-19 — "Provider Gates" (alpha)
### Changed
- **Model chooser uses provider gates.** The model menu now lists one submenu
  per provider (Local, LAN, Gemini, HF, OpenRouter, NVIDIA, Groq, ...) instead
  of one long flat dropdown; LAN with multiple machines nests one gate per
  machine, and the active model is checkmarked.

### Fixed
- **Local/LAN models appear in the chooser.** The chooser now merges the
  dispatcher's Local and LAN catalog (`lmstudio-local` and `llamaswap`) with the
  active endpoint's models, so models served by LAN llama-swap servers can be
  selected from any workspace and route through the dispatcher's `openai-call`.
  Stale LM Studio registry entries are hidden when this Mac has no LM Studio
  server or inventory, and direct endpoint models are not duplicated.
- **Dispatcher-routed models respect tool and Sensitive rules.** Routed
  `local:`/`llamaswap:` ids use the same tool policy and model-check path as
  other primaries; Sensitive mode allows dispatcher-verified LAN servers while
  keeping LM Link and WAN providers blocked.


## v0.72.9.10 — 2026-12-19 — "Signature" (alpha)
Release build 10 of the held 0.72.9 line. Rolls up every change since v0.72.0
(0.72.1 through 0.72.9.02) into the published app archive.

### Fixed
- **Gemini no longer fails after tool calls.** Gemini thinking models return a
  `thoughtSignature` on each `functionCall` part and reject any replayed call
  that omits it. The app now captures the signature from the stream, persists
  it on the `ToolCall` (including across the Dispatcher), and sends it back on
  the next request. Legacy stored calls without a signature use Gemini's
  `skip_thought_signature_validator` fallback.
- **Thinking set to Off no longer breaks LM Studio.** LM Studio rejects
  `reasoning_effort: "off"`; the app maps Off to `none` and omits the field
  for Auto.
- **New output auto-follows on send and regenerate.** A pane scrolled up
  (detached) re-attaches to latest when a new message is sent or the last
  reply is regenerated.
- **Dispatch stays Dispatch.** The primary-model/Dispatch invariant is
  enforced whenever the primary changes; turning Sensitive off refreshes the
  cloud model catalog immediately.
- **HF / open-network models reach the picker again**, and the dispatcher
  reports the HF model count correctly.
- **Settings text-size picker** updates immediately after a selection.

### Changed
- **Tool Call Parity.** Tools are offered to every primary model and workspace;
  the tool-calling dropdown is the only gate; only the primary model calls
  tools, dispatching external model requests through the Dispatcher.
- **Unlinked transcript panes.** Conversation, Dispatcher and Thinking & tools
  scroll independently with their own follow state; role labels (`YOU`/
  `COWCAT`), 6 pt transcript gutters, and auto-follow on new output.
- **Reviewed chrome and icons.** Active cowcat pulldown icons, green/amber/red
  header thinking signals, quiet composer focus edge, reset Send/resend
  controls, visible provider strip, and tuxedo-cat iconography throughout.

### Tests
- `--selftest`, `--ui-ux-test`, `--ui-test`, `--api-tool-test`, and
  `--model-selection-test` cover the Gemini signature round-trip, reasoning
  effort mapping, pane follow state, tool policy, and dispatch invariants.


## v0.72.9.02 — 2026-12-19 — "Signature" (alpha)
### Fixed
- **Gemini no longer fails after tool calls.** Gemini thinking models return a
  `thoughtSignature` on each `functionCall` part and reject any replayed call
  that omits it. The app now captures the signature from the stream, persists
  it on the `ToolCall` (including across the Dispatcher), and sends it back on
  the next request. Legacy stored calls without a signature use Gemini's
  `skip_thought_signature_validator` fallback.
- **Thinking set to Off no longer breaks LM Studio.** LM Studio rejects
  `reasoning_effort: "off"`; the app maps Off to `none` and omits the field
  for Auto.
- **New output auto-follows on send and regenerate.** A pane scrolled up
  (detached) re-attaches to latest when a new message is sent or the last
  reply is regenerated.


## v0.72.9.01 — 2026-12-19 — "Held Line" (alpha)
### Changed
- **Build 1 on the held 0.72.9 line.** Ships the 0.72.7 through 0.72.9 UI
  updates (active cowcat pulldown icons, YOU/COWCAT role labels, transcript
  text gutters) under the new two-digit build suffix scheme.


## v0.72.9 — 2026-12-19 — "Text Gutter" (alpha)
### Changed
- **Black gutter above and below every transcript pane.** The conversation,
  Dispatcher and Thinking & tools text windows now keep 6 pt of canvas-black
  space at the top and bottom, so scrolled text never touches the pane header
  or the bottom edge of the window.


## v0.72.8 — 2026-12-19 — "Input and Output" (alpha)
### Changed
- **Conversation roles are visible again.** Each user message is marked with a
  `YOU` label and a light accent wash behind its text; each assistant reply is
  marked with a dim `COWCAT` label and its indented plain body. The distinction
  holds in both Soft CRT and Full amber CRT.
### Tests
- `--selftest` checks both role labels, the user-message background wash, and
  that assistant output stays unwashed.


## v0.72.7 — 2026-12-19 — "Active Cats" (alpha)
### Changed
- **Pulldown cowcat icons show the active setting.** Unselected rows in the
  Thinking and Tool calling menus draw their cowcat glyph at 40% opacity, so
  the selected setting stands out alongside the checkmark (single execution
  mode remains full color; Dispatch adds the branch badge).
- **Thinking capsule reflects Dispatch.** The thinking dropdown capsule now
  wears the blue branch badge while Dispatch is active, matching the
  Execution rows.
- **Show tool calls row has its own state icon.** Awake, one-spark cat when
  tool calls are visible in the transcript; sleeping (z) cat when hidden.
### Tests
- `--ui-ux-test` verifies active vs inactive cowcat menu images and the
  Dispatch badge variants rasterize differently.


## v0.72.6 — 2026-12-19 — "No Empty Chip" (alpha)
### Changed
- **Model RAM chip hidden when nothing is loaded locally.** The bottom-strip
  `MDL —` pill (and its separator) no longer appears when no model is loaded
  on this Mac; it returns as soon as a local model is loaded.
### Tests
- `--ui-ux-test` checks the chip is hidden for an empty or remote-only load
  list and shown when a local model is loaded.

## v0.72.5 — 2026-12-19 — "Header Signals" (alpha)
### Changed
- **Pane header state tints.** The small animated cat in the Agent mode bar is
  gone. The Agent mode, Dispatcher and Thinking & tools bars now carry a light
  background wash instead: green while the pane is thinking/active, amber
  while an approval prompt is up, red after an error (transport errors or a
  failed tool/dispatcher exchange in the current turn), and the original
  header color when idle.
### Tests
- `--ui-ux-test` checks the header-state precedence (prompt over thinking,
  error over idle) and dispatcher failure detection.

## v0.72.4 — 2026-12-19 — "Under Text" (alpha)
### Changed
- **Pane spacing moved under the text windows.** The 5 px pad below the pane
  header bars is gone; each transcript window (Agent mode, Dispatcher,
  Thinking & tools) now keeps 5 px of bottom padding above the divider, the
  composer bar, or the pane edge.

## v0.72.3 — 2026-12-19 — "Unlinked Panes" (alpha)
### Changed
- **Each transcript pane scrolls independently.** Conversation, Dispatcher and
  Thinking & tools each own their scroll position and follow state. A wheel,
  scrollbar drag, PageUp/PageDown, Home/End, or Latest click only affects the
  pane it happens in; the other two keep their position.
- **Short panes no longer detach.** A pane whose content fits its viewport
  ignores wheel/key noise instead of flipping its banner to "Latest".
- **Session switches reset the panes.** Opening or creating a session starts
  all three panes at the latest output.

### Fixed
- **Scrolled panes show the right content.** The viewport rasteriser now lays
  out the full document and clips/translates the slice into the texture, so
  scrolling and end-of-transcript anchoring no longer redraw from line 0.
- **Following output stays aligned.** The overscan slice resolves the bottom
  from freshly measured content height, so a long transcript opens and
  streams at the true bottom with correctly clamped offsets.
- **Full transcript height.** The renderer no longer caps layout at 8192 pt,
  so long panes remain fully scrollable instead of dropping lines past the
  old limit.

### Tests
- `--selftest` adds a three-band offscreen check (top/middle/bottom) against
  the real windowed rasteriser; `--ui-ux-test` asserts per-pane scroll states
  stay independent.

## v0.72.2 — 2026-12-19 — "Quiet Frame" (alpha)
### Changed
- **Message frame focus.** The composer's bright white focus ring is gone;
  keyboard focus and drop targets use the single amber accent edge.
- **Pane header spacing.** The pane header bars at the top of each transcript
  now have 5 px of bottom padding before the text frame.


## v0.72.1 — 2026-12-19 — "Tool Call Parity" (alpha)
### Changed
- **No built-in tool-calling limits.** Tools are offered to every primary model
  and workspace. Gemini primaries call tools through functionDeclarations with
  functionCall/functionResponse turns on the router stream; open-network
  primaries pass tools, tool_calls and tool_call_id through `openai-call`;
  HTTP-only remote workspaces keep workspace and web tools. Model check works
  for any primary (a secondary LM Studio reviewer when one exists, otherwise
  self-review through the primary's own transport).
- **Dispatch is never disabled by provider.** Selecting a Gemini or
  open-network primary no longer turns Dispatch off or shows it unavailable.
- **The tool-calling dropdown is the only gate.** Every tool call - workspace,
  web and dispatcher - follows its policy (Automatic, Ask every time, Model
  check, or the new **Off**, which sends no tool specs). Dispatcher tools are
  no longer auto-approved; the primary's own call follows the dropdown.
- **Only the primary model calls tools.** Dispatcher workers stay text-only;
  the primary dispatches external model requests through the dispatcher.
### Tests
- `--selftest` covers Gemini functionCall parsing, `geminiBody` function
  declarations and turns, OpenAI `tool_calls` parsing, and Gemini `anyOf`
  schema flattening; `--model-selection-test` asserts Dispatch survives every
  provider change and that the Off policy denies tool calls.


## v0.72.0 — 2026-12-19 — "Sensitive" (alpha)
### Added
- **Sensitive mode.** One click on the bottom-strip **Sensitive** button (muted
  red at rest, lit red while engaged) keeps both the dispatcher and the primary
  agent on **This Mac** or a **fully LAN-only** server, blocking every WAN API
  and model: Gemini, LM Studio Cloud, open-network providers, public endpoints
  and LM Link. A LAN model is allowed with a visible warning. Settings carries
  the same toggle; Data Mining is restricted to on-device or LAN-only sources.
  `docs/SENSITIVE.md` defines what Sensitive mode blocks, allows, and does not
  do from a security standpoint; a dedicated Sensitive GitHub page is planned.
- **Sensitive button tooltip** stating what it does in one line per state.
- **Cloud context limit.** A bottom-strip pulldown (Auto / 8k / 16k / 32k /
  64k / 128k) caps prompt tokens sent to cloud models by trimming older
  messages through the real request budget. Local, LM Link and private-LAN
  models are unaffected.
- **LAN dispatcher node sharing.** Dispatcher nodes on the same LAN share
  sanitized model information, usage/fitness statistics and model reviews in
  the background over SSH remote-exec only (no port bound; WAN refused before
  lookup; snapshots exclude prompts, task text, notes, API keys and paths).
  `router.py peers status|sync|snapshot|ingest|watch`.
- **Version tab in Settings.** Shows the app version, build stamp and
  dispatcher core version, each with Copy. The bottom-strip version chip is
  gone.
### Changed
- **Provider parity.** One taxonomy per provider (Local, LAN, Gemini, HF,
  OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral, GitHub, LM Studio
  Cloud); HF is no longer a special class and open-network providers are no
  longer lumped into a catch-all bucket. The bottom strip shows one
  availability chip per provider, and every hosted provider shares one ranking
  tier in the dispatcher, with its key and open-network flag forwarded to
  workers. Open-provider chat calls the dispatcher's `openai-call`.
- **Tuxedo-cat identity.** The app icon, app-bar mark, thinking-effort cats,
  Single/Dispatch menu glyphs, tool-policy cats and the inline thinking
  indicator all share a black/white/green-eyed tuxedo palette.
- **Reviewed palette.** Warm near-black surfaces and off-white reading text,
  amber reserved for interactive/active/focus, unified status tokens, soft CRT
  transcript as the default (full amber CRT optional), amber selection wash
  and a keyboard-focus ring on the composer.
- **Reviewed layout.** Top-bar workspace · chat anchor; second bar balanced
  with icon-only thinking cat and tool-policy cat; Sensitive left of the
  provider chips under a **PROVIDERS** tag; provider chips stay visible while
  telemetry scrolls; empty-pane cues; Send active state with the resend arrow
  beside it; agent-id banner shows the current primary model.
- **Readable UI.** Default text is 20% larger across the app (terminals
  exempt) and explanatory copy was tightened for technical users; no em dashes
  in menus; menu rows aligned.
- Dual-pane chat removed; duplicate far-right chat menu removed; the large
  welcome title removed; the app RAM chip, top-bar offline badge and
  conversation pane status line removed.
- Dispatcher core is now **0.13.0** (LAN peers, uniform provider status
  schema 2, provider-class accounting).
### Fixed
- **Dispatch stays Dispatch.** The primary-model/Dispatch invariant is
  enforced whenever the primary changes (session restore, refresh, Sensitive
  switch), not only in the picker; turning Sensitive off refreshes the cloud
  model catalog immediately.
- **HF / open-network models reach the picker again** (`list --provider
  open-net` was rejected by argparse), and the dispatcher reports the HF model
  count correctly.
- **Settings text-size picker** updates immediately after a selection.
- Remote HTTP workspaces are classified by endpoint host, so LAN servers land
  under **LAN**; dispatcher legacy-home migration runs after `load_json`.
### Tests
- Dispatcher `SensitiveModeTest`, `SensitiveLlamaswapTest`, `test_lan_peers.py`,
  and `--model-selection-test` cover Sensitive clamping, LAN-only routing, LAN
  peer sanitization, and the dispatch invariant.


## v0.71.25 — 2026-12-19 — "Settings Size Picker" (alpha)
### Fixed
- **Text size dropdown in Settings kept showing the old size.** The Settings
  sheet observes `PaneStore`, not the chat model, so the size `Picker` did
  not re-render after a selection — the value persisted and the pane rebuilt,
  but the control still displayed the size it opened with. Each of the three
  pickers (Conversation pane, Dispatcher pane, Thinking & tools) is now its
  own view observing `ChatModel` (`PaneSizePicker`), and displays an
  unexpected stored value instead of an empty control.

## v0.71.24 — 2026-12-19 — "Thinking Cowcat" (alpha)
### Changed
- **Cowcat thinking indicator in the agent id bar.** While a reply streams,
  the Agent mode banner now shows the tuxedo cat at the pane's current
  thinking effort (the same cat as the thinking-effort dropdown), breathing
  gently inline in the bar, in place of the generic system spinner. The
  Dispatcher and Thinking & tools banners use the same cowcat indicator while
  active. Holds still under Reduce Motion; hidden from accessibility (the
  banner label already announces the state).

## v0.71.23 — 2026-12-19 — "Quiet Sensitive, Aligned Menus" (alpha)
### Changed
- **Sensitive is quieter when inactive.** The resting button drops to a
  recessed rose (#8A5252 on #1B1010) with a faint 0.75 pt border, so the lit
  red engaged state is the only thing that draws attention in the strip.
- **No em dashes in menus.** All menu rows and section headers now use a
  colon: "EXECUTION: primary vs dispatcher", "THINKING EFFORT: reasoning
  budget", "Single: primary executes all work", "Dispatch: delegate subtasks
  via dispatcher", "TOOL EXECUTION: automatic or approval first", "TOOL CALLS:
  transcript visibility", "Sensitive · LAN model: stays on your local
  network", and the app menu "Models: This Mac & LM Link...".
- **Menus aligned.** Single and Dispatch rows now carry tuxedo-cat glyphs
  (plain cat, cat with a branch badge) like the thinking-effort rows, and
  explanatory notes use an info icon so every row's text starts at the same
  column in both dropdowns.

## v0.71.22 — 2026-12-19 — "Dispatch Stays Dispatch" (alpha)
### Fixed
- **Dispatch shows as unavailable after turning Sensitive on.** The primary-model
  / Dispatch invariant (a Gemini or open-network primary cannot call dispatcher
  tools) was only enforced in `selectModel`, so a model restored from a
  session, auto-picked by a refresh, or switched by Sensitive's reconciliation
  could leave Dispatch "on" behind a non-tool primary — the cowcat menu then
  rendered Dispatch as a checked-but-disabled ("unavailable") row until some
  later action repainted the model. `selectedModel` now enforces the invariant
  in its `didSet` (`primarySupportsDispatch`), the menu reads that same flag,
  and the Sensitive toggle reconciles the model synchronously in the same turn
  as the click. Turning Sensitive off now also refreshes the model catalog so
  Gemini / open-network rows return to the picker immediately, and entering
  Sensitive on This Mac with a non-loopback server URL clears the blocked
  selection instead of leaving it in place.
### Tests
- `--model-selection-test`: covers `gemini_primary_drops_dispatch`,
  `open_primary_drops_dispatch`, `local_primary_keeps_dispatch`, and the
  inline Sensitive switch (`sensitive_switch_replaces_gemini_inline`,
  `sensitive_switch_dispatch_capable`).

## v0.71.21 — 2026-12-19 — "Tool Cat" (alpha)
### Changed
- **Tool settings match the thinking dropdown.** The tool-execution menu on
  the second bar is now the same kind of control as the thinking cat: an
  icon-only capsule (`fixedSize` + `capsuleChrome`) showing a tuxedo cat with
  a badge for the active policy (amber `shield.slash.fill` automatic, blue
  `hand.raised.fill` ask every time, blue `checkmark.shield.fill` model
  check). Menu rows are Toggles with 16 pt cat glyphs instead of plain
  Buttons with checkmark circles, sections use the same CAPS dash headers
  (TOOL EXECUTION / TOOL CALLS), and the control exposes an accessibility
  value naming the current policy. Policy rows read "Automatic: run tools
  without asking", "Ask every time: approve each call", "Model check: a
  model reviews each call".

## v0.71.20 — 2026-12-19 — "Reviewed Layout" (alpha)
### Changed
- **Top bar context anchor.** The middle of the top bar now shows the current
  workspace and chat (dim workspace · brighter chat) instead of empty space —
  it updates live on workspace/chat switches, is non-interactive, and never
  overlaps the app mark or right-hand icons.
- **Second bar rebalanced.** Session scope stays left (This Mac → chat → model);
  thinking effort (the cowcat) and tool-execution settings moved to the far
  right. At narrow widths the machine and chat menus collapse to icon-only
  capsules (`ViewThatFits`).
- **Empty panes are no longer black voids.** Each pane shows a subtle centered
  cue when idle: conversation "Awaiting input", Dispatcher "Dispatcher is off"
  / "Waiting for dispatch" with the next step, Thinking & tools "No activity
  yet" (with the offline hint when the server is down). Cues are non-blocking
  and hidden from accessibility; the banner already announces state.
- **Pane headers.** Clearer status dot (6 pt), slightly stronger idle banner
  contrast for Dispatcher/Agent mode, and banners aligned to the control inset.
- **Composer.** Send is now a custom control with a distinct active state
  (amber fill, dark text, soft glow) driven by its own observer so it enables
  on the first keystroke; the resend arrow is hidden in an empty chat; the
  placeholder is dimmer.
- **Bottom strip grouping.** A rule now separates telemetry (context meter +
  cloud cap) from metadata (memory pill), completing the controls | providers |
  telemetry | metadata reading order.

## v0.71.19 — 2026-12-19 — "LAN Nodes" (alpha)
### Added
- **LAN dispatcher node sharing.** Dispatcher nodes on the same LAN share
  sanitized model information, usage/fitness statistics and model quality
  reviews in the background. Transport is SSH remote-exec only (stdin/stdout
  JSON) — no port is bound. Targets are LAN-only by construction: a
  loopback/private literal or LAN-only name, resolved to a LAN address, pinned
  as `HostName=` with ProxyCommand/ProxyJump/forwarding disabled; WAN hostnames
  are refused before any lookup. Snapshots exclude prompts, task text, workspace
  labels, task ids, notes, API keys and file paths; received snapshots are
  re-sanitized and isolated in `state/lan_peers.json`.
- `router.py peers status|sync|snapshot|ingest|watch`; `status --json` includes a
  `lan_peers` summary. Config: `lan_peers.enabled/hosts/auto_discover/
  interval_seconds/name`; `COWCAT_AI_LAN_PEERS=0` disables.
- Peers come from explicit `lan_peers.hosts` plus plain-shell `~/.ssh/config`
  Host aliases that resolve to LAN addresses. The background watcher
  auto-starts for the installed app and syncs every 60 s (15 min backoff on
  failed hosts).
- Dispatcher core bumped to 0.13.0.

## v0.71.18 — 2026-12-19 — "Version Tab" (alpha)
### Changed
- **Version moved to Settings.** The bottom-strip version chip
  (`vX.Y.Z · dX.Y.Z`) is gone; Settings now has two tabs — **General** (the
  existing settings) and **Version** — showing the cowcat.ai version, build
  stamp and dispatcher core version, each with a Copy button.


## v0.71.17 — 2026-12-19 — "Tidy Bar" (alpha)
### Changed
- **Thinking dropdown is now an icon.** The `Thinking: …` capsule is replaced
  by an icon-only Menu showing the cowcat, with a different cat for each
  effort level: Off is asleep (dimmed, closed eyes + Z), Auto is the plain
  tuxedo, Low has a wink and one amber idea spark, Medium wears round glasses
  with two sparks, and High adds a graduation cap + amber tassel and sparks.
  The dropdown rows still spell out each level and show its cat.
- **Resend arrow moved next to Send.** The ↺ Regenerate button (Stop while
  streaming) now sits to the right of Send in the composer instead of the far
  right of the pane bar.
- **Composer focus ring** restored: white outer + amber inner rings when the
  message field is focused; resting edge uses the control border.
### Removed
- **App RAM chip** from the bottom strip (cowcat.ai's own process footprint).
  The MDL chip for memory held by loaded models stays. The app RAM pill used to
  sit beside MDL; it is gone to keep the strip focused on model/provider data.


## v0.71.16 — 2026-12-19 — "Reviewed Palette" (alpha)
### Changed
- **Colour scheme revision** (from the vision-model review): warm near-black
  surfaces widened (#0B0B0A / #141311 / #211E19, overlay #2A2620), warm
  off-white reading text (#F5F1E8 / #BDB5A6 / #8C8578), amber kept for
  interactive/active/focus, control border #766F60 (>=3.3:1 on every surface).
- **Sensitive button**: resting muted rose #C86E6E on #2A1414 (4.9:1, was
  1.96:1); engaged white on lit red #CC3B3B (4.9:1) with glow.
- **Status tokens** `ok/warn/danger/info` replace raw system colours across
  the app; provider chips use a filled/hollow dot shape plus textSecondary
  labels, and the context meter swaps to a warning glyph at its thresholds.
- **Soft CRT transcript** is the default: warm off-white body with amber
  headings/links and dim amber code; the thinking pane uses a calmer green.
  **Full amber CRT** remains selectable in Settings → Appearance.
- **Selection** is an amber 28% wash plus a 2 px amber edge; the composer has
  a white outer + amber inner keyboard-focus ring; the main window pins dark
  appearance (`.preferredColorScheme(.dark)`).
- Decorative dividers/panel edges use the border token; text selection in the
  Markdown viewer uses the amber wash.


## v0.71.15 — 2026-12-19 — "Cloud Context Cap" (alpha)
### Added
- **Cloud context limit pulldown** in the bottom strip, beside the context
  meter: Auto / 8k / 16k / 32k / 64k / 128k. It caps the prompt tokens actually
  sent to cloud models (Gemini, LM Studio Cloud, HF, OpenRouter, public remote
  endpoints) by trimming older messages through the real request budget;
  local, LM Link and private-LAN models are unaffected. The context meter
  reflects the active cap for cloud models.


## v0.71.14 — 2026-12-19 — "Sensitive Clarity" (alpha)
### Added
- **Sensitive mode security definition** (`docs/SENSITIVE.md`): spells out what
  Sensitive mode blocks, what it allows, and what it does not do — not a
  firewall, does not block `web_search`/approved shell commands, hostname-based
  LAN classification, no encryption at rest.
- README/SECURITY/roadmap notes for a dedicated **Sensitive** page to be
  published on GitHub, plus a slot in the roadmap.
### Changed
- **Sensitive button tooltip** tightened to one brief line per state.

## v0.71.13 — 2026-12-19 — "Tuxedo Cat" (alpha)
### Changed
- **Tuxedo cat icons.** The app icon, the app-bar mark, and the
  thinking-effort cat now use a tuxedo cat palette: black fur, white blaze
  and muzzle, green eyes. Effort states remain distinct by silhouette and eye
  shape; Off is dimmed and High adds a green spark.

## v0.71.12 — 2026-12-19 — "Agent Banner" (alpha)
### Changed
- **Conversation pane banner.** The pane header now reads **Agent mode** with
  the current primary model name, matching the Dispatcher and Thinking & tools
  banners.
### Removed
- **Welcome splash text.** The large `cowcat.ai` title and its agent-mode
  subtitle were removed from an empty conversation; the pane starts blank.

## v0.71.11 — 2026-12-19 — "Provider First" (alpha)
### Changed
- **Sensitive** is slightly smaller, with a darker muted-red inactive state and
  a brighter white-on-red glow when engaged.
- **All provider chips stay visible.** The bottom strip scrolls horizontally only
  when the window is too narrow; the right-hand stats (version, context, MDL,
  RAM) move offside instead of providers being truncated or scrolled away.
### Removed
- **Conversation pane status line.** The idle `Status · LM Studio offline …`
  banner above the conversation is gone; right-pane banners still show live
  Dispatcher / Thinking & tools activity.

## v0.71.10 — 2026-12-19 — "No Stale Status" (alpha)
### Removed
- **Top-bar Offline status badge.** Provider availability already lives in the
  bottom-strip provider chips; the chat banner still shows live activity.

## v0.71.9 — 2026-12-19 — "Bottom Strip Tidy" (alpha)
### Changed
- **Sensitive moved to the bottom strip**, left of the provider chips, followed
  by a **PROVIDERS** tag naming the list.
- Bottom strip layout: provider chips scroll horizontally with a trailing fade
  instead of truncating labels; vertical rules separate Sensitive, providers
  and the right-hand stats (version, context, MDL, RAM).
- Chat bar: capsule widths and status badge fit at the 980 pt minimum width;
  status and the response action are grouped on the right.
- Settings: removed the stale reference to the deleted More menu.

## v0.71.8 — 2026-12-19 — "Single Chat Menu" (alpha)
### Removed
- **Duplicate far-right chat menu.** The ellipsis actions menu in the chat bar
  is gone; its unique actions were folded into the chat selector menu.
### Changed
- The **Chat** menu now holds the chat list, **New chat** (⌘N), **Delete this
  chat…**, **Add workspace on …**, and **Show/Hide activity** (⇧⌘A).
- Text size remains in Settings → Appearance for each pane.

## v0.71.7 — 2026-12-19 — "Composer Layout" (alpha)
### Changed
- **Sensitive selector moved under the message box.** The Sensitive button now
  sits centred directly beneath the composer inside the chat pane, keeping its
  muted-red at rest and lit-red while engaged states.
- **Bottom strip regrouped.** Version, context meter, model memory (MDL) and
  RAM are grouped on the right; provider status chips stay on the left.
### Removed
- **Duplicate Models button.** The bottom-strip Models button is gone; the app
  bar's Models button remains the single entry point.

## v0.71.6 — 2026-12-19 — "Readable UI" (alpha)
### Changed
- **20% larger default text.** The SwiftUI chrome type scale (metadata, labels,
  body, headings, titles), Markdown/document base size (16 → 19.2 pt), and the
  conversation/thinking default (20 → 24 pt; welcome text and trim markers
  follow) are all 1.2×. Terminal output is deliberately exempt: the remote
  workspace shell and command output, the Dispatcher protocol trace (default
  12 pt), tool output in Thinking & tools, and the remote file editor keep
  their fixed sizes.
- **Sensitive button enlarged.** The bottom-centre Sensitive selector is ~20%
  larger (icon, label, padding, border and engaged glow) while keeping its
  muted-red → lit-red states.
- **Explanatory copy tightened for technical users.** Settings notes, model
  and thinking menus, tool/approval help, Discover, Router dashboard, Skills,
  Models, Mobile, Data Mining and LmStudio import prose were rewritten to be
  shorter and more precise; every explanatory note remains in place.
- Bar controls and fixed-width columns (machine, chat, model and thinking
  menus, Router dashboard pickers, Settings labels, context meter, pane banner)
  were widened to fit the larger type.

## v0.71.5 — 2026-12-19 — "Provider Parity" (alpha)
### Added
- **One class per provider.** HF is no longer a special aggregator class and no
  hosted API is lumped into a catch-all **Provider** bucket. The model picker
  and model facts now use the same per-provider taxonomy as the dispatcher:
  Local, LAN, Gemini, HF, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral,
  GitHub, LM Studio Cloud. Local and LAN keep their machine/vendor submenus.
- **Per-provider bottom-strip indicators.** The four class chips are replaced
  by one chip per provider (Local, LAN, HF, Gemini, OpenRouter, NVIDIA, Groq,
  …), each showing availability, active state, model count, key state and
  probe in its tooltip. Every provider follows the same configured/reachable
  display rule.
- **Dispatcher 0.12.1 uniform provider status.** `connector-status --json`
  reports a `providers` array (schema 2) with the same fields for every
  provider, fixing the HF model count (previously always 0). `list --provider`
  accepts either a family or a provider class (`huggingface`, `openrouter`,
  `gemini`, …), and each model row carries its per-provider `class`.
### Changed
- **Equal dispatcher parity.** All hosted providers share one ranking tier in
  `dispatch`; worker environments forward every provider's `key_env` (e.g.
  `OPENROUTER_API_KEY`, `HF_TOKEN`) and the open-network toggle, not just the
  Gemini key.
- Per-provider accounting uses the provider class (`local`, `lan`, `gemini`,
  `huggingface`, `openrouter`, …); legacy `this-mac` state remains exempt.
### Fixed
- **Open-provider chat now calls the dispatcher's `openai-call`.** The app was
  sending `open:<endpoint>:<model>` to the Gemini-only `call` command, so HF
  and other open-network models listed correctly but could not run.

## v0.71.4 — 2026-12-19 — "Sensitive Mode" (alpha)
### Added
- **Sensitive mode.** The **Sensitive** button sits at the bottom centre of
  the window, muted red at rest and lit red while engaged; one click keeps
  both the dispatcher and the primary agent on **This Mac** or a **fully
  LAN-only** server (a llama-swap box whose every configured address is
  loopback, private range, or `.local`/`.lan`/`.home.arpa`). Every WAN API and
  WAN model is blocked: Gemini, LM Studio Cloud, open-network providers, public
  endpoints, and LM Link peers (LM Link can relay over the internet). A LAN
  model is allowed with a visible warning — the button reads **Sensitive ·
  LAN** and the model menu notes it — while a public or LM Link workspace
  switches to This Mac. Settings has the same toggle, and Data Mining is
  restricted to on-device or LAN-only models and workspace sources.
- **Dispatcher 0.12.0 privacy enforcement.** The app exports
  `COWCAT_AI_SENSITIVE=1` to every dispatcher subprocess. `dispatch` and
  `interact` clamp to on-device + fully LAN-only regardless of `--privacy` or
  `--model` (an explicit `--privacy this-device`, `--private-only`, or
  `--policy private` stays stricter) and warn when the primary is a LAN model;
  `call`, `stream`, `embed`, `http`, `refresh`, `probe-open-net`, and cloud
  execution refuse WAN work; llama-swap helpers only see and contact LAN-only
  servers, never a WAN host. Queue submits validate their model chain and
  record `sensitive: true` so workers keep the boundary even if the runner
  predates the toggle.
### Changed
- Dispatcher core version is now 0.12.0.
- **Dual pane removed.** The side-by-side chat split is gone: no split button
  in the app bar, no Split/Unsplit item in the chat menu, no `⌘\` shortcut,
  and `PaneStore` now holds only the single chat pane.
### Fixed
- Dispatcher import-time home migration now runs after `load_json` is defined,
  avoiding a `NameError` on machines that still have a legacy dot-home.
- Remote HTTP workspaces are classified by their endpoint host, not their
  workspace label, so a LAN server added from network discovery (named
  `llama.cpp · <ip>`) lands under **LAN** in the model picker instead of
  **Provider**.
- **Open-network models reach the picker again.** `router.py list --provider
  open-net` (the call the app makes for HuggingFace/OpenRouter/NVIDIA/Groq
  models) was rejected by argparse because `open-net` was missing from the
  `--provider` choices; it is accepted now. Open-network rows are also
  classified from their `open:<endpoint>:<model>` router id, so HuggingFace
  models land under **HF** instead of **Provider**.
### Tests
- `Dispatcher/tests/test_router.py` (`SensitiveModeTest`) covers trusted-LAN
  clamping under Sensitive mode, explicit `--private-only` staying on-device,
  refusal of forced cloud and LM Link models, blocked cloud/open-net execution,
  queue validation/marking, sensitive `interact`, and worker env.
- `Dispatcher/tests/test_llamaswap.py` (`SensitiveLlamaswapTest`) covers LAN
  host rules, LAN-in-Sensitive routing with a warning, private-only exclusion,
  and a WAN/tunnel server never being contacted.
- `--model-selection-test` covers `SensitiveModePolicy` (on-device, LAN-only,
  WAN, LM Link), persisted Sensitive state, dispatcher environment export,
  picker filtering, and selection refusal.

## v0.71.3 — 2026-12-19 — "Models & Keys" (alpha)
### Added
- **Models window — This Mac & LM Link.** A **Models** button in the top bar and
  bottom strip (also `⇧⌘L`) opens a window listing the loaded and downloaded
  local LLMs plus every LM Link device's connection state and available models
  (loaded on the peer, plus any inventory or running record for that device).
  Rows offer **Load**, **Unload**, and **Use** (switches the pane to that
  workspace and model).
- **API-key-aware network scans.** Starting a scan takes a secret-free snapshot
  of the keys it can use (Gemini, configured llama-swap servers, open-network
  providers) and shows it in Settings. An endpoint that answers 401/403 is
  retried by the dispatcher with its configured Bearer key, so keyed servers
  such as llama-swap are discovered; keyed remote workspaces also send the
  token for model listing and chat.
- **Optional full scan at launch.** Settings → Workspaces → **Run a full scan
  at launch** (off by default) checks API keys, refreshes local models and
  LM Link peers, and scans the network when the app starts.
- **Dispatcher 0.11.1 scan helpers.** `scan-keys`, `probe-endpoint`, and
  `endpoint-key` let the app check which keys exist, probe keyed llama-swap or
  open-network origins with the Bearer token (refusing redirects), and
  authenticate keyed remote workspaces. Keyed probes run only for configured
  origins, so an unrelated LAN 401 cannot fork extra processes.
### Changed
- **One-time migration from the pre-rename dot-home.** A keyed config and
  state left in the retired home are merged into `~/.cowcat.ai/dispatcher`
  (canonical files win; an empty canonical key yields to a legacy one), and
  the old folder is removed.
### Fixed
- Keyed remote workspaces reset the Bearer token when returning to local or
  LM Link models; the launch full scan no longer refreshes workspaces twice.
  Added a redirect-refusal regression test for `probe-endpoint`.

## v0.71.2 — 2026-12-18 — "Bootstrap"
### Added
- **Find skills online.** Skills → Find skills… searches the open web for
  `SKILL.md`, resolves GitHub links (repo root via the tree API, `tree/` folders,
  `blob/` files, raw URLs) and installs the one you pick. Only
  `https://github.com` and `https://raw.githubusercontent.com` are accepted; a
  redirect that leaves the allowlist is refused; downloads are size- and
  time-capped. Install shows the source URL and SHA-256, never executes
  anything, never overwrites, and records provenance in
  `skills/.cowcat.ai-skill-sources.json`.
- **Blocking approval for secondary files.** A skill whose instructions point at
  other files (`scripts/x.py`, `assets/data.json`) opens a modal listing them
  before install. Those files are not downloaded; the approval is about trusting
  instructions that expect more than the markdown.

### Changed
- **cowcat.ai owns its skills.** The library lives in
  `~/Documents/cowcat.ai/Skills` — visible, not hidden in a dot folder.
- **LM Studio's folders are a read-only courtesy.** Discovery order is
  cowcat_ai → lmstudio → project; nothing under `~/.lmstudio` is ever written or
  removed, and a courtesy skill that parses cleanly offers **Copy to cowcat.ai**
  while the original stays untouched.

## v0.71.1.1 — 2026-12-18 — packaging re-release
### Fixed
- **The shipped app was not actually notarized.** `make_dist.sh` re-signed the
  staged copy after `sign_notarize.sh` had stapled it, which invalidates the
  ticket, so the app inside both the pkg and the zip reported "Unnotarized
  Developer ID" and Gatekeeper said *"Apple could not verify"*. The dist script
  now signs, submits, staples and validates the staged app before packaging.
- **Installer signature unavailable.** There is no *Developer ID Installer*
  certificate on this machine, so the `.pkg` cannot be signed and Gatekeeper
  refuses it. The release now ships `cowcat.ai-0.71.1.1.zip` (notarized,
  stapled app) as the install path; the pkg stays for when that certificate exists.

No application code changed: this is the same 0.71.1 build, packaged correctly.

## v0.71.1 — 2026-12-18 — "Read the Manual" (dispatcher 0.11.1)
### Added
- **Installed skills are readable (M5).** The file sandbox now carries
  read-only roots for `~/.lmstudio/skills` and the bundled skills folder, so the
  skill index is no longer a dead pointer: the model can open a SKILL.md without
  anyone copying the library into a workspace. Roots are canonicalised before
  the containment test (a symlink cannot walk out), writes and shell stay
  workspace-only, and the selftest proves readable / not writable / escape-blocked.

### Fixed
- **The shipped app was not actually notarized.** `make_dist.sh` re-signed the
  staged copy after `sign_notarize.sh` had stapled it, which invalidates the
  ticket — so both the pkg and the app inside it reported "Unnotarized Developer
  ID" and Gatekeeper said *"Apple could not verify"*. The dist script now signs,
  submits, and staples the staged app itself, and validates before packaging.
- **Installer signature unavailable.** There is no *Developer ID Installer*
  certificate in the keychain, so the `.pkg` has no Installer signature and
  Gatekeeper refuses to open it. Until that certificate exists, `make_dist.sh`
  also emits `cowcat.ai-<v>.zip` (the notarized, stapled app) and writes install
  instructions that point at the zip.
- **IPv6 LAN detection.** `fe80::/10` and `fc00::/7` (and `[::1]`) now count as
  LAN; they were treated as public, which would have refused real material to a
  peer on the LAN for the wrong reason.
- **`authorize` fails closed on unknown models.** A lease is only minted for a
  model resolvable to a registry or live entry; previously an unrecognised name
  could obtain a lease.
- **llama-swap classification.** Follows its server's address, so a private box
  reports `lan` instead of `provider`.

## v0.71.0 — 2026-12-18 — "Own the Tier"
### Added
- **One model taxonomy: This Mac · LAN · HF · Provider.** Placement is a single
  axis — whose hardware, whose bill — carried by `ModelClass` in the app and by
  a `class` field on every dispatcher model row. The words "Cloud" and "Remote"
  are retired: they described hosting and transport, not ownership.
- **Strict bounds, fail closed.** `router.py bounds` enforces hard caps
  (daily/hourly requests, daily tokens, monthly spend, per-family overrides)
  before any request is issued; there is no disable switch, and a cap of 0 means
  zero. `router.py authorize` issues one lease per session-managed turn and books
  the request at admission, so the app cannot open a stream without it.
- **Local is its own tier.** This Mac models are exempt from quota, bounds and
  spend, and their usage is excluded from shared aggregates — LAN models share
  the same quota family, so usage is recorded per class to keep LAN bounded.
- **JIT llama-swap resilience.** Health treats a keyed 401 as alive, the endpoint
  that last answered is promoted for 120 s, and a call that drops mid-flight
  retries on the other path (LAN ⇄ tunnel), prewarming there.
- **Model memory in the status strip** (`MDL`), from `lms ps --json`, local load
  and linked-device load shown separately, with a per-model hover breakdown.
- **Thinking cat.** The reasoning menu is a drawn cat whose ears, eyes and colour
  track the effort level; the menu explains itself with EXECUTION and THINKING
  EFFORT sections.

### Fixed
- **LM Studio's port is discovered, not assumed.** 1234 can be taken; the
  dispatcher now asks `lms server status` and probes, so local and link models
  stop failing with a misleading "connection refused".
- **Models on a disconnected peer are no longer advertised.** `list` hides them
  and `openai-call` reports `device_disconnected` instead of a provider 400. The
  inventory overlay stamps "last verified", so a healthy inventory is never
  mistaken for a stale one.
- **Numeric readouts no longer reflow.** Context meter, RAM/MDL pills and every
  Routing-today row reserve their digit widths; the quota bar has a fixed track.
- **Empty panes stay empty** — no "no dispatcher traffic yet" or orphan
  end-of-output marker.

### Changed
- **Menus nest class → origin → model.** Leaves are the model's own name, a
  submenu appears only when a class holds several origins, and a lone origin is
  named in the header ("LAN: Mac-mini.lan"). No dash-joined labels.
- **One type scale and one corner scale** across every view; one capsule
  treatment and one 28 pt icon target; three text tones.
- **Dispatcher 0.11.0** — `bounds`, `authorize`, `log --tokens-only`,
  `list --class`, model taxonomy, port discovery, peer liveness, llama-swap
  failover.


## v0.70.01 — 2026-12-18
### Fixed
- **Queue runner shuts down cleanly on SIGTERM/SIGINT.** Signal handlers are now
  installed before startup work (lock, recovery, `wake_local`), so an early
  signal exits with status 0 instead of being killed (return code -15); the
  idle-runner regression test is green.

## v0.70.0 — 2026-12-18 — "If you build it, they will Buzz"
### Added
- **Dispatcher 0.10.0 — metadata-driven routing + embeddings.** The open-net
  probe captures each model's real metadata (context, modalities, pricing,
  supported params); models gain a `kind` (chat | embedding) and optional
  `specialty`. New `router.py embed` posts to `/embeddings`, auto-selecting an
  embedding model by metadata (`--model` validated against `kind`); chat paths
  exclude non-chat models.
- **Code-specialty + LAN llama.cpp hosts.** Coder models (`*-coder`) are
  preferred for code tasks. Self-hosted llama.cpp/llama-swap servers (LAN
  llama-server, e.g. a Qwen3-Coder host) register as routing hosts; `trusted-LAN`
  admits private-LAN hosts only (a public tunnel can't borrow a LAN `base_url`).
- **Developer ID signing + notarization tooling.** `scripts/sign_nested.sh` /
  `scripts/sign_notarize.sh` sign every bundled Mach-O (incl. the Python runtime)
  and notarize/staple; `make_dist.sh` signs the `.pkg` with a Developer ID
  Installer identity when present.
- **UI automation TCC persistence.** The AX helper ships as a signed
  `AXHelper.app`, so Accessibility and Screen Recording grants persist across
  rebuilds.
- **Migration fixes.** Restored the pre-rename (`pre-rename`) legacy paths so
  upgrades migrate state and device policy; the Keychain key falls back to the
  old service name; session discovery uses the correct `apps/bionic` path.
- **M2 import fidelity (workflow move-in).** Bionic session imports now
  preserve reasoning/thought text, hidden/system entries (kept visible-hidden,
  excluded from the LLM payload), tool stdout/stderr/exit-code/cancel/error
  state, and exact source ordering incl. parallel tool calls. Tool payload
  strings round-trip byte-exact; re-import is idempotent. New `--import-skills`
  path brings existing skills into cowcat.ai when they are newer or not already
  present and never overwrites a cowcat.ai copy with an older one.
  `cowcat.ai --import-skills` is fully implemented (default source
  `~/.lmstudio/skills` -> workspace `skills/`, with `--source`/`--target`
  overrides) and the full import/transfer cycle is verified end-to-end by the
  new `--import-skills-cli-test` in addition to `--import-skills-test`. All
  import code is cowcat.ai self-contained: no LM Studio/LM Link code or
  resources are used.

### Changed
- **Tightened model picker labels.** Gemini rows no longer carry a redundant
  `[cloud]` prefix (the section header already reads "Cloud — Gemini"): the
  per-row label is the model's clean display name with the shared `gemini-`
  family prefix trimmed (e.g. `gemini-2.5-flash` → `2.5-flash`); non-`gemini-`
  names are kept intact. LM Studio rows drop their per-row marker character
  (`(o)`/`link`/`>`/`<>`), keeping just the explicit origin label ("This Mac",
  "LM Link - <device>", …). Research-model discovery labels are cleaned the
  same way.
- **Readable, consistent prose formatting.** Rendered text now uses one
  uniform 1.4× line box with no additive per-line `lineSpacing`. Previously a
  1.45× box was combined with per-line spacing (3 body / 8 heading / 1 code)
  that double-counted vertical space, giving every block an airy, uneven gap
  that read as sloppy text. Headings keep their breathing room as optical
  paragraph spacing; body/code stay uniformly spaced and comfortable to scan
  while streaming.
- **Stable code signature so TCC/accessibility grants stop re-prompting.** The
  build previously ad-hoc signed (`codesign -`), whose required identity is the
  cdhash — every rebuild changed it, so macOS treated each install as a new app
  and re-asked for approval even though the app showed as approved.
  `scripts/sign_app.sh` now creates a persistent, self-signed "cowcat.ai Dev"
  code-signing identity in the login keychain and signs with it; the designated
  requirement is anchored to the stable certificate (`identifier … and
  certificate root = …`) instead of the cdhash, so a grant made once survives
  reinstalls and rebuilds. Falls back to ad-hoc only if signing setup fails.
- **Conversation text is now readable via accessibility.** The three panes draw
  their transcripts through a Metal rasteriser (a plain `MTKView`), which
  exposed nothing to VoiceOver/AX. Each pane now mirrors its rendered text as
  an accessible static-text value (`Conversation`, `Dispatcher`, `Thinking &
  tools`), and the one-row banners are proper accessibility containers so
  labels like "Status, Connected" appear once instead of twice.
- **Center bar only appears on hover.** The divider between the conversation
  pane and the right panes is guarded by a layer-level opacity, so it never
  renders as a stray grey line at rest — only on hover does the thin line and
  grip fade in.
- **One-character layout gutters.** Every pane divider now carries one
  character (`AppTheme.charWidth`) of breathing room on each side, and the
  viewport has one character at top and bottom, with all remaining space
  handed to the panes. The two-tab split geometry was updated to match the
  divider's full width.
- **No more black-flash flicker on window resize.** The Metal panes used to
  null their transcript texture on every layout pass, so a window drag blanked
  each pane between the resize event and its async re-raster. The previous
  frame is now kept on screen (stretched) while the new-sized texture is
  rasterised, and the re-raster is debounced (~120 ms of stable size) so an
  active drag never blanks or re-rasterises per frame.
- **Center divider hover shows only a small grip.** The split handle used to
  fade in a full-height line on hover (reading as a grey bar across the panes);
  it now reveals just a small, centred resize grip.

## v0.62.12 — 2026-12-18
### Changed
- **Clean, app-owned default workspace on first run.** A fresh install no longer
  adopts `~/Documents/cowcat.ai` (which on some machines is the source repository,
  flooding the chat with the whole source tree). The default workspace now
  resolves to the app-owned document folder
  `~/Library/Application Support/cowcat.ai/Workspace`, created empty on first use.
  - `WorkspaceLocation.resolve()` now uses env override → persisted folder → the
    app-owned default. The old cwd/`Documents/cowcat.ai` auto-adoption and the now
    unused `detectExistingWorkspace()` were removed; devs can still open any
    folder via Settings / the workspace chooser.

## v0.62.11 — 2026-12-18
### Added
- **Open-network models now appear in the chat picker** — but only when they are
  genuinely usable: the "Open-network models" toggle is on, the endpoint is
  reachable, and (for providers that require one) the API key exists. They get
  their own "Open networks" section in the model menu (`[open · endpoint] model`)
  so they are never mistaken for local models.
  - The router's `open_net_selectable()` is the single gate: it hides any open-net
    model whose endpoint key is missing, even if it was reachable before, and
    `list`/the dispatch pool/model resolution all honour it.
  - `RouterClient.listOpenNetModels()` feeds `ChatModel.refreshModels` when the
    toggle is on.
  - Chat against an open-network model routes through the dispatcher
    (`streamOpenNetwork` → one router call), not the local server; tools are not
    exposed to it (registry `tools: false`).
  - Dispatch is disabled for an open-network primary (as it is for Gemini);
    selecting one drops Dispatch.
  - The chat picker never auto-selects an open model.
- Tests: `OpenNetTest.test_open_net_selectable_requires_key` (toggle + key rule,
  hermetic) alongside the existing opt-in test.

## v0.62.10 — 2026-12-18
### Added
- **Open LLM models are hidden behind an explicit toggle.** New Settings →
  Dispatcher behaviour → "Open-network models" (off by default). No matter whether
  a provider needs an API key, HuggingFace / OpenRouter / NVIDIA / Groq / … only
  become available once this is switched on:
  - The dispatcher gets `COWCAT_AI_ENABLE_OPEN_NET=1` only then, and `router.py`
    now excludes the `open-net` family from `list`, the dispatch pool, model
    resolution, and refuses `open-net` calls when it is `0` (absent still means
    enabled for standalone CLI use).
  - The bottom-bar "Open networks" chip shows the switch state: hidden/disabled
    with an explainer until enabled, and updates immediately on toggle.
  - Covered by a new `RouterTest`/`OpenNetTest` unit test on the opt-in semantics.

## v0.62.9 — 2026-12-18
### Changed
- **The pane bar now reads left → right as one scope chain:** workspace chooser,
  then conversation, then model, then the Single/Dispatch toggle, then
  reasoning/tools/status/actions. The workspace chooser is new to the pane bar
  (`pane.workspace`): machines are grouped (This Mac / LM Link / Remote), it
  switches straight to the matching workspace, and a "New workspace…" entry
  opens Settings. The Dispatch toggle moved so it sits directly next to the
  model picker it governs.
- **Chat scoping made explicit:** the conversation menu was always filtered to
  the current workspace (legacy untagged entries stay visible); the bar now
  makes that visible because the workspace chooser feeds it directly, so
  switching workspace re-filters the list immediately (no stale chats from
  other machines).
- Fixed a type-checker timeout in the window's `.task` by explicitly typing the
  parallel `modelServer` refresh task.

## v0.62.8 — 2026-12-18
### Fixed (full code review, 2026-12-18)
- **Dispatch on a Gemini primary no longer silently calls no tools.** Only LM
  Studio models can call dispatcher tools on the chat path, so enabling Dispatch
  while a Gemini model was selected produced a stream with no tools at all and
  no indication why. The Single/Dispatch control is now disabled (and dimmed)
  for Gemini primaries with an explanatory tooltip, and selecting a Gemini model
  via `ChatModel.selectModel` also drops Dispatch itself — so the invariant holds
  even if the user was already in Dispatch before switching models (independent
  review finding).
- **SSE stream lifecycle is serialised.** In `DispatcherClient.streamText`, the
  stdout reader and the process termination handler could race: an in-line error
  could `finish` the stream while the handler also finished, and a `yield` after
  finish was possible. A `finished` flag under the existing lock guards both,
  so the stream ends exactly once.
- **`SetupCheck.issues` no longer takes (and wastes) a `lmsAvailable` argument**
  it never used — it computed `LMSExecutable.locate()` on every launch for
  nothing.
- **Deduplicated the SSE wrappers.** `SSEParser.textDelta` and
  `geminiTextDelta` were byte-for-byte identical (the Gemini one's doc claim was
  already false); they and `toolFragments` are gone, with call sites now using
  the single `event(from:)` parser.
- **Tuning numbers have a home.** The agent-loop round cap, Gemini prompt
  budget, text/thinking flush cadence, thinking buffer cap, inbox-poll throttle,
  approval auto-deny timeout and review timeout are now `ChatModel.AgentTuning`
  constants instead of scattered literals.
- **Theme scale finished in the network-discovery sheet** (`.caption`/`opacity`
  → `AppTheme.Text.micro` / `textTertiary`).
- **Roadmap/GUIDE/compliance docs re-versioned** to 0.62.8 (they still said
  ​0.62.1/​0.62.2).

## v0.62.7 — 2026-12-18
### Fixed
- **The Accessibility prompt no longer loops.** The UI-automation gate compiled
  its AX helper into `dist/`, and `make_dist` deletes `dist/` on every release,
  so each gate run recompiled the helper into a new binary. macOS keys the
  Accessibility grant to the binary's code signature, so the grant you had
  already given stopped applying and the prompt came back every run (and again
  after each reinstall). The helper now builds once into
  `~/.cache/cowcat.ai/ax_helper` and is never recompiled automatically, so the
  binary — and therefore the grant — persists across all sessions.
  `--rebuild-helper` recompiles it explicitly (resetting the grant once).
- **One permission prompt at a time.** The preflight used to request
  Accessibility *and* Screen Recording together, then auto-opened both System
  Settings panes, which made it feel like an endless nag. It now requests
  Accessibility only, never opens System Settings on its own, and skips
  screenshots (with a warning) when Screen Recording is not granted; pass
  `--ask-screen` to request it.

## v0.62.6 — 2026-12-18
### Fixed
- **Non-scrollable side panes no longer jitter.** All three panes share one
  scroll position, so dragging the overflowing conversation pane pushed the same
  fraction into the dispatcher and thinking panes — even when their own text
  fit and had no scroll range. Those panes were marked dirty on every sync step
  and re-rasterised pointlessly, which read as shimmering/jittery text. Scroll
  commands (`setScrollFraction`, `scrollToBottom`, `scrollToTop`, `scrollPage`)
  now no-op on any pane whose content fits its viewport, leaving it pinned; the
  draw path re-anchors as soon as the text grows. The rule lives in the shared
  renderer, so every transcript pane in every window behaves the same way.
- `--ui-ux-test` now pins this invariant: a `ScrollWindow` with no overflow has
  no scroll range, cannot be moved by a fraction, and clamps to the top.

## v0.62.5 — 2026-12-18
### Added
- **`--lmstudio-import-test`** (58 checks): the LM Studio import path, end to
  end, against a fake `lms` — healthy inventory, command wiring, the 10 s cache
  (asserted from the call log), forced refresh, empty catalog, malformed JSON,
  failing CLI, dead LM Link read, the sheet's runtime refresh, `LMSInventory`
  for workspace lists, the process runner's failure/timeout contract, and the
  "Find models on the network" import block. Runs in CI, in
  `scripts/pre_release_test.sh`, and in `scripts/make_dist.sh` against the built
  `.app` before `pkgbuild`.
### Fixed
- **LAN host names no longer become https.** `studio.lan:1234` in *Add remote*
  was normalized to `https://studio.lan:1234/v1`, a URL no LM Studio server
  serves, so importing a LAN machine by name failed before connecting. `.lan`,
  `.home`, `.home.arpa`, `.localdomain` and `.internal` now classify as local
  domains and stay on http (`.local` and private IPs already did). Found by the
  new import gate.

## v0.62.4 — 2026-12-18
### Changed
- **The app mark is the product.** The app bar's `bolt.fill` is replaced by
  `CowcatAIMark`, a drawn cat (pointed ears, bright eyes, and a nose)
  that matches the app icon and the amber palette. Icons
  that described the machine (`Workspace.systemImage`) now come from one place
  instead of two duplicated switches.
- **One workspace capsule.** The app bar carried two capsules for the same
  thing — the machine picker and a folder picker — both showing the workspace
  name. They are merged into one menu whose folder section holds the Bionic
  projects.
- **Settings is a scrollable sheet with one type scale.** `SettingsSectionHeader`,
  `SettingsRow` (single 150 pt label column, so pickers line up) and
  `SettingsNote` replace a mix of `.caption`, `.subheadline` and one-off widths;
  the footer stays pinned so Cancel/Save are reachable on any screen.
- **The dispatcher pane finally has a text-size control**: Settings offered
  conversation and activity sizes only, while all three headers offered all
  three.
- **Status strip:** the version badge is compact (`v0.62.4 · d0.8.2`) so it stops
  crowding the connector chips at the 760 pt minimum width, both pills share
  `StatusPill` and never squash, chips use the theme's 10 pt scale, and the
  connector labels lost their `capitalized` casing (`Open`, `SSH`).
- **Fewer duplicate readouts:** the input bar no longer repeats context usage in
  a second format, and Regenerate/Stop use the app bar's 28 pt icon buttons.
### Added
- `--render-ui <dir>`: renders the mark, an app-bar composition, a settings
  section and the status strip to PNG at 4× and fails when a tile is blank or
  the mark's ink coverage leaves its sane band. This is how the chrome gets
  reviewed when Screen Recording is denied to the test host.
- `--ui-test` grew to 44 checks: the seven connector short labels must be
  present, unique and keep acronyms upper-case (`SSH`).

## v0.62.3 — 2026-12-18
### Added
- **Connector status tooltips.** Each chip in the bottom bar now exposes a
  multi-line hover report: availability, whether the connector is active in the
  focused pane, the last error (missing key, no catalog, unreachable host), a
  per-connector status summary (peer list, reachable/open-net hosts, model and
  loaded counts, billing), and the time the state was checked. The same text is
  the chip's accessibility label.
- Context meter (`used/limit` tokens with a mini bar) sits beside the version
  badge, amber at 70% and red at 90%, with a hover explanation.
- Overlay scrollbars on all three panes, revealed on hover or scroll.
### Changed
- Chat titles truncate to 19 characters plus an ellipsis (20 total).
- Connector state is read from `router.py connector-status --json`, so the chips
  and the dispatcher cannot disagree.

## v0.62.2 — 2026-12-18
### Changed
- **Pre-alpha release.** Dispatcher **0.8.1**: LM Link clients are elucidated,
  refreshed on a TTL, and cleared at close; `sync-local` skips models on
  disconnected peers; new `router.py link` command reports LM Link clients and
  the remote cloud LM hosts.
- Roadmap: LM Link's replacement is specified as the **Tailscale + SSH model
  fabric**, sequenced **LAN-first** (T1–T4). LM Link is marked legacy and is
  removed at T4.
### Added
- Design spec `docs/superpowers/specs/2026-12-18-tailnet-ssh-design.md`.
### Security
- Pre-upload privacy sweep (`scripts/scan_release_privacy.py`) now runs in
  `make_app.sh` and `make_dist.sh` and fails the build on provider keys, private
  keys, user home paths, emails, real LM Link device identifiers, or known
  device/host names. The bundled registry is sanitized (device-segmented
  entries removed) and the compiled selftest no longer embeds a real device id.

## v0.62.1 — 2026-12-18
### Changed
- **Data Mining** (formerly Deep Research): the multi-agent research panel is
  renamed to Data Mining; the workflow, budgets, and managed engines are
  unchanged.
### Added
- Data Mining role prompts now inherit the workspace's standing rules and
  skill index via AgentContext, the same per-request context the chat pane
  uses (empty when the workspace has neither).
- A **Priority** picker (normal/high) and an **On-device only** toggle on the
  Data Mining composer thread the dispatcher's priority and privacy-domain
  controls through routing. On-device only is unavailable for web-scoped
  runs, since web search leaves this Mac.

## v0.62.0 — 2026-12-17
### Added
- **Dispatcher schedule/hold verb.** `queue submit` now accepts
  `--schedule run_now|run_later|at:<ISO>` and `--run-after <ISO>`; a held/scheduled
  job is first-class (`run_after` on the record) and is not claimed before its
  time. Naive timestamps are normalized to aware so a future hold never fires
  early.
- **Dispatcher privacy domains.** Explicit `this-device | trusted-LAN |
  wan-allowed` domain (`--privacy`), with `--private-only` as a legacy alias;
  on-device routing now requires a model that is actually installed locally
  (provider `lmstudio-local` **and** `privacy: local`). `interact --model` can no
  longer bypass a privacy domain.
- **Dispatcher priority override.** A priority cost-ladder override on job
  submission, gated hard against billing/quota/primary/`run_after` misuse.
- **Dispatcher large payloads.** `interact` accepts prompts via `--prompt-stdin`
  or a prompt file instead of argv; oversized `--task` now fails cleanly
  (`task_too_large`) in the no-model path.

### Changed
- Bundled dispatcher core bumped to **0.8.0**; the app version constants ship in
  sync.
- Dispatcher suite refactored to a non-inflating test harness (235 → 155 tests,
  ~280s → ~127s).

## v0.61.0 — 2026-12-16
### Fixed
- **Streaming could freeze the conversation pane.** Each 80 ms flush republished
  the same attributed-string instance, and the renderer skips re-feeding an
  unchanged object — so text appeared only when a tool message or the end of the
  stream changed the message count. Every flush now publishes an immutable
  snapshot (measured 0.001 ms at the full transcript window).
- **Long reasoning streams could stall the app.** Every streamed thinking token
  re-rendered the whole activity panel — a full Markdown parse of the accumulated
  thinking plus every tool block, on the main thread. Thinking is now buffered to
  the same ~12 Hz cadence as text, rendered plain while streaming, and the tool
  log is cached until the message set changes.
- A run superseded by Stop or a workspace switch while its approval prompt was
  open could still execute the tool, with its side effects invisible. The run is
  re-validated immediately before execution.

### Changed
- **Workspace menu grouped by machine.** The dropdown heads each group —
  **THIS MAC**, **LM LINK**, **REMOTE** — with icons, shows live state per
  workspace (models loaded, online/offline, SSH host) and marks the active one.
- **Chats are titled and headed.** The pane bar shows the open chat's title;
  its menu is headed "Chats — <machine>" and opens with a single click. Delete
  is one entry for the current chat.
- **Decluttered command bar.** Per-pane text sizes moved to
  Settings → *Appearance*; the tools menu folded into Settings → *Tools*
  (Markdown Viewer, Skills, Shortcuts, Remote Workspace Files); the folder menu
  keeps only project switching. "Find models on the network" and "Choose
  another folder" only opened Settings — they are Settings now.
- **Dispatcher dashboard** (formerly *Router Dashboard*, ⇧⌘D). It leads with the
  dispatcher's role and live mode — Dispatch/Single, policy, mobile routing,
  wake-models and paid switches inline — then Routing today, tasks, queue,
  fleet, blacklist and cost.
- **Model-check reviews prefer a second model.** The reviewing model is now the
  largest same-endpoint alternative, or an already-loaded LM Link model; the
  primary model reviews its own calls only when no secondary is reachable
  (bounded at 45 s).
- Session history is read and decoded off the main thread; switching chats no
  longer stalls the window.
- Renderer: Metal textures are pooled instead of allocated per raster, throttle
  deferrals are coalesced (one outstanding), and rasters are serialized.
  Fonts are cached; token maps, tool ordinals and the workspace agent-context
  block are built once per run instead of per flush. The dispatcher inbox poll
  is throttled to one check per 10 s.

## v0.60.0 "Buzzwald" — 2026-12-16
### Added
- **Buzzwald.** First release of the 0.60 line. Everything below arrived after
  0.50.0; the interim 0.51.0 build was local only.
- **Mobile mode for the dispatcher (0.6.11).** `COWCAT_AI_MOBILE_MODE=1` — which the
  mobile chat client sets for every dispatcher call — or `--mobile` on `dispatch`,
  `call`, `stream`, `openai-call` and `interact`: dispatch routes for speed
  (latency-sensitive scoring, `"mobile": true` in the result), the call paths cap
  output at 700 tokens and append one terseness instruction, and `interact`
  applies both. Settings → *Treat dispatcher calls as mobile* does the same for
  every dispatcher call from this Mac; it is off by default.

### Changed
- Tool calls are hidden by default. The chat transcript shows them only when
  **Show tool calls** is on in the tool menu (existing installs keep their saved
  choice), and the mobile client hides `tool:`/`->` lines until `/tools` or
  `--tools` asks for them. Approvals still always appear.
- Mobile client 2.9.2 cuts what tool use costs the conversation. `read_file`
  returns a 200-line page with a `start_line` continuation hint instead of up to
  2,000 lines, line numbers lose their 6-column padding, `list_dir` drops byte
  sizes, and `search` stops at 100 hits. Per-tool history caps (12K read, 10K
  command, 8K search/list) and a 120K-character total ceiling bound a long
  session; the tool schemas were shortened to one line each.

### Fixed
- `--import-bionic --dry-run` reports sessions already in the workspace as
  `skipped_existing` instead of counting them as imports, so the preview matches
  what the real run would do.

## v0.50.0 — 2026-12-16
### Added
- **Workspace memory and skills reach every request.** A chat in a workspace
  that carries `.engramory-memory/MEMORY.md` now receives those standing rules
  (capped at 4 KiB, cut at a line boundary, UTF-8 safe) plus a bounded, sorted
  index of installed skills, as a system message on every turn. It is rebuilt
  per request and never written into the transcript or the session file. This is
  what lets a workflow moved in from another harness keep its conventions;
  `--agent-context-test` (12 checks, in CI) covers it.
- **Mobile chat autosizes to the terminal.** The client no longer caps at 50
  columns: it follows the terminal's real width, re-measured per line, with a
  100-column landscape fallback when a detached pty reports no size and
  `WSK_WIDTH` still able to cap it.

### Changed
- Roadmap realigned around the session-migration milestones (M0–M4); mobile
  client 2.9.1.

## v0.49.0 — 2026-12-16
### Added
- **Mobile chat (⇧⌘B).** The SSH/screen workspace chat that used to live only
  in a skill folder now ships inside the app (`Mobile/wsk.py`, client 2.9.0)
  and can be started and stopped from a pane: status, folder, model, and the
  exact SSH command to attach from a phone. Session rules live in one place —
  `--state`, `--start` and `--stop` are the only interface — so the app and the
  skill cannot disagree about what is running.
- The queue badge is read straight from `state/queue/jobs` instead of spawning
  `router.py` at every prompt (80 ms and a 54 MB process → about 2 ms).

### Fixed
- A server that drops the connection mid-answer reports "response cut off"
  instead of presenting partial text as a complete reply. A connection closed
  before the response starts prints one error line and keeps the session alive
  instead of exiting with a Python traceback.
- A saved model that is no longer on the server no longer blocks startup; the
  client falls back to the default and says so.
- The narrow two-line banner wraps instead of overflowing a 24-column terminal,
  and a malformed `WSK_WIDTH` is ignored.

## v0.48.0 — 2026-12-16
### Added
- **`web_search` tool for the chat agent.** The agent can now search the public
  web (DuckDuckGo) from a chat pane and cite titles, URLs and snippets - the
  single most requested capability. It reuses the deep-research search path
  (same parser, same request plumbing), is read-only, and follows the normal
  tool policy (Ask every time / model check / always-allow).
- **Privacy scrub completed.** Two tracked files still named a policy-excluded
  LAN device in release notes (root and dispatcher CHANGELOG entries from the
  local-inventory work); both are reworded to describe the device generically.

## v0.47.7 — 2026-12-16
### Fixed
- **Dispatcher registry reads fail with a precise message.** A missing or
  corrupt registry now reports the exact path and reason (dispatcher 0.6.10),
  and the local-inventory overlay is guarded: entries are never duplicated, a
  non-dict local provider is ignored, and overlay models already present by
  `api_model` are not listed twice.
- **The thinking pane can scroll.** Scroll events are handled for both
  precise and line-based wheels, and each pane takes keyboard focus on click
  so PageUp/PageDown/Home/End scroll it (conversation, protocol trace and
  thinking panes).
- **Less dead space at the top of windows.** Chat panes and sheets (settings,
  skills, router dashboard, setup) use tighter top padding, and the main
  window shows a small **thinking** indicator while a reply streams.
- **Errors are self-explaining.** Dispatcher failures carry the error kind,
  code, detail and a concrete hint (e.g. paid models off, provider
  unreachable); the Router Dashboard warnings are selectable and have a
  tooltip.
- **Dispatched models are told how to use the dispatcher.** In Dispatch mode
  the broker tools now appear even when the workspace is chat-only (remote
  endpoints), with a compact instruction; the previous gate silently kept
  dispatcher tools off for any non-localfolder workspace.

### Changed
- **Everything between you and the dispatcher costs fewer tokens.** The
  capability manifest the model sees every request dropped from ~4.8 KB to
  ~680 B (protocol only, no per-model catalog); tool descriptions were
  trimmed; interaction replies cap at 400/200 chars by default (up to 8000 on
  request).

### Verified
- 3 new dispatcher tests (manifest budget, missing-registry path, overlay
  dedupe) and 3 app checks (dispatcher tools are broker-only, hint is compact,
  hint names the interact tool); 103 dispatcher tests + full app sweep green.

## v0.47.6 — 2026-12-16
### Added
- **Local and LM Link models are indexed automatically.** Dispatcher **0.6.9**
  syncs `lms ls` + `lms link status` into a signature-safe overlay
  (`state/local_inventory.json`), merged into every registry read. New models
  on this Mac or a linked device (e.g. the Mac mini's `qwen3.5-4b-mlx`) appear
  in `list`, `dispatch` and `openai-call` without editing the bundled registry.
  Removal retires entries; device-policy exclusions are respected; embedding
  models are skipped. `sync-local` refreshes on demand, and `list`/`dispatch`
  throttle a refresh to once per 30 s.

### Verified
- 6 new tests (entry shape incl. privacy/class, exclusions, overlay merge,
  idempotency, retirement, CLI → list end-to-end); live sync indexed a linked
  desktop's model and skipped a policy-excluded device.

## v0.47.5 — 2026-12-16
### Changed
- **New app icon.** The purple gradient with a generic bolt is replaced by an
  amber cat on a dark tile, with a soft glow and whiskers —
  the product the app is named for, in the same amber phosphor as the UI. Drawn
  in code (`IconExport`) and rendered into the bundle's `AppIcon.icns` by
  `make_app.sh`.

### Fixed
- **Technical numbers no longer take locale grouping separators.** The new
  discovery row printed port `1234` as `1,234`; the same SwiftUI localization
  applied to request counts, tokens, percentages, queue tallies, source/worker
  counts and tool/session counts. Every such label now goes through
  `TechnicalFormat` with `Text(verbatim:)`, so ports and counts render raw
  (dates and prose remain localized).

## v0.47.4 — 2026-12-16
### Added
- **Wake local models** switch in Settings, on by default: before the
  dispatcher routes or enqueues work it now starts the LM Studio server when it
  is down and queries `/v1/models`, so local and LM Link models are visible and
  JIT-load on first use. Best-effort — an unreachable server never blocks
  dispatch; the dispatch result reports `local_wake`.
- Dispatcher **0.6.8**: `wake_local()` with a per-process cache,
  `COWCAT_AI_WAKE_LOCAL_MODELS` opt-out, and integration in `dispatch`,
  `interact`, `queue run`, and `openai-call` for `local:`/`cloud:` models.

### Verified
- 8 new dispatcher tests (enabled semantics, ready probe, server start, missing
  `lms`, disabled no-op, dispatch reporting, openai-call wake) and app checks
  for the default-on switch and env mapping; 94 dispatcher tests green.

## v0.47.3 — 2026-12-16
### Fixed
- **Streamed replies no longer lose their last chunk.** The dispatcher bridge
  dropped a final SSE line that arrived without a trailing newline, and it
  stopped reading the pipe as soon as the process exited. It now drains the
  pipe at termination, parses the unterminated last line, and serialises
  buffer access between the reader and the exit handler.
- Dispatcher **0.6.7**: a failed `kqueue` setup in the queue watcher leaked the
  watched directory's file descriptor; ownership is now handed over only after
  setup succeeds.

### Verified
- New `--stream-tail-test` (stub router emits an unterminated SSE line) wired
  into CI; new kqueue-failure fd test; 86 dispatcher tests and the full app
  self-test sweep green.

## v0.47.2 — 2026-12-16
### Fixed
- Dispatcher **0.6.6**: the idle queue runner waits on the jobs directory
  (kqueue) instead of polling every 0.5 s, waking immediately on a submit.
- Dispatcher **0.6.6**: queue workers now run with a whitelisted environment —
  the router's own settings and provider overrides, nothing else (no unrelated
  tokens or proxy variables).
- Dispatcher **0.6.6**: queue workers are stopped when the runner receives
  SIGTERM/SIGINT, and a worker orphaned by a crashed runner is reaped on the
  next start (verified by its command line) before the job is requeued.
- A discovered endpoint that is already a workspace resolves to it instead of
  creating a duplicate on a double-click.

## v0.47.1 — 2026-12-16
### Fixed
- Dispatcher **0.6.5**: quota reservations settle exactly once. A late provider
  success after stale-reservation reconciliation no longer double-counts
  usage, and a late failure no longer releases a slot that an ambiguous
  outcome deliberately kept counted.
- Dispatcher **0.6.5**: state saves fsync the containing directory after the
  atomic rename, so a power loss cannot leave a renamed file unlinked on APFS.

## v0.47.0 — 2026-12-16
### Added
- **Network model discovery.** Settings → Workspaces → *Find models on the
  network* scans this Mac and the private LAN on the standard ports of common
  OpenAI-compatible servers: LM Studio (1234), Ollama (11434), llama.cpp
  (8080), vLLM (8000), text-generation-webui (5000), KoboldCpp (5001), Jan
  (1337). A server qualifies when `/v1/models` returns at least one model.
- **Use** turns a discovered endpoint into a trusted remote workspace and
  switches to it; endpoints already configured as workspaces are hidden.
- The workspace menu gains *Find models on the network...*, which opens
  Settings at the discovery section.

### Changed
- **LM Studio is no longer required to start cowcat.ai.** The first-launch modal
  now covers only an incomplete app bundle (missing router). Offline status is
  source-neutral: "no model server - find one in Settings" and "endpoint
  unreachable - check the address in Settings".
- LM Link peers require **llmster**, detected through `lms` and never bundled;
  the discovery section states the install commands when it is absent.
- Deep Research uses the shared discovery engine for its LAN scan (port 1234,
  unchanged results).

### Verified
- New `--discovery-test` (22 checks: ports, kind labels, URL normalization,
  de-duplication, scan gating, setup gating, offline wording, trust
  persistence) wired into CI; live LAN probe through `--research-models`
  returned 5 model ids.

## v0.46.0 — 2026-12-16
### Changed
- **Code rename completed.** The Swift package, module and executable are now
  `cowcat.ai` (formerly `pre-rename`): `Sources/CowcatAI/`, `.build/*/cowcat.ai`,
  bundle executable name. Persisted data keeps its historical names on purpose:
  UserDefaults keys (`pre-rename*`), the legacy Keychain service, and the
  `.pre-rename` / `.pre-rename` project session folders.
- Environment overrides renamed with legacy fallbacks kept working:
  `COWCAT_AI_WORKSPACE`, `COWCAT_AI_BASE_URL`, `COWCAT_AI_SHELL_TIMEOUT`,
  `COWCAT_AI_DISABLE_LAN_SCAN`, `COWCAT_AI_ENABLE_MANAGED_RESEARCH`,
  `COWCAT_AI_OPENAI_RESEARCH_MODEL` (old `PRE_RENAME_*` / `PRE_RENAME_*`).

### Fixed
- Workspace resolution no longer creates a stray `~/Documents/pre-rename`
  folder; the Metal pipeline archive and crash logs now live under
  `Application Support/cowcat.ai` and `Library/Logs/cowcat.ai`.

## v0.45.1 — 2026-12-16
### Fixed
- **Keychain prompts after every rebuild are gone.** The Gemini key is owned by
  the dispatcher (`router.py key set`, a 0600 config outside the bundle); the
  app asks it for status and never reads the secret itself. An existing
  Keychain item is imported once with an explanation, then deleted. Settings
  also offers "Import from Keychain" if you chose "Not Now".
- **The app and the dispatcher agree on one support folder**
  (`Application Support/cowcat.ai`). The dispatcher had kept writing to
  `pre-rename`, splitting the ledger/queue and silently resetting the Gemini
  quota counters after the rename. The old folder is merged once — missing
  files only — and archived.
- `Keychain.save` no longer reports success when the write failed, and the
  config-key migration can no longer blank the key when the Keychain write
  fails first.
- A non-empty reply cut off at the token limit is marked `truncated` in the
  dispatcher result instead of passing as a complete answer.
- The bundled Python no longer writes `__pycache__` into the app bundle at
  runtime (`-B` + `PYTHONDONTWRITEBYTECODE`), which had been invalidating the
  code signature and the notarization seal after the first dispatch call.

## v0.45.0 — 2026-12-16
### Changed (UI)
- Removed the thinking capsule above the panes, the toolbar spinner and the
  toolbar activity badge while a reply streams. Activity is now a single ASCII
  banner (the Borg cat) stretched across the top of the conversation column,
  one column wide, with no label.
- The CONVERSATION tag is gone; the pane content speaks for itself.

### Changed (renderer: viewport rasterisation, completing the deferred item)
- The transcript texture now covers only the visible window instead of the
  whole transcript. CoreText lays out the document once to learn its height,
  then a frame is built for the visible slice and drawn into a
  viewport-sized texture; scrolling re-rasters at the new offset.
- Why: the old path rasterised and uploaded up to 2440x8192 px (~80 MB) per
  flush, twelve times a second.

Measured on the M5 (idle 0.1%):

| State | 0.40.7 | 0.45.0 |
| --- | --- | --- |
| Streaming a long answer | 5.0% | **1.1%** |
| Typing, 40 chars | 4.0% | 4.0% |
| Idle | 0.1% | 0.1% |

### QA
- 8 selftests green (selftest, ui, ws-switch, model-server, dispatcher-log,
  always-allow, model-selection, device-policy) including the render probes;
  live checks: bottom render, scroll up/down (windowed re-raster), streaming
  banner, badge suppression, and a long streamed answer at 1.1% CPU.
## v0.40.7 — 2026-12-16
### Changed (measured CPU pass: three fixes)
Measured on the M5 with a clean method (window coordinates from CGWindow, ps
sampling, idle baseline 0.1%):

| State | Before | After |
| --- | --- | --- |
| Typing, 40 chars | 10.5% | **4.0%** |
| Typing, empty session | 11.4% | 4.0% |
| Streaming a long answer | 9.3% | **5.0%** |
| Idle | 0.1% | 0.1% |

- The composer text moved to its own observable object and its own view: a
  keystroke used to invalidate the whole pane (transcript views, status strip,
  meters). Only the input row re-renders now.
- The Metal view no longer draws continuously while streaming (120 fps loop for
  text that changes 12 times a second). Drawing is on demand: a newly published
  texture, a scroll, or a resize.
- `MetalView` skips re-feeding the transcript when SwiftUI republishes the same
  attributed string (pointer identity), removing a digest + rebuild check per
  keystroke.

### Known next step (measured, not speculative)
Each flush rasterises and uploads the full texture: at 25k characters the
texture is clamped to 2440x8192 px - about **80 MB per flush**, 12 flushes a
second. That is the bulk of the remaining 5%. The fix is viewport-windowed
rasterisation (render only the visible slice plus margin, re-render on scroll),
which is a renderer change with its own risk; it is the next optimisation to
schedule.
## v0.40.6 — 2026-12-16
### Changed (renderer: the deferred optimisation)
- Transcript rasterisation moved off the main thread. CoreText layout plus the
  Metal texture upload now run on a dedicated `cowcat.ai.Raster` queue; the
  previous texture keeps drawing until the new one is ready, superseded rasters
  are dropped by generation, and offscreen/self-test renders stay synchronous
  and deterministic.
- Why it mattered: the texture is rebuilt for every streamed flush, so the main
  thread was doing CoreText work while the UI needed to respond. Measured with a
  long answer streaming: typing 40 characters now completes in 0.77 s at ~10%
  CPU (idle typing is 0.74 s) - previously the same burst contended with the
  raster path.
### Notes
- With this, all three review items from the 0.40.5 pass are in place
  (arithmetic token budgeting, background+atomic session writes were already
  there, background rasterisation).
## v0.40.5 — 2026-12-16
### Changed (speed and efficiency pass, reviewed by gemini-3.1-flash-lite)
- Transcript budgeting no longer runs the BPE tokenizer at all: per-message
  estimates are arithmetic (~4 chars/token) memoised by message id, so a 5k
  message rebuild costs a dictionary lookup per message instead of tokenizing
  ~1.4M characters on the main actor. Cold launch to a laid-out window on the
  5,247-message session: 0.7 s.
- Streaming flushes coalesce at 12 Hz instead of 20 Hz: the transcript texture
  is CoreText-rasterised on the main thread, and 20 Hz was pure waste for text.
- The model-server sheet caches its lms reads for 10 s; opening it repeatedly no
  longer shells out to lms three times each time. The Refresh button forces a
  real read.

Deferred (recorded for a later pass): moving rasterisation to a background
queue with a tile cache (the reviewer's top suggestion; higher risk in the
render path), and incremental session persistence (already background + atomic,
so the gain is small).
## v0.40.4 — 2026-12-16
### Fixed
- **Typing lag.** The composer's context meter recomputed a BPE token estimate
  over every message on each keystroke; with a 5,245-message session that pinned
  a CPU core (measured 93-100% during 40 keystrokes). The message total is now
  cached and refreshed with the transcript, and the in-progress text uses a
  cheap characters/4 estimate: measured 2-19% for the same keystrokes, then
  idle. The meter itself is unchanged (ctx 1,366,461 on the same session).
## v0.40.3 — 2026-12-16
### Changed
- Verification pass on the 0.40.2 UI work: the last 9 pt icon (tool-policy menu
  marker) now uses the micro token and a filled checkmark icon; every icon-only
  control verified to expose an AXDescription to VoiceOver ("Deep Research
  (Shift+Cmd+R)", "Settings", "Send", ...).
## v0.40.2 — 2026-12-16
### Changed (UI cleanliness and accessibility pass)
- One type scale for the chrome (`AppTheme.Text`: micro 10, label 11, body 12,
  heading 13, title 16, monospaced) replaces the ad-hoc 9/10/11 pt sizes that
  were used 148 times across the views.
- Contrast floor: informational text never drops below ~0.62 white
  (`AppTheme.textPrimary/Secondary/Tertiary`); the old 0.4-0.55 values failed
  comfortable-contrast reading on the near-black background.
- Minimum 28 pt hit targets for icon controls (`AppTheme.hitTarget`), with
  `contentShape` retained; icon-only buttons gained the accessibility labels
  they were missing, and the pulsing dots are marked decorative.
- Reduce Motion is honoured: the focus ring, the split-handle reveal and the
  approval overlay no longer animate when the system setting is on.
- The status strip stops repeating the badge ("Connecting" + "connecting..."),
  and the model picker says "loading models..." or "choose a model" instead of
  the bare word "model".
### Review
- Plan reviewed by gemini-3.1-flash-lite (type scale, a11y API choices, layout
  fragilities); points taken: token scale, contrast floor, 28pt targets,
  labels, reduce-motion.
## v0.40.1 — 2026-12-16
### Added
- Screenshots in the README: conversation + activity panes, Settings, Local
  Model Server, Router Dashboard, Skills - captured from a throwaway demo
  workspace with home paths and device names removed.
- Standard Cmd-, shortcut for Settings (File > Settings...).

### Fixed
- Device policy was read from the pre-rename directory
  (`Application Support/pre-rename`), so exclusions and paired peers were
  silently ignored after the rename; the path now follows cowcat.ai and migrates
  the legacy file once.
- Router dashboard header no longer wraps mid-word ("Paid mod-els", vertical
  "Protocol") at narrow widths: two rows, single-line labels.
- Model Server footer shows the binary name ("lms") with the full path in the
  tooltip; Skills detail shows `~/...` instead of the home directory - home
  paths never appear on screen.
## v0.40.0 — 2026-12-15 (release)
### Changed
- **Project renamed to cowcat.ai.** "cowcat.ai" sat too close to LM Studio's
  "Bionic" mark; cowcat.ai carries the same idea (stoking the models you already
  run) without the trademark risk. New bundle identity
  `ai.cowcat.app`, display name "cowcat.ai", app bundle `cowcat.ai.app`,
  README/GUIDE/roadmap/notices updated.
- Data carries over automatically: the support directory moves from
  `Application Support/cowcat.ai` to `.../cowcat.ai`, every preference key is
  copied from the previous defaults domains, and the Keychain item keeps its
  original service name so the Gemini key survives.
- Internal identifiers deliberately keep the old codename - SwiftPM target,
  binary name, preference keys, environment variables, Keychain service - so
  upgrades in place cannot strand state. The repository path is unchanged.
### Fixed
- Restored huge sessions (5k+ messages) left both transcript panes blank for
  tens of seconds because token estimation ran the BPE tokenizer over megabytes
  on the main thread. Estimates are now bounded per message (head of the text
  plus a 4-chars/token extrapolation), so long histories open immediately.
- A legacy window frame restored off-screen is now detected and re-centred.
## v0.39.2 — 2026-12-15
### Fixed (GUI verification pass)
- The window could come up collapsed to ~150 pt (macOS tiling/state restore),
  leaving the split panes unusable. A 980x640 content floor is enforced and a
  collapsed window is repaired to 1220x810 at launch; the stale tiled frame was
  cleared.
- Dispatcher pane showed overlapping text: a leftover "THINKING - TOOLS"
  overlay from the pre-split layout was still pinned over the right column, and
  the SwiftUI pane labels collided with the Metal text. Overlay removed; pane
  headers now render inside each transcript ("-- DISPATCHER --" amber,
  "-- THINKING + TOOLS --" green) so they cannot overlap.
- The right panes stayed blank on an empty session because the empty-message
  path skipped the rebuild; it now rebuilds both.
- Metal panes clip to their bounds and re-lay out when SwiftUI resizes them
  (window restore, split drags), so a stale texture cannot bleed.
- Transcripts are top-anchored instead of vertically centred, so headers and
  first lines sit where the eye expects; render probe renamed to
  ink_top_anchored.
- The hover divider's 18 pt handle was clipped to 10 pt by the call site.
### Verified
- Screenshot pass at 1220x810 on the live app: labels, empty states and
  header colours correct; 12 selftests green.
## v0.39.1 — 2026-12-15
### Added
- Pinned, readable headers on both right-hand panes: "DISPATCHER" above the
  protocol trace and "THINKING + TOOLS" above the activity pane. 11 pt
  monospaced amber on the elevated surface, outside the scrolling Metal text so
  each pane is always identifiable.
## v0.39.0 — 2026-12-15
### Added
- The right-hand pane is split in half horizontally. The upper half shows
  dispatcher communications as a compact protocol trace - one line per
  exchange: `> submit q1 @gemini-3.1-flash-lite queued`,
  `< q1 succeeded 412c`, `* jobs 2` - bounded to the last 60 exchanges. The
  lower half keeps thinking and full tool output.
- New --dispatcher-log-test (wired into CI; the release gate enforces it)
  covers submit, result, jobs and non-dispatcher filtering.
## v0.38.1 — 2026-12-15
### Fixed
- Keychain access prompts flooded the app because every dispatcher call shelled
  out to `security`, and ad-hoc rebuilds changed the app identity that "Always
  Allow" binds to. Now:
  - the app reads the key once per launch and caches it in memory;
  - the item is written through `security add-generic-password -A`, which
    allows any application, so neither rebuilds nor helper processes re-prompt;
  - the dispatcher's own Keychain lookup is opt-in
    (`MODEL_ROUTER_KEYCHAIN=1`); the app supplies the key via environment.
- The existing item was re-written with the permissive ACL, so prompts stop
  immediately without waiting for a rebuild.
## v0.38.0 — 2026-12-15
### Changed
- Default colour scheme is now amber phosphor (#FFB000) on very dark grey
  (#0B0B0A), replacing the cyan accents and pure-black surfaces everywhere in
  the chrome: focus rings, tints, progress spinners, status text, the thinking
  capsule, the Borg-cat indicator and separators. The transcript panes keep
  their amber (conversation) and green (activity) phosphor.
- Selections are shown by highlight instead of marker characters: the active
  workspace row in Settings is highlighted, the model/project menus use a
  filled checkmark icon, and the old "  [x]" text markers are gone.
### Verified
- Selftest background probe updated from pure-black to dark fraction (0.965).
## v0.37.1 — 2026-12-15
### Changed
- Thinking indicators are terse: the top slot shows only a small "thinking"
  capsule (the full status text is no longer duplicated there).
- The user-region indicator (input bar) is now an ASCII tuxedo cat head with a
  Borg ocular implant, shown while a reply streams:

      /\_/\
     (o+ o )=
      > ^ <

- The status strip stops repeating the status text during streaming (the badge
  and the cat already say it) and still shows errors and idle states.

## v0.37.0 — 2026-12-15
### Added
- docs/DELEGATION-PROTOCOL.md: how agents spawn processes in their workspace
  (sandboxed cwd, 30 s default, group kill), delegate without blocking, and
  talk to the dispatcher through a compact control dialogue. Available only
  when the pane is in Dispatch mode.
- Batch delegation: dispatcher_interact accepts tasks[] (up to 8 subtasks in
  one call) and dispatcher_result accepts ids[] to poll many jobs at once,
  omitting finished ones unless include_done is set.
- Prompt hard cap (6,000 chars, marker added) so a pasted file cannot blow the
  token budget; poll replies cap at 800 chars (batch 400) with reply_chars and
  truncated flags; job event logs are opt-in.

### Changed
- The dispatch usage hint was rewritten to the lean v2 protocol (roughly half
  its former length, since it is paid for on every request).

### Verified
- Protocol tuned over two review passes with three models (flash-lite,
  Qwen3-14B, Qwen4-35B-abliterated); adopted and rejected suggestions recorded
  in the document.

## v0.36.1 — 2026-12-15
### Fixed (external compliance audit findings)
- Every build now ships the license texts inside the app bundle
  (`Contents/Resources/legal/`: GPL-2.0, third-party notices, Python PSF-2.0
  text). The bundled CPython previously shipped without its license, which the
  audit models flagged as the top defect.
- docs/licenses/PYTHON-3.12.txt added; THIRD-PARTY.md documents source
  availability, the shipped texts, a trademark note for the "Bionic" name, and
  the warranty disclaimer. README states the GPL source obligation and links
  the notices.
- THIRD-PARTY.md records the python-build-standalone release and upstream CPython
  source locations (audit recommendation for the source offer); README states
  the non-affiliation disclaimer for the LM Studio / Bionic trademarks.
- Dispatcher registry: peer model ids exposed to the OpenAI-compatible API now
  keep their publisher directory (`nvidia/nemotron-3.5-super-vl`,
  `google/gemma-4-e4b`), fixing queue calls that failed with
  `model_not_found`.

## v0.36.0 — 2026-12-15
### Changed
- License changed from MIT to **GPL-2.0-only** as directed. LICENSE now carries
  the full GNU GPL v2 text; README and GUIDE point at it.
- Added docs/THIRD-PARTY.md: the bundled CPython 3.12 runtime and its statically
  linked components, the separately-invoked LM Studio/`lms` and Gemini API,
  the optional Atkinson Hyperlegible Mono font (referenced by name, not
  bundled), and the Bionic interoperability scope.
### Verified
- Provenance audit for this release: no third-party copyright headers, no
  Swift package dependencies, dispatcher uses only the Python standard library,
  only Apple SDK imports, no vendored files/fonts/binaries in history, and no
  LM Studio or Bionic SDK identifiers in the sources.

## v0.35.1 — 2026-12-15
### Added
- "Always allow <tool>" on the approval card: approves the current call and
  remembers the tool, so it never prompts again - including the very call that
  showed the prompt.
- Settings lists the always-allowed tools with a Revoke button.

### Fixed
- Always-allow decisions persist in UserDefaults (verified across a fresh
  preferences instance) and are consulted before prompting.
- resolveApproval now clears the pending card even when no continuation is
  attached, so a stale card can never block later approvals.

## v0.35.0 — 2026-12-15
### Added
- Drag and drop files onto the prompt: dropped paths are inserted (quoted when
  needed) so the agent can read them - a request from the Bionic launch thread.
- Context estimate in the input bar ("ctx 3.4k"), showing the approximate
  prompt size of the next request using the existing tokenizer.
- docs/ROADMAP.md now lists every capability requested in public discussion
  that is still missing (local web search, Telegram/Discord bridge, phone
  companion, scheduled jobs) and the ones deliberately not planned.

## v0.34.1 — 2026-12-15
### Added
- Release gate: scripts/release_check.sh (also a CI step) fails a release when
  a registered selftest is not run by CI, when CI runs a flag the app no longer
  registers, when DispatcherCoreInfo.version disagrees with Dispatcher/VERSION,
  or when CHANGELOG lacks an entry for the current VERSION. Network/live flags
  are excluded through an explicit allowlist in the script.
- docs/RELEASING.md documents the checklist so CI updates travel with every
  release.

## v0.34.0 — 2026-12-15 (release candidate)
### Added
- Split chat pane: conversation with tool notices (amber) beside streamed
  thinking and full tool output (green); independently scrolling, hover-reveal
  divider, per-pane font sizes (L/R, 10-32 pt, persisted).
- Terminal emulation in the renderer: ANSI SGR colours (16/256/24-bit) are
  honoured, other escapes stripped, blinking block cursor while streaming.
- Cross-pane tool trace: matched [n] badges plus banner and end rules.
- Session deletion, LM Link model load/unload with load options
  (context/GPU/TTL), preferred-device picker, LM Studio server auto-start with
  one retry, stream stall watchdog, dispatcher failover.
- Bundled CPython 3.12 runtime inside the app; no Python or Xcode tools needed.
- First-launch environment check naming missing prerequisites (Reinstall /
  Recheck / Continue anyway).
- Gemini API key stored in the login Keychain (Settings Save/Clear), with
  automatic migration of keys previously written to config.json. The app hands
  the key to the dispatcher via environment; nothing is written to disk.
- Tool approval is now a modal overlay (no layout shift); thinking indicator
  sits in a fixed slot above the panes.
- Primary interaction model always chosen by the user; Dispatch mode adds
  parallel delegation tools, never swaps the model.

### Security
- Release-candidate hardening: 0700 support/dispatcher directories, 0600 queue
  bodies/locks/logs with repair for legacy files, sanitized workspace ids,
  secrets and PII scans clean (key never committed, absent from the bundle),
  crash logs contain no prompt content, no listening ports or idle egress.

### QA
- 13 app selftests and 63 dispatcher tests green, including server-launcher,
  dispatch-catalog, folder-switch and render probes (margins, orientation,
  centering, scroll anchor).
- Model-pool review of security-critical paths included; findings triaged.

## v0.28.2 — 2026-12-15
### Added
- Model-registry refresh for the dispatcher, available to the active model as
  the `dispatcher_refresh_registry` tool and from the CLI
  (`refresh --update-registry`). It reconciles `Dispatcher/registry.json` with
  the live Gemini catalog: newly served models are added with sensible
  defaults, models the API no longer serves are retired into a `retired` list,
  and `--probe` confirms access with one minimal live call per model. With
  `--assist-model auto` a working free model classifies new entries; its reply
  is strictly validated and only fills whitelisted fields, so a bad model
  response can never corrupt the registry. The tool is meant for occasional,
  user-prompted use ("refresh your models"), not every turn.
### Changed
- Registry synced with the live catalog: removed `gemini-2.5-flash`,
  `gemini-2.5-pro` (retired upstream) and `gemini-3.8-flash-lite` (no longer
  served); added the current flash family (`gemini-3-flash-preview`,
  `gemini-3.5-flash`, `gemini-3.5-flash-lite`, `gemini-3.6-flash`) and
  dispatcher version 0.4.1.

## v0.28.1 — 2026-12-15
### Changed
- Cleanup after vendoring: removed four unused `DispatcherClient` wrappers
  (`capabilities`, `hasGeminiKey`, `logUsage`, `queueSubmit` — superseded by
  `capabilitiesPrompt`, `RouterClient.isAvailable`, `logUsageSync` and the
  `dispatcher_*` tools), and dropped the now-dead first-run migration source
  pointing at the retired `~/Documents/pre-rename-dispatcher-core` checkout.
### Removed
- Stale installers `cowcat.ai-0.27.0/0.27.1-macOS-arm64.dmg` and the build
  directory, which still held object files for the deleted Swift package.

## v0.28.0 — 2026-12-15
### Changed
- **The dispatcher is now part of this repository.** `Dispatcher/` holds the
  Python core (`router.py`, `registry.json`, `SKILL.md`, docs, tests) and
  `Sources/CowcatAI/DispatcherClient.swift` is the Swift bridge compiled
  straight into the app. The `CowcatAIDispatcherCore` SwiftPM package, the
  sibling `../pre-rename-dispatcher-core` checkout and its GitHub repo are gone.
- `scripts/make_app.sh` copies the dispatcher into
  `cowcat.ai.app/Contents/Resources/Dispatcher/`, and script resolution prefers
  the bundle, so a shipped app is self-contained: it keeps working with no skill
  folder installed and no source checkout on disk. Verified by hiding
  `~/.lmstudio/skills/model-router` and re-running the suite and a live dispatch.
- Runtime state and the API key moved out of the bundle to
  `~/Library/Application Support/cowcat.ai/dispatcher/` (`config.json` mode
  600, `state/`), because bundle contents are replaced on upgrade and must never
  hold a secret. `MODEL_ROUTER_HOME` overrides the location; state and keys are
  adopted automatically from a legacy skill copy or the old checkout on first
  run. A checkout keeps state beside the script as before.
- CI no longer clones the dispatcher from another repository; it runs the
  bundled Python suite (`Dispatcher/tests`, 35 tests) and builds from one tree.
- `docs/API.md`, `Dispatcher/README.md`, and the in-app provider hint updated to
  the new layout.
### Fixed
- The first-run state migrator used helpers defined later in `router.py` and
  crashed on launch from a bundle; it is now stdlib-only and runs at import.
### Added
- Self-test now asserts the bundled `Dispatcher/VERSION` matches
  `DispatcherCoreInfo.version` and that a bundled app resolves `router.py` from
  its own Resources, so the two cannot silently drift.

## v0.27.3 — 2026-12-15
### Added
- **Native dispatcher tools.** Models get the dispatcher as first-class tools
  instead of a shell command or a skill file: `dispatcher_interact` hands work
  off and returns an interaction id immediately, `dispatcher_result` and
  `dispatcher_updates` read it back, `dispatcher_jobs` lists what is in flight,
  `dispatcher_inbox` collects completions, `dispatcher_cancel` stops a job.
  The model keeps working while the dispatcher runs the job elsewhere.
- Completion notifications are injected at the start of the next turn, so a
  model that dispatched work is told when it finished instead of having to
  remember to poll. The dispatcher usage hint ships with the tool specs.
- `--dispatcher-ping` headless check: submit → follow progress → collect result
  → confirm inbox notification, with no model in the loop.
### Changed
- Dispatcher core updated to v0.4.0: the queue records observed outcomes
  automatically and routing uses them (decayed success, empty/truncation rate,
  p95 latency, queue load), with an exploration bonus for new models. Selection
  stays deterministic — no model ranks other models.
### Fixed
- Dispatcher calls made with `--json` are now accepted by `interact`; the Swift
  client always sent that flag, so the async broker was unreachable from the
  app before this release.
- Dispatcher tools are auto-approved: they are broker calls governed by the
  dispatcher's own quota and billing gates, and a single job can be polled many
  times, so prompting per call would make the queue unusable.

## v0.27.2 — 2026-12-15
### Changed
- Dispatcher core updated to v0.3.0: async `interact` broker, universal
  OpenAI-compatible LM Studio cloud/local execution, durable job events,
  progress watch/update endpoints, and completion inbox notifications.
- Dispatcher core updated to v0.3.1: a completion that stops at
  `max_output_tokens` during reasoning no longer reports an empty reply as
  success. Empty content fails retryably (`empty_reply`/`truncated`) so the
  queue rotates to a fallback model, and the LM Studio adapter first re-issues
  with a wider token budget. Queue results also report `finish_reason`, and
  `interact` returns `status` alongside `state`.
- App rebuilt against dispatcher v0.3.1.

## v0.27.1 — 2026-12-15
### Fixed
- GitHub Actions now checks out the pinned dispatcher-core dependency before
  building, so CI no longer fails when the separate package is absent.

## v0.27.0 — 2026-12-15
### Added
- Single / Dispatch switch in the chat toolbar: dispatcher control is now
  visible and toggleable where the model is picked (policy still lives in the
  dispatcher dashboard).
- LM Studio cloud models (`cloud:` ids) get their own picker section when the
  local server offers them; Gemini free tier remains a separate section.
### Fixed
- LM Link device discovery no longer busy-waits 3 s and kills the CLI before
  reading its output — discovery uses the async process runner with drained
  pipes and a 12 s budget, so linked devices appear reliably.
- Switching to a linked device now scopes the model menu to that device's own
  loaded models (with a cached fallback) and selects one of them, instead of
  showing the aggregated list and silently keeping a This-Mac model selected.
- Workspace switching and device refreshes now invalidate the app shell, so the
  toolbar label and checkmark no longer stay on the previously selected device.
- Model catalog unions the `/v1/models` endpoint with the full `lms ls`
  inventory, so downloaded models no longer vanish from the picker.
- The Gemini cloud section survives transient router failures by serving the
  last successful listing instead of disappearing (known limitation: no stale
  indicator yet).
### Changed
- `LMSModelSources` now carries per-device loaded models from link status;
  new selftests cover device scoping, cached fallback, and cloud-id
  classification.

## v0.26.1 — 2026-12-15
### Changed
- Dispatcher core updated to v0.2.1 with Commodore session fixes: dispatch
  execution/callable markers, `--callable-only`, high-complexity capability
  floors and free-tier warnings, task-class-scoped feedback/quality, and
  `log --session` usage estimation.
- App rebuilt against the updated dispatcher package.

## v0.26.0 — 2026-12-15
### Added
- Dispatcher protocol selector (Single model vs Dispatcher) with persisted policy
  picker: balanced, fastest, cheapest, best_quality, private, high_stakes.
- Dispatcher capability manifest injection into chat system context and every
  Deep Research Lead/Worker/Verifier prompt while dispatcher mode is active.
- Router Dashboard request queue: counts, recent jobs, attempts, cancellation
  and retry controls backed by dispatcher queue state.
- `--router-capabilities` diagnostic.
### Changed
- Dispatcher core updated to v0.2.0 with capability/policy routing, Bayesian
  priors, circuit breakers, durable multithreaded queue, fallback model rotation,
  and richer dispatch decision logs.
- Chat and Deep Research override model/role choice through the dispatcher when
  the Dispatcher protocol is selected.

## v0.25.0 — 2026-12-14
### Added
- Bottom status strip always shows both version numbers: the app version and
  the linked dispatcher core version (`DispatcherCoreInfo`).
- HTTPS milestone M1: `EndpointSchemeResolver` (host-class-aware scheme
  resolution, RFC1918/IPv6/`.local` support) with self-test coverage; TLS 1.2
  floor for outbound sessions.
- HTTPS milestone M2: scheme-less endpoints resolve before saving (https for
  public hosts, http for loopback/private), live "saves as" preview in
  Settings → Workspaces, and actionable https hints on transport failures
  against plaintext public endpoints.
### Changed
- Dispatcher core split into its own repository and consumed as a local Swift
  package; versioned independently (dispatcher v0.1.0).

## v0.24.0 — 2026-12-14
### Added
- Per-pane tool execution control: Automatic, Ask every time, or Model check.
  Model check reviews each proposed call with the selected LM Studio model and
  falls back to user approval when the review denies or cannot be parsed.
- Show/hide tool calls toggle. Hidden tool activity remains in session history
  and model context.
- Deep Research workspace with a primary research agent, bounded parallel
  workers, editable plan approval, workspace/web retrieval, source ledger,
  citation audit, durable checkpoints/resume, activity timeline, cited reports,
  and follow-up questions.
- Automatic research-model discovery across local LM Studio, LM Link,
  configured REST endpoints, and private-LAN LM Studio servers.
- Ability-based Auto assignment for Lead, Workers, and Verifier, with
  user-changeable selectors for every role.
- User-defined research worker count from 1–8.
- Explicit paid-model enablement and a per-project approximate paid-token cap.
- Optional managed Gemini and OpenAI Deep Research adapters behind both the
  in-app paid toggle and an environment opt-in.
- A 24-case research benchmark dataset and structural quality evaluator.
- Router Dashboard (⇧⌘D): cross-workspace quota, open tasks, blacklist management,
  and actual/notional cost from the router's JSON contract.
- Independent two-model paid-approval poll in the research sheet; approved topics
  are recorded through the router's `decision` gate.
- Dispatch-driven research role selection: Create Plan asks the router for a
  primary/fallback chain before falling back to the local ability score.
- Private research leases mirrored to the router (`announce --private`), giving
  cross-workspace visibility without sharing task text.
- Router diagnostics: `--router-models`, `--router-call`, and `--router-http`.
- Dispatcher control mode: a persisted **Dispatcher controls routing** switch
  with policy selection overrides chat model choice and Deep Research
  Lead/Worker/Verifier assignment. The dispatcher capability manifest is
  injected into chat and research context when this mode is active.
- Router Dashboard request queue: counts, recent jobs, attempts, results, and
  cancel/retry controls backed by the dispatcher’s durable queue.
- Dispatcher capability manifest (`capabilities --prompt`) injected into chat
  system context and every Deep Research role prompt when dispatcher control is
  active; includes policies, model capabilities, limits, and queue state.
### Changed
- Gemini chat and research now run through the `model-router` skill via a new
  `RouterClient`: quota reservations, the paid gate, idempotency, cost
  accounting, and the shared cross-workspace ledger apply to the app. Swift no
  longer handles the Gemini key on those paths.
- `RouterClient` now lives in the linked **CowcatAIDispatcherCore** local
  Swift package (`../pre-rename-dispatcher-core`), keeping the dispatcher and
  app code in separate workspaces.
- Gemini model discovery comes from `router.py list --json`; the hard-coded
  free/paid lists and the JSON config-key read were removed from the chat path.
- LM Studio streams request a final usage chunk and log real input/output tokens
  to the router ledger instead of relying only on local estimates.
- Gemini tool-result turns are preserved as text instead of being silently
  dropped from the request body.
- Managed Gemini Deep Research now uses the router's narrow `http` proxy; Swift no
  longer reads the Gemini key anywhere.
- Streamed Gemini requests settle as `unknown` when the app cancels the stream,
  instead of leaving a pending reservation.
- Model execution defaults to Ask every time when no prior preference exists.
- Tool approval cards show the model-check denial or failure reason.
- Research tasks use explicit reasoning-depth and research-depth controls;
  provider-native hidden reasoning is never fabricated or exposed.
### Security
- SSH write containment now canonicalizes and re-validates every step (nearest
  existing ancestor, post-mkdir parent, and the leaf), so an intermediate
  symlink inside the workspace can no longer direct a write outside the root.
  Only newly created files are forced to mode 0600; overwrites preserve modes.
- SSH reads respect the requested cap: output capture is bounded by the read
  limit (capped at 16 MiB) and oversized files raise an explicit error instead of
  being silently truncated. A 1.5 MB file now returns in full.
- `run_shell` no longer hangs past its timeout when a background grandchild holds
  the output pipe: descendants are reaped and the read end is force-closed on
  both normal exit and timeout.
- Per-project paid-token limits are hard caps. Paid calls reserve input plus a
  conservative output allowance atomically before execution (and send that as the
  provider max-output limit), worker batches are reserved up front, and managed
  Deep Research enforces the cap live while polling.
- Discovered LAN/REST model endpoints require explicit user trust before they can
  be auto-assigned or receive workspace content; untrusted endpoints stay visible
  but unusable.
- Research web fetches block loopback, private, link-local, carrier-grade-NAT,
  and cloud-metadata addresses (IPv4 + IPv6) and cap redirects at five hops with
  per-hop re-validation.
- Session, research, and crash files are created with mode 0600 from the start.
### Fixed
- `removeWorkspace` accepts both `remote-` and `ssh-` workspace ids so every saved
  custom workspace can be removed.
- Release builds use `-O` instead of `-Ounchecked`, keeping bounds/overflow checks
  on in optimized binaries.
- Verification and synthesis prompts repeat the untrusted-content boundary so
  embedded directives in findings or sources cannot alter tool policy.
- Tool approval is default-deny: Deny stays on Esc and Approve has no keyboard
  shortcut, so a stray Return while typing can never approve a call.

## v0.23.1 — 2026-12-14
### Fixed
- Port numbers and technical counts no longer use locale grouping separators;
  the local server now displays `1234`, not `1,234`.
- Chat pane controls are docked above and below the transcript instead of
  overlaying it, so toolbars cannot cover messages in regular or split views.
### Changed
- Model Server, Skills, Markdown Viewer, Remote Workspace, and Settings use a
  shared title treatment and aligned header spacing.
- Icon-only toolbar actions have consistent hit targets and accessibility labels.
- Model Server errors now offer inline Copy and Retry actions.
- The server status card stays visible while the model list scrolls, and the
  sheet shows a loading state instead of a transient empty inventory.
- Long model names and status text compress cleanly in narrow panes.
- The top bar groups Markdown, Skills, remote files, and shortcut help under a
  single Tools menu.
- Split panes now have a visible draggable divider, double-click equalization,
  and a cyan focus border on the active pane.
- Chat status uses explicit Ready, Connecting, Thinking, Tool, Approval, Error,
  and Offline badges.
- Native window chrome uses an elevated dark surface while the transcript
  canvas stays pure black.
- Added a Keyboard Shortcuts reference sheet.

## v0.23.0 — 2026-12-14
### Added
- Local Model Server panel (toolbar server button or ⇧⌘L), backed by the
  installed `lms` CLI: start/stop the server, inspect loaded models, load a
  downloaded local LLM, and unload local models.
- Model source labels distinguish **This Mac**, **LM Link · device**, **Remote
  endpoint · workspace**, and unresolved LM Studio models in the server panel and
  chat model picker.
- Loaded and downloaded model lists show source, status, context length, and
  size; LM Link and remote endpoint models remain read-only.
- Added a draft 0.23 instruction guide covering installation, local model-server
  control, source labels, workspaces, tools, skills, privacy, and troubleshooting.

## v0.22.3 — 2026-12-14
### Fixed
- The skills page only listed `~/.lmstudio/skills`. It now also shows the skills
  bundled with LM Studio Bionic and project skills from the workspace folder
  (`skills/` or `.agents/skills`).
- Project skill lookup no longer depends on the process working directory, which
  is `/` when the app is launched from Finder.
### Changed
- The skills list re-scans when the page opens, so skills installed elsewhere
  appear without restarting.

## v0.22.2 — 2026-12-14
### Added
- `scripts/make_dmg.sh` builds a drag-to-Applications disk image from the
  packaged app bundle.
### Fixed
- Switching back to This Mac (or any workspace whose newest session is open in
  another window or pane) could leave the window empty. A window now opens the
  newest session it can own, or starts a fresh one, so the workspace always has
  content after switching.
- A session file that is missing or unreadable now starts a new session instead
  of presenting an empty workspace.
- Tokens from a run that was stopped, or left behind by a workspace switch, can
  no longer appear in the conversation you switched to.
- A wrongly typed saved-workspace preference no longer hides your remote
  workspaces.

## v0.22.1 — 2026-12-14
### Changed
- Streaming renders plain text and applies Markdown once a message completes,
  so formatting cost no longer grows quadratically during a long reply.
- Token estimates are cached per message and refreshed at most twice a second
  for the message being streamed.
- The transcript bitmap and texture are reused when their size is unchanged.
- Tool and shell output is read in bounded chunks (64 KB per call).
### Fixed
- Transcript content was drawn above its intended position; short transcripts
  now sit centred and tall ones start at the top margin.
- The newest lines of a long transcript could be unreachable: the render window
  is now bounded so every kept message fits the text texture.
- Switching between sessions with the same message count could keep the previous
  session's earlier messages on screen.
- Two windows could open and overwrite the same session; a session now belongs
  to one window, and a delayed save keeps its original workspace, session and
  reasoning level.
- A model-list refresh started in a previous workspace could replace the current
  one, and a stopped run could still deliver a finished tool result.
- SSH workspaces: the default `~` root now expands, symlinked paths can no
  longer read, list or write outside the workspace, and writes are atomic and
  leave the target untouched if encoding fails.
- Provider errors (non-200 responses, error payloads, blocked requests) are
  reported instead of ending in an empty reply marked as connected.

## v0.22.0 — 2026-12-14
### Changed
- Project version numbering restarted at 0.22.0 while the app is pre-1.0.
  Feature work bumps the minor number, fixes bump the patch number (e.g.
  0.22.1, 0.23.0).
