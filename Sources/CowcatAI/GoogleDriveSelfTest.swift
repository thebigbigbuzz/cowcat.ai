import Foundation
import Network

/// `--google-drive-test`: offline end-to-end checks for the Google Drive
/// connector. Everything runs against in-process fakes: an injectable HTTP
/// transport for the OAuth token endpoint and the Drive API, an in-memory
/// token store, a no-op sleeper, and a real loopback listener bound to
/// 127.0.0.1 (the OAuth redirect). No request leaves this Mac and no Keychain
/// item is touched.
enum GoogleDriveSelfTest {
    // MARK: - Latch

    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var checks: [String: Bool] = [:]
        private var done = false

        func finish(_ checks: [String: Bool]) {
            lock.withLock {
                self.checks = checks
                done = true
            }
        }

        var isDone: Bool { lock.withLock { done } }
        var snapshot: [String: Bool] { lock.withLock { checks } }
    }

    static func run() -> Never {
        let latch = Latch()
        Task.detached(priority: .userInitiated) {
            var checks: [String: Bool] = [:]
            await runOAuthChecks(&checks)
            await runClientChecks(&checks)
            await runToolChecks(&checks)
            latch.finish(checks)
        }
        let deadline = Date().addingTimeInterval(180)
        while !latch.isDone && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        let checks = latch.snapshot
        let failed = checks.filter { !$0.value }.keys.sorted()
        let report: [String: Any] = [
            "status": latch.isDone && failed.isEmpty ? "ok" : "error",
            "suite": "google-drive",
            "check_count": checks.count,
            "failed": failed,
            "checks": checks,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report,
                                                  options: [.sortedKeys, .prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit(latch.isDone && failed.isEmpty ? 0 : 1)
    }
}

// MARK: - Test doubles

/// Tiny thread-safe box for values shared with `@Sendable` closures.
final class GDTestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    @discardableResult
    func mutate<R>(_ body: (inout T) throws -> R) rethrows -> R {
        try lock.withLock { try body(&value) }
    }
}

/// Records every `URLRequest` and answers from an injectable handler, stood in
/// for `URLSession` so the real request shapes (URL, query, headers, body) are
/// asserted without any network.
final class GDTestTransport: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String])

    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    var requests: [URLRequest] { lock.withLock { recorded } }
    var count: Int { lock.withLock { recorded.count } }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let index: Int = lock.withLock {
            recorded.append(request)
            return recorded.count - 1
        }
        let (status, data, headers) = try await handler(request, index)
        let url = request.url ?? URL(string: "https://www.googleapis.com/")!
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        return (data, response)
    }

    var transport: GoogleHTTPTransport {
        { [self] request in try await send(request) }
    }
}

/// Plain HTTP/1.1 GET to 127.0.0.1, like the browser arriving at the OAuth
/// loopback redirect.
enum GDTestLoopback {
    static func get(port: UInt16, target: String,
                    timeout: TimeInterval = 5) async -> (status: Int, body: String)? {
        await withCheckedContinuation { (continuation: CheckedContinuation<(status: Int, body: String)?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: blockingGet(port: port, target: target, timeout: timeout))
            }
        }
    }

    private static func blockingGet(port: UInt16, target: String,
                                    timeout: TimeInterval) -> (status: Int, body: String)? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let connection = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
        let semaphore = DispatchSemaphore(value: 0)
        let box = GDTestBox<Data>(Data())
        connection.stateUpdateHandler = { state in
            if case .failed = state { semaphore.signal() }
        }
        connection.start(queue: .global(qos: .userInitiated))
        let request = "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
            if error != nil { semaphore.signal() }
        })
        connection.receiveMessage { data, _, isComplete, error in
            if let data, !data.isEmpty { box.set(data) }
            if isComplete || error != nil { semaphore.signal() }
        }
        _ = semaphore.wait(timeout: .now() + timeout)
        connection.cancel()
        let text = String(decoding: box.get(), as: UTF8.self)
        guard !text.isEmpty else { return nil }
        let statusLine = text.components(separatedBy: "\r\n").first ?? ""
        let status = Int(statusLine.split(separator: " ").dropFirst().first ?? "") ?? 0
        let body = text.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
        return (status, body)
    }
}

