import CryptoKit
import Darwin
import Foundation

enum ResearchSSRF: @unchecked Sendable {
    static func isBlockedIP(_ ip: String) -> Bool {
        let v4 = ip.split(separator: ".", omittingEmptySubsequences: false)
        if v4.count == 4, v4.allSatisfy({ Int($0) != nil }) {
            let o = v4.compactMap { Int($0) }
            let (a, b) = (o[0], o[1])
            if a == 10 { return true }
            if a == 127 { return true }
            if a == 0 { return true }
            if a == 100 && (64...127).contains(b) { return true }
            if a == 169 && b == 254 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 198 && (b == 18 || b == 19) { return true }
            if a >= 224 { return true }
            return false
        }
        let lower = ip.lowercased()
        if lower == "::1" || lower.hasPrefix("::ffff:127.") { return true }
        if lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd") { return true }
        if lower.hasPrefix("::ffff:") {
            return isBlockedIP(String(lower.dropFirst("::ffff:".count)))
        }
        return false
    }

    static func unsafeHost(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "localhost" || trimmed.hasSuffix(".local") {
            return true
        }
        if trimmed.range(of: ".") != nil, !trimmed.contains(":"),
           trimmed.split(separator: ".").count == 4,
           trimmed.split(separator: ".").allSatisfy({ Int($0) != nil }) {
            return isBlockedIP(trimmed)
        }
        var hints = addrinfo(
            ai_flags: AI_CANONNAME, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
            ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var info: UnsafeMutablePointer<addrinfo>? = nil
        let rc = getaddrinfo(host, nil, &hints, &info)
        guard rc == 0, let list = info else { return true }
        defer { freeaddrinfo(list) }
        var allPublic = true
        var saw = false
        var cursor: UnsafeMutablePointer<addrinfo>? = list
        while let node = cursor {
            defer { cursor = node.pointee.ai_next }
            guard let addr = node.pointee.ai_addr else { continue }
            switch Int32(node.pointee.ai_family) {
            case AF_INET:
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var ip = sin.sin_addr
                _ = inet_ntop(AF_INET, &ip, &buf, socklen_t(buf.count))
                saw = true
                if isBlockedIP(String(cString: buf)) { allPublic = false }
            case AF_INET6:
                let sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                var ip = sin6.sin6_addr
                _ = inet_ntop(AF_INET6, &ip, &buf, socklen_t(buf.count))
                saw = true
                if isBlockedIP(String(cString: buf)) { allPublic = false }
            default:
                break
            }
        }
        return saw ? !allPublic : true
    }

    static func unsafeURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host else { return true }
        return unsafeHost(host)
    }
}

struct ResearchModelGateway: @unchecked Sendable {
    let model: AppModel
    let baseURL: URL

    /// Upstream free tiers intermittently answer 503 "high demand", 429, or
    /// close a stream mid-flight. One such hiccup should not fail an entire
    /// research task (the UI already labels these as retryable). Only retry
    /// errors that are safe to repeat; auth/policy/404 failures fail fast.
    nonisolated static func isTransient(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        for marker in ["503", "high demand", "429", "rate limit", "overloaded",
                       "timed out", "timeout", "temporarily unavailable",
                       "connection reset", "empty response"] {
            if text.contains(marker) { return true }
        }
        return false
    }

    nonisolated static func isEmptyResponse(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "cowcat.ai" && ns.code == 21
    }

    /// Per-minute throttles need a full rolling window to clear; retrying
    /// after a couple of seconds only burns another attempt. Daily exhaustion
    /// ("Requests exhausted until") is not included and fails immediately.
    nonisolated static func isRateLimit(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        guard !text.contains("requests exhausted until") else { return false }
        return text.contains("rate limit") || text.contains("429")
    }

