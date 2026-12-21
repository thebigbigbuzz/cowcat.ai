import Foundation

/// Owns the skill library location and the one-time import that seeds it.
///
/// The loader reads exactly one directory, `CowcatAIPaths.skillsRoot`, inside
/// the app's storage directory (`~/Library/Application Support/cowcat.ai`). The
/// only time anything outside that directory is read is the first-run import
/// below: it copies skills in from the locations users already had (the
/// `.lmstudio` skill folders and cowcat.ai's previous Documents/workspace
/// folders) and then writes a marker. After the marker exists, nothing outside
/// the storage directory is scanned again, ever.
enum SkillStorage {
    static let markerName = ".skill-import.json"

    struct ImportSummary: Equatable {
        var ran = false
        var imported = 0
        var skipped = 0
        var sources: [String] = []
    }

    /// Locations a first run may copy from. Read-only, never written.
    static func legacySources(home: URL, workspace: URL?) -> [URL] {
        var sources = [
            home.appendingPathComponent(".lmstudio/skills", isDirectory: true),
            home.appendingPathComponent(".lmstudio/apps/lmstudio/.internal/skills",
                                        isDirectory: true),
            home.appendingPathComponent("Documents/cowcat.ai/Skills", isDirectory: true),
        ]
        if let workspace {
            sources.append(workspace.appendingPathComponent("skills", isDirectory: true))
        }
        return sources
    }

    /// Import once, then never look outside the storage directory again.
    @discardableResult
    static func bootstrapIfNeeded(
        fm: FileManager = .default,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        skillsRoot: URL = CowcatAIPaths.skillsRoot,
        workspace: URL? = nil
    ) -> ImportSummary {
        var summary = ImportSummary()
        try? fm.createDirectory(at: skillsRoot, withIntermediateDirectories: true)
        let marker = skillsRoot.appendingPathComponent(markerName)
        guard !fm.fileExists(atPath: marker.path) else { return summary }
        summary.ran = true
        let workspaceURL = workspace
        for source in legacySources(home: home, workspace: workspaceURL) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let report = SkillImporter.importIfNeeded(sourceRoot: source, targetRoot: skillsRoot,
                                                      fm: fm)
            for entry in report.entries {
                switch entry.action {
                case .imported: summary.imported += 1
                default: summary.skipped += 1
                }
            }
            summary.sources.append(source.path)
        }
        let record: [String: Any] = [
            "schema": 1,
            "at": ISO8601DateFormatter().string(from: Date()),
            "sources": summary.sources,
            "imported": summary.imported,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted]) {
            try? data.write(to: marker, options: .atomic)
        }
        return summary
    }
}
