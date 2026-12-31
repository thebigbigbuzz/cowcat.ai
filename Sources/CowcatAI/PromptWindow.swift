import Foundation

/// User-selectable ceiling on the context sent to cloud models.
///
/// `0` means Auto: the request is sized from the model's own context window,
/// whatever the provider publishes, for every provider and model type. A window
/// no provider publishes falls back to `unknownModelWindow` (32k). Any other
/// value caps the prompt budget for cloud requests below the model's window.
/// Local and LAN models are unaffected.
enum CloudContextLimit {
    static let defaultsKey = "CowcatAICloudContextLimit"

    /// Pulldown entries: label + tokens (0 = Auto).
    static let options: [(label: String, tokens: Int)] = [
        ("Auto", 0),
        ("8k", 8_000),
        ("16k", 16_000),
        ("32k", 32_000),
        ("64k", 64_000),
        ("128k", 128_000),
        ("256k", 256_000),
        ("512k", 512_000),
        ("1M", 1_000_000),
    ]

    static func stored(defaults: UserDefaults = .standard) -> Int {
        let value = defaults.integer(forKey: defaultsKey)
        return options.contains { $0.tokens == value } ? value : 0
    }

    static func set(_ tokens: Int, defaults: UserDefaults = .standard) {
        guard options.contains(where: { $0.tokens == tokens }) else { return }
        if tokens == 0 {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(tokens, forKey: defaultsKey)
        }
    }

    static func label(for tokens: Int) -> String {
        options.first { $0.tokens == tokens }?.label ?? "Auto"
    }

    /// Tokens kept back from a window for the model's own reply. A request
    /// that consumes the entire window has no room to answer (the provider
    /// rejects it or returns an empty completion). `maxOutputTokens` is the
    /// model's published reply ceiling when known (Copilot publishes one per
    /// model); the reserve must cover it or a full-window prompt still
    /// overflows once the model answers.
    static func outputReserve(for window: Int, maxOutputTokens: Int? = nil) -> Int {
        let base: Int
        if window > 0 {
            base = min(8_192, max(2_048, window / 5))
        } else {
            base = 2_048
        }
        guard let maxOutput = maxOutputTokens, maxOutput > 0 else { return base }
        let ceiling = window > 0 ? max(1_024, window / 2) : maxOutput
        return min(ceiling, max(base, maxOutput))
    }

    /// Window assumed when no provider publishes one: 32k, the smallest
    /// context a current chat model is expected to hold. Auto sizes the
    /// request from this until the catalog reports a real window.
    static let unknownModelWindow = 32_768

    /// Prompt budget for one request.
    ///
    /// `window` is the model's true context window (`nil` when the provider
    /// publishes none) and `limit` is the cloud-context pulldown, `0` for Auto.
    /// A known window is filled minus `outputReserve`, so the reply always has
    /// room inside the window; the pulldown then caps the prompt below it.
    /// With no published window the pulldown, when set, is the caller's own
    /// ceiling; otherwise the shared 32k default is used, again keeping room
    /// for the reply.
    static func promptBudget(window: Int?, limit: Int,
                             maxOutputTokens: Int? = nil) -> Int {
        if let window, window > 0 {
            let usable = max(1_024, window - outputReserve(
                for: window, maxOutputTokens: maxOutputTokens))
            return limit > 0 ? min(limit, usable) : usable
        }
        // No published window: an explicit pulldown value IS the caller's
        // ceiling, so it is honoured as given. Auto uses the shared 32k
        // default, still keeping room for the reply.
        if limit > 0 { return limit }
        return max(1_024, unknownModelWindow - outputReserve(
            for: unknownModelWindow))
    }
}

/// Fits a chat request into a model's context window.
///
/// The app keeps the full conversation for display/history, but a request must
/// never exceed the selected model's window: local models are often 32k–40k.
/// Older turns are dropped whole; a single oversized newest turn (a large
/// tool output) is head-truncated so the model still sees the intent. An
/// assistant tool-call turn and the tool results answering it are one turn:
/// dropping or truncating only half of it produces an invalid request that
/// strict providers reject ("No tool output found for function call ...").
enum PromptWindow {
    struct Result {
        let messages: [ChatMessage]
        let droppedMessages: Int
        let truncated: Bool
        let estimatedTokens: Int
    }

    /// Short user turn used when a trimmed window (or a raw Gemini transcript)
    /// would otherwise begin with a non-user turn.
    static let trimmedHistorySeed =
        "[Earlier conversation trimmed to fit the model context. "
        + "Continue from the latest message.]"

    /// Conservative token cost. When the BPE tokenizer has not loaded (or is
    /// absent) the heuristic undercounts JSON/code badly, so also apply a
    /// 3-characters-per-token floor. Overestimating only trims a little more.
    static func tokenCost(_ text: String,
                          estimator: (String) -> Int) -> Int {
        max(estimator(text), (text.count + 2) / 3)
    }

    static func messageCost(_ message: ChatMessage,
                            estimator: (String) -> Int) -> Int {
        var cost = tokenCost(message.content, estimator: estimator) + 6
        for call in message.toolCalls ?? [] {
            cost += tokenCost(call.name, estimator: estimator)
                + tokenCost(call.arguments, estimator: estimator) + 8
        }
        return cost
    }

    /// One indivisible piece of history: an assistant tool-call turn plus the
    /// tool results answering it, or a single message.
    private struct Unit {
        var messages: [ChatMessage]
    }

