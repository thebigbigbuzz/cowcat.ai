# Release audit — cowcat.ai 0.71.0 / dispatcher 0.11.0

Date: 2026-12-18 · Gate: `scripts/pre_release_test.sh` · Stress: `scripts/dispatcher_stress.py`

## Result

| Gate | Result |
| --- | --- |
| Pre-release gate (13 steps) | **37 pass / 0 fail** |
| Dispatcher stress (8 checks) | **8/8** |
| Dispatcher unit + adversarial suite | 223 tests OK |
| Swift headless selftests (10 modes) | all `status: ok` |
| Privacy sweep | 1214 files, 0 findings |
| UI interactables | 158, 0 unlabeled, 0 duplicate shortcuts |
| Notarization / Gatekeeper | accepted, stapled, `Notarized Developer ID` |

## Defects found by this audit (fixed inline)

1. **Dispatch could rank a model on a disconnected peer.** The routing candidate
   builder never applied the liveness filter that `list` already had, so
   `dispatch` returned `local:devicea:…` ids the server answers with HTTP 400.
   Fixed in `cmd_dispatch` (rejected as `device disconnected`) — routing
   permutations went 42/55 → **55/55**.
2. **The accessibility helper crashed on a non-finite frame.** With split panes
   on, one AX element reports an infinite size; `JSONSerialization` throws and
   the dump returns nothing, so every split-pane audit silently measured zero
   elements. `scripts/ax_helper.swift` now records only finite geometry. Verified
   afterward: 262 elements, 261 with geometry, only the AXApplication root (which
   has no frame) without it — no SwiftUI view reports bad geometry.
3. **The task matrix probed the wrong dispatcher home**, so the live sample
   reported "No Gemini API key" on a machine that has one. It now resolves the
   same home the app does.
4. **Stale expectations** from earlier UI work: connector count 7→4, origin
   labels, per-pane font menus (now "Text size" inside More actions), and a
   "device-segmented id" heuristic that flagged legitimate connected peers. All
   replaced with checks of the current contract, not weakened.

## Dispatcher at full load

- 10 concurrent `openai-call`s to the 14B local model: **10/10 ok**, 37 s wall,
  p50 24 s (single 4-bit MLX model, `parallel: 4`).
- Ledger remained valid JSON; requests and tokens recorded once per call, with
  per-class buckets (`this-mac`).
- Bounds with every cap at 0: hosted refused (`exit 2`), local lease granted.
- Corrupt `usage.json`: quarantined, `bounds` still answered (`exit 0`).
- Queue: 2 jobs, `--workers 2` → 2 succeeded, 0 failed.
- llama-swap: primary URL pointed at a dead port → call failed over to the
  tunnel, JIT-loaded, answered.

## Recommendations (next cycle, in order)

1. **Split-pane layout at minimum width.** With the activity panel open and two
   panes, the left pane bar wraps ("Stat Com Late") and banners truncate. Give
   the activity panel a collapse-collapse threshold, or drop the pane bar to
   icons below ~520 pt.
2. **Local latency visibility.** A 14B local call takes ~20 s for a 3-line
   answer; the strip shows model memory but not throughput. Add tok/s to the
   model-memory tooltip so "slow" is measured, not guessed.
3. **Upstream 503s should read as "provider busy".** gemma-4-26b returned
   Google-side 503s during the live matrix; the message is raw HTTP. Map 503 /
   overload to a plain sentence and let the router fall back automatically.
4. **First-run wizard** (from the model poll): the setup overlay still blocks a
   novice; a detect-and-load path is the highest-value onboarding work left.
5. **Drive upload** of `dist/0.71.0` is still pending — the standing rule is to
   publish dist artifacts to the Drive folder, which needs the Drive connector.

## Artifacts

`dist/cowcat.ai-0.71.0.pkg` (13 MB, signed + notarized), `.sha256`, `.txt`.
