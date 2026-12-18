import SwiftUI

/// Owns the chat panes shown side by side. Each pane is an independent
/// ChatModel (its own session, model and stream), sharing one workspace.
@MainActor
final class PaneStore: ObservableObject {
    enum PaneSide: String {
        case primary
        case secondary
    }

    let primary = ChatModel()
    @Published private(set) var secondary: ChatModel?
    @Published private(set) var activePane: PaneSide = .primary
    @Published private(set) var splitFraction: Double = 0.5

    private static let splitKey = "CowcatAISplit"
    private static let legacySplitKey = "CowcatAISplit"
    private static let splitFractionKey = "CowcatAISplitFraction"
    private var splitDragStart: Double?

    @Published var lmstudioProjects: [LmStudioProject] = []

    func refreshLmStudioProjects() {
        lmstudioProjects = LmStudioProjects.discover()
    }

    init() {
        lmstudioProjects = LmStudioProjects.discover()
        if UserDefaults.standard.object(forKey: Self.splitFractionKey) != nil {
            splitFraction = SplitGeometry.clamp(
                UserDefaults.standard.double(forKey: Self.splitFractionKey))
        }
        if UserDefaults.standard.bool(forKey: Self.splitKey)
            || UserDefaults.standard.bool(forKey: Self.legacySplitKey) {
            UserDefaults.standard.set(true, forKey: Self.splitKey)
            secondary = ChatModel()
            activePane = .secondary
        }
    }

    var isSplit: Bool { secondary != nil }

    var panes: [ChatModel] {
        if let secondary { return [primary, secondary] }
        return [primary]
    }

    func toggleSplit() {
        if secondary == nil {
            let model = ChatModel()
            secondary = model
            activePane = .secondary
            Task {
                await model.refreshWorkspaces()
                await model.refreshModels()
            }
        } else {
            secondary = nil
            activePane = .primary
        }
        UserDefaults.standard.set(secondary != nil, forKey: Self.splitKey)
    }

    func activate(_ pane: PaneSide) {
        guard pane == .primary || secondary != nil else { return }
        activePane = pane
    }

    func beginSplitDrag() {
        splitDragStart = splitFraction
    }

    func updateSplitDrag(translation: CGFloat, totalWidth: CGFloat) {
        let start = splitDragStart ?? splitFraction
        splitDragStart = start
        splitFraction = SplitGeometry.fraction(
            starting: start, translation: Double(translation),
            totalWidth: Double(totalWidth))
    }

    func endSplitDrag() {
        splitDragStart = nil
        UserDefaults.standard.set(splitFraction, forKey: Self.splitFractionKey)
    }

    func resetSplit() {
        splitFraction = 0.5
        splitDragStart = nil
        UserDefaults.standard.set(splitFraction, forKey: Self.splitFractionKey)
    }

    /// Workspace switches apply to every visible pane so they stay aligned.
    func changeWorkspaceFolder(_ url: URL) {
        for pane in panes { pane.changeWorkspaceFolder(url) }
        // ContentView renders the folder chip and menu checkmarks from the
        // panes' ChatModels, which it does not observe directly; without this
        // the label keeps showing the previous folder after a switch.
        objectWillChange.send()
    }

    func switchWorkspace(_ id: String) {
        for pane in panes where pane.activeWorkspaceID != id {
            pane.switchWorkspace(id)
        }
        // ContentView observes this store, not each pane's ChatModel. Forward
        // the change so the app-bar workspace label and checkmark update.
        objectWillChange.send()
    }

    func refreshAll() async {
        for pane in panes {
            await pane.refreshWorkspaces()
            await pane.refreshModels()
        }
        // Publish newly discovered devices and refreshed active-workspace data
        // to the app shell as well as to each ChatPaneView.
        objectWillChange.send()
    }
}
