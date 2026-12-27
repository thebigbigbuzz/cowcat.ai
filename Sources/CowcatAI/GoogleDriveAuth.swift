import CryptoKit
import Foundation
import Network
import Security

// MARK: - Shared types

/// One authenticated HTTP exchange. Injectable so the Drive client and OAuth
/// flow can be exercised offline in self-tests without URLProtocol stubs.
typealias GoogleHTTPTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

enum GoogleHTTP {
    /// Live transport. Uses ProviderHTTP's no-redirect session so a bearer
    /// token can never be replayed to another host by a redirect.
    static let live: GoogleHTTPTransport = { request in
        try await ProviderHTTP.session.data(for: request)
    }
}

enum GoogleDriveError: Error, LocalizedError, CustomStringConvertible {
    case notConfigured
    case notConnected
    case reconnect
    case oauth(String)
    case stateMismatch
    case timeout
    case transport(String)
    case keychain(OSStatus)
    case api(GoogleDriveAPIError)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Google Drive is not configured. Open Settings → Connectors, paste a Google OAuth Desktop app client ID, and connect."
        case .notConnected:
            return "Google Drive is not connected. Open Settings → Connectors → Google Drive and click Connect."
        case .reconnect:
            return "Google Drive access was revoked or expired. Connect Google Drive again in Settings → Connectors."
        case .oauth(let message):
            return "Google sign-in failed: \(message)"
        case .stateMismatch:
            return "Google sign-in failed: the OAuth state value did not match. Try connecting again."
        case .timeout:
            return "Google sign-in timed out. Try connecting again."
        case .transport(let message):
            return "Could not reach Google: \(message)"
        case .keychain(let status):
            return "Could not access the login Keychain for Google Drive tokens (status \(status))."
        case .api(let error):
            return error.errorDescription
        }
    }

    var description: String { errorDescription ?? "Google Drive error" }
}

/// Drive API v3 error envelope (`error.code`, `error.message`,
/// `error.errors[].reason`).
struct GoogleDriveAPIError: Error, LocalizedError, Equatable, Sendable {
    let status: Int
    let message: String
    let reason: String?

    var errorDescription: String? {
        var text = "Google Drive API error \(status)"
        if let reason, !reason.isEmpty { text += " (\(reason))" }
        if !message.isEmpty { text += ": \(message)" }
        return text
    }
}

// MARK: - Local configuration (non-secret)

/// Non-secret OAuth configuration. Google's desktop-app client secret is
/// explicitly not confidential ("desktop apps are public clients"); the
/// refresh/access tokens are the secrets and live in the login Keychain
/// (`KeychainGoogleDriveTokenStore`), never in UserDefaults.
enum GoogleDriveSettings {
    static let clientIDKey = "GoogleDriveOAuthClientID"
    static let clientSecretKey = "GoogleDriveOAuthClientSecret"
    static let connectedKey = "GoogleDriveConnected"
    static let connectedEmailKey = "GoogleDriveConnectedEmail"

