import Foundation

/// Shared provider wire contracts, loaded from `Dispatcher/provider_contracts.json`
/// (bundled with the app, or read from the checkout during development) with an
/// embedded fallback identical to `Dispatcher/router.py`'s embedded copy. A
/// selftest asserts the on-disk JSON and the embedded defaults agree, so Python
/// and Swift cannot drift on a provider quirk.
///
/// Quirks live here instead of being re-implemented at each call site:
///   * which stop reasons mean the output ceiling cut the reply;
///   * which endpoints reply to `max_tokens` with a bare 400 and need
///     `max_completion_tokens`;
///   * which providers accept `chat_template_kwargs` (Python-only today);
///   * where OpenAI-compatible streaming accepts `stream_options` and
///     `reasoning_effort`, plus Copilot's catalog capability fallback.
enum ProviderContracts {
    struct CopilotMaxCompletionTokens: Decodable, Equatable {
        let contains: [String]
        let barePrefixes: [String]

        enum CodingKeys: String, CodingKey {
            case contains
            case barePrefixes = "bare_prefixes"
        }
    }

    struct CopilotReasoningEffort: Decodable, Equatable {
        let catalogCapability: Bool
        let fallbackBarePrefixes: [String]
        let fallbackContains: [String]

        enum CodingKeys: String, CodingKey {
            case catalogCapability = "catalog_capability"
            case fallbackBarePrefixes = "fallback_bare_prefixes"
            case fallbackContains = "fallback_contains"
        }
    }

    struct CopilotChatStream: Decodable, Equatable {
        let streamOptions: Bool
        let reasoningEffort: CopilotReasoningEffort

        enum CodingKeys: String, CodingKey {
            case streamOptions = "stream_options"
            case reasoningEffort = "reasoning_effort"
        }
    }

    struct Copilot: Decodable, Equatable {
        let maxCompletionTokens: CopilotMaxCompletionTokens
        let chatStream: CopilotChatStream

        enum CodingKeys: String, CodingKey {
            case maxCompletionTokens = "max_completion_tokens"
            case chatStream = "chat_stream"
        }
    }

    struct OpenNet: Decodable, Equatable {
        let maxCompletionTokensEndpoints: [String]
        let toolFeatureKeys: [String]
        let jsonFeatureKeys: [String]

        enum CodingKeys: String, CodingKey {
            case maxCompletionTokensEndpoints = "max_completion_tokens_endpoints"
            case toolFeatureKeys = "tool_feature_keys"
            case jsonFeatureKeys = "json_feature_keys"
        }
    }

    struct LMStudioChatStream: Decodable, Equatable {
        let streamOptions: Bool
        let reasoningEffort: Bool

        enum CodingKeys: String, CodingKey {
            case streamOptions = "stream_options"
            case reasoningEffort = "reasoning_effort"
        }
    }

    struct LMStudio: Decodable, Equatable {
        let chatStream: LMStudioChatStream

        enum CodingKeys: String, CodingKey {
            case chatStream = "chat_stream"
        }
    }

    struct Contract: Decodable, Equatable {
        let schema: Int
        let truncatedFinishReasons: [String]
        let thinkingKwargsProviders: [String]
        let openNet: OpenNet
        let copilot: Copilot
        let lmstudio: LMStudio

        enum CodingKeys: String, CodingKey {
            case schema
            case truncatedFinishReasons = "truncated_finish_reasons"
            case thinkingKwargsProviders = "thinking_kwargs_providers"
            case openNet = "open_net"
            case copilot
            case lmstudio
        }
    }

    /// Mirrors `_EMBEDDED_PROVIDER_CONTRACTS` in `Dispatcher/router.py`.
    static let embedded = Contract(
        schema: 1,
        truncatedFinishReasons: [
            "length", "max_tokens", "max_output_tokens", "max_token",
            "max_tokens_reached", "token_limit",
        ],
        thinkingKwargsProviders: ["lmstudio-local", "lmstudio-cloud", "llamaswap"],
        openNet: OpenNet(
            maxCompletionTokensEndpoints: ["groq", "cerebras"],
            toolFeatureKeys: ["tools", "tool_choice", "function_calling", "tool_calling"],
            jsonFeatureKeys: [
                "json_mode", "structured_outputs", "structured_output", "response_format",
            ]),
        copilot: Copilot(
            maxCompletionTokens: CopilotMaxCompletionTokens(
                contains: ["gpt"],
                barePrefixes: ["o1", "o3", "o4"]),
            chatStream: CopilotChatStream(
                streamOptions: true,
                reasoningEffort: CopilotReasoningEffort(
                    catalogCapability: true,
                    fallbackBarePrefixes: ["o1", "o3", "o4", "codex"],
                    fallbackContains: ["gpt-5", "gpt-6"]))),
        lmstudio: LMStudio(
            chatStream: LMStudioChatStream(streamOptions: true,
                                           reasoningEffort: true)))

