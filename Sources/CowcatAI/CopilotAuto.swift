import Foundation

// MARK: - Copilot Auto selection

/// The model Copilot's Auto router picked for this session, plus the scoped
/// session token that authorizes calls to it.
struct CopilotAutoSelection {
    let modelID: String
    let sessionToken: String
    /// Endpoints the selected model supports, e.g. ["/responses"] or
    /// ["/chat/completions"]. Empty means a legacy chat model.
    let endpoints: [String]
    let expiresAt: Date
    let contextLength: Int?
    let maxOutputTokens: Int?

    var usesResponses: Bool { endpoints.contains("/responses") }
    var usesChatCompletions: Bool {
        endpoints.isEmpty || endpoints.contains("/chat/completions")
    }
}

/// GitHub Copilot's server-side Auto model router.
///
/// Copilot Free/Student plans are auto-only: `/models` marks every row
/// `model_picker_enabled: false`, and metered models answer
/// `model_not_supported` when called directly. `POST /auto` with the last user
/// message returns a `selected_model` and a `session_token` scoped to that
/// model; the model is then called on its own endpoint with the
/// `Copilot-Session-Token` header. The selection is cached until shortly
/// before it expires (and capped at 15 minutes) so a tool-call loop stays on
/// one model.
enum CopilotAuto {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached:
        (token: String, prompt: String, selection: CopilotAutoSelection, at: Date)?
    /// Never reuse a selection longer than this even if its token lives longer.
    static let maxCacheAge: TimeInterval = 15 * 60

    static func invalidate() {
        lock.lock()
        cached = nil
        lock.unlock()
    }

    /// Context metadata for the cached Auto selection matching this prompt.
    /// Chat uses it to size the request and the context meter from the model
    /// Copilot actually chose, instead of the generic Copilot fallback.
    static func cachedSelection(forPrompt prompt: String) -> CopilotAutoSelection? {
        let keyPrompt = String(prompt.suffix(4_000))
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        guard let c = cached, c.prompt == keyPrompt,
              now < c.selection.expiresAt.addingTimeInterval(-60),
              now.timeIntervalSince(c.at) < maxCacheAge else { return nil }
        return c.selection
    }

    /// Parse a `POST /auto` response. Pure so the selftest can cover it.
    static func parseSelection(_ data: Data) -> CopilotAutoSelection? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionToken = obj["session_token"] as? String,
              !sessionToken.isEmpty,
              let model = obj["selected_model"] as? [String: Any],
              let modelID = model["id"] as? String, !modelID.isEmpty else {
            return nil
        }
        let endpoints = model["supported_endpoints"] as? [String] ?? []
        let limits = (model["capabilities"] as? [String: Any])?["limits"] as? [String: Any]
        let context = limits?["max_context_window_tokens"] as? Int
        let maxOutput = limits?["max_output_tokens"] as? Int
        let expires = (obj["expires_at"] as? NSNumber)?.doubleValue
        let expiresAt = expires.map { Date(timeIntervalSince1970: $0) }
            ?? Date().addingTimeInterval(maxCacheAge)
        return CopilotAutoSelection(modelID: modelID,
                                    sessionToken: sessionToken,
                                    endpoints: endpoints,
                                    expiresAt: expiresAt,
                                    contextLength: context,
                                    maxOutputTokens: maxOutput)
    }

    /// Ask Copilot's Auto router which model should answer `prompt`.
    static func select(token: String, prompt: String) async throws -> CopilotAutoSelection {
        let now = Date()
        // The selection is scoped to the prompt that produced it: the Auto
        // router picks a model per task, so a tool loop on the same user
        // prompt reuses its model, while a new prompt/conversation re-routes
        // instead of inheriting another chat's model for 15 minutes.
        let keyPrompt = String(prompt.suffix(4_000))
        lock.lock()
        if let c = cached, c.token == token, c.prompt == keyPrompt,
           now < c.selection.expiresAt.addingTimeInterval(-60),
           now.timeIntervalSince(c.at) < maxCacheAge {
            let hit = c.selection
            lock.unlock()
            return hit
        }
        lock.unlock()

        var req = URLRequest(url: CopilotAuth.baseURL.appendingPathComponent("auto"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        CopilotAuth.applyHeaders(&req, token: token)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["prompt": keyPrompt]) else {
            throw LLMClient.ClientError.badRequestBody
        }
        req.httpBody = body

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            throw LLMClient.ClientError.provider(
                "GitHub Copilot Auto selection failed: \(error.localizedDescription)")
        }
        guard let http = resp as? HTTPURLResponse else {
            throw LLMClient.ClientError.badResponse
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            CopilotAuth.invalidate()
            // The rejected bearer may also have left a dead selection cached;
            // clear it here so a concurrent caller cannot reuse it.
            invalidate()
        }
        guard http.statusCode == 200 else {
            throw LLMClient.ClientError.http(
                http.statusCode, String(data: data, encoding: .utf8))
        }
        guard let selection = parseSelection(data) else {
            throw LLMClient.ClientError.provider(
                "GitHub Copilot Auto returned no model selection.")
        }
        lock.lock()
        cached = (token, keyPrompt, selection, now)
        lock.unlock()
        return selection
    }
}