    /// Groups history into units and repairs broken tool pairing so every unit
    /// is a valid request on its own: a call is kept only when its result is
    /// present, a result only when its call is present, and orphan tool
    /// messages are left out (strict providers reject them).
    private static func units(of messages: [ChatMessage]) -> [Unit] {
        var out: [Unit] = []
        var index = 0
        while index < messages.count {
            let message = messages[index]
            if message.role == "assistant",
               let calls = message.toolCalls, !calls.isEmpty {
                var results: [ChatMessage] = []
                var next = index + 1
                while next < messages.count, messages[next].role == "tool" {
                    results.append(messages[next])
                    next += 1
                }
                let callIDs = Set(calls.map(\.id))
                let matchedResults = results.filter { result in
                    guard let id = result.toolCallId else { return false }
                    return callIDs.contains(id)
                }
                let resultIDs = Set(matchedResults.compactMap(\.toolCallId))
                let matchedCalls = calls.filter { resultIDs.contains($0.id) }
                if matchedCalls.isEmpty {
                    // No answers for any call: keep the assistant's text only
                    // (an empty placeholder carries nothing worth sending).
                    if !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        var plain = message
                        plain.toolCalls = nil
                        out.append(Unit(messages: [plain]))
                    }
                } else {
                    var lead = message
                    lead.toolCalls = matchedCalls
                    out.append(Unit(messages: [lead] + matchedResults))
                }
                index = next
            } else if message.role == "tool" {
                index += 1   // orphan result: cannot be sent without its call
            } else if message.role == "assistant",
                      message.content
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                index += 1   // empty placeholder: carries nothing worth sending
            } else {
                out.append(Unit(messages: [message]))
                index += 1
            }
        }
        return out
    }

    private static func unitCost(_ unit: Unit,
                                 estimator: (String) -> Int) -> Int {
        unit.messages.reduce(0) { $0 + messageCost($1, estimator: estimator) }
    }

    static func trim(_ messages: [ChatMessage],
                     budget: Int,
                     estimator: (String) -> Int = TokenEstimator.estimate) -> Result {
        guard budget > 0, !messages.isEmpty else {
            return Result(messages: messages, droppedMessages: 0,
                          truncated: false, estimatedTokens: 0)
        }
        let grouped = units(of: messages)
        var keptReversed: [Unit] = []
        var total = 0
        var truncated = grouped.count != messages.count
        for (index, unit) in grouped.reversed().enumerated() {
            let isNewest = index == 0
            var candidate = unit
            var cost = unitCost(candidate, estimator: estimator)
            if cost > budget {
                // An older oversized turn (and everything before it) is
                // dropped whole. The newest turn stays; its bodies are
                // head-truncated with every call/result pair kept.
                guard isNewest else { break }
                candidate = shrinkUnit(candidate, budget: max(256, budget / 2),
                                       estimator: estimator)
                cost = unitCost(candidate, estimator: estimator)
                truncated = true
            }
            if !keptReversed.isEmpty && total + cost > budget { break }
            keptReversed.append(candidate)
            total += cost
            if isNewest && cost > budget { break }
        }
        var kept = keptReversed.reversed().flatMap(\.messages)
        let keptFromHistory = kept.count
        var estimatedTokens = total
        // A trimmed window can open on any non-user turn: a long tool loop is
        // many consecutive call/result units, so the oldest kept unit is often
        // a call, and trimming can also land on a plain model turn or an orphan
        // tool result. Strict providers reject a transcript whose first turn is
        // not the user's (Gemini: "Please ensure that function call turn comes
        // immediately after a user turn or after a function response turn";
        // OpenAI-style APIs also want a user turn before assistant tool calls).
        // Seed the window with a short user turn so the kept history stays
        // usable.
        if let first = kept.first, first.role != "user" {
            let lead = ChatMessage(role: "user", content: trimmedHistorySeed)
            kept.insert(lead, at: 0)
            estimatedTokens += messageCost(lead, estimator: estimator)
        }
        return Result(messages: kept,
                      droppedMessages: messages.count - keptFromHistory,
                      truncated: truncated || keptFromHistory < messages.count,
                      estimatedTokens: estimatedTokens)
    }

    /// Shrinks the message bodies of one unit to fit `budget`, keeping role,
    /// tool call ids, tool calls and names intact. Tool calls are never
    /// dropped from a truncated turn, so its results stay paired.
    private static func shrinkUnit(_ unit: Unit, budget: Int,
                                   estimator: (String) -> Int) -> Unit {
        let messages = unit.messages
        var fixed = 0
        for message in messages {
            fixed += 6
            for call in message.toolCalls ?? [] {
                fixed += tokenCost(call.name, estimator: estimator)
                    + tokenCost(call.arguments, estimator: estimator) + 8
            }
        }
        let available = max(128, budget - fixed)
        let sizes = messages.map { tokenCost($0.content, estimator: estimator) }
        let total = max(1, sizes.reduce(0, +))
        let shrunk = zip(messages, sizes).map { message, size -> ChatMessage in
            let share = max(64, available * size / total)
            return truncateContent(message, tokens: share, estimator: estimator)
        }
        return Unit(messages: shrunk)
    }

    /// Head-truncates one message's content to roughly `tokens`, preserving
    /// the fields that pair a tool call with its result.
    private static func truncateContent(_ message: ChatMessage, tokens: Int,
                                        estimator: (String) -> Int) -> ChatMessage {
        let text = message.content
        let marker = "\n\n[...truncated to fit the model context...]"
        let markerCost = tokenCost(marker, estimator: estimator)
        guard tokenCost(text, estimator: estimator) > tokens else { return message }
        var chars = min(text.count, max(1, (tokens - markerCost) * 3))
        var head = String(text.prefix(chars))
        while chars > 64,
              tokenCost(head, estimator: estimator) + markerCost > tokens {
            chars /= 2
            head = String(text.prefix(chars))
        }
        return ChatMessage(role: message.role,
                           content: head + marker,
                           toolCallId: message.toolCallId,
                           toolCalls: message.toolCalls,
                           name: message.name)
    }
}
