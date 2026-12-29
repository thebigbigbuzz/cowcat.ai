import AppKit
import CoreText

extension NSColor {
    /// sRGB colour from a 0xRRGGBB literal.
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}

/// Colour palettes for rendered text. Colour only - no scanlines/effects.
struct MarkdownTheme {
    var body: NSColor
    var dim: NSColor
    var code: NSColor
    var accent: NSColor
    /// Complementary colour for the agent's role name, paired against `accent`
    /// so YOU and COWCAT read as distinct names at a glance.
    var agentName: NSColor

    static let highContrast = MarkdownTheme(
        body: .white,
        dim: NSColor(calibratedWhite: 0.85, alpha: 1.0),
        code: NSColor(calibratedRed: 0.55, green: 0.95, blue: 1.0, alpha: 1.0),
        accent: NSColor(calibratedRed: 0.30, green: 0.95, blue: 1.0, alpha: 1.0),
        agentName: NSColor(hex: 0xFF8A5B))  // ui-lint: allow hex-color-in-chrome

    /// Soft amber CRT (default): warm off-white body (#F5F1E8, 16.5:1 on
    /// surface), amber headings/links (#FFB000), dim amber code (#C98A00),
    /// warm grey metadata (#BDB5A6). COWCAT uses the complementary cool blue.
    static let softAmberCRT = MarkdownTheme(
        body: NSColor(hex: 0xF5F1E8),  // ui-lint: allow hex-color-in-chrome
        dim: NSColor(hex: 0xBDB5A6),  // ui-lint: allow hex-color-in-chrome
        code: NSColor(hex: 0xC98A00),  // ui-lint: allow hex-color-in-chrome
        accent: NSColor(hex: 0xFFB000),  // ui-lint: allow hex-color-in-chrome
        agentName: NSColor(hex: 0x5FB8FF))  // ui-lint: allow hex-color-in-chrome

    /// Full amber phosphor - the original conversation body; code becomes warm
    /// white so it pops against amber.
    static let amberCRT = MarkdownTheme(
        body: NSColor(hex: 0xFFB000),  // ui-lint: allow hex-color-in-chrome
        dim: NSColor(hex: 0xC98A00),  // ui-lint: allow hex-color-in-chrome
        code: NSColor(hex: 0xF5F1E8),  // ui-lint: allow hex-color-in-chrome
        accent: NSColor(hex: 0xFFB000),  // ui-lint: allow hex-color-in-chrome
        agentName: NSColor(hex: 0x5FB8FF))  // ui-lint: allow hex-color-in-chrome

    /// Full green phosphor - thinking / tool panel in Full amber style.
    static let greenCRT = MarkdownTheme(
        body: NSColor(calibratedRed: 0.22, green: 1.00, blue: 0.40, alpha: 1.0),
        dim: NSColor(calibratedRed: 0.25, green: 0.72, blue: 0.38, alpha: 1.0),
        code: NSColor(calibratedRed: 0.62, green: 1.00, blue: 0.70, alpha: 1.0),
        accent: NSColor(hex: 0x4FD18B),  // ui-lint: allow hex-color-in-chrome
        agentName: NSColor(hex: 0xFF7AD1))  // ui-lint: allow hex-color-in-chrome

    /// Soft green CRT (default thinking / tool panel): calmer green body
    /// (#7FD9A6, 10.9:1), tuxedo green-eye accent (#4FD18B), no glare.
    static let softGreenCRT = MarkdownTheme(
        body: NSColor(hex: 0x7FD9A6),  // ui-lint: allow hex-color-in-chrome
        dim: NSColor(hex: 0x5FA37A),  // ui-lint: allow hex-color-in-chrome
        code: NSColor(hex: 0xA6E6BE),  // ui-lint: allow hex-color-in-chrome
        accent: NSColor(hex: 0x4FD18B),  // ui-lint: allow hex-color-in-chrome
        agentName: NSColor(hex: 0xFF8FDC))  // ui-lint: allow hex-color-in-chrome
}

