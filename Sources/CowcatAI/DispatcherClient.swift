import Foundation

/// Identity of the dispatcher core package. The version is kept in sync with
/// the repository `VERSION` file by `scripts/bump_version.sh` and is surfaced
/// in the cowcat.ai status strip.
public enum DispatcherCoreInfo {
    public static let version = "0.14.39"
}

/// Thin Swift bridge to the dispatcher (`Dispatcher/router.py`).
///
/// The router owns the Gemini key, quota reservations, paid gate, usage ledger
/// and idempotency journal. cowcat.ai must never call Gemini directly: it
/// runs `router.py call` / `router.py stream` and consumes the result.
/// The primary interaction model the user selected in the chat pane. Read
/// when building the dispatcher subprocess environment so subtask routing
/// never hands the conversation back to its own model.
enum RouterPrimaryModel {
    nonisolated(unsafe) static var identifier: String?
}

/// Stable conversation identity for dispatcher handoffs: <workspace>/<session>.
/// ChatModel keeps it aligned with the pane's active session, and every tool
/// submission passes it as --controller so completions land in the right
/// conversation — never merely the right workspace.
enum RouterController {
    nonisolated(unsafe) static var identity: String?

    /// Map anything outside letters/numbers/._- to "_" so an identity is safe
    /// inside a path segment and a filename; make() adds the single "/"
    /// separator between workspace and session.
    static func sanitize(_ raw: String) -> String {
        let mapped = raw.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "_" }
        return mapped.isEmpty ? "_" : String(mapped.prefix(64))
    }

    static func make(workspace: String, session: String) -> String {
        "\(sanitize(workspace))/\(sanitize(session))"
    }
}

public struct RouterClient: Sendable {
    public struct ModelInfo: Sendable, Identifiable {
        public let name: String
        public let tier: String
        public let family: String
        /// Context window the registry publishes for this model, when it does.
        /// The prompt budget is sized from it instead of a per-provider guess.
        public let context: Int?
        /// Provider-published reply ceiling (`outputTokenLimit`), used to keep
        /// room for the answer inside the window.
        public let maxOutput: Int?
        public var id: String { name }
        public var isFree: Bool { tier == "free" }

        public init(name: String, tier: String, family: String,
                    context: Int? = nil, maxOutput: Int? = nil) {
            self.name = name
            self.tier = tier
            self.family = family
            self.context = context
            self.maxOutput = maxOutput
        }

        /// Context window, treating a non-positive registry value as unknown.
        public var knownContext: Int? {
            guard let context, context > 0 else { return nil }
            return context
        }

        /// Reply ceiling, treating a non-positive registry value as unknown.
        public var knownMaxOutput: Int? {
            guard let maxOutput, maxOutput > 0 else { return nil }
            return maxOutput
        }
    }

    public struct Reply {
        public let model: String
        public let family: String
        public let requestedFamily: String
        public let text: String
        /// Provider thinking returned alongside the reply (reasoning models).
        public let reasoning: String?
        let toolCalls: [ToolCall]
        public let usage: [String: Any]
        public let costUSD: Double?
        public let notionalUSD: Double?
        public let reconciled: Bool
        /// The provider stopped at its output-token ceiling, so the reply (and
        /// any tool calls in it) is incomplete and must not be executed.
        public let truncated: Bool
    }

