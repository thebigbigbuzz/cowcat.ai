import Combine
import Foundation

enum ResearchModelSource: String, Codable, CaseIterable {
    case local
    case lmLink
    case lanREST
    case geminiFree
    case geminiPaid
    case lmStudioCloud

    var label: String {
        switch self {
        case .local: return "This Mac"
        case .lmLink: return "LM Link"
        case .lanREST: return "REST API"
        case .geminiFree: return "Gemini free"
        case .geminiPaid: return "Gemini paid"
        case .lmStudioCloud: return "LM Studio cloud"
        }
    }
}

struct ResearchModelCandidate: Codable, Identifiable, Hashable {
    var id: String
    var label: String
    var provider: Provider
    var modelName: String
    var baseURL: String
    var source: ResearchModelSource
    var isPaid: Bool
    var contextLength: Int?
    var toolUse: Bool
    var vision: Bool

    var sourceLabel: String { source.label }

    func ability(for role: ResearchRole) -> Int {
        let context = min(contextLength ?? 8_192, 1_048_576)
        let contextScore = Int(Double(context) / 1_048_576.0 * 45.0)
        let toolScore = toolUse ? 12 : 0
        let freeScore = isPaid ? 0 : 18
        let sourceScore: Int
        switch source {
        case .local: sourceScore = 110
        case .geminiFree: sourceScore = 80
        case .lanREST: sourceScore = 50
        case .lmStudioCloud: sourceScore = 30
        case .lmLink: sourceScore = 10
        case .geminiPaid: sourceScore = 0
        }
        switch role {
        case .lead:
            return contextScore + toolScore + freeScore + sourceScore + 30
        case .worker:
            return contextScore + toolScore + freeScore + sourceScore + 12
        case .verifier:
            return contextScore + toolScore + freeScore + sourceScore + 18
        }
    }
}

/// Persisted set of explicitly trusted LAN/REST model endpoints. Discovered
/// endpoints are never auto-assigned or sent workspace content until the user
/// marks them trusted (B5). Untrusted endpoints stay visible but unusable.
@MainActor
final class TrustedResearchEndpoints: ObservableObject {
    static let shared = TrustedResearchEndpoints()
    nonisolated private static let key = "BionicMetalTrustedResearchEndpoints"

    @Published private(set) var endpoints: Set<String>
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        endpoints = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func isTrusted(_ baseURL: String) -> Bool {
        endpoints.contains(baseURL)
    }

    func setTrusted(_ baseURL: String, trusted: Bool) {
        if trusted {
            endpoints.insert(baseURL)
        } else {
            endpoints.remove(baseURL)
        }
        defaults.set(Array(endpoints).sorted(), forKey: Self.key)
        objectWillChange.send()
    }

    /// Non-isolated trust query used by headless self-tests and CLI modes.
    nonisolated static func sharedEndpointIsTrusted(_ baseURL: String) -> Bool {
        let stored = UserDefaults.standard
            .stringArray(forKey: key) ?? []
        return stored.contains(baseURL)
    }
}

enum ResearchRole: String, Codable, CaseIterable {
    case lead
    case worker
    case verifier

    var label: String {
        switch self {
        case .lead: return "Lead"
        case .worker: return "Workers"
        case .verifier: return "Verifier"
        }
    }
}

enum ResearchModelSelector {
    static func autoAssign(candidates: [ResearchModelCandidate],
                           paidAllowed: Bool)
        -> (lead: String, worker: String, verifier: String)? {
        let allowed = candidates.filter { paidAllowed || !$0.isPaid }
        guard !allowed.isEmpty else { return nil }
        let lead = allowed.max { $0.ability(for: .lead) < $1.ability(for: .lead) }!
        let workerPool = allowed.filter { $0.id != lead.id }.ifEmpty(allowed)
        let worker = workerPool.max {
            $0.ability(for: .worker) < $1.ability(for: .worker)
        }!
        let verifierPool = allowed.filter {
            $0.id != lead.id && ($0.provider != lead.provider || $0.source != lead.source)
        }.ifEmpty(allowed)
        let verifier = verifierPool.max {
            $0.ability(for: .verifier) < $1.ability(for: .verifier)
        }!
        return (lead.id, worker.id, verifier.id)
    }
}

