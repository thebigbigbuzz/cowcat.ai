import SwiftUI

/// App build version, stamped into Info.plist from the repository VERSION file
/// by scripts/make_app.sh. Unbundled debug runs report "dev".
enum AppVersionInfo {
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String) ?? "dev"
    }

    /// "v" for a real semantic version, nothing for the "dev" placeholder.
    static var display: String {
        version.first?.isNumber == true ? "v\(version)" : version
    }

    /// Build stamp (CFBundleVersion), set by scripts/make_app.sh.
    static var build: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
    }
}