import SwiftUI

/// Owns the chat pane and the shared state the app shell observes.
@MainActor
final class PaneStore: ObservableObject {
    let primary = ChatModel()

    @Published var lmstudioProjects: [LmStudioProject] = []

    func refreshLmStudioProjects() {
        lmstudioProjects = LmStudioProjects.discover()
    }

    init() {
        lmstudioProjects = LmStudioProjects.discover()
    }

    /// Folder changes apply to the pane; forward to the shell so the folder
    /// chip and menu checkmarks refresh.
    func changeWorkspaceFolder(_ url: URL) {
        primary.changeWorkspaceFolder(url)
        objectWillChange.send()
    }

    func switchWorkspace(_ id: String) {
        primary.switchWorkspace(id)
        // ContentView observes this store, not the pane's ChatModel. Forward
        // the change so the app-bar workspace label and checkmark update.
        objectWillChange.send()
    }

    func refreshAll() async {
        await primary.refreshWorkspaces()
        await primary.refreshModels()
        // Publish newly discovered devices and refreshed active-workspace data
        // to the app shell as well as to the pane.
        objectWillChange.send()
    }
}
