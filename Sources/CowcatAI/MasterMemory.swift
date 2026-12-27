import Darwin
import Foundation

/// Master memory: the one store shared by every workspace on this machine.
///
/// All memory lives under `~/Documents/Master-Memory`: master notes and
/// `MEMORY.md` directly at the root, each workspace's private store in a folder
/// under `workspaces/` (see `MemoryAccess`).
///
/// The app exposes master memory to primary agents two ways - a bounded index in
/// the context prefix (see `AgentContext.build`) and the `memory_*` tools.
/// Writes follow the store's own rules: one file per fact, frontmatter, an index
/// pointer, the index caps, no unencrypted PII, and the poll-gated operations
/// (promotion, deletion) are refused rather than guessed.
enum MasterMemory {
    static let folderName = "Master-Memory"
    static let indexName = "MEMORY.md"
    static let validTypes: Set<String> = ["user", "feedback", "project", "reference"]
    static let validScopes: Set<String> = ["global", "repo"]
    static let noteByteLimit = 12_000
    static let descriptionByteLimit = 320
    static let softIndexLines = 150
    static let softIndexBytes = 20_000
    static let hardIndexLines = 200
    static let hardIndexBytes = 25_000

    enum MemoryError: LocalizedError {
        case missingStore
        case badSlug(String)
        case badType(String)
        case badDescription
        case descriptionTooLong(Int)
        case emptyBody
        case tooLarge(Int)
        case exists(String)
        case indexFull(String)
        case refused(String)
        case piiDetected(String)

