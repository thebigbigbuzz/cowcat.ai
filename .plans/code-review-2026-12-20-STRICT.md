# Strict second pass — five hot files

Date: 2026-12-20. Reviewer: `llamaswap:jaspurr:tiel-coder-35b` first, then
`llamaswap:fatbob:…Qwen3-Coder-30B-A3B-Instruct` after the jaspurr slot was
swapped out from under the review.

## Method

- 16 focused slices over `ChatModel.swift` (agent loop, tools, sessions),
  `ContentView.swift` (panes and bars), `Dispatcher/router.py` (routing,
  queue/autoswitch, gates/authorize), `LmStudioImporter.swift` and
  `LMSServer.swift`.
- The prompt is a **proof bar**: every finding must name a concrete trigger,
  the line that misbehaves, the user-visible impact, and the minimal fix.
  "Potential" without a trigger is forbidden. Max 6 findings per slice.
- Tiel ran with reasoning re-enabled and two 65k slots. It stalled because a
  concurrent request on jaspurr swapped the loaded model to gemma, so the pass
  was moved to fatbob, whose 16k window holds these ~8k-token slices.
- All 16 slices succeeded. One slice (`strict-15`) returned exactly
  "No findings survive the proof bar."

## Volume

| Severity | Count |
|---|---|
| Critical | 1 |
| High | 29 |
| Medium | 38 |
| Low | 20 |
| **Total** | **88** |

## Audit

Every critical and the most concrete highs were read against the cited code.

| Claim | Verdict | Evidence |
|---|---|---|
| Command injection via prompt-file handling (`router.py:8245-8247`) | **False** | `tempfile.mkstemp` path is passed as an argv element in a list; no shell is involved |
| Empty model bypasses `authorize` model checks | **False** | an empty model matches nothing, `klass` stays `None`, and `authorize` fails closed with `unknown_model` |
| SQLite bind uses a raw integer instead of `SQLITE_TRANSIENT` | **False** | `unsafeBitCast(-1, to: sqlite3_destructor_type.self)` is the standard SQLite transient destructor |
| Insecure temp file / symlink attack in importer snapshot | **False** | the importer creates a private temp directory and copies into it; it never calls the cited API |
| Unhandled nil `deviceIdentifier` crash | **False (mis-cited)** | the cited lines are in `parseEntries`, not `linkDevices`; the filter sites already use `?? ""` |
| Workspace ID can be empty or overlong | **Partly true, low** | characters are sanitized, but an empty ID or an extremely long one is not rejected; hardening, not a defect |
| Task cancellation can publish stale tool results | **False** | `runToken` is re-checked immediately before execution and again before publishing; the residual limit is that a running shell cannot be interrupted |
| Concurrent `refreshModels()` generations overwrite each other | **False** | each async boundary re-checks `generation == clientGeneration` |

Result: **no confirmed critical or high defect.** One low-severity hardening
(validate that the sanitized workspace ID is non-empty and bounded) is worth
doing.

## Why precision did not improve

The proof bar changed the shape of the output, not the reliability: findings now
carry a "Trigger" and "Proof" even when the cited line does not do what the
finding says. Both LAN models repeatedly:

- cite a nearby line instead of the line that misbehaves,
- invert a guard (`if not model: continue` read as "bypass"),
- treat an intentional by-design behaviour (authenticated mobile shell, running
  tool not interruptible) as a vulnerability.

A clean slice can still produce a correct "no findings" answer, as `strict-15`
shows, so the failure is model judgment on dense code, not the prompt.

## Recommendation

- Use these LAN models as hypothesis generators only. Any finding goes through
  the audit above before it becomes work.
- For genuine autonomous review, a frontier cloud model with enough context
  remains the honest option; the LAN models are useful for cheap, local
  second opinions on small, isolated files.
- Optional hardening from this pass: reject empty/overlong sanitized workspace
  ids in `ChatModel.stateDir`.

Raw replies are reproducible from `/tmp/strict-slices` with `queue batch`.
