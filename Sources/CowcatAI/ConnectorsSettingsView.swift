import AppKit
import SwiftUI

/// Main-actor state for Settings → Connectors. Wraps `GoogleDriveAuth` with
/// published fields the SwiftUI sheet observes and keeps the non-secret
/// `GoogleDriveSettings` mirror (connected flag + display email) in sync.
@MainActor
final class GoogleDriveConnectionModel: ObservableObject {
    static let shared = GoogleDriveConnectionModel()

    @Published var clientID: String = ""
    @Published var clientSecret: String = ""
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var email: String?
    @Published private(set) var grantedScope: String?
    @Published private(set) var isBusy: Bool = false
    @Published var errorText: String?
    @Published private(set) var statusText: String = ""

    private let auth: GoogleDriveAuth

    init(auth: GoogleDriveAuth = .shared) {
        self.auth = auth
    }

    var isConfigured: Bool {
        !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Load client config + token state. Called when the Connectors tab
    /// appears and once at launch (so the Drive tool schemas are offered on
    /// the first chat turn after a restart).
    func refresh() async {
        let client = GoogleDriveSettings.client()
        clientID = client?.clientID ?? ""
        clientSecret = client?.clientSecret ?? ""
        // Never touch the Keychain until an OAuth client is configured: a Mac
        // that never set up Drive has no item to read and no reason to show a
        // Keychain prompt after the app is rebuilt.
        guard client != nil else {
            isConnected = false
            email = nil
            grantedScope = nil
            GoogleDriveSettings.setConnected(false)
            return
        }
        let connected = await auth.isConnected()
        isConnected = connected
        GoogleDriveSettings.setConnected(connected)
        if connected {
            email = await auth.accountEmail() ?? GoogleDriveSettings.connectedEmail
            grantedScope = await auth.storedScope()
        } else {
            email = nil
            grantedScope = nil
        }
    }

    /// Persist the OAuth client ID/secret. A changed client ID clears tokens
    /// because refresh tokens are bound to the client that minted them.
    @discardableResult
    func saveClient() async -> Bool {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            errorText = "Enter the OAuth client ID from a Google Cloud Desktop app client."
            return false
        }
        do {
            try await auth.configure(clientID: id, clientSecret: secret)
            clientID = id
            clientSecret = secret
            errorText = nil
            await refresh()
            return true
        } catch {
            errorText = error.localizedDescription
            return false
        }
    }

    /// Save the client, open Google's consent page in the system browser, and
    /// wait for the loopback callback. On success, fetch the account email
    /// (about.get) for display and store it with the tokens.
    func connect() async {
        guard !isBusy else { return }
        // Mark busy before the first await: saveClient() suspends on the auth
        // actor, and a second click in that window used to start a second
        // OAuth loopback flow.
        isBusy = true
        defer { isBusy = false }
        errorText = nil
        guard await saveClient() else { return }
        statusText = "Waiting for Google sign-in in your browser…"
        do {
            _ = try await auth.connect(openURL: { url in
                await MainActor.run { NSWorkspace.shared.open(url) }
            })
            let client = GoogleDriveClient(auth: auth)
            var accountEmail: String?
            if let about = try? await client.about(),
               let user = about["user"] as? [String: Any] {
                accountEmail = user["emailAddress"] as? String
            }
            if let accountEmail, !accountEmail.isEmpty {
                await auth.updateEmail(accountEmail)
                GoogleDriveSettings.setConnectedEmail(accountEmail)
            }
            await refresh()
            statusText = "Connected."
        } catch {
            await refresh()
            errorText = error.localizedDescription
            statusText = ""
        }
    }

    /// Revoke the token at Google and remove it from the login Keychain.
    func disconnect() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        await auth.disconnect(revoke: true)
        await refresh()
        errorText = nil
        statusText = "Disconnected. Google access was revoked and the local token was removed."
    }
}

