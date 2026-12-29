import Foundation
import Combine

/// Shared store registry backing the main window and the single-instance
/// tool windows. Window scenes are siblings of ContentView, not children,
/// so they cannot receive its @StateObjects; both sides read these
/// instances instead (one authority per piece of state).
@MainActor
final class AppStores: ObservableObject {
    static let shared = AppStores()

    let panes = PaneStore()
    let modelServer = LMSServerStore()
    let discovery = DiscoveryStore()

    /// U4 Task 6a (R6.3): the single authority for modal sheet
    /// presentation. Presenting while a sheet is active is rejected and
    /// logged; sheets never stack more than one deep.
    @Published private(set) var activeSheet: SheetKind?

    enum SheetKind: Equatable {
        case lmStudioImport
        case routerApproval
    }

    @discardableResult
    func presentSheet(_ kind: SheetKind) -> Bool {
        guard activeSheet == nil else {
            NSLog("cowcat: sheet \(kind) rejected — \(activeSheet!) already active (R6.3)")
            return false
        }
        activeSheet = kind
        return true
    }

    func dismissSheet() { activeSheet = nil }

    private init() {}
}
