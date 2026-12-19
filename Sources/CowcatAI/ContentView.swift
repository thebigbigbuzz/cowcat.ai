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
    /// first (window restore, split changes): re-lay out and clip so a stale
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
    var scrollFraction: Double = 1
    var followsOutput: Bool = true
    var onUserScroll: ((Double) -> Void)? = nil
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
        var lastFollowsOutput: Bool?
        var lastScrollFraction: Double?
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
        coordinator.renderer?.onUserScroll = onUserScroll
        if coordinator.lastFollowsOutput != followsOutput {
            coordinator.lastFollowsOutput = followsOutput
            if followsOutput {
                coordinator.renderer?.scrollToBottom()
            } else {
                coordinator.lastScrollFraction = scrollFraction
                coordinator.renderer?.setScrollFraction(scrollFraction)
            }
        } else if !followsOutput, coordinator.lastScrollFraction != scrollFraction {
            coordinator.lastScrollFraction = scrollFraction
            coordinator.renderer?.setScrollFraction(scrollFraction)
        }
        nsView.isPaused = true
        nsView.enableSetNeedsDisplay = true
        nsView.needsDisplay = true
    }
}

/// The front-of-window Sensitive control: one click forces the dispatcher
/// and the primary agent to on-device models only.
private struct SensitiveModeButton: View {
    @ObservedObject private var routerControl = RouterControlSettings.shared

    var body: some View {
        Button {
            routerControl.sensitiveMode.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: routerControl.sensitiveMode
                      ? "lock.shield.fill" : "lock.shield")
                Text("Sensitive")
                    .font(AppTheme.Text.label)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: AppTheme.hitTarget)
            .background(routerControl.sensitiveMode
                        ? AppTheme.accent.opacity(0.22) : Color.clear,
                        in: Capsule())
            .overlay(Capsule().stroke(routerControl.sensitiveMode
                                      ? AppTheme.accent : AppTheme.controlBorder,
                                      lineWidth: 1))
            .foregroundStyle(routerControl.sensitiveMode
                             ? AppTheme.accent : AppTheme.textPrimary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(routerControl.sensitiveMode
              ? "Sensitive mode is ON: dispatcher and primary agent use on-device models only. Click to turn off."
              : "Sensitive mode: force the dispatcher and primary agent to on-device models only.")
        .accessibilityLabel("Sensitive mode")
        .accessibilityValue(routerControl.sensitiveMode ? "On" : "Off")
        .accessibilityIdentifier("appbar.sensitive")
    }
}

private struct AppBarAction: View {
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

private struct SplitHandleView: View {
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
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in onDrag(value.translation.width) }
                .onEnded { _ in onEnd() }
        )
        .onTapGesture(count: 2) { onReset() }
        .help("Drag to resize; double-click to reset")
        .accessibilityLabel("Resize split panes")
    }
}

