import Foundation

// MARK: - OAuth 2.0 desktop flow, PKCE, loopback listener, token lifecycle

extension GoogleDriveSelfTest {
    static func runOAuthChecks(_ c: inout [String: Bool]) async {
        pkceChecks(&c)
        await loopbackChecks(&c)
        await connectChecks(&c)
        await refreshChecks(&c)
        await disconnectChecks(&c)
        await configureChecks(&c)
        settingsChecks(&c)
    }

    // MARK: PKCE and authorization request

    private static func pkceChecks(_ c: inout [String: Bool]) {
        // RFC 7636 Appendix B test vector.
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        c["pkce_rfc7636_challenge_vector"] =
            GoogleOAuthPKCE.challenge(for: verifier) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let v1 = GoogleOAuthPKCE.randomCodeVerifier()
        let v2 = GoogleOAuthPKCE.randomCodeVerifier()
        c["pkce_verifier_shape"] = v1.count == 86
            && v1.count >= 43 && v1.count <= 128
            && v1.unicodeScalars.allSatisfy { allowed.contains($0) }
        c["pkce_verifier_random"] = v1 != v2
        c["pkce_base64url_no_padding"] =
            GoogleOAuthPKCE.base64URL(Data([0xfb, 0xff])) == "-_8"
            && GoogleOAuthPKCE.base64URL(Data([0x00])) == "AA"
        c["pkce_challenge_s256_length"] = GoogleOAuthPKCE.challenge(for: v1).count == 43
        c["form_encode_rfc3986"] =
            GoogleDriveOAuth.formEncode("a b+c/d:e~f.g-h_i") == "a%20b%2Bc%2Fd%3Ae~f.g-h_i"

        if let url = GoogleDriveOAuth.authorizationURL(
            clientID: "cid.apps.googleusercontent.com",
            redirectURI: "http://127.0.0.1:51234", state: "state-1",
            codeChallenge: "challenge-1", loginHint: "user@example.invalid"),
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = components.queryItems {
            var q: [String: String] = [:]
            for item in items { q[item.name] = item.value ?? "" }
            c["auth_url_endpoint"] = components.scheme == "https"
                && components.host == "accounts.google.com"
                && components.path == "/o/oauth2/v2/auth"
            c["auth_url_params"] = q["client_id"] == "cid.apps.googleusercontent.com"
                && q["redirect_uri"] == "http://127.0.0.1:51234"
                && q["response_type"] == "code"
                && q["scope"] == "https://www.googleapis.com/auth/drive"
                && q["code_challenge"] == "challenge-1"
                && q["code_challenge_method"] == "S256"
                && q["state"] == "state-1"
                && q["access_type"] == "offline"
                && q["prompt"] == "consent"
                && q["login_hint"] == "user@example.invalid"
            let bare = GoogleDriveOAuth.authorizationURL(
                clientID: "cid", redirectURI: "http://127.0.0.1:1",
                state: "s", codeChallenge: "c")
            c["auth_url_no_login_hint"] = bare != nil
                && !(bare?.absoluteString.contains("login_hint") ?? true)
        } else {
            c["auth_url_endpoint"] = false
            c["auth_url_params"] = false
            c["auth_url_no_login_hint"] = false
        }

        // Redirect parsing.
        let ok = GoogleOAuthLoopbackServer.parseCallback("/?code=abc%2B1&state=xyz")
        c["callback_parse_success"] = ok.code == "abc+1" && ok.state == "xyz" && ok.error == nil
        let withoutSlash = GoogleOAuthLoopbackServer.parseCallback("?code=x&state=y")
        c["callback_parse_no_leading_slash"] = withoutSlash.code == "x" && withoutSlash.state == "y"
        let err = GoogleOAuthLoopbackServer.parseCallback(
            "/?error=access_denied&error_description=User%20denied")
        c["callback_parse_error"] = err.code == nil && err.error == "access_denied"
            && err.errorDescription == "User denied"
        let bad = GoogleOAuthLoopbackServer.parseCallback("")
        c["callback_parse_malformed"] = bad.error == "invalid_request" && bad.code == nil
    }

    // MARK: Real loopback listener on 127.0.0.1