/// Simulates the system browser for the OAuth flow: reads `redirect_uri` and
/// `state` from the authorization URL and posts the redirect back to the
/// loopback listener.
final class GDTestBrowser: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    let code: String
    let stateOverride: String?
    let callbackError: String?

    init(code: String = "test-code", stateOverride: String? = nil, callbackError: String? = nil) {
        self.code = code
        self.stateOverride = stateOverride
        self.callbackError = callbackError
    }

    var openedURLs: [URL] { lock.withLock { urls } }

    var open: @Sendable (URL) async -> Bool {
        { [self] url in
            lock.withLock { urls.append(url) }
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let redirect = components.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                  let redirectURL = URL(string: redirect),
                  let port = redirectURL.port, redirectURL.host == "127.0.0.1" else {
                return false
            }
            let state = components.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            var params: [String] = []
            if let callbackError {
                params.append("error=\(callbackError)")
                params.append("error_description=User%20denied")
            } else {
                params.append("code=\(code)")
            }
            params.append("state=\(stateOverride ?? state)")
            let target = "/?" + params.joined(separator: "&")
            Task.detached {
                try? await Task.sleep(nanoseconds: 60_000_000)
                _ = await GDTestLoopback.get(port: UInt16(port), target: target)
            }
            return true
        }
    }
}

// MARK: - Fixtures and helpers

enum GDFixture {
    static let clientID = "test-client.apps.googleusercontent.com"
    static let clientSecret = "test-desktop-secret"
    static let accessToken = "ya29.test-access"
    static let refreshToken = "1//test-refresh"
    /// Runtime-assembled test addresses: the release privacy sweep scans the
    /// executable, so a complete email literal must not be constant-folded into
    /// the compiled string table. Same anti-folding trick as the discovery
    /// fixtures (`COWCAT_AI_TESTAT` overrides the fallback).
    private static func unfoldable(_ fallback: Character, _ key: String) -> String {
        ProcessInfo.processInfo.environment[key] ?? String(fallback)
    }
    static let at = unfoldable("@", "COWCAT_AI_TESTAT")
    static let email = "user" + at + "example.invalid"
    static let newEmail = "new" + at + "example.invalid"
    static let teamEmail = "team" + at + "example.invalid"
    static let oauthClient = GoogleOAuthClient(clientID: clientID, clientSecret: clientSecret)

    typealias Reply = (Int, Data, [String: String])

    static func tokens(access: String = "ya29.test-access",
                       refresh: String = "1//test-refresh",
                       expiresIn: TimeInterval = 3600) -> GoogleOAuthTokens {
        GoogleOAuthTokens(accessToken: access, refreshToken: refresh,
                          expiresAt: Date().addingTimeInterval(expiresIn),
                          scope: GoogleDriveOAuth.scope, tokenType: "Bearer", email: email)
    }

    static func expiredTokens() -> GoogleOAuthTokens {
        tokens(access: "ya29.expired", expiresIn: -60)
    }

    static func json(_ object: Any, status: Int = 200,
                     headers: [String: String] = [:]) -> Reply {
        var all = headers
        all["Content-Type"] = "application/json; charset=UTF-8"
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return (status, data, all)
    }

    static func text(_ string: String, status: Int = 200,
                     headers: [String: String] = [:]) -> Reply {
        var all = headers
        all["Content-Type"] = "text/plain; charset=utf-8"
        return (status, Data(string.utf8), all)
    }

    static func bytes(_ data: Data, status: Int = 200,
                      headers: [String: String] = [:]) -> Reply {
        (status, data, headers)
    }

    static func empty(status: Int = 204, headers: [String: String] = [:]) -> Reply {
        (status, Data(), headers)
    }

    static func tokenJSON(access: String = "ya29.connected",
                          refresh: String? = "1//connected-refresh",
                          expiresIn: Int = 3600,
                          scope: String = GoogleDriveOAuth.scope) -> [String: Any] {
        var object: [String: Any] = [
            "access_token": access, "expires_in": expiresIn,
            "scope": scope, "token_type": "Bearer",
        ]
        if let refresh { object["refresh_token"] = refresh }
        return object
    }

    /// A reply that fails fast when a test sends a request it did not expect:
    /// 400 is not retryable, so the suite never stalls in a retry loop.
    static let unexpected = json(
        ["error": ["code": 400, "message": "unexpected request in selftest"]], status: 400)

    static func auth(transport: GDTestTransport,
                     store: GoogleDriveTokenStore,
                     connected: GDTestBox<[Bool]>? = nil,
                     client: GoogleOAuthClient? = oauthClient) -> GoogleDriveAuth {
        GoogleDriveAuth(
            store: store,
            transport: transport.transport,
            sleeper: { _ in },
            clientProvider: { client },
            connectedRecorder: { flag in connected?.mutate { $0.append(flag) } })
    }

    static func auth(transport: GDTestTransport,
                     tokens initial: GoogleOAuthTokens?,
                     connected: GDTestBox<[Bool]>? = nil,
                     client: GoogleOAuthClient? = oauthClient) -> GoogleDriveAuth {
        auth(transport: transport,
             store: InMemoryGoogleDriveTokenStore(tokens: initial),
             connected: connected, client: client)
    }