    static func client(defaults: UserDefaults = .standard) -> GoogleOAuthClient? {
        let id = (defaults.string(forKey: clientIDKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        let secret = (defaults.string(forKey: clientSecretKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return GoogleOAuthClient(clientID: id, clientSecret: secret)
    }

    static func save(clientID: String, clientSecret: String,
                     defaults: UserDefaults = .standard) {
        defaults.set(clientID.trimmingCharacters(in: .whitespacesAndNewlines),
                     forKey: clientIDKey)
        defaults.set(clientSecret.trimmingCharacters(in: .whitespacesAndNewlines),
                     forKey: clientSecretKey)
    }

    static func clearClient(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: clientIDKey)
        defaults.removeObject(forKey: clientSecretKey)
        defaults.removeObject(forKey: connectedKey)
        defaults.removeObject(forKey: connectedEmailKey)
    }

    /// Display-only account label captured from about.get after connecting.
    static var connectedEmail: String? {
        let value = (UserDefaults.standard.string(forKey: connectedEmailKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func setConnectedEmail(_ email: String?, defaults: UserDefaults = .standard) {
        if let email, !email.isEmpty {
            defaults.set(email, forKey: connectedEmailKey)
        } else {
            defaults.removeObject(forKey: connectedEmailKey)
        }
    }

    /// Mirror of "tokens exist and belong to the configured client". Used to
    /// decide whether the Drive tool schemas are offered to the model; reading
    /// this must never touch the Keychain (which can prompt after a rebuild).
    static var isConnected: Bool {
        UserDefaults.standard.bool(forKey: connectedKey)
    }

    static func setConnected(_ connected: Bool, defaults: UserDefaults = .standard) {
        defaults.set(connected, forKey: connectedKey)
        if !connected { defaults.removeObject(forKey: connectedEmailKey) }
    }
}

// MARK: - Credential values

struct GoogleOAuthClient: Codable, Equatable, Sendable {
    var clientID: String
    var clientSecret: String
}

struct GoogleOAuthTokens: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var scope: String
    var tokenType: String
    var email: String?
}

protocol GoogleDriveTokenStore: Sendable {
    func load() throws -> GoogleOAuthTokens?
    func save(_ tokens: GoogleOAuthTokens) throws
    func delete() throws
}

/// Refresh and access tokens in the login Keychain as one generic-password
/// item under the app's service name. Nothing token-bearing is ever written to
/// UserDefaults, config files, prompt text, or logs.
struct KeychainGoogleDriveTokenStore: GoogleDriveTokenStore {
    static let service = "ai.cowcat.google-drive"
    static let account = "oauth-tokens"

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
    }

    func load() throws -> GoogleOAuthTokens? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw GoogleDriveError.keychain(status)
        }
        return try JSONDecoder().decode(GoogleOAuthTokens.self, from: data)
    }

    func save(_ tokens: GoogleOAuthTokens) throws {
        let data = try JSONEncoder().encode(tokens)
        let query = baseQuery()
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw GoogleDriveError.keychain(added) }
        } else if status != errSecSuccess {
            throw GoogleDriveError.keychain(status)
        }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GoogleDriveError.keychain(status)
        }
    }
}

/// Test double: keeps tokens in process memory, never touches the Keychain.
final class InMemoryGoogleDriveTokenStore: GoogleDriveTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: GoogleOAuthTokens?

    init(tokens: GoogleOAuthTokens? = nil) { self.tokens = tokens }

    func load() throws -> GoogleOAuthTokens? { lock.withLock { tokens } }

    func save(_ tokens: GoogleOAuthTokens) throws {
        lock.withLock { self.tokens = tokens }
    }

    func delete() throws {
        lock.withLock { tokens = nil }
    }
}

// MARK: - PKCE (RFC 7636) and authorization request

enum GoogleOAuthPKCE {
    /// Base64url without padding, as required by RFC 7636 §4.1 (43-128 chars).
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 64 random bytes -> 86 URL-safe characters (within the 43-128 range).
    static func randomCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255, using: &rng) }
        }
        return base64URL(Data(bytes))
    }

    /// `BASE64URL-ENCODE(SHA256(ASCII(code_verifier)))` (S256).
    static func challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }
}

/// Endpoints and request shapes from Google's "OAuth 2.0 for Desktop Apps"
/// guide. Installed apps always use PKCE, the loopback IP redirect, and the
/// system browser.
enum GoogleDriveOAuth {
    /// Full Drive scope: "View and manage all your Drive files" (restricted).
    /// Chosen because the connector promises complete access, including shared
    /// drives, permissions, comments, and revisions.
    static let scope = "https://www.googleapis.com/auth/drive"
    static let authorizationEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    static let revokeEndpoint = "https://oauth2.googleapis.com/revoke"

    static func authorizationURL(clientID: String, redirectURI: String,
                                 state: String, codeChallenge: String,
                                 loginHint: String? = nil) -> URL? {
        var components = URLComponents(string: authorizationEndpoint)
        var items = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            // Refresh tokens need offline access. prompt=consent makes Google
            // issue a refresh token on every connect, even on re-consent.
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        if let loginHint, !loginHint.isEmpty {
            items.append(URLQueryItem(name: "login_hint", value: loginHint))
        }
        components?.queryItems = items
        return components?.url
    }