        var errorDescription: String? {
            switch self {
            case .missingStore:
                return "master memory is not installed at \(root.path)"
            case .badSlug(let s):
                return "invalid name '\(s)': use kebab-case (a-z, 0-9, hyphen), at most 60 characters (no .md suffix)"
            case .badType(let t):
                return "invalid type '\(t)': use user, feedback, project or reference"
            case .badDescription:
                return "description must be one non-empty line"
            case .descriptionTooLong(let n):
                return "description is \(n) bytes; keep the index hook under \(descriptionByteLimit) bytes"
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
            case .piiDetected(let kinds):
                return "refusing to store unencrypted PII (\(kinds)). Memory is synced and "
                    + "injected into prompts: store a pointer or an encrypted form instead "
                    + "(see memory-rules)."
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

    /// Canonical note name: trimmed, lowercased, and without a trailing
    /// filename extension. Models naturally pass the note's filename
    /// (`my-note.md`); the `.md` is storage detail, not part of the slug, so
    /// strip it instead of refusing the call for a cosmetic suffix.
    static func normalizedSlug(_ raw: String) -> String {
        var slug = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if slug.hasSuffix(".md") { slug = String(slug.dropLast(3)) }
        return slug
    }

    static func indexText(limit: Int = hardIndexBytes, in store: URL? = nil) -> String? {
        let root = store ?? Self.root
        let url = root.appendingPathComponent(indexName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return byteLimited(text, limit: limit)
    }

    /// Whether a promote source may be read: this workspace's own store only
    /// (under the memory root's `workspaces/`), never another store.
    static func promoteSourceAllowed(_ sourceDir: URL, workspace: URL? = nil) -> Bool {
        let ownStore = MemoryAccess.workspaceStoreURL(workspace).resolvingSymlinksInPath()
        let candidate = sourceDir.standardizedFileURL.resolvingSymlinksInPath()
        return candidate.path == ownStore.path
            || candidate.path.hasPrefix(ownStore.path + "/")
    }

    /// Serialises index read-modify-write cycles inside this process and, via
    /// an advisory file lock, across app instances sharing Master-Memory.
    private static let indexLock = NSLock()

    private static func withIndexTransaction<T>(_ body: () throws -> T) rethrows -> T {
        indexLock.lock()
        defer { indexLock.unlock() }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lockPath = root.appendingPathComponent(".index.lock").path
        if !FileManager.default.fileExists(atPath: lockPath) {
            _ = FileManager.default.createFile(
                atPath: lockPath, contents: nil,
                attributes: [.posixPermissions: 0o600])
        }
        let fd = Darwin.open(lockPath, O_RDWR)
        if fd >= 0 {
            var fileLock = Darwin.flock()
            fileLock.l_type = Int16(F_WRLCK)
            fileLock.l_whence = Int16(SEEK_SET)
            fileLock.l_start = 0
            fileLock.l_len = 0
            if Darwin.fcntl(fd, F_SETLKW, &fileLock) == 0 {
                defer {
                    fileLock.l_type = Int16(F_UNLCK)
                    _ = Darwin.fcntl(fd, F_SETLK, &fileLock)
                    _ = Darwin.close(fd)
                }
                return try body()
            }
            _ = Darwin.close(fd)
        }
        return try body()
    }

    static func noteURL(_ slug: String) -> URL {
        root.appendingPathComponent(slug + ".md")
    }

    /// Every note as (slug, description, type), read from frontmatter.
    static func notes(in store: URL? = nil) -> [(slug: String, description: String, type: String)] {
        let root = store ?? Self.root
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

    static func search(_ query: String, limit: Int = 8,
                       in store: URL? = nil) -> [(slug: String, description: String)] {
        let root = store ?? Self.root
        let needle = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var hits: [(String, String)] = []
        for note in notes(in: root) {
            let slugHit = note.slug.contains(needle.replacingOccurrences(of: " ", with: "-"))
                || note.slug.contains(needle)
            var bodyHit = false
            let url = root.appendingPathComponent(note.slug + ".md")
            // A stray oversized file in the store must not be loaded whole just
            // to search it; slugs and descriptions still match.
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber
            // Only read when the size is known and sane: unknown metadata is
            // not a licence to load the file.
            if let bytes = size?.intValue, bytes <= 1_048_576,
               let text = try? String(contentsOf: url, encoding: .utf8) {
                bodyHit = text.lowercased().contains(needle)
            }
            if slugHit || note.description.lowercased().contains(needle) || bodyHit {
                hits.append((note.slug, note.description))
            }
            if hits.count >= limit { break }
        }
        return hits
    }

    static func read(_ rawSlug: String, in store: URL? = nil,
                     limit: Int = 64_000) throws -> String {
        let root = store ?? Self.root
        let slug = normalizedSlug(rawSlug)
        guard slugIsValid(slug) else { throw MemoryError.badSlug(rawSlug) }
        let url = root.appendingPathComponent(slug + ".md")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw MemoryError.refused("no note named '\(slug)' in \(root.path)")
        }
        return byteLimited(text, limit: limit)
    }

    /// Create a note (or replace one with `replace`) and add its index pointer.
    @discardableResult
    static func write(slug: String, type: String, description: String, body: String,
                      scope: String? = nil, replace: Bool = false,
                      in store: URL? = nil) throws -> String {
        let root = store ?? Self.root
        let slug = normalizedSlug(slug)
        guard slug != "memory" else {
            throw MemoryError.refused("'memory' is the index file, not a note name")
        }
        guard slugIsValid(slug) else { throw MemoryError.badSlug(slug) }
        guard validTypes.contains(type) else { throw MemoryError.badType(type) }
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !desc.isEmpty, !desc.contains("\n") else { throw MemoryError.badDescription }
        guard desc.utf8.count <= descriptionByteLimit else {
            throw MemoryError.descriptionTooLong(desc.utf8.count)
        }
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty else { throw MemoryError.emptyBody }
        let size = cleanBody.utf8.count
        guard size <= noteByteLimit else { throw MemoryError.tooLarge(size) }
        let pii = piiFindings(in: desc + "\n" + cleanBody)
        guard pii.isEmpty else { throw MemoryError.piiDetected(pii.joined(separator: ", ")) }
        if let scope, !validScopes.contains(scope) {
            throw MemoryError.refused("invalid scope '\(scope)': use global or repo")
        }
        let url = root.appendingPathComponent(slug + ".md")
        let fm = FileManager.default
        // Lock before the existence check: two concurrent creates with
        // replace=false must not both pass it and overwrite each other.
        return try withIndexTransaction {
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
        // Still inside the same lock: the index is a read-modify-write cycle,
        // so note and pointer are written as one step.
        let (newIndex, warning) = try indexWithPointer(slug: slug, description: desc,
                                                       type: type, existing: exists,
                                                       in: root)
        try atomicWrite(Data(text.utf8), to: url)
        try atomicWrite(Data(newIndex.utf8), to: root.appendingPathComponent(indexName))
        var message = "wrote \(url.path) and updated the index"
        if let warning { message += "\nNOTE: \(warning)" }
        return message
        }
    }

    // MARK: - PII guard

    /// The mandate: no unencrypted PII is ever stored in any memory store.
    /// High-confidence personal data and credential shapes are refused at write
    /// time, and `validate` reports them in existing notes. A match reports the
    /// category only, never the value, so the refusal cannot leak it.
    static let piiRule = """
        No unencrypted PII is ever stored. Names, email addresses, phone numbers,
        postal addresses, government or financial IDs, private keys and API keys
        stay out of every note; record a pointer or an encrypted form instead.
        """

    static func piiFindings(in text: String) -> [String] {
        var found: [String] = []
        if containsEmailAddress(text) { found.append("email address") }
        if matchesPattern(text, #"\b\d{3}-\d{2}-\d{4}\b"#) { found.append("government ID") }
        if containsPhoneNumber(text) { found.append("phone number") }
        if containsPaymentCard(text) { found.append("payment card number") }
        if matchesPattern(text, #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#) {
            found.append("private key")
        }
        if containsAPIKey(text) { found.append("API key") }
        if containsPostalAddress(text) { found.append("postal address") }
        if containsLabeledName(text) { found.append("name") }
        return found
    }

    /// High-confidence street addresses. Free-form address detection cannot be
    /// exhaustive; this catches the common numbered-street form and the model
    /// rules forbid every other form. Whitespace stays on one line so a date
    /// or count ending one line cannot pair with a word like Drive on the next.
    private static func containsPostalAddress(_ text: String) -> Bool {
        let pattern = #"\b\d{1,6}[ \t]+(?:[A-Za-z0-9.'-]+[ \t]+){0,5}(?:Street|St|Road|Rd|Avenue|Ave|Boulevard|Blvd|Lane|Ln|Drive|Dr|Court|Ct|Terrace|Way)\b"#
        return matchesPattern(text, pattern)
    }

    /// Names cannot be detected generically without false positives, so this
    /// guards explicit personal-name labels; the prompt carries the full rule.
    /// `user name` is deliberately not a label: it is a common field name in
    /// technical notes (`user name: root`) and would flag benign prose.
    private static func containsLabeledName(_ text: String) -> Bool {
        let pattern = #"(?i)\b(?:(?:full|real|legal|first|last|customer) name\s*[:=]\s*|my name is\s+)[A-Z][a-z]+(?:\s+[A-Z][a-z]+)?"#
        return matchesPattern(text, pattern)
    }

    private static func matchesPattern(_ text: String, _ pattern: String) -> Bool {
        guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return false }
        return rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Emails only: scp-style remotes (`git@github.com:org/repo`) and
    /// user@host.local/lan addresses are machine references, not email.
    private static func containsEmailAddress(_ text: String) -> Bool {
        let pattern = #"[A-Za-z0-9._%+-]+@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+"#
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return false }
        let ns = text as NSString
        for match in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let address = ns.substring(with: match.range)
            let end = match.range.location + match.range.length
            if end < ns.length, ns.character(at: end) == 58 { continue } // ':'
            guard let domain = address.split(separator: "@").last?.lowercased() else { continue }
            let machineSuffixes = [".local", ".lan", ".internal", ".home", ".arpa"]
            if machineSuffixes.contains(where: { domain.hasSuffix($0) }) { continue }
            // Require an alphabetic TLD of at least two characters.
            guard let tld = domain.split(separator: ".").last,
                  tld.count >= 2, tld.allSatisfy({ $0.isLetter }) else { continue }
            return true
        }
        return false
    }

    private static func containsPhoneNumber(_ text: String) -> Bool {
        let pattern = #"(?<![\w.-])(?:\+?1[ \t.-]?)?(?:\(\d{3}\)|\d{3})[ \t.-]\d{3}[ \t.-]\d{4}(?![\w.-])"#
        return matchesPattern(text, pattern)
    }

    /// Card-number candidates (13–19 digits, optionally spaced or dashed) are
    /// confirmed with the Luhn check so long IDs and hashes are not refused.
    private static func containsPaymentCard(_ text: String) -> Bool {
        let pattern = #"(?<![\d-])(?:\d[ -]?){13,19}(?![\d-])"#
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return false }
        let ns = text as NSString
        for match in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let digits = ns.substring(with: match.range).unicodeScalars
                .filter { CharacterSet.decimalDigits.contains($0) }
                .compactMap { Int(String($0)) }
            guard (13...19).contains(digits.count), luhnValid(digits) else { continue }
            return true
        }
        return false
    }

