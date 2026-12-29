import SwiftUI
import AppKit
import MetalKit

final class ScrollableMTKView: MTKView {
    weak var renderer: MetalRenderer?
    /// Mirrored pane text for the accessibility tree (kept in sync by
    /// `MetalView.updateNSView`). The Metal rasteriser draws into a plain
    /// MTKView, which exposes nothing on its own; these overrides make each
    /// pane's rendered content readable by VoiceOver and AX.
    var accessibleText: String = ""
    /// Accessible name for this pane ("Conversation", "Dispatcher", …).
    var accessiblePaneLabel: String = "Text"
    private let scroller = NSScroller()
    private var hovering = false
    private var scrollerGeneration = 0
    private var hideWork: DispatchWorkItem?
    private var metricsTimer: Timer?

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        configureScroller()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        configureScroller()
    }

    deinit { metricsTimer?.invalidate() }

    private func configureScroller() {
        scroller.scrollerStyle = .overlay
        scroller.controlSize = .small
        scroller.target = self
        scroller.action = #selector(scrollerChanged(_:))
        scroller.autoresizingMask = [.minXMargin, .height]
        scroller.isHidden = true
        addSubview(scroller)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        metricsTimer?.invalidate()
        guard window != nil else { return }
        // Content height changes while streaming; refresh the knob periodically.
        metricsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) {
            [weak self] _ in self?.updateScroller()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        revealScroller()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        scheduleHide()
    }

    override func mouseDown(with event: NSEvent) {
        // Take focus so PageUp/PageDown/Home/End reach this pane.
        window?.makeFirstResponder(self)
        // U4 Task 6b (R11.1): begin a text selection at the click point.
        let point = convert(event.locationInWindow, from: nil)
        selectionStart = renderer?.characterRange(at: point)
        selectedRange = selectionStart
        needsDisplay = true
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = selectionStart,
              let point = renderer?.characterRange(
                  at: convert(event.locationInWindow, from: nil)) else {
            super.mouseDragged(with: event)
            return
        }
        let lo = min(start.location, point.location)
        let hi = max(start.location + start.length, point.location + point.length)
        selectedRange = NSRange(location: lo, length: hi - lo)
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        // Precise devices report points; a classic wheel reports lines. Both
        // paths must move the transcript, or a pane can look unscrollable.
        let delta = event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY
            : event.deltaY * 12
        guard delta != 0 else { return }
        renderer?.scroll(deltaY: Float(delta))
        renderer?.notifyUserScroll()
        needsDisplay = true   // on-demand mode: a scroll must repaint once
        updateScroller()
        revealScroller()
    }

    override func keyDown(with event: NSEvent) {
        // U4 Task 6b: ⌘C copies the selection, ⌘F opens find (R11.1/R11.2).
        if event.modifierFlags.contains(.command) {
            switch event.keyCode {
            case 8: copySelection(); return           // ⌘C
            case 3: beginFind(); return               // ⌘F
            default: break
            }
        }
        switch event.keyCode {
        case 116: renderer?.scrollPage(up: true)      // Page Up
        case 121: renderer?.scrollPage(up: false)     // Page Down
        case 115: renderer?.scrollToTop()             // Home
        case 119: renderer?.scrollToBottom()          // End
        default: super.keyDown(with: event); return
        }
        needsDisplay = true
        renderer?.notifyUserScroll()
        updateScroller()
        revealScroller()
    }

    /// SwiftUI can resize this view without the drawable-size delegate firing
    /// first (window restore, panel resize): re-lay out and clip so a stale
    /// texture can never bleed outside the pane.
    override func layout() {
        super.layout()
        layer?.masksToBounds = true
        renderer?.invalidateLayout()
        layoutScroller()
        needsDisplay = true
    }

    private func layoutScroller() {
        let width: CGFloat = 10   // thin + unobtrusive; overlay style
        scroller.frame = NSRect(x: bounds.width - width - 2, y: 4,
                                width: width, height: max(0, bounds.height - 8))
    }

    private func updateScroller() {
        guard let renderer else { scroller.isHidden = true; return }
        let metrics = renderer.scrollMetrics()
        scroller.isEnabled = metrics.enabled
        scroller.knobProportion = metrics.proportion
        scroller.doubleValue = metrics.value
        // Visibility is owned by reveal/hide; never leave a grey bar when
        // there is nothing left to scroll.
        if !metrics.enabled { scroller.isHidden = true }
    }

    /// Thin, unobtrusive overlay scroller: shown only while the pointer is
    /// over the pane or while the user is actively scrolling, then it fades.
    private func revealScroller() {
        guard let renderer, renderer.scrollMetrics().enabled else { return }
        hideWork?.cancel()
        scrollerGeneration += 1
        scroller.isHidden = false
        scroller.alphaValue = 1
        scheduleHide()
    }

    private func scheduleHide() {
        hideWork?.cancel()
        // Keep visible while hovering; otherwise fade quickly so it never
        // lingers as a grey line after the mouse leaves. A generation token
        // stops a stale hide completion (from a previous fade) from hiding the
        // scroller while it has just been re-revealed by a new hover/scroll.
        let delay: TimeInterval = hovering ? 0.9 : 0.4
        let generation = scrollerGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.hovering, self.scrollerGeneration == generation else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                self.scroller.animator().alphaValue = 0
            } completionHandler: {
                guard !self.hovering, self.scrollerGeneration == generation else { return }
                self.scroller.isHidden = true
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc private func scrollerChanged(_ sender: NSScroller) {
        renderer?.setScrollFraction(sender.doubleValue)
        renderer?.notifyUserScroll()
        needsDisplay = true
        revealScroller()
    }

    // MARK: - U4 Task 6b: selection, copy, find (R11.1/R11.2)

    /// Current selection in mirrored-text coordinates, or nil.
    private(set) var selectedRange: NSRange?
    private var selectionStart: NSRange?
    private let findField = NSTextField()
    private var findMatches: [NSRange] = []
    private var findIndex = 0

    override func mouseUp(with event: NSEvent) {
        // A click without drag keeps the single-line selection (the click
        // selects the line run); a drag refines it. Nothing to clear here.
        super.mouseUp(with: event)
    }

    /// Copy the selection (⌘C) to the pasteboard.
    func copySelection() {
        guard let range = selectedRange,
              let renderer,
              let attr = renderer.lastRasteredTranscript else { return }
        let clamped = NSRange(location: min(range.location, attr.length - 1),
                              length: min(range.length, attr.length - range.location))
        let text = (attr.attributedSubstring(from: clamped)).string
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Open the find bar (⌘F).
    func beginFind() {
        addSubview(findField)
        findField.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            findField.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            findField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            findField.widthAnchor.constraint(equalToConstant: 220),
        ])
        findField.placeholderString = "Find"
        findField.font = .systemFont(ofSize: 12)
        findField.target = self
        findField.action = #selector(findNext(_:))
        findField.stringValue = ""
        findMatches = []
        findIndex = 0
        window?.makeFirstResponder(findField)
    }

    @objc private func findNext(_ sender: NSTextField) {
        let query = sender.stringValue
        guard !query.isEmpty, let renderer,
              let attr = renderer.lastRasteredTranscript else { return }
        let text = attr.string as NSString
        var matches: [NSRange] = []
        var searchLocation = 0
        while searchLocation < text.length {
            let range = text.range(of: query, options: [], range: NSRange(location: searchLocation, length: text.length - searchLocation))
            if range.location == NSNotFound { break }
            matches.append(range)
            searchLocation = range.location + max(1, range.length)
        }
        findMatches = matches
        if matches.isEmpty { return }
        findIndex = findIndex % matches.count
        selectedRange = matches[findIndex]
        findIndex += 1
        needsDisplay = true
    }

    // MARK: - Accessibility (transcript mirror)

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { accessiblePaneLabel }
    override func accessibilityValue() -> Any? {
        accessibleText.isEmpty ? nil : accessibleText as NSString
    }

    /// R11.3: VoiceOver reads each transcript entry separately, in logical
    /// order, instead of one opaque blob.
    override func accessibilityChildren() -> [Any]? {
        guard let renderer else { return nil }
        let texts = renderer.entryTexts()
        guard !texts.isEmpty else { return nil }
        return texts.map { text in
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityLabel(accessiblePaneLabel)
            element.setAccessibilityValue(text as NSString)
            return element
        }
    }
}

