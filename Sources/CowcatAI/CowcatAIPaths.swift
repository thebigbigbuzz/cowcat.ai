import Foundation

/// Single authority for cowcat.ai' on-disk roots.
///
/// Split deliberately by sensitivity:
///   - `dataRoot`    (non-secure) -> `~/Documents/cowcat.ai` — default workspaces,
///     sessions, research, the skill import target. Everything a user would
///     expect to find in their Documents, which may be iCloud-synced.
///   - `masterMemoryRoot` -> `~/Documents/Master-Memory` — the one memory root
///     for every store: master notes at its root, per-workspace stores under
///     `workspaces/`. Not inside the app home and never inside a workspace.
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

    /// Canonical per-workspace state folder name.
    static let workspaceStateFolderName = ".cowcat.ai"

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

    /// Dispatcher mutable state (queue, evals, learned instructions).
    static var dispatcherStateRoot: URL {
        dispatcherHome.appendingPathComponent("state", isDirectory: true)
    }

    /// Learned behavior instructions maintained by the dispatcher's background
    /// interaction review and injected into every agent turn by AgentContext.
    static var learnedInstructionsURL: URL {
        dispatcherStateRoot.appendingPathComponent("learned_instructions.json")
    }

    /// The app's own storage directory (macOS convention). Skill storage lives
    /// here and nothing outside it is read once the one-time import is done.
    /// `COWCAT_AI_STORAGE_ROOT` isolates skills for UI tests and documentation
    /// captures; normal launches always use Application Support.
    static var storageRoot: URL {
        if let override = ProcessInfo.processInfo.environment["COWCAT_AI_STORAGE_ROOT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cowcat.ai", isDirectory: true)
    }

    /// The single skill library the app loads from.
    static var skillsRoot: URL {
        storageRoot.appendingPathComponent("skills", isDirectory: true)
    }

    /// The one memory root on this machine: `~/Documents/Master-Memory`.
    /// Master memory notes and `MEMORY.md` live directly here; each workspace's
    /// private store is a folder under `workspaces/`. `COWCAT_AI_MEMORY_ROOT`
    /// overrides it for tests.
    static var masterMemoryRoot: URL {
        if let override = ProcessInfo.processInfo.environment["COWCAT_AI_MEMORY_ROOT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Master-Memory", isDirectory: true)
    }

    /// Pre-mandate master store location (`~/Documents/cowcat.ai/Master-Memory`),
    /// migrated into `masterMemoryRoot` at launch.
    static var legacyMasterMemoryRoot: URL {
        dataRoot.appendingPathComponent("Master-Memory", isDirectory: true)
    }

    static var devicePolicyURL: URL {
        // Isolated UI/documentation runs may show fictional LM Link devices
        // without reading the user's hidden-device or paired-peer policy.
        if let override = ProcessInfo.processInfo.environment["COWCAT_AI_DEVICE_POLICY"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return secureRoot.appendingPathComponent("device-policy.json")
    }

    static var deliveryLogDirectory: URL {
        secureRoot.appendingPathComponent("dispatcher-delivery", isDirectory: true)
    }
}
