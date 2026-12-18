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

    // MARK: - Dispatcher-backed store

    static func status() -> Status? {
        guard let router = RouterClient(), let payload = try? router.keyStatus() else {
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

    /// Stores the key through `router.py key set` (stdin, so it never appears
    /// in a process argument list). Returns whether the router now reports one.
    @discardableResult
    static func store(_ value: String) -> Bool {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let router = RouterClient() else { return false }
        guard (try? router.storeKey(key)) != nil else { return false }
        // Verify the file itself. `configured` alone would also be true when
        // GEMINI_API_KEY is set in the environment, which would let a failed
        // write look like a success - and the legacy item would be deleted.
        return status()?.stored ?? false
    }

    static func clear() {
        guard let router = RouterClient() else { return }
        try? router.clearKey()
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
