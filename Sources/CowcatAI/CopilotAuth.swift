import Foundation

/// GitHub Copilot access for cowcat.ai.
///
/// Copilot exposes an OpenAI-compatible API at https://api.githubcopilot.com
/// that authenticates with a GitHub OAuth token. cowcat.ai never stores a
/// token of its own: it reuses the `gh` CLI login (the same value
/// `gh auth token` prints) or `GH_TOKEN` / `GITHUB_TOKEN` from the
/// environment. The resolved token is cached briefly so a model refresh does
/// not spawn `gh` more than once.
enum CopilotAuth {
    static let baseURL = URL(string: "https://api.githubcopilot.com")!
    /// How long a token resolved from `gh auth token` is reused. The CLI
    /// refreshes its own OAuth token, so a short cache is all that is needed.
    static let tokenLifetime: TimeInterval = 60

    /// Copilot API client identity. `Copilot-Integration-Id` selects the
    /// public VS Code chat integration; the API version opts into the richer
    /// `/models` metadata (`billing`, `is_chat_default`) that lets the catalog
    /// hide models a plan cannot call instead of surfacing `not supported`.
    static let integrationID = "vscode-chat"
    static let editorVersion = "vscode/1.100.0"
    static let apiVersion = "2026-08-01"
    static let userAgent = "GitHubCopilotChat/0.26.7"

    /// Non-auth headers for Copilot chat requests (LLMClient adds the Bearer).
    static var chatHeaders: [String: String] {
        ["User-Agent": userAgent,
         "Copilot-Integration-Id": integrationID,
         "Editor-Version": editorVersion,
         "X-GitHub-Api-Version": apiVersion]
    }

    /// Apply the standard Copilot request headers to `req`.
    static func applyHeaders(_ req: inout URLRequest, token: String) {
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(integrationID, forHTTPHeaderField: "Copilot-Integration-Id")
        req.setValue(editorVersion, forHTTPHeaderField: "Editor-Version")
        req.setValue(apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
    }

    /// True when `copilot_internal/user` reports an auto-only plan (Copilot
    /// Free/Student). Those accounts get every `model_picker_enabled: false`
    /// and may call only the free-tier chat models directly; listings that are
    /// metered or restricted to paid plans answer `model_not_supported`.
    static func autoOnlyPlan(fromUserJSON data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        let sku = (obj["access_type_sku"] as? String)?.lowercased() ?? ""
        return sku.contains("free") || sku.contains("educat") || sku.contains("student")
    }

    /// Ask GitHub for the account's Copilot plan. Fails soft (false) so a
    /// transient error never hides the paid catalog.
    static func isAutoOnlyPlan(token: String) async -> Bool {
        var req = URLRequest(url: URL(string: "https://api.github.com/copilot_internal/user")!)
        req.timeoutInterval = 8
        applyHeaders(&req, token: token)
        guard let (data, resp) = try? await ProviderHTTP.session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            return false
        }
        return autoOnlyPlan(fromUserJSON: data)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (token: String, at: Date)?

    /// Locate the `gh` CLI: Homebrew paths first, then whatever is on PATH
    /// (GUI apps do not inherit the shell PATH, so the well-known paths matter).
    static func locateGh(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        var candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        if let path = environment["PATH"] {
            for dir in path.split(separator: ":") where !dir.isEmpty {
                candidates.append(String(dir) + "/gh")
            }
        }
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Resolve a Copilot token: environment first, then the `gh` CLI.
    /// Returns nil when neither source has a login.
    static func token(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        // Documentation/UI captures must not resolve a real login through the
        // well-known gh CLI locations after inherited tokens are cleared.
        if environment["COWCAT_AI_DISABLE_COPILOT"] == "1" { return nil }
        for key in ["GH_TOKEN", "GITHUB_TOKEN"] {
            if let value = environment[key]?
                .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if let cached, Date().timeIntervalSince(cached.at) < tokenLifetime {
            return cached.token
        }
        guard let gh = locateGh(environment: environment),
              let token = ghToken(gh, environment: environment), !token.isEmpty else {
            return nil
        }
        cached = (token, Date())
        return token
    }

    /// Forget the cached token (e.g. after GitHub answered 401/403).
    static func invalidate() {
        lock.lock()
        cached = nil
        lock.unlock()
    }

    /// Run `gh auth token` with a short timeout. gh prints the token on one
    /// line and any diagnostics on stderr.
    static func ghToken(_ gh: URL, environment: [String: String],
                        timeout: TimeInterval = 4) -> String? {
        let process = Process()
        process.executableURL = gh
        process.arguments = ["auth", "token"]
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning { process.terminate() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return token.isEmpty ? nil : token
    }

    /// True when at least one token source is available, without running gh
    /// more than the short-lived cache allows.
    static var isAvailable: Bool { token() != nil }
}
