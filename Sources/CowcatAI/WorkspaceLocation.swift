import Foundation

/// Resolves the agent/session workspace folder.
///
/// Priority:
///   1. `COWCAT_AI_WORKSPACE` env (explicit override; legacy BIONIC_METAL_WORKSPACE and METAL_BIONIC_WORKSPACE still accepted)
///   2. persisted folder chosen in Settings
///   3. the app-owned default document folder (created empty)
///
/// The default is `/Users/<you>/Library/Application Support/cowcat.ai/Workspace`.
/// It used to be `~/Documents/cowcat.ai`, but on this machine that path is the
/// source repository, so a fresh install adopted the whole tree — every source
/// and build file surfaced into the chat, which a brand-new app must not do.
enum WorkspaceLocation {
    static let pathKey = "BionicMetalWorkspacePath"

    /// The app's own documents folder: created empty, never the source tree,
    /// so a first run sees nothing but the default workspace.
    static func defaultWorkspaceURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/cowcat.ai/Workspace",
                                    isDirectory: true)
    }

    static func resolve() -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["COWCAT_AI_WORKSPACE"]
            ?? ProcessInfo.processInfo.environment["BIONIC_METAL_WORKSPACE"]
            ?? ProcessInfo.processInfo.environment["METAL_BIONIC_WORKSPACE"],
           !env.isEmpty {
            return URL(fileURLWithPath: env).standardizedFileURL
        }
        if let stored = UserDefaults.standard.string(forKey: pathKey), !stored.isEmpty {
            let url = URL(fileURLWithPath: stored).standardizedFileURL
            if isUsableDirectory(url) { return url }
        }
        let workspace = defaultWorkspaceURL()
        try? fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        setPath(workspace)
        return workspace
    }

    static func setPath(_ url: URL) {
        UserDefaults.standard.set(url.standardizedFileURL.path, forKey: pathKey)
    }

    static func persistedPath() -> String? {
        UserDefaults.standard.string(forKey: pathKey)
    }

    private static func isUsableDirectory(_ url: URL) -> Bool {
        guard url.path != "/" else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue else { return false }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

}
