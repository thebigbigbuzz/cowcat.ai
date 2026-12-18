import Foundation

/// What the importer did for one skill.
enum SkillImportAction: Equatable {
    case imported(version: String)
    case skippedNewerInstalled(installed: String, source: String)
    case skippedPresent(sourceVersion: String)

    var actionLabel: String {
        switch self {
        case .imported: return "imported"
        case .skippedNewerInstalled: return "skippedNewerInstalled"
        case .skippedPresent: return "skippedPresent"
        }
    }
}

struct SkillImportReport {
    var entries: [(name: String, action: SkillImportAction)] = []
}

enum SkillImporterError: Error, LocalizedError {
    case sourceIsTarget(URL)
    case unreadable(URL)
    case targetNotWritable(URL)
    case unsafeSymlink(URL)

    var errorDescription: String? {
        switch self {
        case .sourceIsTarget(let url):
            return "Refusing to import a skill into its own source folder: \(url.path)"
        case .unreadable(let url):
            return "Could not read skill at \(url.path)"
        case .targetNotWritable(let url):
            return "Target skill folder is not writable: \(url.path)"
        case .unsafeSymlink(let url):
            return "Refusing to import a symlinked skill folder: \(url.path)"
        }
    }
}

/// Brings existing skills into cowcat.ai if they are newer or not already
/// present. **Never** overwrites a cowcat.ai copy with an older source.
///
/// No LM Studio or LM Link code is used — this is pure Foundation file I/O
/// plus the existing `SkillFrontMatter` parser (also cowcat.ai-native).
enum SkillImporter {

    /// A discovered source skill folder (its dir contains `SKILL.md`).
    struct SourceSkill {
        let name: String
        let folder: URL
        let version: String   // declared front-matter version, else file mtime string
    }

    /// A destination (cowcat.ai) skill folder: dir containing `SKILL.md`.
    struct TargetSkill {
        let name: String
        let folder: URL
        let version: String
    }

    /// Scans a source root for skill folders that carry a `SKILL.md`.
    static func scan(_ root: URL) -> [SourceSkill] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return [] }
        return dirs.compactMap { dir in
            guard let skill = readSkill(in: dir) else { return nil }
            return skill
        }.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// Reads one source/target skill's SKILL.md, returning its folder + version.
    static func readSkill(in folder: URL) -> SourceSkill? {
        let skillFile = folder.appendingPathComponent("SKILL.md")
        let fm = FileManager.default
        guard fm.fileExists(atPath: skillFile.path),
              let text = try? String(contentsOf: skillFile, encoding: .utf8) else {
            return nil
        }
        let fields = SkillFrontMatter.parse(text).fields
        let name = fields["name"] ?? folder.lastPathComponent
        let version = declaredVersion(fields)
            ?? mtimeVersion(folder)
        return SourceSkill(name: name, folder: folder, version: version)
    }

    /// Imports skills from `sourceRoot` into `targetRoot`, applying the
    /// newer-or-absent rule.
    static func importIfNeeded(sourceRoot: URL, targetRoot: URL,
                               fm: FileManager = .default) -> SkillImportReport {
        var report = SkillImportReport()
        let normalizedSource = sourceRoot.standardizedFileURL.resolvingSymlinksInPath()
        let normalizedTarget = targetRoot.standardizedFileURL.resolvingSymlinksInPath()
        guard normalizedSource != normalizedTarget else {
            // Guarded at the caller; kept here so the invariant holds even if
            // a future path bypasses the caller.
            return report
        }
        for source in scan(sourceRoot) {
            // Path-traversal guard: the skill name becomes a single path
            // component. Reject anything that could escape the target root
            // (name may come from untrusted front-matter).
            guard isSafeComponent(source.name) else {
                continue
            }
            guard let action = importOne(source: source, targetRoot: targetRoot, fm: fm) else {
                continue
            }
            report.entries.append((name: source.name, action: action))
        }
        return report
    }

    /// True when `name` is safe to append as one path component.
    private static func isSafeComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    /// Imports one skill; returns nil when the destination copy is already
    /// current-or-newer (skipped) or cannot be evaluated.
    private static func importOne(source: SourceSkill, targetRoot: URL,
                                  fm: FileManager) -> SkillImportAction? {
        let targetDir = targetRoot.appendingPathComponent(source.name, isDirectory: true)
        let targetSkillFile = targetDir.appendingPathComponent("SKILL.md")

        // Absent in cowcat.ai -> import.
        if !fm.fileExists(atPath: targetSkillFile.path) {
            do {
                try copyFolder(source: source.folder, to: targetDir, fm: fm)
            } catch {
                return nil
            }
            return .imported(version: source.version)
        }

        // Present: only overwrite when the source is strictly newer.
        guard let installed = readSkill(in: targetDir) else {
            return .skippedPresent(sourceVersion: source.version)
        }
        let order = compare(source.version, installed.version)
        switch order {
        case .orderedDescending:  // source newer -> replace
            do {
                try copyFolder(source: source.folder, to: targetDir, fm: fm, replace: true)
                return .imported(version: source.version)
            } catch {
                return nil
            }
        case .orderedAscending:   // installed newer -> never overwrite
            return .skippedNewerInstalled(installed: installed.version,
                                          source: source.version)
        case .orderedSame:
            return .skippedPresent(sourceVersion: source.version)
        }
    }

    private static func copyFolder(source: URL, to target: URL,
                                   fm: FileManager, replace: Bool = false) throws {
        // Never follow a symlinked skill folder onto an arbitrary target.
        let values = try source.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard !(values.isSymbolicLink ?? false) else {
            throw SkillImporterError.unsafeSymlink(source)
        }
        let sourceFiles = try fm.contentsOfDirectory(
            at: source, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for file in sourceFiles {
            let dest = target.appendingPathComponent(file.lastPathComponent)
            if replace || !fm.fileExists(atPath: dest.path) {
                if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
                try fm.copyItem(at: file, to: dest)
            }
        }
    }

    /// Version from front matter `version`/`description`-adjacent fields; the
    /// plan pins `version`. Falls back to nil so callers can use mtime.
    private static func declaredVersion(_ fields: [String: String]) -> String? {
        let raw = fields["version"] ?? fields["api-version"]
        return raw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    private static func mtimeVersion(_ folder: URL) -> String {
        let values = try? folder.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate?.timeIntervalSince1970.description ?? "0"
    }

    /// Compares two version strings. Supports dotted numeric versions
    /// ("3.1" > "2.0") and falls back to a raw comparison otherwise (e.g. a
    /// Unix-timestamp mtime string, which is numeric and still compares
    /// numerically). Equal numeric segments compare component-by-component.
    private static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let aParts = a.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        let bParts = b.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        let count = max(aParts.count, bParts.count)
        for i in 0..<count {
            let av = i < aParts.count ? aParts[i] : 0
            let bv = i < bParts.count ? bParts[i] : 0
            if av != bv { return av < bv ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
