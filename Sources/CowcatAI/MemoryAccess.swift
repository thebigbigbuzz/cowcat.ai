import CryptoKit
import Foundation

/// Where memory lives per workspace, and the user's decision about sharing the
/// master store with each one.
///
/// Every store lives under the one memory root, `~/Documents/Master-Memory`:
/// master memory notes and `MEMORY.md` sit directly at its root, and each
/// workspace's private store is a folder under `workspaces/`. A workspace
/// reaches the shared master store only when the user grants that specific
/// workspace. Every agent and every model the app runs - local, LAN or cloud -
/// inherits the workspace's answer, so a remote agent is not treated differently
/// from this Mac.
///
/// Grants are recorded per workspace path in the app's own defaults domain and
/// default to off.
enum MemoryAccess {
    /// Per-workspace stores live under this folder inside the memory root.
    static let workspacesFolderName = "workspaces"
    /// Pre-mandate in-workspace store folder (`<workspace>/.cowcat-memory`),
    /// migrated under `workspaces/` on launch and on first access.
    static let legacyWorkspaceFolder = ".cowcat-memory"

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

    // MARK: - Layout

    /// Container for every workspace's private store: `<memory root>/workspaces`.
    static var workspacesRoot: URL {
        MasterMemory.root.appendingPathComponent(workspacesFolderName, isDirectory: true)
    }

    /// Readable, stable, collision-free folder name for a workspace:
    /// `<sanitized-name>-<8 hex of sha256(canonical path)>`.
    static func workspaceFolderName(for workspace: URL) -> String {
        folderName(for: URL(fileURLWithPath: key(for: workspace)))
    }

    /// The folder name earlier builds used: the unified path without resolving
    /// symlinks. Kept only so a store created under it can be migrated to the
    /// canonical name instead of being orphaned.
    private static func legacyWorkspaceFolderName(for workspace: URL) -> String {
        folderName(for: resolve(workspace))
    }

