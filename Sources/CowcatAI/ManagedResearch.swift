import CryptoKit
import Foundation

enum ManagedResearchError: LocalizedError {
    case disabled
    case missingCredential
    case unsupportedScope
    case provider(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .disabled:
            return "Managed research is disabled. Set COWCAT_AI_ENABLE_MANAGED_RESEARCH=1 (legacy BIONIC_METAL_ENABLE_MANAGED_RESEARCH also accepted) to opt in."
        case .missingCredential:
            return "The managed research provider credential is missing."
        case .unsupportedScope:
            return "Managed research requires web scope and cannot read the local workspace."
        case .provider(let message):
            return message
        case .timedOut:
            return "Managed research exceeded the task time limit."
        }
    }
}

struct ManagedResearchOutput {
    let report: String
    let sources: [ResearchSource]
    let providerID: String
}

private enum ManagedTransport {
    case gemini(RouterClient, String)
    case openAI(URL, [String: String])
}

enum ManagedResearchService {
    /// Called periodically during polling. Throw if a per-project paid limit or
    /// budget has been exceeded so the managed job stops immediately (B4).
    typealias BudgetGuard = () async throws -> Void

    static func run(task: ResearchTask,
                    progress: @escaping (String) async -> Void,
                    budgetGuard: @escaping BudgetGuard) async throws
        -> ManagedResearchOutput {
        guard (ProcessInfo.processInfo.environment["COWCAT_AI_ENABLE_MANAGED_RESEARCH"]
                ?? ProcessInfo.processInfo.environment["BIONIC_METAL_ENABLE_MANAGED_RESEARCH"]) == "1" else {
            throw ManagedResearchError.disabled
        }
        guard task.scopes.contains(.web) else {
            throw ManagedResearchError.unsupportedScope
        }
        let prompt = buildPrompt(task)
        switch task.engine ?? .native {
        case .native:
            throw ManagedResearchError.provider("Use a managed engine for this adapter.")
        case .geminiManaged:
            return try await runGemini(task: task, prompt: prompt, progress: progress,
                                       budgetGuard: budgetGuard)
        case .openAIManaged:
            return try await runOpenAI(task: task, prompt: prompt, progress: progress,
                                       budgetGuard: budgetGuard)
        }
    }

    private static func buildPrompt(_ task: ResearchTask) -> String {
        let plan = task.plan?.subquestions.map { "- \($0.question)" }
            .joined(separator: "\n") ?? "- \(task.question)"
        return """
        Research the following question and produce a detailed, cited report.
        Question: \(task.question)

        Approved research plan:
        \(plan)

        Requirements:
        - Prioritize primary and authoritative sources.
        - Include inline citations with clickable URLs.
        - Identify conflicting evidence and material uncertainty.
        - End with a source list and limitations section.
        """
    }

    private static func runGemini(task: ResearchTask, prompt: String,
                                  progress: @escaping (String) async -> Void,
                                  budgetGuard: BudgetGuard)
        async throws -> ManagedResearchOutput {
        // Enforce the paid budget before spending on a managed job.
        try await budgetGuard()
        guard let router = RouterClient() else {
            throw ManagedResearchError.provider(
                "model-router skill not found; set MODEL_ROUTER_SCRIPT")
        }
        let body: [String: Any] = [
            "input": prompt,
            "agent": "deep-research-preview-04-2026",
            "background": true,
            "agent_config": [
                "type": "deep-research",
                "thinking_summaries": "auto",
                "collaborative_planning": false,
            ],
        ]
        let data = try await router.http(method: "POST",
                                         path: "v1beta/interactions",
                                         body: body)
        guard let created = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = created["id"] as? String else {
            throw ManagedResearchError.provider("Gemini did not return an interaction ID.")
        }
        return try await poll(
            id: id,
            task: task,
            progress: progress,
            transport: .gemini(router, id),
            provider: "Gemini Data Mining",
            budgetGuard: budgetGuard)
    }

