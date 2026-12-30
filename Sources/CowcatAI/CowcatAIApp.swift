import SwiftUI
import AppKit

extension Notification.Name {
    /// Starts a new chat in the window it names (`object` is that NSWindow).
    /// Posted by the File > New Chat command (⌘N); with several windows open
    /// only the one the command came from reacts.
    static let newChat = Notification.Name("cowcat.ai.NewChat")
}

@main
struct CowcatAIApp: App {
    /// Identifies the main window group so Shift+Cmd+N can ask SwiftUI to
    /// open another window (the default File > New Window loses its slot to
    /// New Chat, which is the action a chat app's Cmd+N should perform).
    static let mainWindowID = "cowcat.main"

    /// U1 Task 3c: shell state (sidebar selection and column visibility)
    /// owned by the app and injected into every window.
    @StateObject private var shellState = ShellState()

    init() {
        DefaultsMigration.run()
        DefaultsMigration.migrateSkillsOnce()
        MemoryAccess.migrateLegacyKeysIfNeeded()
        MemoryAccess.migrateLegacyLayoutIfNeeded()
        CrashLogger.install()
        NSWindow.allowsAutomaticWindowTabbing = true
        Task.detached(priority: .utility) { TokenEstimator.prewarm() }
        // Seed Settings → Connectors state (client config + the non-secret
        // connected flag) so the Drive tool schemas are offered on the first
        // chat turn after a restart. refresh() never touches the Keychain
        // until an OAuth client has been configured.
        Task { @MainActor in await GoogleDriveConnectionModel.shared.refresh() }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--export-icon"), i + 1 < args.count {
            let path = args[i + 1]
            exit(IconExport.export(to: path) ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--render-ui"), i + 1 < args.count {
            SelfTest.renderUI(to: args[i + 1])
        }
        if args.contains("--skills") {
            SelfTest.skillsReport()
        }
        if args.contains("--skills-test") {
            SelfTest.skillsTest()
        }
        if let i = args.firstIndex(of: "--skills-search"), i + 1 < args.count {
            SelfTest.skillsSearch(query: args[i + 1])
        }
        if args.contains("--discovery-test") {
            SelfTest.discoveryTest()
        }
        if args.contains("--stream-tail-test") {
            SelfTest.streamTailTest()
        }
        if args.contains("--cancel-test") {
            SelfTest.cancelTest()
        }
        if args.contains("--model-server-test") {
            SelfTest.modelServerTest()
        }
        if args.contains("--lmstudio-import-test") {
            LMStudioImportSelfTest.run()
        }
        if args.contains("--ui-test") {
            SelfTest.uiTest()
        }
        if args.contains("--research-test") {
            SelfTest.researchTest()
        }
        if args.contains("--research-smoke") {
            SelfTest.researchSmoke()
        }
        if args.contains("--web-search-test") {
            SelfTest.webSearchToolTest()
        }
        if args.contains("--research-web-test") {
            SelfTest.researchWebTest()
        }
        if args.contains("--research-models") {
            SelfTest.researchModelsTest()
        }
        if args.contains("--lmstudio-projects") {
            SelfTest.lmstudioProjectsReport()
        }
        if args.contains("--import-lmstudio-test") {
            SelfTest.lmstudioImportTest()
        }
        if args.contains("--import-skills-test") {
            SelfTest.skillImportTest()
        }
        if args.contains("--skills-storage-test") {
            SelfTest.skillsStorageTest()
        }
        if args.contains("--memory-tool-test") {
            SelfTest.memoryToolTest()
        }
        if args.contains("--memory-approval-test") {
            SelfTest.memoryApprovalTest()
        }
        if args.contains("--defaults-migration-test") {
            SelfTest.defaultsMigrationTest()
        }
        if args.contains("--session-delete-test") {
            SelfTest.sessionDeleteTest()
        }
        if args.contains("--session-draft-test") {
            SelfTest.sessionDraftTest()
        }
        if args.contains("--memory-report") {
            SelfTest.memoryReport()
        }
        if args.contains("--ui-compliance-test") {
            exit(UIComplianceSelfTest.run(
                repoRoot: FileManager.default.currentDirectoryPath))
        }
        if args.contains("--transcript-test") {
            let ok = MainActor.assumeIsolated { SelfTest.transcriptTest() }
            exit(ok ? 0 : 1)
        }
        if args.contains("--modal-test") {
            let ok = MainActor.assumeIsolated { SelfTest.modalTest() }
            exit(ok ? 0 : 1)
        }
        if args.contains("--menu-test") {
            // NSApplication.shared must exist before mainMenu is populated;
            // build a bare app instance so the menu walk has something to
            // inspect even though no window is shown.
            _ = NSApplication.shared
            let ok = MainActor.assumeIsolated { MenuCommandCatalog.run() }
            exit(ok ? 0 : 1)
        }
        if args.contains("--shell-state-test") {
            let ok = MainActor.assumeIsolated { SelfTest.shellStateTest() }
            exit(ok ? 0 : 1)
        }
        if args.contains("--transcript-bench") {
            exit(TranscriptBench.run())
        }
        if let renderIndex = args.firstIndex(of: "--memory-settings-render") {
            MainActor.assumeIsolated {
                let path = renderIndex + 1 < args.count ? args[renderIndex + 1] : "/tmp/memory-settings.png"
                let ok = MemorySettingsView.renderPNG(to: path)
                print("{\"status\": \"\(ok ? "ok" : "error")\", \"path\": \"\(path)\"}")
                exit(ok ? 0 : 1)
            }
        }
        if args.contains("--import-skills") {
            SelfTest.skillImportRun(args: args)
        }
        if args.contains("--import-skills-cli-test") {
            SelfTest.skillImportCliTest()
        }
        if args.contains("--import-lmstudio") {
            let project: String? = {
                if let i = args.firstIndex(of: "--project"), i + 1 < args.count {
                    return args[i + 1]
                }
                return nil
            }()
            SelfTest.lmstudioImportRun(dryRun: args.contains("--dry-run"),
                                     project: project)
        }
        if args.contains("--ssh-test") {
            SelfTest.sshTest()
        }
        if args.contains("--remote-browser-test") {
            SelfTest.remoteBrowserTest()
        }
        if args.contains("--shelltimeout") {
            SelfTest.shellTimeout()
        }
        if args.contains("--agent-context-test") {
            SelfTest.agentContextTest()
        }
        if args.contains("--workspaces") {
            SelfTest.listWorkspaces()
        }
        if args.contains("--ws-switch-test") {
            SelfTest.workspaceSwitchTest()
        }
        if args.contains("--ws-state") {
            SelfTest.workspaceState()
        }
        if args.contains("--dispatch-catalog-test") {
            SelfTest.dispatchCatalogTest()
        }
        if args.contains("--server-launcher-test") {
            SelfTest.serverLauncherTest()
        }
        if args.contains("--always-allow-test") {
            SelfTest.alwaysAllowTest()
        }
        if args.contains("--dispatcher-log-test") {
            SelfTest.dispatcherLogTest()
        }
        if args.contains("--model-selection-test") {
            SelfTest.modelSelectionTest()
        }
        if args.contains("--ui-ux-test") {
            SelfTest.uiUXTest()
        }
        if args.contains("--data-mining-test") {
            SelfTest.dataMiningTest()
        }
        if args.contains("--api-tool-test") {
            SelfTest.apiToolTest()
        }
        if args.contains("--device-policy-test") {
            SelfTest.devicePolicyTest()
        }
        if args.contains("--agent-ping") {
            SelfTest.agentPing()
        }
        if args.contains("--chat-ping") {
            SelfTest.chatPing()
        }
        if args.contains("--router-models") {
            SelfTest.routerModels()
        }
        if args.contains("--router-call") {
            SelfTest.routerCall()
        }
        if args.contains("--router-http") {
            SelfTest.routerHTTP()
        }
        if args.contains("--router-capabilities") {
            SelfTest.routerCapabilities()
        }
        if args.contains("--dispatcher-ping") {
            SelfTest.dispatcherPing()
        }
        if args.contains("--perf") {
            SelfTest.perf()
        }
        if args.contains("--mobile-test") {
            SelfTest.mobileTest()
        }
        if args.contains("--google-drive-test") {
            GoogleDriveSelfTest.run()
        }
        if args.contains("--selftest") {
            SelfTest.run()  // prints JSON report and exits
        }
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("cowcat.ai", id: CowcatAIApp.mainWindowID) {
            // U1 Task 3b (R7.1): shell chrome follows the system appearance.
            // The transcript keeps its own theme inside its allowlisted
            // subtree; views that still need forced dark (tool windows until
            // U3/U4) carry it locally.
            ContentView()
                .environmentObject(shellState)
                .frame(minWidth: 980, minHeight: 640)
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CowcatCommands(shellState: shellState)
        }

        // U2 Task 4a (R5.1): real Settings scene; the standard App-menu
        // Settings… item at ⌘, is the single entry point (R4.3).
        Settings {
            SettingsRootView()
                .environmentObject(shellState)
        }

        // MARK: U3 Task 5a — tool windows (R1.1/R1.2/R1.3).
        // macOS 14 `Window(_:id:)` gives native single-instance semantics.
        // Only tool approval (RouterApprovalSheet) and the LM Studio import
        // remain sheets (R1.4 allowlist).
        ToolWindows()
    }
}

