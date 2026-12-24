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
