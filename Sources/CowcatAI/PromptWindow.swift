import Foundation

/// User-selectable ceiling on the context sent to cloud models.
///
/// `0` means Auto: each provider's built-in prompt budget is used (200k for
/// Gemini, 20k for the other hosted routes). Any other value caps the prompt
/// budget for cloud requests at that many tokens (never above the model's own
/// window). Local and LAN models are unaffected.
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
    /// rejects it or returns an empty completion).
    static func outputReserve(for window: Int) -> Int {
        guard window > 0 else { return 2_048 }
        return min(8_192, max(2_048, window / 5))
    }

    /// The prompt budget a cloud request may use. `auto` is the provider's
    /// built-in budget; an explicit limit replaces it but is still bounded by
    /// the model's own window (with an output reserve) so a small-window model
    /// is never overfilled.
    static func cloudBudget(auto: Int, limit: Int, modelWindow: Int) -> Int {
        guard limit > 0 else { return auto }
        let window = modelWindow > 0 ? modelWindow : limit
        let usable = max(1_024, window - outputReserve(for: window))
        return min(limit, usable)
    }
}

/// Fits a chat request into a model's context window.
///
/// The app keeps the full conversation for display/history, but a request must
/// never exceed the selected model's window: local models are often 32k–40k.
/// Older messages are dropped whole; a single oversized newest message (a large
/// tool output) is head-truncated so the model still sees the intent.
enum PromptWindow {
    struct Result {
        let messages: [ChatMessage]
        let droppedMessages: Int
        let truncated: Bool
        let estimatedTokens: Int
    }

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

    static func trim(_ messages: [ChatMessage],
                     budget: Int,
                     estimator: (String) -> Int = TokenEstimator.estimate) -> Result {
        guard budget > 0, !messages.isEmpty else {
            return Result(messages: messages, droppedMessages: 0,
                          truncated: false, estimatedTokens: 0)
        }
        var keptReversed: [ChatMessage] = []
        var total = 0
        var truncated = false
        for (index, message) in messages.reversed().enumerated() {
            var candidate = message
            var cost = messageCost(candidate, estimator: estimator)
            let isNewest = index == 0
            if cost > budget {
                guard isNewest else { continue }   // drop an oversized old turn
                candidate = headTruncated(candidate, budget: max(256, budget / 2),
                                          estimator: estimator)
                cost = messageCost(candidate, estimator: estimator)
                truncated = true
            }
            if !keptReversed.isEmpty && total + cost > budget { break }
            keptReversed.append(candidate)
            total += cost
            if isNewest && cost > budget { break }
        }
        let kept = Array(keptReversed.reversed())
        return Result(messages: kept,
                      droppedMessages: messages.count - kept.count,
                      truncated: truncated || kept.count < messages.count,
                      estimatedTokens: total)
    }

    private static func headTruncated(_ message: ChatMessage,
                                      budget: Int,
                                      estimator: (String) -> Int) -> ChatMessage {
        // Shrink until the slice actually fits: JSON/code can be ~1 token per
        // character, so a fixed chars-per-token guess is not safe. Start from
        // a 3-chars-per-token guess instead of the whole string so a 64 KB
        // tool output costs one or two tokenizer passes, not a dozen.
        let text = message.content
        var chars = min(text.count, max(256, budget * 3))
        var head = String(text.prefix(chars))
        while chars > 256, tokenCost(head, estimator: estimator) > budget {
            chars /= 2
            head = String(text.prefix(chars))
        }
        let marker = "\n\n[...truncated to fit the model context...]"
        return ChatMessage(role: message.role,
                           content: head + marker,
                           toolCallId: message.toolCallId,
                           toolCalls: nil,
                           name: message.name)
    }
}
