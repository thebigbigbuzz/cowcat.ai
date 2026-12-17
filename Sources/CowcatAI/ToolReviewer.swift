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
}
