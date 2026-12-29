import SwiftUI

/// U1 Task 3c: native sidebar. Selection is shell state (persisted via
/// ShellState); tool rows raise their existing windows/sheets through the
/// UIState flags supplied by the caller.
struct SidebarView: View {
    @ObservedObject var shellState: ShellState
    @ObservedObject var modelServer: LMSServerStore
    @ObservedObject var chat: ChatModel
    @ObservedObject var panes: PaneStore
    let onSelectTool: (ShellState.ShellSelection) -> Void

    var body: some View {
        List(selection: $shellState.selection) {
            Section("Workspace") {
                Label("Chats", systemImage: "bubble.left.and.bubble.right")
                    .tag(ShellState.ShellSelection.chats)
            }

            Section("Tools") {
                toolRow(.modelServer, title: "Model Server",
                        systemImage: "square.stack.3d.up",
                        badgeColor: modelServerStatusColor)
                toolRow(.dataMining, title: "Data Mining",
                        systemImage: "binoculars.fill")
                toolRow(.dispatcher, title: "Dispatcher",
                        systemImage: "chart.bar.doc.horizontal")
                toolRow(.skills, title: "Skills",
                        systemImage: "wrench.and.screwdriver")
                toolRow(.markdown, title: "Markdown",
                        systemImage: "doc.richtext")
                toolRow(.mobile, title: "Mobile",
                        systemImage: "iphone")
                toolRow(.remoteFiles, title: "Remote Files",
                        systemImage: "folder.badge.gearshape")
            }

            // The status strip moved out of the right inspector into the
            // sidebar, under Tools: provider list, sensitive mode, and
            // telemetry in one vertical column that scrolls with the List.
            Section("Status") {
                StatusStripView(chat: chat, modelServer: modelServer, panes: panes)
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 8, trailing: 12))
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 300)
        .onChange(of: shellState.selection) { newValue in
            guard let selection = newValue else { return }
            onSelectTool(selection)
        }
    }

    private var modelServerStatusColor: Color {
        if modelServer.server == nil { return AppTheme.textTertiary }
        return modelServer.isRunning ? AppTheme.ok : AppTheme.danger
    }

    private func toolRow(_ item: ShellState.ShellSelection,
                         title: String,
                         systemImage: String,
                         badgeColor: Color? = nil) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            if let badgeColor {
                Spacer()
                Circle()
                    .fill(badgeColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .tag(item)
    }
}