    private static func luhnValid(_ digits: [Int]) -> Bool {
        var sum = 0
        for (offset, digit) in digits.reversed().enumerated() {
            if offset % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum > 0 && sum % 10 == 0
    }

    private static func containsAPIKey(_ text: String) -> Bool {
        let patterns = [
            #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
            #"\bsk-[A-Za-z0-9_-]{20,}"#,
            #"\bAIza[0-9A-Za-z_-]{30,}"#,
            #"\bAKIA[0-9A-Z]{16}\b"#,
            #"\bxox[baprs]-[A-Za-z0-9-]{10,}"#,
        ]
        return patterns.contains { matchesPattern(text, $0) }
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
                                 existing: Bool, in store: URL? = nil) throws -> (String, String?) {
        let root = store ?? Self.root
        let indexURL = root.appendingPathComponent(indexName)
        let current = (try? String(contentsOf: indexURL, encoding: .utf8)) ?? seedIndex()
        let hasPointer = current.contains("](" + slug + ".md)")
        // A pointer already in the index is authoritative: a missing note file
        // must not append a second, duplicate pointer for the same slug. Its
        // hook and description still follow a replaced note, or the index would
        // keep advertising the old text forever.
        var base = current
        if hasPointer {
            let pointer = "- [\(indexHook(description, fallback: slug))](\(slug).md) — \(description)"
            var lines = base.split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            var changed = false
            var wrongSection = false
            if let index = lines.firstIndex(where: { $0.contains("](\(slug).md)") }) {
                var section = ""
                var cursor = index - 1
                while cursor >= 0 {
                    if lines[cursor].hasPrefix("## ") { section = lines[cursor]; break }
                    cursor -= 1
                }
                if section != "## \(type)" {
                    // The note changed type: drop the stale line so it can be
                    // inserted again under its new heading.
                    lines.remove(at: index)
                    wrongSection = true
                } else if lines[index] != pointer {
                    lines[index] = pointer
                    changed = true
                }
            }
            if !wrongSection {
                let updated = changed ? lines.joined(separator: "\n") : base
                return (updated, softCapWarning(for: updated))
            }
            base = lines.joined(separator: "\n")
        }
        // A note written outside the app may have no pointer: fall through and
        // repair it (the same insertion path handles both cases).
        let heading = "## \(type)"
        var lines = base.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let pointer = "- [\(indexHook(description, fallback: slug))](\(slug).md) — \(description)"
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
        return (candidate, softCapWarning(for: candidate))
    }


    /// The skill's index guard: past the soft caps you proceed but say so; past
    /// the hard caps you compact first. This returns the soft-cap sentence.
    static func softCapWarning(for index: String) -> String? {
        let lines = index.split(separator: "\n", omittingEmptySubsequences: false).count
        let bytes = index.utf8.count
        if lines > softIndexLines || bytes > softIndexBytes {
            return "the memory index is getting long (\(lines) lines, \(bytes) bytes; soft caps "
                + "\(softIndexLines)/\(softIndexBytes)). Run memory_compact for what to merge or archive."
        }
        return nil
    }

    /// A brand-new store (a workspace on first write) starts with a valid index.
    static func seedIndex() -> String {
        "# Memory Index\n\n> Pointers only. The content lives in the linked files.\n\n## feedback\n\n## project\n\n## reference\n"
    }

    /// A short hook for an index line, from the description's first clause.
    static func indexHook(_ description: String, fallback: String) -> String {
        let firstClause = description.split(separator: ";").first.map(String.init) ?? description
        let cut = firstClause.split(separator: ",").first.map(String.init) ?? firstClause
        let trimmed = cut.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        if trimmed.utf8.count <= 60 { return trimmed }
        // Inline truncation only. The hook is rendered inside a Markdown link
        // (`- [hook](slug.md)`), so cutToBudget's newline and bracketed notice
        // would break the pointer syntax it is supposed to write.
        var clipped = ""
        for character in trimmed {
            if (clipped + String(character)).utf8.count > 60 { break }
            clipped.append(character)
        }
        return clipped.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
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
    // MARK: - Curation (independent implementation of the memory discipline)

    static var archiveURL: URL { root.appendingPathComponent("archive", isDirectory: true) }
    static var pollsURL: URL { root.appendingPathComponent("polls", isDirectory: true) }

    /// `review: YYYY-MM-DD` marks a note whose facts can go stale.
    static func reviewDate(_ front: [String: String]) -> Date? {
        guard let raw = front["review"] else { return nil }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withFullDate]
        return fmt.date(from: raw)
    }

    static func dueNotes(asOf today: Date = Date()) -> [(slug: String, due: String)] {
        var out: [(String, String)] = []
        for note in notes() {
            guard let text = try? String(contentsOf: noteURL(note.slug), encoding: .utf8),
                  let due = reviewDate(frontMatter(text)), due <= today else { continue }
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withFullDate]
            out.append((note.slug, fmt.string(from: due)))
        }
        return out.sorted { $0.1 < $1.1 }
    }

