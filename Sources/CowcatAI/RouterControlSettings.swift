import Foundation
import Combine

/// Per-class daily token cap switches shared by Settings and the dispatcher
/// `bounds` commands. `all` is the master switch; each hosted model class has
/// its own switch. Local and LAN are always exempt and are not listed.
struct DailyTokenCaps: Equatable {
    var all: Bool
    var values: [String: Bool]

    static let classes: [String] = ModelClass.allCases
        .filter { $0.id != ModelClass.local.id && $0.id != ModelClass.lan.id }
        .map(\.id) + ["llamaswap"]

    static let allOn = DailyTokenCaps(
        all: true,
        values: Dictionary(uniqueKeysWithValues: classes.map { ($0, true) }))

    /// Parse the `daily_token_caps` block from `router.py bounds --json`.
    /// Returns nil when the dispatcher does not report the switches (older
    /// bundled router), so Settings can show an explanatory note instead of
    /// pretending every cap is on or off.
    static func parse(report: [String: Any]) -> DailyTokenCaps? {
        guard let caps = report["daily_token_caps"] as? [String: Any],
              let all = caps["all"] as? Bool else { return nil }
        var values = allOn.values
        if let raw = caps["values"] as? [String: Any] {
            for (key, value) in raw {
                let id = key.lowercased()
                if let flag = value as? Bool {
                    values[id] = flag
                } else if let number = value as? NSNumber {
                    values[id] = number.boolValue
                }
            }
        }
        return DailyTokenCaps(all: all, values: values)
    }

    func enabled(for classID: String) -> Bool {
        guard all else { return false }
        return values[classID.lowercased()] ?? true
    }

    mutating func set(_ target: String, enabled: Bool) {
        let id = target.lowercased()
        if id == "all" {
            all = enabled
        } else {
            values[id] = enabled
        }
    }

    static func label(for classID: String) -> String {
        if classID == "llamaswap" { return "llama-swap" }
        if classID == "huggingface" { return "Hugging Face" }
        return ModelClass.named(classID).title
    }
}

/// Global control switch: when enabled, the dispatcher overrides model choice
/// in chat and research and owns task routing/leases.
@MainActor
final class RouterControlSettings: ObservableObject {
    static let shared = RouterControlSettings()
    private static let key = "CowcatAIDispatcherControlsRouting"
    private static let policyKey = "CowcatAIDispatcherPolicy"
    nonisolated static let wakeLocalKey = "CowcatAIWakeLocalModels"
    nonisolated static let mobileDispatcherKey = "CowcatAIMobileDispatcher"
    nonisolated static let openNetModelsKey = "CowcatAIOpenNetModelsEnabled"
    nonisolated static let fullScanOnLaunchKey = "CowcatAIFullScanOnLaunch"
    nonisolated static let sensitiveModeKey = "CowcatAISensitiveMode"
    nonisolated static let lanTimeoutKey = "CowcatAILanTimeoutSeconds"
    nonisolated static let autoReviewKey = "CowcatAIAutoReviewEnabled"

    static let policies = ["balanced", "fastest", "cheapest",
                           "best_quality", "private", "high_stakes"]

