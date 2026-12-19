import SwiftUI

/// Runs network discovery on demand and holds the latest results. A newer scan
/// supersedes an older one; results from a superseded scan are dropped.
@MainActor
final class DiscoveryStore: ObservableObject {
    @Published private(set) var endpoints: [LANEndpoint] = []
    @Published private(set) var scanning = false
    @Published private(set) var lastScan: Date?
    /// Presence-only API-key snapshot gathered when a scan starts.
    @Published private(set) var keyCheck: RouterClient.ScanKeys?
    @Published private(set) var keyCheckUnavailable = false

    private var generation = 0

    /// Full discovery: check which API keys the scan can use, probe this Mac
    /// and the LAN (retrying 401/403 servers with a configured key through
    /// the dispatcher), and when `panes` is supplied refresh workspaces so
    /// LM Link peers and local models are included too.
    func scan(panes: PaneStore? = nil) async {
        generation += 1
        let current = generation
        scanning = true
        let router = RouterClient()
        if let router {
            keyCheck = try? await router.scanKeys()
            keyCheckUnavailable = keyCheck == nil
        } else {
            keyCheck = nil
            keyCheckUnavailable = true
        }
        guard current == generation else { return }
        var keyed: ModelEndpointDiscovery.KeyedProbe?
        let keyedOrigins = DiscoveryPresentation.keyedOrigins(keyCheck)
        if let router, !keyedOrigins.isEmpty {
            keyed = { host, port in
                // Only configured keyed origins may spawn a dispatcher probe;
                // an unrelated 401 on the LAN must not fork a subprocess.
                guard keyedOrigins.contains("\(host.lowercased()):\(port)") else { return nil }
                return await ModelEndpointDiscovery.keyedProbe(host: host, port: port,
                                                               router: router)
            }
        }
        let found = await ModelEndpointDiscovery.scan(keyedProbe: keyed)
        guard current == generation else { return }
        endpoints = found
        if let panes { await panes.refreshAll() }
        guard current == generation else { return }
        scanning = false
        lastScan = Date()
    }
}

enum DiscoveryPresentation {
    /// Rows worth showing: configured endpoints are hidden (they are already
    /// workspaces), the rest sorted by server kind and host.
    static func visibleRows(endpoints: [LANEndpoint],
                            configuredBases: Set<String>) -> [LANEndpoint] {
        let configured = Set(configuredBases.map(ModelEndpointDiscovery.normalizedKey))
        return endpoints
            .filter { !configured.contains(ModelEndpointDiscovery.normalizedKey($0.baseURL)) }
            .sorted {
                let left = ModelEndpointDiscovery.kindLabel(port: $0.port)
                let right = ModelEndpointDiscovery.kindLabel(port: $1.port)
                if left != right { return left < right }
                return $0.host.localizedStandardCompare($1.host) == .orderedAscending
            }
    }

    /// Friendly label for a key source reported by the dispatcher. Never
    /// includes a key value.
    static func keyLabel(_ source: String?) -> String? {
        guard let source, source != "none" else { return nil }
        if source.hasPrefix("llamaswap_keys.") {
            return "llama-swap key (\(source.dropFirst("llamaswap_keys.".count)))"
        }
        if source.hasPrefix("open_net_keys.") {
            return "open-provider key (\(source.dropFirst("open_net_keys.".count)))"
        }
        return "configured key"
    }

    /// host:port origins the keyed probe may run for: configured, keyed
    /// llama-swap servers using plain http (the LAN scan probes http only).
    static func keyedOrigins(_ keys: RouterClient.ScanKeys?) -> Set<String> {
        var out = Set<String>()
        for server in keys?.llamaswap.servers ?? [] where server.hasKey {
            for raw in server.urls {
                guard let parts = URLComponents(string: raw),
                      let host = parts.host?.lowercased(), !host.isEmpty else { continue }
                if let scheme = parts.scheme?.lowercased(), scheme != "http" { continue }
                out.insert("\(host):\(parts.port ?? 80)")
            }
        }
        return out
    }

