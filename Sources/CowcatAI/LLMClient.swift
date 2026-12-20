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

    struct ToolFragment {
        let index: Int
        let id: String?
        let name: String?
        let arguments: String?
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
    }

    static func event(from line: String) -> LineEvent? {
        guard let p = payload(from: line) else { return nil }
        if p == "[DONE]" { return LineEvent(isDone: true) }
        guard let data = p.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return LineEvent()
        }
        var event = LineEvent()
        if let err = obj["error"] as? [String: Any] {
            event.error = (err["message"] as? String) ?? "provider error"
        } else if let err = obj["error"] as? String {
            event.error = err
        }
        if let choices = obj["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any] {
            if let content = delta["content"] as? String, !content.isEmpty {
                event.text = content
            }
            if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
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
        // Gemini chunks: candidates[0].content.parts[].text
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
}

// MARK: - LM Studio client (OpenAI-compatible)

struct ChatMessage {
    let role: String
    let content: String
    var toolCallId: String? = nil
    var toolCalls: [ToolCall]? = nil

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

    /// No SSE data for this long means the stream is dead, not slow.
    static let stallSeconds: TimeInterval = 120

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
        let (data, resp) = try await URLSession.shared.data(for: req)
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
                    maxOutputTokens: Int? = nil) -> AsyncThrowingStream<StreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            // Stall watchdog: a stream that stops producing bytes (linked
            // device dropped, model wedged) would otherwise wait forever and
            // leave the app spinning. Cancelling the task interrupts
            // AsyncBytes, and the catch below reports a clear error.
            let activity = StreamActivityClock()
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
                    // Dispatch on => the dispatcher authorizes this turn and its
                    // bounds apply. No lease is issued when a cap is met, and the
                    // stream never opens.
                    try await DispatcherGate.requireLease(
                        model: model,
                        estimatedTokens: messages.reduce(0) { $0 + $1.content.count / 4 })
                    var req = URLRequest(
                        url: baseURL.appendingPathComponent("chat/completions"))
                    req.httpMethod = "POST"
                    req.timeoutInterval = 600
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let bearerToken {
                        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
                    }
                    var body: [String: Any] = [
                        "model": model,
                        "messages": messages.map { $0.jsonObject() },
                        "stream": true,
                        // Ask LM Studio for the final usage chunk so the router
                        // ledger records real tokens instead of estimates.
                        "stream_options": ["include_usage": true],
                    ]
                    if let maxOutputTokens { body["max_tokens"] = maxOutputTokens }
                    if let tools, !tools.isEmpty {
                        body["tools"] = tools
                        body["tool_choice"] = "auto"
                    }
                    if let reasoning, reasoning != "auto" {
                        body["reasoning_effort"] = reasoning
                    }
                    guard JSONSerialization.isValidJSONObject(body) else {
                        throw ClientError.badRequestBody
                    }
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else {
                        throw ClientError.badResponse
                    }
                    guard http.statusCode == 200 else {
                        let detail = await Self.boundedBody(bytes, limit: 2_000)
                        throw ClientError.http(http.statusCode, detail)
                    }

                    let started = Date()
                    var usage: [String: Any]?
                    var acc: [Int: (id: String, name: String, args: String)] = [:]
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        activity.touch()
                        guard let event = SSEParser.event(from: line) else { continue }
                        if event.isDone { break }
                        if let error = event.error { throw ClientError.provider(error) }
                        if let block = event.blockReason {
                            throw ClientError.provider("request blocked by provider (\(block))")
                        }
                        if let u = event.usage { usage = u }
                        if let r = event.reasoning, !r.isEmpty {
                            continuation.yield(.reasoning(r))
                        }
                        if let d = event.text, !d.isEmpty {
                            continuation.yield(.text(d))
                        }
                        for frag in event.tools {
                            var cur = acc[frag.index] ?? (id: frag.id ?? UUID().uuidString,
                                                          name: "", args: "")
                            if let id = frag.id, !id.isEmpty { cur.id = id }
                            if let n = frag.name, !n.isEmpty { cur.name = n }
                            if let a = frag.arguments { cur.args += a }
                            acc[frag.index] = cur
                        }
                    }
                    if !acc.isEmpty {
                        let calls = acc.sorted { $0.key < $1.key }.map {
                            ToolCall(id: $0.value.id, name: $0.value.name,
                                     arguments: $0.value.args.isEmpty ? "{}" : $0.value.args)
                        }
                        continuation.yield(.toolCalls(calls))
                    }
                    if let usage,
                       let tin = usage["prompt_tokens"] as? Int,
                       let tout = usage["completion_tokens"] as? Int,
                       let router = RouterClient() {
                        router.logUsageSync(model: model, tokensIn: tin,
                                            tokensOut: tout,
                                            duration: Date().timeIntervalSince(started),
                                            family: "lmstudio-local",
                                            countRequest: false)
                    }
                    continuation.finish()
                } catch {
                    // Cancelling the URLSession task surfaces as URLError.cancelled
                    // (not CancellationError), so classify by the idle clock.
                    if activity.age > Self.stallSeconds {
                        continuation.finish(throwing: ClientError.provider(
                            "stream stalled: no data for \(Int(Self.stallSeconds))s - "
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
                    if activity.age > Self.stallSeconds {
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
            let body = LLMClient.geminiBody(messages: messages)
            let upstream = router.streamText(model: model, body: body,
                                             maxOutputTokens: maxOutputTokens,
                                             approvalTopic: approvalTopic)
            let task = Task {
                do {
                    for try await delta in upstream {
                        if Task.isCancelled { break }
                        continuation.yield(.text(delta))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Chat against an open-network model (`open:<endpoint>:<model>`). The model
    /// is not served by the local LM Studio and has no tool support, so the
    /// dispatcher makes one blocking call and the reply is delivered as a single
    /// text event. Tools are unavailable, matching the registry's `tools: false`.
    func streamOpenNetwork(routerModel: String,
                           messages: [ChatMessage]) -> AsyncThrowingStream<StreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            if RouterControlSettings.sensitiveModeEnabled() {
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
            let body: [String: Any] = [
                "messages": messages.map { ["role": $0.role, "content": $0.content] },
                "stream": false,
                "max_tokens": 4096,
            ]
            let task = Task {
                do {
                    // Open-provider models run through `openai-call`, the same
                    // dispatcher path the queue uses. `call` is Gemini-only and
                    // would reject every open:<endpoint>:<model> id.
                    let reply = try await router.openaiCall(model: routerModel,
                                                            body: body)
                    if !reply.text.isEmpty { continuation.yield(.text(reply.text)) }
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
    /// Builds a Gemini generateContent body from chat messages. Tool results are
    /// preserved as user-visible text rather than silently dropped.
    static func geminiBody(messages: [ChatMessage]) -> [String: Any] {
        let system = messages.filter { $0.role == "system" }
            .map(\.content).joined(separator: "\n")
        let contents: [[String: Any]] = messages
            .filter { $0.role != "system" }
            .map { message in
                var text = message.content
                if message.role == "tool" { text = "Tool result:\n" + text }
                return ["role": message.role == "assistant" ? "model" : "user",
                        "parts": [["text": text]]]
            }
        var body: [String: Any] = ["contents": contents]
        if !system.isEmpty {
            body["systemInstruction"] = ["parts": [["text": system]]]
        }
        return body
    }
}
