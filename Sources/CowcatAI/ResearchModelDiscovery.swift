import Foundation

@MainActor
final class ResearchModelDiscovery: ObservableObject {
    static let shared = ResearchModelDiscovery()
    @Published private(set) var candidates: [ResearchModelCandidate] = []
    @Published private(set) var scanning = false
    @Published private(set) var status = "Not scanned"
    @Published private(set) var lastScan: Date?

    func refresh(baseURL: String, workspaces: [Workspace]) async {
        scanning = true
        let sensitive = RouterControlSettings.sensitiveModeEnabled()
        status = "Scanning local, LM Link, REST, and private LAN endpoints..."
        defer {
            scanning = false
            lastScan = Date()
        }
        var found: [ResearchModelCandidate] = []
        let localBase = WorkspaceStore.chatBase(for: baseURL)
            ?? AppSettings.defaultBaseURL
        if let inventory = await LMSInventory.load() {
            let sources = inventory.sources
            for model in inventory.models {
                let origin = sources.origin(forDeviceIdentifier: model.deviceIdentifier)
                let source: ResearchModelSource
                switch origin {
                case .local:
                    source = .local
                case .lmLink:
                    source = .lmLink
                case .lanServer, .remoteEndpoint:
                    source = .lanREST
                case .unknown:
                    source = .lmLink
                }
                let name = ModelName.descriptive(model.modelKey)
                found.append(ResearchModelCandidate(
                    id: "lmstudio:\(source.rawValue):\(model.deviceIdentifier ?? "local"):\(model.modelKey)",
                    label: origin == .local ? name : "\(name) - \(origin.label)",
                    provider: .lmstudio, modelName: model.modelKey,
                    baseURL: localBase, source: source, isPaid: false,
                    contextLength: model.maxContextLength,
                    toolUse: model.trainedForToolUse ?? false,
                    vision: model.vision ?? false))
            }
        }
        let router = RouterClient()
        let routerStatus = try? await router?.status()
        let proDisabled = routerStatus?["gemini_pro_disabled"] as? Bool ?? false
        let familyStatus = routerStatus?["families"] as? [String: Any] ?? [:]
        // Sensitive mode never contacts WAN providers during discovery.
        let geminiModels = sensitive ? [] :
            await ModelCatalog.geminiCatalog(using: router,
                                             includeBlacklisted: true)
        for model in geminiModels {
            // Google still lists retired 2.5 aliases in discovery while
            // generateContent returns 404 for new keys. Never auto-assign
            // (or show) a model that cannot serve a call.
            if Self.isRetiredGemini(model.name) { continue }
            let paid = !model.isFree
            if paid && proDisabled { continue }
            // A family at its daily request limit would only yield a quota
            // error. Keep it out of auto-assignment so a fresh run picks a
            // family with headroom (the daily ledger resets at midnight PT).
            if Self.isFamilyExhausted(model.family, status: familyStatus) { continue }
            found.append(ResearchModelCandidate(
                id: "gemini:\(model.name)",
                label: AppModel.geminiDisplayName(model.name),
                provider: .gemini, modelName: model.name, baseURL: localBase,
                source: paid ? .geminiPaid : .geminiFree, isPaid: paid,
                contextLength: 1_048_576, toolUse: false, vision: true))
        }

        var endpoints: [String: [String]] = [:]
        for workspace in workspaces where workspace.kind == .remoteHTTP {
            guard let base = WorkspaceStore.chatBase(for: workspace.baseURL) else { continue }
            // Sensitive mode discovers LAN-only endpoints and never probes a
            // public/WAN workspace.
            if sensitive, !ModelTaxonomy.isPrivateHost(URL(string: base)?.host ?? "") {
                continue
            }
            endpoints[base] = []
        }
        for base in endpoints.keys {
            if let ids = await Self.fetchModels(baseURL: base) {
                endpoints[base] = ids
            }
        }
        for endpoint in await ModelEndpointDiscovery.scan(ports: [1234],
                                                          includeLocalhost: false) {
            endpoints[endpoint.baseURL] = endpoint.modelIDs
        }
        for (base, ids) in endpoints.sorted(by: { $0.key < $1.key }) {
            for id in ids {
                guard !id.localizedCaseInsensitiveContains("embedding") else { continue }
                let lower = id.lowercased()
                let likelyTools = lower.contains("qwen") || lower.contains("llama")
                    || lower.contains("deepseek") || lower.contains("mistral")
                found.append(ResearchModelCandidate(
                    id: "rest:\(base)#\(id)",
                    label: "\(ModelName.descriptive(id)) - \(base)",
                    provider: .lmstudio, modelName: id,
                    baseURL: base, source: .lanREST, isPaid: false,
                    contextLength: 32_768, toolUse: likelyTools, vision: false))
            }
        }
        var seen = Set<String>()
        candidates = found.filter { seen.insert($0.id).inserted }
            .sorted {
                let l = $0.ability(for: .lead), r = $1.ability(for: .lead)
                if l != r { return l > r }
                return $0.label.localizedStandardCompare($1.label) == .orderedAscending
            }
        status = "\(candidates.count) models across local, LM Link, REST, and LAN"
    }

    /// Gemini 2.5 aliases are retired for new API keys: the catalogue still
    /// lists them, but generateContent answers 404. Filtering them here keeps
    /// discovery and auto-assignment on callable models.
    nonisolated static func isRetiredGemini(_ name: String) -> Bool {
        let bare = name.lowercased().replacingOccurrences(of: "models/", with: "")
        return bare.hasPrefix("gemini-2.5-")
    }

