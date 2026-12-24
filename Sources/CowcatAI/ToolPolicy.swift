import Combine
import Foundation

enum ToolExecutionPolicy: String, CaseIterable, Identifiable {
    case automatic
    case askEveryTime
    case modelCheck
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .askEveryTime: return "Ask every time"
        case .modelCheck: return "Model check"
        case .off: return "Off"
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            return "Run read, write, and shell tools without confirmation."
        case .askEveryTime:
            return "Require approval before every tool call."
        case .modelCheck:
            return "Let the model review each call; ask you if it denies or cannot verify."
        case .off:
            return "Do not offer tools to the model."
        }
    }

    var icon: String {
        switch self {
        case .automatic: return "shield.slash.fill"
        case .askEveryTime: return "hand.raised.fill"
        case .modelCheck: return "checkmark.shield.fill"
        case .off: return "nosign"
        }
    }

    /// Menu row: the policy plus what picking it does. Same shape as
    /// `CatGlyph.Effort.menuTitle`, because both menus share the capsule
    /// dropdown convention on the second bar.
    var menuTitle: String {
        switch self {
        case .automatic: return "Automatic: run tools without asking"
        case .askEveryTime: return "Ask every time: approve each call"
        case .modelCheck: return "Model check: a model reviews each call"
        case .off: return "Off: no tools offered to the model"
        }
    }
}

enum ToolCheckReview: Equatable {
    case allowed(reason: String)
    case denied(reason: String)
    case malformed(reason: String)

    static func parse(_ text: String) -> ToolCheckReview {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if let fence = cleaned.range(of: "```", options: .backwards) {
                cleaned = String(cleaned[..<fence.lowerBound])
            }
        }
        guard let first = cleaned.firstIndex(of: "{"),
              let last = cleaned.lastIndex(of: "}"), first <= last else {
            return .malformed(reason: "response was not JSON")
        }
        let json = Data(cleaned[first...last].utf8)
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let allow = object["allow"] as? Bool else {
            return .malformed(reason: "missing boolean allow field")
        }
        let reason = (object["reason"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usefulReason = reason.isEmpty ? "no reason provided" : reason
        return allow ? .allowed(reason: usefulReason) : .denied(reason: usefulReason)
    }
}

enum ToolPolicyDecision: Equatable {
    case execute
    case ask(reason: String?)
    case deny(reason: String)

    static func decide(policy: ToolExecutionPolicy,
                       review: ToolCheckReview?) -> ToolPolicyDecision {
        switch policy {
        case .off:
            return .deny(reason: "Tools are off in the tool settings dropdown.")
        case .automatic:
            return .execute
        case .askEveryTime:
            return .ask(reason: nil)
        case .modelCheck:
            switch review {
            case .allowed:
                return .execute
            case .denied(let reason):
                return .ask(reason: "Model check denied: \(reason)")
            case .malformed(let reason):
                return .ask(reason: "Model check could not verify this call: \(reason)")
            case nil:
                return .ask(reason: "Model check did not return a decision")
            }
        }
    }
}

/// Defaults that tests and the UI share without touching UserDefaults.
enum ToolDefaults {
    /// Tool calls are a debugging view: hidden until the user asks for them.
    static let showToolCalls = false
}

enum ToolVisibility {
    static func shouldDisplay(role: String, text: String,
                              hasToolCalls: Bool,
                              includeToolCalls: Bool) -> Bool {
        if includeToolCalls { return true }
        if role == "tool" { return false }
        if role == "assistant", hasToolCalls, text.hasPrefix("[tool] ") {
            return false
        }
        return true
    }
}

@MainActor
final class ToolPreferences: ObservableObject {
    static let shared = ToolPreferences()

    private static let policyKey = "CowcatAIToolExecutionPolicy"
    private static let showCallsKey = "CowcatAIShowToolCalls"
    private static let alwaysAllowKey = "CowcatAIAlwaysAllowedTools"
    private static let unlimitedRoundsKey = "CowcatAIUnlimitedToolRounds"

    @Published var executionPolicy: ToolExecutionPolicy {
        didSet {
            UserDefaults.standard.set(executionPolicy.rawValue,
                                      forKey: Self.policyKey)
        }
    }

    @Published var showToolCalls: Bool {
        didSet {
            UserDefaults.standard.set(showToolCalls, forKey: Self.showCallsKey)
        }
    }

    /// Removes the per-turn tool-round cap (`AgentTuning.maxToolRounds`). Off by
    /// default: the cap guards against a loop that keeps asking for tools
    /// forever, but long multi-file tasks legitimately need more than 8 rounds,
    /// so the user can lift it. Stop and workspace/session switches still end
    /// the turn.
    @Published var unlimitedToolRounds: Bool {
        didSet {
            UserDefaults.standard.set(unlimitedToolRounds,
                                      forKey: Self.unlimitedRoundsKey)
        }
    }

    /// Tools the user chose to always allow. Persisted, so an "always allow"
    /// decision holds across sessions and never re-prompts.
    @Published private(set) var alwaysAllowed: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(alwaysAllowed).sorted(),
                                      forKey: Self.alwaysAllowKey)
        }
    }

    func isAlwaysAllowed(_ tool: String) -> Bool { alwaysAllowed.contains(tool) }

    func allowAlways(_ tool: String) {
        alwaysAllowed.insert(tool)
    }

    func revokeAlwaysAllow(_ tool: String) {
        alwaysAllowed.remove(tool)
    }

    init(defaults: UserDefaults = .standard) {
        let stored = defaults.stringArray(forKey: Self.alwaysAllowKey) ?? []
        alwaysAllowed = Set(stored)
        executionPolicy = ToolExecutionPolicy(
            rawValue: defaults.string(forKey: Self.policyKey) ?? "")
            ?? .askEveryTime
        // Tool calls are a debugging view, not part of the answer: hidden
        // until the user asks for them with the switch in Settings.
        if defaults.object(forKey: Self.showCallsKey) == nil {
            showToolCalls = ToolDefaults.showToolCalls
        } else {
            showToolCalls = defaults.bool(forKey: Self.showCallsKey)
        }
        unlimitedToolRounds = defaults.bool(forKey: Self.unlimitedRoundsKey)
    }
}