struct MetalView: NSViewRepresentable {
    let transcript: NSAttributedString
    let isStreaming: Bool
    /// This pane's own scroll state (position + whether it follows output).
    @ObservedObject var scroll: PaneScrollState
    /// Accessible name for this pane ("Conversation", "Dispatcher", …). The
    /// Metal rasteriser draws into a plain MTKView, which by default reveals
    /// nothing to VoiceOver/AX; we mirror the transcript text onto the view's
    /// accessibility value so screen readers and AX can read the rendered
    /// content.
    var label: String = "Text"

    final class Coordinator {
        let renderer: MetalRenderer?
        /// SwiftUI republishes the same NSAttributedString when nothing changed;
        /// re-feeding it forced a digest + rebuild check on every keystroke.
        weak var lastTranscript: NSAttributedString?
        var lastFollows: Bool?
        var lastFraction: Double?
        init() { renderer = MetalRenderer() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ScrollableMTKView {
        let view = ScrollableMTKView(frame: .zero, device: context.coordinator.renderer?.device)
        view.colorPixelFormat = MetalRenderer.pixelFormat
        view.clearColor = MTLClearColor(red: 0.043, green: 0.043, blue: 0.039, alpha: 1)
        // Text only changes when a raster is published (<=12 Hz); a
        // continuous 120 fps loop burned ~9% CPU for nothing.
        view.preferredFramesPerSecond = 30
        view.framebufferOnly = true        // drawable is never read back
        view.autoResizeDrawable = true
        // Idle: redraw on demand only (battery). Streaming: continuous 120 fps.
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.needsDisplay = true
        view.delegate = context.coordinator.renderer
        view.renderer = context.coordinator.renderer
        // Expose this pane's transcript to the accessibility tree (see the
        // accessor overrides on ScrollableMTKView). Refreshed in `updateNSView`.
        view.accessiblePaneLabel = label
        view.accessibleText = transcript.string
        context.coordinator.renderer?.onUserScroll = { [scroll] fraction in
            scroll.noteUserScroll(fraction)
        }
        return view
    }

    func updateNSView(_ nsView: ScrollableMTKView, context: Context) {
        if context.coordinator.lastTranscript !== transcript {
            context.coordinator.lastTranscript = transcript
            context.coordinator.renderer?.setTranscript(transcript)
            nsView.accessibleText = transcript.string
        }
        nsView.accessiblePaneLabel = label
        // Always on demand: the renderer requests a redraw when a newly
        // rasterised texture is published, on scroll, and on resize.
        let coordinator = context.coordinator
        coordinator.renderer?.onUserScroll = { [scroll] fraction in
            scroll.noteUserScroll(fraction)
        }
        if coordinator.lastFollows != scroll.follows {
            coordinator.lastFollows = scroll.follows
            if scroll.follows {
                coordinator.renderer?.scrollToBottom()
            } else {
                coordinator.lastFraction = scroll.fraction
                coordinator.renderer?.setScrollFraction(scroll.fraction)
            }
        } else if !scroll.follows, coordinator.lastFraction != scroll.fraction {
            coordinator.lastFraction = scroll.fraction
            coordinator.renderer?.setScrollFraction(scroll.fraction)
        }
        nsView.isPaused = true
        nsView.enableSetNeedsDisplay = true
        nsView.needsDisplay = true
    }
}

/// The bottom-strip Sensitive control (left of the provider chips): dark muted
/// red at rest, bright lit red with a glow while engaged. One click forces the
/// dispatcher and the primary agent to on-device or LAN-only models and blocks
/// all WAN APIs.