    /// One-line, secret-free summary of the keys available to a scan.
    static func keySummary(_ keys: RouterClient.ScanKeys) -> String {
        var parts: [String] = []
        parts.append(keys.gemini.configured
                     ? "Gemini key set (\(keys.gemini.source))"
                     : "Gemini key missing")
        let servers = keys.llamaswap.servers
        if !servers.isEmpty {
            let keyed = servers.filter(\.hasKey).map(\.id)
            let missing = servers.filter { !$0.hasKey }.map(\.id)
            if !keyed.isEmpty {
                parts.append("llama-swap key for " + keyed.joined(separator: ", "))
            }
            if !missing.isEmpty {
                parts.append("no llama-swap key for " + missing.joined(separator: ", "))
            }
        }
        if keys.openNet.enabled {
            let count = keys.openNet.endpoints.filter(\.hasKey).count
            parts.append("\(count) of \(keys.openNet.endpoints.count) open-provider keys")
        } else {
            parts.append("open-network models off")
        }
        return "API keys: " + parts.joined(separator: " · ")
    }

    /// LM Link peers are only discoverable through `lms`/llmster, which the
    /// app must never bundle. Say so instead of hiding the capability.
    static func lmLinkHint(lmsAvailable: Bool) -> String? {
        guard !lmsAvailable else { return nil }
        return "LM Link requires llmster: curl -fsSL https://lmstudio.ai/install.sh | bash, "
            + "then `lms login` and `lms link enable`."
    }
}

struct DiscoverySection: View {
    @ObservedObject var panes: PaneStore
    @ObservedObject var discovery: DiscoveryStore
    @ObservedObject private var routerControl = RouterControlSettings.shared

    private var chat: ChatModel { panes.primary }

    private var configuredBases: Set<String> {
        Set(chat.workspaces.compactMap { WorkspaceStore.chatBase(for: $0.baseURL) })
    }

    private var rows: [LANEndpoint] {
        DiscoveryPresentation.visibleRows(endpoints: discovery.endpoints,
                                          configuredBases: configuredBases)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Find models on the network").font(.subheadline).bold()
                Spacer()
                Button(discovery.scanning ? "Scanning..." : "Scan") {
                    Task { await discovery.scan(panes: panes) }
                }
                .disabled(discovery.scanning)
            }
            Toggle("Run a full scan at launch",
                   isOn: $routerControl.fullScanOnLaunch)
                .toggleStyle(.switch)
                .accessibilityIdentifier("settings.discovery.fullScanOnLaunch")
            SettingsNote("At launch: check API keys, refresh local models and LM Link peers, "
                         + "and scan this Mac and the LAN for model servers.")
            if let keys = discovery.keyCheck {
                Text(DiscoveryPresentation.keySummary(keys))
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            } else if discovery.keyCheckUnavailable, discovery.lastScan != nil {
                Text("API keys: dispatcher unavailable - servers needing a key were skipped.")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
            if discovery.scanning {
                Text("Looking for OpenAI-compatible servers on this Mac and the LAN...")
                    
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            } else if discovery.lastScan == nil {
                Text("Scans this Mac and your LAN on the standard ports of LM Studio, "
                     + "Ollama, llama.cpp, vLLM, text-generation-webui, KoboldCpp, and Jan.")
                    
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            } else if rows.isEmpty {
                Text("Nothing found. Start a model server on this network, "
                     + "or add its URL under Add remote.")
                    
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            } else {
                ForEach(rows) { endpoint in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: "\(ModelEndpointDiscovery.kindLabel(port: endpoint.port)) · \(endpoint.host):\(TechnicalFormat.port(endpoint.port))")
                                .font(AppTheme.Text.body)
                            Text(verbatim: modelDetail(endpoint))
                                .font(AppTheme.Text.label)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Use") { use(endpoint) }
                    }
                }
            }
            if let hint = DiscoveryPresentation.lmLinkHint(lmsAvailable: LMSExecutable.locate() != nil) {
                Text(hint)
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }

    private func modelDetail(_ endpoint: LANEndpoint) -> String {
        let models = "\(TechnicalFormat.count(endpoint.modelIDs.count)) model\(endpoint.modelIDs.count == 1 ? "" : "s")"
        if let label = DiscoveryPresentation.keyLabel(endpoint.keySource) {
            return models + " · " + label
        }
        return models
    }

    private func use(_ endpoint: LANEndpoint) {
        if let id = chat.addRemoteWorkspace(
            name: "\(ModelEndpointDiscovery.kindLabel(port: endpoint.port)) · \(endpoint.host)",
            url: endpoint.baseURL) {
            TrustedResearchEndpoints.shared.setTrusted(endpoint.baseURL, trusted: true)
            panes.switchWorkspace(id)
            Task { await panes.refreshAll() }
        }
    }
}
