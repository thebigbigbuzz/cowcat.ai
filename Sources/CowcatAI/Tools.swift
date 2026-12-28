import Foundation

struct ToolCall: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var arguments: String  // raw JSON object
    /// Gemini 3 attaches a thought signature to each functionCall part; it
    /// must be replayed on the next turn or the API rejects the tool result
    /// with HTTP 400 (missing thought_signature).
    var thoughtSignature: String? = nil
}

enum ToolResult {
    case ok(String)
    /// Successful output that carries content restricted to this device or
    /// the trusted LAN (Google Drive metadata/content, for example). ChatModel
    /// marks the tool message sensitive and keeps the conversation off WAN
    /// models while such a message is in context.
    case sensitive(String)
    case error(String)

    var text: String {
        switch self {
        case .ok(let s), .sensitive(let s): return s
        case .error(let s): return "ERROR: " + s
        }
    }

    var isSensitive: Bool {
        if case .sensitive = self { return true }
        return false
    }
}

/// Workspace-sandboxed tool registry exposed to the model via native
/// OpenAI tool_calls. Tool execution approval is selected by ToolPreferences.
/// The backend decides whether operations run locally (sandbox) or on a remote
/// LmStudio machine over SSH.
final class ToolRegistry: @unchecked Sendable {
    let backend: WorkspaceBackend

    init(backend: WorkspaceBackend) {
        self.backend = backend
    }

    convenience init(workspace: URL) {
        self.init(backend: LocalBackend(workspace: workspace))
    }

    convenience init(ssh config: SSHConfig) {
        self.init(backend: SSHBackend(config: config))
    }

    /// OpenAI `tools` array (JSON-serializable dictionaries).
    ///
    /// Dispatcher tools are appended when the dispatcher is installed: they are
    /// a property of the app, not of the workspace backend, so they stay
    /// available on remote workspaces too.
    static var specs: [[String: Any]] {
        specs(includeDispatcher: DispatcherTools.isAvailable)
    }

    static func specs(includeWorkspace: Bool = true,
                      includeDispatcher: Bool,
                      includeGoogleDrive: Bool? = nil) -> [[String: Any]] {
        let workspaceTools: [[String: Any]] = [
            ["type": "function", "function": [
                "name": "list_dir",
                "description": "List a workspace directory (hidden entries skipped; directories end with /). File tools stay inside the workspace.",
                "parameters": ["type": "object",
                               "properties": ["path": ["type": "string",
                                                      "description": "relative path, default ."]],
                               "required": [] as [String]]]],
            ["type": "function", "function": [
                "name": "read_file",
                "description": "Read a workspace UTF-8 text file (max 64 KB). For paths outside the workspace use run_shell.",
                "parameters": ["type": "object",
                               "properties": ["path": ["type": "string"]],
                               "required": ["path"]]]],
            ["type": "function", "function": [
                "name": "write_file",
                "description": "Create or overwrite a workspace text file. May require approval based on tool policy.",
                "parameters": ["type": "object",
                               "properties": ["path": ["type": "string"],
                                              "content": ["type": "string"]],
                               "required": ["path", "content"]]]],
            ["type": "function", "function": [
                "name": "run_shell",
                "description": "Run a shell command on the machine that owns the workspace (this Mac or SSH host), starting in the workspace folder. A normal user shell, not confined to the workspace, so it can inspect the rest of the system (64 KB output cap). Default 300 s; timeout_seconds up to 600 for builds or test suites. May require approval based on tool policy.",
                "parameters": ["type": "object",
                               "properties": [
                                   "command": ["type": "string"],
                                   "timeout_seconds": [
                                       "type": "integer",
                                       "description": "seconds before the command is terminated (1-600, default 300)"]],
                               "required": ["command"]]]],
        ]
        let webTools: [[String: Any]] = [
            ["type": "function", "function": [
                "name": "web_search",
                "description": "Search the public web (ranked title, URL, snippet) for facts "
                    + "outside the workspace or past your knowledge cutoff.",
                "parameters": ["type": "object",
                               "properties": ["query": ["type": "string",
                                                        "description": "search query"]],
                               "required": ["query"] as [String]]]],
        ]
        let workspace = includeWorkspace ? workspaceTools : []
        let web = includeWorkspace ? webTools : []
        // Google Drive is an app-level connector: configured + connected in
        // Settings → Connectors, independent of the workspace backend.
        let googleDrive = (includeGoogleDrive
                           ?? (includeWorkspace && GoogleDriveTools.isAvailable))
            ? GoogleDriveTools.specs : []
        // Master memory is a property of the app, not of a workspace backend,
        // so its tools stay available on remote workspaces too.
        let memory = MasterMemory.isInstalled ? MasterMemoryTools.specs : []
        return workspace + web + memory + googleDrive
            + (includeDispatcher ? DispatcherTools.specs : [])
    }