// MARK: - Copilot Responses API (pure helpers)

/// Translation and SSE parsing for Copilot's OpenAI-compatible Responses API
/// (`/responses`), which serves the models Auto picks on Free/Student plans.
/// Kept pure so the request shape and event decoding are unit-testable.
enum CopilotResponses {
    /// One parsed Responses SSE event. `done` marks the end of the stream.
    struct LineEvent {
        var text: String?
        var reasoning: String?
        /// A completed function_call output item (emitted by output_item.done).
        var functionCall: ToolCall?
        /// Fallbacks carried by `response.completed` (used if no deltas came).
        var completedText: String?
        var completedCalls: [ToolCall] = []
        var error: String?
        var usage: (input: Int, output: Int)?
        var done = false
    }

    /// Convert the app's OpenAI-chat tool specs to Responses tool specs.
    /// `{"type":"function","function":{...}}` becomes
    /// `{"type":"function","name":...,"description":...,"parameters":...}`.
    static func responseTools(_ tools: [[String: Any]]) -> [[String: Any]] {
        tools.compactMap { spec in
            if let fn = spec["function"] as? [String: Any],
               let name = fn["name"] as? String, !name.isEmpty {
                var out: [String: Any] = ["type": "function", "name": name]
                if let description = fn["description"] as? String, !description.isEmpty {
                    out["description"] = description
                }
                if let parameters = fn["parameters"] as? [String: Any] {
                    out["parameters"] = parameters
                }
                return out
            }
            if (spec["type"] as? String) == "function",
               let name = spec["name"] as? String, !name.isEmpty {
                return spec
            }
            return nil
        }
    }

    /// Build a streaming `/responses` request body from chat messages.
    static func requestBody(model: String,
                            messages: [ChatMessage],
                            tools: [[String: Any]]? = nil,
                            maxOutputTokens: Int? = nil) -> [String: Any] {
        var instructions: [String] = []
        var input: [[String: Any]] = []
        for message in messages {
            switch message.role {
            case "system", "developer":
                if !message.content.isEmpty { instructions.append(message.content) }
            case "assistant":
                if let calls = message.toolCalls, !calls.isEmpty {
                    if !message.content.isEmpty, !message.content.hasPrefix("[tool] ") {
                        input.append(["role": "assistant", "content": message.content])
                    }
                    for call in calls {
                        input.append(["type": "function_call",
                                      "call_id": call.id,
                                      "name": call.name,
                                      "arguments": call.arguments])
                    }
                } else {
                    input.append(["role": "assistant", "content": message.content])
                }
            case "tool":
                input.append(["type": "function_call_output",
                              "call_id": message.toolCallId ?? "",
                              "output": message.content])
            default:
                input.append(["role": "user", "content": message.content])
            }
        }
        var body: [String: Any] = [
            "model": model,
            "input": input,
            "stream": true,
        ]
        if !instructions.isEmpty {
            body["instructions"] = instructions.joined(separator: "\n\n")
        }
        if let maxOutputTokens { body["max_output_tokens"] = maxOutputTokens }
        if let tools, !tools.isEmpty {
            let converted = responseTools(tools)
            if !converted.isEmpty {
                body["tools"] = converted
                body["tool_choice"] = "auto"
            }
        }
        return body
    }