    private static func loopbackChecks(_ c: inout [String: Bool]) async {
        // Wait registered before the browser redirect lands.
        if let server = try? GoogleOAuthLoopbackServer() {
            c["loopback_binds_ephemeral_port"] = server.port > 0 && server.port < 65535
            let waiter = Task { try await server.waitForCallback(timeout: 10) }
            try? await Task.sleep(nanoseconds: 50_000_000)
            let reply = await GDTestLoopback.get(port: server.port,
                                                 target: "/?code=loop-code&state=loop-state")
            let callback = try? await waiter.value
            server.stop()
            c["loopback_round_trip_callback"] = callback?.code == "loop-code"
                && callback?.state == "loop-state" && callback?.error == nil
            c["loopback_round_trip_http"] = reply?.status == 200
                && (reply?.body.contains("Google Drive is connected") ?? false)
        } else {
            c["loopback_binds_ephemeral_port"] = false
            c["loopback_round_trip_callback"] = false
            c["loopback_round_trip_http"] = false
        }

        // The redirect arrives before waitForCallback is called; it is buffered.
        if let server = try? GoogleOAuthLoopbackServer() {
            let reply = await GDTestLoopback.get(port: server.port,
                                                 target: "/?code=early&state=early-state")
            let callback = try? await server.waitForCallback(timeout: 5)
            server.stop()
            c["loopback_early_callback_buffered"] = reply?.status == 200
                && callback?.code == "early" && callback?.state == "early-state"
        } else {
            c["loopback_early_callback_buffered"] = false
        }

        // Error redirect: 400 page + structured error callback.
        if let server = try? GoogleOAuthLoopbackServer() {
            let reply = await GDTestLoopback.get(
                port: server.port,
                target: "/?error=access_denied&error_description=User%20cancelled")
            let callback = try? await server.waitForCallback(timeout: 5)
            server.stop()
            c["loopback_error_redirect"] = reply?.status == 400
                && (reply?.body.contains("did not complete") ?? false)
                && callback?.error == "access_denied"
                && callback?.errorDescription == "User cancelled"
        } else {
            c["loopback_error_redirect"] = false
        }

        if let server = try? GoogleOAuthLoopbackServer() {
            var timedOut = false
            do { _ = try await server.waitForCallback(timeout: 0.05) }
            catch GoogleDriveError.timeout { timedOut = true }
            catch {}
            server.stop()
            c["loopback_timeout"] = timedOut
        } else {
            c["loopback_timeout"] = false
        }

        if let server = try? GoogleOAuthLoopbackServer() {
            let waiter = Task { try await server.waitForCallback(timeout: 10) }
            try? await Task.sleep(nanoseconds: 40_000_000)
            server.cancel()
            var cancelled = false
            do { _ = try await waiter.value }
            catch GoogleDriveError.oauth(let message) { cancelled = message.contains("cancelled") }
            catch {}
            server.stop()
            c["loopback_cancel"] = cancelled
        } else {
            c["loopback_cancel"] = false
        }
    }

    // MARK: Authorization code exchange

