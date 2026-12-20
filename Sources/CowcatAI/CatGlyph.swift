import AppKit
import SwiftUI

/// The same tuxedo cat wearing a badge for the tool-execution policy.
///
/// Exists so the tool-settings dropdown matches the thinking dropdown: an
/// icon-only capsule whose icon changes with the selection, and menu rows
/// that reuse the same cat glyphs instead of bare SF Symbols. The badge is
/// the policy's own symbol (`shield.slash.fill` automatic = amber warning,
/// `hand.raised.fill` ask, `checkmark.shield.fill` model check = info blue).
struct ToolGlyph: View {
    var policy: ToolExecutionPolicy
    var size: CGFloat = 15
    var active: Bool = true

    var body: some View {
        ZStack {
            CatGlyph(effort: .auto, size: size)
                .offset(x: -size * 0.10, y: -size * 0.07)
            badge
                .offset(x: size * 0.36, y: size * 0.29)
        }
        .frame(width: size * 1.32, height: size * 1.18)
        .opacity(active ? 1 : 0.4)
        .accessibilityHidden(true)
    }

    private var badge: some View {
        Image(systemName: policy.icon)
            .font(.system(size: max(5, size * 0.32), weight: .bold))
            .foregroundStyle(policy == .automatic ? AppTheme.warn
                             : (policy == .off ? AppTheme.textSecondary : AppTheme.info))
            .padding(size * 0.055)
            .background(TuxedoCat.fur, in: Circle())
            .overlay(Circle().stroke(TuxedoCat.rim,
                                     lineWidth: max(0.5, size * 0.045)))
    }

    /// Same reason as `CatGlyph.menuImage`: a `Menu` label is flattened by
    /// AppKit to image + title, so the drawn view is rasterized first.
    @MainActor
    private static var imageCache: [String: NSImage] = [:]

    @MainActor
    static func menuImage(policy: ToolExecutionPolicy, size: CGFloat = 15,
                          active: Bool = true) -> NSImage {
        let key = "\(policy.rawValue)-\(size)-\(active)"
        if let cached = imageCache[key] { return cached }
        let w = size * 1.32, h = size * 1.18
        let renderer = ImageRenderer(
            content: ToolGlyph(policy: policy, size: size, active: active)
                .frame(width: w, height: h))
        renderer.scale = 2
        let image = renderer.nsImage
            ?? NSImage(size: NSSize(width: w, height: h))
        image.isTemplate = false
        imageCache[key] = image
        return image
    }
}

/// The same tuxedo cat wearing the execution-mode badge so the Execution
/// section rows align with the thinking rows: plain cat for Single (the
/// primary executes everything), cat with a branch badge for Dispatch.
struct ExecutionGlyph: View {
    var dispatch: Bool
    var size: CGFloat = 15
    var active: Bool = true

    var body: some View {
        ZStack {
            CatGlyph(effort: .auto, size: size)
                .offset(x: -size * 0.10, y: -size * 0.07)
            if dispatch {
                DispatchBadge(size: size)
                    .offset(x: size * 0.36, y: size * 0.29)
            }
        }
        .frame(width: size * 1.32, height: size * 1.18)
        .opacity(active ? 1 : 0.4)
        .accessibilityHidden(true)
    }

    @MainActor
    private static var imageCache: [String: NSImage] = [:]

    @MainActor
    static func menuImage(dispatch: Bool, size: CGFloat = 15,
                          active: Bool = true) -> NSImage {
        let key = "\(dispatch)-\(size)-\(active)"
        if let cached = imageCache[key] { return cached }
        let w = size * 1.32, h = size * 1.18
        let renderer = ImageRenderer(
            content: ExecutionGlyph(dispatch: dispatch, size: size, active: active)
                .frame(width: w, height: h))
        renderer.scale = 2
        let image = renderer.nsImage
            ?? NSImage(size: NSSize(width: w, height: h))
        image.isTemplate = false
        imageCache[key] = image
        return image
    }
}

/// Small branch badge worn by the cat when Dispatch is active.
private struct DispatchBadge: View {
    var size: CGFloat

    var body: some View {
        Image(systemName: "arrow.triangle.branch")
            .font(.system(size: max(5, size * 0.32), weight: .bold))
            .foregroundStyle(AppTheme.info)
            .padding(size * 0.055)
            .background(TuxedoCat.fur, in: Circle())
            .overlay(Circle().stroke(TuxedoCat.rim,
                                     lineWidth: max(0.5, size * 0.045)))
    }
}

