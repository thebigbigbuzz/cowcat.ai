import Foundation
import Combine

/// Key-value storage abstraction so shell state is testable without touching
/// the real UserDefaults suite.
protocol ShellStateDefaultsStore {
    func string(forKey defaultName: String) -> String?
    func bool(forKey defaultName: String) -> Bool
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
    func removeObject(forKey defaultName: String)
}

extension UserDefaults: ShellStateDefaultsStore {}

/// In-memory defaults store for headless tests.
final class InMemoryDefaultsStore: ShellStateDefaultsStore {
    private var store: [String: Any] = [:]

    init() {}

    func string(forKey defaultName: String) -> String? {
        store[defaultName] as? String
    }

    func bool(forKey defaultName: String) -> Bool {
        (store[defaultName] as? Bool) ?? false
    }

    func object(forKey defaultName: String) -> Any? {
        store[defaultName]
    }

    func set(_ value: Any?, forKey defaultName: String) {
        store[defaultName] = value
    }

    func removeObject(forKey defaultName: String) {
        store.removeValue(forKey: defaultName)
    }
}

/// U1 Task 3a: headless shell state. Owns sidebar selection, column
/// visibility, and inspector visibility; persists through an injectable
/// defaults store. UI-free by design so --shell-state-test can verify it
/// without rendering (concurrency inventory row #1 folds the old
/// ContentView.Coordinator state in here; main-actor owned).
@MainActor
final class ShellState: ObservableObject {
    enum ShellSelection: String, Hashable, CaseIterable {
        case chats
        case modelServer
        case dataMining
        case dispatcher
        case skills
        case markdown
        case mobile
        case remoteFiles
    }

    @Published var selection: ShellSelection? {
        didSet {
            if let selection {
                defaults.set(selection.rawValue, forKey: Keys.selection)
            } else {
                defaults.removeObject(forKey: Keys.selection)
            }
        }
    }

    @Published var inspectorVisible: Bool {
        didSet { defaults.set(inspectorVisible, forKey: Keys.inspector) }
    }

    @Published var sidebarColumnVisible: Bool {
        didSet { defaults.set(sidebarColumnVisible, forKey: Keys.sidebar) }
    }

    /// U2 Task 4a (R5.3): last Settings pane, restored across launches.
    @Published var selectedSettingsTab: SettingsTab {
        didSet { defaults.set(selectedSettingsTab.rawValue, forKey: Keys.settingsTab) }
    }

    private let defaults: ShellStateDefaultsStore

    private enum Keys {
        static let selection = "shell.selection"
        static let inspector = "shell.inspector"
        static let sidebar = "shell.sidebar"
        static let settingsTab = "shell.settingsTab"
    }

    init(defaults: ShellStateDefaultsStore = UserDefaults.standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Keys.selection) {
            self.selection = ShellSelection(rawValue: raw)
        } else {
            self.selection = nil
        }
        // Presence check distinguishes "explicitly false" from "never set";
        // sidebar defaults to visible, inspector defaults to hidden.
        self.inspectorVisible =
            defaults.object(forKey: Keys.inspector) != nil
            ? defaults.bool(forKey: Keys.inspector)
            : false
        self.sidebarColumnVisible =
            defaults.object(forKey: Keys.sidebar) != nil
            ? defaults.bool(forKey: Keys.sidebar)
            : true
        if let raw = defaults.string(forKey: Keys.settingsTab),
           let tab = SettingsTab(rawValue: raw) {
            self.selectedSettingsTab = tab
        } else {
            self.selectedSettingsTab = .general
        }
    }

    func select(_ s: ShellSelection?) {
        selection = s
    }

    func toggleInspector() {
        inspectorVisible.toggle()
    }

    func toggleSidebarColumn() {
        sidebarColumnVisible.toggle()
    }

    func reset() {
        selection = nil
        inspectorVisible = false
        sidebarColumnVisible = true
        selectedSettingsTab = .general
        defaults.removeObject(forKey: Keys.settingsTab)
        defaults.removeObject(forKey: Keys.selection)
        defaults.removeObject(forKey: Keys.inspector)
        defaults.removeObject(forKey: Keys.sidebar)
    }
}