import Foundation

/// Compact, one-line renderings of dispatcher<->model exchanges for the
/// upper-right pane. Kept terse on purpose: the pane is a protocol trace, not
/// a transcript.
enum DispatcherLog {
    static func isDispatcherTool(_ name: String?) -> Bool {
        name?.hasPrefix("dispatcher_") == true
    }

    /// True when a dispatcher tool result reports a failure (tool error text,
    /// a failed/error job state, or a non-empty error field).
    static func reportsFailure(toolName: String?, text: String) -> Bool {
        guard let toolName, isDispatcherTool(toolName) else { return false }
        if text.hasPrefix("ERROR: ") { return true }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
            as? [String: Any] else { return false }
        let state = ((object["status"] as? String)
                     ?? (object["state"] as? String) ?? "").lowercased()
        if state == "failed" || state == "error" { return true }
        if let error = object["error"] as? String, !error.isEmpty { return true }
        return false
    }

    /// Formats one dispatcher tool exchange, or nil for other tools.
    static func line(toolName: String?, text: String) -> String? {
        guard let toolName, isDispatcherTool(toolName) else { return nil }
        let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
            as? [String: Any] ?? [:]
        let id = (object["job_id"] as? String)
            ?? (object["id"] as? String) ?? "?"
        let state = (object["status"] as? String)
            ?? (object["state"] as? String) ?? ""
        let model = (object["model"] as? String).map { raw -> String in
            raw.split(separator: "/").last.map(String.init) ?? raw
        } ?? ""

        switch toolName {
        case "dispatcher_interact":
            var parts = [">", "submit", id]
            if !model.isEmpty { parts.append("@\(model)") }
            if !state.isEmpty { parts.append(state) }
            return parts.joined(separator: " ")
        case "dispatcher_result":
            let chars = ((object["result"] as? [String: Any])?["reply"] as? String)?.count ?? 0
            return "< \(id) \(state.isEmpty ? "poll" : state) \(chars)c"
        case "dispatcher_updates":
            return "* \(id) updates"
        case "dispatcher_jobs":
            // DispatcherTools emits "no jobs" for an empty queue, otherwise one
            // compact line per job. Counting raw split lines reported one job
            // for "no jobs" and an extra job for any trailing newline.
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = trimmed.isEmpty || trimmed == "no jobs"
                ? 0
                : trimmed.split(whereSeparator: \.isNewline)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .count
            return "* jobs \(count)"
        default:
            return "- \(id) \(state)"
        }
    }
}
