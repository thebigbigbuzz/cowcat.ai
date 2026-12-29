import Foundation
import Metal
import MetalKit
import CoreText
import AppKit
import CryptoKit
import simd

struct OffscreenFrame {
    let pixels: [UInt8]   // BGRA8
    let width: Int
    let height: Int
    let renderMS: Double
}

/// Metal renderer: gradient background + CoreText transcript rendered into a
/// texture and drawn as an aspect-fit quad. Transcript rebuilds are coalesced
/// to at most once per frame, so streaming stays at display refresh without
/// per-token CPU rasterization.
final class MetalRenderer: NSObject, MTKViewDelegate {
    static let pixelFormat: MTLPixelFormat = .bgra8Unorm

    private static let transcriptWidth = 1024
    /// Height probe for layout: tall enough that the full transcript height
    /// is reported (the bitmap itself is only one overscan slice).
    private static let transcriptProbeHeight: CGFloat = 2_000_000
    private static let transcriptInset: CGFloat = 12

    let device: MTLDevice
    let queue: MTLCommandQueue
    private(set) var textPSO: MTLRenderPipelineState?
    private var transcriptTexture: MTLTexture?
    /// Layout width in physical pixels for the attached view. The transcript is
    /// laid out at exactly this width and drawn 1:1, so resizing a pane changes
    /// how much text fits - never the glyph size.
    private var layoutWidthPixels = 0
    private var layoutScale: CGFloat = 2

    /// CoreText rasterisation runs here, not on the main thread: with a 24k-char
    /// window at 12 Hz a flush can take several milliseconds, and doing that
    /// inside draw() was the remaining frame-drop source while streaming.
    private let rasterQueue = DispatchQueue(label: "cowcat.ai.Raster",
                                            qos: .userInitiated)
    private var rasterGeneration = 0
    private var rasterInFlight = false
    /// Offscreen/self-test renders must be synchronous and deterministic.
    var synchronousRaster = false

    /// Viewport-relative layout: the texture holds only the visible window of
    /// text (plus nothing else), so a flush costs a viewport-sized raster
    /// instead of the whole transcript. `contentHeightPixels` keeps scroll
    /// maths honest, `lastRasterKey` skips redundant work.
    private var viewportHeightPixels = 0
    private var viewportWidthPixels = 0
    private var contentHeightPixels = 0
    private var lastRasterKey = ""
    private var pendingTranscript: NSAttributedString?
    private var transcriptDirty = true
    /// Coalesces throttle deferrals; see rebuildTranscriptIfNeeded.
    private var deferralPending = false
    private var lastTranscriptHash = ""
    private var lastTextureBuild = Date.distantPast
    /// Live-resize coalescing. While the pane width is still changing we keep
    /// the previous texture on screen (stretched) and delay the re-raster until
    /// the size has been stable, so a window drag never blanks the panes.
    private var targetWidthPixels = 0
    private var targetScale: CGFloat = 2
    private var lastResizeDate = Date.distantPast
    private var resizeRedrawScheduled = false
    private static let resizeDebounceInterval: TimeInterval = 0.12
    private var scrollOffset: Float = 0
    /// Incremented on every setTranscript so attribute-only changes
    /// (font size/family) invalidate the raster even when the text is identical.
    private var transcriptGeneration = 0
    private var textureStartPixels = 0
    private var textureHeightPixels = 0
    private var cachedFramesetter: CTFramesetter?
    private var cachedFramesetterKey = ""
    private var cachedContentPixels = 0
    /// True when the pending redraw is a scroll-only change (skip the text
    /// throttle so a drag tracks the pointer instead of stepping at 30 Hz).
    private var scrollDirty = false
    private var stickToBottom = true
    /// A scroll fraction requested before the pane had a scroll range (for
    /// example when a detached pane's view is recreated). Applied once layout
    /// is known.
    private var pendingScrollFraction: Double?
    /// Set from the MTKView delegate callbacks so a throttled rebuild can ask
    /// for exactly one more on-demand draw instead of stranding dirty text.
    private weak var attachedView: MTKView?
    /// Called after a user scroll in this pane; the caller updates only this
    /// pane's own scroll state.
    var onUserScroll: ((Double) -> Void)?

    /// Vertex order matches `encodeScene`: bottom edge first, then top edge.
    /// The bitmap is drawn into a y-flipped context, so the lower edge samples
    /// v=0 and the upper edge samples v=1.
    private let quadUVs: [SIMD2<Float>] = [
        SIMD2<Float>(0, 0), SIMD2<Float>(1, 0),
        SIMD2<Float>(0, 1), SIMD2<Float>(1, 1),
    ]