    /// True when the dispatcher's daily ledger says this family has no
    /// requests left. Families without an RPD cap are never exhausted.
    nonisolated static func isFamilyExhausted(_ family: String, status: [String: Any]) -> Bool {
        guard let info = status[family] as? [String: Any],
              let rpd = info["rpd"] as? Int, rpd > 0,
              let requests = info["requests"] as? Int else { return false }
        return requests >= rpd
    }

    /// Sensitive mode admits This Mac models and LAN-only REST endpoints;
    /// Gemini, LM Studio Cloud and LM Link are WAN and stay blocked.
    nonisolated static func sensitiveAllows(_ candidate: ResearchModelCandidate) -> Bool {
        switch candidate.source {
        case .local:
            return true
        case .lanREST:
            let host = URL(string: candidate.baseURL)?.host ?? ""
            return !host.isEmpty && ModelTaxonomy.isPrivateHost(host)
        case .lmLink, .geminiFree, .geminiPaid, .lmStudioCloud:
            return false
        }
    }

    /// Usable candidates: filtered by paid policy and by LAN/REST trust.
    /// Untrusted endpoints stay visible in discovery but are never selectable
    /// for any research role (B5), so workspace content can't leak to them.
    func usableCandidates(paidAllowed: Bool) -> [ResearchModelCandidate] {
        let sensitive = RouterControlSettings.sensitiveModeEnabled()
        return candidates.filter { candidate in
            (paidAllowed || !candidate.isPaid)
                && ResearchModelDiscovery.isUsable(candidate)
                && (!sensitive
                    || ResearchModelDiscovery.sensitiveAllows(candidate))
        }
    }

    func allowedCandidates(paidAllowed: Bool) -> [ResearchModelCandidate] {
        usableCandidates(paidAllowed: paidAllowed)
    }

    func autoAssignments(paidAllowed: Bool)
        -> (lead: String, worker: String, verifier: String)? {
        ResearchModelSelector.autoAssign(candidates: usableCandidates(
            paidAllowed: paidAllowed), paidAllowed: paidAllowed)
    }

    /// Ask the router for a primary + fallback chain and map it onto discovered
    /// candidates. Returns nil when the router is unavailable or the mapped
    /// chain does not cover at least two roles, so callers can fall back to the
    /// local ability score.
    func routerAssignment(question: String, depth: ResearchDepth,
                          paidAllowed: Bool,
                          priority: String = "normal",
                          privateOnly: Bool = false) async
        -> (lead: String, worker: String, verifier: String)? {
        guard let router = RouterClient() else { return nil }
        let complexity = depth == .quick ? "low" : (depth == .deep ? "high" : "medium")
        let prio = DataMiningDefaults.normalizedPriority(priority)
        guard let result = try? await router.dispatch(
            task: question, complexity: complexity,
            priority: prio,
            policy: RouterControlSettings.shared.policy,
            privateOnly: privateOnly) else {
            return nil
        }
        var routerIDs: [String] = []
        if let primary = result["primary"] as? [String: Any],
           let model = primary["model"] as? String {
            routerIDs.append(model)
        }
        if let fallbacks = result["fallbacks"] as? [[String: Any]] {
            routerIDs += fallbacks.compactMap { $0["model"] as? String }
        }
        let allowed = usableCandidates(paidAllowed: paidAllowed)
        var mapped: [String] = []
        for routerID in routerIDs {
            if let candidate = Self.candidate(for: routerID, in: allowed),
               !mapped.contains(candidate.id) {
                mapped.append(candidate.id)
            }
        }
        guard mapped.count >= 2 else { return nil }
        let lead = mapped[0]
        let worker = mapped[1]
        let verifier = mapped.count > 2 ? mapped[2]
            : (mapped.first(where: { $0 != lead && $0 != worker }) ?? worker)
        return (lead, worker, verifier)
    }

    nonisolated static func candidate(for routerID: String,
                                      in candidates: [ResearchModelCandidate])
        -> ResearchModelCandidate? {
        let bare = routerID.replacingOccurrences(of: "models/", with: "")
        if bare.hasPrefix("gemini:") {
            let name = String(bare.dropFirst("gemini:".count))
            return candidates.first { $0.provider == .gemini && $0.modelName == name }
        }
        if bare.hasPrefix("gemini-") || bare.hasPrefix("gemma-") {
            return candidates.first { $0.provider == .gemini && $0.modelName == bare }
        }
        if bare.hasPrefix("cloud:") {
            return candidates.first {
                $0.source == .lmStudioCloud && (bare.hasSuffix($0.modelName)
                                                || bare == "cloud:" + $0.modelName)
            }
        }
        if bare.hasPrefix("local:") {
            return candidates.first { candidate in
                candidate.provider == .lmstudio
                    && (bare.hasSuffix(candidate.modelName)
                        || bare.hasSuffix(":" + candidate.modelName))
            }
        }
        return nil
    }

    /// A candidate is usable only if it isn't a LAN/REST endpoint or it has
    /// been explicitly trusted by the user. Non-isolated so it is safe to call
    /// from headless self-tests and CLI modes.
    nonisolated static func isUsable(_ candidate: ResearchModelCandidate) -> Bool {
        guard candidate.source == .lanREST else { return true }
        return TrustedResearchEndpoints.sharedEndpointIsTrusted(candidate.baseURL)
    }

    private static func fetchModels(baseURL: String) async -> [String]? {
        guard let chat = WorkspaceStore.chatBase(for: baseURL),
              let url = URL(string: chat + "/models") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["data"] as? [[String: Any]] else { return nil }
            return rows.compactMap { $0["id"] as? String }
        } catch {
            return nil
        }
    }
}