    /// RFC 3986 unreserved-only form encoding for OAuth token requests.
    static func formEncode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - Loopback redirect listener (RFC 8252)

/// One-shot HTTP listener bound to 127.0.0.1 on a random port. Google's
/// desktop OAuth flow redirects the browser to `http://127.0.0.1:<port>`; the
/// listener reads the callback, checks the state value, answers the browser,
/// and stops. Loopback-only binding means nothing on the LAN can connect.
final class GoogleOAuthLoopbackServer: @unchecked Sendable {
    struct Callback: Sendable, Equatable {
        var code: String?
        var state: String?
        var error: String?
        var errorDescription: String?
    }

    /// Breaks the init-time retain cycle: the NWListener handler must exist
    /// before all stored properties (including `port`) are initialized, so it
    /// captures this box instead of `self`.
    private final class ConnectionHandler: @unchecked Sendable {
        weak var server: GoogleOAuthLoopbackServer?
        func accept(_ connection: NWConnection) { server?.handle(connection) }
    }

    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ai.cowcat.google-drive.oauth-loopback")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Callback, Error>?
    private var finished = false
    private var result: Result<Callback, Error>?
    private var timeoutTask: Task<Void, Never>?

    init() throws {
        let parameters = NWParameters.tcp
        // Bind explicitly to IPv4 loopback on an ephemeral port.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let handler = ConnectionHandler()
        let listener = try NWListener(using: parameters)
        self.listener = listener

        final class StartState: @unchecked Sendable {
            let semaphore = DispatchSemaphore(value: 0)
            var port: UInt16 = 0
            var error: Error?
        }
        let state = StartState()
        listener.stateUpdateHandler = { update in
            switch update {
            case .ready:
                state.port = listener.port?.rawValue ?? 0
                state.semaphore.signal()
            case .failed(let error):
                state.error = error
                state.semaphore.signal()
            case .cancelled:
                state.semaphore.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [handler] connection in
            handler.accept(connection)
        }
        listener.start(queue: queue)
        if state.semaphore.wait(timeout: .now() + 10) == .timedOut {
            listener.cancel()
            throw GoogleDriveError.transport("the OAuth loopback listener did not start")
        }
        if let error = state.error {
            listener.cancel()
            throw GoogleDriveError.transport("the OAuth loopback listener failed: \(error.localizedDescription)")
        }
        guard state.port != 0 else {
            listener.cancel()
            throw GoogleDriveError.transport("the OAuth loopback listener has no port")
        }
        port = state.port
        handler.server = self
    }

    /// Parse `/callback?code=...&state=...` or an error redirect.
    static func parseCallback(_ target: String) -> Callback {
        let path = target.hasPrefix("/") ? target : "/" + target
        guard let components = URLComponents(string: "http://127.0.0.1" + path),
              let items = components.queryItems else {
            return Callback(error: "invalid_request", errorDescription: "malformed redirect")
        }
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        return Callback(code: value("code"), state: value("state"),
                        error: value("error"), errorDescription: value("error_description"))
    }

    /// Wait for the browser to arrive. Times out (Google's consent page can
    /// sit open for minutes; this is a safety net, not a UX limit).
    ///
    /// The callback may land before this is called (the browser can be faster
    /// than the caller); in that case the stored result is returned at once.
    func waitForCallback(timeout: TimeInterval = 300) async throws -> Callback {
        enum Action {
            case resume(Result<Callback, Error>)
            case wait
            case alreadyConsumed
        }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Callback, Error>) in
            let action: Action = lock.withLock {
                if let result = result { return .resume(result) }
                if finished { return .alreadyConsumed }
                continuation = cont
                return .wait
            }
            switch action {
            case .resume(let stored):
                cont.resume(with: stored)
            case .alreadyConsumed:
                cont.resume(throwing: GoogleDriveError.oauth("the sign-in callback was already handled"))
            case .wait:
                let task = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if Task.isCancelled { return }
                    self?.finish(with: .failure(GoogleDriveError.timeout))
                }
                // The callback can land between the two lock acquisitions;
                // only store the timer while no result exists yet.
                let alreadyFinished: Bool = lock.withLock {
                    if finished { return true }
                    timeoutTask = task
                    return false
                }
                if alreadyFinished { task.cancel() }
            }
        }
    }

    func cancel() {
        finish(with: .failure(GoogleDriveError.oauth("sign-in was cancelled")))
        listener.cancel()
    }

    func stop() {
        listener.cancel()
    }

    private func finish(with result: Result<Callback, Error>) {
        let (pending, timer): (CheckedContinuation<Callback, Error>?, Task<Void, Never>?) =
            lock.withLock {
                if finished { return (nil, nil) }
                finished = true
                self.result = result
                let cont = continuation
                continuation = nil
                let task = timeoutTask
                timeoutTask = nil
                return (cont, task)
            }
        timer?.cancel()
        pending?.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            let headerEnd = Data("\r\n\r\n".utf8)
            if accumulated.count > 64 * 1024
                || accumulated.range(of: headerEnd) != nil
                || isComplete || error != nil {
                self.respond(connection, requestData: accumulated)
            } else {
                self.receive(connection, buffer: accumulated)
            }
        }
    }

    private func respond(_ connection: NWConnection, requestData: Data) {
        let text = String(decoding: requestData, as: UTF8.self)
        let requestLine = text.components(separatedBy: "\r\n").first ?? ""
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        let target = parts.count >= 2 ? parts[1] : "/"
        let callback = Self.parseCallback(target)
        let succeeded = callback.error == nil && callback.code != nil
        let body = succeeded
            ? "<!doctype html><meta charset=utf-8><title>cowcat.ai</title>"
                + "<body style=\"font-family:-apple-system,sans-serif;background:#141216;color:#eee;padding:2rem\">"
                + "<h2>Google Drive is connected</h2>"
                + "<p>You can close this tab and return to cowcat.ai.</p></body>"
            : "<!doctype html><meta charset=utf-8><title>cowcat.ai</title>"
                + "<body style=\"font-family:-apple-system,sans-serif;background:#141216;color:#eee;padding:2rem\">"
                + "<h2>Google sign-in did not complete</h2>"
                + "<p>Return to cowcat.ai and try connecting again.</p></body>"
        let statusLine = succeeded ? "200 OK" : "400 Bad Request"
        let response = "HTTP/1.1 \(statusLine)\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n" + body
        connection.send(content: Data(response.utf8),
                        completion: .contentProcessed { _ in connection.cancel() })
        finish(with: .success(callback))
    }
}