    /// Contract from `Dispatcher/provider_contracts.json` when readable,
    /// otherwise the embedded copy.
    static let active: Contract = loadOnDisk() ?? embedded

    /// Candidate paths for the shared contract file, in priority order:
    /// the dispatcher script's directory (explicit override), the app bundle,
    /// then the checkout the tests run from.
    static func contractURLs(environment: [String: String] = ProcessInfo.processInfo.environment,
                             bundle: Bundle = .main) -> [URL] {
        var urls: [URL] = []
        if let script = environment["MODEL_ROUTER_SCRIPT"], !script.isEmpty {
            urls.append(URL(fileURLWithPath: script).deletingLastPathComponent()
                .appendingPathComponent("provider_contracts.json"))
        }
        if let resources = bundle.resourceURL {
            urls.append(resources.appendingPathComponent("Dispatcher/provider_contracts.json"))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        urls.append(cwd.appendingPathComponent("Dispatcher/provider_contracts.json"))
        urls.append(cwd.appendingPathComponent("../Dispatcher/provider_contracts.json"))
        return urls
    }

    static func loadOnDisk(environment: [String: String] = ProcessInfo.processInfo.environment,
                           bundle: Bundle = .main) -> Contract? {
        for url in contractURLs(environment: environment, bundle: bundle)
        where FileManager.default.isReadableFile(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let contract = try? JSONDecoder().decode(Contract.self, from: data) else {
                continue
            }
            return contract
        }
        return nil
    }

    static func isTruncatedFinish(_ reason: String?) -> Bool {
        let normalized = (reason ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return active.truncatedFinishReasons.contains(normalized)
    }

    /// Copilot's GPT/reasoning ids reject `max_tokens` with a bare 400 and
    /// require `max_completion_tokens`; LM Studio and non-GPT Copilot ids keep
    /// `max_tokens`.
    static func usesMaxCompletionTokens(model: String, isCopilot: Bool) -> Bool {
        guard isCopilot else { return false }
        let low = model.lowercased()
        if active.copilot.maxCompletionTokens.contains.contains(where: {
            low.contains($0.lowercased())
        }) {
            return true
        }
        let bare = low.split(separator: "/").last.map(String.init) ?? low
        return active.copilot.maxCompletionTokens.barePrefixes.contains {
            bare.hasPrefix($0.lowercased())
        }
    }

    /// Whether OpenAI-compatible streaming for this endpoint class accepts
    /// `stream_options: {include_usage: true}`.
    static func supportsStreamOptions(isCopilot: Bool) -> Bool {
        isCopilot ? active.copilot.chatStream.streamOptions
                  : active.lmstudio.chatStream.streamOptions
    }

    /// Whether `reasoning_effort` may be attached to a chat request.
    ///
    /// - LM Studio accepts it (and ignores it for non-reasoning models).
    /// - Copilot only accepts it for reasoning models. The catalog publishes
    ///   `supports.reasoning_effort`; when that capability is known it wins,
    ///   otherwise the model-id fallback in the shared contract decides. Sending
    ///   it to a non-reasoning Copilot model (e.g. gpt-4o-mini) is a 400.
    static func supportsReasoningEffort(model: String, isCopilot: Bool,
                                        catalogCapability: Bool?) -> Bool {
        if !isCopilot { return active.lmstudio.chatStream.reasoningEffort }
        let contract = active.copilot.chatStream.reasoningEffort
        if contract.catalogCapability, let catalogCapability {
            return catalogCapability
        }
        let low = model.lowercased()
        let bare = low.split(separator: "/").last.map(String.init) ?? low
        if contract.fallbackBarePrefixes.contains(where: {
            bare.hasPrefix($0.lowercased())
        }) {
            return true
        }
        return contract.fallbackContains.contains { low.contains($0.lowercased()) }
    }
}