    private static func runOpenAI(task: ResearchTask, prompt: String,
                                  progress: @escaping (String) async -> Void,
                                  budgetGuard: BudgetGuard)
        async throws -> ManagedResearchOutput {
        // Enforce the paid budget before spending on a managed job.
        try await budgetGuard()
        guard let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"],
              !key.isEmpty else {
            throw ManagedResearchError.missingCredential
        }
        let model = ProcessInfo.processInfo.environment[
            "COWCAT_AI_OPENAI_RESEARCH_MODEL"]
            ?? ProcessInfo.processInfo.environment["BIONIC_METAL_OPENAI_RESEARCH_MODEL"] ?? "o3-deep-research"
        let body: [String: Any] = [
            "model": model,
            "input": prompt,
            "background": true,
            "reasoning": ["effort": "xhigh"],
            "tools": [["type": "web_search"]],
        ]
        var request = URLRequest(
            url: URL(string: "https://api.openai.com/v1/responses")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTP(response, data: data)
        guard let created = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = created["id"] as? String else {
            throw ManagedResearchError.provider("OpenAI did not return a response ID.")
        }
        return try await poll(
            id: id,
            task: task,
            progress: progress,
            transport: .openAI(URL(string: "https://api.openai.com/v1/responses/\(id)")!,
                               ["Authorization": "Bearer \(key)"]),
            provider: "OpenAI Data Mining",
            budgetGuard: budgetGuard)
    }

    private static func poll(id: String, task: ResearchTask,
                             progress: @escaping (String) async -> Void,
                             transport: ManagedTransport,
                             provider: String,
                             budgetGuard: BudgetGuard) async throws -> ManagedResearchOutput {
        let deadline = Date().addingTimeInterval(min(task.budget.duration, 3_600))
        var lastStatus = ""
        while Date() < deadline {
            // Stop the job as soon as the paid budget or wall-clock limit is hit.
            try Task.checkCancellation()
            try await budgetGuard()
            let data: Data
            switch transport {
            case .gemini(let router, let interactionID):
                data = try await router.http(
                    method: "GET",
                    path: "v1beta/interactions/\(interactionID)",
                    timeout: 30)
            case .openAI(let requestURL, let headers):
                var request = URLRequest(url: requestURL)
                request.timeoutInterval = 30
                for (name, value) in headers {
                    request.setValue(value, forHTTPHeaderField: name)
                }
                let (body, response) = try await URLSession.shared.data(for: request)
                try validateHTTP(response, data: body)
                data = body
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ManagedResearchError.provider("\(provider) returned invalid JSON.")
            }
            let status = (object["status"] as? String) ?? "unknown"
            if status != lastStatus {
                lastStatus = status
                await progress("\(provider): \(status)")
            }
            switch status {
            case "completed", "succeeded":
                let text = extractText(object)
                guard !text.isEmpty else {
                    throw ManagedResearchError.provider("\(provider) returned no report text.")
                }
                return ManagedResearchOutput(
                    report: text, sources: sources(from: text),
                    providerID: id)
            case "failed", "cancelled", "canceled":
                let detail = errorText(object) ?? status
                throw ManagedResearchError.provider("\(provider) \(status): \(detail)")
            default:
                try await Task.sleep(for: .seconds(5))
            }
        }
        throw ManagedResearchError.timedOut
    }

    private static func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let detail = String(decoding: data.prefix(2_000), as: UTF8.self)
            throw ManagedResearchError.provider("Provider HTTP \(http.statusCode): \(detail)")
        }
    }

    private static func extractText(_ object: [String: Any]) -> String {
        if let text = object["output_text"] as? String, !text.isEmpty { return text }
        var fragments: [String] = []
        func walk(_ value: Any) {
            if let dictionary = value as? [String: Any] {
                for (key, child) in dictionary {
                    if key == "text", let text = child as? String, !text.isEmpty {
                        fragments.append(text)
                    } else if key != "thought" {
                        walk(child)
                    }
                }
            } else if let array = value as? [Any] {
                for child in array { walk(child) }
            }
        }
        walk(object)
        return fragments.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func errorText(_ object: [String: Any]) -> String? {
        if let error = object["error"] as? [String: Any],
           let message = error["message"] as? String { return message }
        if let error = object["error"] as? String { return error }
        return nil
    }

    private static func sources(from report: String) -> [ResearchSource] {
        let regex = try! NSRegularExpression(pattern: #"https?://[^\s\)\]<>"]+"#)
        let ns = report as NSString
        var seen = Set<String>()
        var result: [ResearchSource] = []
        for match in regex.matches(in: report,
                                   range: NSRange(location: 0, length: ns.length)) {
            var raw = ns.substring(with: match.range)
            raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
            guard seen.insert(raw).inserted, let url = URL(string: raw) else { continue }
            let host = url.host ?? "source"
            result.append(ResearchSource(
                id: "S\(result.count + 1)", kind: .web, title: host,
                location: raw, excerpt: "Cited by managed research provider.",
                retrievedAt: Date(),
                contentHash: SHA256.hash(data: Data(raw.utf8))
                    .map { String(format: "%02x", $0) }.joined(),
                trustTier: 1))
            if result.count >= 40 { break }
        }
        return result
    }
}