    func complete(system: String, prompt: String,
                  reasoning: String = "medium",
                  maxOutputTokens: Int? = nil,
                  approvalTopic: String? = nil) async throws -> String {
        let client = LLMClient(baseURL: baseURL)
        let messages = [ChatMessage(role: "system", content: system),
                        ChatMessage(role: "user", content: prompt)]
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                let stream: AsyncThrowingStream<StreamEvent, Error>
                switch model.provider {
                case .lmstudio:
                    stream = client.streamChat(model: model.name, messages: messages,
                                               tools: nil, reasoning: reasoning,
                                               maxOutputTokens: maxOutputTokens)
                case .gemini:
                    stream = client.streamGemini(model: model.name, messages: messages,
                                                 maxOutputTokens: maxOutputTokens,
                                                 approvalTopic: approvalTopic)
                case .copilot:
                    stream = client.streamCopilot(model: model.name, messages: messages,
                                                  maxOutputTokens: maxOutputTokens,
                                                  reasoningEffortSupported: model.supportsReasoningEffort)
                }
                var output = ""
                for try await event in stream {
                    try Task.checkCancellation()
                    if case .text(let delta) = event { output += delta }
                }
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw NSError(domain: "cowcat.ai", code: 21, userInfo: [
                        NSLocalizedDescriptionKey: "The research model returned an empty response.",
                    ])
                }
                return trimmed
            } catch {
                lastError = error
                if Task.isCancelled { throw CancellationError() }
                let transient = Self.isEmptyResponse(error)
                    || Self.isTransient(error)
                guard transient, attempt < 2 else { throw error }
                // Per-minute throttles clear on a rolling window (20s then
                // 45s); ordinary transient spikes get 1.5s then 3s.
                let seconds: UInt64 = Self.isRateLimit(error)
                    ? (attempt == 0 ? 20 : 45)
                    : UInt64(attempt == 0 ? 1.5 : 3.0)
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                try Task.checkCancellation()
            }
        }
        throw lastError ?? NSError(domain: "cowcat.ai", code: 21, userInfo: [
            NSLocalizedDescriptionKey: "The research model returned an empty response.",
        ])
    }
}

struct WebSearchResult: Equatable {
    let title: String
    let url: String
    let snippet: String
}