    /// OpenAI-style `tool_calls` rows -> `ToolCall`. Arguments may arrive as
    /// the protocol's JSON string or (some providers) as an object.
    static func parseToolCalls(_ raw: Any?) -> [ToolCall] {
        guard let rows = raw as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let fn = row["function"] as? [String: Any],
                  let name = fn["name"] as? String, !name.isEmpty else { return nil }
            let args: String
            if let s = fn["arguments"] as? String {
                args = s.isEmpty ? "{}" : s
            } else if let obj = fn["arguments"] as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: obj),
                      let s = String(data: data, encoding: .utf8) {
                args = s
            } else {
                args = "{}"
            }
            return ToolCall(id: (row["id"] as? String) ?? UUID().uuidString,
                            name: name, arguments: args)
        }
    }

    public struct Failure: Error, LocalizedError, Sendable {
        public let code: Int32
        public let kind: String
        public let detail: String
        /// For `credits` failures the router suggests a free/local model that
        /// can serve the turn instead, so chat can retry automatically.
        public let fallbackModel: String?
        public var errorDescription: String? {
            "router \(kind) (exit \(code)): \(detail)"
        }

        public init(code: Int32, kind: String, detail: String,
                    fallbackModel: String? = nil) {
            self.code = code
            self.kind = kind
            self.detail = detail
            self.fallbackModel = fallbackModel
        }
    }

    /// Stable workspace identity passed through MODEL_ROUTER_WORKSPACE.
    /// ChatModel updates this when the active workspace changes; values are
    /// sanitized because they cross into a child process environment.
    public nonisolated(unsafe) static var workspaceID = "cowcat.ai"

    static func sanitizedWorkspaceID(_ raw: String) -> String {
        let allowed = raw.filter { $0.isLetter || $0.isNumber || "._-".contains($0) }
        return allowed.isEmpty ? "cowcat.ai" : String(allowed.prefix(64))
    }

    let scriptURL: URL
    let pythonURL: URL

    public init?(scriptURL: URL? = nil,
          pythonURL: URL? = nil,
          environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let script = scriptURL ?? Self.locateScript(environment: environment) else {
            return nil
        }
        self.scriptURL = script
        if let pythonURL {
            self.pythonURL = pythonURL
        } else if let custom = environment["MODEL_ROUTER_PYTHON"], !custom.isEmpty {
            self.pythonURL = URL(fileURLWithPath: custom)
        } else {
            self.pythonURL = Self.locatePython()
        }
    }

    /// The app bundles its own CPython (Resources/python) so it never depends
    /// on the user installing Python or developer tools. Fall back to a system
    /// interpreter only if the bundle is missing one.
    public static func locatePython() -> URL {
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("python/bin/python3"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        if let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: "/usr/bin/env")
    }

    public static func locateScript(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let explicit = environment["MODEL_ROUTER_SCRIPT"], !explicit.isEmpty {
            let url = URL(fileURLWithPath: explicit)
            if FileManager.default.isReadableFile(atPath: url.path) { return url }
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var candidates: [URL] = []
        // The app ships the dispatcher in its own bundle. That copy is the
        // source of truth and outranks any copy installed into a skill folder,
        // so an app upgrade can never keep running an older dispatcher.
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("Dispatcher/router.py"))
        }
        candidates += [
            cwd.appendingPathComponent("Dispatcher/router.py"),
            cwd.appendingPathComponent("../Dispatcher/router.py"),
        ]
        return candidates.first {
            FileManager.default.isReadableFile(atPath: $0.path)
        }
    }

    public static var isAvailable: Bool { locateScript() != nil }

    /// Value for COWCAT_AI_WAKE_LOCAL_MODELS in a dispatcher subprocess.
    nonisolated public static func wakeLocalEnvironmentValue(_ enabled: Bool) -> String {
        enabled ? "1" : "0"
    }

    // MARK: - Public commands

    public func listGeminiModels(includeBlacklisted: Bool = false) async throws -> [ModelInfo] {
        var args = ["list", "--provider", "gemini", "--json"]
        if includeBlacklisted { args.append("--all") }
        let data = try await run(args)
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw Failure(code: 1, kind: "decode", detail: "list output is not a JSON array")
        }
        return rows.compactMap { row in
            guard let model = row["model"] as? [String: Any],
                  let name = (model["name"] as? String)?.replacingOccurrences(of: "models/", with: "") else {
                return nil
            }
            // `in` is the provider's input-token limit (the real window where
            // it differs from the module's nominal context); `out` its reply
            // ceiling. Both are absent for catalogs that publish neither.
            let window = (model["in"] as? NSNumber)?.intValue
                ?? (model["context"] as? NSNumber)?.intValue
            return ModelInfo(name: name,
                             tier: model["tier"] as? String ?? "gated",
                             family: model["family"] as? String ?? "gemini-other",
                             context: window,
                             maxOutput: (model["out"] as? NSNumber)?.intValue)
        }
    }

    public struct OpenNetModel: Sendable, Equatable {
        public let id: String        // open:<endpoint>:<model>
        public let endpoint: String
        public let name: String      // api_model
        /// Advertised context window when the catalog carries one.
        public let context: Int?
        /// Provider-published reply ceiling when the catalog carries one.
        public let maxOutput: Int?
        /// Tool-calling support when the dispatcher knows it from provider
        /// metadata or a learned call outcome. `nil` means unknown (the
        /// endpoint does not publish parameter metadata), so tools stay
        /// enabled; only an explicit false disables tool specs.
        public let supportsTools: Bool?

        public init(id: String, endpoint: String, name: String,
                    context: Int? = nil, maxOutput: Int? = nil,
                    supportsTools: Bool? = nil) {
            self.id = id
            self.endpoint = endpoint
            self.name = name
            self.context = context
            self.maxOutput = maxOutput
            self.supportsTools = supportsTools
        }

        /// Pure decoder shared by the live command and the offline selftest.
        public static func parseList(_ data: Data) -> [OpenNetModel]? {
            guard let rows = try? JSONSerialization.jsonObject(with: data)
                    as? [[String: Any]] else { return nil }
            return rows.compactMap { row in
                guard let m = row["model"] as? [String: Any],
                      let id = (m["id"] as? String) ?? (m["name"] as? String),
                      let name = m["api_model"] as? String else { return nil }
                let endpoint = m["endpoint"] as? String ?? ""
                let context = (m["context"] as? NSNumber)?.intValue
                let maxOutput = (m["max_output_tokens"] as? NSNumber)?.intValue
                var supportsTools: Bool?
                if let caps = m["capabilities"] as? [String: Any],
                   let tools = caps["tools"] as? Bool {
                    supportsTools = tools
                }
                return OpenNetModel(id: id, endpoint: endpoint, name: name,
                                    context: context, maxOutput: maxOutput,
                                    supportsTools: supportsTools)
            }
        }
    }

    /// Open-network models (HuggingFace, OpenRouter, NVIDIA, …) that the router
    /// currently considers selectable: the caller enabled open-network models
    /// (`COWCAT_AI_ENABLE_OPEN_NET=1`) and each endpoint's API key is present. The
    /// router hides the rest, so key-required models never reach the picker
    /// until a key exists.
    public func listOpenNetModels() async throws -> [OpenNetModel] {
        let data = try await run(["list", "--provider", "open-net", "--json"])
        guard let models = OpenNetModel.parseList(data) else {
            throw Failure(code: 1, kind: "decode",
                          detail: "open-net list output is not a JSON array")
        }
        return models
    }

    /// One entry from the dispatcher's combined model catalog (`list --json`).
    /// Local/LAN rows (`lmstudio-local`, `llamaswap`) are what the app's
    /// provider-gated model menu adds on top of the active endpoint's models.
    public struct RoutedModel: Sendable, Equatable {
        public let id: String          // local:..., llamaswap:<server>:<model>
        public let provider: String    // lmstudio-local, llamaswap, ...
        public let modelClass: String  // local, lan, gemini, huggingface, ...
        public let apiModel: String?
        public let server: String?
        public let context: Int?

        public init(id: String, provider: String, modelClass: String,
                    apiModel: String? = nil, server: String? = nil,
                    context: Int? = nil) {
            self.id = id
            self.provider = provider
            self.modelClass = modelClass
            self.apiModel = apiModel
            self.server = server
            self.context = context
        }

        /// Pure decoder shared by the live command and the offline selftest.
        public static func parseList(_ data: Data) -> [RoutedModel]? {
            guard let rows = try? JSONSerialization.jsonObject(with: data)
                    as? [[String: Any]] else { return nil }
            return rows.compactMap { row in
                guard let m = row["model"] as? [String: Any],
                      let id = (m["id"] as? String) ?? (m["name"] as? String),
                      let provider = row["provider"] as? String,
                      let cls = row["class"] as? String else { return nil }
                return RoutedModel(id: id, provider: provider, modelClass: cls,
                                   apiModel: m["api_model"] as? String,
                                   server: m["server"] as? String,
                                   context: m["context"] as? Int)
            }
        }
    }

    /// Every model the dispatcher currently considers selectable (filtered by
    /// the same open-net toggle and Sensitive mode env as every other call).
    public func listRoutedModels() async throws -> [RoutedModel] {
        let data = try await run(["list", "--json"])
        guard let models = RoutedModel.parseList(data) else {
            throw Failure(code: 1, kind: "decode",
                          detail: "list output is not a JSON array")
        }
        return models
    }

    public struct LlamaswapModel: Sendable, Codable {
        public let id: String          // llamaswap:<server>:<api_model>
        public let server: String
        public let apiModel: String?
        public let context: Int?
        public let status: String      // loaded | unloaded | unknown
        public let capabilityClass: String?

        enum CodingKeys: String, CodingKey {
            case id, server, context, status
            case apiModel = "api_model"
            case capabilityClass = "capability_class"
        }
    }

    /// llama-swap servers (e.g. JaspurrOS) and the live load status of the
    /// models they host. Empty when no llama-swap server is configured with a
    /// key, so the family only appears once a server exists.
    public func llamaswapStatus(server: String? = nil) async throws -> [LlamaswapModel] {
        var args = ["llamaswap", "status", "--json"]
        if let server { args += ["--server", server] }
        return try JSONDecoder().decode([LlamaswapModel].self,
                                        from: try await run(args))
    }

    /// Reconcile the llamaswap inventory overlay with the configured servers.
    public func syncLlamaswap() async throws {
        _ = try await run(["llamaswap", "sync", "--json"])
    }

    /// Force-load a llama-swap model (manual override). Accepts a bare api_model
    /// or `llamaswap:<server>:<model>`; returns the resulting load status.
    public func llamaswapLoad(model: String, server: String? = nil) async throws -> String {
        var args = ["llamaswap", "load", model]
        if let server { args += ["--server", server] }
        let data = try await run(args)
        guard let obj = try JSONSerialization.jsonObject(with: data)
                as? [String: Any], let status = obj["status"] as? String else {
            throw Failure(code: 1, kind: "decode",
                          detail: "llamaswap load output is malformed")
        }
        return status
    }

    // MARK: - Discovery key checks

    /// Presence-only snapshot of the API keys a network scan can use.
    /// The dispatcher never includes secret values in this payload.
    public struct ScanKeys: Sendable, Codable {
        public struct Gemini: Sendable, Codable {
            public let configured: Bool
            public let source: String
        }
        public struct Server: Sendable, Codable {
            public let id: String
            public let urls: [String]
            public let hasKey: Bool
            enum CodingKeys: String, CodingKey {
                case id, urls
                case hasKey = "has_key"
            }
        }
        public struct Endpoint: Sendable, Codable {
            public let id: String
            public let baseURL: String?
            public let hasKey: Bool
            enum CodingKeys: String, CodingKey {
                case id
                case baseURL = "base_url"
                case hasKey = "has_key"
            }
        }
        public struct Llamaswap: Sendable, Codable {
            public let servers: [Server]
        }
        public struct OpenNet: Sendable, Codable {
            public let enabled: Bool
            public let endpoints: [Endpoint]
        }
        public let schema: Int
        public let gemini: Gemini
        public let llamaswap: Llamaswap
        public let openNet: OpenNet
        enum CodingKeys: String, CodingKey {
            case schema, gemini, llamaswap
            case openNet = "open_net"
        }
    }

    /// One provider key from `router.py key list`. `value` is present only
    /// when the caller asked the dispatcher to reveal it; a plain listing has
    /// no secret in the payload.
    public struct APIKeyEntry: Sendable, Codable, Identifiable {
        public let id: String
        public let name: String
        public let category: String
        public let configured: Bool
        public let source: String
        public let envVar: String?
        public let value: String?
        /// Category-qualified id so two providers with the same id cannot
        /// collide in a SwiftUI list.
        public var rowID: String { "\(category):\(id)" }
        enum CodingKeys: String, CodingKey {
            case id, name, category, configured, source, value
            case envVar = "env_var"
        }
    }

    public struct APIKeyList: Sendable, Codable {
        public let schema: Int
        public let configPath: String
        public let providers: [APIKeyEntry]
        enum CodingKeys: String, CodingKey {
            case schema, providers
            case configPath = "config_path"
        }
    }

    /// Result of an authenticated `/models` probe. Never contains the key.
    public struct EndpointProbe: Sendable, Codable {
        public let baseURL: String
        public let status: Int
        public let kind: String
        public let models: [String]
        public let keySource: String
        public let auth: String
        public let ms: Int
        public let detail: String?
        enum CodingKeys: String, CodingKey {
            case status, kind, models, auth, ms, detail
            case baseURL = "base_url"
            case keySource = "key_source"
        }
    }

    private struct EndpointKeyInfo: Sendable, Codable {
        let found: Bool
        let key: String?
        let source: String
    }

    public func scanKeys() async throws -> ScanKeys {
        let data = try await run(["scan-keys", "--json"])
        return try JSONDecoder().decode(ScanKeys.self, from: data)
    }

    /// List every provider key with its source. Values stay omitted unless
    /// `reveal` is true, which maps to the dispatcher's `--reveal` flag.
    public func listKeys(reveal: Bool = false) async throws -> APIKeyList {
        var args = ["key", "list", "--json"]
        if reveal { args.append("--reveal") }
        let data = try await run(args)
        return try JSONDecoder().decode(APIKeyList.self, from: data)
    }

    public func probeEndpoint(_ baseURL: String,
                              timeout: Int = 4) async throws -> EndpointProbe {
        let data = try await run(["probe-endpoint", "--url", baseURL,
                                  "--timeout", String(timeout), "--json"])
        return try JSONDecoder().decode(EndpointProbe.self, from: data)
    }

    /// Deliberate key read for a remote workspace the user added or trusted.
    /// Returns nil when the endpoint has no configured key.
    public func endpointKey(for baseURL: String) async -> String? {
        guard let data = try? await run(["endpoint-key", "--url", baseURL, "--json"]),
              let info = try? JSONDecoder().decode(EndpointKeyInfo.self, from: data),
              info.found else { return nil }
        return info.key
    }

        public func dispatch(task: String, complexity: String = "medium",
                  priority: String = "normal",
                  latencySensitive: Bool = false,
                  policy: String = "balanced",
                  needs: String? = nil,
                  privateOnly: Bool = false,
                  risk: String = "normal") async throws -> [String: Any] {
        var args = ["dispatch", "--task", task, "--complexity", complexity,
                    "--priority", priority, "--policy", policy,
                    "--risk", risk, "--json"]
        if latencySensitive { args.append("--latency-sensitive") }
        if let needs, !needs.isEmpty { args += ["--needs", needs] }
        // Sensitive mode is carried by COWCAT_AI_SENSITIVE (on-device + LAN-only);
        // only an explicit private-only request narrows to This Mac alone.
        if privateOnly {
            args.append("--private-only")
        }
        let data = try await run(args)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(code: 1, kind: "decode", detail: "dispatch output is not an object")
        }
        return obj
    }

    public func call(model: String, body: [String: Any],
              maxOutputTokens: Int? = nil,
              approvalTopic: String? = nil,
              timeout: Int? = nil) async throws -> Reply {
        let bodyFile = try writeBody(body)
        defer { try? FileManager.default.removeItem(at: bodyFile) }
        // --wait: interactive callers (the approval poll, --router-call) wait
        // out a rolling Gemini quota window instead of failing the request.
        // --retries 2: transient per-minute 429/5xx are retried with backoff.
        var args = ["call", "--model", model, "--body-file", bodyFile.path,
                    "--json", "--wait", "--retries", "2"]
        if let maxOutputTokens { args += ["--max-output-tokens", String(maxOutputTokens)] }
        if let approvalTopic { args += ["--approval-topic", approvalTopic] }
        if let timeout { args += ["--timeout", String(max(5, timeout))] }
        let data = try await run(args)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = obj["reply"] as? String else {
            throw Failure(code: 1, kind: "decode", detail: "call output missing reply")
        }
        return Reply(model: obj["model"] as? String ?? model,
                     family: obj["family"] as? String ?? "gemini-other",
                     requestedFamily: obj["requested_family"] as? String ?? model,
                     text: text,
                     reasoning: obj["reasoning"] as? String,
                     toolCalls: Self.parseToolCalls(obj["tool_calls"]),
                     usage: obj["usage"] as? [String: Any] ?? [:],
                     costUSD: obj["cost_usd"] as? Double,
                     notionalUSD: obj["notional_usd"] as? Double,
                     reconciled: obj["reconciled"] as? Bool ?? false,
                     truncated: obj["truncated"] as? Bool ?? false)
    }

    /// Blocking call for any OpenAI-compatible provider (open-network, LM
    /// Studio cloud/local, llama-swap). Every hosted provider runs through the
    /// dispatcher with the same admission, key, and accounting rules.
    public func openaiCall(model: String, body: [String: Any],
                           maxOutputTokens: Int? = nil) async throws -> Reply {
        let bodyFile = try writeBody(body)
        defer { try? FileManager.default.removeItem(at: bodyFile) }
        var args = ["openai-call", "--model", model,
                    "--body-file", bodyFile.path, "--json"]
        if let maxOutputTokens {
            args += ["--max-output-tokens", String(maxOutputTokens)]
        }
        let data = try await run(args)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = obj["reply"] as? String else {
            throw Failure(code: 1, kind: "decode",
                          detail: "openai-call output missing reply")
        }
        return Reply(model: obj["model"] as? String ?? model,
                     family: obj["family"] as? String ?? model,
                     requestedFamily: model, text: text,
                     reasoning: obj["reasoning"] as? String,
                     toolCalls: Self.parseToolCalls(obj["tool_calls"]),
                     usage: obj["usage"] as? [String: Any] ?? [:],
                     costUSD: obj["cost_usd"] as? Double,
                     notionalUSD: obj["notional_usd"] as? Double,
                     reconciled: false,
                     truncated: obj["truncated"] as? Bool ?? false)
    }

    /// Streams parsed events from `router.py stream` (Gemini SSE passthrough):
    /// text deltas, thought parts, and complete functionCall tool invocations.
    func streamEvents(model: String, body: [String: Any],
                    maxOutputTokens: Int? = nil,
                    approvalTopic: String? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            guard let bodyFile = try? writeBody(body) else {
                continuation.finish(throwing: Failure(code: 1, kind: "io",
                                                      detail: "could not write request body"))
                return
            }
            let process = Process()
            process.executableURL = pythonURL
            // --wait: an agent turn can issue more calls per minute than the
            // free Gemini tier allows (15 RPM on flash-lite). Wait for the
            // rolling window instead of failing the turn with a quota error;
            // the router emits a cowcatStatus frame while it waits.
            var args = commandArguments(["stream", "--model", model,
                                         "--body-file", bodyFile.path, "--wait"])
            if let maxOutputTokens { args += ["--max-output-tokens", String(maxOutputTokens)] }
            if let approvalTopic { args += ["--approval-topic", approvalTopic] }
            process.arguments = args
            let env = Self.subprocessEnvironment(
                primaryModel: RouterPrimaryModel.identifier,
                wakeLocalValue: Self.wakeLocalEnvironmentValue(
                    RouterControlSettings.wakeLocalModelsEnabled()),
                mobileMode: RouterControlSettings.mobileDispatcherEnabled(),
                openNetEnabled: RouterControlSettings.openNetModelsEnabled(),
                sensitiveMode: RouterControlSettings.sensitiveModeEnabled(),
                lanTimeoutSeconds: RouterControlSettings.lanTimeoutValue(),
                autoReviewEnabled: RouterControlSettings.autoReviewEnabled())
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let state = StreamState()
            let stderrBox = StderrBox()
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    stderrBox.finish()
                } else {
                    stderrBox.append(data)
                }
            }

            func emit(_ data: Data, isFinal: Bool) {
                state.lock.lock()
                defer { state.lock.unlock() }
                // A prior finish (error or exit) wins; nothing more is yielded.
                guard !state.finished else { return }
                if !data.isEmpty { state.buffer.append(data) }
                func handle(_ line: String) {
                    guard let event = Self.parseStreamLine(line) else { return }
                    if let error = event.error {
                        state.finished = true
                        continuation.finish(throwing: Failure(code: 1, kind: "stream", detail: error))
                        return
                    }
                    if let status = event.status, !status.isEmpty {
                        continuation.yield(.status(status))
                    }
                    if let text = event.text, !text.isEmpty {
                        continuation.yield(.text(text))
                    }
                    if let reasoning = event.reasoning, !reasoning.isEmpty {
                        continuation.yield(.reasoning(reasoning))
                    }
                    if let reason = event.finishReason, !reason.isEmpty {
                        state.finishReason = reason
                    }
                    for frag in event.tools {
                        guard let name = frag.name, !name.isEmpty else { continue }
                        let args = (frag.arguments?.isEmpty == false) ? frag.arguments! : "{}"
                        state.toolCalls.append(ToolCall(
                            id: frag.id ?? UUID().uuidString, name: name,
                            arguments: args,
                            thoughtSignature: frag.thoughtSignature))
                    }
                }
                while let newline = state.buffer.firstIndex(of: 0x0A) {
                    let lineData = state.buffer[state.buffer.startIndex..<newline]
                    state.buffer.removeSubrange(state.buffer.startIndex...newline)
                    handle(String(decoding: lineData, as: UTF8.self))
                }
                if isFinal, !state.buffer.isEmpty {
                    // The last line arrived without a trailing newline; it is
                    // still a line. Without this the final text chunk is lost.
                    let last = String(decoding: state.buffer, as: UTF8.self)
                    state.buffer.removeAll()
                    handle(last)
                }
            }

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { return }
                emit(data, isFinal: false)
            }

            // The termination handler finishes the stream exactly once: it
            // flushes the final line, then marks `finished` so a racing error
            // path cannot yield or finish again.
            process.terminationHandler = { finished in
                outPipe.fileHandleForReading.readabilityHandler = nil
                // Deliver anything still queued in the pipe before finishing.
                emit(outPipe.fileHandleForReading.readDataToEndOfFile(), isFinal: true)
                try? FileManager.default.removeItem(at: bodyFile)
                state.lock.lock()
                let ended = state.finished
                let calls = state.toolCalls
                let finishReason = state.finishReason
                state.finished = true
                state.lock.unlock()
                guard !ended else { return }
                if finished.terminationStatus != 0 {
                    stderrBox.waitForEOF()
                    continuation.finish(throwing: Self.failure(from: stderrBox.data(),
                                                               code: finished.terminationStatus))
                } else {
                    // A turn cut off at the output-token ceiling can carry a
                    // partial functionCall whose arguments are malformed; never
                    // execute it. The text emitted so far still stands.
                    if !calls.isEmpty,
                       !Self.isTruncatedFinish(finishReason) {
                        continuation.yield(.toolCalls(calls))
                    }
                    continuation.finish()
                }
            }

            do {
                try process.run()
            } catch {
                errPipe.fileHandleForReading.readabilityHandler = nil
                try? FileManager.default.removeItem(at: bodyFile)
                continuation.finish(throwing: error)
            }

            continuation.onTermination = { _ in
                if process.isRunning { process.terminate() }
            }
        }
    }

    /// Text-only view of `streamEvents` for callers and tests that only need
    /// deltas.
    public func streamText(model: String, body: [String: Any],
                    maxOutputTokens: Int? = nil,
                    approvalTopic: String? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in self.streamEvents(
                        model: model, body: body,
                        maxOutputTokens: maxOutputTokens,
                        approvalTopic: approvalTopic) {
                        if case .text(let text) = event, !text.isEmpty {
                            continuation.yield(text)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

        public static func logArguments(model: String, tokensIn: Int, tokensOut: Int,
                             duration: Double?, family: String?,
                             countRequest: Bool = true) -> [String] {
        var args = ["log", "--model", model,
                    "--tokens-in", String(tokensIn),
                    "--tokens-out", String(tokensOut), "--json"]
        if let duration { args += ["--duration-s", String(duration)] }
        if let family { args += ["--family", family] }
        // authorize already booked the request slot: never count it twice.
        if !countRequest { args.append("--tokens-only") }
        return args
    }

    public func announce(event: String, task: String? = nil, model: String? = nil,
                  note: String? = nil, id: String? = nil,
                  privateTask: Bool = false) async throws -> [String: Any] {
        var args = ["announce", "--event", event, "--json"]
        if let task { args += ["--task", task] }
        if let model { args += ["--model", model] }
        if let note { args += ["--note", note] }
        if let id { args += ["--id", id] }
        if privateTask { args.append("--private") }
        let data = try await run(args)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func decision(topic: String, approves: Int, denies: Int,
                  workspace: String, note: String? = nil) async throws -> [String: Any] {
        var args = ["decision", "--topic", topic,
                    "--approves", String(approves),
                    "--denies", String(denies),
                    "--workspace", workspace, "--json"]
        if let note { args += ["--note", note] }
        let data = try await run(args)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Narrow proxy for the optional managed-research interactions API. The
    /// router owns the key; provider billing is not priced by the router.
    public func http(method: String = "GET", path: String,
              body: [String: Any]? = nil, timeout: Int = 60) async throws -> Data {
        var args = ["http", "--method", method, "--path", path,
                    "--timeout", String(timeout)]
        var bodyFile: URL?
        if let body {
            let file = try writeBody(body)
            bodyFile = file
            args += ["--body-file", file.path]
        }
        defer { if let bodyFile { try? FileManager.default.removeItem(at: bodyFile) } }
        return try await run(args)
    }

        public func capabilitiesPrompt(model: String? = nil) async throws -> String {
        var args = ["capabilities", "--prompt"]
        if let model { args += ["--model", model] }
        let data = try await run(args)
        return String(decoding: data, as: UTF8.self)
    }

    /// `promptFile` is the non-token channel: the router reads the file itself,
    /// so a large payload never has to be materialised in the caller's context
    /// (or its argv).
    public func interact(task: String, prompt: String? = nil,
                         promptFile: String? = nil,
                         model: String? = nil, policy: String = "balanced",
                         complexity: String = "medium",
                         needs: String? = nil, privateOnly: Bool = false,
                         priority: String = "normal",
                         risk: String? = nil,
                         maxOutputTokens: Int? = nil,
                         thinkingBudget: Int? = nil, maxAttempts: Int? = nil,
                         timeout: Int? = nil,
                         workspace: String? = nil,
                         noStart: Bool = false,
                         delivery: String = "notify",
                         controller: String? = nil) async throws -> [String: Any] {
        var args = ["interact", "--task", task, "--policy", policy,
                    "--complexity", complexity, "--priority", priority,
                    "--json"]
        // Prompt content always travels through a private file: argv is visible
        // in process listings and diagnostics. Keep only routing metadata there.
        var promptFileArg = promptFile
        var temporaryPrompt: URL?
        if let prompt {
            let file = try writePromptText(prompt)
            temporaryPrompt = file
            promptFileArg = file.path
        }
        defer { if let temporaryPrompt { try? FileManager.default.removeItem(at: temporaryPrompt) } }
        if let promptFileArg { args += ["--prompt-file", promptFileArg] }
        if let model { args += ["--model", model] }
        if let needs { args += ["--needs", needs] }
        // Sensitive mode is carried by COWCAT_AI_SENSITIVE (on-device + LAN-only);
        // only an explicit private-only request narrows to This Mac alone.
        if privateOnly {
            args.append("--private-only")
        }
        if let risk { args += ["--risk", risk] }
        if let maxOutputTokens { args += ["--max-output-tokens", String(maxOutputTokens)] }
        if let thinkingBudget { args += ["--thinking-budget", String(thinkingBudget)] }
        if let maxAttempts { args += ["--max-attempts", String(maxAttempts)] }
        if let timeout { args += ["--timeout", String(timeout)] }
        if let workspace { args += ["--workspace", workspace] }
        if noStart { args.append("--no-start") }
        // Handoff delivery: the core validates availability and records a
        // fallback event when the requested mode is not currently honored.
        args += ["--delivery", delivery]
        if let controller { args += ["--controller", controller] }
        let data = try await run(args)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func queueUpdates(id: String, since: Int = 0,
                             wait: Double = 0) async throws -> [String: Any] {
        let data = try await run(["queue", "updates", "--id", id,
                                  "--since", String(since),
                                  "--wait", String(wait), "--json"])
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func queueInbox(workspace: String? = nil,
                           markRead: Bool = false,
                           controller: String? = nil) async throws -> [String: Any] {
        var args = ["queue", "inbox", "--json"]
        if let workspace { args += ["--workspace", workspace] }
        if let controller { args += ["--controller", controller] }
        if markRead { args.append("--mark-read") }
        let data = try await run(args)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Non-delivered handoffs owned by one controller identity: durable
    /// discovery for the idle watcher after a restart or a session switch.
    public func queueHandoffs(controller: String) async throws -> [[String: Any]] {
        let data = try await run(["queue", "handoffs", "--controller", controller,
                                  "--json"])
        let payload = (try JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (payload?["handoffs"] as? [[String: Any]]) ?? []
    }

    /// Start the queue runner when none is alive (no-op when one holds the
    /// lock). Called from the app so a runner that outlived a crash is
    /// restarted under the app's own Local Network permission and lifecycle.
    @discardableResult
    public func ensureQueueRunner(workers: Int = 4) async throws -> Bool {
        let data = try await run(["queue", "ensure-runner", "--workers",
                                  String(workers), "--json"])
        let payload = (try JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (payload?["runner_alive"] as? Bool) ?? false
    }

        public func queueWait(id: String, timeout: Double = 300) async throws -> [String: Any] {
        let data = try await run(["queue", "wait", "--id", id,
                                  "--timeout", String(timeout), "--json"])
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func queueStatus() async throws -> [String: Any] {
        let data = try await run(["queue", "status", "--json"])
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func queueList(limit: Int = 50) async throws -> [String: Any] {
        let data = try await run(["queue", "list", "--limit", String(limit), "--json"])
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func queueGet(id: String) async throws -> [String: Any] {
        let data = try await run(["queue", "get", "--id", id, "--json"])
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Atomically claim a ready handoff for delivery (claim/ack protocol).
    /// A delivered job returns {"state": "delivered"} with no token: the
    /// consumer's skip signal. Conflicts and scope errors throw.
    public func queueClaim(id: String, controller: String? = nil,
                           lease: Int? = nil) async throws -> [String: Any] {
        var args = ["queue", "claim", "--id", id, "--json"]
        if let controller { args += ["--controller", controller] }
        if let lease { args += ["--lease", String(lease)] }
        let data = try await run(args)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Acknowledge a claimed handoff after its result was durably inserted.
    public func queueAck(id: String, token: String,
                         via: String = "notify") async throws -> [String: Any] {
        let data = try await run(["queue", "ack", "--id", id, "--token", token,
                                  "--via", via, "--json"])
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Cancelling another workspace's job needs the operator flag: the queue is
    /// shared by every agent in the mesh and jobs belong to their submitter.
    public func queueCancel(id: String, force: Bool = false) async throws {
        var args = ["queue", "cancel", "--id", id]
        if force { args.append("--force") }
        _ = try await run(args)
    }

    public func queueRetry(id: String) async throws {
        _ = try await run(["queue", "retry", "--id", id])
    }

    public func blacklistRemove(model: String) async throws {
        _ = try await run(["blacklist", "--remove", "--model", model])
    }

    /// Shared paid-model toggle (one setting for every cowcat.ai instance
    /// on this machine; defaults to off).
    public func paidStatus() async throws -> [String: Any] {
        let data = try await run(["paid", "status", "--json"])
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    public func setPaidEnabled(_ enabled: Bool) async throws -> [String: Any] {
        let data = try await run(["paid", enabled ? "enable" : "disable", "--json"])
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Strict-bounds report: per-family headroom plus the daily-token-cap
    /// switches (per model class and the `all` master switch).
    public func boundsStatus() async throws -> [String: Any] {
        let data = try await run(["bounds", "--json"])
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Switch the daily token cap for one model class (`all` is the master
    /// switch). Only daily token caps move; request, rate, spend and loop
    /// bounds stay in force.
    public func setDailyTokenCap(target: String, enabled: Bool) async throws -> [String: Any] {
        let spec = "\(target.lowercased())=\(enabled ? "on" : "off")"
        let data = try await run(["bounds", "--daily-token-cap", spec, "--json"])
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Reconcile the dispatcher registry with the live Gemini catalog: adds
    /// newly served models, retires dead ones. `probe` makes one minimal live
    /// call per eligible model (slow); `assist` asks a working free model to
    /// classify newly discovered entries (best-effort, validated server-side).
    public func refreshRegistry(probe: Bool = false, assist: Bool = false,
                                dryRun: Bool = false) async throws -> [String: Any] {
        var args = ["refresh", "--update-registry", "--json"]
        if probe { args.append("--probe") }
        if assist { args += ["--assist-model", "auto"] }
        if dryRun { args.append("--dry-run") }
        let data = try await run(args)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Probe the open-network providers with their stored keys and write the
    /// reachable catalogues into the registry (`--update-registry`), so the
    /// provider strip can show a keyed provider as connected. Keys alone are not
    /// enough: `connector-status` marks a provider available only when it also
    /// knows at least one of its models, which is why a freshly added key looked
    /// dead until something scanned the catalogue.
    public func probeOpenNet(updateRegistry: Bool = true,
                             timeout: Int = 6) async throws -> [String: Any] {
        var args = ["probe-open-net", "--json", "--timeout", String(timeout)]
        if updateRegistry { args.append("--update-registry") }
        let data = try await run(args)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    public func connectorStatus() async throws -> [String: Any] {
        let data = try await run(["connector-status", "--json"])
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    public func status() async throws -> [String: Any] {
        let data = try await run(["status", "--json"])
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(code: 1, kind: "decode", detail: "status output is not an object")
        }
        return obj
    }

    public func cost(days: Int = 7) async throws -> [String: Any] {
        let data = try await run(["cost", "--days", String(days), "--json"])
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(code: 1, kind: "decode", detail: "cost output is not an object")
        }
        return obj
    }

    // MARK: - API key

    /// The dispatcher owns each provider's key in its own slot (`api_key` for
    /// Gemini, `open_net_keys.<id>`, `llamaswap_keys.<id>`). The app only asks
    /// it to store, clear or report one; the secret travels on stdin, never in
    /// argv. Passing `--provider` is what keeps one provider's key from
    /// overwriting another's.
    public static func keyArguments(_ action: String, provider: String) -> [String] {
        ["key", action, "--provider", provider.isEmpty ? "gemini" : provider,
         "--json"]
    }

    public func storeKey(_ value: String, provider: String = "gemini") throws {
        _ = try runBlocking(Self.keyArguments("set", provider: provider),
                            stdin: value)
    }

    public func clearKey(provider: String = "gemini") throws {
        _ = try runBlocking(Self.keyArguments("clear", provider: provider))
    }

    public func keyStatus(provider: String = "gemini") throws -> [String: Any] {
        let data = try runBlocking(Self.keyArguments("status", provider: provider))
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(code: 1, kind: "decode", detail: "key status is not an object")
        }
        return obj
    }

    // MARK: - Strict bounds gate

    /// Ask for one authorization lease before a session-managed turn.
    /// Returns the lease payload; throws the dispatcher's refusal when a bound
    /// or quota is met (exit 2 arrives as a Failure with the reason inside).
    public func authorize(family: String, model: String,
                          tokens: Int) async throws -> [String: Any] {
        var args = ["authorize", "--family", family, "--json"]
        if !model.isEmpty { args += ["--model", model] }
        if tokens > 0 { args += ["--tokens", String(tokens)] }
        let data = try await run(args)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(code: 1, kind: "decode", detail: "authorize output is not an object")
        }
        return obj
    }

    /// Report what a session-managed turn actually spent, so the next
    /// authorization sees it.
    public func recordUsage(family: String, model: String,
                            tokensIn: Int, tokensOut: Int) async throws {
        var args = ["log", "--family", family,
                    "--tokens-in", String(max(0, tokensIn)),
                    "--tokens-out", String(max(0, tokensOut)), "--json"]
        if !model.isEmpty { args += ["--model", model] }
        _ = try await run(args)
    }

    // MARK: - Process plumbing

    /// Tracks the child process of one `run(_:)` call so cancelling the owning
    /// Swift Task can terminate it. `readDataToEndOfFile()` / `waitUntilExit()`
    /// block a thread and cannot observe cooperative cancellation; without
    /// this, pressing Stop on a routed/LAN model left `router.py openai-call`
    /// running (and talking to the model) until it finished on its own.
    private final class ProcessCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        /// Called right after `process.run()` succeeds. Returns true when the
        /// task was cancelled while the process was launching: the caller must
        /// terminate the just-started child (it slipped past the pre-launch
        /// check) so it cannot run uncancelled to completion.
        func attach(_ process: Process) -> Bool {
            lock.lock()
            if cancelled {
                lock.unlock()
                return true
            }
            self.process = process
            lock.unlock()
            return false
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let running = process
            lock.unlock()
            if let running, running.isRunning { running.terminate() }
        }
    }

    private func run(_ args: [String], stdin: String? = nil) async throws -> Data {
        let cancellation = ProcessCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let data = try self.runBlocking(args,
                                                        stdin: stdin,
                                                        cancellation: cancellation)
                        continuation.resume(returning: data)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Hand one compact, bounded turn record to the dispatcher's interaction
    /// log. The dispatcher decides when to review it in the background and
    /// keeps the learned instructions; this call is best-effort and silent.
    public func recordInteraction(_ payload: [String: Any]) async -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return false }
        do {
            _ = try await run(["record-interaction"], stdin: text)
            return true
        } catch {
            return false
        }
    }

    /// One environment builder for every dispatcher subprocess (final-review
    /// I2): the primary model must be exported to ALL paths — interact and
    /// queue submit included — or a handoff could select the conversation's
    /// own model. Pure for testability; callers pass live settings.
    static func subprocessEnvironment(primaryModel: String?, wakeLocalValue: String,
                                      mobileMode: Bool,
                                      openNetEnabled: Bool = true,
                                      sensitiveMode: Bool = false,
                                      injectDelivery: Bool = true,
                                      pushWatch: Bool = true,
                                      lanTimeoutSeconds: Int = 3600,
                                      autoReviewEnabled: Bool = true) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["MODEL_ROUTER_WORKSPACE"] = workspaceID
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        if let primaryModel {
            env["MODEL_ROUTER_PRIMARY_MODEL"] = primaryModel
        } else {
            // An inherited value from whatever launched us is not this session's
            // primary: never leak it into the router.
            env.removeValue(forKey: "MODEL_ROUTER_PRIMARY_MODEL")
        }
        env["COWCAT_AI_WAKE_LOCAL_MODELS"] = wakeLocalValue
        env["COWCAT_AI_MOBILE_MODE"] = mobileMode ? "1" : "0"
        // Default per-job timeout for local/LAN models: Settings -> Dispatcher
        // -> LAN/local timeout, for very slow local servers (default 1 h).
        env["COWCAT_AI_LAN_TIMEOUT"] = String(max(60, min(604_800, lanTimeoutSeconds)))
        // Open LLM models are hidden behind the Settings toggle; the router
        // hides the open-net family unless this is 1.
        env["COWCAT_AI_ENABLE_OPEN_NET"] = openNetEnabled ? "1" : "0"
        // Sensitive mode forces the dispatcher to on-device models only.
        env["COWCAT_AI_SENSITIVE"] = sensitiveMode ? "1" : "0"
        // The app runs both delivery consumers: natural-round notice injection
        // and the idle completion watcher that wakes a push job's conversation.
        // Without these flags the dispatcher falls back to notify-only.
        env["COWCAT_AI_DELIVERY_INJECT"] = injectDelivery ? "1" : "0"
        env["COWCAT_AI_PUSH_WATCH"] = pushWatch ? "1" : "0"
        // Silent post-job quality reviews are optional: they add a second
        // model call (up to 8k prompt chars + 160 output tokens) per success.
        env["COWCAT_AI_AUTO_REVIEW"] = autoReviewEnabled ? "1" : "0"
        return env
    }

    private func runBlocking(_ args: [String], stdin: String? = nil,
                             cancellation: ProcessCancellation? = nil) throws -> Data {
        if cancellation?.isCancelled == true { throw CancellationError() }
        let process = Process()
        process.executableURL = pythonURL
        process.arguments = commandArguments(args)
        let env = Self.subprocessEnvironment(
            primaryModel: RouterPrimaryModel.identifier,
            wakeLocalValue: Self.wakeLocalEnvironmentValue(
                RouterControlSettings.wakeLocalModelsEnabled()),
            mobileMode: RouterControlSettings.mobileDispatcherEnabled(),
            openNetEnabled: RouterControlSettings.openNetModelsEnabled(),
            sensitiveMode: RouterControlSettings.sensitiveModeEnabled(),
            lanTimeoutSeconds: RouterControlSettings.lanTimeoutValue(),
            autoReviewEnabled: RouterControlSettings.autoReviewEnabled())
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if stdin != nil { process.standardInput = inPipe }
        try process.run()
        // If Stop arrived while the process was launching, terminate it now
        // and let the wait below reap it; cancellation wins over its output.
        if cancellation?.attach(process) == true, process.isRunning {
            process.terminate()
        }
        if let stdin {
            // Throwing variant: a child that exits early yields an error, not
            // an Objective-C exception.
            try? inPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
            try? inPipe.fileHandleForWriting.close()
        }

        var stderrData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()

        // A terminated child exits with SIGTERM's status (15) and no useful
        // stderr; report the cancellation instead of a fake router failure.
        if cancellation?.isCancelled == true { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            throw Self.failure(from: stderrData, code: process.terminationStatus)
        }
        return stdout
    }

    /// Blocking variant used at the end of a stream so usage is never lost when
    /// the app is terminating or the streaming task is cancelled.
    public func logUsageSync(model: String, tokensIn: Int, tokensOut: Int,
                      duration: Double? = nil, family: String? = nil,
                      countRequest: Bool = true) {
        _ = try? runBlocking(Self.logArguments(model: model, tokensIn: tokensIn,
                                               tokensOut: tokensOut,
                                               duration: duration, family: family,
                                               countRequest: countRequest))
    }

    private func commandArguments(_ args: [String]) -> [String] {
        Self.commandArguments(script: scriptURL, python: pythonURL, args: args)
    }

    private static func commandArguments(script: URL, python: URL,
                                         args: [String]) -> [String] {
        // -B: never write __pycache__ into the app bundle. The bundled Python
        // lives inside the signed bundle, and bytecode written at runtime
        // invalidates the code signature (and the notarization seal later).
        if python.path == "/usr/bin/env" {
            return ["python3", "-B", script.path] + args
        }
        return ["-B", script.path] + args
    }

    private static func readAll(_ handle: FileHandle) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: handle.readDataToEndOfFile())
            }
        }
    }

    static func failure(from data: Data, code: Int32) -> Failure {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return Failure(code: code,
                           kind: obj["error"] as? String ?? "error",
                           detail: obj["detail"] as? String ?? "router failed",
                           fallbackModel: obj["fallback"] as? String)
        }
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Failure(code: code, kind: "error",
                       detail: text.isEmpty ? "router failed" : String(text.prefix(800)))
    }

    /// Plain-text prompt file for the router: owner-only, unique, and deleted
    /// as soon as the submit returns.
    private func writePromptText(_ text: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CowcatAIRouter", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString + ".prompt")
        try secureWrite(text, to: url)
        return url
    }

    /// Prompt/body files can carry private conversation text, so they are
    /// created owner-only (0600) from the first byte, never world-readable.
    private func writeBody(_ body: [String: Any]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CowcatAIRouter", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString + ".json")
        let data = try JSONSerialization.data(withJSONObject: body)
        guard let text = String(data: data, encoding: .utf8) else {
            throw Failure(code: 1, kind: "encode", detail: "body is not UTF-8 JSON")
        }
        try secureWrite(text, to: url)
        return url
    }

    /// Shared mutable buffer for the readability handler.
    /// Shared state between the stdout `readabilityHandler` and the process
    /// `terminationHandler`, both of which may run on background threads. The
    /// `finished` flag serialises the stream lifecycle: the two callbacks can
    /// race (an error inside `emit` finishing while `terminationHandler` also
    /// finishes), and `AsyncThrowingStream` must never be yielded after it has
    /// finished.
    private final class StreamState: @unchecked Sendable {
        var buffer = Data()
        var finished = false
        var toolCalls: [ToolCall] = []
        var finishReason: String?
        let lock = NSLock()
    }

    /// True when the provider stopped at its output-token ceiling (`length`
    /// from OpenAI-style APIs, `MAX_TOKENS` from Gemini). The spelling table
    /// is shared with the dispatcher via `ProviderContracts`.
    static func isTruncatedFinish(_ reason: String?) -> Bool {
        ProviderContracts.isTruncatedFinish(reason)
    }

    /// Drains stderr while the child runs, retaining a bounded head for error
    /// reporting. Waiting to read stderr after exit deadlocked on a full pipe.
    private final class StderrBox: @unchecked Sendable {
        private let lock = NSLock()
        private let eof = DispatchSemaphore(value: 0)
        private var buffer = Data()
        private var ended = false
        private let limit = 64 * 1024

        func append(_ data: Data) {
            lock.lock()
            if buffer.count < limit {
                buffer.append(data.prefix(limit - buffer.count))
            }
            lock.unlock()
        }

        func finish() {
            lock.lock()
            let first = !ended
            ended = true
            lock.unlock()
            if first { eof.signal() }
        }

        func waitForEOF() {
            lock.lock()
            let already = ended
            lock.unlock()
            if !already { _ = eof.wait(timeout: .now() + 2) }
        }

        func data() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return buffer
        }
    }

    private struct StreamLine {
        public let text: String?
        let reasoning: String?
        let tools: [SSEParser.ToolFragment]
        let error: String?
        let finishReason: String?
        let status: String?
    }

    /// SSE parser for the router's Gemini stream passthrough (reuses the
    /// shared SSEParser so functionCall parts are recognised here too).
    private static func parseStreamLine(_ line: String) -> StreamLine? {
        guard let event = SSEParser.event(from: line), !event.isDone else { return nil }
        if let error = event.error {
            return StreamLine(text: nil, reasoning: nil, tools: [], error: error,
                              finishReason: event.finishReason, status: nil)
        }
        if let blocked = event.blockReason, !blocked.isEmpty {
            return StreamLine(text: nil, reasoning: nil, tools: [],
                              error: "blocked by provider (\(blocked))",
                              finishReason: event.finishReason, status: nil)
        }
        return StreamLine(text: event.text, reasoning: event.reasoning,
                          tools: event.tools, error: nil,
                          finishReason: event.finishReason, status: event.status)
    }
}