    /// Parse one SSE `data:` line from the Responses stream.
    static func event(from line: String) -> LineEvent? {
        guard let payload = SSEParser.payload(from: line) else { return nil }
        if payload == "[DONE]" { return LineEvent(done: true) }
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return LineEvent()
        }
        var event = LineEvent()
        let type = (obj["type"] as? String) ?? ""
        switch type {
        case "response.output_text.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty { event.text = delta }
        case "response.output_text.done":
            if let text = obj["text"] as? String, !text.isEmpty { event.completedText = text }
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty { event.reasoning = delta }
        case "response.output_item.done":
            if let item = obj["item"] as? [String: Any],
               (item["type"] as? String) == "function_call",
               let name = item["name"] as? String, !name.isEmpty {
                let callID = (item["call_id"] as? String)
                    ?? (item["id"] as? String) ?? UUID().uuidString
                let args = (item["arguments"] as? String) ?? ""
                event.functionCall = ToolCall(id: callID, name: name,
                                              arguments: args.isEmpty ? "{}" : args)
            }
        case "response.completed":
            event.done = true
            guard let response = obj["response"] as? [String: Any] else { break }
            if let err = response["error"] as? [String: Any] {
                event.error = (err["message"] as? String) ?? "GitHub Copilot response failed."
            } else if (response["status"] as? String) == "failed" {
                event.error = "GitHub Copilot response failed."
            }
            if let usage = response["usage"] as? [String: Any] {
                let tin = (usage["input_tokens"] as? NSNumber)?.intValue ?? 0
                let tout = (usage["output_tokens"] as? NSNumber)?.intValue ?? 0
                event.usage = (tin, tout)
            }
            if let output = response["output"] as? [[String: Any]] {
                var textParts: [String] = []
                for item in output {
                    let itemType = (item["type"] as? String) ?? ""
                    if itemType == "function_call",
                       let name = item["name"] as? String, !name.isEmpty {
                        let callID = (item["call_id"] as? String)
                            ?? (item["id"] as? String) ?? UUID().uuidString
                        let args = (item["arguments"] as? String) ?? ""
                        event.completedCalls.append(ToolCall(
                            id: callID, name: name,
                            arguments: args.isEmpty ? "{}" : args))
                    } else if itemType == "message",
                              let content = item["content"] as? [[String: Any]] {
                        for part in content where (part["type"] as? String) == "output_text" {
                            if let text = part["text"] as? String, !text.isEmpty {
                                textParts.append(text)
                            }
                        }
                    }
                }
                if !textParts.isEmpty { event.completedText = textParts.joined() }
            }
        case "response.failed":
            event.done = true
            if let response = obj["response"] as? [String: Any],
               let err = response["error"] as? [String: Any] {
                event.error = (err["message"] as? String) ?? "GitHub Copilot response failed."
            } else if let err = obj["error"] as? [String: Any] {
                event.error = (err["message"] as? String) ?? "GitHub Copilot response failed."
            } else {
                event.error = "GitHub Copilot response failed."
            }
        case "error":
            if let err = obj["error"] as? [String: Any] {
                event.error = (err["message"] as? String) ?? "GitHub Copilot error."
            } else if let message = obj["message"] as? String {
                event.error = message
            } else {
                event.error = "GitHub Copilot error."
            }
        default:
            break
        }
        return event
    }
}
