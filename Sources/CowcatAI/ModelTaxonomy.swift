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

    /// Stable grouping order for menus: local first, hosted last.
    static func grouped(_ models: [AppModel]) -> [(cls: ModelClass, models: [AppModel])] {
        ModelClass.allCases.compactMap { cls in
            let rows = models.filter { classify($0) == cls }
            return rows.isEmpty ? nil : (cls, rows)
        }
    }
}