    /// LAN/local per-job timeout choices. Very slow local servers (a 30B model
    /// on llama-swap) can spend far longer than the 1 h default on a single
    /// large packet; 24 h is the maximum offered here.
    struct LanTimeoutChoice: Identifiable {
        let seconds: Int
        let label: String
        var id: Int { seconds }
    }
    static let lanTimeoutChoices: [LanTimeoutChoice] = [
        LanTimeoutChoice(seconds: 3600, label: "1 hour (default)"),
        LanTimeoutChoice(seconds: 7200, label: "2 hours"),
        LanTimeoutChoice(seconds: 14400, label: "4 hours"),
        LanTimeoutChoice(seconds: 28800, label: "8 hours"),
        LanTimeoutChoice(seconds: 86400, label: "24 hours (max)"),
    ]
    nonisolated static let lanTimeoutDefault = 3600
    nonisolated static let lanTimeoutMax = 604_800

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.key) }
    }

    @Published var policy: String {
        didSet { UserDefaults.standard.set(policy, forKey: Self.policyKey) }
    }

    /// Wake the LM Studio server (and JIT-load local/LM Link models) before the
    /// dispatcher acts. On unless the user turns it off.
    @Published var wakeLocalModels: Bool {
        didSet { UserDefaults.standard.set(wakeLocalModels, forKey: Self.wakeLocalKey) }
    }

    /// Treat every dispatcher call from this Mac as a phone session: route for
    /// speed and cap output. Off unless the user asks for it - the mobile chat
    /// client sets the same signal for its own calls without this switch.
    @Published var mobileDispatcher: Bool {
        didSet {
            UserDefaults.standard.set(mobileDispatcher,
                                      forKey: Self.mobileDispatcherKey)
        }
    }

    /// Post when the open-network toggle changes so the connector strip and any
    /// other surfaced lists can refresh without waiting for the 20 s poll.
    nonisolated static let openNetModelsDidChange =
        Notification.Name("CowcatAIOpenNetModelsDidChange")

    /// Open LLM models (HuggingFace, OpenRouter, NVIDIA, Groq, …) are hidden
    /// behind an explicit toggle: they stay unavailable — key or not — until the
    /// user enables them here. The dispatcher subprocess gets
    /// `COWCAT_AI_ENABLE_OPEN_NET=0` unless this is on, so it cannot route to them
    /// either.
    @Published var openNetModelsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(openNetModelsEnabled,
                                      forKey: Self.openNetModelsKey)
            NotificationCenter.default.post(name: Self.openNetModelsDidChange,
                                            object: nil)
        }
    }

    /// Run a full model scan when the app starts: check API keys, refresh
    /// local models and LM Link peers, and scan the LAN for model servers.
    /// Off unless the user opts in under Settings.
    @Published var fullScanOnLaunch: Bool {
        didSet {
            UserDefaults.standard.set(fullScanOnLaunch,
                                      forKey: Self.fullScanOnLaunchKey)
        }
    }

    /// Post when Sensitive mode changes so every open pane and view can
    /// reconcile itself immediately.
    nonisolated static let sensitiveModeDidChange =
        Notification.Name("CowcatAISensitiveModeDidChange")

    /// Sensitive mode: force the dispatcher and the primary agent to on-device
    /// models only (LM Studio on This Mac). Cloud, open-network, LM Studio
    /// Cloud, LM Link and remote endpoints are blocked while this is on.
    @Published var sensitiveMode: Bool {
        didSet {
            UserDefaults.standard.set(sensitiveMode,
                                      forKey: Self.sensitiveModeKey)
            NotificationCenter.default.post(name: Self.sensitiveModeDidChange,
                                            object: nil)
        }
    }

    /// Non-isolated read for the dispatcher bridge (child process environment).
    nonisolated static func wakeLocalModelsEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: wakeLocalKey) != nil else { return true }
        return defaults.bool(forKey: wakeLocalKey)
    }

    nonisolated static func mobileDispatcherEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: mobileDispatcherKey) != nil else { return false }
        return defaults.bool(forKey: mobileDispatcherKey)
    }

    /// Full scan at launch is off until the user opts in.
    nonisolated static func fullScanOnLaunchEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: fullScanOnLaunchKey) != nil else { return false }
        return defaults.bool(forKey: fullScanOnLaunchKey)
    }

    /// Open-network models are off until the user opts in.
    nonisolated static func openNetModelsEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: openNetModelsKey) != nil else { return false }
        return defaults.bool(forKey: openNetModelsKey)
    }

    /// Sensitive mode is off until the user presses the button.
    nonisolated static func sensitiveModeEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: sensitiveModeKey) != nil else { return false }
        return defaults.bool(forKey: sensitiveModeKey)
    }

    /// Default per-job timeout for local/LAN models, in seconds. Exported to
    /// the dispatcher as COWCAT_AI_LAN_TIMEOUT and used by the direct LAN
    /// client; an explicit per-job timeout still wins.
    nonisolated static func lanTimeoutValue(
        defaults: UserDefaults = .standard
    ) -> Int {
        let stored = defaults.integer(forKey: lanTimeoutKey)
        guard stored > 0 else { return lanTimeoutDefault }
        return min(max(stored, 60), lanTimeoutMax)
    }

    /// Run a silent second-model review after each successful queue job.
    /// Useful dispatch feedback, but it doubles model work and adds tokens,
    /// so it is a visible setting rather than always-on. Default on.
    @Published var autoReviewEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoReviewEnabled,
                                      forKey: Self.autoReviewKey)
        }
    }

    nonisolated static func autoReviewEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: autoReviewKey) != nil else { return true }
        return defaults.bool(forKey: autoReviewKey)
    }

    /// LAN/local timeout currently selected in Settings (seconds).
    @Published var lanTimeoutSeconds: Int {
        didSet {
            UserDefaults.standard.set(lanTimeoutSeconds,
                                      forKey: Self.lanTimeoutKey)
        }
    }

    private init(defaults: UserDefaults = .standard) {
        enabled = defaults.bool(forKey: Self.key)
        let stored = defaults.string(forKey: Self.policyKey) ?? "balanced"
        policy = Self.policies.contains(stored) ? stored : "balanced"
        wakeLocalModels = Self.wakeLocalModelsEnabled(defaults: defaults)
        mobileDispatcher = Self.mobileDispatcherEnabled(defaults: defaults)
        openNetModelsEnabled = Self.openNetModelsEnabled(defaults: defaults)
        fullScanOnLaunch = Self.fullScanOnLaunchEnabled(defaults: defaults)
        sensitiveMode = Self.sensitiveModeEnabled(defaults: defaults)
        autoReviewEnabled = Self.autoReviewEnabled(defaults: defaults)
        lanTimeoutSeconds = Self.lanTimeoutValue(defaults: defaults)
    }
}