/// Settings → Connectors. Contains the Google Drive connector: bring-your-own
/// Google Cloud Desktop-app OAuth client, Connect/Disconnect, granted scope,
/// and the setup checklist with links to Google's own documentation.
struct ConnectorsSettingsView: View {
    @StateObject private var drive = GoogleDriveConnectionModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsSectionHeader(title: "Google Drive")
            HStack(spacing: 8) {
                Image(systemName: statusIcon)
                    .foregroundStyle(statusColor)
                Text(statusLine)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textPrimary)
                    .accessibilityIdentifier("settings.connectors.googleDrive.status")
                Spacer(minLength: 0)
            }
            if let scope = drive.grantedScope, !scope.isEmpty {
                SettingsNote("Granted scope: \(scope)")
            }

            SettingsRow(label: "OAuth client ID") {
                TextField("1234567890-xxxx.apps.googleusercontent.com",
                          text: $drive.clientID)
                    .textFieldStyle(.roundedBorder)
                    .font(AppTheme.Text.label)
                    .frame(width: 380)
                    .accessibilityLabel("Google OAuth client ID")
                    .accessibilityIdentifier("settings.connectors.googleDrive.clientID")
            }
            SettingsRow(label: "OAuth client secret") {
                SecureField("Desktop app client secret (optional)", text: $drive.clientSecret)
                    .textFieldStyle(.roundedBorder)
                    .font(AppTheme.Text.label)
                    .frame(width: 380)
                    .accessibilityLabel("Google OAuth client secret")
                    .accessibilityIdentifier("settings.connectors.googleDrive.clientSecret")
            }
            HStack(spacing: 8) {
                Button("Save client") {
                    Task { await drive.saveClient() }
                }
                .disabled(drive.isBusy || !drive.isConfigured)
                .accessibilityIdentifier("settings.connectors.googleDrive.save")

                Button(drive.isConnected ? "Reconnect…" : "Connect…") {
                    Task { await drive.connect() }
                }
                .disabled(drive.isBusy || !drive.isConfigured)
                .accessibilityIdentifier("settings.connectors.googleDrive.connect")

                if drive.isConnected {
                    Button("Disconnect") {
                        Task { await drive.disconnect() }
                    }
                    .disabled(drive.isBusy)
                    .accessibilityIdentifier("settings.connectors.googleDrive.disconnect")
                }

                if drive.isBusy {
                    ProgressView().controlSize(.small)
                }
            }
            if !drive.statusText.isEmpty {
                SettingsNote(drive.statusText)
            }
            if let error = drive.errorText {
                Text(error)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.connectors.googleDrive.error")
            }

            Divider()

            SettingsSectionHeader(title: "Set up your Google Cloud client")
            SettingsNote("1. In Google Cloud Console, create or choose a project and enable the Google Drive API.")
            SettingsNote("2. Configure the OAuth consent screen (External). Add your own Google account under Test users while the app is in Testing.")
            SettingsNote("3. Add the scope https://www.googleapis.com/auth/drive to the consent screen (Data access). This is a restricted scope: public distribution needs Google OAuth verification and an annual CASA security assessment; Testing mode works for test users without verification.")
            SettingsNote("4. Create credentials → OAuth client ID → Application type: Desktop app. Copy the client ID (and client secret) into the fields above, then click Connect. Google's consent page opens in your default browser and returns to a one-shot listener on 127.0.0.1.")
            SettingsNote("Tokens are stored in the login Keychain under ai.cowcat.google-drive; the client ID and desktop client secret (not confidential per Google) live in app preferences. Disconnect revokes the grant at Google and deletes the local token.")
            HStack(spacing: 8) {
                Button("Google Cloud credentials") {
                    if let url = URL(string: "https://console.cloud.google.com/apis/credentials") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button("Drive API reference") {
                    if let url = URL(string: "https://developers.google.com/workspace/drive/api/reference/rest/v3") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            SettingsNote("Model tools: google_drive (files, folders, search, download, upload, shared drives, changes), google_drive_permissions (sharing), google_drive_activity (comments, replies, revisions). While Sensitive mode is on, Google Drive tools are blocked (no outside connections). Drive results are tagged sensitive: a chat that has read Drive data stays on This Mac or a LAN-only model and refuses WAN models.")
        }
        .task { await drive.refresh() }
    }

    private var statusLine: String {
        if drive.isConnected {
            if let email = drive.email, !email.isEmpty {
                return "Connected as \(email)"
            }
            return "Connected (account email unknown)"
        }
        return drive.isConfigured ? "Not connected" : "Not configured"
    }

    private var statusIcon: String {
        if drive.isConnected { return "checkmark.circle.fill" }
        return drive.isConfigured ? "circle.dashed" : "circle"
    }

    private var statusColor: Color {
        if drive.isConnected { return AppTheme.accent }
        return drive.isConfigured ? AppTheme.textSecondary : AppTheme.textTertiary
    }
}
