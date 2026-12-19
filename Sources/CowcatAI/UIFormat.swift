import Foundation

/// Technical values are displayed without locale grouping separators.
enum TechnicalFormat {
    static func port(_ value: Int) -> String {
        String(value)
    }

    static func count(_ value: Int) -> String {
        String(value)
    }
}
