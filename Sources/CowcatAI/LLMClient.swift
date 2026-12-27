import Foundation

// MARK: - SSE parsing (pure, unit-testable)

enum SSEParser {
    static func payload(from line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        let p = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        return p.isEmpty ? nil : p
    }

    static func isDone(_ line: String) -> Bool { payload(from: line) == "[DONE]" }

    static func jsonObject(from line: String) -> [String: Any]? {
        guard let p = payload(from: line), p != "[DONE]",
              let data = p.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    /// Flatten a provider reasoning field. OpenAI-compatible servers disagree:
    /// LM Studio/llama.cpp send `reasoning_content`, some send `reasoning`, and
    /// OpenRouter sends typed `reasoning_details` parts (text or summary).
    static func reasoningText(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        if let parts = value as? [[String: Any]] {
            let joined = parts.compactMap { part -> String? in
                for key in ["text", "summary", "reasoning"] {
                    if let text = part[key] as? String, !text.isEmpty { return text }
                }
                return nil
            }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    struct ToolFragment {
        let index: Int
        let id: String?
        let name: String?
        let arguments: String?
        /// Gemini 3 thought signature attached to a functionCall part.
        var thoughtSignature: String? = nil
    }

    /// One parsed SSE line. Parsing once keeps the streaming hot path to a single
    /// JSON decode per line while still exposing text, tool and error payloads.
    struct LineEvent {
        var isDone = false
        var text: String?
        var reasoning: String?
        var tools: [ToolFragment] = []
        var error: String?
        var blockReason: String?
        var usage: [String: Any]?
        /// Router-only out-of-band status (e.g. a quota-window wait notice).
        /// Carried on its own `cowcatStatus` field so provider chunks keep
        /// their usual shape and older parsers simply ignore the frame.
        var status: String?
        /// `choices[0].finish_reason` when the provider closes a turn.
        var finishReason: String?
    }

    static func event(from line: String) -> LineEvent? {
        guard let p = payload(from: line) else { return nil }
        if p == "[DONE]" { return LineEvent(isDone: true) }
        guard let data = p.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return LineEvent()
        }
        var event = LineEvent()
        if let status = obj["cowcatStatus"] as? String, !status.isEmpty {
            event.status = status
            return event
        }
        if let err = obj["error"] as? [String: Any] {
            event.error = (err["message"] as? String) ?? "provider error"
        } else if let err = obj["error"] as? String {
            event.error = err
        }
        if let choices = obj["choices"] as? [[String: Any]],
           let first = choices.first,
           let fr = first["finish_reason"] as? String, !fr.isEmpty {
            event.finishReason = fr
        }
        // Gemini SSE: candidates[0].finishReason (STOP, MAX_TOKENS, …)
        if event.finishReason == nil,
           let candidates = obj["candidates"] as? [[String: Any]],
           let fr = candidates.first?["finishReason"] as? String, !fr.isEmpty {
            event.finishReason = fr
        }
        if let choices = obj["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any] {
            if let content = delta["content"] as? String, !content.isEmpty {
                event.text = content
            }
            if let reasoning = reasoningText(delta["reasoning_content"])
                ?? reasoningText(delta["reasoning"])
                ?? reasoningText(delta["reasoning_details"]), !reasoning.isEmpty {
                event.reasoning = reasoning
            }
            if let calls = delta["tool_calls"] as? [[String: Any]] {
                event.tools = calls.map { tc in
                    let fn = tc["function"] as? [String: Any]
                    return ToolFragment(
                        index: tc["index"] as? Int ?? 0,
                        id: tc["id"] as? String,
                        name: fn?["name"] as? String,
                        arguments: fn?["arguments"] as? String)
                }
            }
        }
        // Gemini chunks: candidates[0].content.parts[].text / functionCall
        if let candidates = obj["candidates"] as? [[String: Any]],
           let content = candidates.first?["content"] as? [String: Any],
           let parts = content["parts"] as? [[String: Any]] {
            let thoughts = parts.compactMap {
                ($0["thought"] as? Bool) == true ? $0["text"] as? String : nil
            }
            if !thoughts.isEmpty { event.reasoning = thoughts.joined() }
            let texts = parts.compactMap {
                ($0["thought"] as? Bool) == true ? nil : $0["text"] as? String
            }
            if !texts.isEmpty { event.text = texts.joined() }
            var offset = event.tools.count
            for part in parts {
                guard let call = part["functionCall"] as? [String: Any],
                      let name = call["name"] as? String, !name.isEmpty else { continue }
                let args = call["args"] ?? [String: Any]()
                let json: String
                if let data = try? JSONSerialization.data(withJSONObject: args,
                                                          options: [.sortedKeys]),
                   let text = String(data: data, encoding: .utf8) {
                    json = text
                } else {
                    json = "{}"
                }
                event.tools.append(ToolFragment(
                    index: offset, id: nil, name: name, arguments: json,
                    thoughtSignature: part["thoughtSignature"] as? String))
                offset += 1
            }
        }
        if let feedback = obj["promptFeedback"] as? [String: Any],
           let reason = feedback["blockReason"] as? String {
            event.blockReason = reason
        }
        if let usage = obj["usage"] as? [String: Any] {
            event.usage = usage
        }
        return event
    }

}


enum StreamEvent {
    case text(String)
    /// Provider "thinking" stream (LM Studio reasoning_content, Gemini
    /// thought parts). Routed to the activity panel, never the conversation.
    case reasoning(String)
    case toolCalls([ToolCall])
    /// Live status note from the router, e.g. that it is waiting out the
    /// Gemini rolling quota window instead of failing the turn. Shown in the
    /// status line until the first content arrives; never part of the reply.
    case status(String)
}

// MARK: - LM Studio client (OpenAI-compatible)

struct ChatMessage {
    let role: String
    let content: String
    var toolCallId: String? = nil
    var toolCalls: [ToolCall]? = nil
    /// Tool name for a `tool` message; Gemini functionResponse requires it.
    var name: String? = nil

    func jsonObject() -> [String: Any] {
        var d: [String: Any] = ["role": role, "content": content]
        if let tci = toolCallId { d["tool_call_id"] = tci }
        if let tcs = toolCalls, !tcs.isEmpty {
            // OpenAI protocol: a tool-call turn carries tool_calls with an empty
            // content, never prose alongside it.
            d["content"] = ""
            d["tool_calls"] = tcs.map {
                ["id": $0.id, "type": "function",
                 "function": ["name": $0.name, "arguments": $0.arguments]]
            }
        }
        return d
    }
}

struct LLMClient {
    struct ModelList: Codable {
        struct Item: Codable { let id: String }
        let data: [Item]
    }

    /// Thread-safe last-activity stamp for the streaming stall watchdog.
final class StreamActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()

    func touch() {
        lock.lock()
        last = Date()
        lock.unlock()
    }

    var age: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Date().timeIntervalSince(last)
    }
}

enum ClientError: Error, LocalizedError {
        case http(Int, String? = nil)
        case badResponse
        case badRequestBody
        case provider(String)
        var errorDescription: String? {
            switch self {
            case .http(let code, let detail):
                if let detail, !detail.isEmpty {
                    let lowered = detail.lowercased()
                    if lowered.contains("prompt is too long")
                        || lowered.contains("context length")
                        || lowered.contains("maximum context") {
                        return "Prompt is too long for this model. Start a new chat, remove large tool output, or choose a model with a larger context."
                    }
                    if lowered.contains("model_not_supported")
                        || lowered.contains("requested model is not supported") {
                        return "This GitHub Copilot model isn't included in your plan. Pick another model from the Copilot list, or upgrade your Copilot plan."
                    }
                    return "HTTP \(code): \(detail)"
                }
                return "LM Studio HTTP \(code)"
            case .badResponse: return "unexpected LM Studio response"
            case .badRequestBody: return "could not encode request body"
            case .provider(let message): return message
            }
        }
    }

