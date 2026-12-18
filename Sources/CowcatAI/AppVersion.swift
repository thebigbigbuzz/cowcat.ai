import SwiftUI

/// App build version, stamped into Info.plist from the repository VERSION file
/// by scripts/make_app.sh. Unbundled debug runs report "dev".
enum AppVersionInfo {
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String) ?? "dev"
    }
}

/// Bottom-strip badge showing both version numbers at all times: the app's own
/// version and the linked dispatcher core version.
struct VersionStatusBadge: View {
    /// "v" for a real semantic version, nothing for the "dev" placeholder.
    private static var appPrefix: String {
        AppVersionInfo.version.first?.isNumber == true ? "v" : ""
    }

    var body: some View {
        // Compact form on purpose: the strip also carries a context meter and
        // seven connector chips, and the spelled-out version string used to
        // crowd them out at the 760 pt minimum window width. The full names live
        // in the tooltip and the accessibility label.
        StatusPill {
            // Unbundled runs report "dev", which must not read "vdev".
            Text("\(Self.appPrefix)\(AppVersionInfo.version) · d\(DispatcherCoreInfo.version)")
        }
        .help("cowcat.ai \(AppVersionInfo.version) - dispatcher core \(DispatcherCoreInfo.version)")
        .accessibilityLabel("cowcat.ai \(AppVersionInfo.version), dispatcher \(DispatcherCoreInfo.version)")
        .accessibilityIdentifier("status.version")
    }
}