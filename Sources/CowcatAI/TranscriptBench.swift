import Foundation
import Metal
import AppKit

/// U0 Task 15: transcript-engine benchmark (R11 hard-gate input).
///
/// Builds synthetic transcripts at 1k/10k/100k entries, pushes them through the
/// real MetalRenderer layout+raster path offscreen (980x640 at scale 2, the
/// pinned floor condition), and prints one JSON line per size. No GUI window,
/// no model server. The performance floor and decision criteria live in
/// docs/transcript-engine-memo.md.
enum TranscriptBench {

    static let sizes = [1_000, 10_000, 100_000]
    static let framesPerSize = 20
    /// Floor condition pinned by docs/UI-U0-PLAN.md Task 15: 980x640 points.
    static let benchWidthPoints = 980
    static let benchHeightPoints = 640

    static func run() -> Int32 {
        guard let device = MTLCreateSystemDefaultDevice() else {
            fputs("transcript-bench: no Metal device\n", stderr)
            return 1
        }
        guard let renderer = MetalRenderer(device: device) else {
            fputs("transcript-bench: renderer init failed\n", stderr)
            return 1
        }
        // Offscreen raster is 1:1 pixels; use a 2x scale for the 980x640 floor.
        let scale = 2
        let width = benchWidthPoints * scale
        let height = benchHeightPoints * scale

        for count in sizes {
            let attr = syntheticTranscript(entries: count)

            // Rebuild: one full raster of the whole transcript.
            let rebuildStart = CFAbsoluteTimeGetCurrent()
            renderer.setTranscript(attr)
            guard let first = renderer.renderOffscreen(width: width, height: height)
            else {
                fputs("transcript-bench: offscreen render failed at \(count)\n", stderr)
                return 1
            }
            let rebuildMS = (CFAbsoluteTimeGetCurrent() - rebuildStart) * 1000.0

            // Frames: repeated draws of the same content (cached-texture path
            // plus scroll-free redraw), matching the streaming-steady-state cost.
            var frameTimes: [Double] = []
            frameTimes.reserveCapacity(framesPerSize)
            for _ in 0..<framesPerSize {
                if let f = renderer.renderOffscreen(width: width, height: height) {
                    frameTimes.append(f.renderMS)
                }
            }
            guard !frameTimes.isEmpty else {
                fputs("transcript-bench: no frames at \(count)\n", stderr)
                return 1
            }
            let sorted = frameTimes.sorted()
            let median = sorted[sorted.count / 2]
            let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]

            let payload: [String: Any] = [
                "entries": count,
                "median_frame_ms": median,
                "p95_frame_ms": p95,
                "rebuild_ms": rebuildMS,
                "first_frame_ms": first.renderMS,
                "width": width,
                "height": height,
                "mode": "layout+draw",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let line = String(data: data, encoding: .utf8) {
                print(line)
                fflush(stdout)
            }
        }
        return 0
    }

    /// Synthetic transcript with realistic mixed-length alternating messages.
    private static func syntheticTranscript(entries: Int) -> NSAttributedString {
        let short = "Done — the change is in."
        let medium = """
        I refactored the handler into an actor and moved the retry logic \
        behind a protocol so the tests can inject a fake transport.
        """
        let long = """
        Here is the full analysis: the crash comes from a retain cycle between \
        the renderer's command-queue closure and the view controller. The fix \
        is to capture [weak self] in the blit completion and to null the \
        reference in tearDown. I have also added a regression test that \
        forces the dequeue path twice and asserts no leak via the allocator \
        counter, plus a note in the runbook about the shared pipeline cache.
        """
        let samples = [short, medium, long]
        let body = NSMutableAttributedString()
        let userFont = NSFont.monospacedSystemFont(ofSize: 13.2, weight: .semibold)
        let asstFont = NSFont.monospacedSystemFont(ofSize: 13.2, weight: .regular)
        let userColor = NSColor(calibratedRed: 1.0, green: 0.69, blue: 0.0, alpha: 1.0)
        let asstColor = NSColor(calibratedWhite: 0.92, alpha: 1.0)
        for i in 0..<entries {
            let isUser = i % 2 == 0
            let text = samples[i % samples.count]
            let header = isUser ? "user> " : "cowcat> "
            body.append(NSAttributedString(
                string: header + text + "\n\n",
                attributes: [.font: isUser ? userFont : asstFont,
                             .foregroundColor: isUser ? userColor : asstColor]))
        }
        return body
    }
}