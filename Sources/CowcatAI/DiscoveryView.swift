import SwiftUI

/// Runs network discovery on demand and holds the latest results. A newer scan
/// supersedes an older one; results from a superseded scan are dropped.
@MainActor
final class DiscoveryStore: ObservableObject {
    @Published private(set) var endpoints: [LANEndpoint] = []
    @Published private(set) var scanning = false
    @Published private(set) var lastScan: Date?

    private var generation = 0

    func scan() async {
        generation += 1
        let current = generation
        scanning = true
        let found = await ModelEndpointDiscovery.scan()
        guard current == generation else { return }
        endpoints = found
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
    @StateObject private var discovery = DiscoveryStore()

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
                    Task { await discovery.scan() }
                    Task { await panes.refreshAll() }   // LM Link peers
                }
                .disabled(discovery.scanning)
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
                            Text(verbatim: "\(TechnicalFormat.count(endpoint.modelIDs.count)) model\(endpoint.modelIDs.count == 1 ? "" : "s")")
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