    let baseURL: URL  // e.g. http://127.0.0.1:1234/v1
    /// Optional Bearer token for keyed remote workspaces (llama-swap etc.).
    /// Resolved through the dispatcher; never persisted on the client.
    var bearerToken: String? = nil
    /// Provider-specific request headers (e.g. GitHub Copilot's integration
    /// and API-version headers). Applied after the standard OpenAI headers.
    var extraHeaders: [String: String] = [:]
    /// Override for the LAN/local request timeout in seconds. `nil`
    /// (production) reads Settings -> Dispatcher -> LAN/local timeout. The
    /// self-test pins it so its assertions verify the built-in defaults and
    /// stay hermetic no matter what the user has stored in preferences.
    var lanTimeoutOverride: TimeInterval? = nil

    /// No SSE data for this long means the stream is dead, not slow.
    static let stallSeconds: TimeInterval = 120
    /// LAN/local model servers (This Mac LM Studio, LM Link, llama-swap on a
    /// private address) can spend minutes processing a large prompt before the
    /// first token and pause while thinking; the watchdog must not kill a
    /// healthy LAN session at the hosted threshold.
    static let lanStallSeconds: TimeInterval = 900
    /// Request timeout for hosted providers.
    static let defaultRequestTimeout: TimeInterval = 600
    /// Request timeout for LAN/local model servers: a long local generation
    /// may run far longer than a hosted request.
    static let lanRequestTimeout: TimeInterval = 3600

    /// True when this client talks to a LAN/local model server.
    var isLANEndpoint: Bool { SensitiveModePolicy.isLANOnly(baseURL) }
    /// True when this client talks to GitHub Copilot's API host.
    var isCopilotEndpoint: Bool {
        let host = (baseURL.host ?? "").lowercased()
        return host == "githubcopilot.com" || host.hasSuffix(".githubcopilot.com")
    }
    /// Copilot's GPT/reasoning models reject `max_tokens` with a bare 400 and
    /// require `max_completion_tokens`; LM Studio and non-GPT models keep
    /// `max_tokens`. The model policies live in the shared provider contract.
    static func usesMaxCompletionTokens(model: String, isCopilot: Bool) -> Bool {
        ProviderContracts.usesMaxCompletionTokens(model: model, isCopilot: isCopilot)
    }
    /// Stall watchdog threshold for this endpoint. Raising the LAN/local
    /// timeout in Settings also extends the stall allowance so a slow prefill
    /// on a huge prompt is not killed while it is still working.
    var stallTimeout: TimeInterval {
        guard isLANEndpoint else { return Self.stallSeconds }
        return max(Self.lanStallSeconds, requestTimeoutInterval / 4)
    }
    /// URLRequest timeout for this endpoint: hosted stays at the fixed
    /// default; LAN/local honours Settings -> Dispatcher -> LAN/local timeout
    /// (never below the built-in 3600 s default).
    var requestTimeoutInterval: TimeInterval {
        guard isLANEndpoint else { return Self.defaultRequestTimeout }
        let configured = lanTimeoutOverride
            ?? TimeInterval(RouterControlSettings.lanTimeoutValue())
        return max(Self.lanRequestTimeout, configured)
    }