    private static func folderName(for pathSource: URL) -> String {
        var slug = ""
        for scalar in pathSource.lastPathComponent.lowercased() {
            if scalar.isLetter || scalar.isNumber {
                slug.append(scalar)
            } else if !slug.isEmpty, !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.count > 40 { slug = String(slug.prefix(40)) }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty { slug = "workspace" }
        let digest = SHA256.hash(data: Data(pathSource.path.utf8))
        let hash = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(slug)-\(hash)"
    }

    /// A workspace's store URL under `workspaces/`, without side effects.
    static func workspaceStoreURL(_ workspace: URL? = nil) -> URL {
        workspacesRoot.appendingPathComponent(workspaceFolderName(for: resolve(workspace)),
                                              isDirectory: true)
    }

    /// A workspace's own memory store (moved out of the workspace on first use
    /// if a legacy `.cowcat-memory` folder is still there).
    static func workspaceStore(_ workspace: URL? = nil) -> URL {
        let ws = resolve(workspace)
        let store = workspaceStoreURL(ws)
        migrateLegacyWorkspaceStoreIfNeeded(ws)
        return store
    }

    static func workspaceHasStore(_ workspace: URL? = nil) -> Bool {
        let ws = resolve(workspace)
        let fm = FileManager.default
        return fm.fileExists(
            atPath: workspaceStoreURL(ws).appendingPathComponent(MasterMemory.indexName).path)
            || fm.fileExists(
                atPath: ws.appendingPathComponent(legacyWorkspaceFolder)
                    .appendingPathComponent(MasterMemory.indexName).path)
    }

    /// Whether `url` is inside some workspace's private store under
    /// `workspaces/` but not the given workspace's own store. A master grant
    /// opens master memory at the root; it must not open other workspaces'
    /// private notes.
    static func isAnotherWorkspaceStore(_ url: URL, workspace: URL? = nil) -> Bool {
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath()
        guard isInside(candidate, root: workspacesRoot) else { return false }
        return !isInside(candidate, root: workspaceStoreURL(resolve(workspace)))
    }

    /// Canonical containment check with the separator guard.
    static func isInside(_ url: URL, root: URL) -> Bool {
        let u = url.standardizedFileURL.resolvingSymlinksInPath().path
        let r = root.standardizedFileURL.resolvingSymlinksInPath().path
        if u == r { return true }
        let prefix = r.hasSuffix("/") ? r : r + "/"
        return u.hasPrefix(prefix)
    }

    // MARK: - Migration into the one memory root

    /// Moves non-conflicting children and reports whether every child moved.
    /// Callers may remove the legacy directory only when this is true; a
    /// collision or failed move must preserve the remaining source files.
    @discardableResult
    private static func moveContents(of source: URL, into destination: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return true }
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            let items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            for item in items {
                let target = destination.appendingPathComponent(item.lastPathComponent)
                if fm.fileExists(atPath: target.path) { continue }
                try fm.moveItem(at: item, to: target)
            }
            return (try fm.contentsOfDirectory(atPath: source.path)).isEmpty
        } catch {
            return false
        }
    }

    /// Moves a legacy store under the memory root into this workspace's
    /// canonical store folder. Two legacy shapes are handled, both idempotent
    /// and never overwriting an existing canonical store:
    /// - `<workspace>/.cowcat-memory` (pre-mandate in-workspace store);
    /// - `workspaces/<legacy name>`, hashed from a symlinked path before folder
    ///   names were derived from the canonical path.
    static func migrateLegacyWorkspaceStoreIfNeeded(_ workspace: URL? = nil) {
        let ws = resolve(workspace)
        let fm = FileManager.default
        let destination = workspaceStoreURL(ws)
        let marker = MasterMemory.indexName
        let canonicalExists = fm.fileExists(
            atPath: destination.appendingPathComponent(marker).path)
        if !canonicalExists {
            let legacyHashed = workspacesRoot.appendingPathComponent(
                legacyWorkspaceFolderName(for: ws), isDirectory: true)
            if legacyHashed.lastPathComponent != workspaceFolderName(for: ws),
               fm.fileExists(atPath: legacyHashed.appendingPathComponent(marker).path) {
                try? fm.createDirectory(at: workspacesRoot, withIntermediateDirectories: true)
                if moveContents(of: legacyHashed, into: destination) {
                    try? fm.removeItem(at: legacyHashed)
                }
            }
        }
        let legacy = ws.appendingPathComponent(legacyWorkspaceFolder, isDirectory: true)
        guard fm.fileExists(atPath: legacy.appendingPathComponent(marker).path),
              !fm.fileExists(atPath: destination.appendingPathComponent(marker).path)
        else { return }
        try? fm.createDirectory(at: workspacesRoot, withIntermediateDirectories: true)
        if moveContents(of: legacy, into: destination) {
            try? fm.removeItem(at: legacy)
        }
    }

    /// One-time migration of the pre-mandate layout: the master store moves from
    /// `~/Documents/cowcat.ai/Master-Memory` to `~/Documents/Master-Memory`, and
    /// every workspace's `.cowcat-memory` moves to `workspaces/` under it.
    /// Runs at launch; skipped when `COWCAT_AI_MEMORY_ROOT` overrides the root.
    static func migrateLegacyLayoutIfNeeded() {
        guard ProcessInfo.processInfo.environment["COWCAT_AI_MEMORY_ROOT"] == nil else { return }
        let fm = FileManager.default
        let root = CowcatAIPaths.masterMemoryRoot
        let legacyRoot = CowcatAIPaths.legacyMasterMemoryRoot
        if fm.fileExists(atPath: legacyRoot.appendingPathComponent(MasterMemory.indexName).path),
           !fm.fileExists(atPath: root.appendingPathComponent(MasterMemory.indexName).path) {
            try? fm.createDirectory(at: root.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            if moveContents(of: legacyRoot, into: root) {
                try? fm.removeItem(at: legacyRoot)
            }
        }
        // Workspaces that may still carry an in-workspace store: the app's
        // default workspace and Documents-level workspace folders. Any other
        // workspace is migrated on first access via `workspaceStore`.
        var candidates: [URL] = [CowcatAIPaths.defaultWorkspaceURL]
        let docs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        let children = (try? fm.contentsOfDirectory(
            at: docs, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard isDir, child.standardizedFileURL.path != CowcatAIPaths.dataRoot.standardizedFileURL.path
            else { continue }
            candidates.append(child)
        }
        for ws in candidates {
            migrateLegacyWorkspaceStoreIfNeeded(ws)
        }
    }

    // MARK: - Grants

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
        workspace and starts off: Settings → Connectors → "Allow this workspace". \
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
