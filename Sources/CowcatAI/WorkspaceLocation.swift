import Foundation

/// Resolves the agent/session workspace folder.
///
/// Priority:
///   1. `COWCAT_AI_WORKSPACE` env (explicit override)
///   2. persisted folder chosen in Settings
///   3. the app-owned default document folder under `~/Documents/cowcat.ai`
///
/// The default is `~/Documents/cowcat.ai/Workspace` (see `CowcatAIPaths`). The
/// source repo lives at `~/cowcat.ai`, so the app's own
/// Documents root no longer collides with a checked-out tree.
enum WorkspaceLocation {
    static let pathKey = "CowcatAIWorkspacePath"

    /// The app's own documents folder: created empty, never the source tree,
    /// so a first run sees nothing but the default workspace.
    static func defaultWorkspaceURL() -> URL {
        CowcatAIPaths.defaultWorkspaceURL
    }

    static func resolve() -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["COWCAT_AI_WORKSPACE"],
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
