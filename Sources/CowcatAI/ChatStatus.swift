import SwiftUI

enum ChatActivity: String, Equatable {
    case ready
    case connecting
    case thinking
    case usingTool
    case approval
    case error
    case offline

    var label: String {
        switch self {
        case .ready: return "Ready"
        case .connecting: return "Connecting"
        case .thinking: return "Thinking"
        case .usingTool: return "Tool"
        case .approval: return "Approval"
        case .error: return "Error"
        case .offline: return "Offline"
        }
    }

    var icon: String {
        switch self {
        case .ready: return "checkmark.circle.fill"
        case .connecting: return "circle.dotted"
        case .thinking: return "ellipsis"
        case .usingTool: return "wrench.and.screwdriver.fill"
        case .approval: return "lock.shield.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .offline: return "bolt.slash.fill"
        }
    }

    var color: Color {
        switch self {
        case .ready: return AppTheme.accent
        case .connecting: return AppTheme.warn
        case .thinking: return AppTheme.accent
        case .usingTool: return AppTheme.warn
        case .approval: return AppTheme.warn
        case .error: return AppTheme.danger
        case .offline: return AppTheme.warn
        }
    }
}

/// Light tint for a pane header, derived from what that pane is doing.
/// Idle keeps the original elevated header color.
enum PaneBannerState: Equatable {
    case idle
    case thinking
    case prompt
    case error

    var background: Color {
        switch self {
        case .idle: return AppTheme.elevated.opacity(0.35)
        case .thinking: return AppTheme.ok.opacity(0.18)
        case .prompt: return AppTheme.warn.opacity(0.20)
        case .error: return AppTheme.danger.opacity(0.22)
        }
    }

    /// Approval prompt wins over an active run, an error over a later idle.
    static func resolve(hasPrompt: Bool, hasError: Bool,
                        isThinking: Bool) -> PaneBannerState {
        if hasPrompt { return .prompt }
        if hasError { return .error }
        if isThinking { return .thinking }
        return .idle
    }
}

enum ChatStatusClassifier {
    static func activity(isStreaming: Bool, hasApproval: Bool,
                         status: String,
                         activeModelIsRemote: Bool = false) -> ChatActivity {
        let lower = status.lowercased()
        if hasApproval { return .approval }
        if lower.hasPrefix("error") || lower.contains(" error") { return .error }
        // "LM Studio offline" only matters when the selected model needs the
        // local server. A selected cloud/open model never uses it, so it is
        // ready without it - and stays ready mid-stream instead of dropping to
        // Offline the moment a catalog refresh reports the server down.
        if lower.contains("offline"), !activeModelIsRemote { return .offline }
        if isStreaming {
            if lower.contains("tool") { return .usingTool }
            return .thinking
        }
        if lower.contains("connecting") { return .connecting }
        return .ready
    }
}