enum ResearchPaidPolicy {
    static func allows(candidate: ResearchModelCandidate,
                       paidEnabled: Bool, tokenLimit: Int,
                       usedTokens: Int, estimatedInputTokens: Int) -> Bool {
        guard candidate.isPaid else { return true }
        guard paidEnabled, tokenLimit > 0 else { return false }
        return usedTokens + estimatedInputTokens <= tokenLimit
    }
}

extension Array {
    func ifEmpty(_ fallback: [Element]) -> [Element] {
        isEmpty ? fallback : self
    }
}

@MainActor
final class ResearchPaidSettings: ObservableObject {
    static let shared = ResearchPaidSettings()
    private static let key = "BionicMetalResearchPaidEnabled"

    @Published var allowPaidModels: Bool {
        didSet { UserDefaults.standard.set(allowPaidModels, forKey: Self.key) }
    }

    init(defaults: UserDefaults = .standard) {
        allowPaidModels = defaults.bool(forKey: Self.key)
    }
}

enum ResearchScope: String, Codable, CaseIterable, Identifiable {
    case workspace
    case web

    var id: String { rawValue }
    var label: String {
        switch self {
        case .workspace: return "Workspace"
        case .web: return "Web"
        }
    }
}

/// Decision rule for dispatcher on-device-only routing. A run may only be
/// private-only when it has no web scope: web search queries leave this Mac,
/// so claiming on-device-only for a web-scoped run would be false.
enum ResearchPrivacy {
    static func requirePrivate(scopes: [ResearchScope], onDeviceOnly: Bool) -> Bool {
        onDeviceOnly && !scopes.contains(.web)
    }
}

/// Normalizes a dispatcher priority from any UI/argument source onto the two
/// supported values. "high" and "urgent" both map to "high"; everything else
/// falls back to "normal" (the brief's test pins urgent->high).
enum DataMiningDefaults {
    static func normalizedPriority(_ raw: String) -> String {
        raw == "high" || raw == "urgent" ? "high" : "normal"
    }
}

enum ResearchEngine: String, Codable, CaseIterable, Identifiable {
    case native
    case geminiManaged
    case openAIManaged

    var id: String { rawValue }
    var label: String {
        switch self {
        case .native: return "cowcat.ai native"
        case .geminiManaged: return "Gemini Data Mining (managed)"
        case .openAIManaged: return "OpenAI Data Mining (managed)"
        }
    }

    static var available: [ResearchEngine] {
        var engines: [ResearchEngine] = [.native]
        let managedEnabled = (ProcessInfo.processInfo.environment["COWCAT_AI_ENABLE_MANAGED_RESEARCH"]
            ?? ProcessInfo.processInfo.environment["BIONIC_METAL_ENABLE_MANAGED_RESEARCH"]) == "1"
        guard managedEnabled else { return engines }
        guard UserDefaults.standard.bool(forKey: "BionicMetalResearchPaidEnabled") else {
            return engines
        }
        if RouterClient.isAvailable { engines.append(.geminiManaged) }
        if let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"],
           !key.isEmpty { engines.append(.openAIManaged) }
        return engines
    }
}

enum ResearchDepth: String, Codable, CaseIterable, Identifiable {
    case quick
    case standard
    case deep

    var id: String { rawValue }
    var label: String {
        switch self {
        case .quick: return "Quick"
        case .standard: return "Standard"
        case .deep: return "Deep"
        }
    }