/// Transcript colour style. Soft CRT is the default; Full amber keeps the
/// original phosphor body as a user setting.
enum CRTStyle: String, CaseIterable, Identifiable {
    case soft
    case fullAmber

    var id: String { rawValue }

    var label: String {
        switch self {
        case .soft: return "Soft CRT"
        case .fullAmber: return "Full amber CRT"
        }
    }

    static let defaultsKey = "CowcatAICRTStyle"

    static var current: CRTStyle {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let style = CRTStyle(rawValue: raw) else { return .soft }
        return style
    }

    static func set(_ style: CRTStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: defaultsKey)
        NotificationCenter.default.post(name: .crtStyleDidChange, object: nil)
    }

    var conversation: MarkdownTheme {
        self == .soft ? .softAmberCRT : .amberCRT
    }

    var activity: MarkdownTheme {
        self == .soft ? .softGreenCRT : .greenCRT
    }
}

extension Notification.Name {
    static let crtStyleDidChange = Notification.Name("cowcat.ai.CRTStyleChanged")
}

/// Minimal hand-rolled Markdown -> NSAttributedString (no dependencies).
/// Block support only: # headings (1-3), bullet lists, fenced code blocks,
/// quotes and paragraphs. Inline markup is intentionally NOT interpreted -
/// `**bold**` renders literally. Base typeface is Atkinson Hyperlegible Mono.
enum MarkdownRenderer {
    static let bodyColor = MarkdownTheme.softAmberCRT.body
    static let dimColor = MarkdownTheme.softAmberCRT.dim
    static let codeColor = MarkdownTheme.softAmberCRT.code
    static let accentColor = MarkdownTheme.softAmberCRT.accent

    /// Default typeface + size for chat content and Markdown documents.
    /// 20% larger than the original 16 pt base.
    static var familyName: String { FontPreferences.shared.familyName }
    static let baseSize: CGFloat = 19.2

    /// Atkinson Hyperlegible Mono with a graceful fallback to the system
    /// monospaced face.
    ///
    /// Results are cached: this is called per rendered line, and building the
    /// variable-axis CTFontDescriptor + NSFont each time was a measurable cost
    /// in every transcript rebuild. NSCache is thread-safe (the Metal raster
    /// queue renders off the main thread) and bounds the pool under pressure.
    private static let monoCache = NSCache<NSString, NSFont>()

    static func mono(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        // The installed family is variable-weight and name lookup lands on its
        // thinnest instance, so pick the 'wght' axis explicitly through
        // CoreText (NSFontDescriptor.variation is ignored for this family).
        let wght: CGFloat = weight == .semibold ? 600
            : (weight == .bold || weight == .heavy || weight == .black ? 700 : 400)
        let family = familyName
        let key = "\(family)|\(size)|\(Int(wght))" as NSString
        if let cached = monoCache.object(forKey: key) { return cached }
        let font: NSFont
        if family == FontPreferences.systemFamily {
            font = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        } else {
            let axis = NSNumber(value: 0x7767_6874)          // 'wght'
            let base = CTFontDescriptorCreateWithNameAndSize(family as CFString, size)
            let varied = CTFontDescriptorCreateCopyWithVariation(base, axis, wght)
            font = NSFont(descriptor: varied as NSFontDescriptor, size: size)
                ?? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        }
        monoCache.setObject(font, forKey: key)
        return font
    }

    static func clearFontCache() { monoCache.removeAllObjects() }

    static func bold(_ font: NSFont) -> NSFont {
        mono(font.pointSize, weight: .bold)
    }

