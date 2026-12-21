import Foundation

/// Where memory lives per workspace, and the user's one decision about sharing
/// the master store.
///
/// Storage is isolated: a workspace has its own store inside its folder
/// (`.cowcat-memory/`), and tools default to it. Access to master memory is not
/// decided per agent, per provider or per transport - a remote workspace, a LAN
/// model and a cloud model are treated exactly like the local one. It is one
/// user setting, applied to every agent and every LLM the app runs.
enum MemoryAccess {
    static let workspaceFolder = ".cowcat-memory"
    private static let masterKey = "CowcatAIMasterMemory"

    /// The workspace the agent is working in, set by the chat model before a
    /// request so tools and context agree on the default scope.
    nonisolated(unsafe) static var activeWorkspaceURL: URL = CowcatAIPaths.defaultWorkspaceURL

    static var activeWorkspaceID: String {
        activeWorkspaceURL.standardizedFileURL.resolvingSymlinksInPath().path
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

    /// The user's decision, applying to every agent and every model. Off until
    /// the user turns it on in Settings → Memory.
    static func masterAllowed() -> Bool {
        UserDefaults.standard.bool(forKey: masterKey)
    }

    static func setMasterAllowed(_ allowed: Bool) {
        UserDefaults.standard.set(allowed, forKey: masterKey)
    }

    /// Kept for call sites that still pass a workspace: access is global now,
    /// deliberately not scoped to the workspace asking.
    static func masterAllowed(_ workspace: URL?) -> Bool { masterAllowed() }

    static func setMasterAllowed(_ allowed: Bool, for workspace: URL?) {
        setMasterAllowed(allowed)
    }

    /// The refusal a tool returns when the user has not enabled sharing; the app
    /// turns it into the approval prompt.
    static let masterRefusal = """
        master memory sharing is off. The user controls it once, for every agent \
        and every model (local, LAN or cloud): Settings → Memory → "Share master \
        memory with agents". Workspace memory (scope=workspace) needs no approval.
        """

    static let approvalMarker = "MASTER_MEMORY_APPROVAL_REQUIRED"
}
