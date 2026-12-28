import AppKit
import Foundation
import Security

/// The Gemini API key belongs to the Python dispatcher: one 0600 config file
/// under Application Support, outside the app bundle. The app asks the router
/// where that file is and whether a key is configured; it never reads the
/// secret itself. That matters because ad-hoc signed rebuilds get a new code
/// identity, and macOS re-prompts for the login Keychain after every rebuild.
/// The item older builds wrote is imported once and then removed.
enum APIKeyStore {
    struct Status {
        let configured: Bool      // any source, including the environment
        let stored: Bool          // the dispatcher's file actually has a key
        let source: String        // "env" | "config" | "none"
        let envOverride: Bool
        let path: String
    }

    private static let legacyService = "CowcatAIGeminiKey"
    private static let legacyAccount = "cowcat_ai"
    private static let declinedKey = "CowcatAIKeychainImportDeclined"

    // MARK: - Providers

    /// A provider the user can store a key for. Gemini is first, then
    /// open-network providers, then llama-swap servers. Env-only entries such
    /// as LM Studio have no config slot and are left out.
    struct Provider: Identifiable, Equatable {
        let id: String
        let name: String
        let category: String
    }

    static let defaultProvider = "gemini"

    /// Provider choices for the Settings key picker, built from the
    /// dispatcher's `key list`. Falls back to Gemini alone when the list is
    /// unavailable so the field still works for the default provider.
    static func providers(from entries: [RouterClient.APIKeyEntry]) -> [Provider] {
        let order: [String: Int] = ["gemini": 0, "open_net": 1, "llamaswap": 2]
        let eligible = entries.filter { order[$0.category] != nil }
        guard !eligible.isEmpty else {
            return [Provider(id: defaultProvider, name: "Google Gemini",
                             category: "gemini")]
        }
        return eligible.sorted {
            let left = order[$0.category] ?? 9
            let right = order[$1.category] ?? 9
            if left != right { return left < right }
            if $0.category == $1.category {
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return false
        }.map { Provider(id: $0.id, name: $0.name, category: $0.category) }
    }

    // MARK: - Dispatcher-backed store

    static func status(provider: String = defaultProvider) -> Status? {
        guard let router = RouterClient(),
              let payload = try? router.keyStatus(provider: provider) else {
            return nil
        }
        return Status(configured: payload["configured"] as? Bool ?? false,
                      stored: payload["stored"] as? Bool ?? false,
                      source: payload["source"] as? String ?? "none",
                      envOverride: payload["env_override"] as? Bool ?? false,
                      path: payload["path"] as? String ?? "")
    }

    static func isConfigured() -> Bool {
        status()?.configured ?? false
    }

    /// Stores one provider's key through `router.py key set --provider <id>`
    /// (stdin, so it never appears in a process argument list). Each provider
    /// has its own slot, so this never touches another provider's key.
    @discardableResult
    static func store(_ value: String, provider: String = defaultProvider) -> Bool {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let router = RouterClient() else { return false }
        guard (try? router.storeKey(key, provider: provider)) != nil else { return false }
        // Verify the file itself. `configured` alone would also be true when
        // the provider's env var is set, which would let a failed write look
        // like a success - and the legacy item would be deleted.
        return status(provider: provider)?.stored ?? false
    }

    static func clear(provider: String = defaultProvider) {
        guard let router = RouterClient() else { return }
        try? router.clearKey(provider: provider)
    }

    // MARK: - One-time import from the login Keychain

    /// Attribute-only query: unlike a data read, this does not prompt, so the
    /// app can decide whether a migration is even worth offering.
    static func legacyItemExists() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: legacyAccount,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    /// Reads the old item once (one system prompt), hands it to the dispatcher,
    /// then deletes it. Returns true when a key is now on disk.
    @discardableResult
    static func importLegacyKey() -> Bool {
        if status()?.source == "config" {
            deleteLegacyItem()
            return true
        }
        guard let legacy = readLegacyKey(),
              !legacy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              store(legacy) else { return false }
        deleteLegacyItem()
        return true
    }

    /// Called once at launch: explains the single system prompt, then moves the
    /// key. Does nothing when a key is already configured, when the router is
    /// unavailable, or when the user already said "Not Now".
    static func migrateLegacyKeychainIfNeeded() {
        // Never block a headless run (--selftest, CI) on a system dialog, and
        // do not fire at a window that is not frontmost.
        guard !CommandLine.arguments.contains("--selftest"),
              NSApp?.isActive == true else { return }
        guard let current = status() else { return }
        if current.source == "config" {
            if legacyItemExists() { deleteLegacyItem() }
            return
        }
        guard !current.configured,           // an env override is not ours to move
              legacyItemExists(),
              !UserDefaults.standard.bool(forKey: declinedKey) else { return }

        let alert = NSAlert()
        alert.messageText = "Move your Gemini key out of the Keychain?"
        alert.informativeText = """
        cowcat.ai now keeps the key in a file only your user can read, so macOS \
        stops asking for Keychain access after every rebuild. macOS will ask for \
        permission to read the old item once. You can also do this later in \
        Settings.
        """
        alert.addButton(withTitle: "Move Key")
        alert.addButton(withTitle: "Not Now")
        guard alert.runModal() == .alertFirstButtonReturn else {
            UserDefaults.standard.set(true, forKey: declinedKey)
            return
        }
        if importLegacyKey() {
            UserDefaults.standard.set(false, forKey: declinedKey)
        }
    }

    // MARK: - Keychain plumbing (legacy import only)

    private static func readLegacyKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: legacyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }

    private static func deleteLegacyItem() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: legacyAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