/// The eight long-lived tool windows. Each declares its own minimum content
/// size (R1.2) and is raised to the front when opened (R1.3 single instance).
struct ToolWindows: Scene {
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Model Server — cowcat.ai", id: ToolWindowID.modelServer) {
            ModelServerHostView()
        }
        .defaultSize(width: 760, height: 680)

        Window("Data Mining — cowcat.ai", id: ToolWindowID.research) {
            ResearchHostView()
        }
        .defaultSize(width: 900, height: 620)

        Window("Dispatcher — cowcat.ai", id: ToolWindowID.router) {
            RouterHostView()
        }
        .defaultSize(width: 820, height: 620)

        Window("Keyboard Shortcuts — cowcat.ai", id: ToolWindowID.shortcuts) {
            ShortcutsHostView()
        }
        .defaultSize(width: 560, height: 500)

        Window("Skills — cowcat.ai", id: ToolWindowID.skills) {
            SkillsHostView()
        }
        .defaultSize(width: 980, height: 640)

        Window("Markdown Viewer — cowcat.ai", id: ToolWindowID.markdown) {
            MarkdownHostView()
        }
        .defaultSize(width: 820, height: 560)

        Window("Mobile Chat — cowcat.ai", id: ToolWindowID.mobile) {
            MobileHostView()
        }
        .defaultSize(width: 560, height: 620)

        Window("Remote Files — cowcat.ai", id: ToolWindowID.remoteFiles) {
            RemoteFilesHostView()
        }
        .defaultSize(width: 960, height: 620)
    }
}

