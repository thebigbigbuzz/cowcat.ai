import Foundation

/// Master memory: the one store shared by every workspace on this machine.
///
/// The app exposes it to primary agents two ways - a bounded index in the
/// context prefix (see `AgentContext.build`) and four tools: `memory_index`,
/// `memory_search`, `memory_read`, `memory_write`. Writes follow the store's own
/// rules: one file per fact, frontmatter, an index pointer, the index caps, and
/// the poll-gated operations (promotion, deletion) are refused rather than
/// guessed.
enum MasterMemory {
    static let folderName = "Master-Memory"
    static let indexName = "MEMORY.md"
    static let validTypes: Set<String> = ["user", "feedback", "project", "reference"]
    static let validScopes: Set<String> = ["global", "repo"]
    static let noteByteLimit = 12_000
    static let softIndexLines = 150
    static let softIndexBytes = 20_000
    static let hardIndexLines = 200
    static let hardIndexBytes = 25_000

    enum MemoryError: LocalizedError {
        case missingStore
        case badSlug(String)
        case badType(String)
        case badDescription
        case emptyBody
        case tooLarge(Int)
        case exists(String)
        case indexFull(String)
        case refused(String)

        var errorDescription: String? {
            switch self {
            case .missingStore:
                return "master memory is not installed at \(root.path)"
            case .badSlug(let s):
                return "invalid name '\(s)': use kebab-case (a-z, 0-9, hyphen), at most 60 characters"
            case .badType(let t):
                return "invalid type '\(t)': use user, feedback, project or reference"
            case .badDescription:
                return "description must be one non-empty line"
            case .emptyBody:
                return "the note body is empty"
            case .tooLarge(let n):
                return "note is \(n) bytes; the skill's limit is \(noteByteLimit) bytes - split it into several notes"
            case .exists(let s):
                return "'\(s)' already exists; pass replace=true to update that note"
            case .indexFull(let why):
                return "refusing to grow the index: \(why). Compact it first (merge duplicates or archive cold notes); the index is loaded into every session."
            case .refused(let why):
                return why
            }
        }
    }

    static var root: URL { CowcatAIPaths.masterMemoryRoot }
    static var indexURL: URL { root.appendingPathComponent(indexName) }
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: indexURL.path)
    }

    static func slugIsValid(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.count <= 60, slug != "MEMORY" else { return false }
        return slug.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil
    }

    static func indexText(limit: Int = hardIndexBytes) -> String? {
        guard let text = try? String(contentsOf: indexURL, encoding: .utf8) else { return nil }
        return byteLimited(text, limit: limit)
    }

    static func noteURL(_ slug: String) -> URL {
        root.appendingPathComponent(slug + ".md")
    }

    /// Every note as (slug, description, type), read from frontmatter.
    static func notes() -> [(slug: String, description: String, type: String)] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        var out: [(String, String, String)] = []
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where url.pathExtension == "md" && url.lastPathComponent != indexName {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let fm = frontMatter(text)
            out.append((url.deletingPathExtension().lastPathComponent,
                        fm["description"] ?? "", fm["type"] ?? ""))
        }
        return out
    }

    static func search(_ query: String, limit: Int = 8) -> [(slug: String, description: String)] {
        let needle = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var hits: [(String, String)] = []
        for note in notes() {
            let slugHit = note.slug.contains(needle.replacingOccurrences(of: " ", with: "-"))
                || note.slug.contains(needle)
            var bodyHit = false
            if let text = try? String(contentsOf: noteURL(note.slug), encoding: .utf8) {
                bodyHit = text.lowercased().contains(needle)
            }
            if slugHit || note.description.lowercased().contains(needle) || bodyHit {
                hits.append((note.slug, note.description))
            }
            if hits.count >= limit { break }
        }
        return hits
    }

    static func read(_ slug: String) throws -> String {
        guard slugIsValid(slug) else { throw MemoryError.badSlug(slug) }
        let url = noteURL(slug)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw MemoryError.refused("no note named '\(slug)' in \(root.path)")
        }
        return byteLimited(text, limit: 64_000)
    }

    /// Create a note (or replace one with `replace`) and add its index pointer.
    @discardableResult
    static func write(slug: String, type: String, description: String, body: String,
                      scope: String? = nil, replace: Bool = false) throws -> String {
        guard isInstalled else { throw MemoryError.missingStore }
        let slug = slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard slugIsValid(slug) else { throw MemoryError.badSlug(slug) }
        guard validTypes.contains(type) else { throw MemoryError.badType(type) }
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !desc.isEmpty, !desc.contains("\n") else { throw MemoryError.badDescription }
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty else { throw MemoryError.emptyBody }
        let size = cleanBody.utf8.count
        guard size <= noteByteLimit else { throw MemoryError.tooLarge(size) }
        if let scope, !validScopes.contains(scope) {
            throw MemoryError.refused("invalid scope '\(scope)': use global or repo")
        }
        let url = noteURL(slug)
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: url.path)
        if exists && !replace { throw MemoryError.exists(slug) }
        let today = ISO8601DateFormatter().string(from: Date()).prefix(10)
        var created = String(today)
        if exists, let old = try? String(contentsOf: url, encoding: .utf8),
           let prior = frontMatter(old)["created"] {
            created = prior
        }
        let scopeLine = scope.map { "scope: \($0)\n" } ?? ""
        let text = """
        ---
        name: \(slug)
        description: \(desc)
        type: \(type)
        \(scopeLine)created: \(created)
        updated: \(today)
        ---

        \(cleanBody)

        """
        let newIndex = try indexWithPointer(slug: slug, description: desc, type: type,
                                            existing: exists)
        try atomicWrite(Data(text.utf8), to: url)
        try atomicWrite(Data(newIndex.utf8), to: indexURL)
        return url.path
    }

    // MARK: - internals

    static func frontMatter(_ text: String) -> [String: String] {
        guard text.hasPrefix("---") else { return [:] }
        let parts = text.components(separatedBy: "\n---")
        guard parts.count > 1 else { return [:] }
        var out: [String: String] = [:]
        for line in parts[0].split(separator: "\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            out[key] = value
        }
        return out
    }

    static func indexWithPointer(slug: String, description: String, type: String,
                                 existing: Bool) throws -> String {
        guard let current = try? String(contentsOf: indexURL, encoding: .utf8) else {
            throw MemoryError.missingStore
        }
        if existing { return current }      // pointer is already there
        let heading = "## \(type)"
        var lines = current.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let pointer = "- [\(description) (\(slug))](\(slug).md))"
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == heading }) {
            var insertAt = start + 1
            while insertAt < lines.count,
                  !lines[insertAt].hasPrefix("## ") {
                if !lines[insertAt].trimmingCharacters(in: .whitespaces).isEmpty { insertAt += 1 } else { break }
            }
            lines.insert(pointer, at: insertAt)
        } else {
            if lines.last?.isEmpty == false { lines.append("") }
            lines.append(heading)
            lines.append(pointer)
            lines.append("")
        }
        let candidate = lines.joined(separator: "\n")
        let bytes = candidate.utf8.count
        if lines.count > hardIndexLines {
            throw MemoryError.indexFull("it would reach \(lines.count) lines (hard cap \(hardIndexLines))")
        }
        if bytes > hardIndexBytes {
            throw MemoryError.indexFull("it would reach \(bytes) bytes (hard cap \(hardIndexBytes))")
        }
        return candidate
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    static func byteLimited(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        return AgentContext.cutToBudget(text, budget: limit)
    }
}

