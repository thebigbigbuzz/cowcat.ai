import SwiftUI

enum ConnectorID: String, CaseIterable, Identifiable {
    case gemini, local, cloud, link, openNet, remote, ssh
    var id: String { rawValue }

    /// Label shown in the bottom strip. It lives on the id so the chip, the
    /// preview renderer and any future test read the same string.
    var shortLabel: String {
        switch self {
        case .gemini: return "Gemini"
        case .local: return "Local"
        case .cloud: return "Cloud"
        case .link: return "Link"
        case .openNet: return "Open"
        case .remote: return "Remote"
        case .ssh: return "SSH"
        }
    }
}

struct ConnectorStatus: Identifiable {
    let id: ConnectorID
    let label: String
    let short: String
    let available: Bool
    let active: Bool
    let detail: String
    let report: String
    let error: String?
    let checkedAt: Date

    var tooltip: String {
        var lines = [label]
        lines.append(available ? "Available" : "Unavailable")
        lines.append(active ? "Active in this pane" : "Inactive")
        if let error, !error.isEmpty { lines.append("Error: \(error)") }
        lines.append(report)
        lines.append("Checked \(checkedAt.formatted(date: .omitted, time: .standard))")
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class ConnectorStatusStore: ObservableObject {
    @Published private(set) var statuses: [ConnectorStatus] = []

    func refresh(chat: ChatModel, modelServer: LMSServerStore, panes: PaneStore) async {
        var snapshot: [String: Any] = [:]
        if let client = RouterClient(), let data = try? await client.connectorStatus() {
            snapshot = data
        }
        let gem = snapshot["gemini"] as? [String: Any] ?? [:]
        let cloud = snapshot["lmstudio-cloud"] as? [String: Any] ?? [:]
        let open = snapshot["open-net"] as? [String: Any] ?? [:]
        let openOK = (open["ok"] as? [String]) ?? []
        let openAuth = (open["auth"] as? [String]) ?? []
        let openOther = (open["other"] as? [String: Any]) ?? [:]
        let cloudModels = cloud["models"] as? Int ?? 0
        let gemKey = gem["key"] as? Bool ?? false
        let gemModels = gem["models"] as? Int ?? 0
        let billing = gem["billing"] as? Bool ?? false

        let activeChat = panes.activePane == .secondary
            ? (panes.secondary ?? panes.primary) : panes.primary
        let (provider, name) = AppModel.parse(activeChat.selectedModel)
        let origin = activeChat.models.first { $0.id == activeChat.selectedModel }?.origin
        var active: ConnectorID = provider == .gemini ? .gemini : .local
        if provider == .lmstudio {
            if name.hasPrefix("cloud:") { active = .cloud }
            else if case .some(.lmLink(_)) = origin { active = .link }
            else if case .some(.remoteEndpoint(_)) = origin { active = .remote }
            else { active = .local }
        }
        if activeChat.activeWorkspace.kind == .ssh { active = .ssh }
        if activeChat.activeWorkspace.kind == .remoteHTTP { active = .remote }

        let peers = modelServer.link?.peers ?? []
        let connectedPeers = peers.filter {
            ($0.status ?? "").lowercased() == "connected"
        }
        let remoteCount = activeChat.workspaces.filter { $0.kind == .remoteHTTP }.count
        let sshCount = activeChat.workspaces.filter { $0.kind == .ssh }.count
        let localModels = modelServer.models.count
        let loaded = modelServer.loaded.count
        let checked = Date()

        let peerReport = peers.isEmpty
            ? "No peers reported."
            : peers.map { p in
                "\(p.deviceName): \(p.status ?? "unknown")"
            }.joined(separator: " · ")
        let openReport = "\(openOK.count) reachable: \(openOK.joined(separator: ", "))"
            + " · \(openAuth.count) need keys: \(openAuth.joined(separator: ", "))"
            + (openOther.isEmpty ? "" : " · other: " + openOther.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        // Open LLM models are hidden behind the Settings toggle — off by
        // default — so the chip reflects the switch, not just reachability.
        let openNetOn = RouterControlSettings.shared.openNetModelsEnabled

        statuses = [
            ConnectorStatus(id: .gemini, label: "Gemini API", short: ConnectorID.gemini.shortLabel,
                            available: gemKey && gemModels > 0, active: active == .gemini,
                            detail: gemKey ? "\(gemModels) models" : "no key",
                            report: "Key \(gemKey ? "configured" : "missing") · "
                                + "\(gemModels) models · billing \(billing ? "active" : "inactive")",
                            error: !gemKey ? "No Gemini API key configured."
                                 : (gemModels == 0 ? "No Gemini models in the catalog." : nil),
                            checkedAt: checked),
            ConnectorStatus(id: .local, label: "LM Studio local", short: ConnectorID.local.shortLabel,
                            available: modelServer.isRunning, active: active == .local,
                            detail: modelServer.isRunning ? "\(localModels) models" : "server off",
                            report: "Server \(modelServer.isRunning ? "running" : "off") · "
                                + "\(localModels) models · \(loaded) loaded",
                            error: modelServer.errorText
                                ?? (modelServer.isRunning ? nil : "LM Studio server is not running."),
                            checkedAt: checked),
            ConnectorStatus(id: .cloud, label: "LM Studio cloud", short: ConnectorID.cloud.shortLabel,
                            available: cloudModels > 0, active: active == .cloud,
                            detail: "\(cloudModels) models",
                            report: "\(cloudModels) cloud models in the registry",
                            error: cloudModels == 0 ? "No LM Studio cloud models in the registry." : nil,
                            checkedAt: checked),
            ConnectorStatus(id: .link, label: "LM Link", short: ConnectorID.link.shortLabel,
                            available: !connectedPeers.isEmpty, active: active == .link,
                            detail: "\(connectedPeers.count) connected",
                            report: "\(connectedPeers.count) connected of \(peers.count) peers · \(peerReport)",
                            error: connectedPeers.isEmpty ? "No LM Link peers are connected." : nil,
                            checkedAt: checked),
            ConnectorStatus(id: .openNet, label: "Open networks", short: ConnectorID.openNet.shortLabel,
                            available: openNetOn && !openOK.isEmpty, active: false,
                            detail: openNetOn ? "\(openOK.count) ok · \(openAuth.count) auth" : "hidden",
                            report: openNetOn
                                ? openReport
                                : "Disabled in Settings · open LLM models are off until you enable them.",
                            error: openNetOn
                                ? (openOK.isEmpty ? "No open-network endpoint is reachable." : nil)
                                : "Open-network models are hidden; enable them in Settings > Dispatcher behaviour.",
                            checkedAt: checked),
            ConnectorStatus(id: .remote, label: "Remote HTTP workspace", short: ConnectorID.remote.shortLabel,
                            available: remoteCount > 0, active: active == .remote,
                            detail: "\(remoteCount) configured",
                            report: "\(remoteCount) remote HTTP workspaces · active: "
                                + activeChat.activeWorkspace.name,
                            error: remoteCount == 0 ? "No remote HTTP workspace configured." : nil,
                            checkedAt: checked),
            ConnectorStatus(id: .ssh, label: "SSH workspace", short: ConnectorID.ssh.shortLabel,
                            available: sshCount > 0, active: active == .ssh,
                            detail: "\(sshCount) configured",
                            report: "\(sshCount) SSH workspaces · active: "
                                + activeChat.activeWorkspace.name,
                            error: sshCount == 0 ? "No SSH workspace configured." : nil,
                            checkedAt: checked),
        ]
    }
}

private func tokenLabel(_ value: Int) -> String {
    // Always <= 5 characters so the fixed columns stay honest at every size.
    if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
    if value >= 1000 { return String(format: "%.1fk", Double(value) / 1000) }
    return "\(value)"
}

private struct ConnectorChip: View {
    let status: ConnectorStatus

    var body: some View {
        HStack(spacing: 3) {
            Circle()
                .fill(status.available
                      ? (status.active ? Color.green : Color.green.opacity(0.65))
                      : Color.red.opacity(0.7))
                .frame(width: 5, height: 5)
            Text(status.short)
                .font(status.active ? AppTheme.Text.microStrong
                                    : AppTheme.Text.micro)
                .foregroundStyle(status.active
                                 ? AppTheme.accent
                                 : .white.opacity(status.available ? 0.72 : 0.42))
        }
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(status.active ? AppTheme.accent.opacity(0.15) : .white.opacity(0.04),
                    in: Capsule())
        .help(status.tooltip)
        .accessibilityLabel(status.tooltip)
        .accessibilityIdentifier("connector.\(status.id.rawValue)")
    }
}

struct StatusStripView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var modelServer: LMSServerStore
    @ObservedObject var panes: PaneStore
    @StateObject private var connectors = ConnectorStatusStore()

    private var contextColor: Color {
        let ratio = Double(chat.contextEstimate) / Double(max(1, chat.selectedModelContextLength))
        if ratio >= 0.9 { return .red }
        if ratio >= 0.7 { return .orange }
        return .white.opacity(0.7)
    }

    var body: some View {
        HStack(spacing: 8) {
            VersionStatusBadge()
            HStack(spacing: 4) {
                Image(systemName: "text.alignleft").font(AppTheme.Text.micro)
                // Fixed columns: "9" -> "9.4k" must not shove the meter sideways.
                HStack(spacing: 1) {
                    Text(tokenLabel(chat.contextEstimate))
                        .frame(width: 32, alignment: .trailing)
                    Text("/").foregroundStyle(AppTheme.textTertiary)
                    Text(tokenLabel(chat.selectedModelContextLength))
                        .frame(width: 32, alignment: .trailing)
                }
                .font(AppTheme.Text.micro)
                .monospacedDigit()
                .fixedSize()
                ProgressView(value: min(1, Double(chat.contextEstimate)
                                        / Double(max(1, chat.selectedModelContextLength))))
                    .controlSize(.mini)
                    .frame(width: 42)
            }
            .foregroundStyle(contextColor)
            .help("Context used: \(chat.contextEstimate) of \(chat.selectedModelContextLength) tokens")
            .accessibilityIdentifier("status.context")
            Spacer(minLength: 6)
            ForEach(connectors.statuses) { status in
                ConnectorChip(status: status)
            }
            MemoryStatusBadge()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(AppTheme.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.separator).frame(height: 1)
        }
        .task {
            await refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                await refresh()
            }
        }
        .onChange(of: chat.selectedModel) { _, _ in
            Task { await refresh() }
        }
        .onChange(of: chat.activeWorkspaceID) { _, _ in
            Task { await refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: RouterControlSettings.openNetModelsDidChange)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        await connectors.refresh(chat: chat, modelServer: modelServer, panes: panes)
    }
}
