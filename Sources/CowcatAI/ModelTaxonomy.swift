import Foundation

/// Where a model runs — one axis: whose hardware, whose bill.
///
/// Chosen after review by three high-reasoning models, which independently
/// converged on this cut: four classes, an aggregator standing as its own class
/// because it owns the wallet and sees every prompt, and trust carried as a
/// per-endpoint attribute rather than a rival axis.
///
/// The old vocabulary is retired: "Cloud" meant three different things and
/// "Remote" described transport, not ownership.
enum ModelClass: String, CaseIterable, Identifiable {
    case thisMac, lan, hf, provider

    var id: String { rawValue }

    /// Section and chip title. Ownership-first, per the review.
    var title: String {
        switch self {
        case .thisMac: return "This Mac"
        case .lan: return "LAN"
        case .hf: return "HF"
        case .provider: return "Provider"
        }
    }

    /// One line answering the question the class answers.
    var subtitle: String {
        switch self {
        case .thisMac: return "runs in this process"
        case .lan: return "your hardware, private network"
        case .hf: return "aggregator wallet, upstream provider hidden"
        case .provider: return "first-party API, your key"
        }
    }

    /// Does it still work with the internet down?
    var offlineCapable: Bool { self == .thisMac || self == .lan }

    /// Who holds the credential, per the review: this was invisible before.
    var keyCustody: String {
        switch self {
        case .thisMac: return "no key"
        case .lan: return "your key, your box"
        case .hf: return "their wallet"
        case .provider: return "your key"
        }
    }

    var cost: String {
        switch self {
        case .thisMac, .lan: return "free"
        case .hf: return "credits"
        case .provider: return "metered"
        }
    }

    /// Sensitive-data posture. `thisMac`/`lan` are the only classes the
    /// priority-1 rule allows real material on.
    var trust: String {
        switch self {
        case .thisMac: return "on-device only"
        case .lan: return "trusted network"
        case .hf: return "third party sees prompts"
        case .provider: return "vendor sees prompts"
        }
    }
}

enum ModelTaxonomy {
    /// True for loopback and private-range hosts, including Bonjour names.
    static func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h.isEmpty { return false }
        if h == "localhost" || h.hasSuffix(".local") || h.hasSuffix(".lan")
            || h.hasSuffix(".home.arpa") { return true }
        if h == "::1" || h.hasPrefix("127.") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _): return true
        case (192, 168): return true
        case (172, 16...31): return true
        case (169, 254): return true
        default: return false
        }
    }

    /// Class of one model row. Open-network ids carry the endpoint, which is how
    /// an aggregator is told apart from a first-party provider.
    static func classify(provider: Provider,
                         name: String,
                         origin: ModelOrigin?) -> ModelClass {
        if provider == .gemini { return .provider }
        guard provider == .lmstudio else { return .provider }
        if name.hasPrefix("cloud:") { return .provider }        // LM Studio cloud
        if name.hasPrefix("open:") {
            return name.hasPrefix("open:huggingface:") ? .hf : .provider
        }
        switch origin {
        case .local, .none: return .thisMac
        case .lmLink: return .lan
        case .remoteEndpoint(let host):
            return isPrivateHost(host) ? .lan : .provider
        case .unknown: return .provider
        }
    }

    /// The string the taxonomy reads to identify a row. Open-network models
    /// keep their router id (`open:<endpoint>:<model>`); `AppModel.name` is only
    /// the API model name for them, so use the id there.
    static func taxonomyName(_ model: AppModel) -> String {
        model.id.hasPrefix("open:") ? model.id : model.name
    }

    static func classify(_ model: AppModel) -> ModelClass {
        classify(provider: model.provider, name: taxonomyName(model),
                 origin: model.origin)
    }

    /// The three questions every user actually asks, in one line.
    static func facts(for model: AppModel) -> String {
        let cls = classify(model)
        return "\(cls.title): \(cls.subtitle) · \(cls.cost) · "
            + "\(cls.offlineCapable ? "works offline" : "needs internet") · "
            + "\(cls.keyCustody) · \(cls.trust)"
    }

    /// The vendor or machine a row belongs to, written without dashes: menus
    /// put it in a submenu title so each leaf is just the model's name.
    static func originGroup(for model: AppModel) -> String {
        if model.provider == .gemini { return "Google" }
        if model.name.hasPrefix("cloud:") { return "LM Studio Cloud" }
        let openName = taxonomyName(model)
        if openName.hasPrefix("open:") {
            let parts = openName.split(separator: ":", maxSplits: 2)
            let endpoint = parts.count > 1 ? String(parts[1]) : "open"
            switch endpoint {
            case "huggingface": return "Hugging Face"
            case "openrouter": return "OpenRouter"
            case "groq": return "Groq"
            case "nvidia": return "NVIDIA"
            case "cerebras": return "Cerebras"
            case "together": return "Together"
            case "mistral": return "Mistral"
            case "github": return "GitHub Models"
            default: return endpoint.capitalized
            }
        }
        switch model.origin {
        case .local: return "This Mac"
        case .lmLink(let name): return name
        case .remoteEndpoint(let name): return name
        case .unknown: return "LM Studio"
        @unknown default: return "LM Studio"
        }
    }

    /// Leaf text: the model alone. Context lives in the section, so no row needs
    /// a "machine - vendor - model" prefix or the ragged edges that come with it.
    static func menuTitle(for model: AppModel) -> String {
        let openName = taxonomyName(model)
        if openName.hasPrefix("open:") {
            let parts = openName.split(separator: ":", maxSplits: 2)
            if parts.count == 3 { return String(parts[2]) }
        }
        if model.name.hasPrefix("cloud:") {
            return String(model.name.dropFirst("cloud:".count))
        }
        return model.name
    }

    /// Class grouping plus the origins inside it, for a two-level menu.
    static func menuGroups(_ models: [AppModel])
        -> [(cls: ModelClass, origins: [(name: String, models: [AppModel])])] {
        grouped(models).map { group in
            var order: [String] = []
            var byOrigin: [String: [AppModel]] = [:]
            for model in group.models {
                let name = originGroup(for: model)
                if byOrigin[name] == nil { order.append(name) }
                byOrigin[name, default: []].append(model)
            }
            return (group.cls, order.map { ($0, byOrigin[$0] ?? []) })
        }
    }

    /// Section header: the class, plus the machine or vendor when there is only
    /// one inside it ("LAN: Benjamins-Mini.lan"). Singular origins would
    /// otherwise vanish, since no submenu is drawn for them.
    static func sectionTitle(cls: ModelClass, origins: [String]) -> String {
        guard origins.count == 1, let only = origins.first,
              only != cls.title else { return cls.title }
        return "\(cls.title): \(only)"
    }

    /// Stable grouping order for menus: local first, hosted last.
    static func grouped(_ models: [AppModel]) -> [(cls: ModelClass, models: [AppModel])] {
        ModelClass.allCases.compactMap { cls in
            let rows = models.filter { classify($0) == cls }
            return rows.isEmpty ? nil : (cls, rows)
        }
    }
}

