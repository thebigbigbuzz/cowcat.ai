import AppKit
import SwiftUI

/// Remaining-token headroom shown in the model pickers as a simple
/// red/yellow/green dot. Deliberately has no numeric form: the dot answers
/// "will my next requests keep going through?" without inviting arithmetic.
enum TokenHeadroom: String, Equatable {
    case plenty
    case low
    case critical

    /// Green from half the budget left, yellow from a fifth, red below that
    /// or once nothing is left. `nil` when no capacity is known.
    static func level(remaining: Int, capacity: Int) -> TokenHeadroom? {
        guard capacity > 0 else { return nil }
        if remaining <= 0 { return .critical }
        let ratio = Double(remaining) / Double(capacity)
        if ratio >= 0.5 { return .plenty }
        if ratio >= 0.2 { return .low }
        return .critical
    }

    /// Conversation-fit thresholds shared with the status-strip context meter.
    static func contextLevel(usedTokens: Int, contextLength: Int?) -> TokenHeadroom? {
        guard let context = contextLength, context > 0 else { return nil }
        let ratio = Double(max(0, usedTokens)) / Double(context)
        if ratio >= 0.9 { return .critical }
        if ratio >= 0.7 { return .low }
        return .plenty
    }

    /// Ordering used to pick the most urgent dot in a provider submenu.
    var severity: Int {
        switch self {
        case .plenty: return 0
        case .low: return 1
        case .critical: return 2
        }
    }

    var label: String {
        switch self {
        case .plenty: return "plenty left"
        case .low: return "running low"
        case .critical: return "nearly exhausted"
        }
    }

    var help: String { "Remaining tokens: \(label)" }

    var color: Color {
        switch self {
        case .plenty: return AppTheme.ok
        case .low: return AppTheme.warn
        case .critical: return AppTheme.danger
        }
    }

    @MainActor
    private static var imageCache: [String: NSImage] = [:]

    /// Pre-colored dot for `Menu` rows: AppKit flattens a tinted SF Symbol to
    /// monochrome there, so the dot is rasterized like the cat glyphs.
    @MainActor
    func menuImage(size: CGFloat = 8) -> NSImage {
        let key = "\(rawValue)-\(size)"
        if let cached = Self.imageCache[key] { return cached }
        let renderer = ImageRenderer(content:
            Circle().fill(color).frame(width: size, height: size))
        renderer.scale = 2
        let image = renderer.nsImage
            ?? NSImage(size: NSSize(width: size, height: size))
        image.isTemplate = false
        Self.imageCache[key] = image
        return image
    }
}

/// The same dot for ordinary SwiftUI rows (the model capsule, the Models
/// window). No numbers: colour and a qualitative accessibility label.
struct TokenHeadroomDot: View {
    let level: TokenHeadroom
    var size: CGFloat = 8
    var helpPrefix: String = "Remaining tokens"

    var body: some View {
        Circle()
            .fill(level.color)
            .frame(width: size, height: size)
            .help("\(helpPrefix): \(level.label)")
            .accessibilityLabel("\(helpPrefix): \(level.label)")
    }
}

/// Per-family remaining daily token quota, parsed from the dispatcher's
/// `status --json` output. Only families with a real daily token quota
/// (Gemini's free-tier input TPD) carry a level; families without one are
/// omitted, so the picker simply shows no dot ("when available").
struct TokenQuotaSnapshot: Equatable {
    var families: [String: TokenHeadroom] = [:]

    static let empty = TokenQuotaSnapshot()

    static func parse(status: [String: Any]) -> TokenQuotaSnapshot {
        var out = TokenQuotaSnapshot()
        guard let families = status["families"] as? [String: Any] else { return out }
        for (family, raw) in families {
            guard let info = raw as? [String: Any] else { continue }
            let configured = (info["quota_configured"] as? Bool) ?? true
            guard configured else { continue }
            // A switched-off daily token cap means tokens are not bounded.
            let capEnabled = (info["daily_token_cap_enabled"] as? Bool) ?? true
            guard capEnabled else { continue }
            let rpd = (info["rpd"] as? NSNumber)?.intValue
            let requests = (info["requests"] as? NSNumber)?.intValue ?? 0
            if let rpd, rpd == 0 {
                // Requests disabled for this family (paid-only).
                out.families[family] = .critical
                continue
            }
            if let rpd, rpd > 0, requests >= rpd {
                // Request quota spent: no token budget is reachable today.
                out.families[family] = .critical
                continue
            }
            if let cap = (info["tpd_input"] as? NSNumber)?.intValue, cap > 0 {
                let used = (info["input_tokens"] as? NSNumber)?.intValue ?? 0
                out.families[family] = TokenHeadroom.level(remaining: cap - used,
                                                          capacity: cap)
            }
        }
        return out
    }

    /// The router records each Gemini model's quota family in its model
    /// listing; fall back to the model name when the catalog has not loaded.
    static func family(for model: AppModel,
                       geminiFamilies: [String: String] = ModelCatalog.geminiFamilies)
        -> String? {
        guard model.provider == .gemini else { return nil }
        let bare = model.name.replacingOccurrences(of: "models/", with: "")
        if let known = geminiFamilies[bare], !known.isEmpty { return known }
        let lower = bare.lowercased()
        if lower.contains("gemma") { return "gemma4-api" }
        if lower.contains("flash-lite") { return "gemini-flash-lite" }
        if lower.contains("flash") { return "gemini-flash" }
        if lower.contains("pro") { return "gemini-pro" }
        return nil
    }

    func headroom(for model: AppModel,
                  geminiFamilies: [String: String] = ModelCatalog.geminiFamilies)
        -> TokenHeadroom? {
        guard let family = Self.family(for: model, geminiFamilies: geminiFamilies)
        else { return nil }
        return families[family]
    }

    /// Most urgent level in a group, for the provider submenu label.
    func worst(for models: [AppModel],
               geminiFamilies: [String: String] = ModelCatalog.geminiFamilies)
        -> TokenHeadroom? {
        models.compactMap { headroom(for: $0, geminiFamilies: geminiFamilies) }
            .max { $0.severity < $1.severity }
    }
}

/// Polls the dispatcher's quota status for the model picker. A failed status
/// read keeps the last good snapshot; only a missing dispatcher clears it.
@MainActor
final class TokenQuotaStore: ObservableObject {
    @Published private(set) var snapshot = TokenQuotaSnapshot.empty
    private var refreshing = false

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        guard let client = RouterClient() else {
            if snapshot != .empty { snapshot = .empty }
            return
        }
        // A transient failure (slow CLI, locked state) must not blank the
        // dots mid-session: keep the last good snapshot.
        guard let status = try? await client.status() else { return }
        let next = TokenQuotaSnapshot.parse(status: status)
        if next != snapshot { snapshot = next }
    }

    func headroom(for model: AppModel) -> TokenHeadroom? {
        snapshot.headroom(for: model)
    }

    func worst(for models: [AppModel]) -> TokenHeadroom? {
        snapshot.worst(for: models)
    }
}
