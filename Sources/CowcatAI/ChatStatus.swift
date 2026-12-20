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

enum ChatStatusClassifier {
    static func activity(isStreaming: Bool, hasApproval: Bool,
                         status: String) -> ChatActivity {
        let lower = status.lowercased()
        if hasApproval { return .approval }
        if lower.hasPrefix("error") || lower.contains(" error") { return .error }
        if lower.contains("offline") { return .offline }
        if isStreaming {
            if lower.contains("tool") { return .usingTool }
            return .thinking
        }
        if lower.contains("connecting") { return .connecting }
        return .ready
    }
}
