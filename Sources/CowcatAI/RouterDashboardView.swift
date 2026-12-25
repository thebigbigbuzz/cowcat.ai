import Foundation
import SwiftUI

@MainActor
final class RouterDashboardModel: ObservableObject {
    @Published var status: [String: Any] = [:]
    @Published var cost: [String: Any] = [:]
    @Published var queueStatus: [String: Any] = [:]
    @Published var queueList: [String: Any] = [:]
    @Published var error: String?
    @Published var loading = false
    @Published var lastRefresh: Date?
    @Published var paidEnabled = false

    /// True while there is live work the dashboard should follow closely:
    /// running/queued jobs or an open dispatcher task.
    var hasActiveWork: Bool {
        let counts = queueStatus["counts"] as? [String: Any] ?? [:]
        let jobs = (counts["running"] as? Int ?? 0) + (counts["queued"] as? Int ?? 0)
        let tasks = (status["open_tasks"] as? [[String: Any]] ?? []).count
        return jobs > 0 || tasks > 0
    }

    func refresh() async {
        // Auto-refresh can fire while a manual refresh is in flight; one
        // snapshot at a time keeps the subprocess fan-out bounded.
        guard !loading else { return }
        guard let router = RouterClient() else {
            error = "model-router skill not found; set MODEL_ROUTER_SCRIPT"
            return
        }
        loading = true
        defer { loading = false }
        error = nil
        do {
            async let statusValue = router.status()
            async let costValue = router.cost(days: 7)
            async let queueValue = router.queueStatus()
            async let queueRows = router.queueList(limit: 25)
            status = try await statusValue
            paidEnabled = status["paid_enabled"] as? Bool ?? false
            cost = try await costValue
            queueStatus = (try? await queueValue) ?? [:]
            queueList = (try? await queueRows) ?? [:]
            lastRefresh = Date()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Toggle paid models for every cowcat.ai instance at once (shared config).
    func setPaid(_ enabled: Bool) async {
        guard let router = RouterClient() else { return }
        do {
            let payload = try await router.setPaidEnabled(enabled)
            paidEnabled = payload["paid_enabled"] as? Bool ?? enabled
            await refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Cross-workspace quota, task and cost view backed by `router.py --json`.
/// Task text is hidden by default because the ledger is shared across projects.
struct RouterDashboardView: View {
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    @StateObject private var model = RouterDashboardModel()
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @State private var showTaskText = false
    @Environment(\.dismiss) private var dismiss

    private var families: [(String, [String: Any])] {
        guard let raw = model.status["families"] as? [String: Any] else { return [] }
        return raw.compactMap { key, value in
            guard let dict = value as? [String: Any] else { return nil }
            return (key, dict)
        }.sorted { $0.0 < $1.0 }
    }

    private var workspaces: [(String, [String: Any])] {
        guard let raw = model.status["workspaces"] as? [String: Any] else { return [] }
        return raw.compactMap { key, value in
            guard let dict = value as? [String: Any] else { return nil }
            return (key, dict)
        }.sorted { $0.0 < $1.0 }
    }

    private var tasks: [[String: Any]] {
        model.status["open_tasks"] as? [[String: Any]] ?? []
    }

    private var costFamilies: [(String, [String: Any])] {
        guard let raw = model.cost["families"] as? [String: Any] else { return [] }
        return raw.compactMap { key, value in
            guard let dict = value as? [String: Any] else { return nil }
            return (key, dict)
        }.sorted { $0.0 < $1.0 }
    }

    private func familyActive(_ info: [String: Any]) -> Bool {
        (info["requests"] as? Int ?? 0) > 0
            || (info["input_tokens"] as? Int ?? 0) > 0
            || (info["output_tokens"] as? Int ?? 0) > 0
            || (info["cache_hits"] as? Int ?? 0) > 0
    }

    private var activeFamilies: [(String, [String: Any])] {
        families.filter { familyActive($0.1) }
    }

    private var idleFamilies: [(String, [String: Any])] {
        families.filter { !familyActive($0.1) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(AppTheme.separator)
            if model.loading && model.status.isEmpty {
                ProgressView("Loading router state...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let error = model.error { warning(error) }
                        roleSection
                        quotaSection
                        taskSection
                        queueSection
                        workspaceSection
                        blacklistSection
                        costSection
                        privacyNote
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 14)
                }
            }
        }
        .frame(minWidth: 760, minHeight: 580)
        .background(AppTheme.surface)
        .foregroundStyle(AppTheme.textPrimary)
        .preferredColorScheme(.dark)
        .tint(AppTheme.accent)
        // Poll while the sheet is open: the dashboard used to load once and
        // then sit stale while jobs ran. Cadence follows the work: a few
        // seconds with active jobs/tasks, slower when idle.
        .task {
            await model.refresh()
            while !Task.isCancelled {
                let seconds: UInt64 = model.hasActiveWork ? 3 : 10
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                if Task.isCancelled { break }
                await model.refresh()
            }
        }
    }

    /// The dispatcher's role, stated once, with the switches that decide how
    /// it behaves. The old header was a status strip of quota facts; this is
    /// the identity of the thing the window is about.
    private var roleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(routerControl.enabled ? "Dispatch mode" : "Single-model mode",
                      systemImage: routerControl.enabled
                        ? "arrow.triangle.branch" : "circle.dashed")
                    .font(AppTheme.Text.bodyStrong)
                    .foregroundStyle(routerControl.enabled ? AppTheme.accent
                                                          : .white.opacity(0.62))
                if routerControl.enabled {
                    Text(routerControl.policy).chip()
                }
                if routerControl.mobileDispatcher {
                    Label("mobile routing", systemImage: "iphone")
                        .font(AppTheme.Text.micro).chip(color: AppTheme.info)
                        .help("Latency-biased routing; 700-token output cap.")
                }
                if routerControl.wakeLocalModels {
                    Label("wakes models", systemImage: "moon.zzz")
                        .font(AppTheme.Text.micro).chip()
                }
                if model.paidEnabled {
                    Label("paid allowed", systemImage: "creditcard")
                        .font(AppTheme.Text.micro).chip(color: AppTheme.warn)
                }
                Spacer(minLength: 8)
                if let refreshed = model.lastRefresh {
                    Text("updated " + Self.clock.string(from: refreshed))
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                        .monospacedDigit()
                        .help("The dashboard refreshes automatically while open.")
                } else if let date = model.status["date"] as? String {
                    Text(date).font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                }
                Button(model.loading ? "Refreshing..." : "Refresh") {
                    Task { await model.refresh() }
                }
                .font(AppTheme.Text.label)
                .disabled(model.loading)
            }
            Text(routerControl.enabled
                 ? "Primary keeps the conversation; independent subtasks route free first, then paid if allowed."
                 : "Primary executes every step. Enable Dispatch to split independent work across the fleet.")
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 14) {
                Picker("Protocol", selection: Binding(
                    get: { routerControl.enabled },
                    set: { newValue in routerControl.enabled = newValue })) {
                    Text("Single model").tag(false)
                    Text("Dispatcher").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 228)
                .font(AppTheme.Text.micro)
                Picker("Policy", selection: $routerControl.policy) {
                    ForEach(RouterControlSettings.policies, id: \.self) { policy in
                        Text(policy).tag(policy)
                    }
                }
                .labelsHidden()
                .frame(width: 144)
                .disabled(!routerControl.enabled)
                Toggle("Mobile routing", isOn: $routerControl.mobileDispatcher)
                    .toggleStyle(.switch).controlSize(.mini)
                    .accessibilityLabel("Mobile routing")
                    .accessibilityIdentifier("dashboard.mobileRouting")
                    .help("Latency-biased routing and a 700-token output cap for every dispatcher call from this Mac.")
                Toggle("Wake models", isOn: $routerControl.wakeLocalModels)
                    .toggleStyle(.switch).controlSize(.mini)
                    .accessibilityLabel("Wake models")
                    .accessibilityIdentifier("dashboard.wakeModels")
                    .help("Start LM Studio's server when dispatch needs local or LM Link models.")
                Toggle("Paid", isOn: Binding(
                    get: { model.paidEnabled },
                    set: { newValue in Task { await model.setPaid(newValue) } }))
                    .toggleStyle(.switch).controlSize(.mini)
                    .accessibilityLabel("Paid models")
                    .accessibilityIdentifier("dashboard.paid")
                    .help("Global paid-model switch for this Mac. Free models are tried first when off.")
                Toggle("Task text", isOn: $showTaskText)
                    .toggleStyle(.checkbox)
                    .accessibilityLabel("Task text")
                    .accessibilityIdentifier("dashboard.taskText")
                Spacer(minLength: 4)
            }
            .font(AppTheme.Text.micro)
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.chip)
            .stroke(AppTheme.separator, lineWidth: 1))
    }

    private var header: some View {
        // Two rows: identity + status on top, controls below. A single row
        // wrapped mid-word at narrow widths ("Paid mod-els") and broke the
        // layout; every label here is now single-line and fixed-size.
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SheetTitle(systemImage: "arrow.triangle.branch",
                           title: "Dispatcher")
                if let key = model.status["gemini_key_present"] as? Bool {
                    Text(key ? "key: present" : "key: missing")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(key ? AppTheme.ok : AppTheme.warn)
                }
                if let billing = model.status["billing_active"] as? Bool {
                    Text(billing ? "billing: active" : "billing: inactive")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(billing ? AppTheme.ok : AppTheme.textTertiary)
                }
                if let pro = model.status["gemini_pro_disabled"] as? Bool, pro {
                    Text("pro: disabled")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.danger)
                }
                Spacer(minLength: 8)
                Button("Close") { dismiss() }
            }
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var quotaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("TODAY'S MODEL USAGE & ALLOTMENTS (PACIFIC)").sectionHeader()
                Spacer()
                Text("resets midnight PT")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
            if families.isEmpty {
                Text("No quota data yet.").muted()
            } else {
                if activeFamilies.isEmpty {
                    Text("No model calls recorded today.").muted()
                }
                ForEach(activeFamilies, id: \.0) { name, info in
                    quotaRow(name: name, info: info)
                }
                if !idleFamilies.isEmpty {
                    Text(verbatim: "No usage today: "
                         + idleFamilies.map(\.0).joined(separator: ", "))
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// One family's usage card: request allotment on the first line, token
    /// allotment on the second. A family with no configured quota says so
    /// ("tracked only") instead of borrowing a generic 20/day default.
    private func quotaRow(name: String, info: [String: Any]) -> some View {
        let requests = info["requests"] as? Int ?? 0
        let rpd = info["rpd"] as? Int
        let percent = info["percent"] as? Int ?? 0
        let input = info["input_tokens"] as? Int ?? 0
        let output = info["output_tokens"] as? Int ?? 0
        let tpd = info["tpd_input"] as? Int
        let inputPercent = info["input_percent"] as? Int ?? 0
        let cacheHits = info["cache_hits"] as? Int ?? 0
        let configured = info["quota_configured"] as? Bool ?? true
        let capEnabled = info["daily_token_cap_enabled"] as? Bool ?? true
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(name)
                    .font(AppTheme.Text.labelStrong)
                    .frame(width: 170, alignment: .leading)
                if let rpd, rpd > 0 {
                    Text(verbatim: "\(TechnicalFormat.count(requests)) / \(TechnicalFormat.count(rpd)) req")
                        .font(AppTheme.Text.label)
                        .monospacedDigit()
                    quotaBar(percent: percent)
                    Text(verbatim: "\(percent)%")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(percentColor(percent))
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                } else if rpd == 0 {
                    Text("requests disabled")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textTertiary)
                } else {
                    Text(configured ? "no daily request cap" : "tracked only - no daily cap")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textTertiary)
                    Spacer(minLength: 8)
                    Text(verbatim: "\(TechnicalFormat.count(requests)) req")
                        .font(AppTheme.Text.label)
                        .monospacedDigit()
                }
                Spacer(minLength: 8)
                if cacheHits > 0 {
                    Text(verbatim: "\(TechnicalFormat.count(cacheHits)) cache hit\(cacheHits == 1 ? "" : "s")")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.accent)
                        .monospacedDigit()
                        .help("Served from the dispatcher's response cache: no provider tokens or quota consumed.")
                }
            }
            HStack(spacing: 10) {
                Color.clear.frame(width: 170, height: 1)
                if !capEnabled {
                    Text(verbatim: "tokens in \(TechnicalFormat.count(input)) · out \(TechnicalFormat.count(output))")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textSecondary)
                        .monospacedDigit()
                    Spacer(minLength: 8)
                    Text("daily token cap off")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                } else if let tpd, tpd > 0 {
                    Text(verbatim: "tokens in \(TechnicalFormat.count(input)) / \(TechnicalFormat.count(tpd))")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textSecondary)
                        .monospacedDigit()
                    quotaBar(percent: inputPercent)
                    Text(verbatim: "\(inputPercent)%")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(percentColor(inputPercent))
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                    Text(verbatim: "· out \(TechnicalFormat.count(output))")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                        .monospacedDigit()
                } else {
                    Text(verbatim: "tokens in \(TechnicalFormat.count(input)) · out \(TechnicalFormat.count(output))")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textSecondary)
                        .monospacedDigit()
                    Spacer(minLength: 8)
                    Text("no daily token cap")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
    }

    /// Fixed track: only the fill may change width, so a jump from 9% to 10%
    /// moves the fill, never the row.
    private func quotaBar(percent: Int, width: CGFloat = 150) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.1))
                Capsule().fill(percentColor(percent))
                    .frame(width: geo.size.width * CGFloat(min(100, max(0, percent))) / 100)
            }
        }
        .frame(width: width, height: 5)
    }

    private var workspaceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("FLEET - WORKSPACES ACTIVE TODAY").sectionHeader()
            if workspaces.isEmpty {
                Text("No workspace usage recorded today.").muted()
            } else {
                ForEach(workspaces, id: \.0) { name, info in
                    HStack {
                        Text(name).font(AppTheme.Text.label)
                            .frame(width: 220, alignment: .leading)
                        Text(verbatim: "\(TechnicalFormat.count(info["requests"] as? Int ?? 0)) req")
                        Text(verbatim: "in \(TechnicalFormat.count(info["in"] as? Int ?? 0)) · out \(TechnicalFormat.count(info["out"] as? Int ?? 0))")
                        Spacer()
                    }
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textSecondary)
                }
            }
        }
    }

    private var taskSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("OPEN TASKS").sectionHeader()
            if tasks.isEmpty {
                Text("No open tasks.").muted()
            } else {
                ForEach(Array(tasks.enumerated()), id: \.offset) { _, task in
                    HStack(spacing: 10) {
                        Text(task["ws"] as? String ?? "?")
                            .font(AppTheme.Text.microStrong)
                            .frame(width: 140, alignment: .leading)
                        Text(showTaskText
                             ? String((task["task"] as? String ?? "").prefix(120))
                             : "#\(task["id"] as? String ?? "?")")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textSecondary)
                            .lineLimit(1)
                        Spacer()
                        Text(task["model"] as? String ?? "-")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                        Text("since \(String((task["started"] as? String ?? "").prefix(19)))")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                }
            }
            if let reservations = model.status["reservations"] as? [String: Any] {
                Text(verbatim: "Reservations: \(TechnicalFormat.count(reservations["pending"] as? Int ?? 0)) pending - "
                     + "\(TechnicalFormat.count(reservations["unknown"] as? Int ?? 0)) unknown")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }

    private var queueSection: some View {
        let jobs = model.queueList["jobs"] as? [[String: Any]] ?? []
        let counts = model.queueStatus["counts"] as? [String: Any] ?? [:]
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("REQUEST QUEUE").sectionHeader()
                Spacer()
                Text(verbatim: "q=\(TechnicalFormat.count(counts["queued"] as? Int ?? 0)) r=\(TechnicalFormat.count(counts["running"] as? Int ?? 0)) "
                     + "done=\(TechnicalFormat.count(counts["succeeded"] as? Int ?? 0)) fail=\(TechnicalFormat.count(counts["failed"] as? Int ?? 0))")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
            if jobs.isEmpty {
                Text("No queued or completed jobs.").muted()
            } else {
                ForEach(Array(jobs.suffix(12).enumerated()), id: \.offset) { _, job in
                    HStack(spacing: 10) {
                        Text(job["id"] as? String ?? "?")
                            .font(AppTheme.Text.micro)
                            .frame(width: 100, alignment: .leading)
                        Text(job["status"] as? String ?? "?")
                            .font(AppTheme.Text.microStrong)
                            .foregroundStyle(queueColor(job["status"] as? String ?? ""))
                            .frame(width: 80, alignment: .leading)
                        Text(job["model"] as? String ?? "?")
                            .font(AppTheme.Text.micro)
                            .lineLimit(1)
                        Spacer()
                        Text(verbatim: "try \(TechnicalFormat.count(job["attempts"] as? Int ?? 0))/\(TechnicalFormat.count(job["max_attempts"] as? Int ?? 3))")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                        if let id = job["id"] as? String {
                            let state = job["status"] as? String ?? ""
                            if state == "queued" || state == "running" {
                                Button("Cancel") {
                                    Task {
                                        try? await RouterClient()?.queueCancel(id: id, force: true)
                                        await model.refresh()
                                    }
                                }.font(AppTheme.Text.micro)
                            } else if state == "failed" || state == "cancelled" {
                                Button("Retry") {
                                    Task {
                                        try? await RouterClient()?.queueRetry(id: id)
                                        await model.refresh()
                                    }
                                }.font(AppTheme.Text.micro)
                            }
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                }
            }
        }
    }

    private func queueColor(_ state: String) -> Color {
        switch state {
        case "queued": return AppTheme.warn
        case "running": return AppTheme.info
        case "succeeded": return AppTheme.ok
        case "failed": return AppTheme.danger
        default: return .white.opacity(0.62)
        }
    }

    private var blacklistSection: some View {
        let rows = model.status["blacklist"] as? [[String: Any]] ?? []
        return VStack(alignment: .leading, spacing: 8) {
            Text("BLACKLIST (MANUAL-ONLY: NEVER ROUTED BY DISPATCH)").sectionHeader()
            if rows.isEmpty {
                Text("No blacklisted models.").muted()
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 10) {
                        Text(row["model"] as? String ?? "?")
                            .font(AppTheme.Text.label)
                            .lineLimit(1)
                        Text(row["workspace"] as? String ?? "")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                        Text(row["reason"] as? String ?? "")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                        Spacer()
                        Button("Unblock") {
                            Task {
                                guard let router = RouterClient(),
                                      let name = row["model"] as? String else { return }
                                try? await router.blacklistRemove(model: name)
                                await model.refresh()
                            }
                        }
                        .font(AppTheme.Text.micro)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                }
            }
        }
    }

    private var costSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("COST - LAST 7 ACTIVE DAYS").sectionHeader()
            if let totals = model.cost["totals"] as? [String: Any] {
                let actual = totals["actual_usd"] as? Double ?? 0
                let notional = totals["notional_usd"] as? Double ?? 0
                Text(String(format: "actual $%.4f - notional $%.4f", actual, notional))
                    .font(AppTheme.Text.heading)
            }
            ForEach(costFamilies, id: \.0) { name, info in
                HStack {
                    Text(name).font(AppTheme.Text.label)
                        .frame(width: 170, alignment: .leading)
                    Text(verbatim: "\(TechnicalFormat.count(info["requests"] as? Int ?? 0)) req")
                    Text(verbatim: "in \(TechnicalFormat.count(info["in"] as? Int ?? 0)) · out \(TechnicalFormat.count(info["out"] as? Int ?? 0))")
                    Spacer()
                    Text(String(format: "actual $%.4f", info["cost"] as? Double ?? 0))
                    Text(String(format: "notional $%.4f", info["notional"] as? Double ?? 0))
                        .foregroundStyle(AppTheme.textTertiary)
                }
                .font(AppTheme.Text.label)
            }
        }
    }

    private var privacyNote: some View {
        Text("Task text is hidden by default: the router ledger is shared across projects. Research tasks announce only IDs and fingerprints across workspaces.")
            .font(AppTheme.Text.micro)
            .foregroundStyle(AppTheme.textTertiary)
    }

    private func warning(_ text: String) -> some View {
        Text(text)
            .font(AppTheme.Text.label)
            .foregroundStyle(AppTheme.warn)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .help(text)
    }

    private func percentColor(_ percent: Int) -> Color {
        if percent >= 90 { return AppTheme.danger }
        if percent >= 70 { return AppTheme.warn }
        return AppTheme.ok
    }
}

private struct ChipStyle: ViewModifier {
    var color: Color = .white.opacity(0.62)

    func body(content: Content) -> some View {
        content
            .font(AppTheme.Text.micro)
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
            .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 1))
    }
}

private extension View {
    func chip(color: Color = .white.opacity(0.62)) -> some View {
        modifier(ChipStyle(color: color))
    }
}

private extension Text {
    func sectionHeader() -> some View {
        self.font(AppTheme.Text.labelStrong)
            .foregroundStyle(AppTheme.accent)
    }

    func muted() -> some View {
        self.font(AppTheme.Text.label)
            .foregroundStyle(AppTheme.textTertiary)
    }
}