/// Tool surface: what a primary agent may call. Names are stable because the
/// model sees them; behaviour matches `MasterMemory` above.
enum MasterMemoryTools {
    static let names: Set<String> = ["memory_index", "memory_search", "memory_read", "memory_write"]

    static func handles(_ name: String) -> Bool { names.contains(name) }

    static var specs: [[String: Any]] {
        [
            ["type": "function", "function": [
                "name": "memory_index",
                "description": "Master memory index: the pointer list shared by every workspace on this machine. Read it before assuming you do not know something.",
                "parameters": ["type": "object", "properties": [:], "required": []]]],
            ["type": "function", "function": [
                "name": "memory_search",
                "description": "Search master memory by name, description or body text. Returns matching notes with their descriptions.",
                "parameters": ["type": "object", "properties": [
                    "query": ["type": "string", "description": "words to find"],
                    "limit": ["type": "integer", "description": "max notes (default 8)"]],
                    "required": ["query"]]]],
            ["type": "function", "function": [
                "name": "memory_read",
                "description": "Read one master-memory note by its slug (the filename without .md).",
                "parameters": ["type": "object", "properties": [
                    "name": ["type": "string", "description": "note slug, e.g. delegation-cost-policy"]],
                    "required": ["name"]]]],
            ["type": "function", "function": [
                "name": "memory_write",
                "description": "Record one durable, general fact in master memory (one fact per note, frontmatter added for you, index pointer added for you). Promotion from a workspace store and any deletion are poll-gated: this tool refuses both.",
                "parameters": ["type": "object", "properties": [
                    "name": ["type": "string", "description": "kebab-case slug, <=60 chars"],
                    "type": ["type": "string", "description": "user | feedback | project | reference"],
                    "description": ["type": "string", "description": "one line that makes future you open it"],
                    "body": ["type": "string", "description": "the fact, plain prose"],
                    "scope": ["type": "string", "description": "global or repo (optional)"],
                    "replace": ["type": "boolean", "description": "true to update an existing note"]],
                    "required": ["name", "type", "description", "body"]]]]
        ]
    }

    static func execute(name: String, argumentsJSON: String) -> ToolResult {
        let args: [String: Any]
        if let data = argumentsJSON.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            args = object
        } else {
            args = [:]
        }
        do {
            switch name {
            case "memory_index":
                guard let text = MasterMemory.indexText() else {
                    throw MasterMemory.MemoryError.missingStore
                }
                return .ok(text)
            case "memory_search":
                guard let query = args["query"] as? String else { return .error("missing query") }
                let limit = min(max((args["limit"] as? Int) ?? 8, 1), 20)
                let hits = MasterMemory.search(query, limit: limit)
                guard !hits.isEmpty else { return .ok("no notes matched '\(query)'") }
                return .ok(hits.map { "- \($0.slug): \($0.description)" }.joined(separator: "\n"))
            case "memory_read":
                guard let slug = args["name"] as? String else { return .error("missing name") }
                return .ok(try MasterMemory.read(slug))
            case "memory_write":
                guard let slug = args["name"] as? String,
                      let type = args["type"] as? String,
                      let description = args["description"] as? String,
                      let body = args["body"] as? String else {
                    return .error("missing name/type/description/body")
                }
                let path = try MasterMemory.write(slug: slug, type: type,
                                                  description: description, body: body,
                                                  scope: args["scope"] as? String,
                                                  replace: (args["replace"] as? Bool) ?? false)
                return .ok("wrote \(path) and added its index pointer")
            default:
                return .error("unknown memory tool: \(name)")
            }
        } catch {
            return .error(error.localizedDescription)
        }
    }
}
