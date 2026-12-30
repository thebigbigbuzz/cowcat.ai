import SwiftUI

/// One bottom-strip indicator. Its id is a `ModelClass.id`, so the strip and
/// the model picker share one per-provider taxonomy (local, lan, gemini,
/// huggingface, openrouter, nvidia, groq, …).
/// Connection state for a provider row, derived from the dispatcher's
/// probe + key + model data. The sidebar colours the status icon by this
/// three-way rule (user spec 2026-12-29): .ok = connected and the API is
/// healthy with models available (green); .limited = connected but the API
/// is degraded, rate-limited, or has no selectable models yet (yellow);
/// .noAPI = no key, disabled, blocked, or unreachable (red).
enum ConnectorState {
    case ok
    case limited
    case noAPI
}

struct ConnectorStatus: Identifiable {
    let id: String
    let label: String
    let short: String
    let available: Bool
    let active: Bool
    let detail: String
    let report: String
    let error: String?
    let checkedAt: Date
    /// WAN provider blocked by Sensitive mode (distinct from merely unavailable).
    var blocked: Bool = false

    /// Three-way connection state for the sidebar's status icon.
    var connectionState: ConnectorState {
        if blocked { return .noAPI }
        if let error, !error.isEmpty {
            // A probe failure or missing key is a hard "no API"; anything
            // else (rate limit, no models yet) is "limited".
            let lower = error.lowercased()
            if lower.contains("no api key") || lower.contains("no key")
                || lower.contains("probe:") || lower.contains("disabled")
                || lower.contains("hidden") {
                return .noAPI
            }
            return .limited
        }
        if available { return .ok }
        return .noAPI
    }