/// The cat that stands in for "how hard is the model thinking".
///
/// A tuxedo cat — black fur, white blaze and muzzle, green eyes. The effort
/// level changes the ear/head silhouette, eye shape, and (for Off) the
/// brightness, so the state differs by shape as well as colour (WCAG 1.4.1)
/// instead of tint alone. Drawn from shapes rather than an SF Symbol because
/// the system set has no cat and each effort level needs its own silhouette.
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
            case .auto: return "Auto: the model decides"
            case .off: return "Off: answer immediately"
            case .low: return "Low: a quick check"
            case .medium: return "Medium: balanced"
            case .high: return "High: deepest, slowest"
            }
        }

        /// Off is asleep (dimmed); every other level shows the full tuxedo.
        var dimmed: Bool { self == .off }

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
    /// False for unselected menu rows, drawn dimmed so the active choice's
    /// cat stands out alongside the checkmark.
    var active: Bool = true

    init(effort: Effort, size: CGFloat = 15, active: Bool = true) {
        self.effort = effort
        self.size = size
        self.active = active
    }

    /// Resolve the effort string that `ChatModel.reasoning` carries.
    init(reasoning: String, size: CGFloat = 15, active: Bool = true) {
        self.init(effort: Effort(rawValue: reasoning) ?? .auto,
                  size: size, active: active)
    }

    var body: some View {
        ZStack {
            ears
            head
            blaze
            muzzle
            eyePair
            accessories
        }
        .frame(width: size, height: size)
        .opacity(effort.dimmed ? 0.5 : 1)
        .opacity(active ? 1 : 0.4)
        .accessibilityHidden(true)
    }

    /// Each effort level is its own cowcat silhouette, so increased thinking
    /// reads as an improving intelligence rather than just a brighter eye:
    /// asleep (z), plain/auto, curious (one spark), studious (glasses + two
    /// sparks), and genius (glasses + graduation cap + sparks).
    @ViewBuilder
    private var accessories: some View {
        switch effort {
        case .auto:
            EmptyView()
        case .off:
            SleepZShape()
                .stroke(TuxedoCat.marking, style: StrokeStyle(
                    lineWidth: max(0.7, size * 0.055), lineCap: .round, lineJoin: .round))
                .frame(width: size * 0.15, height: size * 0.12)
                .offset(x: size * 0.30, y: -size * 0.42)
        case .low:
            spark(size: size * 0.18)
                .offset(x: size * 0.38, y: -size * 0.34)
        case .medium:
            glasses
            spark(size: size * 0.14)
                .offset(x: size * 0.40, y: -size * 0.40)
            spark(size: size * 0.09)
                .offset(x: size * 0.24, y: -size * 0.50)
        case .high:
            glasses
            graduationCap
            spark(size: size * 0.13)
                .offset(x: size * 0.42, y: -size * 0.30)
            spark(size: size * 0.09)
                .offset(x: size * 0.28, y: -size * 0.46)
        }
    }

    /// Round spectacles over the green eyes: the "studious" tier.
    private var glasses: some View {
        let rim = max(0.65, size * 0.055)
        return HStack(spacing: size * 0.08) {
            Circle()
                .stroke(TuxedoCat.marking, lineWidth: rim)
                .frame(width: size * 0.26, height: size * 0.26)
            Circle()
                .stroke(TuxedoCat.marking, lineWidth: rim)
                .frame(width: size * 0.26, height: size * 0.26)
        }
        .offset(y: size * 0.04)
    }

    /// Mortarboard on top of the ears with an amber tassel: the "genius" tier.
    private var graduationCap: some View {
        let board = RoundedRectangle(cornerRadius: size * 0.02, style: .continuous)
        return ZStack {
            board
                .fill(TuxedoCat.fur)
                .frame(width: size * 0.30, height: size * 0.30)
                .rotationEffect(.degrees(45))
                .overlay(
                    board
                        .stroke(TuxedoCat.rim, lineWidth: max(0.55, size * 0.055))
                        .frame(width: size * 0.30, height: size * 0.30)
                        .rotationEffect(.degrees(45))
                )
            Rectangle()
                .fill(AppTheme.accent)
                .frame(width: max(0.8, size * 0.045), height: size * 0.16)
                .offset(x: size * 0.23, y: size * 0.06)
        }
        .offset(y: -size * 0.32)
    }

    private func spark(size s: CGFloat) -> some View {
        SparkShape()
            .fill(AppTheme.accent)
            .frame(width: s, height: s)
    }

    /// Hollow Z for the sleeping (Off) tier, drawn so it stays inside the frame.
    private struct SleepZShape: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            return path
        }
    }

    /// Four-point idea sparkle.
    private struct SparkShape: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            let c = CGPoint(x: rect.midX, y: rect.midY)
            let rx = rect.width / 2, ry = rect.height / 2
            path.move(to: CGPoint(x: c.x, y: c.y - ry))
            path.addQuadCurve(to: CGPoint(x: c.x + rx, y: c.y), control: c)
            path.addQuadCurve(to: CGPoint(x: c.x, y: c.y + ry), control: c)
            path.addQuadCurve(to: CGPoint(x: c.x - rx, y: c.y), control: c)
            path.addQuadCurve(to: CGPoint(x: c.x, y: c.y - ry), control: c)
            path.closeSubpath()
            return path
        }
    }

    private var head: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
        return shape
            .fill(TuxedoCat.fur)
            .frame(width: size * 0.78, height: size * 0.66)
            .overlay(
                shape
                    .stroke(TuxedoCat.rim, lineWidth: max(0.55, size * 0.055))
                    .frame(width: size * 0.78, height: size * 0.66)
            )
            .offset(y: size * 0.06)
    }

    private var ears: some View {
        HStack(spacing: size * 0.26) {
            ear
            ear
        }
        .offset(y: -size * 0.24)
    }

    private var ear: some View {
        EarShape()
            .fill(TuxedoCat.fur)
            .overlay(
                EarShape()
                    .stroke(TuxedoCat.rim, style: StrokeStyle(
                        lineWidth: max(0.55, size * 0.055), lineJoin: .round))
            )
            .frame(width: size * 0.26, height: size * 0.26)
    }

    /// White blaze running down the forehead between the eyes.
    private var blaze: some View {
        BlazeShape()
            .fill(TuxedoCat.marking)
            .frame(width: size * 0.24, height: size * 0.34)
            .offset(y: size * 0.02)
    }

    /// White muzzle / chin on the lower face.
    private var muzzle: some View {
        Ellipse()
            .fill(TuxedoCat.marking)
            .frame(width: size * 0.44, height: size * 0.26)
            .offset(y: size * 0.22)
    }

    private var eyePair: some View {
        HStack(spacing: size * 0.20) {
            eye(left: true)
            eye(left: false)
        }
        .offset(y: size * 0.04)
    }

    /// Green eyes; the shape encodes the effort state.
    @ViewBuilder
    private func eye(left: Bool) -> some View {
        let green = TuxedoCat.eye
        switch effort.eyes {
        case .closed:
            Capsule()
                .fill(green)
                .frame(width: size * 0.18, height: size * 0.05)
        case .wink:
            if left {
                Capsule().fill(green)
                    .frame(width: size * 0.18, height: size * 0.05)
            } else {
                Circle().fill(green)
                    .frame(width: size * 0.13, height: size * 0.13)
            }
        case .calm:
            Circle().fill(green)
                .frame(width: size * 0.11, height: size * 0.11)
        case .open:
            Circle().fill(green)
                .frame(width: size * 0.15, height: size * 0.15)
        case .wide:
            Circle().fill(green)
                .frame(width: size * 0.17, height: size * 0.17)
        }
    }

    /// AppKit flattens a menu label down to an image plus a title, so a drawn
    /// view inside a `Menu` label disappears. Rasterizing the cat keeps it in
    /// the menu bar capsule, with its per-state colours intact.
    @MainActor
    private static var imageCache: [String: NSImage] = [:]

    @MainActor
    static func menuImage(effort: Effort, size: CGFloat = 15,
                          active: Bool = true, dispatch: Bool = false) -> NSImage {
        let key = "\(effort.rawValue)-\(size)-\(active)-\(dispatch)"
        if let cached = imageCache[key] { return cached }
        let w = dispatch ? size * 1.32 : size
        let h = dispatch ? size * 1.18 : size
        let content = ZStack {
            if dispatch {
                CatGlyph(effort: effort, size: size, active: active)
                    .offset(x: -size * 0.10, y: -size * 0.07)
                DispatchBadge(size: size)
                    .offset(x: size * 0.36, y: size * 0.29)
                    .opacity(active ? 1 : 0.4)
            } else {
                CatGlyph(effort: effort, size: size, active: active)
            }
        }
        .frame(width: w, height: h)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let image = renderer.nsImage
            ?? NSImage(size: NSSize(width: w, height: h))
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

    /// Narrow triangle pointing up: the white blaze on a tuxedo face.
    private struct BlazeShape: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}

