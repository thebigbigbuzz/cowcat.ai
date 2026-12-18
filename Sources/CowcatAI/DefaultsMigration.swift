import Foundation

/// Migrates preferences written before the cowcat.ai -> cowcat.ai rename.
/// The bundle identifier changed, so old preferences live in a different
/// UserDefaults domain; without this, saved workspaces/selection disappear.
enum DefaultsMigration {
    private static let marker = "CowcatAIRenameMigrationDone"

    /// Copies every key from the pre-rename domains into the current domain.
    /// Generic on purpose: the old app wrote settings the four-key list below
    /// does not know about (fonts, approvals, tool policy, keychain cache).
    static func migrateAllKeys() {
        let current = UserDefaults.standard
        guard !current.bool(forKey: marker) else { return }
        for domain in ["ai.cowcat.app", "cowcat.ai",
                       "local.metallmstudio.app", "cowcat.ai"] {
            guard let legacy = UserDefaults(suiteName: domain),
                  let all = legacy.persistentDomain(forName: domain) else { continue }
            for (key, value) in all where current.object(forKey: key) == nil {
                current.set(value, forKey: key)
            }
        }
        current.set(true, forKey: marker)
    }

    private static let keyPairs: [(current: String, legacy: String)] = [
        ("CowcatAIBaseURL", "CowcatAIBaseURL"),
        ("CowcatAICustomWorkspaces", "CowcatAICustomWorkspaces"),
        ("CowcatAIActiveWorkspace", "CowcatAIActiveWorkspace"),
        ("CowcatAISplit", "CowcatAISplit"),
    ]

    /// Old domains: the pre-rename app bundle and the bare CLI binary.
    private static let legacyDomains = ["local.metallmstudio.app", "cowcat.ai"]

    /// Moves the pre-rename support directory so sessions, dispatcher state and
    /// the device policy survive the rename.
    static func migrateSupportDirectory() {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        let old = base.appendingPathComponent("cowcat.ai")
        let new = base.appendingPathComponent("cowcat.ai")
        guard fm.fileExists(atPath: old.path),
              !fm.fileExists(atPath: new.path) else { return }
        try? fm.moveItem(at: old, to: new)
    }

    static func run() {
        let current = UserDefaults.standard
        guard !current.bool(forKey: marker) else { return }

        var migrated = false
        for pair in keyPairs {
            if current.object(forKey: pair.current) == nil {
                for domain in legacyDomains {
                    guard let legacy = UserDefaults(suiteName: domain),
                          let value = legacy.object(forKey: pair.legacy) else { continue }
                    // Only migrate values with the expected type (older builds
                    // wrote a count into one of these keys).
                    if pair.current.hasSuffix("CustomWorkspaces"), !(value is Data) {
                        continue
                    }
                    current.set(value, forKey: pair.current)
                    migrated = true
                    break
                }
            }
        }

        // Special case: the rename defaulted the active workspace back to
        // "local" even though the user had selected a remote one.
        if let active = current.string(forKey: "CowcatAIActiveWorkspace"),
           active == "local" {
            for domain in legacyDomains {
                guard let legacy = UserDefaults(suiteName: domain),
                      let oldActive = legacy.string(forKey: "CowcatAIActiveWorkspace"),
                      !oldActive.isEmpty, oldActive != "local" else { continue }
                current.set(oldActive, forKey: "CowcatAIActiveWorkspace")
                migrated = true
                break
            }
        }

        current.set(true, forKey: marker)
        if migrated {
            FileHandle.standardError.write(
                Data("cowcat.ai: migrated preferences from previous install\n".utf8))
        }
    }
}
