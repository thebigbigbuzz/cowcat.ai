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

    /// One-time import of global skills into the cowcat.ai data-root skill folder
    /// on first launch after install. Applies the newer-or-absent rule and
    /// never overwrites a newer copy; no-op when the global skills source is
    /// absent. Runs synchronously and cheaply at startup.
    static func migrateSkillsOnce() {
        let key = "CowcatAISkillImportMigrated"
        let current = UserDefaults.standard
        guard !current.bool(forKey: key) else { return }
        // Claim now so a crash mid-import doesn't retry forever; a re-run is
        // safe because the import is idempotent (newer-or-absent).
        current.set(true, forKey: key)
        let fm = FileManager.default
        let source = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/skills", isDirectory: true)
        guard fm.fileExists(atPath: source.path) else { return }
        let target = WorkspaceLocation.resolve()
            .appendingPathComponent("skills", isDirectory: true)
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        _ = SkillImporter.importIfNeeded(sourceRoot: source, targetRoot: target)
    }
}
