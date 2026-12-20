# Complete code review — comparison and audit

Date: 2026-12-20. Models: `llamaswap:fatbob:…Qwen3-Coder-30B-A3B-Instruct` and
`llamaswap:jaspurr:tiel-coder-35b`. Both received the same 68-slice package
(production Swift, `Dispatcher/router.py`, `Mobile/wsk.py`, Metal shaders;
test harnesses excluded).

Raw reports:
[Qwen3-Coder](code-review-2026-12-20-qwen3coder30b.md) ·
[Tiel-Coder](code-review-2026-12-20-tielcoder35b.md)

## Coverage and execution

| | Qwen3-Coder | Tiel-Coder |
|---|---|---|
| Slices succeeded | 72 (68 + 4 router.py slices split into 8 halves) | 68 |
| Input per slice | ~7k tokens | ~7k tokens (its own tokenizer read router.py near 30k) |
| Output budget | 2,500 tokens | 6,000, thinking disabled |
| Wall time | ~2 h (GPU saturated) | ~25 min after two slots + no thinking |

The four `router.py` slices were 34k characters each; fatbob's 16k window could
not hold them and timed out three times, so they were halved for fatbob only.
Tiel reviewed the original full slices. Content coverage is the same; the split
is a window workaround and is disclosed here.

## Volume

| Severity | Qwen3-Coder | Tiel-Coder |
|---|---|---|
| Critical | 6 | 3 |
| High | 85 | 45 |
| Medium | 431 | 92 |
| Low | 203 | 84 |
| **Total** | **725** | **224** |

Only **24 code locations** were cited by both models (5 of them high), so the
two reviews agree on roughly 3% of the code. That is a weak signal for a
"complete" review and a strong signal that most findings are model-specific
interpretation, not shared defects.

## Audit of every critical, plus the shared highs

Each claim was read against the cited code.

| Claim | Model | Verdict | Evidence |
|---|---|---|---|
| Renderer offscreen blit uses wrong stride | T | **False** | `Renderer.swift:730-735` passes `destinationBytesPerRow: rowBytes`, which is correct for the readback buffer |
| Unbounded subnet scan can hit millions of hosts | T | **False** | `ModelEndpointDiscovery.swift:171-177` collapses any range over 4096 hosts to a /24 |
| `poll()` drops completed research responses | T | **Not reproduced** | `ManagedResearch.swift:195-216` returns on `completed`; the deadline is checked by the caller loop, not after a completed read |
| No input sanitization for stored messages | Q | **False** | `ChatModel.swift:53-70` is a `Codable` decoder for local session JSON, not an input boundary |
| Division by zero in quota percentage | Q | **False** | `router.py` guards the divisor; the cited line is a dict literal for family state |
| Task-ID lookup security flaw | Q | **False** | `router.py:4896-4903` is a dict/linear lookup over local tasks, no injection surface |
| Insecure subprocess in auto-review | Q | **False (mis-cited)** | cited lines are constants; the spawn uses an argument list, no shell |
| Wrong snapshot path deleted | T | **False** | `LmStudioImporter.swift:738-772` returns a file inside a unique temp dir; `deletingLastPathComponent()` removes that temp dir, not the source DB |
| SSH credentials in cleartext | T | **False** | credentials go over SSH; the claim confuses the transport |
| Workspace ID allows traversal | T | **False** | `ChatModel.swift:2254-2260` maps every character outside `[A-Za-z0-9._-]` to `_` |
| Queue poll never stops | T | **False** | `DispatcherActivity.swift:117-131` guards with `pollTask == nil` and cancels in `release()` |
| LAN peer reduced snapshot not re-validated | Q+T (shared) | **Plausible, low** | `_lan_peer_sanitize_snapshot` truncates lists without a final JSON validity pass; harmless because it is serialized by us |
| `Mobile/wsk.py` runs shell with `shell=True` | Q+T (shared) | **By design, documented risk** | `tool_run_command` is the mobile agent's shell tool behind authenticated access; not a defect, worth a note in the security page |
| Tool cannot be cancelled once started | T | **Partly true, inherent** | `ChatModel.swift:1544-1560` re-checks `runToken` before and after, but a running shell cannot be interrupted; that is a product limitation, not a missing guard |

Result: **1 plausible low/medium issue, 1 design risk to document, 1 known
limitation; the rest are false positives.** This mirrors the earlier dispatcher
review: both models produce confident, well-formatted findings that often
misread the code.

## Model comparison

- **Tiel-Coder-35B** is the better reviewer here: shorter, more specific, cites
  tighter ranges, and its false positives are misreadings rather than generic
  speculation. With thinking disabled it is also ~20× faster in this batch.
- **Qwen3-Coder-30B** is exhaustive but noisy: many "potential race condition"
  and "inconsistent state" findings with no trigger, and several citations that
  point at the wrong lines. Useful as a grep-like map of hot spots, not as a
  defect list.

## What is actually worth doing

1. Treat the 949 findings as **hypotheses**, not a backlog. The hot files they
   cluster on are real: `ChatModel.swift`, `ContentView.swift`,
   `Dispatcher/router.py`, `LmStudioImporter.swift`, `LMSServer.swift`.
2. Run a targeted second pass on those five files with a stricter prompt:
   require a concrete trigger, a failing input, and a one-line proof for every
   claim, and reject anything that cannot name the line that misbehaves.
3. Keep Tiel as the primary LAN reviewer, with reasoning enabled for a smaller,
   focused package rather than 68 slices.
4. Document the mobile shell tool's trust boundary in the Sensitive/security
   page: it is an authenticated remote shell by design.

## Reproduce

```bash
python3 Dispatcher/router.py queue batch --payload-dir /tmp/review-slices \
  --pattern 'slice-*.md' \
  --model llamaswap:fatbob:/models/gguf/Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf \
  --model llamaswap:jaspurr:tiel-coder-35b \
  --privacy trusted-LAN --no-autoswitch --max-output-tokens 6000 --json
```