/// Stable ids for the tool windows (R1.3: single instance per tool).
enum ToolWindowID {
    static let modelServer = "tool.modelServer"
    static let research = "tool.research"
    static let router = "tool.router"
    static let shortcuts = "tool.shortcuts"
    static let skills = "tool.skills"
    static let markdown = "tool.markdown"
    static let mobile = "tool.mobile"
    static let remoteFiles = "tool.remoteFiles"

    static let all: [String] = [
        modelServer, research, router, shortcuts, skills, markdown,
        mobile, remoteFiles,
    ]
}

// MARK: - U3 host views
// Each host owns the stores its tool needs (a Window scene has no ContentView
// to borrow from) and raises itself to the front when opened.

struct ModelServerHostView: View {
    @StateObject private var chat = ChatModel()
    @StateObject private var store = LMSServerStore()
    @StateObject private var panes = PaneStore()
    var body: some View {
        ModelServerView(chat: chat, store: store, panes: panes)
            .frame(minWidth: 680, minHeight: 620)
            .accessibilityIdentifier("tool.modelServer")
    }
}

struct ResearchHostView: View {
    @StateObject private var chat = ChatModel()
    var body: some View {
        ResearchView(chat: chat)
            .frame(minWidth: 850, minHeight: 580)
            .accessibilityIdentifier("tool.research")
    }
}

struct RouterHostView: View {
    var body: some View {
        RouterDashboardView()
            .frame(minWidth: 760, minHeight: 580)
            .accessibilityIdentifier("tool.router")
    }
}

struct ShortcutsHostView: View {
    var body: some View {
        ShortcutsView()
            .frame(minWidth: 520, minHeight: 460)
            .accessibilityIdentifier("tool.shortcuts")
    }
}

struct SkillsHostView: View {
    @StateObject private var chat = ChatModel()
    var body: some View {
        SkillsView(workspaceURL: chat.workspaceURL, embedded: false)
            .frame(minWidth: 940, minHeight: 600)
            .accessibilityIdentifier("tool.skills")
    }
}

struct MarkdownHostView: View {
    @StateObject private var chat = ChatModel()
    var body: some View {
        VStack(spacing: 0) {
            ToolWorkspaceHeader(workspaceURL: chat.workspaceURL)
            Divider()
            MarkdownViewerView(workspace: chat.workspaceURL)
        }
        .frame(minWidth: 780, minHeight: 520)
        .accessibilityIdentifier("tool.markdown")
    }
}

struct MobileHostView: View {
    @StateObject private var chat = ChatModel()
    var body: some View {
        VStack(spacing: 0) {
            ToolWorkspaceHeader(workspaceURL: chat.workspaceURL)
            Divider()
            MobileView(workspace: chat.workspaceURL,
                       workspaceIsLocal: chat.activeWorkspace.isLocal)
        }
        .frame(minWidth: 520, minHeight: 560)
        .accessibilityIdentifier("tool.mobile")
    }
}

