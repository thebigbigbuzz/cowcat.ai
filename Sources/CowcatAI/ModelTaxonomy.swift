import Foundation

/// Where a model runs — one class per provider.
///
/// Local and LAN describe your own hardware; every hosted API is its own
/// class (Gemini, HF, OpenRouter, NVIDIA, Groq, …). No vendor is singled out
/// as an "aggregator" class and no hosted API is lumped into a catch-all
/// "Provider" bucket: every provider has equal standing in the picker, the
/// bottom strip, and the dispatcher.
struct ModelClass: Hashable, Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let offlineCapable: Bool
    let keyCustody: String
    let cost: String
    let trust: String

    static func == (lhs: ModelClass, rhs: ModelClass) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    static let local = ModelClass(
        id: "local", title: "Local", subtitle: "runs on this Mac",
        offlineCapable: true, keyCustody: "no key", cost: "free",
        trust: "on-device only")
    static let lan = ModelClass(
        id: "lan", title: "LAN", subtitle: "your hardware, private network",
        offlineCapable: true, keyCustody: "your key, your box", cost: "free",
        trust: "trusted network")
    static let gemini = ModelClass(
        id: "gemini", title: "Gemini", subtitle: "Google Gemini API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "Google sees prompts")
    static let copilot = ModelClass(
        id: "copilot", title: "Copilot", subtitle: "GitHub Copilot API via your gh login",
        offlineCapable: false, keyCustody: "gh token", cost: "Copilot plan",
        trust: "GitHub sees prompts")
    static let lmStudioCloud = ModelClass(
        id: "lmstudio-cloud", title: "LM Studio Cloud",
        subtitle: "hosted models served by LM Studio",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "vendor sees prompts")
    static let huggingFace = ModelClass(
        id: "huggingface", title: "HF",
        subtitle: "Hugging Face inference API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "Hugging Face sees prompts")
    static let openRouter = ModelClass(
        id: "openrouter", title: "OpenRouter",
        subtitle: "OpenRouter API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "OpenRouter sees prompts")
    static let nvidia = ModelClass(
        id: "nvidia", title: "NVIDIA", subtitle: "NVIDIA NIM API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "NVIDIA sees prompts")
    static let groq = ModelClass(
        id: "groq", title: "Groq", subtitle: "Groq API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "Groq sees prompts")
    static let cerebras = ModelClass(
        id: "cerebras", title: "Cerebras",
        subtitle: "Cerebras API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "Cerebras sees prompts")
    static let together = ModelClass(
        id: "together", title: "Together",
        subtitle: "Together API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "Together sees prompts")
    static let mistral = ModelClass(
        id: "mistral", title: "Mistral", subtitle: "Mistral API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "Mistral sees prompts")
    static let deepInfra = ModelClass(
        id: "deepinfra", title: "DeepInfra", subtitle: "DeepInfra API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "DeepInfra sees prompts")
    static let github = ModelClass(
        id: "github", title: "GitHub",
        subtitle: "GitHub Models API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "GitHub sees prompts")
    static let provider = ModelClass(
        id: "provider", title: "Provider",
        subtitle: "third-party API, your key",
        offlineCapable: false, keyCustody: "your key", cost: "metered",
        trust: "vendor sees prompts")

    /// Display order: your hardware first, then hosted providers, then the
    /// fallback for any unlisted endpoint.
    static let allCases: [ModelClass] = [
        .local, .lan, .gemini, .copilot, .lmStudioCloud, .huggingFace, .openRouter,
        .nvidia, .groq, .cerebras, .together, .mistral, .deepInfra, .github,
        .provider
    ]

    static func named(_ raw: String) -> ModelClass {
        switch raw.lowercased() {
        case "local", "this-mac": return .local
        case "lan": return .lan
        case "gemini": return .gemini
        case "copilot", "github-copilot": return .copilot
        case "lmstudio-cloud": return .lmStudioCloud
        case "hf", "huggingface": return .huggingFace
        case "openrouter": return .openRouter
        case "nvidia": return .nvidia
        case "groq": return .groq
        case "cerebras": return .cerebras
        case "together": return .together
        case "mistral": return .mistral
        case "deepinfra", "deep-infra": return .deepInfra
        case "github": return .github
        case "", "provider": return .provider
        default:
            let title = raw.split(separator: "-").map { part -> String in
                let s = String(part)
                return s.prefix(1).uppercased() + String(s.dropFirst())
            }.joined(separator: " ")
            return ModelClass(
                id: raw.lowercased(), title: title.isEmpty ? "Provider" : title,
                subtitle: "third-party API, your key", offlineCapable: false,
                keyCustody: "your key", cost: "metered",
                trust: "vendor sees prompts")
        }
    }

    static func rank(_ cls: ModelClass) -> Int {
        allCases.firstIndex(of: cls) ?? allCases.count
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

    /// Class of one model row: one provider per class. Open-network ids carry
    /// the endpoint, so every endpoint is its own provider (HF is not special).
    static func classify(provider: Provider,
                         name: String,
                         origin: ModelOrigin?) -> ModelClass {
        if provider == .gemini { return .gemini }
        if provider == .copilot { return .copilot }
        if name.hasPrefix("cloud:") { return .lmStudioCloud }
        if name.hasPrefix("open:") {
            let parts = name.split(separator: ":", maxSplits: 2)
            return .named(parts.count > 1 ? String(parts[1]) : "")
        }
        switch origin {
        case .local, .none: return .local
        case .lmLink, .lanServer: return .lan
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

    /// The three questions every user actually asks, in one line, plus the
    /// context window and exact provider id so a descriptive leaf never hides
    /// what will actually be called.
    static func facts(for model: AppModel) -> String {
        let cls = classify(model)
        var parts = [
            "\(cls.title): \(cls.subtitle)", cls.cost,
            cls.offlineCapable ? "works offline" : "needs internet",
            cls.keyCustody, cls.trust,
        ]
        if let context = model.contextLength, context > 0 {
            parts.append(contextLabel(context))
        }
        parts.append("id: \(taxonomyName(model))")
        return parts.joined(separator: " · ")
    }

    static func contextLabel(_ tokens: Int) -> String {
        if tokens >= 1_048_576, tokens % 1_048_576 == 0 {
            return "\(tokens / 1_048_576)M context"
        }
        if tokens >= 1024 {
            return "\(Int((Double(tokens) / 1024.0).rounded()))K context"
        }
        return "\(tokens) context"
    }

    /// The machine a local/LAN row belongs to. Hosted providers are already
    /// named by their class, so they collapse to it (no redundant submenu).
    static func originGroup(for model: AppModel) -> String {
        let cls = classify(model)
        switch cls.id {
        case ModelClass.local.id:
            return cls.title
        case ModelClass.lan.id:
            switch model.origin {
            case .lmLink(let name), .lanServer(let name),
                 .remoteEndpoint(let name): return name
            case .local: return "This Mac"
            default: return "LAN"
            }
        default:
            return cls.title
        }
    }

    /// Leaf text: a descriptive model name that keeps every distinguishing
    /// token (version, Lite/Pro/Next, size, quant, date, `:free`/`:batch`), so
    /// two rows never collapse into the same short label. Context and exact id
    /// live in the hover tooltip.
    static func menuTitle(for model: AppModel) -> String {
        let openName = taxonomyName(model)
        if openName.hasPrefix("open:") {
            let parts = openName.split(separator: ":", maxSplits: 2)
            if parts.count == 3 {
                return ModelName.descriptive(String(parts[2]), includeOwner: true)
            }
        }
        if model.name.hasPrefix("cloud:") {
            return ModelName.descriptive(String(model.name.dropFirst("cloud:".count)))
        }
        return ModelName.descriptive(model.name)
    }

    /// Menu leaf titles for one sibling list, guaranteed unique. Two rows with
    /// the same descriptive name (for example the same model at two context
    /// windows) get a context or raw-id qualifier, with a numbered suffix as
    /// the final backstop.
    static func menuTitles(for models: [AppModel]) -> [String: String] {
        let rows: [(id: String, title: String, hint: String)] = models.map { model in
            let hint: String
            if let context = model.contextLength, context > 0 {
                hint = contextLabel(context)
            } else {
                hint = rawMenuName(model)
            }
            return (model.id, menuTitle(for: model), hint)
        }
        return ModelName.uniqueTitles(rows)
    }

    private static func rawMenuName(_ model: AppModel) -> String {
        let openName = taxonomyName(model)
        if openName.hasPrefix("open:") {
            let parts = openName.split(separator: ":", maxSplits: 2)
            if parts.count == 3 { return String(parts[2]) }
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
    /// one inside it ("LAN: Mac-mini.lan"). Singular origins would
    /// otherwise vanish, since no submenu is drawn for them.
    static func sectionTitle(cls: ModelClass, origins: [String]) -> String {
        guard origins.count == 1, let only = origins.first,
              only != cls.title else { return cls.title }
        return "\(cls.title): \(only)"
    }

    /// Stable grouping order for menus: local first, then each hosted provider
    /// in display order, then any unlisted provider sorted by name.
    static func grouped(_ models: [AppModel]) -> [(cls: ModelClass, models: [AppModel])] {
        var byClass: [ModelClass: [AppModel]] = [:]
        for model in models {
            byClass[classify(model), default: []].append(model)
        }
        let ordered = byClass.keys.sorted { a, b in
            let ra = ModelClass.rank(a), rb = ModelClass.rank(b)
            return ra != rb ? ra < rb : a.title < b.title
        }
        return ordered.map { ($0, byClass[$0] ?? []) }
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
        if isOnDevice(model) { return .onDevice }
        // Dispatcher-routed LAN models (llama-swap) are allowed here; the
        // dispatcher re-checks that every server URL is LAN-only under
        // COWCAT_AI_SENSITIVE before it forwards the request.
        if case .lanServer = model.origin { return .lan }
        return .blocked
    }

    static func allows(modelID: String, models: [AppModel],
                       workspaceKind: WorkspaceKind, baseURL: URL?) -> Bool {
        scope(modelID: modelID, models: models,
              workspaceKind: workspaceKind, baseURL: baseURL) != .blocked
    }
}

/// Content-taint policy for tool results that carry Drive (or similar)
/// service data. Unlike Sensitive mode (a global egress switch), this applies
/// to one conversation once a sensitive tool result enters it: the history
/// may be replayed on every later turn, so the chat is pinned to This Mac or
/// the trusted LAN and WAN-hosted models are refused with a plain reason.
enum SensitiveContentGate {
    static let violationMessage = "This chat contains Google Drive content, which stays on This Mac or the LAN. Pick an on-device or LAN-only model (WAN models are blocked for this chat)."

    static func violation(hasSensitiveContent: Bool,
                          scope: SensitiveModePolicy.Scope) -> String? {
        guard hasSensitiveContent else { return nil }
        switch scope {
        case .onDevice, .lan: return nil
        case .blocked: return violationMessage
        }
    }
}
