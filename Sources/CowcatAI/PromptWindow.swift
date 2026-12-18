import Foundation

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
        // character, so a fixed chars-per-token guess is not safe.
        let text = message.content
        var chars = text.count
        var head = text
        while chars > 256, tokenCost(head, estimator: estimator) > budget {
            chars /= 2
            head = String(text.prefix(chars))
        }
        let marker = "\n\n[...truncated to fit the model context...]"
        return ChatMessage(role: message.role,
                           content: head + marker,
                           toolCallId: message.toolCallId,
                           toolCalls: nil)
    }
}