    var budget: ResearchBudget {
        switch self {
        case .quick:
            return ResearchBudget(maxWorkers: 2, maxSources: 8, maxQueries: 6,
                                  maxDurationSeconds: 300, maxTokens: 80_000)
        case .standard:
            return ResearchBudget(maxWorkers: 4, maxSources: 24, maxQueries: 16,
                                  maxDurationSeconds: 900, maxTokens: 200_000)
        case .deep:
            return ResearchBudget(maxWorkers: 4, maxSources: 40, maxQueries: 30,
                                  maxDurationSeconds: 1_800, maxTokens: 400_000)
        }
    }
}

struct ResearchBudget: Codable, Equatable {
    var maxWorkers: Int
    var maxSources: Int
    var maxQueries: Int
    var maxDurationSeconds: Int
    var maxTokens: Int

    var duration: TimeInterval { TimeInterval(maxDurationSeconds) }
}

enum ResearchPhase: String, Codable {
    case planning
    case planReady
    case running
    case paused
    case synthesizing
    case auditing
    case completed
    case failed
    case cancelled
}

enum ResearchWorkerState: String, Codable {
    case queued
    case running
    case completed
    case failed
    case skipped
}

struct ResearchSubquestion: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var question: String
    var queries: [String]
}

struct ResearchPlan: Codable, Equatable {
    var subquestions: [ResearchSubquestion]
    var successCriteria: [String]
}

enum ResearchSourceKind: String, Codable {
    case web
    case workspace
}

struct ResearchSource: Codable, Identifiable, Equatable {
    var id: String              // S1, S2, ...
    var kind: ResearchSourceKind
    var title: String
    var location: String        // URL or workspace path
    var excerpt: String
    var retrievedAt: Date
    var contentHash: String
    var trustTier: Int          // 0 primary/official, 1 general, 2 low confidence

    var trustLabel: String {
        switch trustTier {
        case 0: return "primary or official"
        case 1: return "general"
        default: return "low confidence"
        }
    }
}

struct ResearchWorker: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var title: String
    var question: String
    var queries: [String]
    var sourceIDs: [String] = []
    var state: ResearchWorkerState = .queued
    var findings: String = ""
    var error: String?
}

struct ResearchEvent: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var timestamp = Date()
    var phase: ResearchPhase
    var message: String
}

struct ResearchMetrics: Codable, Equatable {
    var estimatedInputTokens = 0
    var estimatedOutputTokens = 0
    var paidInputTokens: Int? = nil
    var paidOutputTokens: Int? = nil
    /// Tokens reserved but not yet spent by in-flight paid calls. Atomic within
    /// the @MainActor store, so parallel workers cannot overshoot the cap (B4).
    var paidReservedTokens: Int = 0
    var searchQueries = 0
    var sourceCount = 0
    var startedAt: Date?
    var finishedAt: Date?

    var estimatedTokens: Int { estimatedInputTokens + estimatedOutputTokens }
    var paidTokens: Int { (paidInputTokens ?? 0) + (paidOutputTokens ?? 0) }
    /// Total budget consumed, including in-flight reservations.
    var paidBudgetUse: Int { paidTokens + paidReservedTokens }
    var duration: TimeInterval {
        guard let startedAt else { return 0 }
        return (finishedAt ?? Date()).timeIntervalSince(startedAt)
    }
}

struct ResearchFollowUp: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var question: String
    var answer: String
    var createdAt = Date()
}

