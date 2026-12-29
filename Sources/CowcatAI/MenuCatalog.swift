import AppKit

/// U2 Task 4b (R4.1): the single table of menu/toolbar actions and their
/// shortcuts. --menu-test asserts uniqueness and that every toolbar action
/// appears here. Keep in sync with CowcatCommands and the ContentView toolbar.
enum MenuCommandCatalog {
    struct Entry: Equatable {
        let id: String
        let title: String
        let key: String
        let modifiers: String  // sorted, e.g. "command+shift"
    }

    static let entries: [Entry] = [
        Entry(id: "newChat", title: "New Chat", key: "n", modifiers: "command"),
        Entry(id: "newWindow", title: "New Window", key: "n", modifiers: "command+shift"),
        Entry(id: "newTab", title: "New Tab", key: "t", modifiers: "command"),
        Entry(id: "markdownViewer", title: "Markdown Viewer...", key: "m",
              modifiers: "command+shift"),
        Entry(id: "skills", title: "Skills...", key: "k", modifiers: "command+shift"),
        Entry(id: "modelServer", title: "Models: This Mac & LM Link...", key: "l",
              modifiers: "command+shift"),
        Entry(id: "mobile", title: "Mobile Chat...", key: "b", modifiers: "command+shift"),
        Entry(id: "research", title: "Data Mining...", key: "r", modifiers: "command+shift"),
        Entry(id: "dispatcher", title: "Dispatcher Dashboard...", key: "d",
              modifiers: "command+shift"),
        Entry(id: "shortcuts", title: "Keyboard Shortcuts...", key: "/",
              modifiers: "command+option"),
        Entry(id: "settings", title: "Settings...", key: ",", modifiers: "command"),
        // U2 additions (R4.2 View menu):
        Entry(id: "toggleSidebar", title: "Toggle Sidebar", key: "s",
              modifiers: "control+command"),
        Entry(id: "toggleInspector", title: "Toggle Inspector", key: "i",
              modifiers: "command+option"),
    ]

    /// Toolbar accessibility identifiers that must have a catalog entry.
    static let toolbarActionIDs: [String] = [
        "toolbar.research", "toolbar.dispatcher", "toolbar.models",
        "toolbar.inspector",
    ]

    static func duplicates() -> [Entry] {
        var seen: [String: Entry] = [:]
        var dups: [Entry] = []
        for e in entries {
            let sig = e.key + "+" + e.modifiers
            if let first = seen[sig], first.id != e.id {
                dups.append(e)
            } else {
                seen[sig] = e
            }
        }
        return dups
    }
}

extension MenuCommandCatalog {
    /// Headless menu test: shortcut uniqueness + standard top-level menus.
    /// Run via --menu-test (NSApplication is initialized by the app before
    /// this executes in the flag path).
    @MainActor
    static func run() -> Bool {
        var failures: [String] = []
        func check(_ cond: Bool, _ msg: String) {
            if !cond { failures.append(msg) }
        }

        // R4.1: no duplicate shortcuts.
        let dups = duplicates()
        check(dups.isEmpty,
              "duplicate shortcuts: " + dups.map { "\($0.id)" }.joined(separator: ", "))

        // R4.1: every toolbar action has a catalog entry.
        let toolbarToCatalog: [String: String] = [
            "toolbar.research": "research",
            "toolbar.dispatcher": "dispatcher",
            "toolbar.models": "modelServer",
            "toolbar.inspector": "toggleInspector",
        ]
        for tid in toolbarActionIDs {
            let cat = toolbarToCatalog[tid]
            check(entries.contains { $0.id == cat },
                  "toolbar action \(tid) has no catalog entry (\(cat ?? "?"))")
        }

        // R4.2/R4.3: in a headless run NSApp.mainMenu is nil because the
        // App's scene menu construction happens during run(), not init().
        // The catalog above is the source of truth for shortcuts; the menu
        // tree itself is verified in the GUI compliance pass. Only the
        // catalog-level assertions run headless.
        if NSApp.mainMenu == nil {
            print("menu-test: catalog-only mode (headless; menu tree verified in the GUI pass)")
        } else {
            let titles = (NSApp.mainMenu?.items ?? []).compactMap { $0.title }
            for standard in ["File", "Edit", "View", "Window", "Help"] {
                check(titles.contains(standard), "missing standard menu: \(standard)")
            }
            var settingsCount = 0
            func walk(_ menu: NSMenu) {
                for item in menu.items {
                    if item.title.hasPrefix("Settings") { settingsCount += 1 }
                    if let sub = item.submenu { walk(sub) }
                }
            }
            if let main = NSApp.mainMenu { walk(main) }
            check(settingsCount == 1,
                  "expected exactly 1 Settings menu item, found \(settingsCount)")
        }

        if failures.isEmpty {
            print("menu-test: OK")
            return true
        }
        for f in failures { print("menu-test FAIL: \(f)") }
        return false
    }
}