struct RemoteFilesHostView: View {
    @StateObject private var chat = ChatModel()
    var body: some View {
        Group {
            if let config = chat.activeWorkspace.sshConfig {
                RemoteWorkspaceView(config: config)
            } else {
                Text("Select an SSH workspace first")
                    .padding(40)
            }
        }
        .frame(minWidth: 920, minHeight: 580)
        .accessibilityIdentifier("tool.remoteFiles")
    }
}

/// R1.3: a tool window names its workspace in a labeled header. Tools whose
/// views already show the workspace (Model Server, Research, Remote Files)
/// skip it and rely on the window title.
struct ToolWorkspaceHeader: View {
    let workspaceURL: URL

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text(workspaceURL.lastPathComponent)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// Menu-bar commands. File's new-item group is replaced so ⌘N starts a new
/// chat (the standard chat-app meaning) and ⇧⌘N opens a new window. Before
/// this, SwiftUI's default New Window owned ⌘N and the New chat item hidden
/// inside the session dropdown had no effect.
struct CowcatCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let shellState: ShellState

    var body: some Commands {
        // R4.2: View-menu sidebar toggle; mirrors the navigation split view
        // binding so the shortcut and the toolbar button stay in sync.
        CommandGroup(after: .sidebar) {
            Button("Toggle Sidebar") { shellState.toggleSidebarColumn() }
                .keyboardShortcut("s", modifiers: [.control, .command])
        }
        CommandGroup(replacing: .newItem) {
            Button("New Chat") {
                // Name the window the command came from; a sheet (Settings,
                // etc.) is its own NSWindow, so climb to the parent window.
                let target = NSApp.keyWindow?.sheetParent
                    ?? NSApp.keyWindow ?? NSApp.mainWindow
                NotificationCenter.default.post(name: .newChat, object: target)
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("New Window") {
                openWindow(id: CowcatAIApp.mainWindowID)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("New Tab") {
                NSApp.newWindowForTab(nil)
            }
            .keyboardShortcut("t", modifiers: .command)
        }
        // U5 Task 7a (R12.2): the About panel shows name, version, copyright,
        // and links; the Help menu item opens the documentation.
        CommandGroup(replacing: .appInfo) {
            Button("About cowcat.ai") {
                NSApp.orderFrontStandardAboutPanel(options: [
                    .applicationName: "cowcat.ai",
                    .applicationVersion: Bundle.main.shortVersionString,
                    .version: Bundle.main.fullVersionString,
                    .credits: NSAttributedString(
                        string: "Local-first AI chat with a free-model-first dispatcher.\n"
                            + "Source: https://github.com/thebigbigbuzz/cowcat.ai\n"
                            + "Docs: GUIDE.md (Help menu)",
                        attributes: [.font: NSFont.systemFont(ofSize: 11)]),
                ])
            }
        }
        CommandGroup(replacing: .help) {
            Button("cowcat.ai Help") {
                if let url = Bundle.main.url(forResource: "GUIDE", withExtension: "md")
                    ?? NSWorkspace.shared.urlForApplication(toOpen: URL(fileURLWithPath: "GUIDE.md")) {
                    NSWorkspace.shared.open(url)
                } else {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "GUIDE.md"))
                }
            }
            .keyboardShortcut("?", modifiers: [.command, .option])
        }

        CommandGroup(after: .newItem) {
            // U2: the custom Settings... button is gone; the Settings scene
            // provides the standard App-menu item at ⌘, (R4.3).
            Button("Markdown Viewer...") {
                NotificationCenter.default.post(name: .showMarkdownViewer, object: nil)
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Skills...") {
                NotificationCenter.default.post(name: .showSkillsViewer, object: nil)
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Models: This Mac & LM Link...") {
                NotificationCenter.default.post(name: .showModelServer, object: nil)
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            Button("Mobile Chat...") {
                NotificationCenter.default.post(name: .showMobile, object: nil)
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            Button("Data Mining...") {
                NotificationCenter.default.post(name: .showResearch, object: nil)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Dispatcher Dashboard...") {
                NotificationCenter.default.post(name: .showRouter, object: nil)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Keyboard Shortcuts...") {
                NotificationCenter.default.post(name: .showShortcuts, object: nil)
            }
            // Cmd+? is owned by macOS Help search (_SC_SEARCH_FIELD), so
            // the menu never sees it. Option+Cmd+/ is unclaimed and opens
            // the shortcuts sheet reliably.
            .keyboardShortcut("/", modifiers: [.command, .option])
        }
    }
}

extension Bundle {
    var shortVersionString: String {
        infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
    var fullVersionString: String {
        let short = shortVersionString
        let build = infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }
}