    static func italic(_ font: NSFont) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    }

    static func attributed(from markdown: String, baseSize: CGFloat = baseSize,
                           theme: MarkdownTheme = .softAmberCRT,
                           indent: CGFloat = 0) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var inCode = false

        for raw in markdown.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if inCode {
                out.append(attributedLine(raw, font: mono(max(11, baseSize - 2)),
                                          color: theme.code, indent: 14 + indent,
                                          spacing: 1))
                continue
            }
            if trimmed.isEmpty {
                out.append(NSAttributedString(string: "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: baseSize * 0.45)]))
                continue
            }
            if trimmed.hasPrefix("### ") {
                out.append(heading(String(trimmed.dropFirst(4)), size: baseSize + 2,
                                   weight: .semibold, theme: theme, indent: indent))
            } else if trimmed.hasPrefix("## ") {
                out.append(heading(String(trimmed.dropFirst(3)), size: baseSize + 5,
                                   weight: .bold, theme: theme, indent: indent))
            } else if trimmed.hasPrefix("# ") {
                out.append(heading(String(trimmed.dropFirst(2)), size: baseSize + 9,
                                   weight: .bold, theme: theme, indent: indent))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                out.append(attributedLine("-  " + trimmed.dropFirst(2),
                                          font: mono(baseSize), color: theme.body,
                                          indent: 16 + indent, spacing: 3))
            } else if trimmed.hasPrefix("> ") {
                out.append(attributedLine(String(trimmed.dropFirst(2)),
                                          font: italic(mono(baseSize)), color: theme.dim,
                                          indent: 16 + indent, spacing: 3))
            } else {
                out.append(attributedLine(trimmed, font: mono(baseSize),
                                          color: theme.body, indent: indent, spacing: 3))
            }
        }
        return out
    }

    private static func heading(_ text: String, size: CGFloat,
                                weight: NSFont.Weight,
                                theme: MarkdownTheme,
                                indent: CGFloat = 0) -> NSAttributedString {
        attributedLine(text, font: mono(size, weight: weight),
                       color: theme.accent, indent: indent, spacing: 8)
    }


    // MARK: - Terminal emulation (display-only)

    /// The panels behave like output-only terminals: ANSI SGR sequences set the
    /// run colour and every other escape sequence is discarded, so shell and
    /// CLI output renders the way it would in a terminal instead of showing
    /// raw escape bytes.
    static func ansiAttributed(_ text: String, font: NSFont,
                               defaultColor: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var color = defaultColor
        var buffer = ""

        func flush() {
            guard !buffer.isEmpty else { return }
            out.append(NSAttributedString(string: buffer, attributes: [
                .font: font, .foregroundColor: color,
            ]))
            buffer = ""
        }

        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            guard ch == "\u{1B}" else {
                buffer.append(ch)
                i = text.index(after: i)
                continue
            }
            var j = text.index(after: i)
            guard j < text.endIndex, text[j] == "[" else {
                i = j < text.endIndex ? text.index(after: j) : j
                continue
            }
            j = text.index(after: j)
            var params = ""
            while j < text.endIndex,
                  text[j].isNumber || text[j] == ";" || text[j] == "?" {
                params.append(text[j])
                j = text.index(after: j)
            }
            guard j < text.endIndex else { i = j; continue }
            let final = text[j]
            if final == "m" {
                flush()
                color = sgrColor(params, default: defaultColor)
            }
            i = text.index(after: j)
        }
        flush()
        return out
    }

    private static let sgrStandard: [NSColor] = [
        NSColor(calibratedWhite: 0.25, alpha: 1),
        NSColor(calibratedRed: 0.80, green: 0.25, blue: 0.25, alpha: 1),
        NSColor(calibratedRed: 0.35, green: 0.75, blue: 0.35, alpha: 1),
        NSColor(calibratedRed: 0.85, green: 0.70, blue: 0.20, alpha: 1),
        NSColor(calibratedRed: 0.35, green: 0.55, blue: 0.90, alpha: 1),
        NSColor(calibratedRed: 0.75, green: 0.40, blue: 0.80, alpha: 1),
        NSColor(calibratedRed: 0.30, green: 0.75, blue: 0.80, alpha: 1),
        NSColor(calibratedWhite: 0.85, alpha: 1),
    ]

    private static let sgrBright: [NSColor] = [
        NSColor(calibratedWhite: 0.45, alpha: 1),
        NSColor(calibratedRed: 1.00, green: 0.42, blue: 0.42, alpha: 1),
        NSColor(calibratedRed: 0.50, green: 0.95, blue: 0.50, alpha: 1),
        NSColor(calibratedRed: 1.00, green: 0.88, blue: 0.35, alpha: 1),
        NSColor(calibratedRed: 0.50, green: 0.70, blue: 1.00, alpha: 1),
        NSColor(calibratedRed: 0.95, green: 0.55, blue: 1.00, alpha: 1),
        NSColor(calibratedRed: 0.40, green: 0.95, blue: 1.00, alpha: 1),
        NSColor.white,
    ]

    private static func sgrColor(_ params: String, default fallback: NSColor) -> NSColor {
        let codes = params.split(separator: ";").compactMap { Int($0) }
        guard !codes.isEmpty else { return fallback }
        var color = fallback
        var index = 0
        while index < codes.count {
            let code = codes[index]
            switch code {
            case 0, 39:
                color = fallback
            case 30...37:
                color = sgrStandard[code - 30]
            case 90...97:
                color = sgrBright[code - 90]
            case 38 where index + 1 < codes.count:
                if codes[index + 1] == 5, index + 2 < codes.count {
                    color = xterm256(codes[index + 2])
                    index += 2
                } else if codes[index + 1] == 2, index + 4 < codes.count {
                    color = NSColor(calibratedRed: CGFloat(codes[index + 2]) / 255,
                                    green: CGFloat(codes[index + 3]) / 255,
                                    blue: CGFloat(codes[index + 4]) / 255,
                                    alpha: 1)
                    index += 4
                }
            default:
                break
            }
            index += 1
        }
        return color
    }

    private static func xterm256(_ n: Int) -> NSColor {
        if n < 16 {
            return n < 8 ? sgrStandard[n] : sgrBright[n - 8]
        }
        if n < 232 {
            let c = n - 16
            func level(_ v: Int) -> CGFloat {
                v == 0 ? 0 : CGFloat(55 + v * 40) / 255
            }
            return NSColor(calibratedRed: level(c / 36),
                           green: level((c % 36) / 6),
                           blue: level(c % 6), alpha: 1)
        }
        let grey = CGFloat(8 + (n - 232) * 10) / 255
        return NSColor(calibratedRed: grey, green: grey, blue: grey, alpha: 1)
    }

    private static func attributedLine(_ text: String, font: NSFont, color: NSColor,
                                       indent: CGFloat, spacing: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .left          // responses are always left-justified
        // One consistent line box. A 1.45x box was previously paired with an
        // additive per-line `lineSpacing` (3 body / 8 heading / 1 code), which
        // double-counted vertical space and gave every block a different, airy
        // gap — text read loose and uneven. A single 1.4x box with optical
        // paragraph spacing for headings reads far cleaner and stays legible
        // while streaming.
        style.minimumLineHeight = font.pointSize * 1.4
        style.maximumLineHeight = font.pointSize * 1.4
        style.lineSpacing = 0
        // Each physical line is its own paragraph, so this becomes the gap
        // above the line — uniform for prose, generous for headings (8).
        style.paragraphSpacingBefore = spacing
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        let line = NSMutableAttributedString(
            attributedString: ansiAttributed(text, font: font, defaultColor: color))
        line.addAttribute(.paragraphStyle, value: style,
                          range: NSRange(location: 0, length: line.length))
        line.append(NSAttributedString(string: "\n", attributes: [
            .font: font, .paragraphStyle: style,
        ]))
        return line
    }
}
