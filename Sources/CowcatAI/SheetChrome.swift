import SwiftUI

/// Default scheme: amber phosphor on a very dark, almost-black grey.
enum AppTheme {
    static let canvas = Color(red: 11 / 255, green: 11 / 255, blue: 10 / 255)
    static let surface = Color(red: 16 / 255, green: 15 / 255, blue: 13 / 255)
    static let elevated = Color(red: 27 / 255, green: 25 / 255, blue: 21 / 255)
    static let separator = Color(red: 1.0, green: 0.69, blue: 0.0).opacity(0.18)
    /// WCAG 1.4.11: control boundary >=3:1 vs both the capsule fill and surface.
    static let controlBorder = Color.white.opacity(0.5)
    static let accent = Color(red: 1.0, green: 0.69, blue: 0.0)          // #FFB000
    static let focus = accent
    /// Selection is shown by highlight, not by marker characters.
    static let selection = Color(red: 1.0, green: 0.69, blue: 0.0).opacity(0.22)

    /// Text tones with a contrast floor: informational text never drops below
    /// ~0.62 white, which keeps amber-on-near-black legible (the old 0.45
    /// values failed comfortably-contrast checks).
    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.78)
    static let textTertiary = Color.white.opacity(0.62)

    /// One type scale for the whole chrome. Monospaced, sized for a compact
    /// desktop UI: micro is metadata, label is controls, body is reading,
    /// heading is section titles.
    enum Text {
        /// Metadata, badges, counts.
        static let micro = Font.system(size: 10, weight: .regular,
                                       design: .monospaced)
        /// Badges and all-caps section labels.
        static let microStrong = Font.system(size: 10, weight: .semibold,
                                             design: .monospaced)
        /// Control labels and menu rows.
        static let label = Font.system(size: 11, weight: .regular,
                                       design: .monospaced)
        static let labelStrong = Font.system(size: 11, weight: .semibold,
                                             design: .monospaced)
        /// Reading text and prose in sheets.
        static let body = Font.system(size: 12, weight: .regular,
                                      design: .monospaced)
        static let bodyStrong = Font.system(size: 12, weight: .semibold,
                                            design: .monospaced)
        /// Writing surfaces (the composer) and lead paragraphs.
        static let bodyLarge = Font.system(size: 14, weight: .regular,
                                           design: .monospaced)
        /// Section titles inside a sheet.
        static let heading = Font.system(size: 13, weight: .semibold,
                                         design: .monospaced)
        /// Sheet and panel titles.
        static let title = Font.system(size: 16, weight: .bold,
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
    static let charWidth: CGFloat = 10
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
    static var labelWidth: CGFloat { 150 }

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
