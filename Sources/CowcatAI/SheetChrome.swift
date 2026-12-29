import SwiftUI

/// UI type scale factor: the default text across the app is 20% larger than
/// the original compact 10-16 pt scale. Terminal output opts out explicitly.
private func scaledTypeSize(_ size: CGFloat) -> CGFloat { size * 1.2 }

extension Color {
    /// sRGB colour from a 0xRRGGBB literal — keeps the reviewed token sheet
    /// readable next to each name.
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }

    /// NSColor bridge so AppKit hosts (NSTextView, NSScrollView) can use the
    /// same token sheet instead of local hex literals (R8.1).
    var nsColor: NSColor {
        NSColor(srgbRed: NSColor(self).usingColorSpace(.sRGB)?.redComponent ?? 0,
                green: NSColor(self).usingColorSpace(.sRGB)?.greenComponent ?? 0,
                blue: NSColor(self).usingColorSpace(.sRGB)?.blueComponent ?? 0,
                alpha: 1)
    }
}

/// Default scheme: warm near-black surfaces with amber CRT identity.
///
/// Tokens and contrast floors follow the reviewed colour scheme: body/UI text
/// >=4.5:1 (>=7:1 preferred for long-form), non-text state indicators >=3:1,
/// no colour-only meaning, explicit dark appearance. Measured against the
/// surface (#141311) unless noted.
enum AppTheme {
    // MARK: Surfaces (widened steps: canvas < surface < elevated)
    /// #0B0B0A
    static let canvas = Color(hex: 0x0B0B0A)
    /// #141311
    static let surface = Color(hex: 0x141311)
    /// #211E19
    static let elevated = Color(hex: 0x211E19)
    /// #2A2620 — hover / pressed on an elevated surface.
    static let overlay = Color(hex: 0x2A2620)

    // MARK: Lines
    /// #3A352C — decorative panel edge / rule; never a meaningful boundary.
    static let border = Color(hex: 0x3A352C)
    /// #241F18 — decorative separator inside a surface.
    static let separator = Color(hex: 0x241F18)
    /// WCAG 1.4.11: interactive control boundary >=3:1 vs surface (3.7:1),
    /// elevated (3.3:1) and canvas (4.0:1).
    static let controlBorder = Color(hex: 0x766F60)

    // MARK: Accent (amber) — interactive / selected / focus / identity
    /// #FFB000 — 10.1:1 on surface.
    static let accent = Color(hex: 0xFFB000)
    /// #C98A00 — dimmed amber for code and secondary terminal text (6.3:1).
    static let accentDim = Color(hex: 0xC98A00)
    /// #1A1200 — text on a solid amber fill (10.1:1).
    static let accentOnDark = Color(hex: 0x1A1200)
    static let focus = accent

    // MARK: Selection & focus
    /// Selection = amber wash + a 2 px accent edge (the wash alone is 1.8:1;
    /// the edge carries the >=3:1 state cue).
    static let selection = Color(hex: 0xFFB000).opacity(0.28)
    static let selectionEdge = accent
    static let selectionEdgeWidth: CGFloat = 2
    // MARK: Status tokens (dark-tuned; never raw system .green/.red/.orange)
    /// Tuxedo green-eye tone — 9.6:1 on surface.
    static let ok = Color(hex: 0x4FD18B)
    /// #F5A524 — 9.1:1.
    static let warn = Color(hex: 0xF5A524)
    /// #F26D6D — 6.4:1.
    static let danger = Color(hex: 0xF26D6D)
    /// #6BB6FF — 8.6:1, the one cool hue in the palette.
    static let info = Color(hex: 0x6BB6FF)

    // MARK: Sensitive pair
    /// Resting: recessed rose — barely there until engaged, so the lit red
    /// state is the only thing that draws the eye. #8A5252 on #1B1010.
    static let sensitiveRestingFill = Color(hex: 0x1B1010)
    static let sensitiveRestingText = Color(hex: 0x8A5252)
    /// Engaged: white on lit red #CC3B3B (4.9:1) plus a red glow.
    static let sensitiveEngagedFill = Color(hex: 0xCC3B3B)
    static let sensitiveEngagedText = Color.white

    // MARK: Text (warm off-white reading tones)
    /// #F5F1E8 — 16.5:1 on surface.
    static let textPrimary = Color(hex: 0xF5F1E8)
    /// #BDB5A6 — 9.1:1.
    static let textSecondary = Color(hex: 0xBDB5A6)
    /// #8C8578 — 5.1:1 (placeholders, captions, unavailable labels).
    static let textTertiary = Color(hex: 0x8C8578)

