import SwiftUI
import AppKit
import MetalKit

/// MTKView subclass that forwards scroll-wheel events to the renderer and
/// shows an overlay scrollbar on hover or while scrolling.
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
        super.mouseDown(with: event)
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

    // MARK: - Accessibility (transcript mirror)

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { accessiblePaneLabel }
    override func accessibilityValue() -> Any? {
        accessibleText.isEmpty ? nil : accessibleText as NSString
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
struct SensitiveModeButton: View {
    @ObservedObject private var routerControl = RouterControlSettings.shared
    /// True when the selected model runs on a LAN-only workspace in Sensitive mode.
    var lan: Bool = false

    /// Resting: recessed rose #8A5252 on #1B1010 with a faint border, so it
    /// stays quiet in the strip until engaged. Engaged: white on lit red
    /// #CC3B3B (4.9:1) with a red glow.
    var body: some View {
        let on = routerControl.sensitiveMode
        Button {
            routerControl.sensitiveMode.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: on ? "lock.shield.fill" : "lock.shield")
                    .font(.system(size: 13, weight: .semibold))
                Text(on && lan ? "Sensitive · LAN" : "Sensitive")
                    .font(AppTheme.Text.microStrong)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(on ? AppTheme.sensitiveEngagedFill
                          : AppTheme.sensitiveRestingFill, in: Capsule())
            .overlay(Capsule().stroke(on ? AppTheme.sensitiveEngagedFill
                                        : AppTheme.sensitiveRestingText.opacity(0.45),
                                      lineWidth: on ? 1.6 : 0.75))
            .foregroundStyle(on ? AppTheme.sensitiveEngagedText
                                : AppTheme.sensitiveRestingText)
            .shadow(color: on ? AppTheme.sensitiveEngagedFill.opacity(0.85) : .clear,
                    radius: on ? 9 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: on)
        .help(on
              ? (lan
                 ? "Sensitive on (LAN): WAN blocked; prompts stay on your local network. Click to turn off."
                 : "Sensitive on: WAN blocked; This Mac and LAN-only models. Click to turn off.")
              : "Sensitive off: click to block all WAN models and APIs.")
        .accessibilityLabel(on && lan ? "Sensitive mode, LAN model" : "Sensitive mode")
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityIdentifier("status.sensitive")
    }
}

/// Send + resend controls. Observes the composer directly so typing updates
/// the Send button's active state immediately (the panes stay untouched).
private struct ComposerActions: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var composer: ChatModel.Composer

    private var canSend: Bool {
        !chat.isStreaming
            && !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 8) {
            Button { chat.send() } label: {
                Text("Send")
                    .font(AppTheme.Text.labelStrong)
                    .foregroundStyle(canSend ? AppTheme.accentOnDark
                                             : AppTheme.textTertiary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(canSend ? AppTheme.accent : AppTheme.elevated,
                                in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(canSend ? AppTheme.accent : AppTheme.controlBorder,
                                lineWidth: 1))
                    .shadow(color: canSend ? AppTheme.accent.opacity(0.35) : .clear,
                            radius: canSend ? 5 : 0)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [.command])
            .disabled(!canSend)
            .help(canSend ? "Send message (Cmd+Return)" : "Type a message to send")
            .accessibilityIdentifier("send")
            // Resend sits next to Send on the right; hidden in an empty chat
            // (nothing to regenerate). While streaming it becomes Stop.
            if chat.isStreaming {
                ComposerIconButton(icon: "stop.fill", help: "Stop response",
                             identifier: "pane.stop") { chat.stop() }
            } else if !chat.messages.isEmpty {
                ComposerIconButton(icon: "arrow.counterclockwise", help: "Regenerate response",
                             identifier: "pane.regenerate") { chat.regenerate() }
            }
        }
    }
}

private struct ComposerIconButton: View {
    let icon: String
    var title: String? = nil
    let help: String
    var badge: Color? = nil
    var identifier: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                    if let title {
                        Text(title)
                            .font(AppTheme.Text.label)
                    }
                }
                .padding(.horizontal, title == nil ? 0 : 8)
                .frame(minWidth: AppTheme.hitTarget, minHeight: AppTheme.hitTarget)
                .contentShape(Rectangle())
                if let badge {
                    Circle()
                        .fill(badge)
                        .frame(width: 5, height: 5)
                        .offset(x: 4, y: -2)
                }
            }
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(identifier ?? help)
    }
}

private struct ResizeHandleView: View {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    let onReset: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // A layer-level opacity guard keeps the handle fully invisible at rest
        // (child opacities alone could leave a faint grey line). Only the
        // (deliberately wider) invisible hit area stays live, so on hover just
        // a small centred grip fades in — no full-height line.
        ZStack {
            Capsule()
                .fill(AppTheme.focus.opacity(hovering ? 0.85 : 0))
                .frame(width: 3, height: 48)
            VStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(.white.opacity(hovering ? 0.80 : 0))
                        .frame(width: 2, height: 2)
                }
            }
        }
        .opacity(hovering ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        // A comfortably wide grab area even though the visible grip is small.
        .frame(width: 26)
        // One character of breathing room on either side of the divider so
        // pane content never butts against it; the rest fills the viewport.
        .padding(.horizontal, AppTheme.charWidth)
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        // A pane removed while hovered would otherwise leave the resize cursor
        // on the stack for the next view.
        .onDisappear {
            if hovering {
                NSCursor.pop()
                hovering = false
            }
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in onDrag(value.translation.width) }
                .onEnded { _ in onEnd() }
        )
        .onTapGesture(count: 2) { onReset() }
        .help("Drag to resize; double-click to reset")
        .accessibilityLabel("Resize activity panel")
    }
}

private final class UIState: ObservableObject {
    @Published var showSettings = false
    /// Last chosen tab in the Settings sheet. Kept on the shell so a menu
    /// shortcut (Skills) or a notification can open Settings on its tab.
    @Published var settingsTab: SettingsTab = .general
    @Published var showMarkdown = false
    @Published var showRemoteFiles = false
    @Published var showModelServer = false
    @Published var showMobile = false
    @Published var showShortcuts = false
    @Published var showResearch = false
    @Published var showRouter = false
    @Published var showLmStudioImport = false
}

// MARK: - App shell

/// What blocks first launch. LM Studio is optional — models can come from the
/// network — but a missing router means the app bundle is incomplete.
enum SetupCheck {
    /// First-launch environment check. LM Studio is optional (models can come
    /// from the network); only an incomplete app bundle blocks startup, so the
    /// only signal that matters is whether the model router is present.
    static func issues(routerAvailable: Bool) -> [String] {
        guard !routerAvailable else { return [] }
        return ["The model router is missing from the app bundle. "
                + "Reinstall cowcat.ai from the releases page."]
    }
}

/// One-row banner for a side pane (dispatcher / activity).
///
/// `Trailing` is generic rather than `AnyView?`: the banners sit above views
/// that redraw on every streaming token, and type erasure there costs SwiftUI
/// the structural identity it uses to skip unchanged subtrees.
private struct PaneBanner<Trailing: View>: View {
    /// Scroll state for the pane under this banner. Observed here so the
    /// "Latest ↓" control tracks only its own pane.
    @ObservedObject var scroll: PaneScrollState
    let title: String
    var detail: String = ""
    /// Header tint: green while thinking, amber while a prompt is up, red
    /// after an error, idle keeps the original banner surface.
    var state: PaneBannerState = .idle
    var color: Color = .white.opacity(0.62)
    var identifier: String? = nil
    let trailing: Trailing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    /// The green thinking bar breathes slowly while a turn is actively
    /// running, so a long tool sequence still reads as live.
    private var thinking: Bool { state == .thinking }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color.opacity(0.9)).frame(width: 6, height: 6)
            Text(title)
                .font(AppTheme.Text.micro)
                .fontWeight(.semibold)
                .foregroundStyle(AppTheme.textPrimary)
            if !detail.isEmpty {
                Text(detail)
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if !scroll.follows {
                Button { scroll.jumpToLatest() } label: {
                    Text("Latest ↓").font(AppTheme.Text.micro)
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.accent)
                .help("Jump to the latest output")
                .accessibilityIdentifier((identifier ?? title) + ".latest")
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 24)
        .background {
            ZStack {
                state.background
                if thinking && !reduceMotion {
                    AppTheme.ok.opacity(pulsing ? 0.14 : 0.0)
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: state)
        .animation(thinking && !reduceMotion
                   ? .easeInOut(duration: 1.5).repeatForever(autoreverses: true)
                   : .easeOut(duration: 0.18), value: pulsing)
        .onAppear { pulsing = thinking && !reduceMotion }
        .onChange(of: state) { _, _ in pulsing = thinking && !reduceMotion }
        .onChange(of: reduceMotion) { _, _ in pulsing = thinking && !reduceMotion }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.separator).frame(height: 1)
        }
        // Make the banner a real accessibility container: its label and its
        // child controls are each exposed exactly once. Without this, SwiftUI
        // surfaced both the container's `.accessibilityLabel` and the separate
        // title/detail `Text` children, so "Status, Connected" (and every
        // banner) appeared twice in the accessibility tree.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(detail.isEmpty ? title : "\(title), \(detail)")
        .accessibilityIdentifier(identifier ?? title)
    }
}

struct ContentView: View {
    @StateObject private var panes = PaneStore()
    @StateObject private var ui = UIState()
    @EnvironmentObject private var shellState: ShellState
    @StateObject private var modelServer = LMSServerStore()
    @StateObject private var discovery = DiscoveryStore()
    @ObservedObject private var fontPrefs = FontPreferences.shared
    @State private var setupIssues: [String] = []
    /// The NSWindow hosting this view, so window-targeted menu commands
    /// (⌘N New Chat) act on the window they came from, not every open window.
    @State private var hostWindow: NSWindow?