    private static func connectChecks(_ c: inout [String: Bool]) async {
        // Full flow: PKCE, browser, loopback, code exchange, token store.
        do {
            let browser = GDTestBrowser()
            let outcome = await GDFixture.runConnect(browser: browser)
            let q = GDReq.query(outcome.openedURLs.first)
            let tokenReq = outcome.requests.first
            let form = tokenReq.map(GDReq.formBody) ?? [:]
            let verifier = form["code_verifier"] ?? ""
            c["connect_authorization_opened"] = outcome.openedURLs.count == 1
                && outcome.openedURLs.first?.host == "accounts.google.com"
                && outcome.openedURLs.first?.path == "/o/oauth2/v2/auth"
            c["connect_authorization_params"] = q["response_type"] == "code"
                && q["scope"] == GoogleDriveOAuth.scope
                && q["access_type"] == "offline"
                && q["prompt"] == "consent"
                && q["code_challenge_method"] == "S256"
                && (q["code_challenge"] ?? "").count == 43
                && !(q["state"] ?? "").isEmpty
                && (q["redirect_uri"] ?? "").hasPrefix("http://127.0.0.1:")
                && q["client_id"] == GDFixture.clientID
            c["connect_pkce_verifier_matches_challenge"] = !verifier.isEmpty
                && GoogleOAuthPKCE.challenge(for: verifier) == q["code_challenge"]
            c["connect_token_request"] = outcome.requests.count == 1
                && tokenReq?.httpMethod == "POST"
                && tokenReq?.url?.absoluteString == "https://oauth2.googleapis.com/token"
                && (tokenReq?.value(forHTTPHeaderField: "Content-Type") ?? "")
                    .hasPrefix("application/x-www-form-urlencoded")
                && form["grant_type"] == "authorization_code"
                && form["client_id"] == GDFixture.clientID
                && form["client_secret"] == GDFixture.clientSecret
                && form["code"] == "test-code"
                && form["redirect_uri"] == q["redirect_uri"]
            c["connect_tokens_stored"] = outcome.tokens?.accessToken == "ya29.connected"
                && outcome.tokens?.refreshToken == "1//connected-refresh"
                && outcome.tokens?.scope == GoogleDriveOAuth.scope
                && outcome.storeContents == outcome.tokens
                && outcome.connectedFlags == [true]
            c["connect_succeeds_without_error"] = outcome.error == nil
        }

        // User denies consent.
        do {
            let outcome = await GDFixture.runConnect(
                browser: GDTestBrowser(callbackError: "access_denied"))
            c["connect_denied_oauth_error"] = GDFixture.driveErrorKind(outcome.error) == "oauth"
                && GDFixture.errorText(outcome.error).contains("User denied")
                && outcome.requests.isEmpty
                && outcome.storeContents == nil
                && outcome.connectedFlags.isEmpty
        }

        // Redirect state does not match the request state.
        do {
            let outcome = await GDFixture.runConnect(
                browser: GDTestBrowser(stateOverride: "wrong-state"))
            c["connect_state_mismatch"] = GDFixture.driveErrorKind(outcome.error) == "stateMismatch"
                && outcome.requests.isEmpty
                && outcome.storeContents == nil
                && outcome.connectedFlags.isEmpty
        }

        // Google did not return a refresh token.
        do {
            let outcome = await GDFixture.runConnect(
                browser: GDTestBrowser(),
                handler: { _, _ in GDFixture.json(GDFixture.tokenJSON(refresh: nil)) })
            c["connect_requires_refresh_token"] = GDFixture.driveErrorKind(outcome.error) == "oauth"
                && GDFixture.errorText(outcome.error).contains("refresh token")
                && outcome.storeContents == nil
                && outcome.connectedFlags.isEmpty
        }

        // Token endpoint answered without an access token.
        do {
            let outcome = await GDFixture.runConnect(
                browser: GDTestBrowser(),
                handler: { _, _ in GDFixture.json(["scope": GoogleDriveOAuth.scope]) })
            c["connect_unexpected_token_response"] = GDFixture.driveErrorKind(outcome.error) == "oauth"
                && GDFixture.errorText(outcome.error).contains("unexpected token response")
                && outcome.storeContents == nil
        }

        // No OAuth client configured.
        do {
            let outcome = await GDFixture.runConnect(browser: GDTestBrowser(), client: nil)
            c["connect_not_configured"] = GDFixture.driveErrorKind(outcome.error) == "notConfigured"
                && outcome.openedURLs.isEmpty && outcome.requests.isEmpty
        }

        // Browser refuses to open the consent URL.
        do {
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let store = InMemoryGoogleDriveTokenStore()
            let auth = GDFixture.auth(transport: transport, store: store)
            var caught: Error?
            do { _ = try await auth.connect(openURL: { _ in false }, timeout: 2) }
            catch { caught = error }
            c["connect_browser_open_failure"] = GDFixture.driveErrorKind(caught) == "oauth"
                && GDFixture.errorText(caught).contains("could not open the system browser")
                && transport.count == 0
        }

        // Short expires_in is clamped so the refresh safety window never
        // produces an already-expired token.
        do {
            let outcome = await GDFixture.runConnect(
                browser: GDTestBrowser(),
                handler: { _, _ in GDFixture.json(GDFixture.tokenJSON(expiresIn: 30)) })
            let expiresAt = outcome.tokens?.expiresAt ?? .distantPast
            c["connect_short_expiry_lifetime_floor"] = outcome.tokens != nil
                && expiresAt > Date().addingTimeInterval(30)
                && expiresAt < Date().addingTimeInterval(90)
        }
    }