struct ResearchTask: Codable, Identifiable {
    var id = UUID().uuidString
    var question: String
    var createdAt = Date()
    var updatedAt = Date()
    var phase: ResearchPhase = .planning
    var depth: ResearchDepth
    var scopes: [ResearchScope]
    var modelID: String
    var baseURL: String
    var engine: ResearchEngine? = nil
    var reasoning: String? = nil
    var workerCount: Int? = nil
    var paidTokenLimit: Int? = nil
    var approvalTopic: String? = nil
    var routerTaskID: String? = nil
    /// Dispatcher priority ("normal"/"high"). Optional so old persisted tasks
    /// decode; the composer stores the normalized value.
    var priority: String? = nil
    /// True when the run must stay on this device (no web scope). Optional so
    /// synthesized Decodable uses decodeIfPresent: old persisted tasks without
    /// this key (saved before this feature landed) still decode instead of
    /// throwing. nil == false. Never routed web-scoped.
    var privateOnly: Bool? = nil
    var modelCatalog: [ResearchModelCandidate]? = nil
    var leadModelID: String? = nil
    var workerModelID: String? = nil
    var verifierModelID: String? = nil
    var plan: ResearchPlan?
    var workers: [ResearchWorker] = []
    var sources: [ResearchSource] = []
    var events: [ResearchEvent] = []
    var verification: String = ""
    var citationAudit: String = ""
    var report: String = ""
    var followUps: [ResearchFollowUp] = []
    var error: String?
    var budget: ResearchBudget
    var metrics = ResearchMetrics()

    var title: String {
        let cleaned = question.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.count > 70 ? String(cleaned.prefix(70)) + "..." : cleaned
    }

    mutating func addEvent(_ phase: ResearchPhase, _ message: String) {
        self.phase = phase
        events.append(ResearchEvent(phase: phase, message: message))
        if events.count > 800 { events.removeFirst(events.count - 800) }
        updatedAt = Date()
    }
}

struct CitationAuditResult: Equatable {
    var citedIDs: [String]
    var invalidIDs: [String]
    var uncitedLineCount: Int

    var passes: Bool { invalidIDs.isEmpty && uncitedLineCount == 0 }
}

enum ResearchPlanParser {
    static func parse(_ text: String, fallbackQuestion: String,
                      maxWorkers: Int) -> ResearchPlan {
        if let object = jsonObject(from: text),
           let raw = object["subquestions"] as? [[String: Any]] {
            let subquestions: [ResearchSubquestion] = raw.prefix(maxWorkers).compactMap { item in
                guard let question = (item["question"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !question.isEmpty else { return nil }
                let queries = (item["queries"] as? [String])?
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty } ?? []
                return ResearchSubquestion(question: question,
                                           queries: queries.isEmpty ? [question] : queries)
            }
            if !subquestions.isEmpty {
                let criteria = (object["successCriteria"] as? [String]) ?? []
                return ResearchPlan(subquestions: subquestions,
                                    successCriteria: criteria)
            }
        }
        return ResearchPlan(
            subquestions: [ResearchSubquestion(question: fallbackQuestion,
                                               queries: [fallbackQuestion])],
            successCriteria: ["Answer the question with cited evidence",
                              "State material gaps or uncertainty"])
    }

    private static func jsonObject(from text: String) -> [String: Any]? {
        guard let first = text.firstIndex(of: "{"),
              let last = text.lastIndex(of: "}"), first <= last,
              let data = String(text[first...last]).data(using: .utf8) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

enum CitationAuditor {
    static func audit(report: String, sources: [ResearchSource]) -> CitationAuditResult {
        let valid = Set(sources.map(\.id))
        let regex = try! NSRegularExpression(pattern: #"\[(S\d+)\]"#)
        let ns = report as NSString
        let matches = regex.matches(in: report, range: NSRange(location: 0, length: ns.length))
        var cited: [String] = []
        var invalid: [String] = []
        for match in matches where match.numberOfRanges > 1 {
            let id = ns.substring(with: match.range(at: 1))
            if valid.contains(id) {
                if !cited.contains(id) { cited.append(id) }
            } else if !invalid.contains(id) {
                invalid.append(id)
            }
        }

        var uncited = 0
        for line in report.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.count < 40 || text.hasPrefix("#") || text.hasPrefix(">")
                || text.hasPrefix("- [S") || text.hasPrefix("[S") {
                continue
            }
            if text.range(of: #"\[S\d+\]"#, options: .regularExpression) == nil {
                uncited += 1
            }
        }
        return CitationAuditResult(citedIDs: cited, invalidIDs: invalid,
                                   uncitedLineCount: uncited)
    }
}