    var tooltip: String {
        var lines = [label]
        if blocked {
            lines.append("Blocked by Sensitive mode (WAN providers are off)")
        } else {
            lines.append(available ? "Available" : "Unavailable")
        }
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
    /// Signature of the last provider set (availability + report, which carries
    /// the model counts), so a change can reload the picker's cached catalog.
    private var lastProviderSignature = ""
    /// Throttle for that reload: a flapping provider must not loop the catalog.
    private var lastModelReload = Date.distantPast

    func refresh(chat: ChatModel, modelServer: LMSServerStore, panes: PaneStore) async {
        var snapshot: [String: Any] = [:]
        if let client = RouterClient(), let data = try? await client.connectorStatus() {
            snapshot = data
        }
        let rawProviders = (snapshot["providers"] as? [[String: Any]]) ?? []
        let byID = Dictionary(uniqueKeysWithValues: rawProviders.compactMap {
            provider -> (String, [String: Any])? in
            guard let id = provider["id"] as? String else { return nil }
            return (id, provider)
        })

        let activeChat = panes.primary
        let (provider, name) = AppModel.parse(activeChat.selectedModel)
        let selected = activeChat.models.first { $0.id == activeChat.selectedModel }
        var activeClass = ModelTaxonomy.classify(provider: provider, name: name,
                                                 origin: selected?.origin)
        // Models listed by a remote workspace carry no local origin, so the
        // taxonomy falls back to Local. The workspace itself says where they
        // run: a private-address endpoint is LAN, a public one is a provider.
        if activeClass.id == ModelClass.local.id, provider == .lmstudio,
           !name.hasPrefix("cloud:") {
            let workspace = activeChat.activeWorkspace
            switch workspace.kind {
            case .remoteHTTP:
                let host = URL(string: workspace.baseURL)?.host ?? ""
                activeClass = ModelTaxonomy.isPrivateHost(host) ? .lan : .provider
            case .ssh:
                let host = workspace.sshHost ?? URL(string: workspace.baseURL)?.host ?? ""
                activeClass = ModelTaxonomy.isPrivateHost(host) ? .lan : .provider
            case .local, .linkDevice:
                break
            }
        }
        let activeID = activeClass.id
        let sensitive = RouterControlSettings.sensitiveModeEnabled()

        let peers = modelServer.link?.peers ?? []
        let connectedPeers = peers.filter {
            ($0.status ?? "").lowercased() == "connected"
        }
        let remotePrivate = activeChat.workspaces.filter {
            $0.kind == .remoteHTTP && ModelTaxonomy.isPrivateHost(
                URL(string: $0.baseURL)?.host ?? "")
        }.count
        let sshCount = activeChat.workspaces.filter { $0.kind == .ssh }.count
        let lanWorkspaces = sshCount + remotePrivate
        let localModels = modelServer.models.count
        let loaded = modelServer.loaded.count
        let lanRouterModels = byID[ModelClass.lan.id]?["models"] as? Int ?? 0
        let checked = Date()

        let peerReport = peers.isEmpty
            ? "No peers reported."
            : peers.map { p in
                "\(p.deviceName): \(p.status ?? "unknown")"
            }.joined(separator: " · ")

        let localStatus = ConnectorStatus(
            id: ModelClass.local.id,
            label: "Local · this Mac",
            short: ModelClass.local.title,
            available: modelServer.isRunning,
            active: activeID == ModelClass.local.id,
            detail: modelServer.isRunning ? "\(localModels) models" : "server off",
            report: "Server \(modelServer.isRunning ? "running" : "off") · "
                + "\(localModels) models · \(loaded) loaded · free · works offline",
            error: modelServer.errorText
                ?? (modelServer.isRunning ? nil : "LM Studio server is not running."),
            checkedAt: checked)

        let lanAvailable = connectedPeers.count > 0 || lanWorkspaces > 0
            || lanRouterModels > 0
        let lanStatus = ConnectorStatus(
            id: ModelClass.lan.id,
            label: "LAN · your hardware",
            short: ModelClass.lan.title,
            available: lanAvailable,
            active: activeID == ModelClass.lan.id,
            detail: "\(connectedPeers.count) peer(s) · \(lanWorkspaces) workspace(s)",
            report: "Trusted network · \(peerReport) · "
                + "\(lanWorkspaces) private-address workspace(s) · "
                + "\(lanRouterModels) router LAN model(s) · free · works offline",
            error: lanAvailable ? nil
                : "No linked peer, private workspace, or LAN server is reachable.",
            checkedAt: checked)

        var remoteStatuses: [ConnectorStatus] = []
        for p in rawProviders {
            guard let id = p["id"] as? String,
                  id != ModelClass.local.id, id != ModelClass.lan.id else { continue }
            let cls = ModelClass.named(id)
            let label = (p["name"] as? String) ?? cls.title
            let kind = p["kind"] as? String ?? "api"
            let configured = p["configured"] as? Bool ?? false
            let hasKey = p["has_key"] as? Bool ?? false
            let enabled = p["enabled"] as? Bool ?? true
            let probe = p["probe"] as? String
            let models = p["models"] as? Int ?? 0
            let available = p["available"] as? Bool ?? false
            // One rule for every provider: show it when it is configured,
            // reachable, or has models. No vendor gets a special chip.
            guard configured || models > 0 || probe == "ok" else { continue }
            // Sensitive mode is a hard WAN boundary: every non-offline-capable
            // provider (Gemini, HF, OpenRouter, NVIDIA, Groq, ...) is blocked,
            // not merely unavailable.
            let blocked = sensitive && !cls.offlineCapable

            let detail: String
            if blocked {
                detail = "blocked"
            } else if !enabled {
                detail = "disabled"
            } else if kind == "hosted" {
                detail = "\(models) models"
            } else if !hasKey {
                detail = "no key"
            } else if models > 0 {
                detail = "\(models) models"
            } else if let probe, probe != "ok" {
                detail = probe
            } else {
                detail = "ready"
            }

            var error: String?
            if blocked {
                error = "Sensitive mode is on: WAN providers are blocked."
            } else if !enabled {
                error = "Open-network models are hidden; enable them in Settings > Dispatcher behaviour."
            } else if kind != "hosted" && !hasKey {
                error = "No API key configured for \(label)."
            } else if let probe, probe != "ok" {
                error = "Probe: \(probe)"
            } else if models == 0 {
                error = "No selectable models yet."
            }

            var report: String
            if kind == "hosted" {
                report = "\(label) · \(models) model(s) · served through LM Studio"
                    + " · needs internet"
            } else {
                report = "\(label) · \(hasKey ? "key present" : "no key")"
                    + " · \(models) model(s)"
                if let probe { report += " · probe \(probe)" }
                report += " · your key · metered · needs internet"
            }
            if blocked { report += " · blocked by Sensitive mode" }

            remoteStatuses.append(ConnectorStatus(
                id: id, label: label, short: cls.title,
                available: available && !blocked,
                active: activeID == id && !blocked,
                detail: detail, report: report, error: error, checkedAt: checked,
                blocked: blocked))
        }
        // GitHub Copilot is now a first-class dispatcher provider too (its
        // row appears once the dispatcher has catalogued it). Keep this
        // app-side fallback for older dispatchers or before the first probe,
        // but never render two Copilot chips.
        if CopilotAuth.isAvailable && byID[ModelClass.copilot.id] == nil {
            let copilotCount = ModelCatalog.lastGoodCopilot.count
            let blocked = sensitive
            let copilotError: String?
            if blocked {
                copilotError = "Sensitive mode is on: WAN providers are blocked."
            } else if copilotCount == 0 {
                copilotError = "No selectable models yet."
            } else {
                copilotError = nil
            }
            remoteStatuses.append(ConnectorStatus(
                id: ModelClass.copilot.id,
                label: "Copilot · GitHub",
                short: ModelClass.copilot.title,
                available: !blocked,
                active: activeClass.id == ModelClass.copilot.id && !blocked,
                detail: blocked ? "blocked"
                    : (copilotCount > 0 ? "\(copilotCount) models" : "ready"),
                report: "GitHub Copilot API · gh login · \(copilotCount) model(s)"
                    + " · needs internet"
                    + (blocked ? " · blocked by Sensitive mode" : ""),
                error: copilotError,
                checkedAt: checked,
                blocked: blocked))
        }
        remoteStatuses.sort { a, b in
            let ra = ModelClass.rank(ModelClass.named(a.id))
            let rb = ModelClass.rank(ModelClass.named(b.id))
            return ra != rb ? ra < rb : a.id < b.id
        }
        let built = [localStatus, lanStatus] + remoteStatuses
        let signature = built
            .map { "\($0.id)=\($0.available ? 1 : 0)/\($0.report)" }
            .joined(separator: "|")
        // `report` carries each provider's model count, so a provider that gains
        // or loses models while the app runs changes the signature too. When it
        // does, re-list the catalog: the picker caches its models, and without
        // this a newly reachable provider stays invisible until relaunch.
        let providerSetChanged = !lastProviderSignature.isEmpty
            && signature != lastProviderSignature
        lastProviderSignature = signature
        statuses = built
        if providerSetChanged, !chat.isStreaming,
           Date().timeIntervalSince(lastModelReload) > 15 {
            lastModelReload = Date()
            await chat.refreshModels()
        }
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

    private var dot: some View {
        // Shape + colour: a filled disc means available, a hollow ring means
        // unavailable, and a crossed-out mark means blocked by Sensitive mode,
        // so the state never depends on red/green alone.
        Group {
            if status.blocked {
                Image(systemName: "nosign")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(AppTheme.danger)
            } else if status.available {
                Circle().fill(status.active ? AppTheme.ok : AppTheme.ok.opacity(0.7))
            } else {
                Circle().stroke(AppTheme.danger, lineWidth: 1.2)
            }
        }
        .frame(width: 9, height: 9)
    }

    var body: some View {
        HStack(spacing: 3) {
            dot
            Text(status.short)
                .font(status.active ? AppTheme.Text.microStrong
                                    : AppTheme.Text.micro)
                .lineLimit(1)
                // Unavailable labels use textSecondary (9.1:1 on surface),
                // not a low-opacity white that fails the 4.5:1 floor.
                .foregroundStyle(status.active ? AppTheme.accent
                                               : (status.blocked ? AppTheme.danger
                                                                 : AppTheme.textSecondary))
        }
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(status.active ? AppTheme.selection
                     : (status.blocked ? AppTheme.danger.opacity(0.12)
                                       : .white.opacity(0.04)),
                    in: Capsule())
        .overlay(Capsule().stroke(status.active ? AppTheme.selectionEdge
                                                : (status.blocked
                                                    ? AppTheme.danger.opacity(0.45)
                                                    : .clear),
                                  lineWidth: status.blocked ? 0.75
                                     : AppTheme.selectionEdgeWidth))
        .help(status.tooltip)
        .accessibilityLabel(status.tooltip)
        .accessibilityIdentifier("connector.\(status.id)")
    }
}

struct StatusStripView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var modelServer: LMSServerStore
    @ObservedObject var panes: PaneStore
    @StateObject private var connectors = ConnectorStatusStore()
    @State private var cloudLimit = CloudContextLimit.stored()

    private var contextRatio: Double {
        Double(chat.contextEstimate) / Double(max(1, chat.selectedModelContextLength))
    }

    private var contextColor: Color {
        if contextRatio >= 0.9 { return AppTheme.danger }
        if contextRatio >= 0.7 { return AppTheme.warn }
        return AppTheme.textSecondary
    }

    /// Shape cue for the threshold so the meter does not rely on colour alone.
    private var contextIcon: String {
        if contextRatio >= 0.9 { return "exclamationmark.octagon.fill" }
        if contextRatio >= 0.7 { return "exclamationmark.triangle.fill" }
        return "text.alignleft"
    }

    var body: some View {
        // Native sidebar rows: each provider, the sensitive toggle, and the
        // telemetry are separate List rows so the system sidebar manages
        // insets, row height, selection, and vertical rhythm. No inner
        // PROVIDERS header, no inner Dividers, no custom insets.
        VStack(alignment: .leading, spacing: 0) {
            sensitiveRow
            ForEach(connectors.statuses) { status in
                ProviderStatusRow(status: status)
            }
            telemetryRow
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
        .onReceive(NotificationCenter.default.publisher(
            for: RouterControlSettings.sensitiveModeDidChange)) { _ in
            Task { await refresh() }
        }
    }

    private var verticalRule: some View {
        Rectangle()
            .fill(AppTheme.separator)
            .frame(width: 1, height: 16)
            .fixedSize()
    }

    /// Horizontal separator between the stacked groups, matching the macOS
    /// sidebar's system Divider.
    private var horizontalRule: some View {
        Divider()
    }

    /// Sensitive mode as a standard borderless toggle row, matching the
    /// sidebar's quiet controls instead of a coloured capsule.
    private var sensitiveRow: some View {
        Toggle(isOn: Binding(
            get: { RouterControlSettings.shared.sensitiveMode },
            set: { RouterControlSettings.shared.sensitiveMode = $0 }
        )) {
            Label(chat.sensitiveLANSelected ? "Sensitive · LAN" : "Sensitive",
                  systemImage: "lock.shield")
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .help(RouterControlSettings.shared.sensitiveMode
              ? "Sensitive on: WAN blocked; prompts stay local. Click to turn off."
              : "Sensitive off: WAN allowed. Click to turn on.")
        .accessibilityLabel("Sensitive mode")
        .accessibilityIdentifier("status.sensitive")
    }

    /// Telemetry as a compact row: context meter and cloud cap, with the
    /// memory badge when a model is loaded. No .fixedSize() horizontal bar;
    /// it wraps within the sidebar width.
    private var telemetryRow: some View {
        HStack(spacing: 8) {
            contextMeter
            cloudContextMenu
            if ModelMemoryBadge.shouldShow(loaded: modelServer.loaded) {
                ModelMemoryBadge(server: modelServer)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Small pulldown that caps the context sent to cloud models. It changes
    /// the real prompt budget (`ChatModel.promptBudget(for:)`), not just the
    /// meter; local and LAN models are untouched.
    private var cloudContextMenu: some View {
        Menu {
            ForEach(CloudContextLimit.options, id: \.tokens) { option in
                Button {
                    CloudContextLimit.set(option.tokens)
                    cloudLimit = option.tokens
                } label: {
                    if option.tokens == cloudLimit {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "cloud")
                    .font(AppTheme.Text.micro)
                Text("ctx \(CloudContextLimit.label(for: cloudLimit))")
                    .monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
            }
            .font(AppTheme.Text.micro)
            .foregroundStyle(cloudLimit > 0
                             ? AppTheme.accent : AppTheme.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .capsuleChrome()
        .fixedSize()
        .help("Cloud context limit: caps how many prompt tokens are sent to "
              + "cloud models (Gemini, Copilot, LM Studio Cloud, HF, OpenRouter…). "
              + "Older messages are trimmed to fit. Local and LAN models are "
              + "unaffected.")
        .accessibilityLabel("Cloud context limit")
        .accessibilityValue(CloudContextLimit.label(for: cloudLimit))
        .accessibilityIdentifier("status.cloudContext")
    }

    private var contextMeter: some View {
        HStack(spacing: 4) {
            Image(systemName: contextIcon).font(AppTheme.Text.micro)
            // Fixed columns: "9" -> "9.4k" must not shove the meter sideways.
            HStack(spacing: 1) {
                Text(tokenLabel(chat.contextEstimate))
                    .frame(width: 40, alignment: .trailing)
                Text("/").foregroundStyle(AppTheme.textTertiary)
                Text(tokenLabel(chat.selectedModelContextLength))
                    .frame(width: 40, alignment: .trailing)
            }
            .font(AppTheme.Text.micro)
            .monospacedDigit()
            .fixedSize()
            ProgressView(value: min(1, Double(chat.contextEstimate)
                                    / Double(max(1, chat.selectedModelContextLength))))
                .controlSize(.mini)
                .frame(width: 50)
        }
        .foregroundStyle(contextColor)
        .help(contextHelp)
        // The meter is a summary, not three unrelated static labels. Combine
        // it so VoiceOver and automation hear one value instead of "84.0k",
        // "/", "20.0k" as separate fragments with no unit.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Conversation history")
        .accessibilityValue(contextValueText)
        .accessibilityIdentifier("status.context")
    }

    /// Spoken/automation value for the meter. The numerator is the full
    /// conversation history; once it passes the send budget older turns are
    /// trimmed, so say that explicitly instead of claiming "context used"
    /// exceeds a limit that is enforced by trimming.
    private var contextValueText: String {
        let history = chat.contextEstimate
        let budget = chat.selectedModelContextLength
        var text = "\(history) of \(budget) tokens"
        if history > budget { text += ", older messages trimmed to fit" }
        return text
    }

    private var contextHelp: String {
        let history = chat.contextEstimate
        let budget = chat.selectedModelContextLength
        var lines = [
            "Conversation history: \(history) tokens.",
            "Request budget: \(budget) tokens."
        ]
        if history > budget {
            lines.append("Older messages are trimmed to fit each request.")
        }
        if chat.isCloudModel(chat.selectedModel), cloudLimit > 0 {
            lines.append("Cloud limit: \(CloudContextLimit.label(for: cloudLimit)).")
        }
        return lines.joined(separator: " ")
    }

    private func refresh() async {
        await connectors.refresh(chat: chat, modelServer: modelServer, panes: panes)
    }
}

/// A single provider row in the sidebar's Status section, styled to the
/// macOS sidebar convention: a status SF Symbol whose *shape* encodes
/// availability (filled = available, ring = unavailable, crossed = blocked)
/// and whose *colour* encodes state, beside the provider name in the system
/// label font. Active providers use primary text; inactive use secondary.
private struct ProviderStatusRow: View {
    let status: ConnectorStatus

    private var statusIconName: String {
        // Three-way shape cue so state never depends on colour alone:
        // filled checkmark = connected + API ok, half-filled/triangle =
        // limited, crossed circle = no API.
        switch status.connectionState {
        case .ok: return "checkmark.circle.fill"
        case .limited: return "exclamationmark.triangle.fill"
        case .noAPI: return "xmark.circle"
        }
    }

    private var statusIconColor: Color {
        switch status.connectionState {
        case .ok: return AppTheme.ok
        case .limited: return AppTheme.warn
        case .noAPI: return AppTheme.danger
        }
    }

    var body: some View {
        // Aligned with the Tools rows above: same Label construction, no
        // extra padding, no .imageScale override, so the icon and text share
        // the system sidebar's baseline and leading edge. Only the status
        // icon carries the three-way connection colour; the name stays
        // primary/secondary like the Tools rows.
        Label {
            Text(status.short)
                .foregroundStyle(status.active ? Color.primary
                                               : Color.secondary)
        } icon: {
            Image(systemName: statusIconName)
                .foregroundStyle(statusIconColor)
        }
        .lineLimit(1)
            .accessibilityLabel("\(status.short): \(status.blocked ? "blocked by Sensitive mode" : (status.available ? "available" : "unavailable"))")
    }
}