    /// A lint pass over the store: frontmatter, pointers, links, sizes, caps.
    static func validate() -> [String] {
        var findings: [String] = []
        let fm = FileManager.default
        let index = (try? String(contentsOf: indexURL, encoding: .utf8)) ?? ""
        let pointers = Set(indexMatches(index))
        let files = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                 options: [.skipsHiddenFiles])) ?? []
        var slugs: Set<String> = []
        var descriptions: [String: String] = [:]
        for url in files where url.pathExtension == "md" && url.lastPathComponent != indexName {
            let slug = url.deletingPathExtension().lastPathComponent
            slugs.insert(slug)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                findings.append("\(slug): unreadable"); continue
            }
            let front = frontMatter(text)
            if front["name"] != slug { findings.append("\(slug): frontmatter name does not match the file") }
            if !validTypes.contains(front["type"] ?? "") { findings.append("\(slug): type '\(front["type"] ?? "")'") }
            let desc = front["description"] ?? ""
            if desc.isEmpty { findings.append("\(slug): empty description") }
            if desc.utf8.count > descriptionByteLimit { findings.append("\(slug): description over \(descriptionByteLimit) bytes") }
            if let dup = descriptions[desc.lowercased()] {
                findings.append("\(slug): same description as \(dup) (merge them)")
            } else if !desc.isEmpty {
                descriptions[desc.lowercased()] = slug
            }
            for key in ["created", "updated"] where front[key] == nil {
                findings.append("\(slug): missing \(key)")
            }
            let isRunbook = front["type"] == "reference" && front["review"] != nil
            if text.utf8.count > noteByteLimit && !isRunbook {
                findings.append("\(slug): \(text.utf8.count) bytes, over the \(noteByteLimit) note limit (split it)")
            }
            let pii = piiFindings(in: text)
            if !pii.isEmpty {
                findings.append("\(slug): unencrypted PII (\(pii.joined(separator: ", ")))")
            }
            if !pointers.contains(slug) { findings.append("\(slug): no index pointer") }
        }
        for pointer in pointers where !slugs.contains(pointer) {
            findings.append("\(pointer): index points at a missing note")
        }
        for link in danglingLinks() {
            // A link to a note that does not exist yet is allowed by the
            // discipline; report it as information, not as a defect.
            findings.append("note: \(link.note) references [[\(link.target)]], which has no note yet")
        }
        let indexPII = piiFindings(in: index)
        if !indexPII.isEmpty {
            findings.append("\(indexName): unencrypted PII (\(indexPII.joined(separator: ", ")))")
        }
        // Polls and the archive are memory stores too; user-controlled text
        // there is guarded on write and linted like notes.
        for (label, dir) in [("archive", archiveURL), ("polls", pollsURL)] {
            let aux = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles])) ?? []
            for url in aux where url.pathExtension == "md" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let found = piiFindings(in: text)
                if !found.isEmpty {
                    findings.append("\(label)/\(url.lastPathComponent): unencrypted PII (\(found.joined(separator: ", ")))")
                }
            }
        }
        let lines = index.split(separator: "\n", omittingEmptySubsequences: false).count
        let bytes = index.utf8.count
        if lines > hardIndexLines || bytes > hardIndexBytes {
            findings.append("index is over the hard cap (\(lines) lines, \(bytes) bytes)")
        } else if let warning = softCapWarning(for: index) {
            findings.append(warning)
        }
        return findings
    }

    static func indexMatches(_ index: String) -> [String] {
        let pattern = #"\]\(([a-z0-9-]+)\.md\)"#
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(index.startIndex..., in: index)
        return rx.matches(in: index, range: range).compactMap { match in
            Range(match.range(at: 1), in: index).map { String(index[$0]) }
        }
    }

    static func danglingLinks() -> [(note: String, target: String)] {
        var out: [(String, String)] = []
        for note in notes() {
            guard let text = try? String(contentsOf: noteURL(note.slug), encoding: .utf8) else { continue }
            guard let rx = try? NSRegularExpression(pattern: #"\[\[([A-Za-z0-9_/-]+)\]\]"#) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in rx.matches(in: text, range: range) {
                guard let r = Range(match.range(at: 1), in: text) else { continue }
                let target = String(text[r])
                let path = root.appendingPathComponent(target + ".md")
                let archived = archiveURL.appendingPathComponent(target + ".md")
                if !FileManager.default.fileExists(atPath: path.path),
                   !FileManager.default.fileExists(atPath: archived.path) {
                    out.append((note.slug, target))
                }
            }
        }
        return out
    }

    /// What compaction would do, without touching anything.
    static func compactReport(asOf today: Date = Date()) -> String {
        let index = (try? String(contentsOf: indexURL, encoding: .utf8)) ?? ""
        var lines: [String] = []
        let longLines = index.split(separator: "\n").filter { line in
            let prose = line.replacingOccurrences(of: #"\]\([^)]*\)"#, with: "",
                                                  options: .regularExpression)
                .replacingOccurrences(of: "\\[\\[[^\\]]*\\]\\]", with: "",
                                       options: .regularExpression)
            return prose.utf8.count > 200
        }
        if !longLines.isEmpty {
            lines.append("\(longLines.count) index line(s) carry prose over 200 bytes: move it into the note")
        }
        let findings = validate().filter { $0.contains("same description") || $0.contains("no index pointer")
            || $0.contains("over the") || $0.contains("points at a missing note") }
        lines.append(contentsOf: findings)
        let stale = notes().filter { note in
            guard let text = try? String(contentsOf: noteURL(note.slug), encoding: .utf8),
                  let updated = frontMatter(text)["updated"] else { return false }
            let fmt = ISO8601DateFormatter(); fmt.formatOptions = [.withFullDate]
            guard let date = fmt.date(from: updated) else { return false }
            return today.timeIntervalSince(date) > 90 * 86_400
        }
        if !stale.isEmpty {
            lines.append("\(stale.count) note(s) untouched for 90+ days: " + stale.map(\.slug).joined(separator: ", "))
        }
        if lines.isEmpty { return "nothing to compact: no duplicate descriptions, orphans, oversized notes or stale entries" }
        return lines.joined(separator: "\n")
    }

    /// Move a note to archive/, drop its pointer, repoint inbound links, record it.
    static func archive(slug: String, reason: String) throws -> String {
        guard isInstalled else { throw MemoryError.missingStore }
        guard slugIsValid(slug) else { throw MemoryError.badSlug(slug) }
        let cleanReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanReason.isEmpty, !cleanReason.contains("\n") else {
            throw MemoryError.refused("archive reason must be one non-empty line")
        }
        let reasonPII = piiFindings(in: cleanReason)
        guard reasonPII.isEmpty else {
            throw MemoryError.piiDetected(reasonPII.joined(separator: ", "))
        }
        return try withIndexTransaction {
            let source = noteURL(slug)
            let fm = FileManager.default
            guard fm.fileExists(atPath: source.path) else {
                throw MemoryError.refused("no note named '\(slug)'")
        }
        try fm.createDirectory(at: archiveURL, withIntermediateDirectories: true)
        let dest = archiveURL.appendingPathComponent(slug + ".md")
        if fm.fileExists(atPath: dest.path) {
            throw MemoryError.refused("archive already holds '\(slug)'")
        }
        try fm.moveItem(at: source, to: dest)
        // index pointer out (same read-modify-write cycle as write/delete)
        if let index = try? String(contentsOf: indexURL, encoding: .utf8) {
            let kept = index.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.contains("](\(slug).md)") }
                .joined(separator: "\n")
            try atomicWrite(Data(kept.utf8), to: indexURL)
        }
        // inbound [[links]] keep working
        var repointed = 0
        for note in notes() {
            guard let text = try? String(contentsOf: noteURL(note.slug), encoding: .utf8),
                  text.contains("[[\(slug)]]") else { continue }
            let updated = text.replacingOccurrences(of: "[[\(slug)]]", with: "[[archive/\(slug)]]")
            try? atomicWrite(Data(updated.utf8), to: noteURL(note.slug))
            repointed += 1
        }
        let record = archiveURL.appendingPathComponent("ARCHIVE.md")
        let stamp = ISO8601DateFormatter().string(from: Date()).prefix(10)
        var log = (try? String(contentsOf: record, encoding: .utf8))
            ?? "# Archive\n\nRetired notes, kept but out of the index.\n"
        if !log.hasSuffix("\n") { log += "\n" }
        log += "- \(slug) — \(cleanReason) — \(stamp)\n"
        try atomicWrite(Data(log.utf8), to: record)
        return "archived \(slug); pointer removed, \(repointed) inbound link(s) repointed"
        }
    }

    /// A written ballot for a poll-gated change (deletion, promotion).
    /// A ballot approves a slug only on its own line. A substring match would
    /// let a ballot for `master-config` approve `config`.
    static func ballotApproves(_ text: String, slug: String, action: String) -> Bool {
        let lines = text.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        // Match the exact action line, never a substring in topic/body text.
        guard lines.contains("Action: \(action)") else { return false }
        // A fresh poll writes unchecked `- [ ]` lines. Only an explicit checked
        // `[x]`/`[X]` ballot authorizes promotion or deletion.
        return lines.contains("- [x] \(slug) — approve")
            || lines.contains("- [X] \(slug) — approve")
    }

    static func pollIDIsValid(_ pollID: String) -> Bool {
        guard !pollID.isEmpty, pollID.count <= 140 else { return false }
        return pollID.range(of: #"^[a-z0-9][a-z0-9-]*\Z"#,
                            options: .regularExpression) != nil
    }

    private static func ballotURL(_ pollID: String) throws -> URL {
        guard pollIDIsValid(pollID) else {
            throw MemoryError.refused("invalid poll '\(pollID)'")
        }
        return pollsURL.appendingPathComponent(pollID + ".md")
    }

    static func poll(topic: String, action: String, slugs: [String]) throws -> URL {
        let cleanTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTopic.isEmpty, cleanTopic.count <= 120,
              !cleanTopic.contains("\n"), !cleanTopic.contains("\r") else {
            throw MemoryError.refused("poll topic must be one non-empty line under 120 characters")
        }
        guard action == "delete" || action == "promote" else {
            throw MemoryError.refused("poll action must be delete or promote")
        }
        guard !slugs.isEmpty, slugs.allSatisfy(slugIsValid) else {
            throw MemoryError.refused("poll names must be valid note slugs")
        }
        let pii = piiFindings(in: cleanTopic)
        guard pii.isEmpty else {
            throw MemoryError.piiDetected(pii.joined(separator: ", "))
        }
        let fm = FileManager.default
        try fm.createDirectory(at: pollsURL, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let safe = cleanTopic.lowercased().replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let url = pollsURL.appendingPathComponent(
            "\(stamp)-\(safe.isEmpty ? "poll" : safe)-\(suffix).md")
        var body = "# Poll \(stamp): \(cleanTopic)\n\nAction: \(action)\n\n"
        for slug in slugs {
            body += "- [ ] \(slug) — approve\n- [ ] \(slug) — reject\n"
        }
        body += "\nUnresolved items stay where they are. Silence is not approval.\n"
        try atomicWrite(Data(body.utf8), to: url)
        return url
    }

    /// Promotion is poll-gated too: copy (never move) a workspace note into
    /// master once a ballot approves it, rewriting nothing but the note's body.
    static func promote(slug: String, from sourceStore: String, poll pollID: String,
                        workspace: URL? = nil) throws -> String {
        guard slugIsValid(slug) else { throw MemoryError.badSlug(slug) }
        let ballot = try ballotURL(pollID)
        guard let text = try? String(contentsOf: ballot, encoding: .utf8) else {
            throw MemoryError.refused("no poll '\(pollID)'; run memory_poll first")
        }
        guard ballotApproves(text, slug: slug, action: "promote") else {
            throw MemoryError.refused("poll '\(pollID)' does not approve promoting '\(slug)'")
        }
        let sourceDir = URL(fileURLWithPath: sourceStore, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        // Promote is not a way to copy an arbitrary file into memory: the source
        // must be this workspace (or a store inside it).
        guard promoteSourceAllowed(sourceDir, workspace: workspace) else {
            throw MemoryError.refused("promote source '\(sourceStore)' is outside this workspace")
        }
        let note = sourceDir.appendingPathComponent(slug + ".md")
        guard let raw = try? String(contentsOf: note, encoding: .utf8) else {
            throw MemoryError.refused("no note '\(slug).md' in \(sourceStore)")
        }
        let front = frontMatter(raw)
        guard let type = front["type"], validTypes.contains(type) else {
            throw MemoryError.badType(front["type"] ?? "")
        }
        guard let description = front["description"], !description.isEmpty else {
            throw MemoryError.badDescription
        }
        // body = everything after the closing frontmatter fence
        let parts = raw.components(separatedBy: "\n---")
        let body = parts.count > 1
            ? parts.dropFirst().joined(separator: "\n---").trimmingCharacters(in: .whitespacesAndNewlines)
            : raw
        let path = try write(slug: slug, type: type, description: description, body: body,
                             scope: front["scope"], replace: false)
        return "promoted \(slug) from \(sourceStore) under poll \(pollID) to \(path)"
    }

    /// Deletion is poll-gated: it needs a ballot that names the note.
    static func delete(slug: String, poll pollID: String) throws -> String {
        guard slugIsValid(slug) else { throw MemoryError.badSlug(slug) }
        let ballot = try ballotURL(pollID)
        guard let text = try? String(contentsOf: ballot, encoding: .utf8) else {
            throw MemoryError.refused("no poll '\(pollID)'; run memory_poll first")
        }
        guard ballotApproves(text, slug: slug, action: "delete") else {
            throw MemoryError.refused("poll '\(pollID)' does not approve deleting '\(slug)'")
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: noteURL(slug).path) else {
            throw MemoryError.refused("no note named '\(slug)'")
        }
        return try withIndexTransaction {
            try fm.removeItem(at: noteURL(slug))
            if let index = try? String(contentsOf: indexURL, encoding: .utf8) {
                let kept = index.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.contains("](\(slug).md)") }
                    .joined(separator: "\n")
                try atomicWrite(Data(kept.utf8), to: indexURL)
        }
        return "deleted \(slug) under poll \(pollID)"
        }
    }

}