/// Sensitive-mode policy. One definition shared by the model picker, the
/// primary agent, and the dispatcher bridge: only on-device models and fully
/// LAN-only servers are allowed; WAN APIs and WAN models are always blocked.
///
/// - **onDevice** — LM Studio on This Mac.
/// - **lan** — a LAN-only endpoint (llama.cpp / llama-swap on a private or
///   loopback address). Allowed with a visible warning: prompts leave this Mac
///   but stay on the local network.
/// - **blocked** — Gemini, LM Studio Cloud, open-network providers, public
///   endpoints, and LM Link peers. LM Link can relay over the internet, so a
///   peer cannot be proven LAN-only from here.
enum SensitiveModePolicy {
    enum Scope: Equatable {
        case onDevice
        case lan
        case blocked
    }

    static func isOnDevice(_ model: AppModel) -> Bool {
        model.provider == .lmstudio
            && model.origin == .local
            && !model.isLMStudioCloud
            && !model.name.hasPrefix("open:")
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || h == "::1" || h.hasPrefix("127.")
    }

    static func isLoopback(_ url: URL?) -> Bool {
        guard let host = url?.host else { return false }
        return isLoopbackHost(host)
    }

    /// A private/loopback/LAN-only host (RFC1918, link-local, IPv6 ULA, or a
    /// `.local`/`.lan`/`.home.arpa` name). Any other host is WAN.
    static func isLANOnly(_ url: URL?) -> Bool {
        guard let host = url?.host, !host.isEmpty else { return false }
        return ModelTaxonomy.isPrivateHost(host)
    }

    /// Workspaces Sensitive mode may use:
    /// - This Mac and SSH workspaces talk to the model server on this Mac
    ///   (loopback).
    /// - A remote HTTP workspace is allowed only when its base URL is a
    ///   LAN-only host; a public endpoint is WAN and blocked.
    /// - LM Link devices are blocked: traffic can be relayed over the internet.
    static func allowsWorkspace(_ kind: WorkspaceKind, baseURL: URL? = nil) -> Bool {
        switch kind {
        case .local, .ssh: return isLoopback(baseURL)
        case .remoteHTTP: return isLANOnly(baseURL)
        case .linkDevice: return false
        }
    }

    /// Classify one model selection under Sensitive mode.
    static func scope(modelID: String, models: [AppModel],
                      workspaceKind: WorkspaceKind, baseURL: URL?) -> Scope {
        guard allowsWorkspace(workspaceKind, baseURL: baseURL) else {
            return .blocked
        }
        let (provider, name) = AppModel.parse(modelID)
        guard provider == .lmstudio,
              !name.hasPrefix("cloud:"), !name.hasPrefix("open:") else {
            return .blocked
        }
        // On a LAN-only workspace every model is served by that private endpoint.
        if workspaceKind == .remoteHTTP { return .lan }
        guard let model = models.first(where: { $0.id == modelID }) else {
            return .blocked
        }
        return isOnDevice(model) ? .onDevice : .blocked
    }

    static func allows(modelID: String, models: [AppModel],
                       workspaceKind: WorkspaceKind, baseURL: URL?) -> Bool {
        scope(modelID: modelID, models: models,
              workspaceKind: workspaceKind, baseURL: baseURL) != .blocked
    }
}
