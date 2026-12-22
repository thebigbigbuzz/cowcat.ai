# Chat pipeline review — 2026-12-22

Scope: the chat interface and the model / agent / user interaction pipeline.
Reviewer: Dispatcher (`router.py`) over LAN models; findings treated as
hypotheses and verified by reading the code before any change.

## What was reviewed

16 files, 9,913 lines, cut into 38 packets (≤380 lines each, aligned to
declaration boundaries, real line numbers in a gutter so a finding can be
cited):

| File | Lines |
| --- | --- |
| ChatModel.swift | 3,091 |
| ContentView.swift | 2,353 |
| DispatcherTools.swift | 1,360 |
| Renderer.swift | 773 |
| LLMClient.swift | 640 |
| Markdown.swift | 375 |
| Tokenizer.swift | 216 |
| MarkdownViewer.swift | 200 |
| Tools.swift | 198 |
| ToolPolicy.swift | 189 |
| AgentContext.swift | 153 |
| PromptWindow.swift | 146 |
| MemoryAccess.swift | 140 |
| ChatStatus.swift | 96 |
| ToolReviewer.swift | 62 |
| Panes.swift + ScrollWindow.swift | 62 |

## Coverage — read this before trusting the pass

Model review is **partial**. All 38 packets were submitted; 23 returned a
verdict before the run was stopped (throughput, not failure). The rest were
cancelled unsent. Every packet that did return was read by a strong coder
model on `jaspurr`, but 15 of those were **autoswitched** away from
`tiel-coder-35b` to `gemma-4-e4b-fast` or fatbob's `Qwen3-Coder-30B`, which is
why several verdicts are a bare `NO FINDINGS`.

So: treat this as a spot check of the pipeline's core, not a clean bill of
health. The remaining packets are cheap to re-run (see "Re-running").

## Findings

| # | File | Severity | Verdict | Status |
| --- | --- | --- | --- | --- |
| 1 | ChatStatus.swift:86 | high (claimed) → low (actual) | **Real.** `activeModelIsRemote && !isStreaming` only rescued the idle case, so a cloud/open model streaming while a catalog refresh reported the local server down flipped the pane to Offline with tokens still arriving. | **Fixed** — `53cb38a`, new `--ui-test` check `status_offline_remote_streaming` |
| 2 | AgentContext.swift:38 | medium (claimed) → low (actual) | **Real.** `build(memoryBudgetBytes:)` was never forwarded; `workspaceMemoryBlock`/`masterMemoryBlock` use their own 2,000/3,000-byte defaults, so the knob was a silent no-op and its 4,096 default contradicted the real 5,000-byte total. | **Fixed** — `c9f9d3b`, dead parameter and constant removed |
| 3 | ChatStatus.swift:82 | medium (claimed) | **Rejected.** Claim: `hasPrefix("error")` misses "errors occurred". It does not — the prefix matches. The only reachable status strings are app-authored and use `error: <reason>`, so no defect. | No change |

Independent reading during verification also surfaced a **silent cap** worth
knowing about (not fixed, not a regression): `AgentTuning.maxToolRounds = 8`
ends the agent loop and stamps the turn with no user-visible notice that the
cap was hit. Behaviour change, so it needs the maintainer's call under the
freeze.

## Method notes for the next run

- Pass `--no-autoswitch` on review batches. Autoswitch is right for
  availability and wrong for review: it silently swaps a 35B reviewer for a
  lite model and the batch looks like it passed.
- `queue batch` returns job ids; collect with `queue wait --id …` (or
  `queue updates --wait`). Do not poll `queue status` from a shell loop — now
  documented in `Dispatcher/SKILL.md`.
- Reasoning models spend `--max-output-tokens` on reasoning first: a 1,600 cap
  produced `truncated` after ~11k reasoning tokens. Budget ≥6k per 400-line
  slice with thinking on.
- The queue runner's `--workers` is a **global** cap, not per model. Two
  workers on slow reasoning jobs starve a second batch entirely; a single
  model on one llama-swap server also shares one slot by default.
- `--attach-runner` keeps the runner in the calling session so macOS Local
  Network permission survives; a detached runner cannot reach LAN servers.

## Re-running

Rebuild the packets from the same files with the same 380-line/boundary rule,
then:

```sh
python3 ~/.lmstudio/skills/dispatcher/router.py queue batch \
  --payload-dir <packets> --pattern 'p-*.md' \
  --model llamaswap:jaspurr:tiel-coder-35b \
  --privacy trusted-LAN --no-autoswitch --max-output-tokens 6000 \
  --workers 4 --attach-runner --json
```

then `queue wait --id <id> --timeout 1800` per job.
