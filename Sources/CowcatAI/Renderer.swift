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
    private static let transcriptMaxHeight = 8192
    private static let transcriptInset: CGFloat = 24

    let device: MTLDevice
    let queue: MTLCommandQueue
    private(set) var textPSO: MTLRenderPipelineState?
    private var transcriptTexture: MTLTexture?
    private var cachedContext: CGContext?
    private var cachedHeight = 0
    private var cachedWidth = 0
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
    private var backTexture: MTLTexture?
    private var backHeight = 0
    private var backWidth = 0
    /// Offscreen/self-test renders must be synchronous and deterministic.
    var synchronousRaster = false

    /// Viewport-relative layout: the texture holds only the visible window of
    /// text (plus nothing else), so a flush costs a viewport-sized raster
    /// instead of the whole transcript. `contentHeightPixels` keeps scroll
    /// maths honest, `lastRasterKey` skips redundant work.
    private var viewportHeightPixels = 0
    private var contentHeightPixels = 0
    private var lastRasterKey = ""
    private var pendingTranscript: NSAttributedString?
    private var transcriptDirty = true
    /// Coalesces throttle deferrals; see rebuildTranscriptIfNeeded.
    private var deferralPending = false
    private var lastTranscriptHash = ""
    private var lastTextureBuild = Date.distantPast
    private var scrollOffset: Float = 0
    private var stickToBottom = true
    /// Set from the MTKView delegate callbacks so a throttled rebuild can ask
    /// for exactly one more on-demand draw instead of stranding dirty text.
    private weak var attachedView: MTKView?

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
        // Hard safety cap only: the app's token-aware window (ChatModel) keeps
        // transcripts well below this; huge inputs still must not blow memory.
        if attr.length > 800_000 {
            let tail = attr.attributedSubstring(
                from: NSRange(location: attr.length - 700_000, length: 700_000))
            let marker = NSMutableAttributedString(
                string: "... earlier context trimmed ...\n\n",
                attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                             .foregroundColor: NSColor(calibratedWhite: 0.70, alpha: 1.0)])
            marker.append(tail)
            pendingTranscript = marker
        } else {
            pendingTranscript = attr
        }
        transcriptDirty = true
    }

    /// Scroll in points; clamped to the content height during draw.
    func scroll(deltaY: Float) {
        scrollOffset -= deltaY * 2
        stickToBottom = false
        // The texture holds only the visible window, so a scroll needs a fresh
        // raster at the new offset (no-op when the window did not move).
        transcriptDirty = true
    }

    /// Page through the transcript (PageUp/PageDown). Units are pixels, the
    /// same space the draw-time clamp uses.
    func scrollPage(up: Bool) {
        let page = Float(max(1, viewportHeightPixels)) * 0.9
        scrollOffset += up ? -page : page
        stickToBottom = false
        transcriptDirty = true
    }

    /// Follow streaming output again.
    func scrollToBottom() {
        stickToBottom = true
        transcriptDirty = true
    }

    /// Jump to the top and stop following new content.
    /// Forces the transcript to be re-laid out at the next drawable size.
    /// The rebuild path (`rebuildTranscriptIfNeeded`) is gated on
    /// `transcriptDirty`, so nulling the texture alone would leave the pane a
    /// black clear color on resize: the layout must also re-mark the transcript
    /// dirty or the next draw bails out before re-rasterising.
    func invalidateLayout() {
        layoutWidthPixels = 0
        transcriptTexture = nil
        lastTranscriptHash = ""
        transcriptDirty = true
    }

    func scrollToTop() {
        scrollOffset = 0
        stickToBottom = false
        transcriptDirty = true
    }

    private func rebuildTranscriptIfNeeded(force: Bool = false) {
        guard transcriptDirty else { return }
        if !force {
            // Coalesce rasterization to ~30 Hz during streaming; scrolling and
            // discrete updates stay instant because they don't change text.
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
        transcriptDirty = false
        // `setTranscript` already windows very long transcripts to <= ~250k chars,
        // so `pendingTranscript` is always bounded here (no duplicate trimming).
        guard let attr = pendingTranscript else { return }

        // Append-friendly digest: length + head + tail only. The transcript is
        // append-only (or windowed), so this detects changes without hashing
        // the whole string on every frame.
        // A width change (divider drag / window resize) re-lays out the text at
        // the new pixel width; glyph size stays fixed at the chosen point size.
        if let view = attachedView {
            let pixels = Int(view.drawableSize.width.rounded())
            if pixels > 0, pixels != layoutWidthPixels {
                layoutWidthPixels = pixels
                layoutScale = view.window?.backingScaleFactor ?? 2
                lastTranscriptHash = ""
                transcriptTexture = nil
            }
        }

        let digest = transcriptDigest(attr.string)
        // Scroll position is part of the key: the texture is a viewport slice,
        // so moving the view needs a new window rasterised.
        let offset = Int(max(0, scrollOffset).rounded())
        let key = "\(digest)|\(layoutWidthPixels)|\(Int(layoutScale * 100))|\(viewportHeightPixels)|\(offset)"
        if key == lastRasterKey, transcriptTexture != nil { return }
        lastRasterKey = key
        if synchronousRaster {
            transcriptTexture = renderTranscriptTexture(attr)
            return
        }
        requestRaster(attr, offsetPixels: offset)
    }

    /// Queues a background rasterisation. The previous texture keeps drawing
    /// meanwhile, so a slow raster can never block a frame. One raster at a
    /// time: content that changes while a raster runs simply marks the
    /// transcript dirty again and is picked up when the in-flight one lands,
    /// which keeps background CPU and texture memory bounded.
    private func requestRaster(_ attr: NSAttributedString, offsetPixels: Int) {
        guard !rasterInFlight else {
            transcriptDirty = true
            return
        }
        rasterGeneration += 1
        let generation = rasterGeneration
        let snapshot = NSAttributedString(attributedString: attr)
        let width = layoutWidthPixels > 0 ? layoutWidthPixels : Self.transcriptWidth
        let scale = layoutWidthPixels > 0 ? layoutScale : 1
        // Captured on the main thread: the raster must never write into the
        // texture the GPU may be sampling right now (ping-pong).
        let displayed = transcriptTexture
        rasterInFlight = true
        rasterQueue.async { [weak self] in
            guard let self else { return }
            let result = self.rasterize(snapshot, width: width, scale: scale,
                                        offsetPixels: offsetPixels,
                                        viewportPixels: self.viewportHeightPixels,
                                        displayed: displayed)
            DispatchQueue.main.async {
                self.rasterInFlight = false
                guard generation == self.rasterGeneration else {
                    // Superseded while in flight: redo with the latest text.
                    self.attachedView?.needsDisplay = true
                    return
                }
                if let (texture, w, h) = result {
                    self.transcriptTexture = texture
                    self.backWidth = w
                    self.backHeight = h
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

    /// Off-main-thread rasterisation: builds the bitmap and its Metal texture on
    /// the raster queue. Touches only queue-confined state plus the MTLDevice,
    /// which is thread-safe; the result is published on the main thread by the
    /// caller, so nothing half-drawn is ever sampled.
    /// Viewport rasterisation. Lays out the transcript to learn its height,
    /// then creates a CoreText frame whose path covers only the visible window
    /// and translates the context so that window lands in the texture. Only the
    /// visible lines are ever drawn or uploaded.
    private func rasterize(_ attr: NSAttributedString, width: Int, scale: CGFloat,
                           offsetPixels: Int,
                           viewportPixels: Int,
                           displayed: MTLTexture?) -> (MTLTexture, Int, Int)? {
        let inset = Self.transcriptInset
        let widthPoints = CGFloat(width) / scale
        let framesetter = CTFramesetterCreateWithAttributedString(attr)

        // Full-content height (points). One layout pass; the same information
        // the old code needed to size its whole-transcript texture.
        var fit = CFRange()
        let probe = CGSize(width: widthPoints - inset * 2,
                           height: CGFloat(Self.transcriptMaxHeight))
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil, probe, &fit)
        let contentPoints = suggested.height + inset * 2
        let contentPixels = max(64, Int(ceil(contentPoints * scale)))
        contentHeightPixels = contentPixels

        // Texture covers the viewport (or the whole content when it is short).
        let viewport = max(64, viewportPixels)
        let slicePixels = min(contentPixels, viewport)
        let maxOffset = max(0, contentPixels - slicePixels)
        let offset = min(max(0, offsetPixels), maxOffset)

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

        // Path coordinates are bottom-up: the window starts `offset` from the
        // top of the content and is `slicePixels` tall.
        let offsetPoints = CGFloat(offset) / scale
        let slicePoints = CGFloat(slicePixels) / scale
        let windowTop = contentPoints - inset - offsetPoints
        let windowBottom = max(inset, windowTop - slicePoints)
        let pathRect = CGRect(x: inset, y: windowBottom,
                              width: max(1, widthPoints - inset * 2),
                              height: max(1, windowTop - windowBottom))

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: CGFloat(slicePixels))
        ctx.scaleBy(x: scale, y: -scale)          // draw in points, 1:1
        ctx.translateBy(x: 0, y: -windowBottom)   // put the window at the origin

        let path = CGPath(rect: pathRect, transform: nil)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), path, nil)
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
        return (tex, width, slicePixels)
    }

    /// Small ring of raster targets, rasterQueue-confined; see rasterize().
    private var rasterTexturePool: [MTLTexture] = []

    // Queue-confined bitmap context cache for the windowed raster.
    private var rasterContext: CGContext?
    private var rasterContextWidth = 0
    private var rasterContextHeight = 0

    private func renderTranscriptTexture(_ attr: NSAttributedString,
                                         allowTailRetry: Bool = true) -> MTLTexture? {
        // Physical pixels for the texture; point-space for layout/drawing.
        let width = layoutWidthPixels > 0 ? layoutWidthPixels : Self.transcriptWidth
        let scale = layoutWidthPixels > 0 ? layoutScale : 1
        let widthPoints = CGFloat(width) / scale
        let inset = Self.transcriptInset
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        var fitRange = CFRange()
        let constraint = CGSize(width: widthPoints - inset * 2,
                                height: CGFloat(Self.transcriptMaxHeight) - inset * 2)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil, constraint, &fitRange)
        let overflows = fitRange.length > 0 && fitRange.length < attr.length
        if overflows && allowTailRetry {
            // Never silently drop the newest lines: re-render the tail instead.
            let start = max(0, attr.length - fitRange.length)
            let tail = NSMutableAttributedString(string: TranscriptBuilder.trimMarker,
                                                 attributes: attr.length > start
                                                    ? attr.attributes(at: start, effectiveRange: nil)
                                                    : nil)
            tail.append(attr.attributedSubstring(
                from: NSRange(location: start, length: attr.length - start)))
            return renderTranscriptTexture(tail, allowTailRetry: false)
        }
        let height = max(64, min(Self.transcriptMaxHeight,
                                 Int(ceil((suggested.height + inset * 2) * scale))))

        // Reuse the bitmap context when the height is unchanged: the transcript
        // usually sits at the same size while streaming, and a fresh 4-16 MiB
        // allocation per rebuild is pure churn.
        let ctx: CGContext
        if let cached = cachedContext, cachedHeight == height, cachedWidth == width {
            ctx = cached
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        } else {
            guard let created = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx = created
            cachedContext = created
            cachedHeight = height
            cachedWidth = width
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.textMatrix = .identity
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: scale, y: -scale)      // draw in points, 1:1 on screen
        }

        let heightPoints = CGFloat(height) / scale
        let path = CGPath(rect: CGRect(x: inset, y: inset,
                                       width: widthPoints - inset * 2,
                                       height: heightPoints - inset * 2),
                          transform: nil)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)

        guard let data = ctx.data else { return nil }
        let tex: MTLTexture
        if let existing = transcriptTexture,
           existing.width == width, existing.height == height {
            tex = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
            desc.usage = [.shaderRead]
            // Apple Silicon unified memory: shared textures avoid a managed
            // staging copy and an explicit synchronize.
            desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            tex = created
        }
        tex.replace(region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
        return tex
    }

    // MARK: - Scene encoding

    private func encodeScene(into cb: MTLCommandBuffer,
                             pass: MTLRenderPassDescriptor,
                             forceRebuild: Bool = false) {
        if let target = pass.colorAttachments[0].texture {
            viewportHeightPixels = target.height
        }
        rebuildTranscriptIfNeeded(force: forceRebuild)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        // Solid black background: the render pass clear color is black and no
        // background geometry is drawn; only the transcript quad is rendered.
        if let pso = textPSO, let tex = transcriptTexture,
           let target = pass.colorAttachments[0].texture {
            let vw = Float(target.width)
            let vh = Float(target.height)
            // 1:1 pixel mapping: the texture is laid out at this exact width, so
            // the pane width only changes the visible terminal area.
            let contentW = min(Float(tex.width), vw)
            let maxOff = max(0, contentHeightPixels - Int(vh))
            scrollOffset = min(max(0, scrollOffset), Float(maxOff))
            if stickToBottom {
                scrollOffset = Float(maxOff)   // follow streaming output
            } else if scrollOffset >= Float(maxOff) - 1 {
                stickToBottom = true           // re-stick on return to bottom
            }
            // The texture already represents the visible window, so it is drawn
            // 1:1 at the top of the pane; short transcripts simply occupy fewer
            // pixels and stay top-anchored.
            let topPixels: Float = 0
            let bottomPixels = Float(tex.height)
            let left: Float = -1
            let right = -1 + 2 * contentW / vw
            let top = 1 - 2 * topPixels / vh
            let bottom = 1 - 2 * bottomPixels / vh
            let verts: [SIMD2<Float>] = [
                SIMD2<Float>(left, bottom), SIMD2<Float>(right, bottom),
                SIMD2<Float>(left, top), SIMD2<Float>(right, top),
            ]
            enc.setRenderPipelineState(pso)
            verts.withUnsafeBytes { buf in
                if let p = buf.baseAddress {
                    enc.setVertexBytes(p, length: buf.count, index: 0)
                }
            }
            quadUVs.withUnsafeBytes { buf in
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
