import Foundation

/// Where memory lives per workspace, and the user's decision about sharing the
/// master store with each one.
///
/// Storage and access are both isolated per workspace: a workspace has its own
/// store inside its folder (`.cowcat-memory/`), and it reaches the shared master
/// store only when the user grants that specific workspace. Every agent and every
/// model the app runs - local, LAN or cloud - inherits the workspace's answer, so
/// a remote agent is not treated differently from this Mac.
///
/// Grants are recorded per workspace path in the app's own defaults domain and
/// default to off.
enum MemoryAccess {
    static let workspaceFolder = ".cowcat-memory"

    /// Granted workspace paths. An absent key means nothing is granted.
    static let grantsKey = "CowcatAIMasterMemoryWorkspaces"
    private static let migratedKey = "CowcatAIMasterMemoryGrantsMigrated"
    /// Superseded: one app-wide switch, and an earlier per-workspace key form
    /// (`CowcatAIMasterMemory.<path>`, which also leaked scratch paths).
    static let legacyGlobalKey = "CowcatAIMasterMemory"
    static let legacyScopedPrefix = "CowcatAIMasterMemory."

    /// Where the grant list is persisted. Tests swap in the in-memory store so a
    /// run never writes to the app's preferences.
    nonisolated(unsafe) static var grantStore: MemoryGrantStore = UserDefaultsGrantStore()

    /// The workspace the agent is working in, set by the chat model before a
    /// request so tools and context agree on the default scope.
    nonisolated(unsafe) static var activeWorkspaceURL: URL = CowcatAIPaths.defaultWorkspaceURL

    static var activeWorkspaceID: String { key(for: activeWorkspaceURL) }

    /// Canonical form of a workspace path, so `/a/b`, `/a/./b` and a symlinked
    /// route resolve to the same grant.
    static func key(for workspace: URL) -> String {
        workspace.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The workspace a tool call belongs to: the explicit one when the caller
    /// knows it (the agent loop does), otherwise the app-wide current value used
    /// by tests and command-line paths.
    static func resolve(_ workspace: URL?) -> URL {
        (workspace ?? activeWorkspaceURL).standardizedFileURL
    }

    /// A workspace's own memory store (created lazily on first write).
    static func workspaceStore(_ workspace: URL? = nil) -> URL {
        (workspace ?? activeWorkspaceURL)
            .appendingPathComponent(workspaceFolder, isDirectory: true)
    }

    static func workspaceHasStore(_ workspace: URL? = nil) -> Bool {
        FileManager.default.fileExists(
            atPath: workspaceStore(workspace).appendingPathComponent(MasterMemory.indexName).path)
    }

    /// Every workspace the user has granted, canonicalised and de-duplicated.
    static func grantedWorkspaces() -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for path in grantStore.load() where !path.isEmpty {
            let canonical = key(for: URL(fileURLWithPath: path))
            if seen.insert(canonical).inserted { out.append(canonical) }
        }
        return out.sorted()
    }

    /// Whether this workspace may use the shared master store. Off by default;
    /// granting one workspace never grants another.
    static func masterAllowed(_ workspace: URL? = nil) -> Bool {
        grantedWorkspaces().contains(key(for: workspace ?? activeWorkspaceURL))
    }

    /// Granting or revoking applies to one workspace only.
    static func setMasterAllowed(_ allowed: Bool, for workspace: URL? = nil) {
        let target = key(for: workspace ?? activeWorkspaceURL)
        // Load-modify-save: two toggles at once could drop one workspace's
        // grant, so the cycle is serialised.
        grantLock.lock()
        defer { grantLock.unlock() }
        var set = Set(grantedWorkspaces())
        if allowed { set.insert(target) } else { set.remove(target) }
        grantStore.save(Array(set).sorted())
    }

    private static let grantLock = NSLock()

    /// Keys the one-time cleanup drops. Pure so the rule is testable without
    /// touching preferences.
    static func legacyKeysToDrop(from keys: [String]) -> [String] {
        var drop = keys.filter { $0.hasPrefix(legacyScopedPrefix) }
        if keys.contains(legacyGlobalKey) { drop.append(legacyGlobalKey) }
        return drop
    }

    /// One-time cleanup of the two superseded forms: the app-wide switch and the
    /// `CowcatAIMasterMemory.<path>` keys. Both made one decision for everything
    /// (and the second leaked scratch paths into preferences), so no grant carries
    /// over: every workspace starts off until the user turns it on.
    static func migrateLegacyKeysIfNeeded(in defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: migratedKey) else { return }
        for key in legacyKeysToDrop(from: Array(defaults.dictionaryRepresentation().keys)) {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: migratedKey)
    }

    /// The refusal a tool returns when this workspace has not been granted; the
    /// app turns it into the approval prompt.
    static let masterRefusal = """
        this workspace is not allowed to use master memory. Access is granted per \
        workspace and starts off: Settings → Memory → "Allow this workspace". \
        Workspace memory (scope=workspace) needs no approval.
        """

    static let approvalMarker = "MASTER_MEMORY_APPROVAL_REQUIRED"
}

/// Persistence for the master-memory grant list.
protocol MemoryGrantStore {
    func load() -> [String]
    func save(_ grants: [String])
}

/// The app's real store: the grant list in the app's defaults domain.
struct UserDefaultsGrantStore: MemoryGrantStore {
    var defaults: UserDefaults = .standard
    func load() -> [String] { defaults.stringArray(forKey: MemoryAccess.grantsKey) ?? [] }
    func save(_ grants: [String]) { defaults.set(grants, forKey: MemoryAccess.grantsKey) }
}

/// Used by tests: no file, no preferences domain, nothing left behind.
final class InMemoryGrantStore: MemoryGrantStore {
    private var grants: [String]
    init(_ grants: [String] = []) { self.grants = grants }
    func load() -> [String] { grants }
    func save(_ grants: [String]) { self.grants = grants }
}