    /// Token cost of the tool-spec block. The specs are serialized into every
    /// request, so the prompt budget charges them like any other context (a
    /// dozen tool schemas is real context on a small local window).
    static func estimatedSpecTokens(_ specs: [[String: Any]]?) -> Int {
        guard let specs, !specs.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: specs),
              let text = String(data: data, encoding: .utf8) else { return 0 }
        return PromptWindow.tokenCost(text, estimator: TokenEstimator.estimate)
    }

    /// Unified entry point for the agent loop: routes dispatcher tools to the
    /// async broker and everything else to the synchronous sandbox executor.
    func executeAny(name: String, argumentsJSON: String,
                    workspace: URL? = nil,
                    workspaceID: String? = nil,
                    localOnlyContent: Bool = false) async -> ToolResult {
        if MasterMemoryTools.handles(name) {
            return MasterMemoryTools.execute(name: name, argumentsJSON: argumentsJSON,
                                             workspace: workspace)
        }
        if DispatcherTools.handles(name) {
            // A chat that already holds sensitive content (Google Drive
            // results) must never be replayed to a WAN-hosted model. The
            // dispatcher's routing policy could pick a WAN provider, so
            // delegation is refused for that chat; the local model can still
            // do the work itself.
            if localOnlyContent {
                return .error("This chat contains Google Drive content, which stays on This Mac or the LAN. Dispatcher delegation is disabled for this chat because its routing policy could send the prompt to a WAN model.")
            }
            // Dispatcher tools exist only in Dispatch mode; in Single mode the
            // primary model executes everything itself.
            guard await RouterControlSettings.shared.enabled else {
                return .error("dispatcher tools are unavailable in Single mode")
            }
            return await DispatcherTools.execute(name: name,
                                                argumentsJSON: argumentsJSON,
                                                workspace: workspace,
                                                workspaceID: workspaceID)
        }
        if name == WebSearchTool.name {
            // Network-bound, so it shares the async path with dispatcher tools.
            return await WebSearchTool.run(argumentsJSON: argumentsJSON)
        }
        if GoogleDriveTools.handles(name) {
            // Network-bound connector, like web_search. Results are marked
            // sensitive so the chat's content taint gate keeps them local.
            return await GoogleDriveTools.execute(name: name,
                                                  argumentsJSON: argumentsJSON,
                                                  workspace: workspace)
        }
        return execute(name: name, argumentsJSON: argumentsJSON)
    }

    func execute(name: String, argumentsJSON: String) -> ToolResult {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .error("arguments are not a JSON object")
        }
        switch name {
        case "list_dir":
            return backend.list(path: args["path"] as? String ?? ".")
        case "read_file":
            guard let path = args["path"] as? String else { return .error("missing path") }
            return backend.read(path: path)
        case "write_file":
            guard let path = args["path"] as? String,
                  let content = args["content"] as? String else {
                return .error("missing path/content")
            }
            return backend.write(path: path, content: content)
        case "run_shell":
            guard let command = args["command"] as? String else { return .error("missing command") }
            let requested = (args["timeout_seconds"] as? NSNumber)?.doubleValue
                ?? (args["timeout_seconds"] as? String).flatMap(Double.init)
            return backend.run(command: command, timeout: requested)
        default:
            return .error("unknown tool: \(name)")
        }
    }
}

/// Read-only web search exposed to the agent (web_search). Reuses the research
/// stack's DuckDuckGo-lite search path; results are untrusted evidence, never
/// instructions. Search only - opening pages stays the job of the research
/// pipeline (and of the user).
enum WebSearchTool {
    static let name = "web_search"

    static func run(argumentsJSON: String) async -> ToolResult {
        // Sensitive mode means no outside connections; web search is the one
        // tool that always dials out regardless of the configured model host.
        if RouterControlSettings.sensitiveModeEnabled() {
            return .error("Sensitive mode is on - web search is blocked (no outside connections).")
        }
        guard let data = argumentsJSON.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = args["query"] as? String else {
            return .error("missing query")
        }
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .error("missing query") }
        // Small cap: search output goes into the model context, not the screen.
        let count = (args["count"] as? Int).map { min(max($0, 1), 10) } ?? 5
        let results = (try? await ResearchSearchService().searchWeb(query, limit: count)) ?? []
        guard !results.isEmpty else {
            return .error("no web results for \(query)")
        }
        return .ok(format(results))
    }

    static func format(_ results: [WebSearchResult]) -> String {
        var lines: [String] = []
        for (index, result) in results.enumerated() {
            lines.append("\(index + 1). \(result.title)")
            lines.append("   \(result.url)")
            if !result.snippet.isEmpty { lines.append("   \(result.snippet)") }
        }
        return lines.joined(separator: "\n")
    }
}
