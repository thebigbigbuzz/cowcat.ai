# GitHub Copilot provider — 2026-12-23

Branch: `copilot` (based on `main` @ 76597d8, v0.72.10.26)

## Why this route

`models.github.ai` (GitHub Models) now answers `text/plain: OK` to every
request, authenticated or not — it is gone. The live LLM route on a GitHub
account is **GitHub Copilot**: `https://api.githubcopilot.com` is
OpenAI-compatible at the root (`/chat/completions`, `/models`, no `/v1`
prefix) and authenticates with the `gh` CLI OAuth token
(`gh auth token`). No editor headers are required (verified with bare
`Authorization` + `Content-Type`).

Checked on the `thebigbigbuzz` account (Copilot Free,
`access_type_sku: free_limited_copilot`): `/models` lists 39 models; after
filtering, 14 are offered to the app. GPT-5.x/6.x entries advertise
`/responses` (or `/v1/decisions`, `/v1/systemone`) only, which cowcat.ai does
not speak, so they are filtered out; embeddings are filtered too; disabled
policy entries are filtered too.

## Implementation

- `Sources/CowcatAI/CopilotAuth.swift` (new) — resolves a token from
  `GH_TOKEN`, `GITHUB_TOKEN`, or `gh auth token` (well-known Homebrew paths
  first, because GUI apps do not inherit the shell PATH). 60 s in-memory cache,
  `invalidate()` on 401/403. Nothing is persisted.
- `Providers.swift` — `Provider.copilot`; `copilot:<model>` id parse/qualify;
  `isCloud` includes Copilot; `ModelCatalog.parseCopilotModels` + live
  `copilotModels()` (last good list survives transient failures, like Gemini).
- `LLMClient.swift` — `streamChat` gained `leaseFamily` / `usageFamily`
  parameters (default `lmstudio-local`, unchanged for existing callers);
  `streamCopilot` reuses the OpenAI SSE/tool streaming path against the
  Copilot base URL with the token. Sensitive mode blocks it; a missing token
  produces a clear "run `gh auth login` or set GH_TOKEN" error.
- `DispatcherGate.swift` — `requireLease` takes the lease `family`;
  Copilot turns ask for `copilot`.
- `Dispatcher/router.py` — `authorize` accepts the hosted `copilot` family
  under the standard hosted bounds (the catalog is dynamic per account, so no
  static registry row can match); every other unknown model still fails closed
  with `unknown_model`. Usage is logged tokens-only under family `copilot`.
- `ChatModel.swift` — Copilot models join `refreshModels` when Sensitive mode
  is off; send path, title scan and the model-check reviewer path call
  `streamCopilot`; cloud classification and the 128k fallback context.
- `ModelTaxonomy.swift` — `ModelClass.copilot` ("Copilot", GitHub Copilot API
  via your gh login, GitHub sees prompts); classified and ranked after Gemini.
- `ConnectorStatus.swift` — one Copilot chip in the bottom strip when a token
  is resolvable (blocked state under Sensitive mode), since the dispatcher
  snapshot does not own this provider.
- `ResearchServices.swift` — exhaustive switch covers Copilot.
- `SelfTest.swift` — `copilot_parse` check (id parse/qualify, catalog filter,
  context capture, env token, taxonomy); `--chat-ping copilot:<model>` now
  exercises the live path.
- `Dispatcher/tests/test_copilot_authorize.py` — lease granted for family
  `copilot`; unknown models still refused under other/default families.
- Docs: README, GUIDE, THIRD-PARTY.

## Verified

- `swift build` clean; `--selftest` → `status: ok`, `copilot_parse: true`.
- Live: `.build/debug/CowcatAI --chat-ping copilot:gpt-4o-mini` → `"OK"`;
  same for `copilot:gpt-4.1` and with `GH_TOKEN` from a PATH-local env.
- Copilot API probes: SSE + `stream_options.include_usage` OK; tool-call
  deltas in standard OpenAI shape (matches `SSEParser`); `claude-haiku-4.5`
  lists `/chat/completions` but the Free plan answers `model_not_supported`
  (the app surfaces the HTTP error), GPT-4o/4.1 families work.
- Other selftests spot-run (model selection, discovery, device policy,
  api-tool, ui, lmstudio import, data mining, research, ws switch, dispatch
  catalog, always-allow, session-delete) all `ok`.
- Dispatcher suite: 393/394, the single failure is environmental and
  pre-existing (`test_built_app_is_privacy_clean` scans the user's
  Developer-ID-signed `cowcat.ai.app` in the project dir, whose signer is not
  allow-listed on this machine).

## Limits / follow-ups

- Copilot is now a first-class dispatcher provider (`probe-copilot`,
  `list --provider copilot`, `dispatch`, `openai-call`, queue, connector
  status). Follow-up: dispatcher-side Copilot Auto (`/auto`) selection is not
  implemented; Responses input/output translation covers text, tools, images
  and structured output.
- The Copilot API is the client endpoint (not a documented public API), so
  programmatic use is subject to GitHub's terms; Free-tier quota applies.
- `claude-haiku-4.5` appears in the picker on the Free plan but the API
  refuses it — if that stays true, drop the model in `parseCopilotModels`
  once GitHub exposes a plan-aware flag.
- Sensitive mode blocks Copilot (provider != lmstudio); verified by the shared
  `SensitiveModePolicy.scope` path, which allows only `.lmstudio` ids.
