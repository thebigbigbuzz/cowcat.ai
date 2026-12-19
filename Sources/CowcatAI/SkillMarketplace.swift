import CryptoKit
import Foundation

/// Find and install skills from the internet.
///
/// Design constraints, in order of importance:
/// 1. A downloaded skill is **untrusted input**: it is instructions a model will
///    later follow. Installation is always an explicit, reviewed action — nothing
///    is fetched at launch, nothing is executed, nothing overwrites silently.
/// 2. Discovery uses open search (the same DuckDuckGo endpoint the research
///    tools use), not a vendor registry, so no account or key is involved.
/// 3. Only code hosts we can reason about are accepted (`github.com` and
///    `raw.githubusercontent.com`), and every fetch is size- and time-capped.
/// 4. Provenance is recorded next to the skills so an installed file can always
///    be traced to the URL and hash it came from.
enum SkillMarketplace {
    static let allowedHosts: Set<String> = ["github.com", "raw.githubusercontent.com"]
    static let maxSkillBytes = 256 * 1024
    static let maxBodyBytes = 64 * 1024
    static let maxNameLength = 64
    static let provenanceFile = ".cowcat.ai-skill-sources.json"

    struct Candidate: Identifiable, Hashable {
        let id: String          // raw URL — stable identity
        let rawURL: URL
        let sourcePage: String
        let name: String
        let description: String
        let text: String        // whole SKILL.md
        let sha256: String
        /// Files the instructions expect beside SKILL.md (scripts, data). They
        /// are never fetched; trusting them is the user's explicit decision.
        var secondary: [String] = []

        var host: String { rawURL.host ?? "" }
    }

