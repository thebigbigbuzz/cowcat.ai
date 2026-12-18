import SwiftUI
import AppKit

extension Notification.Name {
    static let fontPreferencesChanged = Notification.Name("cowcat.ai.FontPreferencesChanged")
}

/// User-selectable monospaced family for chat and transcript panes.
final class FontPreferences: ObservableObject {
    static let shared = FontPreferences()
    static let systemFamily = "System Monospaced"
    private static let key = "BionicMetalFontFamily"

    @Published var familyName: String {
        didSet {
            guard oldValue != familyName else { return }
            UserDefaults.standard.set(familyName, forKey: Self.key)
            MarkdownRenderer.clearFontCache()
            NotificationCenter.default.post(name: .fontPreferencesChanged, object: nil)
        }
    }

    let choices: [String]

    private init() {
        let available = Set(NSFontManager.shared.availableFontFamilies)
        var list = [Self.systemFamily]
        for family in ["Atkinson Hyperlegible Mono", "SF Mono", "Menlo",
                       "Monaco", "Courier New"] where available.contains(family) {
            list.append(family)
        }
        var seen = Set<String>()
        let resolved = list.filter { seen.insert($0).inserted }
        choices = resolved
        let fallback = resolved.contains("Atkinson Hyperlegible Mono")
            ? "Atkinson Hyperlegible Mono" : Self.systemFamily
        let stored = UserDefaults.standard.string(forKey: Self.key)
        familyName = stored.flatMap { resolved.contains($0) ? $0 : nil } ?? fallback
    }
}
