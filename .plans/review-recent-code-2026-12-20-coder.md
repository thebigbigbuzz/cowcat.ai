# External review — recent code (agent token pass + silent reviews)

Model: `llamaswap:fatbob:/models/gguf/Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf` (LAN coding model)

Dispatched through the dispatcher queue (interact) at complexity high / priority high / policy best_quality / risk high, workspace `review-recent-code`, delivery notify. Each job reviewed only the changed sections with line numbers.

## Run summary

- **Jobs:** `q88731e1ed531` (chat prompt budget/anchor), `q5f89ac483953` (dispatcher tool compaction), `q8e02c7c0d9cc` (silent auto-review). All succeeded.
- **Raw findings:** 4 (2 CRITICAL, 1 IMPORTANT, 1 MINOR), all in the dispatcher-tool slice; the chat-budget and auto-review slices returned **No findings**.
- **Verified result:** 0 real defects introduced by the changes; one real robustness gap was found independently and fixed.

## Findings and verification

| Claim | Verdict |
| --- | --- |
| `String(prompt.prefix(200))` as the task label can misroute a long prompt (CRITICAL) | Not a defect. The task label is deliberately short for routing/display; the full prompt is passed unchanged in `prompt`. |
| Progress event messages truncate at 160 chars (IMPORTANT) | Intentional compaction added in this pass; the job record and result carry full detail. |
| `max_tokens: maxOutputTokens ?? 4096` too high for small calls (CRITICAL) | False. The 4096 default is the pre-existing chat default; the tiny calls (title scan) explicitly pass 32. |
| Plan rationale caps at 120 chars (MINOR) | Intentional token cap; the full rationale remains in the dispatcher's dispatch log. |

## Independent fix from this pass

The review did not catch it, but the pass had a real edge case: on a very small
window (e.g. 8k) the fixed overhead (system prefixes + serialized tool specs)
could still exceed the prompt budget even after history trimming. `streamOnce`
now drops the workspace context block (memory + skill index) first when
`prefixCost + specCost + safety + 1024 > promptBudget`, keeping the dispatcher
guidance and tool specs that the turn actually needs. Build and all headless
tests pass; changelog updated.

## Caveat

Raw model output. As in the previous passes, the CRITICAL/IMPORTANT items are
misreadings of intentional compaction, so treat any future pass as leads to
verify, not confirmed bugs.
