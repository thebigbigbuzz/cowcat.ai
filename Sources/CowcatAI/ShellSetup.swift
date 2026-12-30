import SwiftUI
import AppKit

final class UIState: ObservableObject {
    /// Trigger flag only; the sheet-stack authority is AppStores.sheet.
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
struct PaneBanner<Trailing: View>: View {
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

struct ResearchActivityIndicator: View {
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

struct WindowTabbingAccessor: NSViewRepresentable {
    static let minimumSize = NSSize(width: 980, height: 640)
    static let preferredSize = NSSize(width: 1220, height: 810)
    var onWindow: ((NSWindow) -> Void)? = nil

    /// Reports the host window when AppKit actually attaches the view.
    /// A one-shot async block in makeNSView could run before the view had a
    /// window and leave hostWindow nil, making window-targeted commands
    /// (File > New Chat) discard themselves.
    final class HostView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        weak var lastWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            if window !== lastWindow {
                lastWindow = window
                onWindow?(window)
            }
            configure(window)
        }

        private func configure(_ window: NSWindow) {
            window.tabbingMode = .preferred
            window.tabbingIdentifier = NSWindow.TabbingIdentifier("cowcat.ai")
            // Pin a usable floor; macOS tiling/state restore can otherwise
            // leave the app as a ~150 pt stamp where nothing lays out.
            window.contentMinSize = WindowTabbingAccessor.minimumSize
            repair(window)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak window] in
                guard let self, let window else { return }
                self.repair(window)
            }
        }

        private func repair(_ window: NSWindow) {
            let frame = window.frame
            let onScreen = NSScreen.screens.contains {
                $0.visibleFrame.intersects(frame)
            }
            if !onScreen
                || frame.width < WindowTabbingAccessor.minimumSize.width
                || frame.height < WindowTabbingAccessor.minimumSize.height {
                window.setContentSize(WindowTabbingAccessor.preferredSize)
                window.center()
            }
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = HostView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Moving a tab into another window reparents this view; keep the
        // window-targeted commands pointed at its current host.
        guard let view = nsView as? HostView else { return }
        view.onWindow = onWindow
        if let window = view.window, window !== view.lastWindow {
            view.lastWindow = window
            view.onWindow?(window)
        }
    }
}