private final class UIState: ObservableObject {
    @Published var showSettings = false
    @Published var showMarkdown = false
    @Published var showRemoteFiles = false
    @Published var showSkills = false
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
    let title: String
    var detail: String = ""
    var active: Bool = false
    var color: Color = .white.opacity(0.62)
    var identifier: String? = nil
    var onLatest: (() -> Void)? = nil
    let trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            if active {
                ProgressView().controlSize(.mini).scaleEffect(0.65)
            } else {
                Circle().fill(color.opacity(0.75)).frame(width: 5, height: 5)
            }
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
            if let onLatest {
                Button(action: onLatest) {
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
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 20)
        .background(AppTheme.elevated.opacity(0.35))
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
    @StateObject private var modelServer = LMSServerStore()
    @StateObject private var discovery = DiscoveryStore()
    @ObservedObject private var fontPrefs = FontPreferences.shared
    @State private var setupIssues: [String] = []

    private var activeChat: ChatModel {
        if panes.activePane == .secondary, let secondary = panes.secondary {
            return secondary
        }
        return panes.primary
    }

    var body: some View {
        VStack(spacing: 0) {
            appBar
            if let secondary = panes.secondary {
                splitPanes(secondary)
            } else {
                ChatPaneView(chat: panes.primary, panes: panes,
                             isFocused: false, onManageWorkspaces: { ui.showSettings = true })
            }
            statusStrip
        }
        .background(AppTheme.surface.ignoresSafeArea())
        .background(WindowTabbingAccessor())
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
            SettingsView(panes: panes, discovery: discovery) { tool in
                // Sheets cannot stack: close Settings, then open the tool.
                ui.showSettings = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    switch tool {
                    case .markdown: ui.showMarkdown = true
                    case .skills: ui.showSkills = true
                    case .shortcuts: ui.showShortcuts = true
                    case .remoteFiles: ui.showRemoteFiles = true
                    }
                }
            }
        }
        .sheet(isPresented: $ui.showMarkdown) {
            MarkdownViewerView(workspace: panes.primary.workspaceURL)
        }
        .sheet(isPresented: $ui.showSkills) {
            SkillsView(workspaceURL: panes.primary.workspaceURL)
        }
        .sheet(isPresented: $ui.showLmStudioImport) {
            LmStudioImportView(workspaceURL: panes.primary.workspaceURL) {
                panes.primary.loadIndex()
                if let secondary = panes.secondary { secondary.loadIndex() }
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
            ui.showSkills = true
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
        .onAppear {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    private var statusStrip: some View {
        StatusStripView(chat: activeChat, modelServer: modelServer, panes: panes,
                        onOpenModels: { ui.showModelServer = true })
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
                .stroke(.white.opacity(0.15), lineWidth: 1))
        }
        .transition(.opacity)
    }

    private var appBar: some View {
        HStack(spacing: 10) {
            // The mark is drawn, not an SF Symbol: a bolt said "power", not
            // the tool this app is named for.
            CowcatAIMark(size: 16)
            Text("cowcat.ai")
                .font(AppTheme.Text.heading)
            Spacer(minLength: 8)
            SensitiveModeButton()
            AppBarAction(icon: "binoculars.fill",
                         help: "Data Mining (Shift+Cmd+R)",
                         identifier: "appbar.research") {
                ui.showResearch = true
            }
            AppBarAction(icon: "chart.bar.doc.horizontal",
                         help: "Dispatcher dashboard (Shift+Cmd+D)",
                         identifier: "appbar.dispatcher") {
                ui.showRouter = true
            }
            AppBarAction(icon: panes.isSplit
                         ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                         help: "Toggle side-by-side panes",
                         identifier: "appbar.split") {
                panes.toggleSplit()
            }
            AppBarAction(
                icon: "square.stack.3d.up",
                title: "Models",
                help: "Models — This Mac & LM Link (Shift+Cmd+L)",
                badge: modelServer.server == nil
                    ? .gray : (modelServer.isRunning ? .green : .red),
                identifier: "appbar.models"
            ) {
                ui.showModelServer = true
            }
            AppBarAction(icon: "gearshape", help: "Settings",
                         identifier: "appbar.settings") {
                ui.showSettings = true
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(AppTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.separator).frame(height: 1)
        }
    }

    private func splitPanes(_ secondary: ChatModel) -> some View {
        GeometryReader { geometry in
            // Total divider footprint: 26pt handle + one character of gutter on
            // each side (see SplitHandleView). Must match so the two panes
            // don't overflow the shared width.
            let dividerWidth = AppTheme.charWidth * 2 + 26
            let available = max(1, geometry.size.width - dividerWidth)
            let primaryWidth = available * CGFloat(panes.splitFraction)
            HStack(spacing: 0) {
                ChatPaneView(chat: panes.primary, panes: panes,
                             isFocused: panes.activePane == .primary,
                             onManageWorkspaces: { ui.showSettings = true })
                    .frame(width: primaryWidth)
                    .simultaneousGesture(TapGesture().onEnded {
                        panes.activate(.primary)
                    })
                SplitHandleView(
                    onDrag: { translation in
                        panes.updateSplitDrag(translation: translation,
                                              totalWidth: available)
                    },
                    onEnd: panes.endSplitDrag,
                    onReset: panes.resetSplit
                )
                ChatPaneView(chat: secondary, panes: panes,
                             isFocused: panes.activePane == .secondary,
                             onManageWorkspaces: { ui.showSettings = true })
                    .frame(width: available - primaryWidth)
                    .simultaneousGesture(TapGesture().onEnded {
                        panes.activate(.secondary)
                    })
            }
        }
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

struct ChatPaneView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var panes: PaneStore
    @ObservedObject private var toolPrefs = ToolPreferences.shared
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @State private var sessionPendingDelete: SessionIndexEntry?
    @State private var dropActive = false
    /// Width of the right-hand activity panel; drag the divider to resize.
    @State private var activityWidth: CGFloat = 420
    @State private var showActivity = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isFocused: Bool
    /// Opens Settings (owned by the sheet host, not the pane) for workspace
    /// management from the pane bar's workspace chooser.
    let onManageWorkspaces: () -> Void

    /// The badge already says "Connecting"; printing "connecting..." next to it
    /// is noise. Suppress the text when it only restates the badge.
    private var activity: ChatActivity {
        ChatStatusClassifier.activity(
            isStreaming: chat.isStreaming,
            hasApproval: chat.pendingApproval != nil,
            status: chat.status)
    }

    private var activityDetail: String {
        var parts = [activity.label]
        if chat.isStreaming,
           let tool = chat.messages.last(where: { $0.role == .tool })?.toolName,
           !tool.isEmpty {
            parts.append(tool)
        }
        return parts.joined(separator: " · ")
    }

    private var latestAction: (() -> Void)? {
        chat.followsOutput ? nil : { chat.jumpToLatest() }
    }

    private var statusTitle: String {
        let raw = chat.status.lowercased()
        if raw.hasPrefix("error") { return "Error" }
        if chat.isStreaming { return "Thinking" }
        return "Status"
    }

    private var statusDetail: String {
        let raw = chat.status.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.lowercased().hasPrefix("error") {
            return raw.replacingOccurrences(of: "error: ", with: "")
        }
        if chat.isStreaming { return activity == .thinking ? "" : activity.label }
        if raw.isEmpty { return "Ready" }
        return raw.prefix(1).uppercased() + String(raw.dropFirst())
    }

    private var statusColor: Color {
        if chat.status.lowercased().hasPrefix("error") { return .red }
        if chat.isStreaming { return AppTheme.accent }
        return .white.opacity(0.62)
    }

    var body: some View {
        VStack(spacing: 6) {
            paneBar
            // Split transcript: conversation/tool notices (amber) on the left,
            // thinking and full tool output (green) on the right. Both panels
            // scroll independently; the divider resizes them.
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PaneBanner(title: statusTitle, detail: statusDetail,
                               active: chat.isStreaming, color: statusColor,
                               identifier: "banner.conversation",
                               onLatest: latestAction,
                               trailing: EmptyView())
                    MetalView(transcript: chat.transcript,
                              isStreaming: chat.isStreaming,
                              scrollFraction: chat.scrollFraction,
                              followsOutput: chat.followsOutput,
                              onUserScroll: { chat.noteUserScroll($0) },
                              label: "Conversation")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showActivity {
                SplitHandleView(onDrag: { dx in
                    activityWidth = min(max(240, activityWidth - dx), 900)
                }, onEnd: {}, onReset: { activityWidth = 420 })
                    .frame(width: 18)
                VStack(spacing: 0) {
                    // Upper right: dispatcher <-> model protocol trace.
                    PaneBanner(title: "Dispatcher",
                               detail: routerControl.enabled
                                   ? (chat.isStreaming ? "live" : "armed") : "off",
                               active: routerControl.enabled && chat.isStreaming,
                               color: routerControl.enabled
                                   ? AppTheme.accent : .white.opacity(0.4),
                               identifier: "banner.dispatcher",
                               onLatest: latestAction,
                               trailing: EmptyView())
                    MetalView(transcript: chat.dispatcherTranscript,
                              isStreaming: chat.isStreaming,
                              scrollFraction: chat.scrollFraction,
                              followsOutput: chat.followsOutput,
                              onUserScroll: { chat.noteUserScroll($0) },
                              label: "Dispatcher")
                        .frame(maxHeight: .infinity)
                    // One character of breathing room above and below the
                    // horizontal divider between the two right panes.
                    Rectangle()
                        .fill(AppTheme.separator)
                        .frame(height: 1)
                        .padding(.vertical, AppTheme.charWidth)
                    // Lower right: thinking + full tool output.
                    PaneBanner(title: "Thinking & tools",
                               detail: activityDetail,
                               active: chat.isStreaming,
                               color: activity.color,
                               identifier: "banner.activity",
                               onLatest: latestAction,
                               trailing: EmptyView())
                    MetalView(transcript: chat.activityTranscript,
                              isStreaming: chat.isStreaming,
                              scrollFraction: chat.scrollFraction,
                              followsOutput: chat.followsOutput,
                              onUserScroll: { chat.noteUserScroll($0) },
                              label: "Thinking & tools")
                        .frame(maxHeight: .infinity)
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
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Radius.card)
                .stroke(isFocused ? AppTheme.focus.opacity(0.65) : .clear,
                        lineWidth: 1.5)
        )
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
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isFocused)
        .onAppear { chat.setShowToolCalls(toolPrefs.showToolCalls) }
        .onChange(of: toolPrefs.showToolCalls) { _, value in
            chat.setShowToolCalls(value)
        }
        .onReceive(NotificationCenter.default.publisher(for: .fontPreferencesChanged)) { _ in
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

    /// UDL / WCAG 1.4.4: one control scales all three reading panes.
    private func bumpTextSize(_ delta: CGFloat) {
        chat.conversationTextSize = min(30, max(10, chat.conversationTextSize + delta))
        chat.dispatcherTextSize = min(30, max(10, chat.dispatcherTextSize + delta))
        chat.activityTextSize = min(30, max(10, chat.activityTextSize + delta))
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
    private var machineMenu: some View {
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
            HStack(spacing: 4) {
                Image(systemName: "desktopcomputer")
                Text(currentMachine?.name ?? chat.activeWorkspace.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(AppTheme.Text.label)
            .foregroundStyle(AppTheme.textPrimary)
        }
        .menuStyle(.borderlessButton)
        .frame(width: 130, alignment: .leading)
        .capsuleChrome()
        .help("Machine that runs this conversation's models")
        .accessibilityLabel("Machine")
        .accessibilityHint("Choose the machine, then its workspace.")
        .accessibilityIdentifier("pane.machine")
    }

    /// Next step of the path: this machine's workspaces, each opening onto its
    /// chats, plus "New chat". One machine with one workspace collapses the
    /// middle level instead of making the user click through a menu of one.
    private var sessionMenu: some View {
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
                Button("Add workspace on \(machine.name)…") { onManageWorkspaces() }
            } else {
                Text("No workspaces on this machine yet")
                Button("Add workspace…") { onManageWorkspaces() }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "bubble.left.and.bubble.right")
                Text(currentChatTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(AppTheme.Text.label)
            .foregroundStyle(AppTheme.textPrimary)
        }
        .menuStyle(.borderlessButton)
        .frame(width: 170, alignment: .leading)
        .capsuleChrome()
        .help("Chats in this workspace — open one, or start a new one")
        .accessibilityLabel("Chat")
        .accessibilityHint("Choose a chat in this workspace, or start a new chat.")
        .accessibilityIdentifier("pane.session")
    }

    @ViewBuilder
    private func chatRows(_ ws: Workspace) -> some View {
        let chats = chat.sessions(forWorkspaceID: ws.id)
        if chats.isEmpty {
            Text("No chats yet")
        }
        ForEach(chats) { session in
            Button {
                openSession(ws, sessionID: session.id)
            } label: {
                HStack(spacing: 6) {
                    Text(session.title)
                    if ws.id == chat.activeWorkspaceID,
                       session.id == chat.currentSessionId {
                        Image(systemName: "checkmark")
                    }
                }
            }
        }
        Divider()
        Button("New chat…") { openSession(ws, sessionID: nil) }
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

    private var paneBar: some View {
        let selectableModels = chat.selectableModels
        return HStack(spacing: 8) {
            // Scope flows left → right exactly as it is chosen: machine →
            // workspace → chat → model → dispatch. The machine capsule names
            // where the work runs; the session capsule, immediately to its
            // right, opens that machine's workspaces and their chats.
            machineMenu
            sessionMenu

            // The user always picks the primary interaction model; Dispatch
            // mode only changes which tools that model has (delegation).
            Menu {
                    // Sensitive mode restricts the picker to on-device models.
                    if selectableModels.isEmpty {
                        Text(routerControl.sensitiveMode
                             ? "No on-device models available"
                             : "No models available")
                    }
                    // Sections are the four classes from ModelTaxonomy — this
                    // mac, LAN, HF (aggregator), provider — so a row never
                    // mixes a vendor name with a transport name again.
                    ForEach(ModelTaxonomy.menuGroups(selectableModels), id: \.cls) { group in
                        Section {
                            if group.origins.count == 1 {
                                ForEach(group.origins[0].models) { model in
                                    Button(ModelTaxonomy.menuTitle(for: model)) {
                                        chat.selectModel(model.id)
                                    }
                                    .help(ModelTaxonomy.facts(for: model))
                                }
                            } else {
                                ForEach(group.origins, id: \.name) { origin in
                                    Menu(origin.name) {
                                        ForEach(origin.models) { model in
                                            Button(ModelTaxonomy.menuTitle(for: model)) {
                                                chat.selectModel(model.id)
                                            }
                                            .help(ModelTaxonomy.facts(for: model))
                                        }
                                    }
                                }
                            }
                        } header: {
                            // Name the machine when the class holds exactly one,
                            // so a single peer is not anonymous and no row needs
                            // a prefix to say where it lives.
                            Text(ModelTaxonomy.sectionTitle(cls: group.cls,
                                                            origins: group.origins.map(\.name)))
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                        Text(modelTitle)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textPrimary)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 200, alignment: .leading)
                .capsuleChrome()
                .help("Model that answers in this pane")
                .accessibilityLabel("Model")
                .accessibilityHint("Choose the model for this pane.")
                .accessibilityIdentifier("pane.model")

            Menu {
                Section {
            // Dispatcher control belongs on the chat page: it decides which
            // model serves the next message, so it must be visible/toggleable
            // where the model is picked. It is disabled for Gemini primaries:
            // only LM Studio models can call dispatcher tools on this path, so
            // enabling Dispatch on a Gemini model would silently send it tool
            // calls it cannot make. The model menu labels cloud choices, so the
            // grey-out plus this help text is the affordance.
            // Gemini and open-network models cannot call dispatcher tools on the
            // chat path, so Dispatch is disabled for both.
            let noToolsPrimary = chat.selectedModel.hasPrefix("open:")
                || AppModel.parse(chat.selectedModel).0 == .gemini
            // Toggles, not a Picker: any Picker style inside a menu collapses
            // to its selected row, which made Dispatch unreachable. Two radio
            // rows each carry their own explanation.
            Toggle(isOn: Binding(
                get: { !routerControl.enabled },
                set: { if $0 { routerControl.enabled = false } })) {
                Text("Single — this model does everything")
            }
            .help("The chosen model executes everything itself.")
            Toggle(isOn: Binding(
                get: { routerControl.enabled },
                set: { if $0 { routerControl.enabled = true } })) {
                Text("Dispatch — split the work through the dispatcher")
            }
            .disabled(noToolsPrimary)
            .help(noToolsPrimary
                  ? "Dispatch tools require an LM Studio model; pick one from the model menu."
                  : "The chosen model stays your conversation partner and can split the task into parallel subtasks through the dispatcher.")
            .accessibilityLabel("Dispatcher control")
            if noToolsPrimary {
                Text("Dispatch needs an LM Studio model")
            }
            if routerControl.sensitiveMode {
                Text("Sensitive mode: dispatcher is on-device only")
            }
                } header: {
                    Text("EXECUTION — who runs the work")
                }

                Divider()

                Section {
                    ForEach(CatGlyph.Effort.allCases) { level in
                        Toggle(isOn: Binding(
                            get: { chat.reasoning == level.rawValue },
                            set: { if $0 { chat.reasoning = level.rawValue } })) {
                            Text(level.menuTitle)
                        }
                    }
                } header: {
                    Text("THINKING EFFORT — how long the model reasons")
                }
            } label: {
                Label {
                    Text("Thinking: \(effort.shortLabel)")
                } icon: {
                    Image(nsImage: CatGlyph.menuImage(effort: effort, size: 15))
                }
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 160, alignment: .leading)
            .capsuleChrome()
            .help("Thinking effort: how long the model reasons before it answers")
            .accessibilityLabel("Thinking effort")
            .accessibilityHint("Choose how much reasoning the model spends before answering.")
            .accessibilityIdentifier("pane.reasoning")

            // Per-pane text sizes live in Settings > Appearance: they are a
            // once-in-a-while adjustment and were crowding the working bar.
            toolModeMenu

            // Activity is shown by the banner above the conversation while a
            // reply streams; the badge covers the other states only.
            if !chat.isStreaming {
                statusBadge
            }
            Menu {
                Button("New chat") { chat.newSession() }
                    .keyboardShortcut("n", modifiers: .command)
                if chat.sessions.contains(where: { $0.id == chat.currentSessionId }) {
                    Button("Delete this chat…", role: .destructive) {
                        sessionPendingDelete = chat.sessions.first {
                            $0.id == chat.currentSessionId
                        }
                    }
                }
                Divider()
                Menu("Text size") {
                    Button("Larger") { bumpTextSize(2) }
                    Button("Smaller") { bumpTextSize(-2) }
                }
                Button(panes.isSplit ? "Unsplit pane" : "Split pane") {
                    panes.toggleSplit()
                }
                .keyboardShortcut("\\", modifiers: .command)
                Button(showActivity ? "Hide activity" : "Show activity") {
                    showActivity.toggle()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .frame(width: AppTheme.hitTarget, height: AppTheme.hitTarget)
            .help("More actions")
            .accessibilityLabel("More actions")
            .accessibilityHint("New or delete a chat, change text size, split the pane, or show activity.")
            .accessibilityIdentifier("pane.more")
            .confirmationDialog(
                "Delete \u{201C}\(sessionPendingDelete?.title ?? "session")\u{201D}?",
                isPresented: Binding(
                    get: { sessionPendingDelete != nil },
                    set: { if !$0 { sessionPendingDelete = nil } })) {
                Button("Delete", role: .destructive) {
                    if let session = sessionPendingDelete {
                        chat.deleteSession(session.id)
                    }
                    sessionPendingDelete = nil
                }
                Button("Cancel", role: .cancel) { sessionPendingDelete = nil }
            } message: {
                Text("This permanently removes the conversation from disk.")
            }
            Spacer(minLength: 4)
            // Same icon-button affordance (and 28 pt hit target) as the app bar:
            // these two used to be bare glyphs a few pixels wide.
            if chat.isStreaming {
                AppBarAction(icon: "stop.fill", help: "Stop response",
                             identifier: "pane.stop") { chat.stop() }
            } else {
                AppBarAction(icon: "arrow.counterclockwise", help: "Regenerate response",
                             identifier: "pane.regenerate") { chat.regenerate() }
            }
        }
        .padding(8)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(AppTheme.separator, lineWidth: 1))
    }

    private var toolModeMenu: some View {
        Menu {
            Section("Automatic tool running") {
                ForEach(ToolExecutionPolicy.allCases) { policy in
                    Button {
                        toolPrefs.executionPolicy = policy
                    } label: {
                        HStack(spacing: 6) {
                            // Selection marker: an icon at the micro size, not
                            // a text character (0.38 theme rule).
                            Image(systemName: toolPrefs.executionPolicy == policy
                                  ? "checkmark.circle.fill" : "circle")
                                .font(AppTheme.Text.micro)
                                .frame(width: AppTheme.hitTarget / 2)
                            Label(policy.label, systemImage: policy.icon)
                        }
                    }
                }
            }
            Text(toolPrefs.executionPolicy.detail)
            if toolPrefs.executionPolicy == .automatic {
                Text("Warning: write and shell tools run without confirmation.")
            }
            if !chat.toolsEnabled {
                Text("Tools are unavailable in HTTP-only workspaces.")
            }
            Divider()
            Toggle(isOn: $toolPrefs.showToolCalls) {
                Label("Show tool calls", systemImage: "eye")
            }
        } label: {
            Image(systemName: toolPrefs.executionPolicy.icon)
                .foregroundStyle(toolPrefs.executionPolicy == .automatic ? .orange : .cyan)
        }
        .menuStyle(.borderlessButton)
        .frame(width: AppTheme.hitTarget, height: AppTheme.hitTarget)
        .help("Tool execution: \(toolPrefs.executionPolicy.label)")
        .accessibilityLabel("Tool execution settings")
        .accessibilityHint("Choose whether tools run automatically or ask first.")
        .accessibilityIdentifier("pane.tools")
    }

    private var statusBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: activity.icon)
            Text(activity.label)
                .fontWeight(.semibold)
        }
        .font(AppTheme.Text.micro)
        .foregroundStyle(activity.color)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(activity.color.opacity(0.10), in: Capsule())
        .overlay(Capsule().stroke(activity.color.opacity(0.35), lineWidth: 1))
        .help(chat.status)
        .accessibilityLabel(activity.label)
    }


    private func approvalCard(_ pending: ChatModel.PendingApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "lock.shield")
                Text("Approval required - \(pending.call.name)")
                    .font(AppTheme.Text.heading)
            }
            if let reason = pending.reviewReason {
                Text(reason)
                    .font(AppTheme.Text.body)
                    .foregroundStyle(.yellow.opacity(0.9))
            }
            ScrollView {
                Text(pending.call.arguments)
                    .font(AppTheme.Text.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 110)
            HStack {
                Spacer()
                // Deny is the escape hatch (Esc). Approve deliberately has NO
                // keyboard shortcut: a stray Return while typing in the message
                // field must never approve a tool call (QA-8 default-deny).
                Button("Deny") { chat.deny() }
                    .keyboardShortcut(.cancelAction)
                Button("Always allow \(pending.call.name)") { chat.approveAlways() }
                    .help("Approve now and never ask again for this tool")
                Button("Approve") { chat.approve() }
            }
        }
        .padding(12)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(Color.yellow.opacity(0.85), lineWidth: 1))
        .frame(maxWidth: 560)
    }

    /// Own view so typing invalidates just this row (SwiftUI re-renders any
    /// view observing the object whose @Published value changed).
    private struct ComposerField: View {
        @ObservedObject var composer: ChatModel.Composer
        let onSubmit: () -> Void

        var body: some View {
            TextField("Message…", text: $composer.text)
                .textFieldStyle(.plain)
                .font(AppTheme.Text.bodyLarge)
                .accessibilityIdentifier("composer")
                .onSubmit(onSubmit)
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            ComposerField(composer: chat.composer, onSubmit: { chat.send() })
            // Context usage lives in the bottom bar as one meter; repeating a
            // second, differently formatted count here only added clutter.
            Button("Send") { chat.send() }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(chat.isStreaming || chat.input.isEmpty)
                .accessibilityIdentifier("send")
        }
        .padding(10)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(dropActive ? AppTheme.focus.opacity(0.8) : AppTheme.separator,
                    lineWidth: dropActive ? 2 : 1))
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
    case skills
    case shortcuts
    case remoteFiles
}

private struct SettingsView: View {
    @State private var apiKeyField = ""
    @State private var keyStatus: APIKeyStore.Status?
    @State private var canImportKey = false
    @ObservedObject private var toolPrefs = ToolPreferences.shared
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @ObservedObject private var fontPrefs = FontPreferences.shared
    @ObservedObject var panes: PaneStore
    @ObservedObject var discovery: DiscoveryStore
    let openTool: (SettingsTool) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft = SettingsDraft()

    private var chat: ChatModel { panes.primary }

    private var keyStored: Bool { keyStatus?.configured ?? false }

    private var keyStatusText: String {
        guard let status = keyStatus else {
            return "Cloud provider: dispatcher unavailable"
        }
        if status.envOverride { return "Cloud provider: key from GEMINI_API_KEY" }
        return status.configured
            ? "Cloud provider: key stored for the dispatcher"
            : "Cloud provider: no key stored - add one above"
    }

    private func refreshKeyState() {
        keyStatus = APIKeyStore.status()
        canImportKey = !(keyStatus?.configured ?? false)
            && APIKeyStore.legacyItemExists()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetTitle(systemImage: "gearshape", title: "Settings")
                .padding(.bottom, 12)
            // Settings outgrew a laptop screen; the sections scroll so the
            // footer (Cancel / Save & Reconnect) is always reachable.
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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
                        SettingsNote("Sessions and the agent sandbox live in this folder.")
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
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Conversation pane") {
                            sizePicker(Binding(get: { chat.conversationTextSize },
                                               set: { chat.conversationTextSize = $0 }),
                                       identifier: "settings.size.conversation")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Dispatcher pane") {
                            sizePicker(Binding(get: { chat.dispatcherTextSize },
                                               set: { chat.dispatcherTextSize = $0 }),
                                       identifier: "settings.size.dispatcher")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Thinking & tools") {
                            sizePicker(Binding(get: { chat.activityTextSize },
                                               set: { chat.activityTextSize = $0 }),
                                       identifier: "settings.size.activity")
                            Spacer(minLength: 0)
                        }
                        SettingsNote("Sizes apply immediately. Each pane also has a size "
                                     + "menu in its header for quick changes.")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Model server")
                        SettingsRow(label: "Base URL") {
                            TextField("http://127.0.0.1:1234/v1", text: $draft.url)
                                .textFieldStyle(.roundedBorder)
                                .font(AppTheme.Text.label)
                                .frame(width: 400)
                            Spacer(minLength: 0)
                        }
                        SettingsNote("Any OpenAI-compatible server: LM Studio on this Mac, "
                                     + "a LAN host, or an https endpoint.")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Cloud provider")
                        HStack(spacing: 8) {
                            SecureField("paste key", text: $apiKeyField)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 300)
                            Button("Save") {
                                let trimmed = apiKeyField
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { APIKeyStore.store(trimmed) }
                                apiKeyField = ""
                                refreshKeyState()
                            }
                            Button("Clear") {
                                APIKeyStore.clear()
                                apiKeyField = ""
                                refreshKeyState()
                            }
                            if canImportKey {
                                Button("Import from Keychain") {
                                    APIKeyStore.importLegacyKey()
                                    refreshKeyState()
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
                        SettingsNote("The key is stored in a 0600 file owned by the "
                                     + "dispatcher, outside the app bundle.")
                    }
                    .onAppear { refreshKeyState() }
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Dispatcher behaviour")
                        Toggle("Wake local models before dispatch",
                               isOn: $routerControl.wakeLocalModels)
                            .toggleStyle(.switch)
                        SettingsNote("Starts the model server when the dispatcher needs "
                                     + "local or LM Link models; they load just in time "
                                     + "on first use.")
                        Toggle("Treat dispatcher calls as mobile",
                               isOn: $routerControl.mobileDispatcher)
                            .toggleStyle(.switch)
                            .padding(.top, 4)
                        SettingsNote("Routes for speed and caps output at 700 tokens with "
                                     + "terse replies. The mobile chat sets this for "
                                     + "itself; this switch does it for every dispatcher "
                                     + "call from this Mac.")
                        Toggle("Open-network models",
                               isOn: $routerControl.openNetModelsEnabled)
                            .toggleStyle(.switch)
                            .disabled(routerControl.sensitiveMode)
                            .padding(.top, 4)
                        SettingsNote("Show HuggingFace, OpenRouter, NVIDIA, Groq and other "
                                     + "open providers. Off by default — they stay hidden "
                                     + "even when no API key is required until you explicitly "
                                     + "enable them here.")
                        Toggle("Sensitive mode — on-device only",
                               isOn: $routerControl.sensitiveMode)
                            .toggleStyle(.switch)
                            .padding(.top, 4)
                        SettingsNote("Forces the dispatcher and the primary agent to use "
                                     + "LM Studio models on This Mac only. Cloud, "
                                     + "open-network, LM Studio Cloud, LM Link and remote "
                                     + "endpoints are blocked while this is on.")
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(
                            title: "Always-allowed tools ("
                                + TechnicalFormat.count(toolPrefs.alwaysAllowed.count) + ")")
                        if toolPrefs.alwaysAllowed.isEmpty {
                            SettingsNote("None - every tool asks first.")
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
                    Divider()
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
                                        .foregroundStyle(.secondary)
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
                                    Task {
                                        await panes.refreshAll()
                                        panes.switchWorkspace(id)
                                    }
                                }
                                draft.wsName = ""
                                draft.wsURL = ""
                            }
                        }
                        if let preview = EndpointInput.normalizedBase(draft.wsURL),
                           preview != draft.wsURL.trimmingCharacters(in: .whitespaces) {
                            Text("saves as \(preview)")
                                .font(AppTheme.Text.label)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 6) {
                            TextField("Name", text: $draft.sshName).frame(width: 90)
                            TextField("user", text: $draft.sshUser).frame(width: 80)
                            TextField("host", text: $draft.sshHost).frame(width: 130)
                            TextField("22", text: $draft.sshPort).frame(width: 42)
                            TextField("~/path", text: $draft.sshRoot).frame(width: 110)
                            Button("Add SSH") {
                                if let id = chat.addSSHWorkspace(
                                    name: draft.sshName,
                                    user: draft.sshUser,
                                    host: draft.sshHost,
                                    port: Int(draft.sshPort) ?? 22,
                                    root: draft.sshRoot) {
                                    Task {
                                        await panes.refreshAll()
                                        panes.switchWorkspace(id)
                                    }
                                }
                                draft.sshName = ""
                                draft.sshUser = ""
                                draft.sshHost = ""
                                draft.sshRoot = "~"
                            }
                        }
                        SettingsNote("SSH: enable Remote Login on the other Mac, then "
                                     + "user@host. Agent tools run remotely inside that "
                                     + "path.")
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Tools")
                        HStack(spacing: 8) {
                            Button("Markdown Viewer…") { openTool(.markdown) }
                            Button("Skills…") { openTool(.skills) }
                            Button("Keyboard Shortcuts…") { openTool(.shortcuts) }
                            Button("Remote Workspace Files…") { openTool(.remoteFiles) }
                                .disabled(chat.activeWorkspace.sshConfig == nil)
                        }
                        SettingsNote("Remote files are available in SSH workspaces.")
                    }
                    Divider()
                    DiscoverySection(panes: panes, discovery: discovery)
                }
                .padding(.trailing, 2)
            }
            .frame(maxHeight: 540)
            Divider()
                .padding(.top, 8)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save & Reconnect") {
                    chat.saveServerURL(draft.url)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 10)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .background(AppTheme.surface)
        .onAppear { draft.url = chat.serverURLString }
    }

    /// One size picker for every pane, so the three lists cannot drift apart.
    private func sizePicker(_ value: Binding<CGFloat>, identifier: String) -> some View {
        Picker("", selection: Binding(
            get: { Int(value.wrappedValue) },
            set: { value.wrappedValue = CGFloat($0) })) {
            ForEach(ChatModel.textSizes, id: \.self) { size in
                Text(verbatim: "\(size) pt").tag(size)
            }
        }
        .labelsHidden()
        .frame(width: 90)
        .accessibilityIdentifier(identifier)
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

// MARK: - Window tabbing / indicators

/// Configures the hosting window for native macOS window tabbing.
private struct WindowTabbingAccessor: NSViewRepresentable {
    static let minimumSize = NSSize(width: 980, height: 640)
    static let preferredSize = NSSize(width: 1220, height: 810)

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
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

    func updateNSView(_ nsView: NSView, context: Context) {}
}

