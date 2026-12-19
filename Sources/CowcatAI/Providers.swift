import Foundation

enum Provider: String, Codable {
    case lmstudio   // local + LM Link remote models, served by LM Studio's API
    case gemini     // cloud (Gemini API, free-tier models)
}

struct AppModel: Identifiable, Hashable {
    let id: String          // provider-qualified: "lmstudio:<model>" | "gemini:<model>"
    let provider: Provider
    let name: String        // raw provider model id
    let label: String
    var origin: ModelOrigin = .unknown
    var contextLength: Int? = nil

    var isCloud: Bool { provider == .gemini }
    /// LM Studio-hosted cloud models surfaced by the local server (`cloud:`
    /// ids). Kept distinct from Gemini so the picker can group them honestly.
    var isLMStudioCloud: Bool { provider == .lmstudio && name.hasPrefix("cloud:") }
    /// Strict on-device model for Sensitive mode: LM Studio on This Mac only.
    var isOnDevice: Bool { SensitiveModePolicy.isOnDevice(self) }

    init(id: String, provider: Provider, name: String, label: String,
         origin: ModelOrigin = .unknown, contextLength: Int? = nil) {
        self.id = id
        self.provider = provider
        self.name = name
        self.label = label
        self.origin = origin
        self.contextLength = contextLength
    }

    static func lmStudio(name: String, origin: ModelOrigin,
                         contextLength: Int? = nil) -> AppModel {
        // The picker groups LM Studio rows under a section header that already
        // names the origin, so a per-row marker character would be unneeded
        // text. `origin.label` alone ("This Mac", "LM Link - <device>", …) is
        // enough to tell rows apart inside the mixed local section.
        let label = "\(origin.label) - \(name)"
        return AppModel(id: qualify(provider: .lmstudio, name: name),
                        provider: .lmstudio, name: name, label: label,
                        origin: origin, contextLength: contextLength)
    }

    /// An open-network model surfaced by the router (`open:<endpoint>:<name>`).
    /// It is not served here — chat routes it back through the dispatcher — so
    /// the label clearly marks where it lives, and `id.hasPrefix("open:")` is the
    /// marker the picker group and send path use.
    static func openNetwork(id: String, endpoint: String, name: String) -> AppModel {
        AppModel(id: id, provider: .lmstudio, name: name,
                 label: "[open · \(endpoint)] \(name)",
                 origin: .remoteEndpoint(name: endpoint))
    }

    /// Clean display name for a Gemini model. Every Gemini name shares the same
    /// "gemini-" family prefix, and the surrounding UI already carries a
    /// "Gemini" heading, so the repeated prefix (and any "models/" path
    /// decoration) is unneeded text. Non-`gemini-` names are returned intact.
    static func geminiDisplayName(_ raw: String) -> String {
        let base = raw.replacingOccurrences(of: "models/", with: "")
        guard base.hasPrefix("gemini-") else { return base }
        return String(base.dropFirst("gemini-".count))
    }

    static func parse(_ id: String) -> (Provider, String) {
        if id.hasPrefix("gemini:") { return (.gemini, String(id.dropFirst(7))) }
        if id.hasPrefix("lmstudio:") { return (.lmstudio, String(id.dropFirst(9))) }
        return (.lmstudio, id)   // legacy stored ids without a prefix
    }

    static func qualify(provider: Provider, name: String) -> String {
        provider.rawValue + ":" + name
    }
}

enum ModelCatalog {
    /// Last router-reported Gemini tiers, keyed by canonical model name.
    nonisolated(unsafe) static var geminiTiers: [String: String] = [:]

    /// Last successful Gemini listing. A transient router failure (slow CLI,
    /// locked state) must not blank the cloud section of the model picker.
    nonisolated(unsafe) static var lastGoodGemini: [RouterClient.ModelInfo] = []

    static func geminiCatalog(using router: RouterClient?,
                              includeBlacklisted: Bool = false)
        async -> [RouterClient.ModelInfo] {
        guard let router else { return lastGoodGemini }
        if let models = try? await router.listGeminiModels(
            includeBlacklisted: includeBlacklisted), !models.isEmpty {
            lastGoodGemini = models
            geminiTiers = Dictionary(uniqueKeysWithValues: models.map { ($0.name, $0.tier) })
            return models
        }
        return lastGoodGemini
    }

    static func geminiModels(using router: RouterClient?) async -> [AppModel] {
        await geminiCatalog(using: router)
            .filter(\.isFree)
            .map {
                AppModel(id: AppModel.qualify(provider: .gemini, name: $0.name),
                         provider: .gemini, name: $0.name,
                         label: AppModel.geminiDisplayName($0.name))
            }
    }

    static func isPaidGemini(_ name: String) -> Bool {
        let bare = name.replacingOccurrences(of: "models/", with: "")
        if let tier = geminiTiers[bare] { return tier != "free" }
        return bare.lowercased().contains("pro")
    }
}

enum AppSettings {
    static let baseURLKey = "CowcatAIBaseURL"
    static let legacyBaseURLKey = "CowcatAIBaseURL"
    static let defaultBaseURL = "http://127.0.0.1:1234/v1"

    static func serverURLString() -> String {
        if let stored = UserDefaults.standard.string(forKey: baseURLKey), !stored.isEmpty {
            return stored
        }
        // Migration: carry over the pre-rename preference once.
        if let legacy = UserDefaults.standard.string(forKey: legacyBaseURLKey),
           !legacy.isEmpty {
            UserDefaults.standard.set(legacy, forKey: baseURLKey)
            return legacy
        }
        if let env = ProcessInfo.processInfo.environment["COWCAT_AI_BASE_URL"]
            ?? ProcessInfo.processInfo.environment["BIONIC_METAL_BASE_URL"],
           !env.isEmpty {
            return env
        }
        if let legacyEnv = ProcessInfo.processInfo.environment["METAL_BIONIC_BASE_URL"],
           !legacyEnv.isEmpty {
            return legacyEnv
        }
        return defaultBaseURL
    }

    static func saveServerURL(_ value: String) {
        UserDefaults.standard.set(value, forKey: baseURLKey)
    }
}
