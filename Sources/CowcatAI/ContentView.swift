import SwiftUI
import AppKit

/// MTKView subclass that forwards scroll-wheel events to the renderer and
/// shows an overlay scrollbar on hover or while scrolling.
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