import Foundation

struct SkillConfigFile: Identifiable, Hashable {
    let name: String
    let url: URL
    var id: String { url.path }
}

struct SkillInfo: Identifiable, Hashable {
    let id: String          // SKILL.md absolute path
    let folder: URL
    let source: String      // "cowcat_ai" | "lmstudio" | "project"
    let name: String
    let displayName: String
    let description: String
    let disableModelInvocation: Bool
    let userInvocable: Bool
    let configFiles: [SkillConfigFile]
}

enum SkillFrontMatter {
    static func parse(_ text: String) -> (fields: [String: String], body: String) {
        var fields: [String: String] = [:]
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return (fields, text)
        }
        var end: Int?
        if lines.count > 1 {
            for i in 1..<lines.count where lines[i].trimmingCharacters(in: .whitespaces) == "---" {
                end = i
                break
            }
        }
        guard let close = end else { return (fields, text) }
        for i in 1..<close {
            let line = lines[i]
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            fields[key] = value
        }
        let body = lines[(close + 1)...].joined(separator: "\n")
        return (fields, body)
    }

    static func bool(_ raw: String?) -> Bool {
        guard let raw else { return false }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    /// Sets or inserts a scalar front-matter key while preserving everything else.
    static func set(_ text: String, key: String, value: String) -> String {
        var lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return text }
        guard lines.count > 1 else { return text }
        var close: Int?
        for i in 1..<lines.count where lines[i].trimmingCharacters(in: .whitespaces) == "---" {
            close = i
            break
        }
        guard let end = close else { return text }
        for i in 1..<end where lines[i].hasPrefix(key + ":") {
            lines[i] = "\(key): \(value)"
            return lines.joined(separator: "\n")
        }
        lines.insert("\(key): \(value)", at: end)
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class SkillStore: ObservableObject {
    @Published var skills: [SkillInfo] = []
    @Published var selection: String?
    @Published var errorText: String?

    private var workspaceURL: URL?

    init(workspaceURL: URL? = nil) {
        self.workspaceURL = workspaceURL
        reload()
    }

    /// Re-scans the skill folders. Called on open so skills installed in LmStudio
    /// since launch show up without restarting.
    func reload() {
        let found = Self.discover(workspaceURL: workspaceURL)
        skills = found
        if selection == nil || !skills.contains(where: { $0.id == selection }) {
            selection = skills.first?.id
        }
    }

    /// Skill locations, in precedence order.
    ///
    ///   cowcat_ai   - ~/Documents/cowcat.ai/Skills — cowcat.ai' own library, visible on
    ///               purpose: skills are user content, not hidden state
    ///   lmstudio  - ~/.lmstudio/skills and the bundled folder, read as a
    ///               **courtesy**: never written, never removed, never migrated
    ///               without the user asking
    ///   project   - <workspace>/skills and <workspace>/.agents/skills
    nonisolated static func cowcatAIRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/cowcat.ai/Skills", isDirectory: true)
    }

    /// Read-only roots the tool sandbox may open. cowcat.ai' own library first,
    /// then the LM Studio courtesy copies; project skills already live inside
    /// the workspace, so the sandbox reaches them without help.
    nonisolated static func globalRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            cowcatAIRoot(),
            home.appendingPathComponent(".lmstudio/skills", isDirectory: true),
            home.appendingPathComponent(".lmstudio/apps/lmstudio/.internal/skills",
                                        isDirectory: true),
        ]
    }

    nonisolated private static func roots(workspaceURL: URL?) -> [(URL, String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var roots: [(URL, String)] = [
            (cowcatAIRoot(), "cowcat_ai"),
            (home.appendingPathComponent(".lmstudio/skills", isDirectory: true), "lmstudio"),
            (home.appendingPathComponent(
                ".lmstudio/apps/lmstudio/.internal/skills", isDirectory: true), "lmstudio"),
        ]
        let workspace = workspaceURL
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        roots.append((workspace.appendingPathComponent("skills", isDirectory: true),
                      "project"))
        roots.append((workspace.appendingPathComponent(".agents/skills",
                                                       isDirectory: true), "project"))
        return roots
    }

    nonisolated static func discover(workspaceURL: URL? = nil) -> [SkillInfo] {
        var found: [SkillInfo] = []
        var seen = Set<String>()
        let fm = FileManager.default
        for (root, source) in roots(workspaceURL: workspaceURL) {
            guard let dirs = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }
            for dir in dirs {
                let skillFile = dir.appendingPathComponent("SKILL.md")
                guard !seen.contains(skillFile.path),
                      fm.fileExists(atPath: skillFile.path),
                      let text = try? String(contentsOf: skillFile, encoding: .utf8)
                else { continue }
                let fields = SkillFrontMatter.parse(text).fields
                let name = fields["name"] ?? dir.lastPathComponent
                let files = (try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.fileSizeKey],
                    options: [.skipsHiddenFiles])) ?? []
                let configs = files
                    .filter { $0.pathExtension.lowercased() == "json" }
                    .filter {
                        ((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                            <= 512_000
                    }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    .map { SkillConfigFile(name: $0.lastPathComponent, url: $0) }
                found.append(SkillInfo(
                    id: skillFile.path,
                    folder: dir,
                    source: source,
                    name: name,
                    displayName: fields["display-name"] ?? name,
                    description: fields["description"] ?? "",
                    disableModelInvocation:
                        SkillFrontMatter.bool(fields["disable-model-invocation"]),
                    userInvocable: fields["user-invocable"].map(SkillFrontMatter.bool) ?? true,
                    configFiles: configs))
                seen.insert(skillFile.path)
            }
        }
        // User skills first, then project ones, then the bundled LmStudio set.
        func rank(_ source: String) -> Int {
            switch source { case "global": return 0; case "project": return 1; default: return 2 }
        }
        return found.sorted {
            let lhs = (rank($0.source), $0.name.lowercased())
            let rhs = (rank($1.source), $1.name.lowercased())
            return lhs < rhs
        }
    }

    func setModelInvocation(_ skill: SkillInfo, enabled: Bool) {
        write(skill, key: "disable-model-invocation", value: enabled ? "false" : "true")
    }

    func setUserInvocable(_ skill: SkillInfo, enabled: Bool) {
        write(skill, key: "user-invocable", value: enabled ? "true" : "false")
    }

    private func write(_ skill: SkillInfo, key: String, value: String) {
        do {
            let url = URL(fileURLWithPath: skill.id)
            let text = try String(contentsOf: url, encoding: .utf8)
            let updated = SkillFrontMatter.set(text, key: key, value: value)
            try updated.write(to: url, atomically: true, encoding: .utf8)
            errorText = nil
            reload()
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// Returns an error message, or nil on success.
    func saveConfig(_ file: SkillConfigFile, text: String) -> String? {
        guard let data = text.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) != nil else {
            return "invalid JSON"
        }
        do {
            try text.write(to: file.url, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
