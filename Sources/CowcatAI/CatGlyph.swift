import AppKit
import SwiftUI

/// The cat that stands in for "how hard is the model thinking".
///
/// Ears, eyes, and colour change with the effort level, so the state differs by
/// shape *and* colour (WCAG 1.4.1) instead of tint alone. Drawn from shapes
/// rather than an SF Symbol because the system set has no cat and each effort
/// level needs its own silhouette.
struct CatGlyph: View {
    /// Mirrors `ChatModel.reasoning`; the raw values are the wire strings.
    enum Effort: String, CaseIterable, Identifiable {
        case auto, off, low, medium, high

        var id: String { rawValue }

        /// Two- or three-letter form for the capsule; the menu spells it out.
        var shortLabel: String {
            switch self {
            case .auto: return "Auto"
            case .off: return "Off"
            case .low: return "Low"
            case .medium: return "Med"
            case .high: return "High"
            }
        }

        /// Menu row: the level plus what picking it does.
        var menuTitle: String {
            switch self {
            case .auto: return "Auto — the model decides"
            case .off: return "Off — answer immediately"
            case .low: return "Low — a quick check"
            case .medium: return "Medium — balanced"
            case .high: return "High — deepest, slowest"
            }
        }

        var tint: Color {
            switch self {
            case .auto: return AppTheme.accent
            case .off: return Color.white.opacity(0.45)
            case .low: return Color(red: 0.45, green: 0.85, blue: 0.45)
            case .medium: return Color(red: 1.0, green: 0.85, blue: 0.25)
            case .high: return Color(red: 1.0, green: 0.45, blue: 0.20)
            }
        }

        /// Off is asleep; high is wide awake. Drives the eye shapes.
        var eyes: CatGlyph.Eyes {
            switch self {
            case .off: return .closed
            case .low: return .wink
            case .auto: return .calm
            case .medium: return .open
            case .high: return .wide
            }
        }
    }

    enum Eyes { case closed, wink, calm, open, wide }

    var effort: Effort
    var size: CGFloat = 15

    init(effort: Effort, size: CGFloat = 15) {
        self.effort = effort
        self.size = size
    }

    /// Resolve the effort string that `ChatModel.reasoning` carries.
    init(reasoning: String, size: CGFloat = 15) {
        self.init(effort: Effort(rawValue: reasoning) ?? .auto, size: size)
    }

    var body: some View {
        ZStack {
            ears
            head
            eyePair
            if effort == .high {
                // Awake and sparking: one extra channel so "high" is not just
                // a warmer orange.
                Circle()
                    .fill(effort.tint)
                    .frame(width: size * 0.16, height: size * 0.16)
                    .offset(x: size * 0.34, y: -size * 0.40)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var head: some View {
        RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
            .fill(effort.tint.opacity(effort == .off ? 0.55 : 1))
            .frame(width: size * 0.78, height: size * 0.66)
            .offset(y: size * 0.06)
    }

    private var ears: some View {
        HStack(spacing: size * 0.26) {
            EarShape().frame(width: size * 0.26, height: size * 0.26)
            EarShape().frame(width: size * 0.26, height: size * 0.26)
        }
        .foregroundStyle(effort.tint.opacity(effort == .off ? 0.55 : 1))
        .offset(y: -size * 0.24)
    }

    private var eyePair: some View {
        HStack(spacing: size * 0.20) {
            eye(left: true)
            eye(left: false)
        }
        .offset(y: size * 0.04)
    }

    /// Eye colour inverts against the head so the shapes read at 15 pt.
    @ViewBuilder
    private func eye(left: Bool) -> some View {
        let ink = AppTheme.canvas
        switch effort.eyes {
        case .closed:
            Capsule()
                .fill(ink)
                .frame(width: size * 0.18, height: size * 0.05)
        case .wink:
            if left {
                Capsule().fill(ink)
                    .frame(width: size * 0.18, height: size * 0.05)
            } else {
                Circle().fill(ink)
                    .frame(width: size * 0.13, height: size * 0.13)
            }
        case .calm:
            Circle().fill(ink)
                .frame(width: size * 0.11, height: size * 0.11)
        case .open:
            Circle().fill(ink)
                .frame(width: size * 0.15, height: size * 0.15)
        case .wide:
            Circle().fill(ink)
                .frame(width: size * 0.17, height: size * 0.17)
        }
    }

    /// AppKit flattens a menu label down to an image plus a title, so a drawn
    /// view inside a `Menu` label disappears. Rasterizing the cat keeps it in
    /// the menu bar capsule, with its per-state colours intact.
    @MainActor
    private static var imageCache: [String: NSImage] = [:]

    @MainActor
    static func menuImage(effort: Effort, size: CGFloat = 15) -> NSImage {
        let key = "\(effort.rawValue)-\(size)"
        if let cached = imageCache[key] { return cached }
        let renderer = ImageRenderer(
            content: CatGlyph(effort: effort, size: size)
                .frame(width: size, height: size))
        renderer.scale = 2
        let image = renderer.nsImage
            ?? NSImage(size: NSSize(width: size, height: size))
        image.isTemplate = false
        imageCache[key] = image
        return image
    }

    private struct EarShape: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}
