# Transcript engine memo (U0 Task 15)

> **Pre-release alpha.** Decision input for milestone U4's R11 hard gate
> (`docs/UI-REQUIREMENTS.md` R11.1–R11.4). Requirements: selection, Copy,
> Find, and VoiceOver must work on the transcript before U4 claims R11.

## Performance floor (pinned)

The chosen engine must hold **≥30 fps (≤33.3 ms median frame time) at 10,000
entries** in a 980×640 window (2× backing scale), and must support
selection/copy/find/VoiceOver without a custom accessibility bridge.

## Measurement

`scripts/transcript_bench.py` drives `--transcript-bench`
(`Sources/CowcatAI/TranscriptBench.swift`), which pushes synthetic
transcripts through the real `MetalRenderer` layout+raster path offscreen.
Results on the reference dev machine (Apple Silicon, debug build), recorded
in `dist/transcript_bench.json`:

| Entries | Median frame (ms) | P95 frame (ms) | Full rebuild (ms) |
| --- | --- | --- | --- |
| 1,000 | 1.13 | 1.24 | 32.5 |
| 10,000 | 1.12 | 1.61 | 56.2 |
| 100,000 | 1.20 | 1.29 | 54.4 |

Notes: frame times measure the cached-texture redraw path (the
streaming-steady-state cost); rebuild measures a full re-raster. The 800k
character cap in `setTranscript` bounds worst-case memory.

## Decision

**Keep the Metal renderer as the transcript surface; do NOT migrate to
TextKit 2 / NSTextView.** Rationale:

1. Performance floor is met with ~30× headroom at 10k entries (1.12 ms vs
   33.3 ms), and rebuild cost stays flat from 10k→100k (texture-cache
   design), so a TextKit migration would buy no measurable speed.
2. The migration risk is concentrated in U4's accessibility work either
   way; a Metal engine that fails R11.4 must be replaced *before* U4
   exits, not during it.

**Consequence for U4 (required work):** the Metal path must gain standard
text behavior before R11 can be claimed:

- Selection + Copy: an overlay selection layer (hit-test → attributed-text
  range → `NSPasteboard`) or an embedded `NSTextView` sibling for selection
  only. Decide at U4 start with a spike; the floor criterion is standard
  behavior, not implementation.
- Find (⌘F): search over the stored attributed string (already in memory);
  highlight ranges via the same overlay.
- VoiceOver: expose transcript entries as accessibility elements with role
  and status; the renderer's digest/scroll metrics already expose structure.

**Fallback branch (if the U4 spike fails):** replace the transcript surface
with `NSTextView`-backed TextKit 2 before any other U4 accessibility work;
the Metal renderer then serves only decorative chrome. Budget: the full U4
transcript slice, not a patch.

## Status

- Benchmark harness: **landed** (`--transcript-bench`, CI-excludable since it
  needs a Metal device; runs on the dev machine and any macOS runner with GPU).
- Floor check at 10k: **PASS** (headroom recorded above).
- R11.4 selection/copy/find/VoiceOver: **PENDING — owned by U4**, gated on
  the spike above.