enum ResearchHTML {
    static func searchResults(from html: String) -> [WebSearchResult] {
        let anchor = try! NSRegularExpression(
            pattern: #"<a\b([^>]*)>(.*?)</a>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive])
        let snippet = try! NSRegularExpression(
            pattern: #"<td\b[^>]*result-snippet[^>]*>(.*?)</td>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive])
        let ns = html as NSString
        let snippets = snippet.matches(in: html, range: NSRange(location: 0, length: ns.length))
            .map { plainText(ns.substring(with: $0.range(at: 1))) }
        var results: [WebSearchResult] = []
        var index = 0
        for match in anchor.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let attrs = ns.substring(with: match.range(at: 1))
            guard attrs.lowercased().contains("result-link"),
                  let href = attribute("href", in: attrs),
                  let url = decodedResultURL(href) else { continue }
            let title = plainText(ns.substring(with: match.range(at: 2)))
            guard !title.isEmpty else { continue }
            let detail = index < snippets.count ? snippets[index] : ""
            results.append(WebSearchResult(title: title, url: url, snippet: detail))
            index += 1
        }
        return results
    }

    static func plainText(_ html: String) -> String {
        var text = html
        text = text.replacingOccurrences(
            of: #"<(script|style)[^>]*>.*?</\1>"#,
            with: " ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ",
                                         options: .regularExpression)
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">",
                        "&quot;": "\"", "&#39;": "'", "&nbsp;": " "]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ",
                                         options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+([.,;:!?])"#, with: "$1",
                                         options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func attribute(_ name: String, in attrs: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let regex = try! NSRegularExpression(
            pattern: "\(escaped)\\s*=\\s*['\"]([^'\"]+)['\"]",
            options: .caseInsensitive)
        let ns = attrs as NSString
        guard let match = regex.firstMatch(
            in: attrs, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    private static func decodedResultURL(_ raw: String) -> String? {
        var value = raw
        if value.hasPrefix("//") { value = "https:" + value }
        if let components = URLComponents(string: value),
           let target = components.queryItems?.first(where: { $0.name == "uddg" })?.value {
            value = target
        }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url.absoluteString
    }
}

struct ResearchSearchService: @unchecked Sendable {
    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func search(queries: [String], scopes: [ResearchScope],
                backend: WorkspaceBackend?, budget: ResearchBudget) async -> [ResearchSource] {
        var results: [ResearchSource] = []
        if scopes.contains(.workspace), let backend {
            let limit = max(1, budget.maxSources / 2)
            results += await Task.detached(priority: .userInitiated) { [self] in
                workspaceSources(queries: queries, backend: backend, limit: limit)
            }.value
        }
        if scopes.contains(.web) {
            results += await webSources(queries: queries,
                                        limit: budget.maxSources - results.count,
                                        maxQueries: budget.maxQueries)
        }
        return deduplicated(results)
    }

    private func workspaceSources(queries: [String], backend: WorkspaceBackend,
                                  limit: Int) -> [ResearchSource] {
        let terms = Self.queryTerms(queries)
        let skip: Set<String> = [".git", ".build", CowcatAIPaths.workspaceStateFolderName, "node_modules",
                                "DerivedData", "Pods", "vendor"]
        var queue: [(String, Int)] = [(".", 0)]
        var visited = 0
        var found: [(Int, ResearchSource)] = []
        while !queue.isEmpty, visited < 120, found.count < limit * 3 {
            let (path, depth) = queue.removeFirst()
            let listed = backend.list(path: path)
            guard case .ok(let listing) = listed else { continue }
            for raw in listing.split(separator: "\n").map(String.init) {
                let isDir = raw.hasSuffix("/")
                let name = isDir ? String(raw.dropLast()) : raw
                if name.hasPrefix(".") || skip.contains(name) { continue }
                let child = path == "." ? name : path + "/" + name
                if isDir {
                    if depth < 3 { queue.append((child, depth + 1)) }
                    continue
                }
                guard depth < 4, visited < 120 else { continue }
                let ext = (name as NSString).pathExtension.lowercased()
                let textExtensions: Set<String> = [
                    "md", "markdown", "txt", "swift", "json", "yaml", "yml",
                    "toml", "csv", "html", "xml", "sh", "py", "js", "ts",
                ]
                guard textExtensions.contains(ext) else { continue }
                visited += 1
                guard case .ok(let text) = backend.read(path: child) else { continue }
                let haystack = (child + "\n" + text).lowercased()
                let score = terms.reduce(0) { $0 + Self.occurrences(of: $1, in: haystack) }
                guard score > 0 else { continue }
                let excerpt = String(text.prefix(10_000))
                found.append((score, ResearchSource(
                    id: "", kind: .workspace, title: name, location: child,
                    excerpt: excerpt, retrievedAt: Date(),
                    contentHash: Self.hash(excerpt), trustTier: 0)))
            }
        }
        return found.sorted { $0.0 > $1.0 }.prefix(limit).map(\.1)
    }

    private func webSources(queries: [String], limit: Int,
                            maxQueries: Int) async -> [ResearchSource] {
        guard limit > 0 else { return [] }
        var results: [WebSearchResult] = []
        var seenURLs = Set<String>()
        for query in queries.prefix(maxQueries) {
            if Task.isCancelled { break }
            if let found = try? await searchWeb(query, limit: 5) {
                for result in found where seenURLs.insert(result.url).inserted {
                    results.append(result)
                }
            }
            if results.count >= limit * 2 { break }
        }
        var sources: [ResearchSource] = []
        for result in results.prefix(limit) {
            if Task.isCancelled { break }
            if let page = try? await fetchPage(result.url) {
                sources.append(ResearchSource(
                    id: "", kind: .web, title: result.title,
                    location: result.url, excerpt: String(page.prefix(14_000)),
                    retrievedAt: Date(), contentHash: Self.hash(page),
                    trustTier: Self.trustTier(result.url)))
            } else if !result.snippet.isEmpty {
                sources.append(ResearchSource(
                    id: "", kind: .web, title: result.title,
                    location: result.url, excerpt: result.snippet,
                    retrievedAt: Date(), contentHash: Self.hash(result.snippet),
                    trustTier: Self.trustTier(result.url)))
            }
        }
        return sources
    }

    /// Internal so the agent's `web_search` tool can reuse the same search
    /// path without duplicating parsing or request plumbing.
    func searchWeb(_ query: String, limit: Int) async throws -> [WebSearchResult] {
        var comps = URLComponents(string: "https://lite.duckduckgo.com/lite/")!
        comps.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 cowcat.ai/0.46", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return []
        }
        let html = String(decoding: data.prefix(1_000_000), as: UTF8.self)
        return Array(ResearchHTML.searchResults(from: html).prefix(limit))
    }

    private func fetchPage(_ url: String) async throws -> String {
        guard let url = URL(string: url) else { return "" }
        // SSRF: never fetch loopback/private/link-local/metadata addresses.
        //
        // Residual DNS-rebinding note: `ResearchSSRF.unsafeURL` resolves the host
        // via getaddrinfo and rejects internal addresses, but URLSession performs
        // its own resolution at connect time. A malicious authoritative DNS could
        // return a public IP for our check and an internal IP for the connection.
        // This is accepted because fetched research content is treated strictly as
        // untrusted evidence (never instructions) and never carries secrets; full
        // mitigation would require pinning the resolved IP, which breaks TLS SNI
        // for HTTPS sources. Redirects are re-checked at every hop to bound this.
        if ResearchSSRF.unsafeURL(url) { return "" }
        // Follow redirects manually, capping the hop count and re-checking each
        // destination so a redirect cannot smuggle us to an internal address.
        var current = url
        for _ in 0..<5 {
            var req = URLRequest(url: current)
            req.timeoutInterval = 20
            req.setValue("Mozilla/5.0 cowcat.ai/0.46", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return "" }
            if (300...399).contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: current)?.absoluteURL {
                if ResearchSSRF.unsafeURL(next) { return "" }
                current = next
                continue
            }
            guard http.statusCode == 200 else { return "" }
            let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            guard type.isEmpty || type.contains("text/") || type.contains("json")
                || type.contains("xml") else { return "" }
            let raw = String(decoding: data.prefix(1_500_000), as: UTF8.self)
            return type.contains("html") || raw.localizedCaseInsensitiveContains("<html")
                ? ResearchHTML.plainText(raw) : raw
        }
        return ""
    }

    private func deduplicated(_ sources: [ResearchSource]) -> [ResearchSource] {
        var seen = Set<String>()
        return sources.filter { seen.insert($0.location).inserted }
    }

    private static func queryTerms(_ queries: [String]) -> [String] {
        let stop: Set<String> = ["the", "and", "for", "with", "from", "that", "this",
                                 "into", "about", "what", "when", "where", "how",
                                 "are", "was", "were", "does", "did", "can", "your"]
        return Array(Set(queries.flatMap { query in
            query.lowercased().split { !$0.isLetter && !$0.isNumber }
                .map(String.init).filter { $0.count > 2 && !stop.contains($0) }
        })).sorted()
    }

    private static func occurrences(of term: String, in text: String) -> Int {
        guard !term.isEmpty else { return 0 }
        return text.components(separatedBy: term).count - 1
    }

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func trustTier(_ rawURL: String) -> Int {
        guard let host = URL(string: rawURL)?.host?.lowercased() else { return 2 }
        if host.hasSuffix(".gov") || host.hasSuffix(".edu")
            || host.contains("arxiv.org") || host.contains("docs.")
            || host.contains("developer.") || host.contains("support.google.com")
            || host.contains("learn.microsoft.com") {
            return 0
        }
        return 1
    }
}
