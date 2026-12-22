import SwiftUI
import AppKit

@main
struct CowcatAIApp: App {
    init() {
        DefaultsMigration.run()
        DefaultsMigration.migrateSkillsOnce()
        MemoryAccess.migrateLegacyKeysIfNeeded()
        CrashLogger.install()
        NSWindow.allowsAutomaticWindowTabbing = true
        Task.detached(priority: .utility) { TokenEstimator.prewarm() }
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
        if args.contains("--memory-report") {
            SelfTest.memoryReport()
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
        if args.contains("--selftest") {
            SelfTest.run()  // prints JSON report and exits
        }
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("cowcat.ai") {
            ContentView()
                .frame(minWidth: 760, minHeight: 520)
                // Hard-coded dark surfaces: pin the whole window to dark so
                // system controls, scroll indicators and sheets resolve dark
                // on a Mac in Light Mode.
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 960, height: 640)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Tab") {
                    NSApp.newWindowForTab(nil)
                }
                .keyboardShortcut("t", modifiers: .command)
                Button("Settings...") {
                    NotificationCenter.default.post(name: .showSettingsSheet, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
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
}