// MARK: - OAuth session

/// Owns the Google OAuth 2.0 desktop flow and the token lifecycle: PKCE
/// authorization code exchange, automatic access-token refresh, and
/// revocation on disconnect. Tokens live in `GoogleDriveTokenStore`
/// (Keychain by default).
actor GoogleDriveAuth {
    /// Production singleton: Keychain-backed, live HTTP.
    static let shared = GoogleDriveAuth()

    private let store: GoogleDriveTokenStore
    private let transport: GoogleHTTPTransport
    private let sleeper: @Sendable (TimeInterval) async -> Void
    private let clientProvider: @Sendable () -> GoogleOAuthClient?
    private let connectedRecorder: @Sendable (Bool) -> Void

    private var tokens: GoogleOAuthTokens?
    private var loaded = false
    private var refreshTask: Task<GoogleOAuthTokens, Error>?

    init(store: GoogleDriveTokenStore = KeychainGoogleDriveTokenStore(),
         transport: @escaping GoogleHTTPTransport = GoogleHTTP.live,
         sleeper: @escaping @Sendable (TimeInterval) async -> Void = { await GoogleDriveAuth.sleep($0) },
         clientProvider: @escaping @Sendable () -> GoogleOAuthClient? = { GoogleDriveSettings.client() },
         connectedRecorder: @escaping @Sendable (Bool) -> Void = { GoogleDriveSettings.setConnected($0) }) {
        self.store = store
        self.transport = transport
        self.sleeper = sleeper
        self.clientProvider = clientProvider
        self.connectedRecorder = connectedRecorder
    }

    static func sleep(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: Status

    func loadTokens() -> GoogleOAuthTokens? {
        if !loaded {
            tokens = try? store.load()
            loaded = true
        }
        return tokens
    }

    func isConnected() -> Bool {
        guard let tokens = loadTokens() else { return false }
        return !tokens.refreshToken.isEmpty || !tokens.accessToken.isEmpty
    }

    func accountEmail() -> String? { loadTokens()?.email }

    func storedScope() -> String? { loadTokens()?.scope }

    /// Persist the OAuth client ID/secret. Changing the client ID invalidates
    /// tokens minted by the previous client, so they are cleared.
    func configure(clientID: String, clientSecret: String) async throws {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            throw GoogleDriveError.oauth("an OAuth client ID is required")
        }
        let previous = clientProvider()?.clientID
        GoogleDriveSettings.save(clientID: id, clientSecret: clientSecret)
        if let previous, previous != id {
            try? await clearTokens()
        }
    }

    // MARK: Connect

    /// Run the complete desktop OAuth flow: PKCE verifier/challenge, loopback
    /// listener on 127.0.0.1, system-browser consent, state check, code
    /// exchange, and token storage. `openURL` is injected so the UI can call
    /// NSWorkspace on the main actor and tests can simulate the browser.
    func connect(openURL: @escaping @Sendable (URL) async -> Bool,
                 timeout: TimeInterval = 300) async throws -> GoogleOAuthTokens {
        guard let client = clientProvider() else { throw GoogleDriveError.notConfigured }
        let server = try GoogleOAuthLoopbackServer()
        defer { server.stop() }

        let redirectURI = "http://127.0.0.1:\(server.port)"
        let verifier = GoogleOAuthPKCE.randomCodeVerifier()
        let challenge = GoogleOAuthPKCE.challenge(for: verifier)
        let state = GoogleOAuthPKCE.randomCodeVerifier()
        guard let url = GoogleDriveOAuth.authorizationURL(
            clientID: client.clientID, redirectURI: redirectURI,
            state: state, codeChallenge: challenge) else {
            throw GoogleDriveError.oauth("could not build the authorization URL")
        }
        guard await openURL(url) else {
            throw GoogleDriveError.oauth("could not open the system browser")
        }
        let callback = try await server.waitForCallback(timeout: timeout)
        if let error = callback.error {
            let detail = (callback.errorDescription?.isEmpty == false)
                ? callback.errorDescription! : error
            throw GoogleDriveError.oauth(detail)
        }
        guard callback.state == state else { throw GoogleDriveError.stateMismatch }
        guard let code = callback.code, !code.isEmpty else {
            throw GoogleDriveError.oauth("Google did not return an authorization code")
        }

        var form: [(String, String)] = [
            ("client_id", client.clientID),
            ("code", code),
            ("code_verifier", verifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", redirectURI),
        ]
        if !client.clientSecret.isEmpty { form.append(("client_secret", client.clientSecret)) }
        let data = try await postForm(GoogleDriveOAuth.tokenEndpoint, form: form)
        var parsed = try parseTokenResponse(data, previous: nil)
        guard !parsed.refreshToken.isEmpty else {
            throw GoogleDriveError.oauth(
                "Google did not return a refresh token. Remove cowcat.ai from your Google Account's third-party access and connect again.")
        }
        // Record the granted scope exactly as Google reports it.
        if parsed.scope.isEmpty { parsed.scope = GoogleDriveOAuth.scope }
        tokens = parsed
        loaded = true
        try store.save(parsed)
        connectedRecorder(true)
        return parsed
    }

    // MARK: Access tokens

    /// A non-expired access token, refreshing it first when it is within the
    /// safety window. Throws `.notConnected` / `.reconnect` with a plain
    /// message the tool can relay to the model and user.
    func validAccessToken() async throws -> String {
        guard let current = loadTokens() else { throw GoogleDriveError.notConnected }
        if current.expiresAt > Date() { return current.accessToken }
        return try await refreshAccessToken()
    }

    /// Exchange the refresh token for a new access token. Concurrent callers
    /// share one in-flight refresh.
    func refreshAccessToken() async throws -> String {
        if let task = refreshTask {
            return try await task.value.accessToken
        }
        let task = Task { try await self.performRefresh() }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value.accessToken
    }

    private func performRefresh() async throws -> GoogleOAuthTokens {
        guard let client = clientProvider() else { throw GoogleDriveError.notConfigured }
        guard let current = loadTokens(), !current.refreshToken.isEmpty else {
            throw GoogleDriveError.notConnected
        }
        var form: [(String, String)] = [
            ("client_id", client.clientID),
            ("grant_type", "refresh_token"),
            ("refresh_token", current.refreshToken),
        ]
        if !client.clientSecret.isEmpty { form.append(("client_secret", client.clientSecret)) }
        do {
            let data = try await postForm(GoogleDriveOAuth.tokenEndpoint, form: form)
            let updated = try parseTokenResponse(data, previous: current)
            tokens = updated
            loaded = true
            try? store.save(updated)
            connectedRecorder(true)
            return updated
        } catch GoogleDriveError.oauth(let message)
                    where message.lowercased().contains("invalid_grant") {
            try? await clearTokens()
            throw GoogleDriveError.reconnect
        }
    }

    // MARK: Disconnect / account metadata

    /// Revoke at Google (RFC 7009-style endpoint) and delete the local
    /// Keychain item. Local deletion happens even when revocation fails, so
    /// Disconnect always ends with no token on this Mac.
    func disconnect(revoke: Bool = true) async {
        if revoke, let current = loadTokens() {
            let token = !current.refreshToken.isEmpty ? current.refreshToken : current.accessToken
            if !token.isEmpty {
                _ = try? await postForm(GoogleDriveOAuth.revokeEndpoint,
                                        form: [("token", token)])
            }
        }
        try? await clearTokens()
    }

    func updateEmail(_ email: String) async {
        guard var current = loadTokens() else { return }
        current.email = email
        tokens = current
        loaded = true
        try? store.save(current)
    }

    private func clearTokens() async throws {
        tokens = nil
        loaded = true
        try store.delete()
        connectedRecorder(false)
    }

    // MARK: HTTP

    private func postForm(_ urlString: String, form: [(String, String)]) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw GoogleDriveError.transport("invalid OAuth endpoint URL")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("cowcat.ai/\(AppVersionInfo.version)", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(form.map {
            "\(GoogleDriveOAuth.formEncode($0.0))=\(GoogleDriveOAuth.formEncode($0.1))"
        }.joined(separator: "&").utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            throw GoogleDriveError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw GoogleDriveError.transport("no HTTP response from Google")
        }
        guard (200..<300).contains(http.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = (object?["error"] as? String) ?? "http_\(http.statusCode)"
            let detail = (object?["error_description"] as? String) ?? ""
            throw GoogleDriveError.oauth(detail.isEmpty ? code : "\(code): \(detail)")
        }
        return data
    }

    private func parseTokenResponse(_ data: Data, previous: GoogleOAuthTokens?) throws -> GoogleOAuthTokens {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty else {
            throw GoogleDriveError.oauth("Google returned an unexpected token response")
        }
        let expiresIn = (object["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        let refresh = (object["refresh_token"] as? String) ?? previous?.refreshToken ?? ""
        let scope = (object["scope"] as? String) ?? previous?.scope ?? GoogleDriveOAuth.scope
        let tokenType = (object["token_type"] as? String) ?? "Bearer"
        // Refresh a little early so an in-flight call never races expiry.
        let lifetime = max(60, expiresIn - 120)
        return GoogleOAuthTokens(accessToken: access, refreshToken: refresh,
                                 expiresAt: Date().addingTimeInterval(lifetime),
                                 scope: scope, tokenType: tokenType,
                                 email: previous?.email)
    }
}
