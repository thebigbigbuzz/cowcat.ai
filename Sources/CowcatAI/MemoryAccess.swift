import Foundation

/// Where memory lives per workspace, and whether that workspace may see the
/// shared master store.
///
/// Isolation is the default: a workspace has its own store inside its folder
/// (`.cowcat-memory/`), and master memory is neither injected nor readable from
/// it until the user allows it - a toggle in Settings → Memory, or a first-use
/// approval. Nothing is shared implicitly.
enum MemoryAccess {
    static let workspaceFolder = ".cowcat-memory"
    private static let masterKeyPrefix = "CowcatAIMasterMemory."

    /// The workspace the agent is working in. Set by the chat model before a
    /// request so tools and context agree on the scope.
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

    /// Master memory is off for every workspace by default.
    static func masterAllowed(_ workspace: URL? = nil) -> Bool {
        let id = (workspace ?? activeWorkspaceURL)
            .standardizedFileURL.resolvingSymlinksInPath().path
        return UserDefaults.standard.bool(forKey: masterKeyPrefix + id)
    }

    static func setMasterAllowed(_ allowed: Bool, for workspace: URL? = nil) {
        let id = (workspace ?? activeWorkspaceURL)
            .standardizedFileURL.resolvingSymlinksInPath().path
        UserDefaults.standard.set(allowed, forKey: masterKeyPrefix + id)
    }

    /// The exact refusal a tool returns when master access has not been granted;
    /// the app turns it into the approval prompt.
    static let masterRefusal = """
        master memory is not enabled for this workspace. It is shared by every \
        workspace, so it stays off until you allow it: Settings → Memory → \
        "Allow this workspace to use master memory", or approve the prompt. \
        Workspace memory (scope=workspace) is available without approval.
        """

    static let approvalMarker = "MASTER_MEMORY_APPROVAL_REQUIRED"
}