/// Tool surface: what a primary agent may call. Names are stable because the
/// model sees them; behaviour matches `MasterMemory` above.
enum MasterMemoryTools {
    static let names: Set<String> = ["memory_index", "memory_search", "memory_read", "memory_write",
                                     "memory_validate", "memory_due", "memory_compact",
                                     "memory_archive", "memory_poll", "memory_delete", "memory_promote"]

    static func handles(_ name: String) -> Bool { names.contains(name) }

    static var specs: [[String: Any]] {
        [
            ["type": "function", "function": [
                "name": "memory_index",
                "description": "Workspace index, plus master's when allowed. scope=workspace|master pins one store (master needs the grant).",
                "parameters": ["type": "object", "properties": [
                    "scope": ["type": "string", "description": "workspace (default) or master"]],
                    "required": []]]],
            ["type": "function", "function": [
                "name": "memory_search",
                "description": "Search notes by name, description, or body (workspace, plus master when allowed).",
                "parameters": ["type": "object", "properties": [
                    "query": ["type": "string", "description": "words to find"],
                    "limit": ["type": "integer", "description": "max notes (default 8)"],
                    "scope": ["type": "string", "description": "workspace (default) or master"]],
                    "required": ["query"]]]],
            ["type": "function", "function": [
                "name": "memory_read",
                "description": "Read a note by slug (.md omitted); falls back to master when allowed. mode=digest (default: 600-char head + size), full, or path.",
                "parameters": ["type": "object", "properties": [
                    "name": ["type": "string", "description": "note slug, e.g. delegation-cost-policy"],
                    "scope": ["type": "string", "description": "workspace (default) or master"],
                    "mode": ["type": "string", "enum": ["digest", "full", "path"],
                             "description": "digest (default): head + size; full: whole note; path: file path only."]],
                    "required": ["name"]]]],
            ["type": "function", "function": [
                "name": "memory_write",
                "description": "Write one durable fact per note (frontmatter and index pointer added). scope=master writes the shared root and needs this workspace's grant. No unencrypted PII. Promotion and deletion are poll-gated.",
                "parameters": ["type": "object", "properties": [
                    "name": ["type": "string", "description": "kebab-case slug, <=60 chars"],
                    "type": ["type": "string", "description": "user | feedback | project | reference"],
                    "description": ["type": "string", "description": "one line that makes future you open it"],
                    "body": ["type": "string", "description": "the fact, plain prose"],
                    "note_scope": ["type": "string", "description": "frontmatter label: global|repo (store is chosen by scope)"],
                    "replace": ["type": "boolean", "description": "true to update an existing note"],
                    "scope": ["type": "string", "description": "workspace (default) or master (approval required)"]],
                    "required": ["name", "type", "description", "body"]]]],
            ["type": "function", "function": [
                "name": "memory_validate",
                "description": "Lint master memory: frontmatter, duplicate descriptions, missing/dangling pointers, size/index caps, [[links]], PII. Needs master grant.",
                "parameters": ["type": "object", "properties": [:], "required": []]]],
            ["type": "function", "function": [
                "name": "memory_due",
                "description": "Notes whose review: date is due or past. Needs master grant.",
                "parameters": ["type": "object", "properties": [:], "required": []]]],
            ["type": "function", "function": [
                "name": "memory_compact",
                "description": "Report compaction findings (prose index lines, duplicates, orphans, oversized or 90+-day-stale notes); read-only. Needs master grant.",
                "parameters": ["type": "object", "properties": [:], "required": []]]],
            ["type": "function", "function": [
                "name": "memory_archive",
                "description": "Retire a note: move to archive/, drop pointer, repoint inbound links, record why; never deleted. Needs master grant.",
                "parameters": ["type": "object", "properties": [
                    "name": ["type": "string", "description": "note slug"],
                    "reason": ["type": "string", "description": "why it is retired (one line)"]],
                    "required": ["name", "reason"]]]],
            ["type": "function", "function": [
                "name": "memory_poll",
                "description": "Write a ballot for a poll-gated change (deletion or promotion); nothing applies until the user answers. Needs master grant.",
                "parameters": ["type": "object", "properties": [
                    "topic": ["type": "string", "description": "short topic for the file name"],
                    "action": ["type": "string", "description": "delete or promote"],
                    "names": ["type": "array", "items": ["type": "string"],
                              "description": "note slugs the poll covers"]],
                    "required": ["topic", "action", "names"]]]],
            ["type": "function", "function": [
                "name": "memory_promote",
                "description": "Copy a workspace note into master once a ballot approves; never moves the source; refuses without a matching poll.",
                "parameters": ["type": "object", "properties": [
                    "name": ["type": "string", "description": "note slug"],
                    "source": ["type": "string", "description": "this workspace's store path"],
                    "poll": ["type": "string", "description": "ballot file name without .md"]],
                    "required": ["name", "source", "poll"]]]],
            ["type": "function", "function": [
                "name": "memory_delete",
                "description": "Delete a master note only when a written poll approves it; refuses without a matching ballot.",
                "parameters": ["type": "object", "properties": [
                    "name": ["type": "string", "description": "note slug"],
                    "poll": ["type": "string", "description": "ballot file name without .md"]],
                    "required": ["name", "poll"]]]]
        ]
    }