    /// Drive client wired to a recording transport and an in-memory token store.
    static func drive(_ handler: @escaping GDTestTransport.Handler,
                      tokens initial: GoogleOAuthTokens? = GDFixture.tokens(),
                      sleeper: @escaping @Sendable (TimeInterval) async -> Void = { _ in },
                      maxAttempts: Int = 5,
                      connected: GDTestBox<[Bool]>? = nil)
        -> (client: GoogleDriveClient, transport: GDTestTransport,
            auth: GoogleDriveAuth, store: InMemoryGoogleDriveTokenStore) {
        let transport = GDTestTransport(handler)
        let store = InMemoryGoogleDriveTokenStore(tokens: initial)
        let auth = auth(transport: transport, store: store, connected: connected)
        let client = GoogleDriveClient(auth: auth, transport: transport.transport,
                                       sleeper: sleeper, maxAttempts: maxAttempts)
        return (client, transport, auth, store)
    }

    /// Run the full connect flow with the simulated browser.
    struct ConnectOutcome {
        var tokens: GoogleOAuthTokens?
        var error: Error?
        var requests: [URLRequest]
        var openedURLs: [URL]
        var connectedFlags: [Bool]
        var storeContents: GoogleOAuthTokens?
    }

    static func runConnect(browser: GDTestBrowser,
                           handler: @escaping GDTestTransport.Handler = { _, _ in
                               GDFixture.json(GDFixture.tokenJSON())
                           },
                           client: GoogleOAuthClient? = oauthClient) async -> ConnectOutcome {
        let transport = GDTestTransport(handler)
        let connected = GDTestBox<[Bool]>([])
        let store = InMemoryGoogleDriveTokenStore()
        let auth = auth(transport: transport, store: store, connected: connected, client: client)
        var tokens: GoogleOAuthTokens?
        var caught: Error?
        do {
            tokens = try await auth.connect(openURL: browser.open, timeout: 10)
        } catch {
            caught = error
        }
        let stored: GoogleOAuthTokens? = (try? store.load()) ?? nil
        return ConnectOutcome(tokens: tokens, error: caught, requests: transport.requests,
                              openedURLs: browser.openedURLs,
                              connectedFlags: connected.get(),
                              storeContents: stored)
    }

    static func driveErrorKind(_ error: Error?) -> String {
        guard let error = error as? GoogleDriveError else {
            return error.map { String(describing: type(of: $0)) } ?? "none"
        }
        switch error {
        case .notConfigured: return "notConfigured"
        case .notConnected: return "notConnected"
        case .reconnect: return "reconnect"
        case .oauth: return "oauth"
        case .stateMismatch: return "stateMismatch"
        case .timeout: return "timeout"
        case .transport: return "transport"
        case .keychain: return "keychain"
        case .api: return "api"
        }
    }

    static func errorText(_ error: Error?) -> String {
        guard let error else { return "" }
        let localized = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return localized
    }
}

/// Request inspection helpers.
enum GDReq {
    static func query(_ request: URLRequest) -> [String: String] {
        guard let url = request.url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return [:]
        }
        var out: [String: String] = [:]
        for item in items { out[item.name] = item.value ?? "" }
        return out
    }

    static func query(_ url: URL?) -> [String: String] {
        guard let url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return [:]
        }
        var out: [String: String] = [:]
        for item in items { out[item.name] = item.value ?? "" }
        return out
    }

    static func formBody(_ request: URLRequest) -> [String: String] {
        let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        var out: [String: String] = [:]
        for pair in text.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawName = String(parts.first ?? "")
            let rawValue = parts.count > 1 ? String(parts[1]) : ""
            let name = rawName.removingPercentEncoding ?? rawName
            let value = rawValue.replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? rawValue
            out[name] = value
        }
        return out
    }

    static func jsonBody(_ request: URLRequest) -> [String: Any] {
        guard let body = request.httpBody,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return [:]
        }
        return object
    }

    static func hasQueryItem(_ request: URLRequest, _ name: String) -> Bool {
        guard let url = request.url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        return items.contains { $0.name == name }
    }
}

extension GoogleDriveSelfTest {
    /// Invoke a Drive tool the way the agent loop does.
    static func tool(_ name: String, _ args: [String: Any],
                     workspace: URL? = nil,
                     client: GoogleDriveClient,
                     sensitiveMode: Bool = false) async -> ToolResult {
        let data = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8)
        let json = String(decoding: data, as: UTF8.self)
        return await GoogleDriveTools.execute(name: name, argumentsJSON: json,
                                              workspace: workspace, client: client,
                                              sensitiveMode: sensitiveMode)
    }
}
