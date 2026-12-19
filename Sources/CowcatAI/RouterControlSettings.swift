import Foundation
import Combine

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

    static let policies = ["balanced", "fastest", "cheapest",
                           "best_quality", "private", "high_stakes"]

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

    private init(defaults: UserDefaults = .standard) {
        enabled = defaults.bool(forKey: Self.key)
        let stored = defaults.string(forKey: Self.policyKey) ?? "balanced"
        policy = Self.policies.contains(stored) ? stored : "balanced"
        wakeLocalModels = Self.wakeLocalModelsEnabled(defaults: defaults)
        mobileDispatcher = Self.mobileDispatcherEnabled(defaults: defaults)
        openNetModelsEnabled = Self.openNetModelsEnabled(defaults: defaults)
        fullScanOnLaunch = Self.fullScanOnLaunchEnabled(defaults: defaults)
        sensitiveMode = Self.sensitiveModeEnabled(defaults: defaults)
    }
}
