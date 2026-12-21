import Foundation

/// Migrates preferences left by a previous cowcat.ai install. The old
/// "BionicMetal"/"MetalBionic" installs have been fully retired (and purged),
/// so there is no longer anything to read from those legacy UserDefaults
/// domains; only other cowcat.ai domains (the GUI app and the bare CLI binary)
/// are consulted. All paths now live in `CowcatAIPaths`.
enum DefaultsMigration {
    /// Bumped when the cross-domain copy is fixed: the previous marker
    /// (`CowcatAIRenameMigrationDone`) was set by a no-op `run()` before the copy
    /// could happen, so every existing install skipped it. A new key gives each
    /// install one real attempt.
    private static let marker = "CowcatAICrossDomainMergeDone"

    /// Domains that may still hold pre-relocate preferences. The current domain
    /// (`ai.cowcat.app`) is deliberately not listed: reading it back into itself
    /// would copy nothing and hid this bug.
    static let legacyDomains = ["cowcat.ai"]

    /// Keys a legacy domain can contribute: the ones the current domain has not
    /// set. Pure so the rule is testable without touching preferences.
    static func keysToCopy(from legacy: [String: Any],
                           current: [String: Any]) -> [String: Any] {
        legacy.filter { current[$0.key] == nil }
    }

    /// Copies every missing key from the legacy domains into the current domain,
    /// then records the marker. One entry point, one gate: the marker is set only
    /// after the copy, so a crash mid-way retries on the next launch.
    static func run() {
        let current = UserDefaults.standard
        guard !current.bool(forKey: marker) else { return }
        for domain in legacyDomains {
            guard let legacy = UserDefaults(suiteName: domain),
                  let all = legacy.persistentDomain(forName: domain) else { continue }
            for (key, value) in keysToCopy(
                from: all, current: current.dictionaryRepresentation()) {
                current.set(value, forKey: key)
            }
        }
        current.set(true, forKey: marker)
    }

    /// The skill import now lives in `SkillStorage`: one storage directory,
    /// one marker, and no scanning outside it afterwards.
    static func migrateSkillsOnce() {
        _ = SkillStorage.bootstrapIfNeeded(workspace: WorkspaceLocation.resolve())
    }
}