    /// Reads at most `limit` characters of an error response so failures are
    /// legible without buffering an unbounded body.
    private static func boundedBody(_ bytes: URLSession.AsyncBytes,
                                    limit: Int) async -> String? {
        var text = ""
        do {
            for try await line in bytes.lines {
                text += line + "\n"
                if text.count >= limit { break }
            }
        } catch {}
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(limit))
    }

    func listModels() async throws -> [String] {
        var req = URLRequest(url: baseURL.appendingPathComponent("models"))
        req.timeoutInterval = 5
        if let bearerToken {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await ProviderHTTP.session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw ClientError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try JSONDecoder().decode(ModelList.self, from: data).data.map(\.id)
    }

    /// Streams assistant text and (optionally) tool calls from
    /// /v1/chat/completions. Tool-call argument fragments are accumulated
    /// across deltas and emitted once when the stream completes.
    func streamChat(model: String,
                    messages: [ChatMessage],
                    tools: [[String: Any]]? = nil,
                    reasoning: String? = nil,
                    maxOutputTokens: Int? = nil,
                    leaseFamily: String = "lmstudio-local",
                    usageFamily: String = "lmstudio-local",
                    reasoningEffortSupported: Bool? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            // Stall watchdog: a stream that stops producing bytes (linked
            // device dropped, model wedged) would otherwise wait forever and
            // leave the app spinning. Cancelling the task interrupts
            // AsyncBytes, and the catch below reports a clear error.
            let activity = StreamActivityClock()
            let stall = stallTimeout
            let requestLimit = requestTimeoutInterval
            let task = Task {
                do {
                    // Sensitive mode is a hard boundary: only This Mac or a
                    // LAN-only model server may receive this request. Any WAN
                    // host, cloud or open-network model is refused here too.
                    if RouterControlSettings.sensitiveModeEnabled() {
                        guard SensitiveModePolicy.isLANOnly(baseURL) else {
                            throw ClientError.provider(
                                "Sensitive mode is on - WAN servers are blocked; use This Mac or a LAN-only server.")
                        }
                        guard !model.hasPrefix("cloud:"), !model.hasPrefix("open:") else {
                            throw ClientError.provider(
                                "Sensitive mode is on - cloud and open-network models are blocked.")
                        }
                    }
                    // The dispatcher authorizes this turn and its bounds apply.
                    // No lease is issued when a cap is met, and the stream never
                    // opens. Local turns on This Mac are gated even with the
                    // routing toggle off, so preferring the local OpenAI
                    // endpoint is a transport choice, never an authorization
                    // bypass.
                    let leaseBooked = try await DispatcherGate.requireLease(
                        model: model,
                        estimatedTokens: messages.reduce(0) { $0 + $1.content.count / 4 },
                        force: DispatcherGate.requiresLeaseAlways(for: model,
                                                                  baseURL: baseURL),
                        family: leaseFamily)
                    var req = URLRequest(
                        url: baseURL.appendingPathComponent("chat/completions"))
                    req.httpMethod = "POST"
                    req.timeoutInterval = requestLimit
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let bearerToken {
                        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
                    }
                    for (name, value) in extraHeaders {
                        req.setValue(value, forHTTPHeaderField: name)
                    }
                    var body: [String: Any] = [
                        "model": model,
                        "messages": LLMClient.normalizedOpenAIMessages(messages)
                            .map { $0.jsonObject() },
                        "stream": true,
                    ]
                    // Ask for the final usage chunk so the router ledger records
                    // real tokens instead of estimates. Only providers whose
                    // contract accepts stream_options receive it; an unknown
                    // field is a 400 on strict OpenAI-compatible gateways.
                    if ProviderContracts.supportsStreamOptions(isCopilot: isCopilotEndpoint) {
                        body["stream_options"] = ["include_usage": true]
                    }
                    if let maxOutputTokens {
                        if LLMClient.usesMaxCompletionTokens(model: model,
                                                            isCopilot: isCopilotEndpoint) {
                            body["max_completion_tokens"] = maxOutputTokens
                        } else {
                            body["max_tokens"] = maxOutputTokens
                        }
                    }
                    if let tools, !tools.isEmpty {
                        body["tools"] = tools
                        body["tool_choice"] = "auto"
                    }
                    // reasoning_effort is not universal: Copilot's non-reasoning
                    // models reject it with a 400, while LM Studio accepts it.
                    if let effort = Self.reasoningEffortValue(reasoning),
                       ProviderContracts.supportsReasoningEffort(
                           model: model, isCopilot: isCopilotEndpoint,
                           catalogCapability: reasoningEffortSupported) {
                        body["reasoning_effort"] = effort
                    }
                    guard JSONSerialization.isValidJSONObject(body) else {
                        throw ClientError.badRequestBody
                    }
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, resp) = try await ProviderHTTP.session.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else {
                        throw ClientError.badResponse
                    }
                    guard http.statusCode == 200 else {
                        let detail = await Self.boundedBody(bytes, limit: 2_000)
                        throw ClientError.http(http.statusCode, detail)
                    }

                    let started = Date()
                    var usage: [String: Any]?
                    var acc: [Int: (id: String, name: String, args: String,
                                    signature: String?)] = [:]
                    var finishReason: String?
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        activity.touch()
                        guard let event = SSEParser.event(from: line) else { continue }
                        if event.isDone { break }
                        if let error = event.error { throw ClientError.provider(error) }
                        if let block = event.blockReason {
                            throw ClientError.provider("request blocked by provider (\(block))")
                        }
                        if let fr = event.finishReason { finishReason = fr }
                        if let u = event.usage { usage = u }
                        if let r = event.reasoning, !r.isEmpty {
                            continuation.yield(.reasoning(r))
                        }
                        if let d = event.text, !d.isEmpty {
                            continuation.yield(.text(d))
                        }
                        for frag in event.tools {
                            var cur = acc[frag.index] ?? (id: frag.id ?? UUID().uuidString,
                                                          name: "", args: "",
                                                          signature: nil as String?)
                            if let id = frag.id, !id.isEmpty { cur.id = id }
                            if let n = frag.name, !n.isEmpty { cur.name = n }
                            if let a = frag.arguments { cur.args += a }
                            if let sig = frag.thoughtSignature { cur.signature = sig }
                            acc[frag.index] = cur
                        }
                    }
                    let wasCancelled = Task.isCancelled
                    // A cancelled turn or a `length`-truncated turn must not
                    // dispatch half-built tool calls; dropping them avoids
                    // executing a tool with incomplete arguments.
                    if !wasCancelled,
                       !RouterClient.isTruncatedFinish(finishReason),
                       !acc.isEmpty {
                        let calls = acc.sorted { $0.key < $1.key }.map {
                            ToolCall(id: $0.value.id, name: $0.value.name,
                                     arguments: $0.value.args.isEmpty ? "{}" : $0.value.args,
                                     thoughtSignature: $0.value.signature)
                        }
                        continuation.yield(.toolCalls(calls))
                    }
                    if let usage,
                       let tin = usage["prompt_tokens"] as? Int,
                       let tout = usage["completion_tokens"] as? Int,
                       let router = RouterClient() {
                        // Only a granted lease has already booked the request
                        // slot; an un-gated turn (routing off for a non-loopback
                        // provider such as Copilot) must count its own request.
                        router.logUsageSync(model: model, tokensIn: tin,
                                            tokensOut: tout,
                                            duration: Date().timeIntervalSince(started),
                                            family: usageFamily,
                                            countRequest: !leaseBooked)
                    }
                    if wasCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.finish()
                } catch {
                    // Cancelling the URLSession task surfaces as URLError.cancelled
                    // (not CancellationError), so classify by the idle clock.
                    if activity.age > stall {
                        continuation.finish(throwing: ClientError.provider(
                            "stream stalled: no data for \(Int(stall))s - "
                            + "the model or its linked device stopped responding"))
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            let watchdog = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if Task.isCancelled { break }
                    if activity.age > stall {
                        task.cancel()
                        break
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                watchdog.cancel()
            }
        }
    }

    /// Streams a GitHub Copilot model.
    ///
    /// Copilot exposes an OpenAI-compatible endpoint at
    /// https://api.githubcopilot.com (`/chat/completions`, `/models` - no `/v1`
    /// prefix). The token comes from the gh CLI login or GH_TOKEN (see
    /// CopilotAuth); nothing is stored by the app. Sensitive mode blocks it
    /// like every other cloud provider. Copilot's catalog is dynamic per
    /// GitHub account, so the lease is requested under the hosted `copilot`
    /// family rather than a static registry entry.
    func streamCopilot(model: String,
                       messages: [ChatMessage],
                       tools: [[String: Any]]? = nil,
                       maxOutputTokens: Int? = nil,
                       responsesOnly: Bool = false,
                       reasoningEffortSupported: Bool? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        if RouterControlSettings.sensitiveModeEnabled() {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: ClientError.provider(
                    "Sensitive mode is on - GitHub Copilot cloud models are blocked."))
            }
        }
        guard let token = CopilotAuth.token() else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: ClientError.provider(
                    "GitHub Copilot: no token. Run `gh auth login` or set GH_TOKEN."))
            }
        }
        if model.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("auto") == .orderedSame {
            return streamCopilotAuto(token: token, messages: messages, tools: tools,
                                     maxOutputTokens: maxOutputTokens,
                                     reasoningEffortSupported: reasoningEffortSupported)
        }
        var copilot = LLMClient(baseURL: CopilotAuth.baseURL, bearerToken: token)
        copilot.extraHeaders = CopilotAuth.chatHeaders
        if responsesOnly {
            // Models whose catalog entry lists only `/responses` reject
            // `/chat/completions`; route them to the Responses API directly.
            return copilot.streamResponses(model: model, messages: messages, tools: tools,
                                           maxOutputTokens: maxOutputTokens,
                                           leaseFamily: "copilot", usageFamily: "copilot")
        }
        return copilot.streamChat(model: model, messages: messages, tools: tools,
                                  maxOutputTokens: maxOutputTokens,
                                  leaseFamily: "copilot", usageFamily: "copilot",
                                  reasoningEffortSupported: reasoningEffortSupported)
    }

    /// Copilot's Auto model: ask the server-side router which model should
    /// answer this turn, then stream that model on its own endpoint with the
    /// scoped `Copilot-Session-Token`. The selection is cached by
    /// `CopilotAuto`, so a multi-step tool loop stays on one model.
    private func streamCopilotAuto(token: String,
                                   messages: [ChatMessage],
                                   tools: [[String: Any]]? = nil,
                                   maxOutputTokens: Int? = nil,
                                   reasoningEffortSupported: Bool? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let prompt = messages.last(where: { $0.role == "user" })?.content
                        ?? messages.last?.content ?? ""
                    let selection = try await CopilotAuto.select(token: token, prompt: prompt)
                    var copilot = LLMClient(baseURL: CopilotAuth.baseURL, bearerToken: token)
                    var headers = CopilotAuth.chatHeaders
                    headers["Copilot-Session-Token"] = selection.sessionToken
                    copilot.extraHeaders = headers
                    let upstream: AsyncThrowingStream<StreamEvent, Error>
                    if selection.usesChatCompletions {
                        upstream = copilot.streamChat(model: selection.modelID,
                                                      messages: messages,
                                                      tools: tools,
                                                      maxOutputTokens: maxOutputTokens,
                                                      leaseFamily: "copilot",
                                                      usageFamily: "copilot",
                                                      reasoningEffortSupported: reasoningEffortSupported)
                    } else if selection.usesResponses {
                        upstream = copilot.streamResponses(model: selection.modelID,
                                                           messages: messages,
                                                           tools: tools,
                                                           maxOutputTokens: maxOutputTokens,
                                                           leaseFamily: "copilot",
                                                           usageFamily: "copilot")
                    } else {
                        throw ClientError.provider(
                            "GitHub Copilot Auto picked \(selection.modelID), which uses an endpoint cowcat.ai does not support yet"
                            + (selection.endpoints.isEmpty ? "." : " (\(selection.endpoints.joined(separator: ", ")))."))
                    }
                    for try await event in upstream {
                        if Task.isCancelled { break }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled { return }
                    if case ClientError.http(let code, _) = error, code == 401 || code == 403 {
                        CopilotAuto.invalidate()
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Streams a Copilot Responses API model (`/responses`). Auto can pick
    /// models that are served only by the Responses API (e.g. mai-code-2-flash
    /// on a Free plan); the request shape and SSE event translation live in
    /// `CopilotResponses` so they stay unit-testable.
    func streamResponses(model: String,
                         messages: [ChatMessage],
                         tools: [[String: Any]]? = nil,
                         maxOutputTokens: Int? = nil,
                         leaseFamily: String = "copilot",
                         usageFamily: String = "copilot") -> AsyncThrowingStream<StreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            let activity = StreamActivityClock()
            let stall = stallTimeout
            let requestLimit = requestTimeoutInterval
            let task = Task {
                do {
                    if RouterControlSettings.sensitiveModeEnabled() {
                        guard SensitiveModePolicy.isLANOnly(baseURL) else {
                            throw ClientError.provider(
                                "Sensitive mode is on - WAN servers are blocked; use This Mac or a LAN-only server.")
                        }
                        guard !model.hasPrefix("cloud:"), !model.hasPrefix("open:") else {
                            throw ClientError.provider(
                                "Sensitive mode is on - cloud and open-network models are blocked.")
                        }
                    }
                    let leaseBooked = try await DispatcherGate.requireLease(
                        model: model,
                        estimatedTokens: messages.reduce(0) { $0 + $1.content.count / 4 },
                        force: DispatcherGate.requiresLeaseAlways(for: model,
                                                                  baseURL: baseURL),
                        family: leaseFamily)
                    var req = URLRequest(url: baseURL.appendingPathComponent("responses"))
                    req.httpMethod = "POST"
                    req.timeoutInterval = requestLimit
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let bearerToken {
                        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
                    }
                    for (name, value) in extraHeaders {
                        req.setValue(value, forHTTPHeaderField: name)
                    }
                    let body = CopilotResponses.requestBody(model: model, messages: messages,
                                                            tools: tools,
                                                            maxOutputTokens: maxOutputTokens)
                    guard JSONSerialization.isValidJSONObject(body) else {
                        throw ClientError.badRequestBody
                    }
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, resp) = try await ProviderHTTP.session.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else {
                        throw ClientError.badResponse
                    }
                    guard http.statusCode == 200 else {
                        let detail = await Self.boundedBody(bytes, limit: 2_000)
                        throw ClientError.http(http.statusCode, detail)
                    }

                    let started = Date()
                    var usage: (input: Int, output: Int)?
                    var calls: [ToolCall] = []
                    var yieldedText = false
                    var completed = false
                    var truncated = false
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        activity.touch()
                        guard let event = CopilotResponses.event(from: line) else { continue }
                        if let error = event.error { throw ClientError.provider(error) }
                        if let r = event.reasoning, !r.isEmpty {
                            continuation.yield(.reasoning(r))
                        }
                        if let t = event.text, !t.isEmpty {
                            yieldedText = true
                            continuation.yield(.text(t))
                        }
                        if let call = event.functionCall { calls.append(call) }
                        if let u = event.usage { usage = u }
                        if event.truncated { truncated = true }
                        if event.done {
                            completed = true
                            if !yieldedText, let t = event.completedText, !t.isEmpty {
                                continuation.yield(.text(t))
                            }
                            if calls.isEmpty, !event.completedCalls.isEmpty {
                                calls = event.completedCalls
                            }
                            break
                        }
                    }
                    let wasCancelled = Task.isCancelled
                    // Only a completed, untruncated response carries whole tool
                    // calls; a cancelled/interrupted/incomplete stream may hold
                    // partial arguments that must never be executed.
                    if completed, !wasCancelled, !truncated, !calls.isEmpty {
                        continuation.yield(.toolCalls(calls))
                    }
                    if let usage, let router = RouterClient() {
                        // Same rule as chat/completions: book the request
                        // here unless a granted lease already did.
                        router.logUsageSync(model: model, tokensIn: usage.input,
                                            tokensOut: usage.output,
                                            duration: Date().timeIntervalSince(started),
                                            family: usageFamily,
                                            countRequest: !leaseBooked)
                    }
                    if wasCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.finish()
                } catch {
                    if activity.age > stall {
                        continuation.finish(throwing: ClientError.provider(
                            "stream stalled: no data for \(Int(stall))s - "
                            + "the model or its linked device stopped responding"))
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            let watchdog = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if Task.isCancelled { break }
                    if activity.age > stall {
                        task.cancel()
                        break
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                watchdog.cancel()
            }
        }
    }

    /// Streams Gemini through the model-router skill. The router owns the key,
    /// quota reservation, paid gate and ledger; Swift only parses SSE text.
    func streamGemini(model: String,
                      messages: [ChatMessage],
                      tools: [[String: Any]]? = nil,
                      maxOutputTokens: Int? = nil,
                      approvalTopic: String? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            if RouterControlSettings.sensitiveModeEnabled() {
                continuation.finish(throwing: ClientError.provider(
                    "Sensitive mode is on - Gemini cloud models are blocked."))
                return
            }
            guard let router = RouterClient() else {
                continuation.finish(throwing: RouterClient.Failure(
                    code: 6, kind: "router_unavailable",
                    detail: "model-router skill not found; set MODEL_ROUTER_SCRIPT"))
                return
            }
            let body = LLMClient.geminiBody(messages: messages, tools: tools,
                                            maxOutputTokens: maxOutputTokens)
            let upstream = router.streamEvents(model: model, body: body,
                                               maxOutputTokens: maxOutputTokens,
                                               approvalTopic: approvalTopic)
            let task = Task {
                do {
                    for try await event in upstream {
                        if Task.isCancelled { break }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Chat against an open-network model (`open:<endpoint>:<model>`). The
    /// dispatcher makes one blocking call through `openai-call`; the reply is
    /// delivered as a text event plus any tool calls the model requested.
    func streamOpenNetwork(routerModel: String,
                           messages: [ChatMessage],
                           tools: [[String: Any]]? = nil,
                           maxOutputTokens: Int? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            // Sensitive mode blocks hosted open-network routes here; routed
            // Local/LAN ids (`local:`, `llamaswap:`) are checked by the
            // dispatcher itself under COWCAT_AI_SENSITIVE, which knows the
            // configured server URLs and refuses anything not LAN-only.
            if RouterControlSettings.sensitiveModeEnabled(),
               !(routerModel.hasPrefix("local:")
                 || routerModel.hasPrefix("llamaswap:")) {
                continuation.finish(throwing: ClientError.provider(
                    "Sensitive mode is on - open-network models are blocked."))
                return
            }
            guard let router = RouterClient() else {
                continuation.finish(throwing: RouterClient.Failure(
                    code: 6, kind: "router_unavailable",
                    detail: "model-router skill not found; set MODEL_ROUTER_SCRIPT"))
                return
            }
            var body: [String: Any] = [
                "messages": LLMClient.normalizedOpenAIMessages(messages)
                    .map { $0.jsonObject() },
                "stream": false,
            ]
            // A LAN/LM Link model must not be silently cut off at a default
            // token cap. Callers that need a budget (title scan, research)
            // still pass maxOutputTokens explicitly; normal chat omits it so
            // the server's own context/stop limits govern the reply.
            if let maxOutputTokens {
                body["max_tokens"] = maxOutputTokens
            } else if let cap = Self.defaultOpenNetworkMaxTokens(
                for: routerModel,
                mobile: RouterControlSettings.mobileDispatcherEnabled()) {
                body["max_tokens"] = cap
            }
            if let tools, !tools.isEmpty {
                body["tools"] = tools
                body["tool_choice"] = "auto"
            }
            let task = Task {
                do {
                    // Open-provider models run through `openai-call`, the same
                    // dispatcher path the queue uses. `call` is Gemini-only and
                    // would reject every open:<endpoint>:<model> id.
                    let reply = try await router.openaiCall(model: routerModel,
                                                            body: body)
                    // Routed Local/LAN/open models come back as one blocking
                    // reply; carry the provider's thinking to the activity pane.
                    if let reasoning = reply.reasoning, !reasoning.isEmpty {
                        continuation.yield(.reasoning(reasoning))
                    }
                    if !reply.text.isEmpty { continuation.yield(.text(reply.text)) }
                    // A reply cut off at the output ceiling can carry a partial
                    // tool call with malformed arguments; never hand it to the
                    // loop. The text already yielded stands.
                    if !reply.toolCalls.isEmpty, !reply.truncated {
                        continuation.yield(.toolCalls(reply.toolCalls))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension LLMClient {
    /// OpenAI-compatible servers enforce a strict chat template: at most one
    /// system message and only at index 0 (llama.cpp rejects a later system
    /// message with `Jinja Exception: System message must be at the beginning`).
    /// The app injects separate context prefixes (workspace rules,
    /// capabilities, dispatcher hint), so fold every system message into one
    /// leading system message. Non-system order is preserved verbatim.
    static func normalizedOpenAIMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        let system = messages.filter { $0.role == "system" }
        guard !system.isEmpty else { return messages }
        // Already canonical: one system message at the front. Leave the exact
        // content untouched so normal requests are byte-identical.
        if system.count == 1, messages.first?.role == "system" { return messages }
        var rest = messages.filter { $0.role != "system" }
        let merged = ChatMessage(role: "system",
                                 content: system.map(\.content).joined(separator: "\n\n"))
        rest.insert(merged, at: 0)
        return rest
    }

    /// Default reply cap for dispatcher-routed open-network calls. Hosted
    /// routes stay bounded; local/LAN routes (including LM Link devices) are
    /// uncapped so a long answer is never truncated by the transport.
    ///
    /// In mobile mode the Swift client omits the desktop 4096-token default so
    /// the dispatcher can apply its hosted-only 700-token cap (and leave LAN
    /// routes uncapped) at execution time.
    static func defaultOpenNetworkMaxTokens(for routerModel: String,
                                            mobile: Bool = false) -> Int? {
        if mobile { return nil }
        if routerModel.hasPrefix("local:")
            || routerModel.hasPrefix("llamaswap:") {
            return nil
        }
        return 4096
    }

    /// Builds a Gemini generateContent body from chat messages, including
    /// functionCall / functionResponse turns and functionDeclarations tools.
    /// LM Studio accepts none/minimal/low/medium/high/xhigh, not "off";
    /// "auto" omits the field so the model decides.
    static func reasoningEffortValue(_ reasoning: String?) -> String? {
        guard let reasoning, reasoning != "auto" else { return nil }
        return reasoning == "off" ? "none" : reasoning
    }

    static func geminiBody(messages: [ChatMessage],
                           tools: [[String: Any]]? = nil,
                           maxOutputTokens: Int? = nil) -> [String: Any] {
        let system = messages.filter { $0.role == "system" }
            .map(\.content).joined(separator: "\n")
        var callNames: [String: String] = [:]
        for message in messages {
            for call in message.toolCalls ?? [] { callNames[call.id] = call.name }
        }
        var contents: [[String: Any]] = []
        // Function names from the immediately preceding model turn. A
        // functionResponse is only valid right after the call it answers; an
        // orphan response (e.g. from a broken/trimmed history) is rejected by
        // Gemini, so it is dropped here as the last line of defence.
        var pendingCalls: [String: Int] = [:]
        for message in messages where message.role != "system" {
            switch message.role {
            case "assistant":
                var parts: [[String: Any]] = []
                var names: [String] = []
                if let calls = message.toolCalls, !calls.isEmpty {
                    // Assistant prose precedes the call it introduces, matching
                    // the shape Gemini models emit themselves.
                    if !message.content.isEmpty,
                       !message.content.hasPrefix("[tool] ") {
                        parts.append(["text": message.content])
                    }
                    for call in calls {
                        let args = jsonObject(call.arguments) ?? [:]
                        var part: [String: Any] = [
                            "functionCall": ["name": call.name, "args": args]
                        ]
                        // Gemini 3 requires the signature returned with the
                        // functionCall to be echoed back with the tool result.
                        // Old sessions predate signature capture; the API's
                        // documented bypass keeps those histories usable.
                        part["thoughtSignature"] = call.thoughtSignature
                            ?? "skip_thought_signature_validator"
                        parts.append(part)
                        names.append(call.name)
                    }
                } else if !message.content
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parts.append(["text": message.content])
                }
                // An empty model turn (no text, no calls) carries nothing and
                // wastes tokens; strict providers can also reject it. Skip it.
                if parts.isEmpty { continue }
                contents.append(["role": "model", "parts": parts])
                pendingCalls = [:]
                for name in names { pendingCalls[name, default: 0] += 1 }
            case "tool":
                // Prefer the name of the call this result answers; a stored
                // tool name can be stale or absent after session restore.
                let name = message.toolCallId.flatMap { callNames[$0] }
                    ?? message.name ?? "tool"
                guard let count = pendingCalls[name], count > 0 else { continue }
                if count == 1 { pendingCalls.removeValue(forKey: name) }
                else { pendingCalls[name] = count - 1 }
                contents.append(["role": "user", "parts": [
                    ["functionResponse": ["name": name,
                                          "response": ["result": message.content]]]
                ]])
            default:
                // Keep user turns even when empty: Gemini accepts an empty
                // text part, and it may be the turn that keeps a function call
                // from leading or the request from ending on a model turn.
                contents.append(["role": "user", "parts": [["text": message.content]]])
                pendingCalls = [:]
            }
        }
        // Gemini rejects a transcript whose first content is a function call
        // ("Please ensure that function call turn comes immediately after a
        // user turn or after a function response turn"). PromptWindow already
        // seeds trimmed windows; this catches any other caller.
        if let first = contents.first,
           (first["role"] as? String) == "model",
           let parts = first["parts"] as? [[String: Any]],
           parts.contains(where: { $0["functionCall"] != nil }) {
            contents.insert(["role": "user",
                             "parts": [["text": PromptWindow.trimmedHistorySeed]]],
                            at: 0)
        }
        // Gemini also rejects requests that end on a model turn. Normal chat
        // always ends on the current user prompt or a function response; this
        // guards direct callers and odd restored histories. If the model turn
        // contains unanswered functionCall parts, plain user text does not
        // close them: Gemini expects one matching functionResponse per call
        // in the immediately following user turn, or rejects with 400.
        if contents.isEmpty {
            contents.append(["role": "user", "parts": [["text": ""]]])
        } else if let last = contents.last,
                  (last["role"] as? String) == "model" {
            let parts = last["parts"] as? [[String: Any]] ?? []
            let responses: [[String: Any]] = parts.compactMap { part in
                guard let call = part["functionCall"] as? [String: Any],
                      let name = call["name"] as? String else { return nil }
                var functionResponse: [String: Any] = [
                    "name": name,
                    "response": [
                        "error": "Tool execution was interrupted; no result is available."
                    ]
                ]
                if let id = call["id"] { functionResponse["id"] = id }
                return ["functionResponse": functionResponse]
            }
            if responses.isEmpty {
                contents.append(["role": "user",
                                 "parts": [["text": "(continue)"]]])
            } else {
                contents.append(["role": "user", "parts": responses])
            }
        }
        var body: [String: Any] = ["contents": contents]
        if !system.isEmpty {
            body["systemInstruction"] = ["parts": [["text": system]]]
        }
        if let tools, !tools.isEmpty {
            let declarations = geminiFunctionDeclarations(from: tools)
            if !declarations.isEmpty {
                body["tools"] = [["functionDeclarations": declarations]]
            }
        }
        if let maxOutputTokens, maxOutputTokens > 0 {
            body["generationConfig"] = ["maxOutputTokens": maxOutputTokens]
        }
        return body
    }

    private static func jsonObject(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Converts OpenAI tool specs into Gemini functionDeclarations.
    static func geminiFunctionDeclarations(from tools: [[String: Any]]) -> [[String: Any]] {
        tools.compactMap { spec in
            guard let fn = spec["function"] as? [String: Any],
                  let name = fn["name"] as? String, !name.isEmpty else { return nil }
            var decl: [String: Any] = ["name": name]
            if let description = fn["description"] as? String, !description.isEmpty {
                decl["description"] = description
            }
            if let parameters = fn["parameters"] as? [String: Any] {
                decl["parameters"] = geminiSchema(parameters)
            }
            return decl
        }
    }

    /// Gemini's Schema is an OpenAPI subset: lowercase JSON Schema types are
    /// rejected, `type` arrays (`["string", "null"]`) are not a Gemini type,
    /// and `anyOf`/`oneOf` unions are not part of the subset. Convert each to
    /// one concrete uppercase type with `nullable` preserved so every tool
    /// schema the app offers (including dispatcher batch args) converts.
    static func geminiSchema(_ schema: [String: Any]) -> [String: Any] {
        let outerDescription = schema["description"] as? String
        var source = schema
        var nullable = source["nullable"] as? Bool ?? false
        func branchIsNull(_ branch: [String: Any]) -> Bool {
            if let type = branch["type"] as? String {
                return type.lowercased() == "null"
            }
            if let types = branch["type"] as? [Any] {
                return !types.isEmpty && types.allSatisfy {
                    ($0 as? String)?.lowercased() == "null"
                }
            }
            return false
        }
        func branchIsObject(_ branch: [String: Any]) -> Bool {
            if let type = branch["type"] as? String {
                return type.lowercased() == "object"
            }
            if let types = branch["type"] as? [Any] {
                return types.contains { ($0 as? String)?.lowercased() == "object" }
            }
            return branch["properties"] != nil
        }
        let union = (source["anyOf"] as? [[String: Any]])
            ?? (source["oneOf"] as? [[String: Any]])
        if let union, !union.isEmpty {
            let nonNull = union.filter { !branchIsNull($0) }
            if nonNull.count != union.count { nullable = true }
            if let picked = nonNull.first(where: branchIsObject) ?? nonNull.first {
                source = picked
                if picked["description"] == nil, let outerDescription {
                    source["description"] = outerDescription
                }
                if let branchNullable = picked["nullable"] as? Bool, branchNullable {
                    nullable = true
                }
            }
        }
        var out: [String: Any] = [:]
        var scalarType: String?
        if let type = source["type"] as? String {
            let lowered = type.lowercased()
            if lowered == "null" { nullable = true } else { scalarType = type.uppercased() }
        } else if let types = source["type"] as? [Any] {
            for case let text as String in types {
                let lowered = text.lowercased()
                if lowered == "null" { nullable = true; continue }
                if scalarType == nil { scalarType = text.uppercased() }
            }
        }
        // A schema written without an explicit `type` still needs one in
        // Gemini's subset; infer it from the structure it carries.
        if scalarType == nil {
            if source["properties"] != nil {
                scalarType = "OBJECT"
            } else if source["items"] != nil {
                scalarType = "ARRAY"
            } else if source["enum"] != nil {
                scalarType = "STRING"
            }
        }
        if let scalarType { out["type"] = scalarType }
        if let description = source["description"] as? String {
            out["description"] = description
        }
        // Empty enum/properties/required carry no constraint but still cost
        // tokens on every request; omit them. A JSON `null` enum member is
        // expressed as `nullable` instead of an invalid enum value.
        if let values = source["enum"] as? [Any] {
            let concrete = values.filter { !($0 is NSNull) }
            if concrete.count != values.count { nullable = true }
            if !concrete.isEmpty { out["enum"] = concrete }
        }
        if let properties = source["properties"] as? [String: Any], !properties.isEmpty {
            var converted: [String: Any] = [:]
            for (key, value) in properties {
                if let sub = value as? [String: Any] { converted[key] = geminiSchema(sub) }
            }
            out["properties"] = converted
        }
        if let required = source["required"] as? [String], !required.isEmpty {
            out["required"] = required
        }
        if let items = source["items"] as? [String: Any] {
            out["items"] = geminiSchema(items)
        }
        if let format = source["format"] as? String { out["format"] = format }
        if nullable { out["nullable"] = true }
        return out
    }
}
