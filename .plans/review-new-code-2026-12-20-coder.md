# External review — new code (v0.72.9.22 dispatcher work + v0.72.9.23 Skills tab)

Model: `llamaswap:fatbob:/models/gguf/Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf` (Qwen3-Coder-30B, LAN, specialty code)

Dispatched through the dispatcher queue (interact) at complexity high / priority high / policy best_quality / risk high, max output 1600 tokens, delivery notify. Each job reviewed one slice of the new code with line-numbered excerpts.

## Run summary

- **Jobs:** `q211de19f5b67` (DispatcherTools), `qc15393d593f2` (ChatModel watcher + DispatcherClient env), `q6edd20656d69` (Skills tab SwiftUI). All 3 succeeded.
- **Raw findings:** 13 (7 CRITICAL, 3 IMPORTANT, 3 MINOR).
- **Verified result:** 0 real defects. Every finding is a false positive when checked against the actual lines (the model also mis-cited line numbers because the excerpts were non-contiguous).

## Findings and verification

### Job 1 — DispatcherTools.swift

| Claim | Verdict |
| --- | --- |
| `String(prompt.prefix(200))` as task loses context (CRITICAL) | Not a bug. `task` is the short routing label; the full prompt is passed unchanged in `prompt`. |
| `runBatchWait` processes only 8 of 16 ids (CRITICAL) | False. There is no `prefix(8)`; `runBatchWait` loops over `latest.indices` for all ids passed (`Array(ids.prefix(16))` in the batch call). |
| `runBatchWait` has no empty-ids guard (CRITICAL) | False. Empty ids -> `latest` empty -> `allSatisfy` true -> immediate break -> `""`; the caller also requires non-empty `ids`. |
| `max_prompt_chars` clamps low values to 400 (IMPORTANT) | Intended clamp on a schema-bounded option, not a defect. |
| Truncation not word-boundary aligned (MINOR) | Style preference; the truncation marker makes the cut explicit. |

### Job 2 — ChatModel.swift + DispatcherClient.swift

| Claim | Verdict |
| --- | --- |
| Race: no state re-check after `pendingNotifications` await (CRITICAL) | False. `pollDispatcherWhileIdle` re-checks `!isStreaming, pendingApproval == nil` right after the await (holds the notice), and `deliverDispatcherNotice` re-checks again after `requestsPush`. |
| `[weak self]` watcher can crash on nil self (IMPORTANT) | False. `guard let self, !Task.isCancelled else { return }` runs after every sleep. |
| `acceptedJobIDs` filtered to `trackedDispatcherJobs` can ack unrelated jobs (CRITICAL) | Inverted. The filter is the safety rule: only ids this conversation submitted can be accepted/acked. |
| Typing check only trims composer text (MINOR) | Not a defect; the composer is the only typing surface. |
| `newSession` does not reset dispatcher tracking (MINOR) | False. `newSession`, `selectSession` and `deleteSession` (open session) all call `resetDispatcherTracking()` first. |
| `stop()` starts a watcher with no pending jobs (MINOR) | False. `ensureDispatcherWatch` guards `!trackedDispatcherJobs.isEmpty`. |

### Job 3 — Skills tab (ContentView.swift, SkillsView.swift, ShortcutsView.swift)

| Claim | Verdict |
| --- | --- |
| Setting `ui.settingsTab` and `ui.showSettings` in one `onReceive` can race (CRITICAL) | Not reproducible; both are `@Published` on the main actor in the same transaction, so the sheet presents on the Skills tab. |
| Hard-coded `.frame(height: 512)` can clip/overflow (IMPORTANT) | Intended: the embedded manager's List/detail have their own scrolling; the fixed height bounds it inside Settings' 540 pt scroll area. |
| `minWidth: embedded ? 0 : 940` can collapse (MINOR) | The parent Settings sheet sets minWidth 920 on this tab (660 otherwise). |

### Raw replies

Saved alongside the prompts in the session scratchpad (`review/r1-dispatcher-tools.md`, `r2-chatmodel-watcher.md`, `r3-skills-tab.md`).

## Caveat repeated from the previous check

This is raw model output. As before, most CRITICAL/IMPORTANT items are misreadings of the code (including line numbers that do not exist in the file), so treat any future external pass as leads to verify, not confirmed bugs.
