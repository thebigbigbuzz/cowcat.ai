import Foundation

/// Single authority for cowcat.ai' on-disk roots.
///
/// Split deliberately by sensitivity:
///   - `dataRoot`    (non-secure) -> `~/Documents/cowcat.ai` — default workspaces,
///     sessions, markdown memory, research, the skill import target. Everything
///     a user would expect to find in their Documents, which may be iCloud-synced.
///   - `secureRoot`  (credentials/state) -> `~/.cowcat.ai` — the dispatcher config
///     (API keys), device policy, delivery log. Never under Documents/iCloud.
///
/// The source repo has moved to `~/cowcat.ai`, so `dataRoot`
/// no longer collides with a checked-out tree.
enum CowcatAIPaths {
    static var dataRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/cowcat.ai", isDirectory: true)
    }

    static var secureRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cowcat.ai", isDirectory: true)
    }

    /// The app-owned default workspace, inside the non-secure data root.
    static var defaultWorkspaceURL: URL {
        dataRoot.appendingPathComponent("Workspace", isDirectory: true)
    }

    /// The dispatcher's canonical home: config (API keys) and state live here.
    static var dispatcherHome: URL {
        secureRoot.appendingPathComponent("dispatcher", isDirectory: true)
    }

    /// The app's own storage directory (macOS convention). Skill storage lives
    /// here and nothing outside it is read once the one-time import is done.
    static var storageRoot: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cowcat.ai", isDirectory: true)
    }

    /// The single skill library the app loads from.
    static var skillsRoot: URL {
        storageRoot.appendingPathComponent("skills", isDirectory: true)
    }

    /// Master memory: shared by every workspace on this machine. Lives inside
    /// the app home so the app and its agents can reach it directly.
    static var masterMemoryRoot: URL {
        if let override = ProcessInfo.processInfo.environment["COWCAT_AI_MEMORY_ROOT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let inAppHome = dataRoot.appendingPathComponent("Master-Memory", isDirectory: true)
        if FileManager.default.fileExists(atPath: inAppHome.appendingPathComponent("MEMORY.md").path) {
            return inAppHome
        }
        // A machine without the app home (this Mac authors the store in
        // Documents) still finds its library instead of showing "not installed".
        let inDocuments = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Master-Memory", isDirectory: true)
        if FileManager.default.fileExists(atPath: inDocuments.appendingPathComponent("MEMORY.md").path) {
            return inDocuments
        }
        return inAppHome
    }

    static var devicePolicyURL: URL {
        secureRoot.appendingPathComponent("device-policy.json")
    }

    static var deliveryLogDirectory: URL {
        secureRoot.appendingPathComponent("dispatcher-delivery", isDirectory: true)
    }
}