    /// One type scale for the whole chrome: 1.2x the original compact size.
    /// micro is metadata, label is controls, body is reading, heading is
    /// section titles. Terminal output uses `TerminalText` instead.
    enum Text {
        /// Metadata, badges, counts.
        static let micro = Font.system(size: scaledTypeSize(10), weight: .regular,
                                       design: .monospaced)
        /// Badges and all-caps section labels.
        static let microStrong = Font.system(size: scaledTypeSize(10), weight: .semibold,
                                             design: .monospaced)
        /// Control labels and menu rows.
        static let label = Font.system(size: scaledTypeSize(11), weight: .regular,
                                       design: .monospaced)
        static let labelStrong = Font.system(size: scaledTypeSize(11), weight: .semibold,
                                             design: .monospaced)
        /// Reading text and prose in sheets.
        static let body = Font.system(size: scaledTypeSize(12), weight: .regular,
                                      design: .monospaced)
        static let bodyStrong = Font.system(size: scaledTypeSize(12), weight: .semibold,
                                            design: .monospaced)
        /// Writing surfaces (the composer) and lead paragraphs.
        static let bodyLarge = Font.system(size: scaledTypeSize(14), weight: .regular,
                                           design: .monospaced)
        /// Section titles inside a sheet.
        static let heading = Font.system(size: scaledTypeSize(13), weight: .semibold,
                                         design: .monospaced)
        /// Sheet and panel titles.
        static let title = Font.system(size: scaledTypeSize(16), weight: .bold,
                                       design: .monospaced)
    }

    /// Fixed type for output-only terminal windows (remote shell output).
    /// Intentionally not scaled with the rest of the UI.
    enum TerminalText {
        static let label = Font.system(size: 11, weight: .regular,
                                       design: .monospaced)
        static let body = Font.system(size: 12, weight: .regular,
                                      design: .monospaced)
    }

    /// One corner scale: chips and rows, then cards and panels. Numeric radii
    /// scattered through the views (5, 6, 7, 8, 10, 12) read as six different
    /// languages; these two keep every surface in the same dialect.
    enum Radius {
        static let chip: CGFloat = 6
        static let card: CGFloat = 10
    }

    /// Minimum hit target for icon-only controls (Apple guidance is 44 pt for
    /// touch; 28 pt is the practical macOS pointer floor and keeps toolbars
    /// compact).
    static let hitTarget: CGFloat = 28

    /// One (near-)monospaced character column at the default reading size.
    /// Used as the layout gutter: a character of breathing room on either side
    /// of every pane divider and at the top/bottom of the viewport, with all
    /// remaining space handed to the panes.
    static let charWidth: CGFloat = 12
}

struct SheetTitle: View {
    let systemImage: String
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(AppTheme.accent)
            Text(title)
                .font(AppTheme.Text.title)
        }
    }
}

/// The one capsule treatment for bar controls: 7×3 padding, 8% white fill and
/// the 3:1 border. Every picker in the working bar uses it, so they share one
/// height and one hit shape instead of four near-copies.
extension View {
    func capsuleChrome() -> some View {
        self
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().stroke(AppTheme.controlBorder, lineWidth: 1))
    }
}

/// Section header inside a settings sheet. One weight above body text, so the
/// scan path is title → rows → note everywhere instead of bold-vs-caption
/// guesswork from section to section.
struct SettingsSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(AppTheme.Text.heading)
            .foregroundStyle(AppTheme.textPrimary)
            .padding(.top, 2)
    }
}

/// One-line explanation under a control. Same size, tone and wrapping rules in
/// every section.
struct SettingsNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(AppTheme.Text.micro)
            .foregroundStyle(AppTheme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Label + control row with one fixed label column, so every picker and field
/// in the sheet lines up instead of stair-stepping.
struct SettingsRow<Content: View>: View {
    static var labelWidth: CGFloat { 180 }

    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textSecondary)
                .frame(width: Self.labelWidth, alignment: .leading)
            content
        }
    }
}

/// The bottom bar pill used by the version and memory readouts: near-black
/// capsule with a hairline. Shared so the two ends of the strip match.
struct StatusPill<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .font(AppTheme.Text.micro)
            .foregroundStyle(AppTheme.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(AppTheme.canvas, in: Capsule())
            .overlay(Capsule().stroke(AppTheme.controlBorder, lineWidth: 1))
            // A pill is a fixed readout: it must never be squeezed into
            // "v0.0.0 -…" on a narrow window. Let the chip row give way.
            .fixedSize()
    }
}
