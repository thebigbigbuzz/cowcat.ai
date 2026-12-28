import Foundation

/// Headless UI-compliance selftest (U0 Task 2).
///
/// Scans the source tree for structural UI requirements defined in
/// `docs/UI-REQUIREMENTS.md` and writes `docs/ui-compliance-evidence.md`.
/// No GUI, no network, no model server. Exit 0 when no check fails;
/// PENDING items belong to later milestones (U1–U5) and do not fail the run.
enum UIComplianceSelfTest {

    struct CheckResult {
        let id: String
        let title: String
        /// "PASS", "PENDING", or "FAIL".
        let state: String
        let note: String
    }

    /// Files whose forced dark appearance is an allowlisted transcript/identity
    /// exception (R7.1). Keep in sync with scripts/ui_lint.py ALLOWLIST_DARK.
    static let darkSchemeAllowlist = ["ShortcutsView.swift", "RouterDashboardView.swift"]

    static func run(repoRoot: String) -> Int32 {
        let fileManager = FileManager.default
        let sourcesURL = URL(fileURLWithPath: repoRoot)
            .appendingPathComponent("Sources/CowcatAI")

        var swiftFiles: [URL] = []
        if let enumerator = fileManager.enumerator(
            at: sourcesURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift"
                && fileURL.lastPathComponent != "UIComplianceSelfTest.swift" {
                swiftFiles.append(fileURL)
            }
        }
        if swiftFiles.isEmpty {
            print("ui-compliance: no Swift sources found under \(sourcesURL.path)")
            return 1
        }

        var results: [CheckResult] = []
        var passCount = 0
        var pendingCount = 0
        var failCount = 0

        func record(_ r: CheckResult) {
            results.append(r)
            switch r.state {
            case "PASS": passCount += 1
            case "PENDING": pendingCount += 1
            default: failCount += 1
            }
        }

        // MARK: 1. R1.4 sheet census — target state is exactly two sheets.
        var sheetCount = 0
        for file in swiftFiles {
            if let content = try? String(contentsOf: file, encoding: .utf8) {
                sheetCount += content.components(separatedBy: ".sheet(").count - 1
            }
        }
        record(CheckResult(
            id: "R1.4", title: "Sheet census",
            state: sheetCount <= 2 ? "PASS" : "PENDING",
            note: "Found \(sheetCount) '.sheet(' call sites (target: <= 2 after U3)."
        ))

        // MARK: 2. R4.3 single Settings entry — structural census for U2.
        var settingsMentions = 0
        for file in swiftFiles {
            if let content = try? String(contentsOf: file, encoding: .utf8),
               content.contains("Settings") {
                settingsMentions += 1
            }
        }
        record(CheckResult(
            id: "R4.3", title: "Single Settings entry",
            state: "PENDING",
            note: "\(settingsMentions) files reference Settings; U2 replaces custom "
                + "sheets with one Settings scene. Census recorded, not yet judged."
        ))

        // MARK: 3. R7.1 forced dark scheme outside the allowlist.
        var darkViolations: [String] = []
        for file in swiftFiles where !darkSchemeAllowlist.contains(file.lastPathComponent) {
            if let content = try? String(contentsOf: file, encoding: .utf8),
               content.contains(".preferredColorScheme(.dark)") {
                darkViolations.append(file.lastPathComponent)
            }
        }
        // R7.1 is judged at U1 (shell replacement): forced dark appearance is
        // the pre-U1 status quo, so until then it is a PENDING census, not a
        // failure. U1 flips this to PASS only when the count reaches 0.
        // U1 Task 3b: shell chrome no longer forces dark; the remaining
        // violations are tool windows owned by U3/U4, so this stays PENDING
        // until those views shed forced dark too.
        record(CheckResult(
            id: "R7.1", title: "Forced dark scheme",
            state: darkViolations.isEmpty ? "PASS" : "PENDING",
            note: darkViolations.isEmpty
                ? "No forced dark appearance outside the allowlist."
                : "Forced dark appearance in \(darkViolations.count) file(s): "
                    + darkViolations.joined(separator: ", ")
                    + ". U1 removes forced appearance from chrome."
        ))

        // MARK: 4. R8.2 status-dot pairing — candidates listed for U4 review.
        var dotCandidates: [String] = []
        for file in swiftFiles {
            if let content = try? String(contentsOf: file, encoding: .utf8),
               content.contains("Circle().fill") {
                dotCandidates.append(file.lastPathComponent)
            }
        }
        record(CheckResult(
            id: "R8.2", title: "Status-dot pairing",
            state: "PENDING",
            note: "Files using Circle().fill: "
                + (dotCandidates.isEmpty ? "none" : dotCandidates.joined(separator: ", "))
                + ". U4 verifies icon/text accompanies every state dot."
        ))

        // MARK: App version for the evidence header. Prefer the repo VERSION
        // file (stamped into Info.plist by scripts/make_app.sh); unbundled
        // debug runs have no bundle version, so fall back to the source scan.
        var appVersion = "unknown"
        let versionFile = URL(fileURLWithPath: repoRoot).appendingPathComponent("VERSION")
        if let v = try? String(contentsOf: versionFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            appVersion = v
        } else {
        let appVersionFile = sourcesURL.appendingPathComponent("AppVersion.swift")
        if let versionContent = try? String(contentsOf: appVersionFile, encoding: .utf8) {
            let pattern = #""([0-9]+\.[0-9]+(\.[0-9]+)*)""#
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                   in: versionContent,
                   range: NSRange(versionContent.startIndex..., in: versionContent)
               ),
               let range = Range(match.range(at: 1), in: versionContent) {
                appVersion = String(versionContent[range])
            }
        }
        }

        // MARK: Evidence writer.
        let docsDir = URL(fileURLWithPath: repoRoot).appendingPathComponent("docs")
        do {
            try fileManager.createDirectory(
                at: docsDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            print("ui-compliance: cannot create docs/: \(error.localizedDescription)")
            return 1
        }
        let evidenceFile = docsDir.appendingPathComponent("ui-compliance-evidence.md")
        let timestamp = ISO8601DateFormatter().string(from: Date())

        var markdown = """
        # UI compliance evidence

        Generated by `--ui-compliance-test` (U0 Task 2). Requirements: \
        `docs/UI-REQUIREMENTS.md`.

        - **App version:** \(appVersion)
        - **Generated:** \(timestamp)

        | Requirement | State | Note |
        | --- | --- | --- |

        """
        for r in results {
            markdown += "| \(r.id) \(r.title) | **\(r.state)** | \(r.note) |\n"
        }
        markdown += """

        States: PASS = verified now; PENDING = owned by a later milestone (U1–U5); \
        FAIL = must fix before the owning milestone can claim the requirement.

        """
        do {
            try markdown.write(to: evidenceFile, atomically: true, encoding: .utf8)
        } catch {
            print("ui-compliance: cannot write evidence: \(error.localizedDescription)")
            return 1
        }

        print("ui-compliance: \(passCount) pass, \(pendingCount) pending, \(failCount) fail")
        print("evidence: \(evidenceFile.path)")
        return failCount > 0 ? 1 : 0
    }
}