    enum ScopeError: LocalizedError {
        case masterNeedsApproval
        var errorDescription: String? {
            MemoryAccess.approvalMarker + ": " + MemoryAccess.masterRefusal
        }
    }

    /// workspace (default) resolves to this workspace's own store; master needs
    /// the user's grant for this workspace specifically.
    static func resolveStore(_ args: [String: Any], workspace: URL? = nil) throws -> URL {
        let context = MemoryAccess.resolve(workspace)
        let scope = (args["scope"] as? String ?? "workspace")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch scope {
        case "", "workspace":
            let store = MemoryAccess.workspaceStore(context)
            try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
            return store
        case "master", "global":
            guard MemoryAccess.masterAllowed(context) else {
                throw ScopeError.masterNeedsApproval
            }
            return MasterMemory.root
        default:
            throw MasterMemory.MemoryError.refused("invalid scope '\(scope)': use workspace or master")
        }
    }

    static func scopeName(_ args: [String: Any]) -> String {
        let scope = (args["scope"] as? String ?? "workspace").lowercased()
        return (scope == "master" || scope == "global") ? "master" : "workspace"
    }

    /// Tools that act on the shared store itself (its health, its ballots, its
    /// notes) rather than on a scoped store. They are gated exactly like
    /// `scope=master`: without a grant for this workspace the call is refused with
    /// the approval marker, and the user can grant it from the prompt. Leaving them
    /// open would have let an un-granted workspace read master's lint and archive,
    /// promote or delete its notes.
    private static func requireMasterGrant(_ workspace: URL? = nil) throws {
        guard MemoryAccess.masterAllowed(workspace ?? MemoryAccess.activeWorkspaceURL) else {
            throw ScopeError.masterNeedsApproval
        }
    }