    enum Failure: LocalizedError {
        case unsupportedURL(String)
        case fetch(String)
        case invalid([String])
        case exists(String)
        case write(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedURL(let url):
                return "Only github.com and raw.githubusercontent.com are accepted: \(url)"
            case .fetch(let message): return "Download failed: \(message)"
            case .invalid(let problems): return problems.joined(separator: "; ")
            case .exists(let name):
                return "A skill named \(name) is already installed here. Remove it first."
            case .write(let message): return "Could not write the skill: \(message)"
            }
        }
    }

    // MARK: - Search

    /// Open search for skills. Queries are plain text; results are filtered to
    /// allowed hosts and then fetched so the UI can show a real description and
    /// hash instead of a guess from a title.
    static func search(_ query: String, limit: Int = 8) async -> (candidates: [Candidate], notes: [String]) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], ["Type a search term."]) }
        let results = (try? await ResearchSearchService()
            .searchWeb("\(trimmed) SKILL.md", limit: limit * 2)) ?? []
        var notes: [String] = []
        if results.isEmpty { notes.append("No web results — check the connection, or paste a skill URL.") }

        var seen = Set<String>()
        var candidates: [Candidate] = []
        for result in results {
            guard let page = URL(string: result.url),
                  let raw = rawURL(for: page),
                  seen.insert(raw.absoluteString).inserted else { continue }
            do {
                candidates.append(try await fetch(rawURL: raw, sourcePage: page.absoluteString))
            } catch {
                // A repository root rarely has SKILL.md at the top: ask the tree
                // API where the skill files actually live and try those.
                let nested = await discoverSkills(in: page)
                if nested.isEmpty {
                    notes.append("Skipped \(page.absoluteString): \(error.localizedDescription)")
                }
                for url in nested {
                    guard seen.insert(url.absoluteString).inserted else { continue }
                    if let candidate = try? await fetch(rawURL: url,
                                                        sourcePage: page.absoluteString) {
                        candidates.append(candidate)
                    }
                    if candidates.count >= limit { break }
                }
            }
            if candidates.count >= limit { break }
        }
        return (candidates, notes)
    }

    // MARK: - URL handling

    /// Map a page URL to the raw SKILL.md it names. Supports a repository root,
    /// a `tree/<ref>/<path>` folder, and a raw URL that already points at a file.
    static func rawURL(for url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), allowedHosts.contains(host) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        if host == "raw.githubusercontent.com" {
            guard parts.last?.lowercased() == "skill.md" else { return nil }
            return url
        }
        // github.com/<owner>/<repo>[/tree/<ref>/<path…>][/blob/<ref>/<path>]
        guard parts.count >= 2 else { return nil }
        let owner = parts[0], repo = parts[1]
        var ref = "HEAD"
        var path: [String] = []
        if parts.count >= 5, parts[2] == "tree" || parts[2] == "blob" {
            ref = parts[3]
            path = Array(parts[4...])
            if parts[2] == "blob" {
                // A blob link names a file. If it is a markdown file, that is the
                // skill; otherwise treat its folder as the skill root.
                guard path.last?.lowercased().hasSuffix(".md") == true else { return nil }
                return URL(string: "https://raw.githubusercontent.com/\(owner)/\(repo)/\(ref)/"
                           + path.joined(separator: "/"))
            }
        } else if parts.count > 2 {
            return nil            // issues, pulls, discussions…
        }
        path.append("SKILL.md")
        return URL(string: "https://raw.githubusercontent.com/\(owner)/\(repo)/\(ref)/"
                   + path.joined(separator: "/"))
    }

    /// Where a repository keeps its SKILL.md files. Unauthenticated GitHub tree
    /// API (60 requests/hour per address), so this only runs when a root fetch
    /// 404s and never more than three files are tried.
    static func discoverSkills(in page: URL, max: Int = 3) async -> [URL] {
        guard let host = page.host?.lowercased(), host == "github.com" else { return [] }
        let parts = page.path.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return [] }        // owner/repo only
        let owner = parts[0].addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parts[0]
        let repo = parts[1].addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parts[1]
        guard let api = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/git/trees/HEAD?recursive=1") else {
            return []
        }
        var request = URLRequest(url: api)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("cowcat.ai-skill-installer", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tree = object["tree"] as? [[String: Any]] else { return [] }
        let paths = tree.compactMap { $0["path"] as? String }
            .filter { $0.lowercased().hasSuffix("skill.md") }
            .sorted { $0.count < $1.count }
        return paths.prefix(max).compactMap {
            URL(string: "https://raw.githubusercontent.com/\(parts[0])/\(parts[1])/HEAD/\($0)")
        }
    }

    // MARK: - Fetch

    /// Parse already-downloaded text into a candidate. Used by the fetcher and by
    /// tests, so validation has one implementation.
    static func fetchText(_ text: String, rawURL: URL,
                          sourcePage: String = "") throws -> Candidate {
        guard let host = rawURL.host?.lowercased(), allowedHosts.contains(host) else {
            throw Failure.unsupportedURL(rawURL.absoluteString)
        }
        // Reject rather than repair: a skill whose bytes we altered is no longer
        // the skill we hashed, and the installer must not rewrite what it fetched.
        guard !text.contains("\u{0}") else {
            throw Failure.invalid(["file contains NUL bytes"])
        }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.utf8.count <= maxSkillBytes else {
            throw Failure.fetch("file is larger than \(maxSkillBytes / 1024) KB")
        }
        let fields = SkillFrontMatter.parse(normalized).fields
        let name = fields["name"] ?? ""
        let description = descriptionValue(in: normalized) ?? fields["description"] ?? ""
        let problems = validate(name: name, description: description, text: normalized)
        guard problems.isEmpty else { throw Failure.invalid(problems) }
        return Candidate(id: rawURL.absoluteString, rawURL: rawURL,
                         sourcePage: sourcePage.isEmpty ? rawURL.absoluteString : sourcePage,
                         name: name, description: description, text: normalized,
                         sha256: SHA256.hash(data: Data(normalized.utf8))
                            .map { String(format: "%02x", $0) }.joined(),
                         secondary: secondaryReferences(in: normalized))
    }

    static func fetch(rawURL: URL, sourcePage: String = "") async throws -> Candidate {
        // https only on the wire: a skill is instructions, so nothing about
        // fetching it should be readable or tamperable in transit.
        guard rawURL.scheme?.lowercased() == "https",
              let host = rawURL.host?.lowercased(), allowedHosts.contains(host) else {
            throw Failure.unsupportedURL(rawURL.absoluteString)
        }
        var request = URLRequest(url: rawURL)
        request.timeoutInterval = 12
        request.setValue("cowcat.ai-skill-installer", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Failure.fetch("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        // A redirect can leave the allowlist (raw.githubusercontent.com hands off
        // to storage hosts). The bytes are just text, but the rule is the rule.
        if let finalHost = http.url?.host?.lowercased(), !allowedHosts.contains(finalHost) {
            throw Failure.unsupportedURL(http.url?.absoluteString ?? rawURL.absoluteString)
        }
        if http.expectedContentLength > 0, http.expectedContentLength > Int64(maxSkillBytes) {
            throw Failure.fetch("file is larger than \(maxSkillBytes / 1024) KB")
        }
        guard data.count <= maxSkillBytes else {
            throw Failure.fetch("file is larger than \(maxSkillBytes / 1024) KB")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw Failure.fetch("not UTF-8 text")
        }
        return try fetchText(text, rawURL: rawURL, sourcePage: sourcePage)
    }

    /// `description:` in the wild is often a YAML block scalar (`>-` / `|`).
    /// The front-matter reader is line-based, so unfold those here rather than
    /// showing a candidate whose description is just ">-".
    static func descriptionValue(in text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let start = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("description:")
        }) else { return nil }
        let raw = lines[start].trimmingCharacters(in: .whitespaces)
            .dropFirst("description:".count)
            .trimmingCharacters(in: .whitespaces)
        if !raw.hasPrefix(">") && !raw.hasPrefix("|") {
            return raw.isEmpty ? nil : raw
        }
        var collected: [String] = []
        let inline = raw.drop(while: { $0 == ">" || $0 == "|" || $0 == "-" })
            .trimmingCharacters(in: .whitespaces)
        if !inline.isEmpty { collected.append(inline) }
        for line in lines[(start + 1)...] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if collected.isEmpty { continue } else { break }
            }
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") { break }
            collected.append(line.trimmingCharacters(in: .whitespaces))
        }
        let joined = collected.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return joined.isEmpty ? nil : joined
    }

    /// Relative files a skill's instructions point at (`scripts/x.py`,
    /// `assets/data.json`). Pure and conservative: only backticked or bare
    /// relative paths with an extension, deduped, capped.
    static func secondaryReferences(in text: String, limit: Int = 12) -> [String] {
        let body = SkillFrontMatter.parse(text).body
        var found: [String] = []
        var seen = Set<String>()
        let tokens = body.split(whereSeparator: { $0.isWhitespace || "`\"'()[]{}<>,".contains($0) })
        for token in tokens {
            var path = String(token)
            while path.hasSuffix(".") || path.hasSuffix(":") || path.hasSuffix(";") {
                path.removeLast()
            }
            guard path.contains("/"), !path.hasPrefix("/"), !path.hasPrefix("http"),
                  !path.contains("://"), !path.contains("..") else { continue }
            let ext = (path as NSString).pathExtension.lowercased()
            guard !ext.isEmpty, ext != "md" else { continue }
            guard seen.insert(path).inserted else { continue }
            found.append(path)
            if found.count >= limit { break }
        }
        return found.sorted()
    }

    // MARK: - Validation

    /// Pure checks. Deliberately strict: a skill name becomes a directory name.
    static func validate(name: String, description: String, text: String) -> [String] {
        var problems: [String] = []
        if name.isEmpty { problems.append("missing frontmatter name") }
        if name.count > maxNameLength { problems.append("name is longer than \(maxNameLength)") }
        // No regex literal here: `*/` inside one closes a block comment as far
        // as the parser is concerned. A plain predicate reads better anyway.
        let kebabOK = !name.isEmpty
            && name.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" }
            && !name.hasPrefix("-") && !name.hasSuffix("-") && !name.contains("--")
        if !name.isEmpty, !kebabOK {
            problems.append("name must be lowercase words joined by hyphens")
        }
        if description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            problems.append("missing frontmatter description")
        }
        if description.count > 300 { problems.append("description is longer than 300 characters") }
        let body = SkillFrontMatter.parse(text).body
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { problems.append("empty skill body") }
        if body.utf8.count > maxBodyBytes {
            problems.append("body is larger than \(maxBodyBytes / 1024) KB")
        }
        if text.contains("\u{0}") { problems.append("file contains NUL bytes") }
        return problems
    }

    // MARK: - Install

    /// Writes one skill into `skillsRoot/<name>/SKILL.md` and records where it
    /// came from. Refuses to overwrite an existing folder unless asked.
    @discardableResult
    static func install(_ candidate: Candidate,
                        into skillsRoot: URL,
                        replace: Bool = false) throws -> URL {
        let problems = validate(name: candidate.name,
                                description: candidate.description,
                                text: candidate.text)
        guard problems.isEmpty else { throw Failure.invalid(problems) }

        // LM Studio's folders are read as a courtesy. Nothing is written there,
        // not even a new skill with a friendly name.
        let target = skillsRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let courtesy = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio", isDirectory: true).path
        guard !target.hasPrefix(courtesy + "/"), target != courtesy else {
            throw Failure.write("refusing to write inside LM Studio's own folders")
        }

        let folder = skillsRoot.appendingPathComponent(candidate.name, isDirectory: true)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: folder.path) && !replace {
            throw Failure.exists(candidate.name)
        }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try candidate.text.write(to: folder.appendingPathComponent("SKILL.md"),
                                     atomically: true, encoding: .utf8)
            recordProvenance(candidate, in: skillsRoot)
            return folder
        } catch {
            throw Failure.write(error.localizedDescription)
        }
    }

    private static func recordProvenance(_ candidate: Candidate, in skillsRoot: URL) {
        let url = skillsRoot.appendingPathComponent(provenanceFile)
        var store: [String: Any] = (try? Data(contentsOf: url))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        if store["skills"] == nil { store = ["version": 1, "skills": [:]] }
        var skills = store["skills"] as? [String: Any] ?? [:]
        skills[candidate.name] = ["url": candidate.rawURL.absoluteString,
                                  "sha256": candidate.sha256,
                                  "installedAt": ISO8601DateFormatter().string(from: Date())]
        store["skills"] = skills
        if let data = try? JSONSerialization.data(withJSONObject: store, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// name → provenance for everything installed through this code path.
    static func provenance(at skillsRoot: URL) -> [String: [String: String]] {
        let url = skillsRoot.appendingPathComponent(provenanceFile)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let skills = object["skills"] as? [String: Any] else { return [:] }
        var out: [String: [String: String]] = [:]
        for (name, value) in skills {
            out[name] = (value as? [String: Any])?.compactMapValues { $0 as? String }
        }
        return out
    }
}
