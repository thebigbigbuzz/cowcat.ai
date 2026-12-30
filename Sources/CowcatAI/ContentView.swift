import SwiftUI
import AppKit

/// Principal toolbar title. Observes the pane's ChatModel directly: ContentView
/// owns the PaneStore, so a plain computed title went stale after New Chat,
/// session switches, or workspace changes until something else redrew it.
private struct ToolbarContextTitle: View {
    @ObservedObject var chat: ChatModel

    var body: some View {
        Text(title)
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityIdentifier("toolbar.context")
    }

    private var title: String {
        let workspace = chat.activeWorkspace.name
        let session = ChatTitle.short(
            chat.sessions.first { $0.id == chat.currentSessionId }?.title
                ?? "New Chat")
        return "\(workspace) \u{00B7} \(session)"
    }
}

/// Main shell: sidebar, chat pane, principal toolbar, and setup overlay.
struct ContentView: View {
    @EnvironmentObject private var shellState: ShellState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @StateObject private var panes = PaneStore()
    @StateObject private var ui = UIState()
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

    private func handleSidebarSelection(_ selection: ShellState.ShellSelection) {
        let windowID: String
        switch selection {
        case .chats:
            return
        case .modelServer:
            windowID = ToolWindowID.modelServer
        case .dataMining:
            windowID = ToolWindowID.research
        case .dispatcher:
            windowID = ToolWindowID.router
        case .skills:
            windowID = ToolWindowID.skills
        case .markdown:
            windowID = ToolWindowID.markdown
        case .mobile:
            windowID = ToolWindowID.mobile
        case .remoteFiles:
            windowID = ToolWindowID.remoteFiles
        }
        openWindow(id: windowID)
        // Sidebar tools are actions, not a selected navigation destination.
        // Clear the row so clicking it after closing its window opens it again.
        shellState.selection = nil
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            ToolbarContextTitle(chat: panes.primary)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { openWindow(id: ToolWindowID.research) } label: {
                Label("Data Mining", systemImage: "binoculars.fill")
            }
            .help("Data Mining (Shift+Cmd+R)")
            .keyboardShortcut("r", modifiers: [.shift, .command])
            .accessibilityIdentifier("toolbar.research")
            Button { openWindow(id: ToolWindowID.router) } label: {
                Label("Dispatcher", systemImage: "chart.bar.doc.horizontal")
            }
            .help("Dispatcher dashboard (Shift+Cmd+D)")
            .keyboardShortcut("d", modifiers: [.shift, .command])
            .accessibilityIdentifier("toolbar.dispatcher")
            Button { openWindow(id: ToolWindowID.modelServer) } label: {
                Label("Models", systemImage: "square.stack.3d.up")
            }
            .badge(modelServerBadgeText)
            .help("Models: This Mac & LM Link (Shift+Cmd+L)")
            .keyboardShortcut("l", modifiers: [.shift, .command])
            .accessibilityIdentifier("toolbar.models")
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: columnVisibilityBinding) {
            SidebarView(shellState: shellState, modelServer: modelServer,
                        chat: panes.primary, panes: panes,
                        onSelectTool: handleSidebarSelection)
        } detail: {
            ChatPaneView(chat: panes.primary, panes: panes,
                         onManageWorkspaces: { openSettings() })
                .toolbar { toolbarContent }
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
        .sheet(isPresented: Binding(
            get: { AppStores.shared.activeSheet == .lmStudioImport },
            set: { if !$0 { AppStores.shared.dismissSheet() } }
        )) {
            LmStudioImportView(workspaceURL: panes.primary.workspaceURL) {
                panes.primary.loadIndex()
            }
        }
        .onChange(of: ui.showLmStudioImport) { _, shown in
            if shown {
                AppStores.shared.presentSheet(.lmStudioImport)
                ui.showLmStudioImport = false
            }
        }
        .task {
            await runLaunchTasks()
        }
        .modifier(ToolWindowCommandReceiver(
            openWindow: { id in openWindow(id: id) },
            shellState: shellState,
            panes: panes,
            onSkills: { shellState.selectedSettingsTab = .skills; openSettings() },
            onNewChat: { note in
                // Only the window named by the command starts a new chat; a
                // global broadcast would reset every open window at once.
                if let target = note.object as? NSWindow, target !== hostWindow {
                    return
                }
                panes.primary.newSession()
            }))
        .onAppear {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    /// First-launch environment check. LM Studio is optional (models can come
    /// from the network); only an incomplete app bundle blocks startup.
    /// Launch refresh: workspace projects, model servers, keys, and the
    /// optional full network scan. Extracted from the body so the view's
    /// type-checker is not asked to resolve the whole task chain inline.
    private func runLaunchTasks() async {
        panes.refreshLmStudioProjects()
        let serverRefresh: Task<Void, Never> = Task { await modelServer.refreshAll() }
        await panes.refreshAll()
        await serverRefresh.value
        if RouterControlSettings.fullScanOnLaunchEnabled() {
            // Workspaces were just refreshed above; scan keys + network.
            await discovery.scan()
        }
    }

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
/// U4 bugfix: the tool-window notification receivers were nine chained
/// `.onReceive` modifiers on the root view, which pushed the SwiftUI
/// type-checker past its limit. Grouping them behind one modifier keeps the
/// body small and the receivers identical in behaviour.
private struct ToolWindowCommandReceiver: ViewModifier {
    let openWindow: (String) -> Void
    @ObservedObject var shellState: ShellState
    @ObservedObject var panes: PaneStore
    let onSkills: () -> Void
    let onNewChat: (Notification) -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .showMarkdownViewer)) { _ in
                openWindow(ToolWindowID.markdown)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showSkillsViewer)) { _ in
                onSkills()
            }
            .onReceive(NotificationCenter.default.publisher(for: .settingsOpenRemoteFiles)) { _ in
                openWindow(ToolWindowID.remoteFiles)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showModelServer)) { _ in
                openWindow(ToolWindowID.modelServer)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showMobile)) { _ in
                openWindow(ToolWindowID.mobile)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showShortcuts)) { _ in
                openWindow(ToolWindowID.shortcuts)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showResearch)) { _ in
                openWindow(ToolWindowID.research)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showRouter)) { _ in
                openWindow(ToolWindowID.router)
            }
            .onReceive(NotificationCenter.default.publisher(for: .newChat)) { note in
                onNewChat(note)
            }
    }
}