    /// Explicit scope argument, or nil when the caller left it to the default.
    private static func explicitScope(_ args: [String: Any]) -> String? {
        guard let value = args["scope"] as? String else { return nil }
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return raw.isEmpty ? nil : raw
    }

    static func execute(name: String, argumentsJSON: String,
                        workspace: URL? = nil) -> ToolResult {
        let context = MemoryAccess.resolve(workspace)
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
                let explicit = explicitScope(args)
                if explicit != nil || !MemoryAccess.masterAllowed(context) {
                    let store = try resolveStore(args, workspace: context)
                    guard let text = MasterMemory.indexText(in: store) else {
                        return .ok("this \(scopeName(args)) store has no notes yet")
                    }
                    return .ok(text)
                }
                // Default for a granted workspace: show both stores, so an
                // allowed workspace actually sees the shared index instead of
                // only its private (often empty) one.
                var blocks: [String] = []
                let wsStore = MemoryAccess.workspaceStore(context)
                if let text = MasterMemory.indexText(in: wsStore),
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append("Workspace memory (\(wsStore.path)):\n" + text)
                }
                if let master = MasterMemory.indexText(),
                   !master.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append("Master memory (shared by every workspace; allowed here):\n" + master)
                }
                guard !blocks.isEmpty else { return .ok("no memory notes yet") }
                return .ok(blocks.joined(separator: "\n\n"))
            case "memory_search":
                guard let query = args["query"] as? String else { return .error("missing query") }
                let limit = min(max((args["limit"] as? Int) ?? 8, 1), 20)
                if explicitScope(args) != nil || !MemoryAccess.masterAllowed(context) {
                    let store = try resolveStore(args, workspace: context)
                    let hits = MasterMemory.search(query, limit: limit, in: store)
                    guard !hits.isEmpty else { return .ok("no notes matched '\(query)'") }
                    return .ok(hits.map { "- \($0.slug): \($0.description)" }.joined(separator: "\n"))
                }
                // Allowed workspace with no explicit scope: recall from both
                // stores. Workspace hits come first; master-only hits are tagged.
                let wsHits = MasterMemory.search(query, limit: limit,
                                                 in: MemoryAccess.workspaceStore(context))
                let masterHits = MasterMemory.search(query, limit: limit, in: MasterMemory.root)
                var seen = Set(wsHits.map(\.slug))
                var lines = wsHits.map { "- \($0.slug): \($0.description)" }
                for hit in masterHits where seen.insert(hit.slug).inserted {
                    lines.append("- \(hit.slug) [master]: \(hit.description)")
                }
                guard !lines.isEmpty else { return .ok("no notes matched '\(query)'") }
                return .ok(lines.prefix(limit).joined(separator: "\n"))
            case "memory_read":
                guard let slug = args["name"] as? String else { return .error("missing name") }
                let mode = (args["mode"] as? String ?? "digest").lowercased()
                var store = try resolveStore(args, workspace: context)
                // Validate the slug and confirm the note exists before any
                // mode answers, so mode=path never becomes a traversal probe.
                let text: String
                do {
                    text = try MasterMemory.read(slug, in: store)
                } catch {
                    // An allowed workspace sees master notes in its prompt and
                    // must be able to open them by slug without remembering
                    // scope=master. Explicit scope still pins one store.
                    guard explicitScope(args) == nil,
                          MemoryAccess.masterAllowed(context),
                          let masterText = try? MasterMemory.read(slug, in: MasterMemory.root)
                    else { throw error }
                    store = MasterMemory.root
                    text = masterText
                }
                switch mode {
                case "path":
                    return .ok(store.appendingPathComponent(slug + ".md").path)
                case "full":
                    return .ok(text)
                default:
                    let bytes = text.utf8.count
                    let head = String(text.prefix(600))
                    let tail = head.count < text.count
                        ? "\n[… \(head.count) of \(text.count) characters (\(bytes) bytes); mode=full or mode=path]"
                        : ""
                    return .ok(head + tail)
                }
            case "memory_write":
                guard let slug = args["name"] as? String,
                      let type = args["type"] as? String,
                      let description = args["description"] as? String,
                      let body = args["body"] as? String else {
                    return .error("missing name/type/description/body")
                }
                let path = try MasterMemory.write(slug: slug, type: type,
                                                  description: description, body: body,
                                                  scope: args["note_scope"] as? String,
                                                  replace: (args["replace"] as? Bool) ?? false,
                                                  in: try resolveStore(args, workspace: context))
                return .ok("wrote \(path) and added its index pointer")
            case "memory_validate":
                try requireMasterGrant(context)
                let findings = MasterMemory.validate()
                return .ok(findings.isEmpty ? "clean: no lint findings" : findings.joined(separator: "\n"))
            case "memory_due":
                try requireMasterGrant(context)
                let due = MasterMemory.dueNotes()
                return .ok(due.isEmpty ? "no reviews are due"
                            : due.map { "- \($0.slug) (review due \($0.due))" }.joined(separator: "\n"))
            case "memory_compact":
                try requireMasterGrant(context)
                return .ok(MasterMemory.compactReport())
            case "memory_archive":
                guard let slug = args["name"] as? String,
                      let reason = args["reason"] as? String else {
                    return .error("missing name/reason")
                }
                try requireMasterGrant(context)
                return .ok(try MasterMemory.archive(slug: slug, reason: reason))
            case "memory_poll":
                guard let topic = args["topic"] as? String,
                      let action = args["action"] as? String,
                      let names = args["names"] as? [String] else {
                    return .error("missing topic/action/names")
                }
                try requireMasterGrant(context)
                let url = try MasterMemory.poll(topic: topic, action: action, slugs: names)
                return .ok("wrote ballot \(url.lastPathComponent); ask the user, then act on the answer")
            case "memory_promote":
                guard let slug = args["name"] as? String,
                      let source = args["source"] as? String,
                      let poll = args["poll"] as? String else {
                    return .error("missing name/source/poll")
                }
                try requireMasterGrant(context)
                return .ok(try MasterMemory.promote(slug: slug, from: source, poll: poll,
                                        workspace: context))
            case "memory_delete":
                guard let slug = args["name"] as? String,
                      let poll = args["poll"] as? String else {
                    return .error("missing name/poll")
                }
                try requireMasterGrant(context)
                return .ok(try MasterMemory.delete(slug: slug, poll: poll))
            default:
                return .error("unknown memory tool: \(name)")
            }
        } catch {
            return .error(error.localizedDescription)
        }
    }
}