    private var columnVisibilityBinding: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { shellState.sidebarColumnVisible ? .all : .detailOnly },
            set: { shellState.sidebarColumnVisible = ($0 != .detailOnly) })
    }

    private var modelServerBadgeText: String? {
        if modelServer.server == nil { return nil }
        return modelServer.isRunning ? "\u{25CF}" : "!"
    }

    private var contextTitle: String {
        let workspace = panes.primary.activeWorkspace.name
        let session = ChatTitle.short(
            panes.primary.sessions.first { $0.id == panes.primary.currentSessionId }?.title
                ?? "New Chat")
        return "\(workspace) \u{00B7} \(session)"
    }

    private func handleSidebarSelection(_ selection: ShellState.ShellSelection) {
        switch selection {
        case .chats:
            break
        case .modelServer:
            ui.showModelServer = true
        case .dataMining:
            ui.showResearch = true
        case .dispatcher:
            ui.showRouter = true
        case .skills, .markdown, .mobile, .remoteFiles:
            break
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: columnVisibilityBinding) {
            SidebarView(shellState: shellState, modelServer: modelServer,
                        onSelectTool: handleSidebarSelection)
        } detail: {
            ChatPaneView(chat: panes.primary, panes: panes,
                         onManageWorkspaces: { ui.showSettings = true })
                .inspector(isPresented: $shellState.inspectorVisible) {
                    InspectorPaneView(chat: panes.primary,
                                      modelServer: modelServer, panes: panes)
                }
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Text(contextTitle)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityIdentifier("toolbar.context")
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { ui.showResearch = true } label: {
                            Label("Data Mining", systemImage: "binoculars.fill")
                        }
                        .help("Data Mining (Shift+Cmd+R)")
                        .keyboardShortcut("r", modifiers: [.shift, .command])
                        .accessibilityIdentifier("toolbar.research")
                        Button { ui.showRouter = true } label: {
                            Label("Dispatcher", systemImage: "chart.bar.doc.horizontal")
                        }
                        .help("Dispatcher dashboard (Shift+Cmd+D)")
                        .keyboardShortcut("d", modifiers: [.shift, .command])
                        .accessibilityIdentifier("toolbar.dispatcher")
                        Button { ui.showModelServer = true } label: {
                            Label("Models", systemImage: "square.stack.3d.up")
                        }
                        .badge(modelServerBadgeText)
                        .help("Models: This Mac & LM Link (Shift+Cmd+L)")
                        .keyboardShortcut("l", modifiers: [.shift, .command])
                        .accessibilityIdentifier("toolbar.models")
                        Button { shellState.toggleInspector() } label: {
                            Label("Inspector", systemImage: "sidebar.right")
                        }
                        .help("Toggle Inspector")
                        .accessibilityIdentifier("toolbar.inspector")
                        Button { ui.showSettings = true } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .help("Settings")
                        .accessibilityIdentifier("toolbar.settings")
                    }
                }
        }
        .background(WindowTabbingAccessor { hostWindow = $0 })
        .overlay {
            if !setupIssues.isEmpty { setupOverlay }
        }
        .onAppear { checkSetup() }
        // Default typeface for the whole window; views that need compact
        // chrome still set their own sizes explicitly.
        .font(fontPrefs.familyName == FontPreferences.systemFamily
              ? .system(size: MarkdownRenderer.baseSize, design: .monospaced)
              : .custom(fontPrefs.familyName, size: MarkdownRenderer.baseSize))
        .tint(AppTheme.accent)
        .sheet(isPresented: $ui.showSettings) {
            SettingsView(panes: panes, discovery: discovery,
                         tab: $ui.settingsTab) { tool in
                // Sheets cannot stack: close Settings, then open the tool.
                ui.showSettings = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    switch tool {
                    case .markdown: ui.showMarkdown = true
                    case .shortcuts: ui.showShortcuts = true
                    case .remoteFiles: ui.showRemoteFiles = true
                    }
                }
            }
        }
        .sheet(isPresented: $ui.showMarkdown) {
            MarkdownViewerView(workspace: panes.primary.workspaceURL)
        }
        .sheet(isPresented: $ui.showLmStudioImport) {
            LmStudioImportView(workspaceURL: panes.primary.workspaceURL) {
                panes.primary.loadIndex()
            }
        }
        .sheet(isPresented: $ui.showModelServer) {
            ModelServerView(chat: panes.primary, store: modelServer, panes: panes)
        }
        .sheet(isPresented: $ui.showMobile) {
            MobileView(workspace: panes.primary.workspaceURL,
                       workspaceIsLocal: panes.primary.activeWorkspace.isLocal)
        }
        .sheet(isPresented: $ui.showShortcuts) {
            ShortcutsView()
        }
        .sheet(isPresented: $ui.showResearch) {
            ResearchView(chat: panes.primary)
        }
        .sheet(isPresented: $ui.showRouter) {
            RouterDashboardView()
        }
        .sheet(isPresented: $ui.showRemoteFiles) {
            if let config = panes.primary.activeWorkspace.sshConfig {
                RemoteWorkspaceView(config: config)
            } else {
                Text("Select an SSH workspace first")
                    .padding(40)
            }
        }
        .task {
            panes.refreshLmStudioProjects()
            let serverRefresh: Task<Void, Never> = Task { await modelServer.refreshAll() }
            await panes.refreshAll()
            await serverRefresh.value
            if RouterControlSettings.fullScanOnLaunchEnabled() {
                // Workspaces were just refreshed above; scan keys + network.
                await discovery.scan()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showSettingsSheet)) { _ in
            ui.showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showMarkdownViewer)) { _ in
            ui.showMarkdown = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showSkillsViewer)) { _ in
            ui.settingsTab = .skills
            ui.showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showModelServer)) { _ in
            ui.showModelServer = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showMobile)) { _ in
            ui.showMobile = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showShortcuts)) { _ in
            ui.showShortcuts = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showResearch)) { _ in
            ui.showResearch = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showRouter)) { _ in
            ui.showRouter = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .newChat)) { note in
            // Only the window named by the command starts a new chat; a global
            // broadcast would reset every open window at once.
            if let target = note.object as? NSWindow, target !== hostWindow {
                return
            }
            panes.primary.newSession()
        }
        .onAppear {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    /// First-launch environment check. LM Studio is optional (models can come
    /// from the network); only an incomplete app bundle blocks startup.
    private func checkSetup() {
        setupIssues = SetupCheck.issues(routerAvailable: RouterClient.locateScript() != nil)
    }

    private var setupOverlay: some View {
        ZStack {
            Color.black.opacity(0.72).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                Text("cowcat.ai needs one more step")
                    .font(AppTheme.Text.heading)
                ForEach(setupIssues, id: \.self) { issue in
                    Text("- " + issue)
                        .font(AppTheme.Text.body)
                        .foregroundStyle(AppTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Recheck") { checkSetup() }
                    Button("Continue anyway") { setupIssues = [] }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(maxWidth: 460)
            .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
                .stroke(AppTheme.border, lineWidth: 1))
        }
        .transition(.opacity)
    }
}

// MARK: - Machines

/// A machine and the workspaces it serves. Machines are the top level of the
/// Machine → Workspace → Chat path, so the machine menu and the session menu
/// read from this one grouping instead of each inventing its own.
struct MachineGroup: Identifiable {
    let id: String
    let name: String
    let workspaces: [Workspace]
}

extension Array where Element == Workspace {
    var machineGroups: [MachineGroup] {
        var order: [String] = []
        var names: [String: String] = [:]
        var groups: [String: [Workspace]] = [:]
        for ws in self {
            let key: String, name: String
            switch ws.kind {
            case .local:
                key = "local"; name = "This Mac"
            case .linkDevice:
                key = "link:" + (ws.deviceIdentifier ?? ws.id); name = ws.name
            case .remoteHTTP:
                key = "http:" + (URL(string: ws.baseURL)?.host ?? ws.id)
                name = URL(string: ws.baseURL)?.host ?? ws.name
            case .ssh:
                key = "ssh:" + (ws.sshHost ?? ws.id); name = ws.sshHost ?? ws.name
            }
            if groups[key] == nil {
                groups[key] = []; names[key] = name; order.append(key)
            }
            groups[key]?.append(ws)
        }
        if let i = order.firstIndex(of: "local") {
            order.remove(at: i); order.insert("local", at: 0)
        }
        return order.map { MachineGroup(id: $0, name: names[$0] ?? $0,
                                        workspaces: groups[$0] ?? []) }
    }
}

// MARK: - One chat pane

/// Small lamp centered in the pane bar: dark while idle, lit amber while a
/// Data Mining (deep research) project is running anywhere in the app.
struct ResearchActivityLamp: View {
    let active: Bool

    var body: some View {
        Circle()
            .fill(active ? AppTheme.accent : AppTheme.canvas)
            .overlay(Circle().stroke(active ? AppTheme.accent.opacity(0.9)
                                            : AppTheme.border,
                                     lineWidth: 1))
            .frame(width: 9, height: 9)
            .shadow(color: active ? AppTheme.accent.opacity(0.85) : .clear,
                    radius: active ? 5 : 0)
            .animation(.easeOut(duration: 0.18), value: active)
    }
}

private struct ResearchActivityIndicator: View {
    @ObservedObject private var research = ResearchStoreRegistry.shared

    var body: some View {
        let count = research.activeCount
        let active = count > 0
        return ResearchActivityLamp(active: active)
            .help(active
                  ? "Deep research active (\(count) running). Open Data Mining to view."
                  : "Deep research idle")
            .accessibilityElement()
            .accessibilityLabel("Deep research")
            .accessibilityValue(active ? "Active" : "Idle")
            .accessibilityIdentifier("pane.researchIndicator")
            .allowsHitTesting(false)
    }
}

struct ChatPaneView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var panes: PaneStore
    @ObservedObject private var toolPrefs = ToolPreferences.shared
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @StateObject private var tokenQuota = TokenQuotaStore()
    @State private var sessionPendingDelete: SessionIndexEntry?
    @State private var sessionPendingRename: RenameTarget?
    @State private var renameDraft = ""
    @State private var dropActive = false
    /// Width of the right-hand activity panel; drag the divider to resize.
    @State private var activityWidth: CGFloat = 420
    @State private var showActivity = true
    @FocusState private var composerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Opens Settings (owned by the sheet host, not the pane) for workspace
    /// management from the pane bar's workspace chooser.
    let onManageWorkspaces: () -> Void

    /// The badge already says "Connecting"; printing "connecting..." next to it
    /// is noise. Suppress the text when it only restates the badge.
    private var activity: ChatActivity {
        ChatStatusClassifier.activity(
            isStreaming: chat.isStreaming,
            hasApproval: chat.pendingApproval != nil,
            status: chat.status,
            activeModelIsRemote: !chat.selectedModelUsesLocalServer)
    }

    private var activityDetail: String {
        var parts = [activity.label]
        if activity == .error {
            let lower = chat.status.lowercased()
            let detail = lower.hasPrefix("error:")
                ? String(chat.status.dropFirst("error:".count))
                    .trimmingCharacters(in: .whitespaces)
                : chat.status
            if !detail.isEmpty { parts.append(detail) }
        } else if chat.isStreaming,
                  let tool = currentTurnTools.last?.toolName, !tool.isEmpty {
            // Current turn only: a tool from an earlier turn must not linger in
            // the banner while a plain answer streams.
            parts.append(tool)
        }
        return parts.joined(separator: " · ")
    }

    /// Tool results produced in the current turn (after the latest user
    /// message). Used so a failed tool tints the headers red until the next
    /// turn rather than lingering forever.
    private var currentTurnTools: [ChatModel.Message] {
        guard let start = chat.messages.lastIndex(where: { $0.role == .user })
        else { return [] }
        return chat.messages[(start + 1)...].filter { $0.role == .tool }
    }

    private var activityHasError: Bool {
        activity == .error
            || currentTurnTools.contains { $0.text.hasPrefix("ERROR: ") }
    }

    private var dispatcherHasError: Bool {
        activity == .error || currentTurnTools.contains {
            DispatcherLog.reportsFailure(toolName: $0.toolName, text: $0.text)
        }
    }

    private var conversationBannerState: PaneBannerState {
        PaneBannerState.resolve(hasPrompt: chat.pendingApproval != nil,
                                hasError: activityHasError,
                                isThinking: chat.isStreaming)
    }

    private var dispatcherBannerState: PaneBannerState {
        PaneBannerState.resolve(hasPrompt: chat.pendingApproval != nil,
                                hasError: dispatcherHasError,
                                isThinking: routerControl.enabled && chat.isStreaming)
    }

    private var activityBannerState: PaneBannerState {
        PaneBannerState.resolve(hasPrompt: chat.pendingApproval != nil,
                                hasError: activityHasError,
                                isThinking: chat.isStreaming)
    }

    var body: some View {
        VStack(spacing: 6) {
            paneBar
            // Split transcript: conversation/tool notices (amber) on the left,
            // thinking and full tool output (green) on the right. Both panels
            // scroll independently; the divider resizes them.
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PaneBanner(scroll: chat.conversationScroll,
                               title: "Agent mode",
                               detail: modelTitle,
                               state: conversationBannerState,
                               color: chat.isStreaming
                                   ? AppTheme.accent : AppTheme.textSecondary,
                               identifier: "banner.conversation",
                               trailing: EmptyView())
                    ZStack {
                        MetalView(transcript: chat.transcript,
                                  isStreaming: chat.isStreaming,
                                  scroll: chat.conversationScroll,
                                  label: "Conversation")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // Small black gutter above and below the text so
                            // scrolled lines never touch the pane header or
                            // bottom edge.
                            .padding(.vertical, 6)
                            .background(AppTheme.canvas)
                        if chat.transcript.length == 0 && !chat.isStreaming {
                            paneHint(symbol: "text.bubble",
                                     title: "Awaiting input",
                                     detail: "Type a message below to start.",
                                     identifier: "hint.conversation")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showActivity {
                ResizeHandleView(onDrag: { dx in
                    activityWidth = min(max(240, activityWidth - dx), 900)
                }, onEnd: {}, onReset: { activityWidth = 420 })
                    .frame(width: 18)
                VStack(spacing: 0) {
                    // Upper right: dispatcher <-> model protocol trace.
                    PaneBanner(scroll: chat.dispatcherScroll,
                               title: "Dispatcher",
                               detail: routerControl.enabled
                                   ? (chat.isStreaming ? "live" : "armed") : "off",
                               state: dispatcherBannerState,
                               color: routerControl.enabled
                                   ? AppTheme.accent : AppTheme.textSecondary,
                               identifier: "banner.dispatcher",
                               trailing: EmptyView())
                    ZStack {
                        MetalView(transcript: chat.dispatcherTranscript,
                                  isStreaming: chat.isStreaming,
                                  scroll: chat.dispatcherScroll,
                                  label: "Dispatcher")
                            .frame(maxHeight: .infinity)
                            .padding(.vertical, 6)
                            .background(AppTheme.canvas)
                        if chat.dispatcherTranscript.length == 0 && !chat.isStreaming {
                            paneHint(symbol: "arrow.triangle.branch",
                                     title: routerControl.enabled
                                         ? "Waiting for dispatch" : "Dispatcher is off",
                                     detail: routerControl.enabled
                                         ? "Protocol trace appears here when a subtask runs."
                                         : "Turn on Dispatch in the cowcat menu.",
                                     linkTitle: routerControl.enabled
                                         ? nil : "What is the Dispatcher?",
                                     linkURL: routerControl.enabled
                                         ? nil : DispatcherDocs.whatIsTheDispatcher,
                                    identifier: "hint.dispatcher")
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.bottom, 5)
                    // One character of breathing room above and below the
                    // horizontal divider between the two right panes.
                    Rectangle()
                        .fill(AppTheme.separator)
                        .frame(height: 1)
                        .padding(.vertical, AppTheme.charWidth)
                    // Lower right: thinking + full tool output.
                    PaneBanner(scroll: chat.activityScroll,
                               title: "Thinking & tools",
                               detail: activityDetail,
                               state: activityBannerState,
                               color: activity.color,
                               identifier: "banner.activity",
                               trailing: EmptyView())
                    ZStack {
                        MetalView(transcript: chat.activityTranscript,
                                  isStreaming: chat.isStreaming,
                                  scroll: chat.activityScroll,
                                  label: "Thinking & tools")
                            .frame(maxHeight: .infinity)
                            .padding(.vertical, 6)
                            .background(AppTheme.canvas)
                        if chat.activityTranscript.length == 0 && !chat.isStreaming {
                            paneHint(symbol: "sparkles",
                                     title: "No activity yet",
                                     detail: activity == .offline
                                         ? "The model server is offline. Start it or pick another model."
                                         : "Model reasoning and tool output appear here while a reply runs.",
                                     identifier: "hint.activity")
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.bottom, 5)
                }
                .frame(width: activityWidth)
                .frame(maxHeight: .infinity)
                }
            }
            .frame(maxHeight: .infinity)
        }
        // The composer is a bottom inset, so transcript content can never be
        // covered by the text bar (it scrolls above it instead).
        .safeAreaInset(edge: .bottom, spacing: 6) { inputBar }
        .padding(.horizontal, AppTheme.charWidth)
        .padding(.top, AppTheme.charWidth)
        .padding(.bottom, AppTheme.charWidth)
        .background(AppTheme.surface)
        // Approval is a modal overlay: no layout shift, no lost input focus.
        .overlay {
            if let pending = chat.pendingApproval {
                ZStack {
                    Color.black.opacity(0.62)
                        .ignoresSafeArea()
                    approvalCard(pending)
                        .frame(maxWidth: 560)
                        .padding(28)
                        .shadow(color: .black.opacity(0.65), radius: 20, y: 8)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: chat.pendingApproval != nil)
        .onAppear { chat.setShowToolCalls(toolPrefs.showToolCalls) }
        .onChange(of: toolPrefs.showToolCalls) { _, value in
            chat.setShowToolCalls(value)
        }
        .onReceive(NotificationCenter.default.publisher(for: .fontPreferencesChanged)) { _ in
            chat.applyFontChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .crtStyleDidChange)) { _ in
            chat.applyFontChange()
        }
    }

    /// Title of the open chat, shown in the pane bar so the active conversation
    /// is identifiable at a glance instead of hiding behind a bare icon.
    private var currentChatTitle: String {
        shortTitle(chat.sessions.first { $0.id == chat.currentSessionId }?.title
                   ?? "New Chat")
    }

    /// Chat titles are capped at 20 characters in the pane bar and menu.
    private func shortTitle(_ title: String) -> String {
        ChatTitle.short(title)
    }

    // MARK: Machine → workspace → chat

    /// The machine this pane's models run on. A workspace carries the machine
    /// identity — this Mac, an LM Link device, a remote endpoint, an SSH host —
    /// so the grouping is derived, never configured twice.
    private var currentMachine: MachineGroup? {
        chat.workspaces.machineGroups.first { group in
            group.workspaces.contains { $0.id == chat.activeWorkspaceID }
        }
    }

    /// Top of the path: where the work runs. Picking a workspace here switches
    /// the pane to it; adding one goes to workspace management.
    private func machineMenu(compact: Bool = false) -> some View {
        Menu {
            ForEach(chat.workspaces.machineGroups) { group in
                Menu(group.name) {
                    ForEach(group.workspaces) { ws in
                        Button {
                            panes.switchWorkspace(ws.id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: ws.systemImage)
                                Text(ws.name)
                                if ws.id == chat.activeWorkspaceID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Add workspace on \(group.name)…") { onManageWorkspaces() }
                }
            }
            Divider()
            Button("Refresh devices") { Task { await panes.refreshAll() } }
            Button("Manage workspaces…") { onManageWorkspaces() }
        } label: {
            if compact {
                Image(systemName: "desktopcomputer")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textPrimary)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "desktopcomputer")
                    Text(currentMachine?.name ?? chat.activeWorkspace.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
            }
        }
        .menuStyle(.borderlessButton)
        .frame(width: compact ? 44 : 128,
               alignment: compact ? .center : .leading)
        .capsuleChrome()
        .help("Machine that runs this conversation's models")
        .accessibilityLabel("Machine")
        .accessibilityHint("Choose the machine, then its workspace.")
        .accessibilityIdentifier("pane.machine")
    }

    /// Next step of the path: this machine's workspaces, each opening onto its
    /// chats, plus "New chat". One machine with one workspace collapses the
    /// middle level instead of making the user click through a menu of one.
    private func sessionMenu(compact: Bool = false) -> some View {
        Menu {
            if let machine = currentMachine {
                if machine.workspaces.count == 1 {
                    chatRows(machine.workspaces[0])
                } else {
                    ForEach(machine.workspaces) { ws in
                        Menu(ws.name) { chatRows(ws) }
                    }
                }
                Divider()
                // ⌘N is owned by the File > New Chat menu command (a
                // keyboardShortcut inside this dropdown never took effect and
                // collided with SwiftUI's default New Window).
                Button("New chat") { chat.newSession() }
                if let current = chat.sessions.first(where: {
                    $0.id == chat.currentSessionId
                }) {
                    Button("Rename this chat…") {
                        beginRename(current, workspaceID: chat.activeWorkspaceID)
                    }
                    Button("Delete this chat…", role: .destructive) {
                        sessionPendingDelete = current
                    }
                }
                Divider()
                Button("Add workspace on \(machine.name)…") { onManageWorkspaces() }
            } else {
                Text("No workspaces on this machine yet")
                Button("Add workspace…") { onManageWorkspaces() }
            }
            Divider()
            Button(showActivity ? "Hide activity" : "Show activity") {
                showActivity.toggle()
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
        } label: {
            if compact {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textPrimary)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text(currentChatTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
            }
        }
        .menuStyle(.borderlessButton)
        .frame(width: compact ? 44 : 164,
               alignment: compact ? .center : .leading)
        .capsuleChrome()
        .help("Chats: switch, create, delete, or toggle activity")
        .accessibilityLabel("Chat")
        .accessibilityHint("Choose a chat in this workspace, or start a new chat.")
        .accessibilityIdentifier("pane.session")
        // `presenting:` hands the session to the action instead of reading the
        // state there. Dismissing a dialog clears the state through the binding,
        // and when that runs before the button action the old code saw nil and
        // deleted nothing: the dialog closed and the chat stayed put.
        .confirmationDialog(
            "Delete \u{201C}\(shortTitle(sessionPendingDelete?.title ?? "session"))\u{201D}?",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }),
            presenting: sessionPendingDelete) { session in
            Button("Delete", role: .destructive) { chat.deleteSession(session.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Deletes this chat and its transcript permanently.")
        }
        .alert(
            "Rename chat",
            isPresented: Binding(
                get: { sessionPendingRename != nil },
                set: { if !$0 { sessionPendingRename = nil } }),
            presenting: sessionPendingRename) { target in
            TextField("Chat name", text: $renameDraft)
                .accessibilityIdentifier("chat.rename.field")
            Button("Rename") {
                chat.renameSession(target.sessionID, to: renameDraft,
                                   workspaceID: target.workspaceID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Shown in the chat menu and capped at \(ChatTitle.limit) characters.")
        }
    }

    private struct RenameTarget: Identifiable {
        let sessionID: String
        let workspaceID: String
        var id: String { workspaceID + "/" + sessionID }
    }

    private func beginRename(_ session: SessionIndexEntry, workspaceID: String) {
        renameDraft = session.title == "New Chat" ? "" : session.title
        sessionPendingRename = RenameTarget(sessionID: session.id, workspaceID: workspaceID)
    }

    @ViewBuilder
    private func chatRows(_ ws: Workspace) -> some View {
        let chats = chat.sessions(forWorkspaceID: ws.id)
        if chats.isEmpty {
            Text("No chats yet")
        }
        ForEach(chats) { session in
            // Each row is its own submenu so a chat can be opened *or* deleted
            // from the list. Only the open chat used to offer delete, which made
            // "delete this session" fail for every other one.
            Menu {
                Button("Open") { openSession(ws, sessionID: session.id) }
                Button("Rename…") {
                    beginRename(session, workspaceID: ws.id)
                }
                .accessibilityIdentifier("chat.rename.\(session.id)")
                Button("Delete…", role: .destructive) {
                    sessionPendingDelete = session
                }
                .accessibilityIdentifier("chat.delete.\(session.id)")
            } label: {
                HStack(spacing: 6) {
                    Text(shortTitle(session.title))
                        .lineLimit(1)
                    if ws.id == chat.activeWorkspaceID,
                       session.id == chat.currentSessionId {
                        Image(systemName: "checkmark")
                    }
                }
            }
        }
    }

    private func openSession(_ ws: Workspace, sessionID: String?) {
        if ws.id != chat.activeWorkspaceID { panes.switchWorkspace(ws.id) }
        if let sessionID {
            chat.selectSession(sessionID)
        } else {
            chat.newSession()
        }
    }

    /// The machine capsule already names the origin, so the model capsule drops
    /// a repeated "This Mac - " / "LM Link - fatboy - " prefix and shows the
    /// model alone.
    private var modelTitle: String {
        guard let model = chat.models.first(where: { $0.id == chat.selectedModel })
        else { return chat.models.isEmpty ? "Loading models…" : "Choose a model" }
        let origin = model.origin.label
        for sep in [" - ", " · "] where model.label.hasPrefix(origin + sep) {
            return String(model.label.dropFirst((origin + sep).count))
        }
        return model.label
    }

    private var effort: CatGlyph.Effort {
        CatGlyph.Effort(rawValue: chat.reasoning) ?? .auto
    }

    /// Second bar: session scope on the left (machine → workspace → chat →
    /// model) and per-pane settings on the right (thinking effort, tool
    /// execution). Control-left / status-right balances the bar; at narrow
    /// widths the machine and chat menus collapse to icon-only capsules.
    private var paneBar: some View {
        ViewThatFits(in: .horizontal) {
            paneBarRow(compact: false)
            paneBarRow(compact: true)
        }
        .padding(8)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(AppTheme.separator, lineWidth: 1))
        .onAppear { DispatcherActivityStore.shared.retain() }
        .onDisappear { DispatcherActivityStore.shared.release() }
        // Remaining-token dots in the model picker: refresh when the catalog
        // changes, and poll so the dot follows usage through the day.
        .task(id: chat.models.count) {
            while !Task.isCancelled {
                await tokenQuota.refresh()
                do {
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                } catch {
                    break
                }
            }
        }
        .onChange(of: chat.isStreaming) { _, streaming in
            if !streaming { Task { await tokenQuota.refresh() } }
        }
        .onChange(of: chat.activeWorkspaceID) { _, _ in
            Task { await tokenQuota.refresh() }
        }
    }

    private func paneBarRow(compact: Bool) -> some View {
        HStack(spacing: 8) {
            machineMenu(compact: compact)
            sessionMenu(compact: compact)
            modelPickerMenu(compact: compact)

            // Status lives in the row, between two flexible spacers, so the
            // lamp and timers can never overlap the menus: they take real
            // layout width instead of sitting in a centered overlay.
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                ResearchActivityIndicator()
                DispatcherActivityTimers(maxChips: compact ? 1 : 3)
            }
            .layoutPriority(2)
            Spacer(minLength: 8)

            // Per-pane settings: thinking effort (the cowcat) and tool
            // execution. Kept at the far right so the bar is not left-heavy.
            reasoningMenu
            toolModeMenu
        }
    }

    /// The user always picks the primary interaction model; Dispatch mode only
    /// changes which tools that model has (delegation).
    private func modelPickerMenu(compact: Bool) -> some View {
        let selectableModels = chat.selectableModels
        return Menu {
            // Sensitive mode restricts the picker to on-device and LAN-only
            // models (WAN is blocked).
            if selectableModels.isEmpty {
                Text(routerControl.sensitiveMode
                     ? "No on-device or LAN-only models available"
                     : "No models available")
            }
            if routerControl.sensitiveMode && chat.sensitiveLANSelected {
                Text("Sensitive · LAN model: stays on your local network")
            }
            // One provider gate per ModelClass (Local, LAN, Gemini, HF,
            // OpenRouter, ...): models live inside their provider's submenu
            // instead of one long flat dropdown. LAN with more than one
            // machine gets one more gate per machine.
            ForEach(ModelTaxonomy.menuGroups(selectableModels), id: \.cls) { group in
                let groupModels = group.origins.flatMap(\.models)
                let level = tokenQuota.worst(for: groupModels)
                Menu {
                    if group.origins.count > 1 {
                        ForEach(group.origins, id: \.name) { origin in
                            Menu(origin.name) {
                                modelChoiceRows(origin.models)
                            }
                        }
                    } else if let origin = group.origins.first {
                        modelChoiceRows(origin.models)
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let level {
                            Image(nsImage: level.menuImage())
                        }
                        Text(group.cls.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                if let level = selectedModelHeadroom {
                    TokenHeadroomDot(level: level, size: 7)
                }
                Text(modelTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(AppTheme.Text.label)
            .foregroundStyle(AppTheme.textPrimary)
        }
        .menuStyle(.borderlessButton)
        .frame(width: compact ? 160 : 230, alignment: .leading)
        .capsuleChrome()
        .help("Model that answers in this pane")
        .accessibilityLabel("Model")
        .accessibilityHint("Choose the model for this pane.")
        .accessibilityIdentifier("pane.model")
    }

    /// Rows for one sibling list get unique descriptive titles: the same
    /// model on two context windows or with an ambiguous name is qualified
    /// rather than shown twice with the same text.
    @ViewBuilder
    private func modelChoiceRows(_ models: [AppModel]) -> some View {
        let titles = ModelTaxonomy.menuTitles(for: models)
        ForEach(models) { model in
            modelChoiceRow(model,
                           title: titles[model.id] ?? ModelTaxonomy.menuTitle(for: model))
        }
    }

    private func modelChoiceRow(_ model: AppModel, title rowTitle: String) -> some View {
        let title = (model.id == chat.selectedModel ? "✓ " : "") + rowTitle
        let level = tokenQuota.headroom(for: model)
        return Button {
            chat.selectModel(model.id)
        } label: {
            if let level {
                HStack(spacing: 6) {
                    Image(nsImage: level.menuImage())
                    Text(title)
                }
            } else {
                Text(title)
            }
        }
        .help(ModelTaxonomy.facts(for: model)
              + (level.map { " · " + $0.help } ?? ""))
    }

    /// Remaining-token dot for the selected model, when the dispatcher knows
    /// its provider's daily token quota.
    private var selectedModelHeadroom: TokenHeadroom? {
        guard let model = chat.models.first(where: { $0.id == chat.selectedModel })
        else { return nil }
        return tokenQuota.headroom(for: model)
    }

    /// Execution + thinking menu: the icon-only cowcat changes costume as
    /// thinking increases — asleep (z) → plain/auto → one spark → glasses +
    /// two sparks → graduation cap + sparks.
    private var reasoningMenu: some View {
        Menu {
            Section {
                // Dispatcher control belongs on the chat page: it decides which
                // model serves the next message. Every primary gets the same
                // tools, so Dispatch is never disabled by provider.
                Toggle(isOn: Binding(
                    get: { !routerControl.enabled },
                    set: { if $0 { routerControl.enabled = false } })) {
                    Label {
                        Text("Single: primary executes all work")
                    } icon: {
                        Image(nsImage: ExecutionGlyph.menuImage(dispatch: false, size: 16,
                                                               active: !routerControl.enabled))
                    }
                }
                .help("Primary executes every step itself.")
                Toggle(isOn: Binding(
                    get: { routerControl.enabled },
                    set: { if $0 { routerControl.enabled = true } })) {
                    Label {
                        Text("Dispatch: delegate subtasks via dispatcher")
                    } icon: {
                        Image(nsImage: ExecutionGlyph.menuImage(dispatch: true, size: 16,
                                                               active: routerControl.enabled))
                    }
                }
                .help("Primary keeps the conversation; independent subtasks run through the dispatcher.")
                .accessibilityLabel("Dispatcher control")
                if routerControl.sensitiveMode {
                    Label("Sensitive: dispatcher limited to This Mac and LAN-only models",
                          systemImage: "info.circle")
                }
            } header: {
                Text("EXECUTION: primary vs dispatcher")
            }

            Divider()

            Section {
                ForEach(CatGlyph.Effort.allCases) { level in
                    Toggle(isOn: Binding(
                        get: { chat.reasoning == level.rawValue },
                        set: { if $0 { chat.reasoning = level.rawValue } })) {
                        Label {
                            Text(level.menuTitle)
                        } icon: {
                            Image(nsImage: CatGlyph.menuImage(effort: level, size: 16,
                                                              active: chat.reasoning == level.rawValue))
                        }
                    }
                }
            } header: {
                Text("THINKING EFFORT: reasoning budget")
            }
        } label: {
            Image(nsImage: CatGlyph.menuImage(effort: effort, size: 22,
                                                   dispatch: routerControl.enabled))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .capsuleChrome()
        .help("Thinking effort: \(effort.menuTitle)")
        .accessibilityLabel("Thinking effort")
        .accessibilityValue(effort.shortLabel)
        .accessibilityHint("Choose how much reasoning the model spends before answering.")
        .accessibilityIdentifier("pane.reasoning")
    }

    /// Tool settings menu: same capsule dropdown convention as the thinking
    /// dropdown above — icon-only cowcat (wearing the policy's badge), rows as
    /// Toggles with 16 pt glyphs, CAPS section headers, and an accessibility
    /// value that names the current choice.
    private var toolModeMenu: some View {
        Menu {
            Section {
                ForEach(ToolExecutionPolicy.allCases) { policy in
                    Toggle(isOn: Binding(
                        get: { toolPrefs.executionPolicy == policy },
                        set: { if $0 { toolPrefs.executionPolicy = policy } })) {
                        Label {
                            Text(policy.menuTitle)
                        } icon: {
                            Image(nsImage: ToolGlyph.menuImage(policy: policy, size: 16,
                                                                   active: toolPrefs.executionPolicy == policy))
                        }
                    }
                }
            } header: {
                Text("TOOL CALLING: how tool calls are approved")
            }

            Label(toolPrefs.executionPolicy.detail, systemImage: "info.circle")
            if toolPrefs.executionPolicy == .automatic {
                Label("Every tool call, including dispatcher calls, runs without confirmation.",
                      systemImage: "info.circle")
            }

            Divider()

            Section {
                Toggle(isOn: $toolPrefs.showToolCalls) {
                    Label {
                        Text("Show tool calls")
                    } icon: {
                        Image(nsImage: CatGlyph.menuImage(effort: toolPrefs.showToolCalls ? .low : .off,
                                                              size: 16))
                    }
                }
            } header: {
                Text("TOOL CALLS: transcript visibility")
            }

            Divider()

            Section {
                Toggle(isOn: $toolPrefs.unlimitedToolRounds) {
                    Label {
                        Text("Unlimited tool rounds")
                    } icon: {
                        Image(nsImage: CatGlyph.menuImage(effort: toolPrefs.unlimitedToolRounds ? .low : .off,
                                                              size: 16))
                    }
                }
            } header: {
                Text("AGENT LOOP: tool-round cap")
            }

            Label(toolPrefs.unlimitedToolRounds
                  ? "No round cap: the agent keeps working until it answers. Stop still ends the turn."
                  : "Stops after \(ChatModel.AgentTuning.maxToolRounds) tool rounds per message.",
                  systemImage: "info.circle")
        } label: {
            Image(nsImage: ToolGlyph.menuImage(policy: toolPrefs.executionPolicy, size: 19))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .capsuleChrome()
        .help("Tool calling: \(toolPrefs.executionPolicy.label)")
        .accessibilityLabel("Tool calling settings")
        .accessibilityValue(toolPrefs.executionPolicy.label)
        .accessibilityHint("Choose whether tool calls run automatically, ask first, are model-checked, or are off.")
        .accessibilityIdentifier("pane.tools")
    }


    private func approvalCard(_ pending: ChatModel.PendingApproval) -> some View {
        let memoryWorkspace: URL? = {
            if case .masterMemory(let workspace) = pending.kind { return workspace }
            return nil
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: memoryWorkspace == nil ? "lock.shield" : "brain")
                Text(memoryWorkspace == nil
                     ? "Approval required - \(pending.call.name)"
                     : "Allow master memory for this workspace?")
                    .font(AppTheme.Text.heading)
            }
            if let workspace = memoryWorkspace {
                Text("\(workspace.lastPathComponent) wants to read and write the shared "
                     + "master memory. Allowing covers this workspace only: every agent and "
                     + "model you run here then shares it, and your other workspaces stay "
                     + "off until you allow them. Workspace notes are never affected.")
                    .font(AppTheme.Text.body)
                Text(pending.call.name)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textTertiary)
            } else {
                if let reason = pending.reviewReason {
                    Text(reason)
                        .font(AppTheme.Text.body)
                        .foregroundStyle(AppTheme.warn.opacity(0.9))
                }
                ScrollView {
                    Text(pending.call.arguments)
                        .font(AppTheme.Text.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 110)
            }
            HStack {
                Spacer()
                // Deny is the escape hatch (Esc). Approve deliberately has NO
                // keyboard shortcut: a stray Return while typing in the message
                // field must never approve a tool call (QA-8 default-deny).
                Button(memoryWorkspace == nil ? "Deny" : "Not now") { chat.deny() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval.deny")
                if memoryWorkspace == nil {
                    Button("Always allow \(pending.call.name)") { chat.approveAlways() }
                        .help("Allow this tool without further prompts")
                        .accessibilityIdentifier("approval.always")
                }
                Button(memoryWorkspace == nil
                       ? "Approve"
                       : "Allow this workspace") { chat.approve() }
                    .accessibilityIdentifier("approval.approve")
            }
        }
        // A real container: its label and id belong to the group, while the
        // buttons keep their own ids/labels. Without `.contain`, the id leaked
        // onto every child and VoiceOver announced unnamed buttons.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(memoryWorkspace == nil
                            ? "Tool approval required" : "Master memory approval")
        .accessibilityIdentifier(memoryWorkspace == nil
                                 ? "approval.sheet.tool" : "approval.sheet.memory")
        .padding(12)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(AppTheme.warn.opacity(0.85), lineWidth: 1))
        .frame(maxWidth: 560)
    }

    /// Own view so typing invalidates just this row (SwiftUI re-renders any
    /// view observing the object whose @Published value changed).
    private struct ComposerField: View {
        @ObservedObject var composer: ChatModel.Composer
        var focus: FocusState<Bool>.Binding
        let onSubmit: () -> Void

        var body: some View {
            TextField("Message…", text: $composer.text,
                      prompt: Text("Message…")
                        .foregroundStyle(AppTheme.textTertiary.opacity(0.7)))
                .textFieldStyle(.plain)
                .font(AppTheme.Text.bodyLarge)
                .focused(focus)
                .accessibilityIdentifier("composer")
                .onSubmit(onSubmit)
        }
    }

    /// Subtle centered cue for an empty pane. It confirms the pane is live and
    /// idle rather than a broken black rectangle; hidden from accessibility
    /// because the pane banner already announces the state.
    private func paneHint(symbol: String, title: String, detail: String,
                          linkTitle: String? = nil,
                          linkURL: URL? = nil,
                          identifier: String? = nil) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(AppTheme.textTertiary.opacity(0.55))
            Text(title)
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textSecondary)
            Text(detail)
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let linkTitle, let linkURL {
                // A plain Button rather than `Link`: the system link colour is
                // blue, and this hint sits in an amber-on-charcoal pane.
                Button {
                    NSWorkspace.shared.open(linkURL)
                } label: {
                    Text(linkTitle)
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.accent)
                        .underline()
                }
                .buttonStyle(.plain)
                .help("Opens the end-user guide on GitHub")
                .accessibilityIdentifier("hint.dispatcherGuide")
            }
        }
        .frame(maxWidth: 260)
        .padding(.horizontal, 12)
        // Hints are click-through decoration; a hint that carries a link is
        // the one exception, so the link stays reachable.
        .allowsHitTesting(linkURL != nil)
        // Announced, not hidden: "this pane is empty, and why" is the one thing
        // a screen reader needs that the pane banner does not say. The identifier
        // also lets the UI test tell an empty pane from a stuck one.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityIdentifier(identifier ?? "hint")
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            ComposerField(composer: chat.composer, focus: $composerFocused,
                          onSubmit: { chat.send() })
            // Send + resend live in their own view observing the composer so
            // the Send button enables (and lights up) on the first keystroke
            // without re-rendering the panes.
            ComposerActions(chat: chat, composer: chat.composer)
        }
        .padding(10)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        // Keyboard focus and a drop target use the amber accent edge; no white
        // highlight ring around the message frame.
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(composerFocused || dropActive ? AppTheme.accent
                    : AppTheme.controlBorder,
                    lineWidth: composerFocused || dropActive ? 2 : 1))
        // Files dropped on the input are added to the prompt as workspace
        // paths, so the agent can read them (requested on the launch thread).
        .onDrop(of: [.fileURL], isTargeted: $dropActive) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async {
                        let path = url.path
                        let quoted = path.contains(" ") ? "\"" + path + "\"" : path
                        chat.input += (chat.input.isEmpty ? "" : " ") + quoted
                    }
                }
            }
            return true
        }
    }
}

// MARK: - Settings

private final class SettingsDraft: ObservableObject {
    @Published var url = ""
    @Published var wsName = ""
    @Published var wsURL = ""
    @Published var sshName = ""
    @Published var sshUser = ""
    @Published var sshHost = ""
    @Published var sshPort = "22"
    @Published var sshRoot = "~"
}

/// Secondary sheets Settings can open once it closes itself.
enum SettingsTool {
    case markdown
    case shortcuts
    case remoteFiles
}

/// Tabs in the Settings sheet, one per section group.
private enum SettingsTab: String, CaseIterable, Identifiable {
    // Eight tabs. API keys live inside Models (they are provider credentials for
    // the same models), and the workspace list lives inside General (it is the
    // same "where does this app work" question as the folder row). Memory has
    // its own tab because it is a first-class surface for agents. Connectors
    // holds service integrations such as Google Drive.
    case general = "General"
    case models = "Models"
    case connectors = "Connectors"
    case dispatcher = "Dispatcher"
    case tools = "Tools"
    case skills = "Skills"
    case memory = "Memory"
    case version = "Version"

    var id: String { rawValue }
}

/// A category of provider keys shown in the Settings API Keys tab.
private struct APIKeyGroup: Identifiable {
    let id: String
    let title: String
    let entries: [RouterClient.APIKeyEntry]
}

private struct SettingsView: View {
    @State private var apiKeyField = ""
    /// Which provider the key field saves to. Each provider has its own slot in
    /// the dispatcher config, so choosing DeepInfra here can never overwrite
    /// the Gemini key.
    @State private var keyProvider = APIKeyStore.defaultProvider
    @State private var crtStyle = CRTStyle.current
    @State private var keyStatus: APIKeyStore.Status?
    @State private var canImportKey = false
    @ObservedObject private var toolPrefs = ToolPreferences.shared
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @ObservedObject private var fontPrefs = FontPreferences.shared
    @ObservedObject var panes: PaneStore
    @ObservedObject var discovery: DiscoveryStore
    @Binding var tab: SettingsTab
    let openTool: (SettingsTool) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft = SettingsDraft()
    @State private var keyEntries: [RouterClient.APIKeyEntry] = []
    @State private var keyListUnavailable = false
    @State private var showKeyValues = false
    /// Result line from the last provider scan (Settings → Models → Refresh).
    @State private var keyScanNote = ""
    /// Inline validation for the Settings footer/workspace forms. Previously
    /// an invalid URL dismissed the sheet and an invalid add cleared the
    /// fields while the error sat behind the modal where nobody could see it.
    @State private var serverURLError: String?
    @State private var workspaceFormError: String?
    /// Per-class daily token cap switches read from and written to the
    /// dispatcher's `bounds` command (Settings → Dispatcher).
    @State private var dailyTokenCaps = DailyTokenCaps.allOn
    @State private var dailyTokenCapsAvailable = true
    @State private var dailyTokenCapsNote = ""

    private var chat: ChatModel { panes.primary }

    private var keyProviderOptions: [APIKeyStore.Provider] {
        APIKeyStore.providers(from: keyEntries)
    }

    private var selectedKeyEntry: RouterClient.APIKeyEntry? {
        if keyProvider == APIKeyStore.defaultProvider {
            return keyEntries.first { $0.id == "gemini" && $0.category == "gemini" }
        }
        return keyEntries.first { $0.id == keyProvider && $0.category != "gemini" }
    }

    private var keyProviderName: String {
        selectedKeyEntry?.name
            ?? keyProviderOptions.first { $0.id == keyProvider }?.name
            ?? "Google Gemini"
    }

    private var keyPlaceholder: String { "paste \(keyProviderName) key" }

    private var keyStored: Bool {
        if let entry = selectedKeyEntry { return entry.configured }
        return keyProvider == APIKeyStore.defaultProvider
            ? (keyStatus?.configured ?? false) : false
    }

    private var keyStatusText: String {
        if let entry = selectedKeyEntry {
            if entry.source == "env" {
                return "\(entry.name): key from \(entry.envVar ?? "environment")"
            }
            return entry.configured
                ? "\(entry.name): key stored for the dispatcher"
                : "\(entry.name): no key stored - add one above"
        }
        guard keyProvider == APIKeyStore.defaultProvider else {
            return keyStatus == nil
                ? "\(keyProviderName): dispatcher unavailable"
                : "\(keyProviderName): no key stored - add one above"
        }
        guard let status = keyStatus else {
            return "Google Gemini: dispatcher unavailable"
        }
        if status.envOverride { return "Google Gemini: key from GEMINI_API_KEY" }
        return status.configured
            ? "Google Gemini: key stored for the dispatcher"
            : "Google Gemini: no key stored - add one above"
    }

    private func loadDailyTokenCaps() async {
        guard let client = RouterClient() else {
            dailyTokenCapsAvailable = false
            dailyTokenCapsNote = "Dispatcher unavailable."
            return
        }
        do {
            let report = try await client.boundsStatus()
            if let parsed = DailyTokenCaps.parse(report: report) {
                dailyTokenCaps = parsed
                dailyTokenCapsAvailable = true
                dailyTokenCapsNote = ""
            } else {
                dailyTokenCapsAvailable = false
                dailyTokenCapsNote = "The bundled dispatcher does not report daily token cap settings."
            }
        } catch {
            dailyTokenCapsAvailable = false
            dailyTokenCapsNote = "Could not read daily token caps: \(error.localizedDescription)"
        }
    }

    private func applyDailyTokenCap(_ target: String, enabled: Bool) {
        dailyTokenCaps.set(target, enabled: enabled)
        guard let client = RouterClient() else {
            dailyTokenCapsAvailable = false
            dailyTokenCapsNote = "Dispatcher unavailable."
            return
        }
        Task {
            do {
                _ = try await client.setDailyTokenCap(target: target, enabled: enabled)
                let report = try await client.boundsStatus()
                if let parsed = DailyTokenCaps.parse(report: report) {
                    dailyTokenCaps = parsed
                    dailyTokenCapsAvailable = true
                    dailyTokenCapsNote = ""
                }
            } catch {
                let message = "Could not update daily token caps: \(error.localizedDescription)"
                // Reload the stored values after a failed optimistic update,
                // but preserve the error: loadDailyTokenCaps clears notes on
                // success, which otherwise hid why the toggle snapped back.
                await loadDailyTokenCaps()
                dailyTokenCapsNote = message
            }
        }
    }

    private func refreshKeyState() {
        keyStatus = APIKeyStore.status()
        canImportKey = !(keyStatus?.configured ?? false)
            && APIKeyStore.legacyItemExists()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetTitle(systemImage: "gearshape", title: "Settings")
                .padding(.bottom, 10)
            Picker("", selection: $tab) {
                ForEach(SettingsTab.allCases) { item in
                    Text(item.rawValue).tag(item)
                        .accessibilityIdentifier("settings.tab.\(item.rawValue.lowercased())")
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .font(AppTheme.Text.label)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Settings tab")
            .accessibilityIdentifier("settings.tab")
            .padding(.bottom, 12)
            // Settings outgrew a laptop screen; the sections scroll so the
            // footer (Cancel / Save & Reconnect) is always reachable.
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if tab == .general {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Workspace")
                        SettingsRow(label: "Folder") {
                            Text(chat.workspaceURL.path)
                                .font(AppTheme.Text.label)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.open(chat.workspaceURL)
                            }
                            Button("Choose…") { chooseFolder() }
                        }
                        SettingsNote("Stores chat sessions and the agent sandbox root.")
                    }
                    // Per-pane text sizes: a once-in-a-while adjustment that used to
                    // sit in the working bar of every chat pane.
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Appearance")
                        SettingsRow(label: "Font") {
                            Picker("", selection: $fontPrefs.familyName) {
                                ForEach(fontPrefs.choices, id: \.self) { family in
                                    Text(family).tag(family)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 240)
                            .accessibilityLabel("Conversation font")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Conversation pane") {
                            PaneSizePicker(chat: chat,
                                           keyPath: \.conversationTextSize,
                                           label: "Conversation pane text size",
                                           identifier: "settings.size.conversation")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Dispatcher pane") {
                            PaneSizePicker(chat: chat,
                                           keyPath: \.dispatcherTextSize,
                                           label: "Dispatcher pane text size",
                                           identifier: "settings.size.dispatcher")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Thinking & tools") {
                            PaneSizePicker(chat: chat,
                                           keyPath: \.activityTextSize,
                                           label: "Thinking and tools text size",
                                           identifier: "settings.size.activity")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Transcript") {
                            Picker("", selection: $crtStyle) {
                                ForEach(CRTStyle.allCases) { style in
                                    Text(style.label).tag(style)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 260)
                            .accessibilityLabel("Transcript theme")
                            .onChange(of: crtStyle) { _, style in
                                CRTStyle.set(style)
                            }
                            Spacer(minLength: 0)
                        }
                        SettingsNote("Applies immediately to each pane. Soft CRT uses warm off-white body text with amber headings and links; Full amber keeps the phosphor body.")
                    }
                    }
                    if tab == .models {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Model server")
                        SettingsRow(label: "Base URL") {
                            TextField("http://127.0.0.1:1234/v1", text: $draft.url)
                                .textFieldStyle(.roundedBorder)
                                .font(AppTheme.Text.label)
                                .frame(width: 400)
                                .accessibilityLabel("Model server base URL")
                                .accessibilityIdentifier("settings.serverURL")
                                .onChange(of: draft.url) { _, _ in
                                    serverURLError = nil
                                }
                            Spacer(minLength: 0)
                        }
                        SettingsNote("OpenAI-compatible /v1 base URL: LM Studio, LAN host, or HTTPS endpoint.")
                        if let serverURLError {
                            Text(serverURLError)
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.serverError")
                        }
                    }
                    }
                    if tab == .models {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Provider API keys")
                        HStack(spacing: 8) {
                            Picker("Provider", selection: $keyProvider) {
                                ForEach(keyProviderOptions) { option in
                                    Text(option.name).tag(option.id)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 190)
                            .accessibilityLabel("Key provider")
                            .accessibilityIdentifier("settings.key.provider")
                            SecureField(keyPlaceholder, text: $apiKeyField)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 300)
                                .accessibilityLabel("Key for \(keyProviderName)")
                                .accessibilityIdentifier("settings.key.field")
                            Button("Save") {
                                let trimmed = apiKeyField
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty {
                                    APIKeyStore.store(trimmed, provider: keyProvider)
                                }
                                apiKeyField = ""
                                refreshKeyState()
                                Task { await loadKeyList() }
                            }
                            .accessibilityIdentifier("settings.key.save")
                            Button("Clear") {
                                APIKeyStore.clear(provider: keyProvider)
                                apiKeyField = ""
                                refreshKeyState()
                                Task { await loadKeyList() }
                            }
                            .accessibilityIdentifier("settings.key.clear")
                            if canImportKey && keyProvider == APIKeyStore.defaultProvider {
                                Button("Import from Keychain") {
                                    APIKeyStore.importLegacyKey()
                                    refreshKeyState()
                                    Task { await loadKeyList() }
                                }
                                .help("Move the key an older build stored in your login Keychain")
                            }
                        }
                        HStack(spacing: 6) {
                            Image(systemName: keyStored
                                  ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            Text(keyStatusText)
                        }
                        .font(AppTheme.Text.label)
                        .accessibilityIdentifier("settings.key.status")
                        SettingsNote("Choose the provider first, then paste its key. Each provider has its own slot, so saving one key never replaces another provider's key (for example, a DeepInfra key cannot overwrite your Gemini key). Stored by the dispatcher in ~/.cowcat.ai/dispatcher/config.json (mode 0600).")
                    }
                    .onAppear { refreshKeyState() }
                    .onChange(of: keyProvider) { _, _ in
                        apiKeyField = ""
                        refreshKeyState()
                    }
                    Divider()
                    allKeysSection
                    }
                    if tab == .dispatcher {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Dispatcher behaviour")
                        Toggle("Wake local models before dispatch",
                               isOn: $routerControl.wakeLocalModels)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Wake local models before dispatch")
                            .accessibilityIdentifier("settings.dispatcher.wakeLocal")
                        SettingsNote("Starts LM Studio's server and JIT-loads local or LM Link models on demand during dispatch.")
                        Toggle("Treat dispatcher calls as mobile",
                               isOn: $routerControl.mobileDispatcher)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Treat dispatcher calls as mobile")
                            .accessibilityIdentifier("settings.dispatcher.mobileMode")
                            .padding(.top, 4)
                        SettingsNote("Latency-biased routing, 700-token output cap, terse system prompt. Applies to every dispatcher call from this Mac.")
                        HStack(spacing: 8) {
                            Text("LAN/local timeout")
                            Spacer(minLength: 8)
                            Picker("", selection: $routerControl.lanTimeoutSeconds) {
                                ForEach(RouterControlSettings.lanTimeoutChoices) { choice in
                                    Text(choice.label).tag(choice.seconds)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170)
                            .accessibilityLabel("LAN/local timeout")
                            .accessibilityIdentifier("settings.dispatcher.lanTimeout")
                        }
                        .padding(.top, 4)
                        SettingsNote("Default per-job timeout for local and LAN models (dispatcher jobs and direct LAN requests). Raise it for very slow local servers such as a large llama-swap model; an explicit per-job timeout still wins.")
                        Toggle("Review finished queue jobs",
                               isOn: $routerControl.autoReviewEnabled)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Review finished queue jobs")
                            .accessibilityIdentifier("settings.dispatcher.autoReview")
                            .padding(.top, 4)
                        SettingsNote("Runs a silent second-model quality review after each successful queue job. Turn off to save model calls and tokens; dispatch keeps learning from explicit feedback and job outcomes.")
                        Divider().padding(.vertical, 4)
                        SettingsSectionHeader(title: "Daily token caps")
                        Toggle("Enforce daily token caps",
                               isOn: Binding(
                                   get: { dailyTokenCaps.all },
                                   set: { applyDailyTokenCap("all", enabled: $0) }))
                            .toggleStyle(.switch)
                            .accessibilityLabel("Enforce daily token caps")
                            .accessibilityIdentifier("settings.dispatcher.dailyCapAll")
                            .disabled(!dailyTokenCapsAvailable)
                        SettingsNote("Master switch for the daily token cap on every hosted model class. Turn it off to stop only the daily token limits; request, rate, spend and loop bounds stay in force. Local and LAN models are always exempt.")
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)],
                                  alignment: .leading, spacing: 6) {
                            ForEach(DailyTokenCaps.classes, id: \.self) { cls in
                                Toggle(DailyTokenCaps.label(for: cls), isOn: Binding(
                                    get: { dailyTokenCaps.values[cls] ?? true },
                                    set: { applyDailyTokenCap(cls, enabled: $0) }))
                                    .toggleStyle(.checkbox)
                                    .disabled(!dailyTokenCaps.all || !dailyTokenCapsAvailable)
                                    .accessibilityLabel("Daily token cap for \(DailyTokenCaps.label(for: cls))")
                                    .accessibilityIdentifier("settings.dispatcher.dailyCap.\(cls)")
                            }
                        }
                        .padding(.top, 2)
                        if !dailyTokenCapsNote.isEmpty {
                            SettingsNote(dailyTokenCapsNote)
                        }
                        Toggle("Open-network models",
                               isOn: $routerControl.openNetModelsEnabled)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Open-network models")
                            .accessibilityIdentifier("settings.dispatcher.openNet")
                            .disabled(routerControl.sensitiveMode)
                            .padding(.top, 4)
                        SettingsNote("Enables open-network endpoints (Hugging Face, OpenRouter, NVIDIA, Groq, …). Off by default; a configured key is also required.")
                        Toggle("Sensitive mode: on-device and LAN-only",
                               isOn: $routerControl.sensitiveMode)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Sensitive mode")
                            .accessibilityIdentifier("settings.dispatcher.sensitiveMode")
                            .padding(.top, 4)
                        SettingsNote("Restricts the app and dispatcher to This Mac and fully LAN-only llama-swap servers. Blocks all WAN providers and LM Link; LAN selections are flagged.")
                    }
                    .task { await loadDailyTokenCaps() }
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(
                            title: "Always-allowed tools ("
                                + TechnicalFormat.count(toolPrefs.alwaysAllowed.count) + ")")
                        if toolPrefs.alwaysAllowed.isEmpty {
                            SettingsNote("None. Every tool prompts.")
                        } else {
                            ForEach(toolPrefs.alwaysAllowed.sorted(), id: \.self) { tool in
                                HStack {
                                    Image(systemName: "checkmark.circle")
                                        .foregroundStyle(AppTheme.textTertiary)
                                    Text(tool).font(AppTheme.Text.body)
                                    Spacer()
                                    Button("Revoke") { toolPrefs.revokeAlwaysAllow(tool) }
                                        .font(AppTheme.Text.label)
                                }
                            }
                        }
                    }
                    }
                    if tab == .general {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            SettingsSectionHeader(title: "Workspaces")
                            Spacer()
                            Button("Refresh devices") { Task { await panes.refreshAll() } }
                                .font(AppTheme.Text.label)
                        }
                        ForEach(chat.workspaces) { ws in
                            HStack(spacing: 8) {
                                Image(systemName: ws.systemImage)
                                    .frame(width: 16)
                                    .foregroundStyle(ws.id == chat.activeWorkspaceID
                                                     ? AppTheme.accent : .white.opacity(0.7))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ws.name)
                                        .font(AppTheme.Text.labelStrong)
                                    Text(ws.subtitle)
                                        .font(AppTheme.Text.label)
                                        .foregroundStyle(AppTheme.textSecondary)
                                }
                                Spacer()
                                if ws.id != chat.activeWorkspaceID {
                                    Button("Use") { panes.switchWorkspace(ws.id) }
                                }
                                if ws.kind == .remoteHTTP || ws.kind == .ssh {
                                    Button("Remove") {
                                        chat.removeWorkspace(id: ws.id)
                                        Task { await panes.refreshAll() }
                                    }
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            TextField("Name", text: $draft.wsName).frame(width: 110)
                            TextField("host:1234 or https://host:1234", text: $draft.wsURL).frame(width: 210)
                            Button("Add remote") {
                                if let id = chat.addRemoteWorkspace(name: draft.wsName,
                                                                    url: draft.wsURL) {
                                    workspaceFormError = nil
                                    draft.wsName = ""
                                    draft.wsURL = ""
                                    Task {
                                        await panes.refreshAll()
                                        panes.switchWorkspace(id)
                                    }
                                } else {
                                    workspaceFormError =
                                        "Enter a valid host[:port] or http(s) URL for the remote workspace."
                                }
                            }
                        }
                        if let preview = EndpointInput.normalizedBase(draft.wsURL),
                           preview != draft.wsURL.trimmingCharacters(in: .whitespaces) {
                            Text("saves as \(preview)")
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        HStack(spacing: 6) {
                            TextField("Name", text: $draft.sshName).frame(width: 90)
                            TextField("user", text: $draft.sshUser).frame(width: 80)
                            TextField("host", text: $draft.sshHost).frame(width: 130)
                            TextField("22", text: $draft.sshPort).frame(width: 42)
                            TextField("~/path", text: $draft.sshRoot).frame(width: 110)
                            Button("Add SSH") {
                                let portText = draft.sshPort
                                    .trimmingCharacters(in: .whitespaces)
                                let port = portText.isEmpty ? 22 : Int(portText)
                                if let port, (1...65_535).contains(port),
                                   let id = chat.addSSHWorkspace(
                                    name: draft.sshName,
                                    user: draft.sshUser,
                                    host: draft.sshHost,
                                    port: port,
                                    root: draft.sshRoot) {
                                    workspaceFormError = nil
                                    draft.sshName = ""
                                    draft.sshUser = ""
                                    draft.sshHost = ""
                                    draft.sshRoot = "~"
                                    Task {
                                        await panes.refreshAll()
                                        panes.switchWorkspace(id)
                                    }
                                } else if port == nil || !(1...65_535).contains(port ?? 0) {
                                    workspaceFormError = "SSH port must be a number from 1 to 65535."
                                } else {
                                    workspaceFormError = "SSH user and host are required."
                                }
                            }
                        }
                        if let workspaceFormError {
                            Text(workspaceFormError)
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.workspaceError")
                        }
                        SettingsNote("Requires Remote Login on the target host. Agent tools execute remotely under the given path.")
                    }
                    }
                    if tab == .tools {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Tools")
                        HStack(spacing: 8) {
                            Button("Markdown Viewer…") { openTool(.markdown) }
                                .accessibilityIdentifier("settings.tools.markdown")
                            Button("Keyboard Shortcuts…") { openTool(.shortcuts) }
                                .accessibilityIdentifier("settings.tools.shortcuts")
                            Button("Remote Workspace Files…") { openTool(.remoteFiles) }
                                .disabled(chat.activeWorkspace.sshConfig == nil)
                                .accessibilityIdentifier("settings.tools.remoteFiles")
                        }
                        SettingsNote("Remote Workspace Files requires an active SSH workspace.")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Agent loop")
                        Toggle("Unlimited tool rounds",
                               isOn: $toolPrefs.unlimitedToolRounds)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Unlimited tool rounds")
                            .accessibilityIdentifier("settings.tools.unlimitedRounds")
                        SettingsNote(toolPrefs.unlimitedToolRounds
                            ? "No round cap: the agent keeps calling tools until it produces a final answer. Stop still ends the turn."
                            : "The agent stops after \(ChatModel.AgentTuning.maxToolRounds) tool rounds per message without a final answer. Turn this on for long multi-file tasks.")
                    }
                    }
                    if tab == .models {
                    Divider()
                    DiscoverySection(panes: panes, discovery: discovery)
                    }
                    if tab == .connectors {
                    ConnectorsSettingsView()
                    }
                    if tab == .skills {
                    SkillsView(workspaceURL: chat.workspaceURL, embedded: true)
                        .frame(height: 512)
                    }
                    if tab == .memory {
                    MemorySettingsView()
                    }
                    if tab == .version {
                    versionPane
                    }
                }
                .padding(.trailing, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 540)
            Divider()
                .padding(.top, 8)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("settings.cancel")
                if tab == .connectors {
                    // Connector credentials have their own Save/Connect actions;
                    // the sheet's server-URL save has nothing to apply here.
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("settings.save")
                } else {
                    Button("Save & Reconnect") {
                        if chat.saveServerURL(draft.url) {
                            serverURLError = nil
                            dismiss()
                        } else {
                            serverURLError =
                                "Enter an http(s) URL with a host, for example http://127.0.0.1:1234/v1."
                            // Save is global to the sheet; make sure the inline
                            // error is visible even when another tab triggered it.
                            tab = .models
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.save")
                }
            }
            .padding(.top, 10)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
        // The Skills tab is a two-column manager; widen the sheet for it.
        // Connectors needs room for the OAuth setup notes; the other tabs keep
        // enough width for all eight segmented labels.
        .frame(minWidth: tab == .skills ? 920 : (tab == .connectors ? 720 : 660))
        .background(AppTheme.surface)
        .onAppear {
            draft.url = chat.serverURLString
            refreshKeyState()
        }
        .task { await loadKeyList() }
    }

    /// Settings -> API Keys: every provider the dispatcher can call, with its
    /// key source. Values stay masked until the user turns on Show key values;
    /// the dispatcher omits them from the listing while the toggle is off.
    @ViewBuilder
    private var allKeysSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SettingsSectionHeader(title: "All API keys")
                Spacer()
                Toggle("Show key values", isOn: $showKeyValues)
                    .toggleStyle(.switch)
                    .accessibilityLabel("Show key values")
                    .accessibilityIdentifier("settings.keys.reveal")
                    .onChange(of: showKeyValues) { _, reveal in
                        Task { await loadKeyList(reveal: reveal) }
                    }
                Button("Refresh") {
                    Task {
                        await loadKeyList()
                        await scanKeyedProviders()
                    }
                }
                .accessibilityIdentifier("settings.keys.refresh")
            }
            SettingsNote("Every provider the dispatcher can call and where its key comes from. Values stay masked until Show key values is on. Refresh also scans keyed providers so a newly added key shows as connected.")
            if !keyScanNote.isEmpty {
                SettingsNote(keyScanNote)
            }
            if keyListUnavailable {
                SettingsNote("Dispatcher unavailable - the key listing could not be loaded.")
            } else if keyEntries.isEmpty {
                SettingsNote("No providers reported.")
            } else {
                ForEach(keyGroups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.title)
                            .font(AppTheme.Text.microStrong)
                            .foregroundStyle(AppTheme.textTertiary)
                            .padding(.top, 4)
                        ForEach(group.entries, id: \.rowID) { entry in
                            apiKeyRow(entry)
                        }
                    }
                }
            }
        }
    }

    private var keyGroups: [APIKeyGroup] {
        let categories: [(id: String, title: String)] = [
            ("gemini", "Gemini"),
            ("open_net", "Open-network providers"),
            ("llamaswap", "llama-swap servers"),
            ("local", "Local"),
        ]
        return categories.compactMap { item in
            let entries = keyEntries.filter { $0.category == item.id }
            guard !entries.isEmpty else { return nil }
            return APIKeyGroup(id: item.id, title: item.title, entries: entries)
        }
    }

    private func apiKeyRow(_ entry: RouterClient.APIKeyEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: entry.configured ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(entry.configured ? AppTheme.accent : AppTheme.textTertiary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(AppTheme.Text.labelStrong)
                Text(keySourceLabel(entry))
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
            Spacer(minLength: 12)
            if entry.configured {
                Text(entry.value ?? String(repeating: "•", count: 12))
                    .font(AppTheme.Text.label)
                    .foregroundStyle(entry.value == nil
                                     ? AppTheme.textTertiary : AppTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.key.value.\(entry.rowID)")
                if let value = entry.value {
                    Button("Copy") { copyToPasteboard(value) }
                        .font(AppTheme.Text.label)
                }
            } else {
                Text("Not configured")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }

    private func keySourceLabel(_ entry: RouterClient.APIKeyEntry) -> String {
        guard entry.configured else { return "no key configured" }
        if entry.source == "env" {
            return "from " + (entry.envVar ?? "environment")
        }
        return "stored in dispatcher config"
    }

    private func loadKeyList(reveal: Bool? = nil) async {
        let wantValues = reveal ?? showKeyValues
        guard let router = RouterClient() else {
            keyEntries = []
            keyListUnavailable = true
            return
        }
        do {
            let list = try await router.listKeys(reveal: wantValues)
            keyEntries = list.providers
            keyListUnavailable = false
            let options = APIKeyStore.providers(from: list.providers)
            if !options.contains(where: { $0.id == keyProvider }) {
                keyProvider = APIKeyStore.defaultProvider
            }
        } catch {
            keyEntries = []
            keyListUnavailable = true
        }
    }

    /// Refresh's second half: ask the dispatcher to probe the keyed providers and
    /// record their catalogues, which is what turns "key stored" into "connected"
    /// in the provider strip.
    private func scanKeyedProviders() async {
        guard let router = RouterClient() else { keyScanNote = ""; return }
        do {
            let result = try await router.probeOpenNet()
            let summary = (result["summary"] as? [String: Any]) ?? [:]
            let reachable = summary.filter {
                (($0.value as? [String: Any])?["kind"] as? String) == "ok"
            }.count
            let catalogued = result["probed"] as? Int ?? summary.count
            keyScanNote = catalogued == 0
                ? "No providers to scan."
                : "Scanned \(catalogued) providers: \(reachable) reachable with their key."
        } catch {
            keyScanNote = "Provider scan failed: \(error.localizedDescription)"
        }
        await loadKeyList()
        // The picker caches its catalog; a provider that just became reachable
        // (LAN after its keys arrived, an open-net catalogue after a probe) has
        // to be re-listed or its models stay missing until the next launch.
        await chat.refreshModels()
    }

    /// Settings → Version tab: the version numbers that used to sit in the
    /// bottom-strip chip, with copy buttons.
    private var versionPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionHeader(title: "Version")
            SettingsRow(label: "cowcat.ai") {
                Text(AppVersionInfo.display)
                    .font(AppTheme.Text.body)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Copy") { copyToPasteboard(AppVersionInfo.display) }
                    .accessibilityIdentifier("settings.version.app")
            }
            SettingsRow(label: "Build") {
                Text(AppVersionInfo.build.isEmpty ? "-" : AppVersionInfo.build)
                    .font(AppTheme.Text.body)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Copy") {
                    if !AppVersionInfo.build.isEmpty {
                        copyToPasteboard(AppVersionInfo.build)
                    }
                }
                .disabled(AppVersionInfo.build.isEmpty)
            }
            SettingsRow(label: "Dispatcher core") {
                Text(DispatcherCoreInfo.version)
                    .font(AppTheme.Text.body)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Copy") { copyToPasteboard(DispatcherCoreInfo.version) }
                    .accessibilityIdentifier("settings.version.dispatcher")
            }
            SettingsNote("The app version is stamped into the bundle at build time; the dispatcher core version is compiled into cowcat.ai and shown in the dispatcher protocol trace.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = chat.workspaceURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        panes.changeWorkspaceFolder(url)
    }
}

/// One per-pane text-size picker for the Settings sheet.
///
/// It observes `ChatModel` itself: `SettingsView` holds only `PaneStore`, so
/// a `Picker` built directly in the sheet did not re-render when the size
/// changed — the value persisted and the pane rebuilt, but the control kept
/// showing the size it opened with. Observing the model here fixes the display.
private struct PaneSizePicker: View {
    @ObservedObject var chat: ChatModel
    let keyPath: ReferenceWritableKeyPath<ChatModel, CGFloat>
    let label: String
    let identifier: String

    var body: some View {
        let current = Int(chat[keyPath: keyPath])
        // Keep an unexpected stored value visible instead of an empty control.
        let options = ChatModel.textSizes.contains(current)
            ? ChatModel.textSizes
            : (ChatModel.textSizes + [current]).sorted()
        Picker("", selection: Binding(
            get: { Int(chat[keyPath: keyPath]) },
            set: { chat[keyPath: keyPath] = CGFloat($0) })) {
            ForEach(options, id: \.self) { size in
                Text(verbatim: "\(size) pt").tag(size)
            }
        }
        .labelsHidden()
        .frame(width: 90)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Window tabbing / indicators

/// Configures the hosting window for native macOS window tabbing.
private struct WindowTabbingAccessor: NSViewRepresentable {
    static let minimumSize = NSSize(width: 980, height: 640)
    static let preferredSize = NSSize(width: 1220, height: 810)
    var onWindow: ((NSWindow) -> Void)? = nil

    /// Remembers which window was last reported so updateNSView only fires
    /// when the host actually changes (e.g. a tab moved to another window).
    final class Coordinator: @unchecked Sendable {
        weak var window: NSWindow?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            coordinator.window = window
            onWindow?(window)
            window.tabbingMode = .preferred
            window.tabbingIdentifier = NSWindow.TabbingIdentifier("cowcat.ai")
            // Pin a usable floor; macOS tiling/state restore can otherwise
            // leave the app as a ~150 pt stamp where nothing lays out.
            window.contentMinSize = Self.minimumSize
            let repair: () -> Void = {
                let frame = window.frame
                let onScreen = NSScreen.screens.contains {
                    $0.visibleFrame.intersects(frame)
                }
                if !onScreen
                    || frame.width < Self.minimumSize.width
                    || frame.height < Self.minimumSize.height {
                    window.setContentSize(Self.preferredSize)
                    window.center()
                }
            }
            repair()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { repair() }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Moving a tab into another window reparents this view; keep the
        // window-targeted commands pointed at its current host.
        guard let window = nsView.window,
              window !== context.coordinator.window else { return }
        context.coordinator.window = window
        onWindow?(window)
    }
}

