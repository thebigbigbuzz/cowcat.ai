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

    static func classify(_ model: AppModel) -> ModelClass {
        classify(provider: model.provider, name: model.name, origin: model.origin)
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
        if model.name.hasPrefix("open:") {
            let parts = model.name.split(separator: ":", maxSplits: 2)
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
        if model.name.hasPrefix("open:") {
            let parts = model.name.split(separator: ":", maxSplits: 2)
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

/// Sensitive-mode policy. One definition of “on-device” shared by the model
/// picker, the primary agent, and the dispatcher bridge: LM Studio on this Mac
/// only — no LM Link, LM Studio Cloud, open-network, or remote endpoint.
enum SensitiveModePolicy {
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

    /// Local and SSH workspaces both talk to the model server on this Mac;
    /// LM Link and remote HTTP workspaces do not.
    static func allowsWorkspace(_ kind: WorkspaceKind) -> Bool {
        kind == .local || kind == .ssh
    }

    static func allows(modelID: String, models: [AppModel],
                       workspaceKind: WorkspaceKind, baseURL: URL?) -> Bool {
        guard allowsWorkspace(workspaceKind), isLoopback(baseURL) else {
            return false
        }
        let (provider, name) = AppModel.parse(modelID)
        guard provider == .lmstudio,
              !name.hasPrefix("cloud:"), !name.hasPrefix("open:") else {
            return false
        }
        guard let model = models.first(where: { $0.id == modelID }) else {
            return false
        }
        return isOnDevice(model)
    }
}