    // MARK: Access-token refresh

    private static func refreshChecks(_ c: inout [String: Bool]) async {
        // An unexpired token is used as-is.
        do {
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens(expiresIn: 3600))
            let auth = GDFixture.auth(transport: transport, store: store)
            let token = try? await auth.validAccessToken()
            c["valid_token_no_refresh"] = token == "ya29.test-access" && transport.count == 0
        }

        // An expired token refreshes; refresh_token, scope and email are kept.
        do {
            let transport = GDTestTransport { _, _ in
                GDFixture.json(["access_token": "ya29.refreshed",
                                "expires_in": 3600, "token_type": "Bearer"])
            }
            let connected = GDTestBox<[Bool]>([])
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.expiredTokens())
            let auth = GDFixture.auth(transport: transport, store: store, connected: connected)
            let token = try? await auth.validAccessToken()
            let saved = try? store.load()
            let request = transport.requests.first
            let form = request.map(GDReq.formBody) ?? [:]
            c["refresh_on_expired_token"] = token == "ya29.refreshed"
                && transport.count == 1
                && request?.httpMethod == "POST"
                && request?.url?.absoluteString == "https://oauth2.googleapis.com/token"
                && form["grant_type"] == "refresh_token"
                && form["refresh_token"] == "1//test-refresh"
                && form["client_id"] == GDFixture.clientID
                && form["client_secret"] == GDFixture.clientSecret
            c["refresh_keeps_refresh_token_scope_email"] = saved?.refreshToken == "1//test-refresh"
                && saved?.accessToken == "ya29.refreshed"
                && saved?.scope == GoogleDriveOAuth.scope
                && saved?.email == GDFixture.email
                && (saved?.expiresAt ?? .distantPast) > Date()
            c["refresh_marks_connected"] = connected.get() == [true]
        }

        // Revoked refresh token: tokens cleared, user asked to reconnect.
        do {
            let transport = GDTestTransport { _, _ in
                GDFixture.json(["error": "invalid_grant",
                                "error_description": "Token has been expired or revoked."],
                               status: 400)
            }
            let connected = GDTestBox<[Bool]>([])
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.expiredTokens())
            let auth = GDFixture.auth(transport: transport, store: store, connected: connected)
            var caught: Error?
            do { _ = try await auth.validAccessToken() }
            catch { caught = error }
            let connectedNow = await auth.isConnected()
            let saved = try? store.load()
            c["invalid_grant_requires_reconnect"] = GDFixture.driveErrorKind(caught) == "reconnect"
                && GDFixture.errorText(caught).contains("Connect Google Drive again")
            c["invalid_grant_clears_tokens"] = saved == nil
                && connected.get() == [false] && !connectedNow
        }

        // No stored tokens.
        do {
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let store = InMemoryGoogleDriveTokenStore()
            let auth = GDFixture.auth(transport: transport, store: store)
            var caught: Error?
            do { _ = try await auth.validAccessToken() }
            catch { caught = error }
            let isConn = await auth.isConnected()
            let email = await auth.accountEmail()
            let scope = await auth.storedScope()
            c["not_connected_error"] = GDFixture.driveErrorKind(caught) == "notConnected"
                && GDFixture.errorText(caught).contains("not connected")
                && transport.count == 0
            c["empty_store_state"] = !isConn && email == nil && scope == nil
        }

        // Tokens exist but no OAuth client is configured.
        do {
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.expiredTokens())
            let auth = GDFixture.auth(transport: transport, store: store, client: nil)
            var caught: Error?
            do { _ = try await auth.validAccessToken() }
            catch { caught = error }
            c["refresh_without_client_not_configured"] =
                GDFixture.driveErrorKind(caught) == "notConfigured" && transport.count == 0
        }

        // Concurrent callers share one in-flight refresh.
        do {
            let transport = GDTestTransport { _, _ in
                try await Task.sleep(nanoseconds: 120_000_000)
                return GDFixture.json(["access_token": "ya29.shared", "expires_in": 3600])
            }
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.expiredTokens())
            let auth = GDFixture.auth(transport: transport, store: store)
            async let first = auth.refreshAccessToken()
            async let second = auth.refreshAccessToken()
            let values = try? await [first, second]
            c["refresh_single_flight"] = values == ["ya29.shared", "ya29.shared"]
                && transport.count == 1
        }

        // Account label persists with the tokens.
        do {
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens())
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let auth = GDFixture.auth(transport: transport, store: store)
            await auth.updateEmail("new@example.invalid")
            let email = await auth.accountEmail()
            let saved = try? store.load()
            c["update_email_persists"] = email == "new@example.invalid"
                && saved?.email == "new@example.invalid"
                && saved?.accessToken == "ya29.test-access"
        }
    }

    // MARK: Disconnect / revoke

    private static func disconnectChecks(_ c: inout [String: Bool]) async {
        do {
            let transport = GDTestTransport { _, _ in GDFixture.empty(status: 200) }
            let connected = GDTestBox<[Bool]>([])
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens())
            let auth = GDFixture.auth(transport: transport, store: store, connected: connected)
            await auth.disconnect()
            let request = transport.requests.first
            let form = request.map(GDReq.formBody) ?? [:]
            let isConn = await auth.isConnected()
            let saved = try? store.load()
            c["disconnect_revokes_refresh_token"] = transport.count == 1
                && request?.httpMethod == "POST"
                && request?.url?.absoluteString == "https://oauth2.googleapis.com/revoke"
                && form["token"] == "1//test-refresh"
                && (request?.value(forHTTPHeaderField: "Content-Type") ?? "")
                    .hasPrefix("application/x-www-form-urlencoded")
            c["disconnect_clears_local_tokens"] = saved == nil
                && connected.get().last == false && !isConn
        }
        do {
            // Revocation failure still deletes the local token.
            let transport = GDTestTransport { _, _ in
                GDFixture.json(["error": "server_error"], status: 500)
            }
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens())
            let auth = GDFixture.auth(transport: transport, store: store)
            await auth.disconnect()
            let saved = try? store.load()
            c["disconnect_clears_when_revoke_fails"] = saved == nil && transport.count == 1
        }
        do {
            // Access-token-only sessions revoke the access token.
            let transport = GDTestTransport { _, _ in GDFixture.empty(status: 200) }
            let store = InMemoryGoogleDriveTokenStore(
                tokens: GDFixture.tokens(access: "ya29.only", refresh: ""))
            let auth = GDFixture.auth(transport: transport, store: store)
            await auth.disconnect()
            let form = transport.requests.first.map(GDReq.formBody) ?? [:]
            c["disconnect_revokes_access_token_when_no_refresh"] =
                form["token"] == "ya29.only" && (try? store.load()) == nil
        }
        do {
            // revoke: false only drops local state.
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens())
            let auth = GDFixture.auth(transport: transport, store: store)
            await auth.disconnect(revoke: false)
            c["disconnect_without_revoke"] = transport.count == 0 && (try? store.load()) == nil
        }
    }

    // MARK: Client configuration (touches UserDefaults; restored)

    private static func configureChecks(_ c: inout [String: Bool]) async {
        let defaults = UserDefaults.standard
        let oldID = defaults.object(forKey: GoogleDriveSettings.clientIDKey)
        let oldSecret = defaults.object(forKey: GoogleDriveSettings.clientSecretKey)
        let oldConnected = defaults.object(forKey: GoogleDriveSettings.connectedKey)
        let oldEmail = defaults.object(forKey: GoogleDriveSettings.connectedEmailKey)
        defer {
            if let oldID { defaults.set(oldID, forKey: GoogleDriveSettings.clientIDKey) }
            else { defaults.removeObject(forKey: GoogleDriveSettings.clientIDKey) }
            if let oldSecret { defaults.set(oldSecret, forKey: GoogleDriveSettings.clientSecretKey) }
            else { defaults.removeObject(forKey: GoogleDriveSettings.clientSecretKey) }
            if let oldConnected { defaults.set(oldConnected, forKey: GoogleDriveSettings.connectedKey) }
            else { defaults.removeObject(forKey: GoogleDriveSettings.connectedKey) }
            if let oldEmail { defaults.set(oldEmail, forKey: GoogleDriveSettings.connectedEmailKey) }
            else { defaults.removeObject(forKey: GoogleDriveSettings.connectedEmailKey) }
        }

        do {
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens())
            let auth = GDFixture.auth(transport: transport, store: store)
            var caught: Error?
            do { try await auth.configure(clientID: "   ", clientSecret: "x") }
            catch { caught = error }
            c["configure_rejects_empty_client"] = GDFixture.driveErrorKind(caught) == "oauth"
                && GDFixture.errorText(caught).contains("client ID")
                && transport.count == 0
        }

        do {
            // A changed client ID invalidates tokens minted by the old client.
            let transport = GDTestTransport { _, _ in GDFixture.unexpected }
            let store = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens())
            let provider = GDTestBox<GoogleOAuthClient?>(
                GoogleOAuthClient(clientID: "old-client.apps.googleusercontent.com",
                                  clientSecret: ""))
            let connected = GDTestBox<[Bool]>([])
            let auth = GoogleDriveAuth(
                store: store, transport: transport.transport,
                sleeper: { _ in },
                clientProvider: { provider.get() },
                connectedRecorder: { flag in connected.mutate { $0.append(flag) } })
            try? await auth.configure(clientID: "new-client.apps.googleusercontent.com",
                                      clientSecret: " new-secret ")
            let saved = try? store.load()
            let isConn = await auth.isConnected()
            let client = GoogleDriveSettings.client()
            c["configure_changed_client_clears_tokens"] = saved == nil && !isConn
                && connected.get() == [false]
                && client?.clientID == "new-client.apps.googleusercontent.com"
                && client?.clientSecret == "new-secret"

            // The same client ID keeps existing tokens.
            let store2 = InMemoryGoogleDriveTokenStore(tokens: GDFixture.tokens())
            let auth2 = GoogleDriveAuth(
                store: store2, transport: transport.transport,
                sleeper: { _ in },
                clientProvider: { GoogleDriveSettings.client() },
                connectedRecorder: { _ in })
            try? await auth2.configure(clientID: "new-client.apps.googleusercontent.com",
                                       clientSecret: "new-secret")
            let kept = try? store2.load()
            c["configure_same_client_keeps_tokens"] = kept != nil
                && kept?.accessToken == "ya29.test-access"
        }
    }

    // MARK: Non-secret settings (isolated UserDefaults suite)

    private static func settingsChecks(_ c: inout [String: Bool]) {
        let suiteName = "cowcat.gdselftest.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            c["settings_client_trimmed"] = false
            return
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        GoogleDriveSettings.save(clientID: "  cid  ", clientSecret: " sec ", defaults: suite)
        let client = GoogleDriveSettings.client(defaults: suite)
        c["settings_client_trimmed"] = client?.clientID == "cid"
            && client?.clientSecret == "sec"
        GoogleDriveSettings.setConnected(true, defaults: suite)
        GoogleDriveSettings.setConnectedEmail("user@example.invalid", defaults: suite)
        c["settings_mirror_roundtrip"] = suite.bool(forKey: GoogleDriveSettings.connectedKey)
            && suite.string(forKey: GoogleDriveSettings.connectedEmailKey) == "user@example.invalid"
        GoogleDriveSettings.setConnected(false, defaults: suite)
        c["settings_disconnect_clears_email"] =
            suite.object(forKey: GoogleDriveSettings.connectedEmailKey) == nil
            && !suite.bool(forKey: GoogleDriveSettings.connectedKey)
        GoogleDriveSettings.save(clientID: "   ", clientSecret: "", defaults: suite)
        c["settings_blank_client_is_nil"] = GoogleDriveSettings.client(defaults: suite) == nil
        GoogleDriveSettings.save(clientID: "cid", clientSecret: "sec", defaults: suite)
        GoogleDriveSettings.setConnected(true, defaults: suite)
        GoogleDriveSettings.setConnectedEmail(nil, defaults: suite)
        GoogleDriveSettings.clearClient(defaults: suite)
        c["settings_clear_client"] = GoogleDriveSettings.client(defaults: suite) == nil
            && suite.object(forKey: GoogleDriveSettings.connectedKey) == nil
            && suite.object(forKey: GoogleDriveSettings.connectedEmailKey) == nil
    }
}