    init?(device: MTLDevice? = nil) {
        guard let dev = device ?? MTLCreateSystemDefaultDevice(),
              let cmdQueue = dev.makeCommandQueue() else { return nil }
        cmdQueue.label = "cowcat.ai.RenderQueue"
        self.device = dev
        self.queue = cmdQueue
        super.init()
        do {
            try buildPipelines()
        } catch {
            print("cowcat.ai pipeline error: \(error)")
            return nil
        }
        setTranscript(NSAttributedString(
            string: "cowcat.ai\nbooting chat core...",
            attributes: [.font: NSFont.systemFont(ofSize: 24),
                         .foregroundColor: NSColor.white]))
    }

    private func buildPipelines() throws {
        // Shared per-device pipeline: one shader compile for every pane/window,
        // persisted via MTLBinaryArchive for fast cold launches.
        textPSO = try MetalPipelineCache.shared.pipeline(for: device)
    }

    // MARK: - Transcript texture

    func setTranscript(_ attr: NSAttributedString) {
        transcriptGeneration += 1
        // Hard safety cap only: the app's token-aware window (ChatModel) keeps
        // transcripts well below this; huge inputs still must not blow memory.
        if attr.length > 800_000 {
            let tail = attr.attributedSubstring(
                from: NSRange(location: attr.length - 700_000, length: 700_000))
            let marker = NSMutableAttributedString(
                string: "... earlier context trimmed ...\n\n",
                attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13.2, weight: .regular),
                             .foregroundColor: NSColor(calibratedWhite: 0.70, alpha: 1.0)])
            marker.append(tail)
            pendingTranscript = marker
        } else {
            pendingTranscript = attr
        }
        transcriptDirty = true
    }

    // MARK: - U4 Task 6b: selection/copy/find hit-testing (R11.1/R11.2)
    //
    // The transcript is rasterised through a CTFramesetter; the same
    // framesetter is reused here to map a view-space point to a character
    // range, and the mirrored string to line/entry structure for VoiceOver.

    /// The character range at a point in view coordinates (y from the top,
    /// as NSView hit-testing reports). Returns nil when no frame is cached.
    func characterRange(at point: CGPoint) -> NSRange? {
        guard let attr = pendingTranscript ?? lastRasteredTranscript else { return nil }
        let fs: CTFramesetter
        let contentPixels: Int
        if let cached = cachedFramesetter, cachedContentPixels > 0 {
            fs = cached
            contentPixels = cachedContentPixels
        } else {
            fs = CTFramesetterCreateWithAttributedString(attr)
            contentPixels = Self.fittedContentPixels(
                framesetter: fs, text: attr.string as NSString,
                widthPoints: CGFloat(layoutWidthPixels > 0 ? layoutWidthPixels : Self.transcriptWidth),
                scale: CGFloat(layoutScale > 0 ? layoutScale : 2))
        }
        guard contentPixels > 0 else { return nil }
        let scale = layoutScale > 0 ? layoutScale : 2
        let widthPoints = CGFloat(layoutWidthPixels > 0 ? layoutWidthPixels : Self.transcriptWidth)
            / scale
        let inset = Self.transcriptInset
        let path = CGPath(
            rect: CGRect(x: inset, y: inset,
                         width: max(1, widthPoints - inset * 2),
                         height: max(1, CGFloat(contentPixels) / scale - inset * 2)),
            transform: nil)
        let frame = CTFramesetterCreateFrame(fs, CFRange(location: 0, length: 0), path, nil)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        guard !lines.isEmpty else { return nil }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: lines.count), &origins)
        // Find the line whose rect contains the point (y grows downward in
        // the flipped view; CTLine rects are bottom-up within the frame).
        let flippedY = CGFloat(cachedContentPixels) / scale - point.y
        for (i, line) in lines.enumerated() {
            let rect = CTLineGetImageBounds(line, ctxForHitTest())
            let lineTop = origins[i].y + rect.height
            let lineBottom = origins[i].y
            if flippedY <= lineTop && flippedY >= lineBottom {
                let relative = point.x - rect.minX
                let idx = CTLineGetStringIndexForPosition(line, CGPoint(x: relative, y: 0))
                let lineRange = CTLineGetStringRange(line)
                // Extend to the end of the line so a click selects the whole
                // word run the user aimed at; drag selection refines it.
                return NSRange(location: lineRange.location + idx,
                               length: lineRange.length - idx)
            }
        }
        // Point is outside all lines: clamp to the first or last line.
        let firstLine = lines.first!
        let lastLine = lines.last!
        let firstRange = CTLineGetStringRange(firstLine)
        let lastRange = CTLineGetStringRange(lastLine)
        if flippedY > origins.last!.y {
            return NSRange(location: lastRange.location, length: lastRange.length)
        }
        return NSRange(location: firstRange.location, length: firstRange.length)
    }

    /// A CGContext sized for hit-test frame creation (never drawn into).
    private func ctxForHitTest() -> CGContext {
        if let cached = rasterContext { return cached }
        return CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                         bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    /// The most recent rastered transcript, kept for hit-testing and copy.
    private(set) var lastRasteredTranscript: NSAttributedString?

    /// Number of transcript entries (blank-line-separated blocks), for the
    /// VoiceOver child count (R11.3).
    var entryCount: Int {
        let text = (pendingTranscript ?? lastRasteredTranscript)?.string ?? ""
        guard !text.isEmpty else { return 0 }
        let blocks = text.components(separatedBy: "\n\n")
        return max(1, blocks.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count)
    }

    /// Split the mirrored transcript into entry texts for VoiceOver
    /// children (R11.3): role and status are carried by the caller's label.
    func entryTexts() -> [String] {
        let text = (pendingTranscript ?? lastRasteredTranscript)?.string ?? ""
        guard !text.isEmpty else { return [] }
        return text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Scroll in points; converted to backing pixels and clamped during draw.
    func scroll(deltaY: Float) {
        guard scrolls else { return }
        let scale = Float(layoutScale > 0 ? layoutScale : 2)
        // Reversed default: wheel/trackpad direction is inverted for cowcat.ai.
        scrollOffset += deltaY * scale
        pendingScrollFraction = nil
        stickToBottom = false
        scrollDirty = true
        // The texture holds only the visible window, so a scroll needs a fresh
        // raster at the new offset (no-op when the window did not move).
        transcriptDirty = true
    }

    /// Page through the transcript (PageUp/PageDown). Units are pixels, the
    /// same space the draw-time clamp uses.
    func scrollPage(up: Bool) {
        guard scrolls else { return }
        let page = Float(max(1, viewportHeightPixels)) * 0.9
        scrollOffset += up ? -page : page
        pendingScrollFraction = nil
        stickToBottom = false
        scrollDirty = true
        transcriptDirty = true
    }

    /// A short transcript has no scroll range, so scroll commands must not
    /// touch it: dirtying the rasterizer on every wheel/key tick made short
    /// panes churn and falsely detach their Latest banner.
    private var scrolls: Bool {
        ScrollWindow(contentHeight: contentHeightPixels,
                     viewportHeight: max(1, viewportHeightPixels)).maxOffset > 0
    }

    /// Follow streaming output again.
    func scrollToBottom() {
        // When the content fits, it is already at the bottom by definition;
        // leave `stickToBottom` true (the draw path re-anchors as soon as the
        // text grows past the viewport) without dirtying anything.
        pendingScrollFraction = nil
        guard scrolls else {
            stickToBottom = true
            return
        }
        stickToBottom = true
        scrollDirty = true
        transcriptDirty = true
    }

    /// Jump to the top and stop following new content.
    /// Forces the transcript to be re-laid out at the next drawable size.
    /// The rebuild path (`rebuildTranscriptIfNeeded`) is gated on
    /// `transcriptDirty`, so nulling the texture alone would leave the pane a
    /// black clear color on resize: the layout must also re-mark the transcript
    /// dirty or the next draw bails out before re-rasterising.
    func invalidateLayout() {
        // Force a fresh evaluation on the next draw. The texture is deliberately
        // NOT nulled: keeping the previous frame on screen (stretched) while a
        // new-sized raster is produced is what stops the black flash / flicker
        // on every layout pass (window resize, zoom, split drag, restore).
        refreshViewportSize()
        lastTranscriptHash = ""
        lastRasterKey = ""
        transcriptDirty = true
    }

    /// The visible size of the pane in backing pixels. This is derived from the
    /// attached view's bounds, not from the Metal drawable: during and right
    /// after a SwiftUI resize the drawable can still carry the previous (larger)
    /// height, and using that as the viewport makes the scroll window taller
    /// than the visible pane — the bottom of the transcript then sits below the
    /// pane's lower edge. Bounds are the truth of what the user can see.
    private func refreshViewportSize(fallback: MTLTexture? = nil) {
        if let view = attachedView,
           view.bounds.width > 0.5, view.bounds.height > 0.5 {
            let scale = view.window?.backingScaleFactor ?? (layoutScale > 0 ? layoutScale : 2)
            viewportWidthPixels = max(1, Int((view.bounds.width * scale).rounded()))
            viewportHeightPixels = max(1, Int((view.bounds.height * scale).rounded()))
        } else if let fallback {
            viewportWidthPixels = fallback.width
            viewportHeightPixels = fallback.height
        }
    }

    func scrollToTop() {
        guard scrolls else { return }
        pendingScrollFraction = nil
        scrollOffset = 0
        stickToBottom = false
        scrollDirty = true
        transcriptDirty = true
    }

    // MARK: - Scrollbar metrics

    struct ScrollMetrics {
        let value: Double      // 0 = top, 1 = bottom
        let proportion: CGFloat
        let enabled: Bool
    }

    func scrollMetrics() -> ScrollMetrics {
        let viewport = max(1, viewportHeightPixels)
        let window = ScrollWindow(contentHeight: contentHeightPixels,
                                  viewportHeight: viewport)
        guard window.maxOffset > 0 else {
            return ScrollMetrics(value: 0, proportion: 1, enabled: false)
        }
        let value = window.fraction(offset: Int(scrollOffset.rounded()))
        let proportion = min(1, Double(viewport) / Double(max(1, contentHeightPixels)))
        return ScrollMetrics(value: value, proportion: CGFloat(proportion),
                             enabled: true)
    }

    func notifyUserScroll() {
        let metrics = scrollMetrics()
        // A short pane with no scroll range cannot detach: reporting 0 here
        // used to flip its banner to "Latest" after a harmless wheel tick.
        guard metrics.enabled else { return }
        onUserScroll?(metrics.value)
    }

    func setScrollFraction(_ fraction: Double) {
        let clamped = min(1, max(0, fraction))
        guard scrolls else {
            // Layout is not known yet (or the content fits): remember a
            // detached position and apply it once a scroll range exists.
            pendingScrollFraction = clamped < 1.0 ? clamped : nil
            if clamped >= 1.0 { stickToBottom = true }
            return
        }
        pendingScrollFraction = nil
        let window = ScrollWindow(contentHeight: contentHeightPixels,
                                  viewportHeight: max(1, viewportHeightPixels))
        scrollOffset = Float(window.offset(fraction: clamped))
        stickToBottom = clamped >= 1.0
        scrollDirty = true
        transcriptDirty = true
    }

    private func rebuildTranscriptIfNeeded(force: Bool = false) {
        guard transcriptDirty else { return }
        if !force && !scrollDirty {
            // Coalesce rasterization to ~30 Hz during streaming. Scroll-only
            // updates bypass this so a drag follows the pointer at full rate.
            let now = Date()
            let interval = 1.0 / 30.0
            let elapsed = now.timeIntervalSince(lastTextureBuild)
            if elapsed < interval {
                // Defer to the end of the throttle window; paused views draw only
                // on demand, so without this the last tokens would never appear.
                // At most ONE deferral is ever outstanding: every throttled draw
                // used to schedule its own timer, a self-amplifying storm of
                // asyncAfter callbacks during streaming.
                if !deferralPending {
                    deferralPending = true
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + (interval - elapsed)) { [weak self] in
                        guard let self else { return }
                        self.deferralPending = false
                        guard self.transcriptDirty else { return }
                        self.attachedView?.needsDisplay = true
                    }
                }
                return
            }
            lastTextureBuild = now
        }
        // Resize coalescing: runs while transcriptDirty is still true, so the
        // early return during an active drag keeps showing the last good frame
        // (the texture is never nulled) and re-runs once the size has settled.
        if let view = attachedView {
            // Layout width from the view's visible bounds (backing pixels), not
            // the drawable: a lagging drawable after a resize used to lay text
            // out at the old width and mis-anchor the bottom of the pane.
            let scale = view.window?.backingScaleFactor ?? 2
            let pixels = Int((view.bounds.width * scale).rounded())
            if pixels > 0, pixels != targetWidthPixels {
                let wasSettled = targetWidthPixels != 0
                targetWidthPixels = pixels
                targetScale = scale
                // A brand-new pane (nothing rastered yet) or an explicit
                // invalidate must raster immediately; only an actual size
                // change while content is shown starts the debounce timer.
                lastResizeDate = wasSettled ? Date() : Date.distantPast
                resizeRedrawScheduled = false
            }
            if targetWidthPixels != layoutWidthPixels {
                if Date().timeIntervalSince(lastResizeDate) >= Self.resizeDebounceInterval {
                    // Size settled: adopt the final width once. The old texture
                    // keeps drawing while the new-sized texture is produced.
                    layoutWidthPixels = targetWidthPixels
                    layoutScale = targetScale
                    lastTranscriptHash = ""
                    lastRasterKey = ""
                } else {
                    // Still resizing: schedule exactly one redraw once the size
                    // has been stable, then resume the rebuild.
                    let delay = Self.resizeDebounceInterval
                        - Date().timeIntervalSince(lastResizeDate)
                    if !resizeRedrawScheduled {
                        resizeRedrawScheduled = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            self?.resizeRedrawScheduled = false
                            self?.attachedView?.needsDisplay = true
                        }
                    }
                    return   // transcriptDirty stays true; previous frame stays up
                }
            }
        }
        scrollDirty = false
        transcriptDirty = false
        // `setTranscript` already windows very long transcripts to <= ~250k chars,
        // so `pendingTranscript` is always bounded here (no duplicate trimming).
        guard let attr = pendingTranscript else { return }
        lastRasteredTranscript = attr

        let digest = transcriptDigest(attr.string)
        // The texture is an overscan slice (2x viewport): scrolling inside it
        // only changes the sampled sub-rect, so no re-raster is needed.
        let offset = Int(max(0, scrollOffset).rounded())
        let pending = pendingScrollFraction
        let followBottom = stickToBottom && pending == nil
        let key = "\(transcriptGeneration)|\(digest)|\(layoutWidthPixels)|\(Int(layoutScale * 100))|\(viewportHeightPixels)"
        let viewport = max(64, viewportHeightPixels)
        let expectedOffset = followBottom
            ? max(0, contentHeightPixels - viewport) : offset
        let reusable = pending == nil && key == lastRasterKey && transcriptTexture != nil
            && expectedOffset >= textureStartPixels
            && expectedOffset + viewport <= textureStartPixels + textureHeightPixels
        if reusable { return }
        let width = layoutWidthPixels > 0 ? layoutWidthPixels : Self.transcriptWidth
        let scale = layoutWidthPixels > 0 ? layoutScale : 1
        if synchronousRaster {
            if let result = rasterize(attr, width: width, scale: scale,
                                      offsetPixels: offset, followBottom: followBottom,
                                      fraction: pending, viewportPixels: viewport,
                                      displayed: transcriptTexture, layoutKey: key) {
                transcriptTexture = result.texture
                textureStartPixels = result.start
                textureHeightPixels = result.height
                contentHeightPixels = result.contentHeight
                lastRasterKey = key
                applyResolvedScroll(result)
            }
            return
        }
        requestRaster(attr, width: width, scale: scale, offsetPixels: offset,
                      followBottom: followBottom, fraction: pending,
                      viewportPixels: viewport, layoutKey: key)
    }

    /// The result of one windowed rasterisation, published on the main thread.
    private struct RasterResult {
        let texture: MTLTexture
        let width: Int
        let height: Int
        let start: Int
        let contentHeight: Int
        let resolvedOffset: Int
        let appliedFraction: Double?
    }

    /// If this raster resolved a deferred scroll fraction, adopt its offset.
    private func applyResolvedScroll(_ result: RasterResult) {
        guard let applied = result.appliedFraction,
              pendingScrollFraction == applied else { return }
        pendingScrollFraction = nil
        scrollOffset = Float(result.resolvedOffset)
        stickToBottom = applied >= 1.0
    }

    /// Queues a background rasterisation. The previous texture keeps drawing
    /// meanwhile, so a slow raster can never block a frame. One raster at a
    /// time: content that changes while a raster runs simply marks the
    /// transcript dirty again and is picked up when the in-flight one lands,
    /// which keeps background CPU and texture memory bounded.
    private func requestRaster(_ attr: NSAttributedString, width: Int, scale: CGFloat,
                               offsetPixels: Int, followBottom: Bool,
                               fraction: Double?, viewportPixels: Int,
                               layoutKey: String) {
        guard !rasterInFlight else {
            // Let the in-flight raster land, then redraw: transcriptDirty makes
            // the next draw request the latest content/offset.
            transcriptDirty = true
            return
        }
        rasterGeneration += 1
        let generation = rasterGeneration
        lastRasterKey = layoutKey
        let snapshot = NSAttributedString(attributedString: attr)
        // Captured on the main thread: the raster must never write into the
        // texture the GPU may be sampling right now (ping-pong).
        let displayed = transcriptTexture
        rasterInFlight = true
        rasterQueue.async { [weak self] in
            guard let self else { return }
            let result = self.rasterize(snapshot, width: width, scale: scale,
                                        offsetPixels: offsetPixels,
                                        followBottom: followBottom,
                                        fraction: fraction,
                                        viewportPixels: viewportPixels,
                                        displayed: displayed,
                                        layoutKey: layoutKey)
            DispatchQueue.main.async {
                self.rasterInFlight = false
                guard generation == self.rasterGeneration else {
                    // Superseded while in flight: redo with the latest text.
                    self.attachedView?.needsDisplay = true
                    return
                }
                if let result {
                    self.transcriptTexture = result.texture
                    self.textureStartPixels = result.start
                    self.textureHeightPixels = result.height
                    self.contentHeightPixels = result.contentHeight
                    self.applyResolvedScroll(result)
                }
                // Content changed while this raster ran: draw again so the
                // dirty flag triggers a fresh raster.
                self.attachedView?.needsDisplay = true
            }
        }
    }

    private func transcriptDigest(_ s: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(s.prefix(512).utf8))
        hasher.update(data: Data(s.suffix(4096).utf8))
        var length = UInt64(s.utf8.count)
        withUnsafeBytes(of: &length) { raw in
            hasher.update(data: Data(raw))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Off-main-thread rasterisation: builds one viewport-sized overscan slice
    /// as a Metal texture on the raster queue. Touches only queue-confined state
    /// plus the MTLDevice, which is thread-safe; the result is published on the
    /// main thread by the caller, so nothing half-drawn is ever sampled.
    ///
    /// The frame is laid out against the full document and translated/clipped
    /// into the slice. CoreText always lays out from the top of the path it is
    /// given, so a slice-height path would redraw the start of the transcript at
    /// every scroll offset.
    private func rasterize(_ attr: NSAttributedString, width: Int, scale: CGFloat,
                           offsetPixels: Int, followBottom: Bool,
                           fraction: Double?, viewportPixels: Int,
                           displayed: MTLTexture?,
                           layoutKey: String) -> RasterResult? {
        let inset = Self.transcriptInset
        let widthPoints = CGFloat(width) / scale
        let framesetter: CTFramesetter
        let contentPixels: Int
        if layoutKey == cachedFramesetterKey, let cached = cachedFramesetter,
           cachedContentPixels > 0 {
            framesetter = cached
            contentPixels = cachedContentPixels
        } else {
            framesetter = CTFramesetterCreateWithAttributedString(attr)
            contentPixels = Self.fittedContentPixels(
                framesetter: framesetter, text: attr.string as NSString,
                widthPoints: widthPoints, scale: scale)
            cachedFramesetter = framesetter
            cachedFramesetterKey = layoutKey
            cachedContentPixels = contentPixels
        }
        let contentPoints = CGFloat(contentPixels) / scale

        // Resolve the scroll target against the freshly measured content: when
        // following output the bottom moved, and a deferred detached fraction
        // can only be honoured once the height is known.
        let viewport = max(64, viewportPixels)
        let maxOffset = max(0, contentPixels - viewport)
        let wantedOffset: Int
        let appliedFraction: Double?
        if let fraction {
            let clamped = min(1, max(0, fraction))
            wantedOffset = min(maxOffset, Int((clamped * Double(maxOffset)).rounded()))
            appliedFraction = (maxOffset > 0 || clamped >= 1.0) ? clamped : nil
        } else if followBottom {
            wantedOffset = maxOffset
            appliedFraction = nil
        } else {
            wantedOffset = min(maxOffset, max(0, offsetPixels))
            appliedFraction = nil
        }

        // Overscan: texture is 2x the viewport, centred on the wanted offset,
        // so a small scroll re-samples instead of re-rasterising.
        let slicePixels = min(contentPixels, viewport * 2)
        let maxStart = max(0, contentPixels - slicePixels)
        let startPixels = min(max(0, wantedOffset - (slicePixels - viewport) / 2), maxStart)

        let fullPath = CGPath(
            rect: CGRect(x: inset, y: inset,
                         width: max(1, widthPoints - inset * 2),
                         height: max(1, contentPoints - inset * 2)),
            transform: nil)

        let ctx: CGContext
        if let cached = rasterContext, rasterContextHeight == slicePixels,
           rasterContextWidth == width {
            ctx = cached
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: slicePixels))
        } else {
            guard let created = CGContext(
                data: nil, width: width, height: slicePixels,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx = created
            rasterContext = created
            rasterContextHeight = slicePixels
            rasterContextWidth = width
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: slicePixels))
        }

        // Map document y into the slice: the texture's v=1 edge is the top of
        // the slice and v=0 the bottom (see encodeScene's sampling).
        let startPoints = CGFloat(startPixels) / scale
        let slicePoints = CGFloat(slicePixels) / scale
        let windowTop = contentPoints - startPoints
        let windowBottom = max(0, windowTop - slicePoints)

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: CGFloat(slicePixels))
        ctx.scaleBy(x: scale, y: -scale)          // draw in points, 1:1
        ctx.translateBy(x: 0, y: -windowBottom)   // put the window at the origin
        let clip = CGPath(
            rect: CGRect(x: 0, y: windowBottom, width: widthPoints, height: slicePoints),
            transform: nil)
        ctx.addPath(clip)
        ctx.clip()

        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), fullPath, nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()

        guard let data = ctx.data else { return nil }
        // Reuse a pooled texture of the same size instead of allocating a
        // viewport-sized texture per raster (several MB of churn at 30 Hz).
        // The texture currently on screen is off-limits: the GPU may still be
        // sampling it, so the pool entry matching `displayed` is skipped.
        let tex: MTLTexture
        if let reusable = rasterTexturePool.first(where: {
            $0.width == width && $0.height == slicePixels && $0 !== displayed
        }) {
            tex = reusable
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: width, height: slicePixels,
                mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            tex = created
            rasterTexturePool.append(created)
            if rasterTexturePool.count > 4 {
                // Size change (resize/zoom): drop textures of the old geometry.
                rasterTexturePool.removeAll {
                    $0.width != width || $0.height != slicePixels
                }
            }
        }
        tex.replace(region: MTLRegionMake2D(0, 0, width, slicePixels),
                    mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
        return RasterResult(texture: tex, width: width, height: slicePixels,
                            start: startPixels, contentHeight: contentPixels,
                            resolvedOffset: wantedOffset,
                            appliedFraction: appliedFraction)
    }

    /// Measures the height of the laid-out transcript and verifies the frame
    /// actually covers every visible character. CoreText's suggested height can
    /// come back a few points short, which used to drop or clip the final line —
    /// the bottom of the pane's text. Grow the document until the frame reports
    /// the whole text, so the bottom is never cut off.
    private static func fittedContentPixels(framesetter: CTFramesetter,
                                            text: NSString,
                                            widthPoints: CGFloat,
                                            scale: CGFloat) -> Int {
        let inset = transcriptInset
        let pathWidth = max(1, widthPoints - inset * 2)
        var fit = CFRange()
        let probe = CGSize(width: pathWidth, height: transcriptProbeHeight)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil, probe, &fit)
        var pixels = max(64, Int(ceil((suggested.height + inset * 2) * scale)))
        if fit.length < text.length, fit.length > 0 {
            // The suggestion did not fit every character: scale up first so the
            // verification loop converges in one or two steps.
            let ratio = Double(text.length) / Double(fit.length)
            pixels = max(pixels, Int(ceil(Double(pixels) * ratio)) + Int(ceil(scale * 4)))
        }
        let step = max(4, Int(ceil(scale * 4)))
        for _ in 0..<128 {
            let pathHeight = max(1, CGFloat(pixels) / scale - inset * 2)
            let path = CGPath(rect: CGRect(x: inset, y: inset,
                                           width: pathWidth, height: pathHeight),
                              transform: nil)
            let frame = CTFramesetterCreateFrame(
                framesetter, CFRange(location: 0, length: 0), path, nil)
            if coversAll(visible: CTFrameGetVisibleStringRange(frame), text: text) { break }
            pixels += step
        }
        return pixels
    }

    /// True when the visible range reaches every non-whitespace character:
    /// trailing newlines have no glyphs, so requiring the full length would
    /// grow the document forever.
    private static func coversAll(visible: CFRange, text: NSString) -> Bool {
        if text.length == 0 { return true }
        if visible.length <= 0 { return false }
        let end = visible.location + visible.length
        if end >= text.length { return true }
        let rest = text.substring(from: end)
        return rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Small ring of raster targets, rasterQueue-confined; see rasterize().
    private var rasterTexturePool: [MTLTexture] = []

    // Queue-confined bitmap context cache for the windowed raster.
    private var rasterContext: CGContext?
    private var rasterContextWidth = 0
    private var rasterContextHeight = 0

    // MARK: - Scene encoding

    private func encodeScene(into cb: MTLCommandBuffer,
                             pass: MTLRenderPassDescriptor,
                             forceRebuild: Bool = false) {
        refreshViewportSize(fallback: pass.colorAttachments[0].texture)
        rebuildTranscriptIfNeeded(force: forceRebuild)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        // Solid black background: the render pass clear color is black and no
        // background geometry is drawn; only the transcript quad is rendered.
        if let pso = textPSO, let tex = transcriptTexture,
           let target = pass.colorAttachments[0].texture {
            // Visible viewport in backing pixels (see refreshViewportSize). The
            // quad is mapped in viewport space; the drawable only supplies the
            // render target, so a drawable that lags a layout change cannot push
            // the transcript's bottom out of view.
            let vw = Float(max(1, viewportWidthPixels > 0 ? viewportWidthPixels : target.width))
            let vh = Float(max(1, viewportHeightPixels > 0 ? viewportHeightPixels : target.height))
            // 1:1 pixel mapping: the texture is laid out at this exact width, so
            // the pane width only changes the visible terminal area.
            let contentW = min(Float(tex.width), vw)
            let maxOff = max(0, contentHeightPixels - Int(vh))
            scrollOffset = min(max(0, scrollOffset), Float(maxOff))
            if stickToBottom {
                scrollOffset = Float(maxOff)   // follow streaming output
            } else if scrollOffset >= Float(maxOff) {
                stickToBottom = true           // re-stick on return to bottom
            }
            // Sample the visible sub-rect of the overscan texture (or the whole
            // texture for a short transcript).
            let texH = Float(max(1, tex.height))
            let relTop = min(max(0, scrollOffset - Float(textureStartPixels)),
                             max(0, texH - vh))
            let visibleH = min(vh, texH - relTop)
            let top: Float = 1
            let bottom = 1 - 2 * visibleH / vh
            let left: Float = -1
            let right = -1 + 2 * contentW / vw
            let verts: [SIMD2<Float>] = [
                SIMD2<Float>(left, bottom), SIMD2<Float>(right, bottom),
                SIMD2<Float>(left, top), SIMD2<Float>(right, top),
            ]
            let vTop = 1 - relTop / texH
            let vBottom = 1 - (relTop + visibleH) / texH
            let uvs: [SIMD2<Float>] = [
                SIMD2<Float>(0, vBottom), SIMD2<Float>(1, vBottom),
                SIMD2<Float>(0, vTop), SIMD2<Float>(1, vTop),
            ]
            enc.setRenderPipelineState(pso)
            verts.withUnsafeBytes { buf in
                if let p = buf.baseAddress {
                    enc.setVertexBytes(p, length: buf.count, index: 0)
                }
            }
            uvs.withUnsafeBytes { buf in
                if let p = buf.baseAddress {
                    enc.setVertexBytes(p, length: buf.count, index: 1)
                }
            }
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        attachedView = view
        layoutWidthPixels = 0      // re-lay out at the new width on next draw
        view.needsDisplay = true   // on-demand mode: redraw after a resize
    }

    func draw(in view: MTKView) {
        attachedView = view
        guard let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let cb = queue.makeCommandBuffer() else { return }
        encodeScene(into: cb, pass: pass)
        cb.present(drawable)
        cb.commit()
    }

    // MARK: - Offscreen rendering

    func renderOffscreen(width: Int, height: Int) -> OffscreenFrame? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let target = device.makeTexture(descriptor: desc) else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor =
            MTLClearColor(red: 0.043, green: 0.043, blue: 0.039, alpha: 1)

        let rowBytes = width * 4
        guard let readback = device.makeBuffer(
            length: rowBytes * height, options: .storageModeShared) else { return nil }

        // Lay the transcript out at the offscreen target's width so the 1:1
        // draw fills it exactly (the on-screen path does the same from the
        // MTKView drawable size).
        let savedWidth = layoutWidthPixels
        let savedScale = layoutScale
        layoutWidthPixels = width
        layoutScale = 1
        synchronousRaster = true
        transcriptTexture = nil
        lastTranscriptHash = ""
        lastRasterKey = ""

        guard let cb = queue.makeCommandBuffer() else { return nil }
        encodeScene(into: cb, pass: pass, forceRebuild: true)
        guard let blit = cb.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: readback, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes,
                  destinationBytesPerImage: rowBytes * height)
        blit.endEncoding()

        layoutWidthPixels = savedWidth
        layoutScale = savedScale
        synchronousRaster = false
        transcriptTexture = nil
        lastTranscriptHash = ""
        lastRasterKey = ""

        let t0 = CFAbsoluteTimeGetCurrent()
        cb.commit()
        cb.waitUntilCompleted()
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        pixels.withUnsafeMutableBytes { dest in
            if let d = dest.baseAddress {
                memcpy(d, readback.contents(), rowBytes * height)
            }
        }
        return OffscreenFrame(pixels: pixels, width: width, height: height, renderMS: ms)
    }

    /// Render `frames` offscreen frames and return average and p95 timings (ms).
    func runPerf(frames: Int, width: Int, height: Int) -> (avgMS: Double, p95MS: Double) {
        var times: [Double] = []
        for _ in 0..<frames {
            if let f = renderOffscreen(width: width, height: height) {
                times.append(f.renderMS)
            }
        }
        guard !times.isEmpty else { return (0, 0) }
        let avg = times.reduce(0, +) / Double(times.count)
        let sorted = times.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return (avg, p95)
    }
}
