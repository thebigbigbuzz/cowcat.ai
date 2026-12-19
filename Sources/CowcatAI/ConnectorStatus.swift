import SwiftUI

enum ConnectorID: String, CaseIterable, Identifiable {
    // One chip per ModelClass: this mac, LAN, HF (aggregator), provider. The
    // old seven mixed vendors (Gemini), transports (SSH, Remote) and mechanisms
    // (Link, Open) in one row — see ModelTaxonomy for the review behind this.
    case thisMac, lan, hf, provider
    var id: String { rawValue }

    var modelClass: ModelClass {
        switch self {
        case .thisMac: return .thisMac
        case .lan: return .lan
        case .hf: return .hf
        case .provider: return .provider
        }
    }

    var shortLabel: String { modelClass.title }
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
        let selected = activeChat.models.first { $0.id == activeChat.selectedModel }
        let cls = ModelTaxonomy.classify(provider: provider, name: name,
                                         origin: selected?.origin)
        let active: ConnectorID
        switch cls {
        case .thisMac: active = .thisMac
        case .lan: active = .lan
        case .hf: active = .hf
        case .provider: active = .provider
        }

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

        let remotePrivate = activeChat.workspaces.filter {
            $0.kind == .remoteHTTP && ModelTaxonomy.isPrivateHost(
                URL(string: $0.baseURL)?.host ?? "")
        }.count
        let lanWorkspaces = sshCount + remotePrivate
        let connectedPeerCount = connectedPeers.count
        let hfReachable = openOK.contains("huggingface")
        let hfCount = hfReachable
            ? (openOther["huggingface"] as? Int ?? 0) : 0
        let providerEndpoints = openOK.filter { $0 != "huggingface" }
        let providerCount = providerEndpoints.count + (gemKey ? 1 : 0)
            + (cloudModels > 0 ? 1 : 0)
        // Computed before interpolation: a multi-line ternary inside one breaks
        // the string parser.
        let providerEndpointList = providerEndpoints.isEmpty
            ? "no other endpoint reachable"
            : providerEndpoints.joined(separator: ", ")

        statuses = [
            ConnectorStatus(id: .thisMac, label: "This Mac", short: ConnectorID.thisMac.shortLabel,
                            available: modelServer.isRunning, active: active == .thisMac,
                            detail: modelServer.isRunning ? "\(localModels) models" : "server off",
                            report: "Server \(modelServer.isRunning ? "running" : "off") · "
                                + "\(localModels) models · \(loaded) loaded · free · works offline",
                            error: modelServer.errorText
                                ?? (modelServer.isRunning ? nil : "LM Studio server is not running."),
                            checkedAt: checked),
            ConnectorStatus(id: .lan, label: "LAN — your hardware", short: ConnectorID.lan.shortLabel,
                            available: connectedPeerCount > 0 || lanWorkspaces > 0,
                            active: active == .lan,
                            detail: "\(connectedPeerCount) peer(s) · \(lanWorkspaces) workspace(s)",
                            report: "Trusted network · \(peerReport) · "
                                + "\(lanWorkspaces) private-address workspace(s) · free · works offline",
                            error: (connectedPeerCount > 0 || lanWorkspaces > 0) ? nil
                                : "No linked peer or private-address workspace is reachable.",
                            checkedAt: checked),
            ConnectorStatus(id: .hf, label: "HF — aggregator wallet", short: ConnectorID.hf.shortLabel,
                            available: hfReachable && openNetOn, active: active == .hf,
                            detail: hfReachable ? "\(hfCount) models" : "unreachable",
                            report: "Pays from your HF credits · upstream provider chosen per request "
                                + "· a third party sees every prompt · needs internet",
                            error: openNetOn ? nil
                                : "Open-network models are hidden; enable them in Settings > Dispatcher behaviour.",
                            checkedAt: checked),
            ConnectorStatus(id: .provider, label: "Provider — first-party APIs",
                            short: ConnectorID.provider.shortLabel,
                            available: providerCount > 0, active: active == .provider,
                            detail: "\(providerCount) endpoint(s)",
                            report: "\(gemKey ? "Gemini key set" : "Gemini key missing") · "
                                + "\(cloudModels) LM Studio cloud models · "
                                + providerEndpointList
                                + " · your key · metered · needs internet",
                            error: providerCount == 0 ? "No provider endpoint is configured." : nil,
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
    let onOpenModels: () -> Void
    @StateObject private var connectors = ConnectorStatusStore()
    @ObservedObject private var routerControl = RouterControlSettings.shared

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
            if routerControl.sensitiveMode {
                HStack(spacing: 3) {
                    Image(systemName: "lock.shield.fill")
                        .font(AppTheme.Text.micro)
                    Text("Sensitive")
                        .font(AppTheme.Text.microStrong)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(AppTheme.accent.opacity(0.18), in: Capsule())
                .overlay(Capsule().stroke(AppTheme.accent, lineWidth: 1))
                .foregroundStyle(AppTheme.accent)
                .help("Sensitive mode is on: dispatcher and primary agent use on-device models only")
                .accessibilityLabel("Sensitive mode on")
                .accessibilityIdentifier("status.sensitive")
            }
            ForEach(connectors.statuses) { status in
                ConnectorChip(status: status)
            }
            Button(action: onOpenModels) {
                HStack(spacing: 4) {
                    Image(systemName: "square.stack.3d.up")
                        .font(AppTheme.Text.micro)
                    Text("Models")
                        .font(AppTheme.Text.microStrong)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().stroke(AppTheme.controlBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Available models — This Mac & LM Link (Shift+Cmd+L)")
            .accessibilityLabel("Available models on This Mac and LM Link")
            .accessibilityIdentifier("status.models")
            ModelMemoryBadge(server: modelServer)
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
