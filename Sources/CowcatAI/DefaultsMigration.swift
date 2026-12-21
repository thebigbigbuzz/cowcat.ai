import Foundation

/// Migrates preferences left by a previous cowcat.ai install. The old
/// "BionicMetal"/"MetalBionic" installs have been fully retired (and purged),
/// so there is no longer anything to read from those legacy UserDefaults
/// domains; only other cowcat.ai domains (the GUI app and the bare CLI binary)
/// are consulted. All paths now live in `CowcatAIPaths`.
enum DefaultsMigration {
    private static let marker = "CowcatAIRenameMigrationDone"

    /// Domains that may still hold pre-relocate preferences.
    private static let cowcatAIDomains = ["ai.cowcat.app", "cowcat.ai"]

    /// Copies every key from the other cowcat.ai domains into the current domain.
    /// Generic on purpose: the other domains may hold settings this app does
    /// not keep an explicit list of (fonts, approvals, tool policy).
    static func migrateAllKeys() {
        let current = UserDefaults.standard
        guard !current.bool(forKey: marker) else { return }
        for domain in cowcatAIDomains {
            guard let legacy = UserDefaults(suiteName: domain),
                  let all = legacy.persistentDomain(forName: domain) else { continue }
            for (key, value) in all where current.object(forKey: key) == nil {
                current.set(value, forKey: key)
            }
        }
        current.set(true, forKey: marker)
    }

    static func run() {
        let current = UserDefaults.standard
        guard !current.bool(forKey: marker) else { return }
        current.set(true, forKey: marker)
    }

    /// The skill import now lives in `SkillStorage`: one storage directory,
    /// one marker, and no scanning outside it afterwards.
    static func migrateSkillsOnce() {
        _ = SkillStorage.bootstrapIfNeeded(workspace: WorkspaceLocation.resolve())
    }
}
