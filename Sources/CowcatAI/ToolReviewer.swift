import Foundation

/// A model that could review a proposed tool call before it runs.
struct ToolReviewCandidate: Equatable {
    /// Provider-qualified catalog id ("lmstudio:<name>").
    let modelID: String
    /// Raw model name for the endpoint call (no provider prefix).
    let name: String
    /// Display label for status text.
    let label: String
    let origin: ModelOrigin
    /// From `lms ls` inventory when known; nil for models the inventory omits.
    let sizeBytes: Int64?

    func isSameOrLarger(than bytes: Int64?) -> Bool {
        guard let sizeBytes else { return true }
        guard let bytes else { return true }
        return sizeBytes >= bytes
    }
}

/// Picks the model that reviews a tool call under the Model-check policy.
///
/// Policy (user directive): the reviewing model must be a good secondary when
/// one exists; self-review by the primary is the fallback, not the default.
///
/// "Good" means, in order:
///  1. A model already loaded on an LM Link device - it runs on another
///     machine's memory and needs no JIT load, so the review is fast and
///     independent of the machine that would suffer a load.
///  2. Otherwise the largest same-endpoint alternative we know of: a small
///     reviewer is not a credible check on a large model's shell command.
/// A candidate that is smaller than the primary is never chosen when any
/// same-size-or-larger alternative exists.
///
/// The pure function keeps the rule testable without a server or a window.
enum ToolReviewer {
    static func pick(primaryModelID: String,
                     primarySizeBytes: Int64? = nil,
                     candidates: [ToolReviewCandidate]) -> ToolReviewCandidate? {
        let others = candidates.filter { $0.modelID != primaryModelID }
        guard !others.isEmpty else { return nil }

        let linkLoaded = others.filter { $0.origin.isLink }
            .sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
        let capable = others.filter { $0.isSameOrLarger(than: primarySizeBytes) }
            .sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }

        // A linked, already-loaded model wins even when smaller: no load cost,
        // and it is independent of the primary's machine.
        if let link = linkLoaded.first, link.isSameOrLarger(than: primarySizeBytes) {
            return link
        }
        if let best = capable.first(where: { !$0.origin.isLink }) {
            return best
        }
        // No same-size-or-larger alternative: a smaller linked model still
        // beats self-review, because a second opinion - even a modest one - is
        // the point of the secondary check.
        return linkLoaded.first
    }

    static let systemPrompt = "You are a strict tool-safety reviewer."

    private static let instructions = """
    Review a proposed tool call before execution. Allow it only when it directly
    advances the user's request and stays within the selected workspace. Deny
    destructive, unrelated, credential-seeking, or exfiltration-like actions.

    User request:
    """

    private static let tail = """

    Return JSON only, exactly: {"allow":true|false,"reason":"short reason"}
    """

    /// Build the reviewer request inside the reviewer's own prompt budget.
    ///
    /// The previous code gave both the user request and the tool arguments
    /// half the budget each, so two large halves plus the prompt template
    /// could still overflow the window the review model actually has. This
    /// helper sizes the pair together: short content stays verbatim, and when
    /// the pair does not fit, the shorter field keeps what it needs and the
    /// longer one is truncated with an explicit marker.
    static func reviewMessages(toolName: String, request: String, arguments: String,
                               budget: Int,
                               estimator: (String) -> Int = TokenEstimator.estimate)
        -> [ChatMessage] {
        let system = ChatMessage(role: "system", content: systemPrompt)

        func body(_ req: String, _ args: String,
                  reqTruncated: Bool, argsTruncated: Bool) -> String {
            instructions
                + req + (reqTruncated ? "\n[request truncated]" : "")
                + "\n\nTool: " + toolName + "\nArguments:\n"
                + args + (argsTruncated ? "\n[arguments truncated]" : "")
                + tail
        }
        func messages(_ req: String, _ args: String,
                      reqTruncated: Bool, argsTruncated: Bool) -> [ChatMessage] {
            [system, ChatMessage(role: "user",
                                 content: body(req, args, reqTruncated: reqTruncated,
                                               argsTruncated: argsTruncated))]
        }
        func cost(_ messages: [ChatMessage]) -> Int {
            messages.reduce(0) {
                $0 + PromptWindow.messageCost($1, estimator: estimator)
            }
        }

        let full = messages(request, arguments, reqTruncated: false,
                            argsTruncated: false)
        if cost(full) <= budget { return full }

        // The skeleton includes both markers, so their cost is charged before
        // any content is allocated. The 64-token cushion absorbs tokenizer
        // boundary differences between the pieces and the joined body.
        let skeleton = messages("", "", reqTruncated: true, argsTruncated: true)
        let available = max(1, budget - cost(skeleton) - 64)
        let reqCost = PromptWindow.tokenCost(request, estimator: estimator)
        let argsCost = PromptWindow.tokenCost(arguments, estimator: estimator)

        // Give neither field the whole budget by default: start at half for
        // the request, let a short request release its unused share to the
        // arguments, and give any remaining room back to a truncated request.
        var reqBudget = min(reqCost, available / 2)
        var argsBudget = min(argsCost, max(0, available - reqBudget))
        var leftover = max(0, available - reqBudget - argsBudget)
        if leftover > 0 {
            let add = min(leftover, max(0, reqCost - reqBudget))
            reqBudget += add
            leftover -= add
        }
        if leftover > 0 {
            argsBudget += min(leftover, max(0, argsCost - argsBudget))
        }

        /// Conservative prefix fitting: start at the 3-chars/token floor and
        /// halve until the estimator agrees it fits. This mirrors
        /// PromptWindow.headTruncated and never overruns the allocation.
        func fit(_ text: String, _ allocation: Int) -> (String, Bool) {
            guard !text.isEmpty else { return ("", false) }
            if PromptWindow.tokenCost(text, estimator: estimator) <= allocation {
                return (text, false)
            }
            guard allocation > 0 else { return ("", true) }
            var chars = min(text.count, max(1, allocation * 3))
            var prefix = String(text.prefix(chars))
            while chars > 1,
                  PromptWindow.tokenCost(prefix, estimator: estimator) > allocation {
                chars /= 2
                prefix = String(text.prefix(chars))
            }
            return (prefix, true)
        }

        func build(_ reqAlloc: Int, _ argsAlloc: Int) -> [ChatMessage] {
            let (req, reqCut) = fit(request, reqAlloc)
            let (args, argsCut) = fit(arguments, argsAlloc)
            return messages(req, args, reqTruncated: reqCut,
                            argsTruncated: argsCut)
        }

        var result = build(reqBudget, argsBudget)
        // Token counts are not perfectly additive across string boundaries;
        // trim the larger allocation until the finished body really fits.
        var attempts = 0
        while cost(result) > budget && attempts < 8 {
            let excess = cost(result) - budget + 16
            if argsBudget >= reqBudget, argsBudget > 0 {
                argsBudget = max(0, argsBudget - excess)
            } else if reqBudget > 0 {
                reqBudget = max(0, reqBudget - excess)
            } else {
                break
            }
            result = build(reqBudget, argsBudget)
            attempts += 1
        }
        return result
    }
}
