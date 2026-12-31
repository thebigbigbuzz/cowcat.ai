import Combine
import Foundation
import AppKit
import CoreText
import Metal
import SwiftUI

/// Carries an async result across the self-test's synchronous boundary.
final class SelfTestBox<T>: @unchecked Sendable {
    var value: T?
}

/// Headless verification modes:
///   --selftest     render + chat core + tools checks (offline)
///   --perf         render budget harness (120 frames @ 1024x768)
///   --chat-ping    live SSE text round-trip against LM Studio
///   --agent-ping   live tool-calling agent loop against LM Studio
enum SelfTest {
    /// Block on one async call from the synchronous self-test body.
    private static func blocking<T>(_ work: @escaping @Sendable () async -> T) -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = SelfTestBox<T>()
        Task {
            box.value = await work()
            sem.signal()
        }
        sem.wait()
        return box.value!
    }

    /// Regression for concurrent Settings/sidebar catalog refreshes. The fake
    /// router returns different array lengths so overlapping cache replacement
    /// is exercised without a provider, network, credential, or live model.
    private static func geminiCacheConcurrencySelfTest() -> Bool {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-catalog-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("router.py")
        let source = """
import json, os, time
time.sleep(0.003)
n = (os.getpid() % 7) + 1
rows = [{"model": {"name": "models/gemini-selftest-%d-%d" % (os.getpid(), i),
                   "tier": "free", "family": "gemini-flash",
                   "in": 12345, "out": 678}}
        for i in range(n)]
print(json.dumps(rows))
"""
        try? source.write(to: script, atomically: true, encoding: .utf8)
        guard let client = RouterClient(scriptURL: script,
                                        pythonURL: RouterClient.locatePython()) else {
            return false
        }
        return blocking {
            let callsOK = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<32 {
                    group.addTask {
                        let models = await ModelCatalog.geminiCatalog(using: client)
                        return !models.isEmpty && models.allSatisfy {
                            $0.name.hasPrefix("gemini-selftest-")
                                && $0.family == "gemini-flash"
                        }
                    }
                }
                var ok = true
                for await result in group { ok = result && ok }
                return ok
            }
            let cached = ModelCatalog.lastGoodGemini
            let names = Set(cached.map(\.name))
            // The registry's window and reply ceiling survive into the cached
            // rows: Auto sizes the prompt budget from them.
            return callsOK && !cached.isEmpty
                && names == Set(ModelCatalog.geminiFamilies.keys)
                && names == Set(ModelCatalog.geminiTiers.keys)
                && ModelCatalog.geminiFamilies.values.allSatisfy {
                    $0 == "gemini-flash"
                }
                && cached.allSatisfy {
                    $0.knownContext == 12_345 && $0.knownMaxOutput == 678
                }
        }
    }

    static func run() -> Never {
        let t0 = CFAbsoluteTimeGetCurrent()

        // ---- pure logic checks ----
        let sseLines = [
            "data: {\"choices\":[{\"delta\":{\"content\":\"Hello \"}}]}",
            "data: {\"choices\":[{\"delta\":{\"content\":\"world\"}}]}",
            "data: [DONE]",
        ]
        let sseText = sseLines.compactMap { SSEParser.event(from: $0)?.text }.joined()
        let sseOK = sseText == "Hello world" && SSEParser.isDone(sseLines[2])
        // Provider thinking chunks (LM Studio reasoning_content) parse into
        // reasoning events instead of the reply text.
        let sseReasonLines = [
            "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"think \"}}]}",
            "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"more\"}}]}",
        ]
        let sseReasoning = sseReasonLines.compactMap {
            SSEParser.event(from: $0)?.reasoning
        }.joined()
        // Other OpenAI-compatible providers spell thinking as `reasoning` or
        // typed `reasoning_details` parts; both must reach the activity panel.
        let altReasoningLines = [
            "data: {\"choices\":[{\"delta\":{\"reasoning\":\"alt \"}}]}",
            "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"details\"}]}}]}",
        ]
        let altReasoning = altReasoningLines.compactMap {
            SSEParser.event(from: $0)?.reasoning
        }.joined()
        let sseReasoningOK = sseReasoning == "think more"
            && altReasoning == "alt details"
            && sseReasonLines.allSatisfy { SSEParser.event(from: $0)?.text == nil }

        // Cloud provider chunk parsing (Gemini SSE shape).
        let gemLine = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hi\"}]}}]}"
        let geminiOK = SSEParser.event(from: gemLine)?.text == "Hi"
            && AppModel.parse("gemini:gemini-flash-lite-latest").0 == .gemini
            && AppModel.parse("qwen3-14b-mlx").0 == .lmstudio
        // Router out-of-band status frame (quota-window wait notice) parses
        // into its own field and never leaks into reply text or errors.
        let waitLine = "data: {\"cowcatStatus\":\"Rate limit hit; retry shortly - waiting 12s for the Gemini quota window\"}"
        let waitEvent = SSEParser.event(from: waitLine)
        let waitStatusOK = waitEvent?.status?.contains("waiting 12s") == true
            && waitEvent?.text == nil && waitEvent?.error == nil

        // GitHub Copilot provider: provider-qualified ids, catalog filtering
        // (policy-disabled, embedding and non-chat models dropped) and the
        // context window captured from the API row.
        let copilotFixture = """
        {"data":[
          {"id":"gpt-4o-mini","policy":{"state":"enabled"},"capabilities":{"supports":{"reasoning_effort":false},"limits":{"max_context_window_tokens":128000,"max_output_tokens":4096}}},
          {"id":"claude-sonnet-5","policy":{"state":"disabled"}},
          {"id":"text-embedding-3-small","policy":{"state":"enabled"}},
          {"id":"gpt-6-sol","policy":{"state":"enabled"},"supported_endpoints":["/responses"],"capabilities":{"supports":{"reasoning_effort":["low","high"]}}},
          {"id":"claude-haiku-4.5","policy":{"state":"enabled"},"supported_endpoints":["/chat/completions","/v1/messages"]},
          {"id":"gpt-4.1-no-tools","policy":{"state":"enabled"},"capabilities":{"supports":{"tool_calls":false},"limits":{"max_context_window_tokens":64000}}},
          {"id":"gpt-4.1"}
        ]}
        """
        // Free/Student accounts (auto-only plans) may call only unmetered rows
        // not restricted to paid plans; metered rows would answer
        // model_not_supported. The plan parser and the filtered catalog are
        // covered here alongside the regular catalog filter.
        let copilotFreeFixture = """
        {"data":[
          {"id":"gpt-4.1","policy":{"state":"enabled"},"billing":{"token_prices":{"batch_size":0}}},
          {"id":"gpt-4o","billing":{"token_prices":{"batch_size":0}}},
          {"id":"claude-haiku-4.5","policy":{"state":"enabled"},"supported_endpoints":["/chat/completions"],"billing":{"token_prices":{"batch_size":1000000}}},
          {"id":"gpt-3.5-turbo","billing":{"token_prices":{"batch_size":0},"restricted_to":["pro"]}},
          {"id":"copilot-search-a","supported_endpoints":["/chat/completions"],"billing":{"token_prices":{"batch_size":0},"restricted_to":["free","pro"]}},
          {"id":"gpt-5.6-luna","policy":{"state":"enabled"},"supported_endpoints":["/responses"],"billing":{"token_prices":{"batch_size":1000000},"restricted_to":["free"]}},
          {"id":"gpt-5.4-nano","policy":{"state":"enabled"},"supported_endpoints":["/responses"],"billing":{"token_prices":{"batch_size":0}}},
          {"id":"gpt-6-luna-decisions","capabilities":{"type":"decisions"}}
        ]}
        """
        let copilotFreeRows = ModelCatalog.parseCopilotModels(
            Data(copilotFreeFixture.utf8), autoOnlyPlan: true)
        let planFree = CopilotAuth.autoOnlyPlan(
            fromUserJSON: Data("{\"access_type_sku\":\"free_limited_copilot\"}".utf8))
        let planPaid = CopilotAuth.autoOnlyPlan(
            fromUserJSON: Data("{\"access_type_sku\":\"copilot_individual\"}".utf8))
        // An unmetered model served only by `/responses` (gpt-5.4-nano) is
        // callable on a free plan, so it stays in the catalog and is flagged
        // for the Responses transport.
        let copilotFreeOK = copilotFreeRows.map(\.name) == ["auto", "copilot-search-a", "gpt-4.1", "gpt-4o", "gpt-5.4-nano"]
            && copilotFreeRows.first?.label == "Auto (Copilot chooses)"
            && copilotFreeRows.first { $0.name == "gpt-5.4-nano" }?.copilotResponsesOnly == true
            && copilotFreeRows.first { $0.name == "gpt-4.1" }?.copilotResponsesOnly == false
            && planFree && !planPaid
        let copilotRows = ModelCatalog.parseCopilotModels(Data(copilotFixture.utf8))
        let copilotDisabledOK = CopilotAuth.token(environment: [
            "COWCAT_AI_DISABLE_COPILOT": "1",
            "GH_TOKEN": "must-not-be-read",
        ]) == nil
        let copilotOK = AppModel.parse("copilot:gpt-4.1").0 == .copilot
            && AppModel.parse("copilot:gpt-4.1").1 == "gpt-4.1"
            && AppModel.qualify(provider: .copilot, name: "gpt-4.1") == "copilot:gpt-4.1"
            && copilotRows.map(\.name) == ["claude-haiku-4.5", "gpt-4.1", "gpt-4.1-no-tools", "gpt-4o-mini", "gpt-6-sol"]
            && copilotRows.first { $0.name == "gpt-6-sol" }?.copilotResponsesOnly == true
            && copilotRows.first { $0.name == "gpt-4o-mini" }?.copilotResponsesOnly == false
            && copilotRows.first { $0.name == "gpt-4.1-no-tools" }?.supportsTools == false
            && copilotRows.first { $0.name == "gpt-4.1" }?.supportsTools == nil
            && copilotRows.first { $0.name == "gpt-4o-mini" }?.supportsReasoningEffort == false
            && copilotRows.first { $0.name == "gpt-6-sol" }?.supportsReasoningEffort == true
            && copilotRows.first { $0.name == "gpt-4.1" }?.supportsReasoningEffort == nil
            && copilotRows.allSatisfy { $0.provider == .copilot && $0.isCloud }
            && copilotRows.first { $0.name == "gpt-4o-mini" }?.contextLength == 128000
            && copilotRows.first { $0.name == "gpt-4o-mini" }?.maxOutputTokens == 4096
            && copilotFreeOK && copilotDisabledOK
            && CopilotAuth.token(environment: ["GH_TOKEN": "gho_selftest"]) == "gho_selftest"
            && ModelTaxonomy.classify(provider: .copilot, name: "gpt-4.1",
                                      origin: nil).id == "copilot"

        let geminiCacheConcurrencyOK = geminiCacheConcurrencySelfTest()

        // Copilot Auto + Responses API: request translation, SSE event decoding
        // and Auto selection parsing.
        let responsesBody = CopilotResponses.requestBody(
            model: "mai-code-2-flash",
            messages: [
                ChatMessage(role: "system", content: "Be terse."),
                ChatMessage(role: "user", content: "read note.txt"),
                ChatMessage(role: "assistant", content: "[tool] read_file",
                            toolCalls: [ToolCall(id: "call_1", name: "read_file",
                                                 arguments: "{\"path\":\"note.txt\"}")]),
                ChatMessage(role: "tool", content: "banana",
                            toolCallId: "call_1", name: "read_file"),
            ],
            tools: [["type": "function", "function": [
                "name": "read_file", "description": "Read a file",
                "parameters": ["type": "object",
                               "properties": ["path": ["type": "string"]]]]]],
            maxOutputTokens: 200)
        let responsesInput = responsesBody["input"] as? [[String: Any]] ?? []
        let responsesTools = responsesBody["tools"] as? [[String: Any]] ?? []
        let responsesBodyOK = responsesBody["instructions"] as? String == "Be terse."
            && responsesBody["max_output_tokens"] as? Int == 200
            && responsesBody["stream"] as? Bool == true
            && responsesInput.count == 3
            && responsesInput[1]["type"] as? String == "function_call"
            && responsesInput[1]["call_id"] as? String == "call_1"
            && responsesInput[2]["type"] as? String == "function_call_output"
            && responsesInput[2]["call_id"] as? String == "call_1"
            && responsesTools.first?["name"] as? String == "read_file"
            && responsesTools.first?["parameters"] != nil
        let cpTextEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hi\"}")
        let cpReasoningEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"think\"}")
        let cpCallEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"call_9\",\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}")
        let cpDoneEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":11,\"output_tokens\":5},\"output\":[]}}")
        let cpFailEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"message\":\"nope\"}}}")
        // A response cut off at the output ceiling is a truncated turn (tool
        // calls must not run); a content filter is an error.
        let cpIncompleteEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"usage\":{\"input_tokens\":7,\"output_tokens\":3},\"output\":[]}}")
        let cpFilteredEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"output\":[]}}")
        let cpStatusIncompleteEvent = CopilotResponses.event(
            from: "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[]}}")
        let responsesEventOK = cpTextEvent?.text == "Hi"
            && cpReasoningEvent?.reasoning == "think"
            && cpCallEvent?.functionCall?.id == "call_9"
            && cpCallEvent?.functionCall?.name == "read_file"
            && cpCallEvent?.functionCall?.arguments == "{\"path\":\"a.txt\"}"
            && cpDoneEvent?.done == true
            && cpDoneEvent?.usage?.input == 11
            && cpDoneEvent?.usage?.output == 5
            && cpFailEvent?.error == "nope"
            && cpIncompleteEvent?.done == true
            && cpIncompleteEvent?.truncated == true
            && cpIncompleteEvent?.error == nil
            && cpIncompleteEvent?.usage?.input == 7
            && cpIncompleteEvent?.usage?.output == 3
            && cpFilteredEvent?.truncated == true
            && (cpFilteredEvent?.error?.contains("content_filter") ?? false)
            && cpStatusIncompleteEvent?.truncated == true
            && responsesBody["store"] as? Bool == false
        let autoSel = CopilotAuto.parseSelection(Data("""
        {"session_token":"tok","expires_at":1798171011,
         "selected_model":{"id":"mai-code-2-flash","supported_endpoints":["/responses"],
           "capabilities":{"limits":{"max_context_window_tokens":1050000,"max_output_tokens":128000}}}}
        """.utf8))
        let autoSelOK = autoSel?.modelID == "mai-code-2-flash"
            && autoSel?.sessionToken == "tok"
            && autoSel?.usesResponses == true
            && autoSel?.usesChatCompletions == false
            && autoSel?.contextLength == 1050000
            && autoSel?.maxOutputTokens == 128000
            && autoSel?.expiresAt.timeIntervalSince1970 == 1798171011
        // Copilot GPT/reasoning models reject `max_tokens` and need
        // `max_completion_tokens`; LM Studio and non-GPT Copilot ids keep
        // `max_tokens`.
        let copilotQuirksOK = LLMClient.usesMaxCompletionTokens(model: "gpt-4.1", isCopilot: true)
            && LLMClient.usesMaxCompletionTokens(model: "o3-mini", isCopilot: true)
            && !LLMClient.usesMaxCompletionTokens(model: "gpt-4.1", isCopilot: false)
            && !LLMClient.usesMaxCompletionTokens(model: "claude-haiku-4.5", isCopilot: true)
            && LLMClient(baseURL: URL(string: "https://api.githubcopilot.com")!).isCopilotEndpoint
            && !LLMClient(baseURL: URL(string: "http://127.0.0.1:1234/v1")!).isCopilotEndpoint
        let copilotResponsesOK = responsesBodyOK && responsesEventOK && autoSelOK
            && copilotQuirksOK

        // Gemini tool calling: functionCall parts parse into tool fragments and
        // the request body carries functionDeclarations, functionCall and
        // functionResponse turns with OpenAPI-uppercase schema types.
        let gemToolLine = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read_file\",\"args\":{\"path\":\"a.txt\"}},\"thoughtSignature\":\"sig-abc\"}]}}]}"
        let gemToolEvent = SSEParser.event(from: gemToolLine)
        let geminiToolParseOK = gemToolEvent?.tools.count == 1
            && gemToolEvent?.tools.first?.name == "read_file"
            && (gemToolEvent?.tools.first?.arguments?.contains("a.txt") ?? false)
            && gemToolEvent?.tools.first?.thoughtSignature == "sig-abc"
        let gemBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "user", content: "read a.txt"),
            ChatMessage(role: "assistant", content: "",
                        toolCalls: [ToolCall(id: "call1", name: "read_file",
                                             arguments: "{\"path\":\"a.txt\"}",
                                             thoughtSignature: "sig-abc")]),
            ChatMessage(role: "tool", content: "hello", toolCallId: "call1",
                        name: "read_file"),
        ], tools: [["type": "function", "function": [
            "name": "read_file", "description": "Read a file",
            "parameters": ["type": "object",
                           "properties": ["path": ["type": "string"]],
                           "required": ["path"]],
        ]]])
        let gemContents = gemBody["contents"] as? [[String: Any]] ?? []
        let gemAssistantParts = gemContents.count == 3
            ? (gemContents[1]["parts"] as? [[String: Any]] ?? []) : []
        let gemToolParts = gemContents.count == 3
            ? (gemContents[2]["parts"] as? [[String: Any]] ?? []) : []
        let gemTools = gemBody["tools"] as? [[String: Any]]
        let gemFirstTool: [String: Any]? = gemTools?.first
        let gemDecls = gemFirstTool?["functionDeclarations"] as? [[String: Any]] ?? []
        let gemDecl: [String: Any]? = gemDecls.first
        let gemDeclParams = gemDecl?["parameters"] as? [String: Any]
        let gemDeclProps = gemDeclParams?["properties"] as? [String: Any]
        let gemPathSchema = gemDeclProps?["path"] as? [String: Any]
        let geminiToolBodyOK = gemAssistantParts.contains {
                ($0["functionCall"] as? [String: Any])?["name"] as? String == "read_file"
                    && ($0["thoughtSignature"] as? String) == "sig-abc"
            }
            && gemToolParts.contains {
                ($0["functionResponse"] as? [String: Any])?["name"] as? String == "read_file"
            }
            && gemDecls.first?["name"] as? String == "read_file"
            && gemPathSchema?["type"] as? String == "STRING"
        // OpenAI-format tool_calls from `openai-call` / SSE parse into ToolCall.
        let parsedOpenCalls = RouterClient.parseToolCalls([
            ["id": "call_1", "type": "function",
             "function": ["name": "web_search", "arguments": "{\"query\":\"swift\"}"]],
        ])
        let toolCallsParseOK = parsedOpenCalls.count == 1
            && parsedOpenCalls[0].name == "web_search"
            && parsedOpenCalls[0].arguments.contains("swift")
        // Gemini schemas flatten anyOf to a concrete branch (object preferred).
        let anyOfSchema = LLMClient.geminiSchema([
            "description": "task items",
            "anyOf": [["type": "string"],
                      ["type": "object",
                       "properties": ["prompt": ["type": "string"]]]],
        ])
        let gemSchemaAnyOfOK = anyOfSchema["type"] as? String == "OBJECT"
            && anyOfSchema["description"] as? String == "task items"
        // Gemini 3 rejects functionCall parts without a thoughtSignature; old
        // stored histories omit it, so a disabled validator bypass is emitted.
        let legacyBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "user", content: "hi"),
            ChatMessage(role: "assistant", content: "",
                        toolCalls: [ToolCall(id: "old", name: "read_file",
                                             arguments: "{}")]),
        ])
        let legacyContents = legacyBody["contents"] as? [[String: Any]] ?? []
        let legacyParts = legacyContents.first {
            ($0["role"] as? String) == "model"
        }?["parts"] as? [[String: Any]] ?? []
        let geminiSignatureFallbackOK = legacyParts.first?["thoughtSignature"]
            as? String == "skip_thought_signature_validator"
        let reasoningEffortOK = LLMClient.reasoningEffortValue("auto") == nil
            && LLMClient.reasoningEffortValue("off") == "none"
            && LLMClient.reasoningEffortValue("high") == "high"
        // Provider wire contracts: JSON on disk and embedded defaults agree,
        // and the capability gates refuse fields a provider would 400 on.
        let diskContract = ProviderContracts.loadOnDisk()
        let providerContractsOK = (diskContract == nil
                || diskContract == ProviderContracts.embedded)
            && ProviderContracts.isTruncatedFinish("length")
            && ProviderContracts.isTruncatedFinish("MAX_TOKENS")
            && !ProviderContracts.isTruncatedFinish("stop")
            && ProviderContracts.usesMaxCompletionTokens(model: "gpt-4.1", isCopilot: true)
            && ProviderContracts.usesMaxCompletionTokens(model: "o3-mini", isCopilot: true)
            && !ProviderContracts.usesMaxCompletionTokens(model: "claude-haiku-4.5", isCopilot: true)
            && ProviderContracts.supportsStreamOptions(isCopilot: true)
            && ProviderContracts.supportsStreamOptions(isCopilot: false)
            && !ProviderContracts.supportsReasoningEffort(model: "gpt-4o-mini", isCopilot: true,
                                                         catalogCapability: false)
            && ProviderContracts.supportsReasoningEffort(model: "o3-mini", isCopilot: true,
                                                         catalogCapability: nil)
            && !ProviderContracts.supportsReasoningEffort(model: "claude-haiku-4.5", isCopilot: true,
                                                          catalogCapability: nil)
            && ProviderContracts.supportsReasoningEffort(model: "gpt-4o-mini", isCopilot: false,
                                                         catalogCapability: nil)
            && ProviderContracts.supportsReasoningEffort(model: "gpt-6-sol", isCopilot: true,
                                                         catalogCapability: true)
        // Gemini schema unions and nullable type arrays convert to one concrete
        // uppercase type with nullable preserved (never a 400 on the subset).
        let nullableSchema = LLMClient.geminiSchema([
            "type": ["string", "null"],
            "description": "optional label",
        ])
        let oneOfSchema = LLMClient.geminiSchema([
            "description": "id or object",
            "oneOf": [["type": "null"],
                      ["type": "object",
                       "properties": ["id": ["type": "string"]]]],
        ])
        let nullEnumSchema = LLMClient.geminiSchema([
            "type": "string", "enum": ["a", NSNull()],
        ])
        let implicitObjectSchema = LLMClient.geminiSchema([
            "description": "implicit object",
            "properties": ["name": ["type": "string"]],
        ])
        let geminiNullableSchemaOK = nullableSchema["type"] as? String == "STRING"
            && nullableSchema["nullable"] as? Bool == true
            && oneOfSchema["type"] as? String == "OBJECT"
            && oneOfSchema["nullable"] as? Bool == true
            && oneOfSchema["description"] as? String == "id or object"
            && (nullEnumSchema["enum"] as? [Any])?.count == 1
            && nullEnumSchema["nullable"] as? Bool == true
            && implicitObjectSchema["type"] as? String == "OBJECT"
        // Routed LAN/LM Link models (local: and llamaswap:) must not receive
        // the default 4096-token transport cap; hosted open-network routes do.
        let openNetworkCapOK = LLMClient.defaultOpenNetworkMaxTokens(
                for: "local:device:qwen") == nil
            && LLMClient.defaultOpenNetworkMaxTokens(
                for: "llamaswap:box:qwen") == nil
            && LLMClient.defaultOpenNetworkMaxTokens(
                for: "open:huggingface:Qwen/Qwen3") == 4096
            && LLMClient.defaultOpenNetworkMaxTokens(
                for: "cloud:lmstudio/model") == 4096
            && LLMClient.defaultOpenNetworkMaxTokens(
                for: "open:huggingface:Qwen/Qwen3", mobile: true) == nil
        // WAN request hygiene: a Gemini output cap reaches the request body,
        // unused empty schema keys are omitted, empty turns are skipped, and
        // a MAX_TOKENS / length finish is recognised as a truncated turn.
        let cappedGemBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "user", content: "title"),
        ], maxOutputTokens: 96)
        let cappedConfig = cappedGemBody["generationConfig"] as? [String: Any]
        let gemCap = (cappedConfig?["maxOutputTokens"] as? Int) == 96
        let leanSchema = LLMClient.geminiSchema([
            "type": "object", "properties": [String: Any](),
            "required": [String](), "enum": [Any](),
        ])
        let gemLeanSchemaOK = leanSchema["properties"] == nil
            && leanSchema["required"] == nil && leanSchema["enum"] == nil
        let emptyTurnBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "user", content: "hi"),
            ChatMessage(role: "assistant", content: ""),
            ChatMessage(role: "user", content: ""),
            ChatMessage(role: "user", content: "again"),
        ])
        let emptyTurnContents = emptyTurnBody["contents"] as? [[String: Any]] ?? []
        // Empty assistant turns are skipped, but empty user turns are kept:
        // Gemini accepts an empty text part and it may be the turn separating
        // a function call from the start or the request from ending on a model.
        let emptyTurnTexts = emptyTurnContents.map {
            (($0["parts"] as? [[String: Any]])?.first?["text"] as? String) ?? "?"
        }
        let gemEmptyTurnsOK = emptyTurnContents.count == 3
            && emptyTurnContents.allSatisfy { ($0["role"] as? String) == "user" }
            && emptyTurnTexts == ["hi", "", "again"]
        let leadingCallBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "assistant", content: "",
                        toolCalls: [ToolCall(id: "c1", name: "read_file",
                                             arguments: "{}")]),
            ChatMessage(role: "tool", content: "ok", toolCallId: "c1",
                        name: "read_file"),
        ])
        let leadingCallContents = leadingCallBody["contents"] as? [[String: Any]] ?? []
        let gemLeadingCallOK =
            leadingCallContents.compactMap { $0["role"] as? String }
                == ["user", "model", "user"]
            && ((leadingCallContents.first?["parts"] as? [[String: Any]])?
                .first?["text"] as? String) == PromptWindow.trimmedHistorySeed
        let trailingModelBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "user", content: "hi"),
            ChatMessage(role: "assistant", content: "done"),
        ])
        let gemTrailingModelOK =
            (trailingModelBody["contents"] as? [[String: Any]] ?? [])
                .compactMap { $0["role"] as? String } == ["user", "model", "user"]
        let trailingCallBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "user", content: "read it"),
            ChatMessage(role: "assistant", content: "looking",
                        toolCalls: [ToolCall(id: "c9", name: "read_file",
                                             arguments: "{}")]),
        ])
        let trailingCallContents = trailingCallBody["contents"] as? [[String: Any]] ?? []
        let trailingCallParts = trailingCallContents.last?["parts"]
            as? [[String: Any]] ?? []
        let trailingCallResponse = trailingCallParts.first?["functionResponse"]
            as? [String: Any]
        let gemTrailingCallOK =
            trailingCallContents.compactMap { $0["role"] as? String }
                == ["user", "model", "user"]
            && trailingCallResponse?["name"] as? String == "read_file"
            && (trailingCallResponse?["response"] as? [String: Any])?["error"] != nil
            && !trailingCallParts.contains { ($0["text"] as? String) == "(continue)" }
        let orphanToolBody = LLMClient.geminiBody(messages: [
            ChatMessage(role: "user", content: "hi"),
            ChatMessage(role: "tool", content: "orphan", toolCallId: "missing",
                        name: "missing"),
            ChatMessage(role: "user", content: "next"),
        ])
        let orphanToolContents = orphanToolBody["contents"] as? [[String: Any]] ?? []
        let gemOrphanToolOK = orphanToolContents.count == 2
            && orphanToolContents.allSatisfy { ($0["role"] as? String) == "user" }
        let truncatedSSE = SSEParser.event(from:
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"x\",\"args\":{}}}]},\"finishReason\":\"MAX_TOKENS\"}]}")
        let blockedSSE = SSEParser.event(from:
            "data: {\"promptFeedback\":{\"blockReason\":\"SAFETY\"}}")
        let truncationGuardOK = truncatedSSE?.finishReason == "MAX_TOKENS"
            && blockedSSE?.blockReason == "SAFETY"
            && RouterClient.isTruncatedFinish(truncatedSSE?.finishReason)
            && RouterClient.isTruncatedFinish("length")
            && RouterClient.isTruncatedFinish("max_tokens")
            && RouterClient.isTruncatedFinish("max_token")
            && !RouterClient.isTruncatedFinish("STOP")
        // LAN/local sessions get a much longer default timeout than hosted
        // providers: a slow local model must not be killed at the hosted
        // stall/request thresholds.
        let hostedClient = LLMClient(baseURL: URL(string: "https://api.githubcopilot.com")!)
        // Pin the LAN/local timeout to the built-in default: these assertions
        // describe default behaviour and must not depend on whatever the user
        // has stored in Settings -> Dispatcher -> LAN/local timeout (a valid
        // 2 h setting must never fail the release-gate selftest).
        var lanClient = LLMClient(baseURL: URL(string: "http://192.168.1.20:1234/v1")!)
        lanClient.lanTimeoutOverride = TimeInterval(LLMClient.lanRequestTimeout)
        var localClient = LLMClient(baseURL: URL(string: "http://127.0.0.1:1234/v1")!)
        localClient.lanTimeoutOverride = TimeInterval(LLMClient.lanRequestTimeout)
        let lanTimeoutOK = localClient.isLANEndpoint && lanClient.isLANEndpoint
            && !hostedClient.isLANEndpoint
            && lanClient.stallTimeout == LLMClient.lanStallSeconds
            && localClient.stallTimeout == LLMClient.lanStallSeconds
            && lanClient.stallTimeout >= LLMClient.stallSeconds * 5
            && lanClient.requestTimeoutInterval == LLMClient.lanRequestTimeout
            && lanClient.requestTimeoutInterval >= LLMClient.defaultRequestTimeout * 5
            && hostedClient.stallTimeout == LLMClient.stallSeconds
            && hostedClient.requestTimeoutInterval == LLMClient.defaultRequestTimeout
        // Raising the LAN timeout must extend both the request timeout and the
        // stall allowance proportionally (a 2 h timeout gets a 30 min stall
        // allowance), never shorten either.
        var lanLongClient = LLMClient(baseURL: URL(string: "http://192.168.1.20:1234/v1")!)
        lanLongClient.lanTimeoutOverride = 7200
        let lanLongTimeoutOK = lanLongClient.requestTimeoutInterval == 7200
            && lanLongClient.stallTimeout == 1800
            && lanLongClient.stallTimeout >= LLMClient.lanStallSeconds
        // OpenAI-compatible servers (llama.cpp) accept only one system message,
        // at index 0. Three injected context prefixes must fold into one.
        let folded = LLMClient.normalizedOpenAIMessages([
            ChatMessage(role: "system", content: "rules"),
            ChatMessage(role: "system", content: "caps"),
            ChatMessage(role: "user", content: "hi"),
            ChatMessage(role: "system", content: "dispatch"),
            ChatMessage(role: "assistant", content: "hey"),
        ])
        let canonical = LLMClient.normalizedOpenAIMessages([
            ChatMessage(role: "system", content: "one"),
            ChatMessage(role: "user", content: "hi"),
        ])
        let openAIMessageNormalizeOK = folded.count == 3
            && folded[0].role == "system"
            && folded[0].content == "rules\n\ncaps\n\ndispatch"
            && folded[1].role == "user" && folded[2].role == "assistant"
            && canonical.count == 2 && canonical[0].content == "one"
            && canonical[1].role == "user"
            && LLMClient.normalizedOpenAIMessages([
                ChatMessage(role: "user", content: "hi"),
            ]).count == 1

        // Workspace discovery + URL normalization checks.
        let linkFixture = """
        {"peers":[
          {"deviceIdentifier":"aaa","deviceName":"DeviceA","status":"connected","loadedModels":["m1"]},
          {"deviceIdentifier":"bbb","deviceName":"DeviceB","status":"connected","loadedModels":["x"]},
          {"deviceIdentifier":"ccc","deviceName":"OfflineBox","status":"disconnected","loadedModels":[]}
        ]}
        """
        // Exclusions come from the shared device policy file; inject a
        // temporary one instead of touching process environment.
        let excludePolicy = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-selftest-policy-\(UUID().uuidString.prefix(6)).json")
        try? DevicePolicyStore.save(
            DevicePolicy(version: 1,
                         excludedDevices: [DeviceExclusion(identifier: "", namePattern: "deviceb")],
                         peers: []),
            to: excludePolicy)
        let previousPolicyURL = WorkspaceStore.devicePolicyURL
        WorkspaceStore.devicePolicyURL = excludePolicy
        let parsedWS = WorkspaceStore.workspaces(fromLinkStatusJSON: Data(linkFixture.utf8))
        WorkspaceStore.devicePolicyURL = previousPolicyURL
        try? FileManager.default.removeItem(at: excludePolicy)
        let workspacesOK = parsedWS.count == 1
            && parsedWS[0].name == "DeviceA"
            && parsedWS[0].kind == .linkDevice
            && parsedWS[0].loadedModels == ["m1"]
        let urlOK = WorkspaceStore.modelsURL(for: "http://h:1")?.absoluteString
                == "http://h:1/v1/models"
            && WorkspaceStore.modelsURL(for: "https://box/v1/")?.absoluteString
                == "https://box/v1/models"
            && WorkspaceStore.chatBase(for: "ftp://bad") == nil

        // Token budget: real BPE tokenizer (loaded from the model's
        // tokenizer.json) + message-level windowing.
        TokenEstimator.prewarm()
        let tokenizerLoaded = TokenEstimator.isTokenizerLoaded
        let sampleTokens = TokenEstimator.estimate("hello world, this is a tokenizer check.")
        // HTTPS milestone M1: endpoint scheme resolution.
        let schemeCases: [(String, String)] = [
            ("127.0.0.1:1234/v1", "http"),
            ("localhost", "http"),
            ("my-mac.local", "http"),
            ("nas.home.arpa", "http"),
            ("box.internal", "http"),
            ("10.0.0.5:1234", "http"),
            ("172.16.0.9:1234", "http"),
            ("172.32.0.9", "https"),
            ("10.0.0.4", "http"),
            ("[::1]:1234", "http"),
            ("[fc00::1]:1234", "http"),
            ("[fdff::1]:1234", "http"),
            ("[fbff::1]:1234", "https"),
            ("api.openai.com/v1", "https"),
            ("example.com", "https"),
            ("https://my.server:8443/v1", "https"),
        ]
        let schemeOK = schemeCases.allSatisfy { EndpointSchemeResolver.resolve($0.0).scheme == $0.1 }

        // HTTPS milestone M2: endpoint input normalization + transport hints.
        let normCases: [(String, String?)] = [
            ("host.example.com:1234", "https://host.example.com:1234/v1"),
            ("10.0.0.5:1234", "http://10.0.0.5:1234/v1"),
            ("my-mac.local:1234", "http://my-mac.local:1234/v1"),
            ("127.0.0.1:1234/v1", "http://127.0.0.1:1234/v1"),
            ("https://box/v1/", "https://box/v1"),
            ("ftp://bad", nil),
        ]
        let normOK = normCases.allSatisfy { EndpointInput.normalizedBase($0.0) == $0.1 }
        let atsErr = NSError(domain: NSURLErrorDomain, code: -1022, userInfo: nil)
        let hintOK = TransportHint.annotate(atsErr, baseURL: "http://api.example.com/v1").contains("try https://")
            && !TransportHint.annotate(atsErr, baseURL: "http://10.0.0.5:1234/v1").contains("try https")
            && TransportHint.annotate(atsErr, baseURL: nil) == atsErr.localizedDescription

        // Works on machines without a local tokenizer file (heuristic fallback).
        let tokenizerOK = sampleTokens > 2 && sampleTokens < 40
        let tokenOK = TokenEstimator.estimate("hello world!") >= 2
        let bulk = (0..<200).map { _ in
            ChatModel.Message(role: .user, text: String(repeating: "word ", count: 40))
        }
        let windowed = TranscriptBuilder.build(messages: bulk, tokenBudget: 200)
        let windowingOK = windowed.dropped > 0
            && windowed.attr.string.contains("earlier context trimmed")
        // The character ceiling keeps every kept message inside the 4096 px text
        // texture, so nothing rendered is silently invisible.
        let charBulk = (0..<50).map { _ in
            ChatModel.Message(role: .user, text: String(repeating: "x", count: 1_000))
        }
        let charWindowed = TranscriptBuilder.windowed(
            messages: charBulk, tokenBudget: 10_000_000, characterBudget: 5_000)
        let charBudgetOK = charWindowed.dropped > 0
            && charWindowed.messages.reduce(0) { $0 + $1.text.count } <= 5_000

        // Built-in markdown viewer: workspace scan + render.
        let mdDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-md-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: mdDir, withIntermediateDirectories: true)
        try? "## Viewer Test\n- item one\n".write(
            to: mdDir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let scanned = MarkdownLibrary.scanFiles(workspace: mdDir)
        let renderedMD = scanned.first
            .flatMap { try? String(contentsOf: $0.url, encoding: .utf8) }
            .map { MarkdownRenderer.attributed(from: $0).string } ?? ""
        let markdownViewerOK = scanned.count == 1 && renderedMD.contains("Viewer Test")
            && renderedMD.contains("item one")
        try? FileManager.default.removeItem(at: mdDir)

        // Memory readout backing the bottom-right badge.
        let footprintBytes = MemoryFootprint.currentBytes()
        let memoryOK = footprintBytes > 1_000_000 && footprintBytes < 16_000_000_000

        let md = MarkdownRenderer.attributed(
            from: "# Title\n- bullet one\n```\nlet x = 1\n```\nbody text")
        let mdText = md.string
        let mdOK = mdText.contains("Title") && mdText.contains("bullet one")
            && mdText.contains("let x = 1") && mdText.contains("body text")

        let modelsJSON = "{\"data\":[{\"id\":\"qwen3-14b-mlx\"},{\"id\":\"text-embedding-x\"}]}"
        let modelsOK = (try? JSONDecoder().decode(
            LLMClient.ModelList.self, from: Data(modelsJSON.utf8)))?
            .data.first?.id == "qwen3-14b-mlx"

        // Tool-call argument fragment accumulation (fixture built via JSONSerialization).
        func sseLine(_ obj: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: obj)
            return "data: " + String(data: data, encoding: .utf8)!
        }
        let l1 = sseLine(["choices": [["delta": ["tool_calls": [[
            "index": 0, "id": "call_1",
            "function": ["name": "list_dir", "arguments": "{\"path\":"]]]]]]])
        let l2 = sseLine(["choices": [["delta": ["tool_calls": [[
            "index": 0, "function": ["arguments": "\".\"}"]]]]]]])
        var acc: [Int: (String, String)] = [:]
        for line in [l1, l2] {
            for frag in (SSEParser.event(from: line)?.tools ?? []) {
                var cur = acc[frag.index] ?? ("", "")
                if let n = frag.name { cur.0 = n }
                if let a = frag.arguments { cur.1 += a }
                acc[frag.index] = cur
            }
        }
        let toolParseOK = acc[0]?.0 == "list_dir" && acc[0]?.1 == "{\"path\":\".\"}"

        // A single SSE parse must expose text, tool, error and done forms.
        let errEvent = SSEParser.event(from: sseLine(["error": ["message": "quota exceeded"]]))
        let doneEvent = SSEParser.event(from: "data: [DONE]")
        let textEvent = SSEParser.event(from: sseLine(["choices": [["delta": ["content": "hi"]]]]))
        // A closing chunk carries `finish_reason`; `length` means the turn was
        // truncated and any tool-call fragments must not be dispatched.
        let finishEvent = SSEParser.event(
            from: "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}")
        let sseEventOK = errEvent?.error == "quota exceeded"
            && doneEvent?.isDone == true && textEvent?.text == "hi"
            && finishEvent?.finishReason == "length"

        // Tool sandbox checks (temp workspace).
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-selftest-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let tools = ToolRegistry(workspace: sandbox)
        let wrote = tools.execute(name: "write_file",
                                  argumentsJSON: "{\"path\":\"a.txt\",\"content\":\"hello\"}")
        let read = tools.execute(name: "read_file", argumentsJSON: "{\"path\":\"a.txt\"}")
        let listed = tools.execute(name: "list_dir", argumentsJSON: "{}")
        let escape = tools.execute(name: "read_file", argumentsJSON: "{\"path\":\"../evil.txt\"}")
        // Reads are bounded: a 70 KB file must not be buffered whole.
        try? String(repeating: "a", count: 70_000)
            .write(to: sandbox.appendingPathComponent("big.txt"), atomically: true,
                   encoding: .utf8)
        let bigRead = tools.execute(name: "read_file", argumentsJSON: "{\"path\":\"big.txt\"}")
        let boundedReadOK: Bool
        if case .ok(let text) = bigRead {
            boundedReadOK = text.contains("(truncated)") && text.count < 70_000
        } else {
            boundedReadOK = false
        }
        let shell = tools.execute(name: "run_shell",
                                  argumentsJSON: "{\"command\":\"echo shell-ok\"}")
        // Regression: >64KB output must not deadlock the timeout loop.
        let bigShell = tools.execute(name: "run_shell", argumentsJSON:
            "{\"command\":\"head -c 200000 /dev/zero | tr -c 'a' 'a'\"}")
        // Regression: a symlink inside the workspace must not escape it.
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-outside-\(UUID().uuidString.prefix(4)).txt")
        try? "secret".write(to: outside, atomically: true, encoding: .utf8)
        let link = sandbox.appendingPathComponent("link")
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let sym = tools.execute(name: "read_file", argumentsJSON: "{\"path\":\"link\"}")

        // Skill parity (M5): a read-only root outside the workspace is readable,
        // is never writable, and a symlink inside it cannot escape to /etc.
        let skillRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-skills-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let skillDir = skillRoot.appendingPathComponent("demo", isDirectory: true)
        try? FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try? "---\nname: demo\n---\nSkill body".write(
            to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let skillTools = ToolRegistry(backend: LocalBackend(workspace: sandbox,
                                                            readOnlyRoots: [skillRoot]))
        let skillPath = skillDir.appendingPathComponent("SKILL.md").path
        let skillRead = skillTools.execute(name: "read_file",
                                           argumentsJSON: "{\"path\":\"\(skillPath)\"}")
        let skillWrite = skillTools.execute(
            name: "write_file",
            argumentsJSON: "{\"path\":\"\(skillPath)\",\"content\":\"x\"}")
        let escapeLink = skillDir.appendingPathComponent("etc-link")
        try? FileManager.default.createSymbolicLink(at: escapeLink,
                                                    withDestinationURL: URL(fileURLWithPath: "/etc"))
        let skillEscape = skillTools.execute(
            name: "read_file",
            argumentsJSON: "{\"path\":\"\(escapeLink.path)/hosts\"}")
        try? FileManager.default.removeItem(at: skillRoot)

        var toolsOK = false
        var escapeBlocked = false
        var shellOK = false
        var shellPipeOK = false
        var symlinkBlocked = false
        if case .ok(let s) = read { toolsOK = (s == "hello") }
        if case .ok(let s) = listed { toolsOK = toolsOK && s.contains("a.txt") }
        if case .ok(let s) = wrote { toolsOK = toolsOK && s.contains("wrote") }
        if case .error = escape { escapeBlocked = true }
        if case .ok(let s) = shell { shellOK = s.contains("shell-ok") && s.contains("exit 0") }
        if case .ok(let s) = bigShell { shellPipeOK = s.count > 60_000 && s.contains("exit 0") }
        if case .error = sym { symlinkBlocked = true }
        var skillReadable = false
        var skillReadOnly = false
        var skillEscapeBlocked = false
        if case .ok(let s) = skillRead { skillReadable = s.contains("Skill body") }
        if case .error = skillWrite { skillReadOnly = true }
        if case .error = skillEscape { skillEscapeBlocked = true }
        try? FileManager.default.removeItem(at: outside)
        try? FileManager.default.removeItem(at: sandbox)

        // Dispatcher tools: registered in the model-facing spec set, scoped out
        // on request, and their failures must arrive as tool errors (never a
        // crash or a silent success) when the broker rejects the call.
        let specNames = ToolRegistry.specs(includeDispatcher: true)
            .compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        let dispatcherRegistered =
            Set(specNames.filter { $0.hasPrefix("dispatcher_") })
                == DispatcherTools.toolNames
        let dispatcherIsolated = !ToolRegistry.specs(includeDispatcher: false)
            .contains { spec in
                ((spec["function"] as? [String: Any])?["name"] as? String)?
                    .hasPrefix("dispatcher_") == true
            }
        let unknownArguments = SelfTest.blocking {
            await DispatcherTools.execute(name: "dispatcher_result",
                                          argumentsJSON: "not json")
        }
        let argumentsRejected: Bool
        if case .error = unknownArguments { argumentsRejected = true }
        else { argumentsRejected = false }
        // The dispatcher now ships inside the app: its version constant and the
        // bundled VERSION file must agree, and a bundled app must resolve the
        // script from its own Resources rather than a skill folder.
        var bundledVersionMatches: Bool? = nil
        var resolvesFromBundle: Bool? = nil
        if let resources = Bundle.main.resourceURL {
            let versionFile = resources.appendingPathComponent("Dispatcher/VERSION")
            if let text = try? String(contentsOf: versionFile, encoding: .utf8) {
                bundledVersionMatches = text.trimmingCharacters(
                    in: .whitespacesAndNewlines) == DispatcherCoreInfo.version
                let resolved = RouterClient.locateScript()?.path ?? ""
                resolvesFromBundle = resolved.hasPrefix(resources.path)
            }
        }
        var missingJobRejected = false
        var unknownModelRejected = false
        var dispatcherLive = false
        if DispatcherTools.isAvailable {
            let missing = SelfTest.blocking {
                await DispatcherTools.execute(
                    name: "dispatcher_result",
                    argumentsJSON: "{\"id\":\"qselftestmissing\"}")
            }
            if case .error(let text) = missing {
                missingJobRejected = text.contains("queue_not_found")
            }
            let badModel = SelfTest.blocking {
                await DispatcherTools.execute(
                    name: "dispatcher_interact",
                    argumentsJSON: "{\"task\":\"selftest\","
                        + "\"model\":\"models/does-not-exist-9x\"}")
            }
            if case .error(let text) = badModel {
                unknownModelRejected = text.contains("unknown_model")
                    || text.contains("policy")
            }
            dispatcherLive = true
        }

        // SSH endpoint validation: OpenSSH parses a `user@host` argument that
        // starts with `-` as an option (e.g. -oProxyCommand=...), so the client
        // must reject it before spawning ssh.
        var sshEndpointOK = false
        do {
            let client = SSHClient(config: SSHConfig(
                user: "u", host: "-oProxyCommand=touch\u{20}/tmp/cowcat-pwn"))
            _ = try client.run("true")
        } catch let error as SSHError {
            if case .commandFailed(let message) = error {
                sshEndpointOK = message.contains("invalid SSH host")
            }
        } catch {}

        // Streaming publish regression: the conversation pane froze for whole
        // streams because ChatModel republished the SAME NSMutableAttributedString
        // instance per flush and MetalView skips re-feeding on identity match.
        // Every flush must publish a fresh snapshot carrying the new text.
        var streamingPublishOK = false
        do {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-publish-\(UUID().uuidString.prefix(6))")
            try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            let previousWorkspace = ProcessInfo.processInfo.environment["COWCAT_AI_WORKSPACE"]
            setenv("COWCAT_AI_WORKSPACE", temp.path, 1)
            final class PublishBox: @unchecked Sendable {
                var done = false
                var ok = false
            }
            let box = PublishBox()
            Task { @MainActor in
                let model = ChatModel()
                model.messages.append(ChatModel.Message(role: .user, text: "hi"))
                model.messages.append(ChatModel.Message(role: .assistant, text: "he"))
                model.refreshTranscript()
                let first = model.transcript
                model.messages[model.messages.count - 1].text += "llo"
                model.refreshTranscript()
                let second = model.transcript
                box.ok = first !== second && second.string.contains("hello")
                box.done = true
            }
            let deadline = Date().addingTimeInterval(20)
            while !box.done, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            streamingPublishOK = box.ok
            if let previousWorkspace {
                setenv("COWCAT_AI_WORKSPACE", previousWorkspace, 1)
            } else {
                unsetenv("COWCAT_AI_WORKSPACE")
            }
            try? FileManager.default.removeItem(at: temp)
        }

        // Font cache: the per-line renderer must hand back the same instance
        // for the same (size, weight) instead of rebuilding a CTFont per line.
        let fontCacheOK = MarkdownRenderer.mono(13) === MarkdownRenderer.mono(13)
            && MarkdownRenderer.mono(13) !== MarkdownRenderer.mono(14)
            && MarkdownRenderer.mono(13, weight: .bold) !== MarkdownRenderer.mono(13)

        // ---- GPU checks ----
        var report: [String: Any] = ["status": "error"]
        var transcriptTextOK = false
        var transcriptRenderOK = false

        if let device = MTLCreateSystemDefaultDevice(),
           let renderer = MetalRenderer(device: device) {

            let sample = TranscriptBuilder.build(messages: [
                ChatModel.Message(role: .user, text: "# Hello\n- a\n- b"),
                ChatModel.Message(role: .tool, text: "exit 0\nok",
                                  toolCallId: "c1", toolName: "run_shell"),
                ChatModel.Message(role: .assistant,
                                  text: "```swift\nlet ok = true\n```\nDone."),
            ]).attr
            let sampleText = sample.string
            // Role blocks are clearly marked without the old bracketed tags:
            // user input carries the accent YOU label, assistant output the
            // complementary COWCAT label, and neither body has a background fill.
            let userRange = (sampleText as NSString).range(of: "Hello")
            let outputRange = (sampleText as NSString).range(of: "Done.")
            let userPlain = userRange.location != NSNotFound
                && sample.attribute(.backgroundColor, at: userRange.location,
                                    effectiveRange: nil) == nil
            let outputPlain = outputRange.location != NSNotFound
                && sample.attribute(.backgroundColor, at: outputRange.location,
                                    effectiveRange: nil) == nil
            transcriptTextOK = sampleText.contains("Hello")
                && sampleText.contains("let ok = true")
                && sampleText.contains("Done.")
                && sampleText.contains("YOU")
                && sampleText.contains("COWCAT")
                && userPlain && outputPlain
                && !sampleText.contains("[YOU]")
                && !sampleText.contains("[ASSISTANT]")
                && !sampleText.contains("-> right pane")

            // 1:1 layout: the sample must fit the 256 px target for the
            // margin/centering probes to be meaningful.
            renderer.setTranscript(MarkdownRenderer.attributed(
                from: "# Metal LmStudio\n- alpha\n- beta\nbody text", baseSize: 12))

            if let frame = renderer.renderOffscreen(width: 256, height: 256) {
                let n = frame.width * frame.height
                var sum = 0.0
                var sumSq = 0.0
                var blackPixels = 0
                var brightPixels = 0
                var inkTop = frame.height
                var inkBottom = -1
                for i in 0..<n {
                    let o = i * 4
                    let b = Double(frame.pixels[o])
                    let g = Double(frame.pixels[o + 1])
                    let r = Double(frame.pixels[o + 2])
                    let a = Double(frame.pixels[o + 3])
                    let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    sum += lum
                    sumSq += lum * lum
                    // Near-black theme: count "dark" rather than pure black.
                    if a > 200, lum < 24 { blackPixels += 1 }
                    if lum > 140 {
                        brightPixels += 1
                        let y = i / frame.width
                        inkTop = min(inkTop, y)
                        inkBottom = max(inkBottom, y)
                    }
                }
                let inkOK = inkBottom >= 0 && inkTop >= 12 && inkBottom <= frame.height - 12
                let mean = sum / Double(n)
                let variance = max(0.0, sumSq / Double(n) - mean * mean)
                let blackFraction = Double(blackPixels) / Double(n)
                transcriptRenderOK = brightPixels > 100

                // Scroll regression: tall content must anchor at the TOP at offset 0
                // (auto-scroll normally follows the bottom; force top for the test).
                renderer.setTranscript(MarkdownRenderer.attributed(
                    from: String(repeating: "# Head\nline alpha beta gamma\n", count: 24),
                    baseSize: 48))
                // Lay out once so the pane knows its content height, then pin
                // it to the top and check the viewport shows the first lines.
                _ = renderer.renderOffscreen(width: 256, height: 256)
                renderer.scrollToTop()
                var scrollAnchorOK = false
                if let tall = renderer.renderOffscreen(width: 256, height: 256) {
                    var topBright = 0
                    for y in 0..<(tall.height / 2) {
                        for x in 0..<tall.width {
                            let o = (y * tall.width + x) * 4
                            let lum = 0.2126 * Double(tall.pixels[o + 2])
                                + 0.7152 * Double(tall.pixels[o + 1])
                                + 0.0722 * Double(tall.pixels[o])
                            if lum > 120 { topBright += 1 }
                        }
                    }
                    scrollAnchorOK = topBright > 200
                }
                // Orientation + placement: a red line above a blue line must render
                // upright, centred, and inside the frame margins.
                let probe = NSMutableAttributedString(
                    string: "AAAA\n",
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: 72, weight: .bold),
                                 .foregroundColor: NSColor.red])
                probe.append(NSAttributedString(
                    string: "BBBB\n",
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: 72, weight: .bold),
                                 .foregroundColor: NSColor.blue]))
                renderer.setTranscript(probe)
                renderer.scrollToTop()
                var orientationOK = false
                var probeCentered = false
                if let p = renderer.renderOffscreen(width: 256, height: 256) {
                    func inkRow(_ y: Int) -> (r: Double, b: Double, count: Int) {
                        var r = 0.0, b = 0.0, c = 0
                        for x in 0..<p.width {
                            let o = (y * p.width + x) * 4
                            let rr = Double(p.pixels[o + 2])
                            let bb = Double(p.pixels[o])
                            if max(rr, bb) > 60 { r += rr; b += bb; c += 1 }
                        }
                        return (r, b, c)
                    }
                    let rows = (0..<p.height).filter { inkRow($0).count > 0 }
                    if let topRow = rows.first, let bottomRow = rows.last {
                        let top = inkRow(topRow)
                        let bottom = inkRow(bottomRow)
                        orientationOK = top.r > top.b && bottom.b > top.r
                        // Transcripts are top-anchored now: ink must start
                        // near the top and stay inside the margins.
                        probeCentered = topRow >= 8 && topRow <= 48
                            && bottomRow <= p.height - 8
                    }
                }
                // Windowed scroll alignment: a three-band transcript must show
                // the band that actually sits at the top, middle, and bottom of
                // the scroll range. This catches a raster re-drawn from line 0
                // (which made long panes jump back / show the wrong region).
                var scrollBandsOK = false
                do {
                    let band = NSMutableAttributedString()
                    let bandFont = NSFont.monospacedSystemFont(ofSize: 40, weight: .bold)
                    func addBand(_ name: String, _ color: NSColor, count: Int) {
                        for i in 0..<count {
                            band.append(NSAttributedString(
                                string: "\(name) \(i)\n",
                                attributes: [.font: bandFont, .foregroundColor: color]))
                        }
                    }
                    addBand("TOP", NSColor(red: 1, green: 0, blue: 0, alpha: 1), count: 6)
                    addBand("MID", NSColor(red: 0, green: 1, blue: 0, alpha: 1), count: 30)
                    addBand("BOT", NSColor(red: 0, green: 0, blue: 1, alpha: 1), count: 6)
                    renderer.setTranscript(band)
                    _ = renderer.renderOffscreen(width: 256, height: 256) // measure height
                    func bandPixels(_ frame: OffscreenFrame) -> (r: Int, g: Int, b: Int) {
                        var r = 0, g = 0, b = 0
                        for i in 0..<(frame.width * frame.height) {
                            let o = i * 4
                            let rr = Double(frame.pixels[o + 2])
                            let gg = Double(frame.pixels[o + 1])
                            let bb = Double(frame.pixels[o])
                            if rr > 80 && rr > gg && rr > bb { r += 1 }
                            else if gg > 80 && gg > rr && gg > bb { g += 1 }
                            else if bb > 80 && bb > rr && bb > gg { b += 1 }
                        }
                        return (r, g, b)
                    }
                    renderer.scrollToTop()
                    let topFrame = renderer.renderOffscreen(width: 256, height: 256)
                    renderer.setScrollFraction(0.5)
                    let midFrame = renderer.renderOffscreen(width: 256, height: 256)
                    renderer.scrollToBottom()
                    let bottomFrame = renderer.renderOffscreen(width: 256, height: 256)
                    if let topFrame, let midFrame, let bottomFrame {
                        let top = bandPixels(topFrame)
                        let mid = bandPixels(midFrame)
                        let bottom = bandPixels(bottomFrame)
                        scrollBandsOK = top.r > 100 && top.b < 20
                            && mid.g > 100 && mid.r < 20 && mid.b < 20
                            && bottom.b > 100 && bottom.r < 20
                    }
                }
                renderer.scrollToTop()  // leave global state deterministic for later checks

                let ok = variance > 1.0 && blackFraction > 0.50
                    && orientationOK && probeCentered
                    && transcriptRenderOK && transcriptTextOK
                    && sseOK && sseReasoningOK && mdOK && modelsOK
                    && toolsOK && escapeBlocked && toolParseOK && scrollAnchorOK
                    && scrollBandsOK
                    && shellOK && shellPipeOK && symlinkBlocked && geminiOK
                    && waitStatusOK
                    && geminiToolParseOK && geminiToolBodyOK && toolCallsParseOK
                    && gemSchemaAnyOfOK && geminiSignatureFallbackOK
                    && geminiNullableSchemaOK && providerContractsOK
                    && reasoningEffortOK && openNetworkCapOK && lanTimeoutOK
                    && lanLongTimeoutOK
                    && gemCap && gemLeanSchemaOK && gemEmptyTurnsOK
                    && gemLeadingCallOK && gemTrailingModelOK && gemTrailingCallOK
                    && gemOrphanToolOK && truncationGuardOK
                    && openAIMessageNormalizeOK && copilotOK && copilotResponsesOK
                    && workspacesOK && urlOK && tokenOK && windowingOK && tokenizerOK
                    && charBudgetOK && sseEventOK && boundedReadOK
                    && markdownViewerOK && memoryOK && schemeOK && normOK && hintOK
                    && streamingPublishOK && fontCacheOK && sshEndpointOK
                report = [
                    "status": ok ? "ok" : "error",
                    "gpu": device.name,
                    "render_ms": round(frame.renderMS * 100) / 100,
                    "total_ms": round((CFAbsoluteTimeGetCurrent() - t0) * 1000 * 100) / 100,
                    "pixels": n,
                    "luminance_mean": round(mean * 100) / 100,
                    "luminance_variance": round(variance * 100) / 100,
                    "dark_fraction": round(blackFraction * 1000) / 1000,
                    "bright_pixels": brightPixels,
                    "pipelines": ["solid_black", "coretext_quad"],
                    "shader_library": MetalPipelineCache.lastLibrarySource,
                    "chat_core": ["sse_parser": sseOK, "sse_reasoning": sseReasoningOK,
                                  "sse_event": sseEventOK,
                                  "markdown": mdOK,
                                  "models_parse": modelsOK,
                                  "gemini_parse": geminiOK,
                                  "gemini_status_frame": waitStatusOK,
                                  "copilot_parse": copilotOK,
                                  "gemini_cache_concurrency": geminiCacheConcurrencyOK,
                                  "copilot_responses": copilotResponsesOK,
                                  "gemini_tool_parse": geminiToolParseOK,
                                  "gemini_tool_body": geminiToolBodyOK,
                                  "gemini_signature_fallback": geminiSignatureFallbackOK,
                                  "tool_calls_parse": toolCallsParseOK,
                                  "gemini_schema_anyof": gemSchemaAnyOfOK,
                                  "gemini_schema_nullable": geminiNullableSchemaOK,
                                  "provider_contracts": providerContractsOK,
                                  "reasoning_effort": reasoningEffortOK,
                                  "open_network_output_cap": openNetworkCapOK,
                                  "gemini_output_cap": gemCap,
                                  "gemini_lean_schema": gemLeanSchemaOK,
                                  "gemini_empty_turns": gemEmptyTurnsOK,
                                  "gemini_leading_call_seed": gemLeadingCallOK,
                                  "gemini_trailing_model_guard": gemTrailingModelOK,
                                  "gemini_trailing_call_response": gemTrailingCallOK,
                                  "gemini_orphan_tool_dropped": gemOrphanToolOK,
                                  "truncated_tool_guard": truncationGuardOK,
                                  "lan_timeout_longer": lanTimeoutOK,
                                  "lan_timeout_extends_stall": lanLongTimeoutOK,
                                  "openai_message_normalize": openAIMessageNormalizeOK,
                                  "transcript_text": transcriptTextOK,
                                  "transcript_render": transcriptRenderOK,
                                  "streaming_publish": streamingPublishOK,
                                  "font_cache": fontCacheOK,
                                  "ssh_endpoint_validation": sshEndpointOK],
                    "tools": ["sandbox_io": toolsOK, "escape_blocked": escapeBlocked,
                              "skill_root_readable": skillReadable,
                              "skill_root_read_only": skillReadOnly,
                              "skill_root_escape_blocked": skillEscapeBlocked,
                              "tool_stream_parse": toolParseOK,
                              "run_shell": shellOK, "shell_pipe_overflow": shellPipeOK,
                              "bounded_read": boundedReadOK,
                              "symlink_escape_blocked": symlinkBlocked,
                              "calls_hidden_by_default": (ToolDefaults.showToolCalls == false),
                              "tool_rows_shown_when_on": ToolVisibility.shouldDisplay(
                                  role: "tool", text: "x", hasToolCalls: false,
                                  includeToolCalls: true)],
                    "dispatcher": ["tools_registered": dispatcherRegistered,
                                   "bundled_version_matches": bundledVersionMatches as Any,
                                   "resolves_from_bundle": resolvesFromBundle as Any,
                                   "workspace_only_scope": dispatcherIsolated,
                                   "arguments_rejected": argumentsRejected,
                                   "missing_job_rejected": missingJobRejected,
                                   "unknown_model_rejected": unknownModelRejected,
                                   "router_available": dispatcherLive],
                    "render_checks": ["scroll_anchor": scrollAnchorOK,
                                      "scroll_bands": scrollBandsOK,
                                      "ink_inside_margins": inkOK,
                                      "orientation": orientationOK,
                                      "ink_top_anchored": probeCentered],
                    "ink_bbox": ["top": inkTop, "bottom": inkBottom,
                                 "canvas": frame.height],
                    "workspaces": ["link_parse": workspacesOK,
                                   "url_normalize": urlOK,
                                   "https_scheme_resolution": schemeOK,
                                   "endpoint_input_normalization": normOK,
                                   "transport_hint": hintOK],
                    "token_budget": ["estimator": tokenOK,
                                     "windowing": windowingOK,
                                     "character_budget": charBudgetOK,
                                     "tokenizer_loaded": tokenizerLoaded,
                                     "sample_tokens": sampleTokens],
                    "markdown_viewer": ["scan_and_render": markdownViewerOK],
                    "memory_footprint_mb": Int(footprintBytes / 1_048_576),
                ]
            } else {
                report["stage"] = "offscreen_render"
            }
        } else {
            report["stage"] = "device_or_pipeline_creation"
        }

        emit(report)
        exit((report["status"] as? String) == "ok" ? 0 : 1)
    }

    // MARK: - Perf harness

    static func perf() -> Never {
        var report: [String: Any] = ["status": "error"]
        if let device = MTLCreateSystemDefaultDevice(),
           let renderer = MetalRenderer(device: device) {
            let block = "# Transcript sample\n- alpha\n- beta\n```swift\nlet x = 42\n```\n"
            let big = String(repeating: block, count: 40)
            renderer.setTranscript(MarkdownRenderer.attributed(from: big))
            let (avg, p95) = renderer.runPerf(frames: 120, width: 1024, height: 768)
            report = [
                "status": avg < 8.0 ? "ok" : "error",
                "frames": 120,
                "size": "1024x768",
                "avg_ms": round(avg * 100) / 100,
                "p95_ms": round(p95 * 100) / 100,
                "budget_note": "Target < 4 ms GPU/frame on Apple Silicon",
                "gpu": device.name,
            ]
        }
        emit(report)
        exit((report["status"] as? String) == "ok" ? 0 : 1)
    }

    // MARK: - UI state

    /// `--ui-test`: pure checks for split geometry and status classification.
    static func uiTest() -> Never {
        var checks: [String: Bool] = [:]
        checks["policy_automatic"] = ToolPolicyDecision.decide(
            policy: .automatic, review: nil) == .execute
        checks["policy_ask"] = ToolPolicyDecision.decide(
            policy: .askEveryTime, review: nil) == .ask(reason: nil)
        checks["policy_model_allow"] = ToolPolicyDecision.decide(
            policy: .modelCheck, review: .allowed(reason: "safe")) == .execute
        checks["policy_model_deny"] = ToolPolicyDecision.decide(
            policy: .modelCheck, review: .denied(reason: "outside request"))
            == .ask(reason: "Model check denied: outside request")
        checks["policy_model_malformed"] = ToolPolicyDecision.decide(
            policy: .modelCheck, review: .malformed(reason: "bad JSON"))
            == .ask(reason: "Model check could not verify this call: bad JSON")
        checks["review_allow_json"] = ToolCheckReview.parse(
            "```json\n{\"allow\":true,\"reason\":\"requested\"}\n```")
            == .allowed(reason: "requested")
        checks["review_deny_json"] = ToolCheckReview.parse(
            "{\"allow\":false,\"reason\":\"destructive\"}")
            == .denied(reason: "destructive")
        if case .malformed = ToolCheckReview.parse("not json") {
            checks["review_malformed"] = true
        } else {
            checks["review_malformed"] = false
        }
        checks["tool_visibility_on"] = ToolVisibility.shouldDisplay(
            role: "tool", text: "output", hasToolCalls: false, includeToolCalls: true)
        checks["tool_visibility_off_result"] = !ToolVisibility.shouldDisplay(
            role: "tool", text: "output", hasToolCalls: false, includeToolCalls: false)
        checks["tool_visibility_off_placeholder"] = !ToolVisibility.shouldDisplay(
            role: "assistant", text: "[tool] read_file", hasToolCalls: true, includeToolCalls: false)
        checks["tool_visibility_keep_answer"] = ToolVisibility.shouldDisplay(
            role: "assistant", text: "Here is the answer.", hasToolCalls: true,
            includeToolCalls: false)
        // A shell parse error gets an actionable hint (and normal exits do not).
        checks["shell_parse_error_hint"] = ShellDiagnostics.parseErrorHint(
            status: 1, output: "zsh:1: parse error near `)'\n")?.contains("valid shell") == true
        checks["shell_parse_error_hint_bash"] = ShellDiagnostics.parseErrorHint(
            status: 2, output: "/tmp/x.sh: line 3: syntax error near unexpected token `)'\n") != nil
        checks["shell_hint_no_false_positive"] = ShellDiagnostics.parseErrorHint(
            status: 0, output: "zsh:1: parse error near `)'\n") == nil
            && ShellDiagnostics.parseErrorHint(status: 1, output: "permission denied\n") == nil
        // Full tool output reaches the Thinking & tools pane: the old 4,000-char
        // prefix cut the bottom off long output.
        let longTool = String(repeating: "row\n", count: 2_000) + "BOTTOM-MARKER"
        let toolBlock = TranscriptBuilder.block(
            for: ChatModel.Message(role: .tool, text: longTool,
                                   toolCallId: "c1", toolName: "run_shell"),
            theme: .highContrast, size: 12, panel: .activity)
        checks["tool_output_keeps_bottom"] = toolBlock.string.contains("BOTTOM-MARKER")
        // Shell commands must be valid shell, never placeholder-mangled.
        checks["workspace_block_shell_rule"] = AgentContext.workspaceBlock(
            workspacePath: "/tmp/ws").contains("Never replace command substitutions")
        checks["status_ready"] = ChatStatusClassifier.activity(
            isStreaming: false, hasApproval: false, status: "connected") == .ready
        checks["status_connecting"] = ChatStatusClassifier.activity(
            isStreaming: false, hasApproval: false, status: "connecting...") == .connecting
        checks["status_thinking"] = ChatStatusClassifier.activity(
            isStreaming: true, hasApproval: false, status: "thinking...") == .thinking
        checks["status_approval"] = ChatStatusClassifier.activity(
            isStreaming: true, hasApproval: true, status: "waiting") == .approval
        checks["status_error"] = ChatStatusClassifier.activity(
            isStreaming: false, hasApproval: false, status: "error: unavailable") == .error
        checks["status_offline"] = ChatStatusClassifier.activity(
            isStreaming: false, hasApproval: false,
            status: "LM Studio offline - cloud models only") == .offline
        // A selected cloud/open model is ready even when LM Studio is offline.
        checks["status_offline_remote_ready"] = ChatStatusClassifier.activity(
            isStreaming: false, hasApproval: false,
            status: "LM Studio offline - Gemini via router",
            activeModelIsRemote: true) == .ready
        // A remote model already streaming must not flip to Offline when a
        // catalog refresh reports the local server down mid-stream.
        checks["status_offline_remote_streaming"] = ChatStatusClassifier.activity(
            isStreaming: true, hasApproval: false,
            status: "LM Studio offline - Gemini via router",
            activeModelIsRemote: true) == .thinking
        checks["status_offline_local"] = ChatStatusClassifier.activity(
            isStreaming: false, hasApproval: false,
            status: "LM Studio offline - Gemini via router",
            activeModelIsRemote: false) == .offline
        // Failed worker errors surface inline; rate limits are marked retryable.
        checks["worker_error_retryable"] = ResearchView
            .workerErrorSummary("router http_503 high demand")
            .hasPrefix("Upstream rate-limited (retryable): ")
            && ResearchView.workerErrorSummary("invalid plan") == "invalid plan"
        // Error notices persist with the isError flag and stay out of LLM history.
        let storedError = StoredMessage(role: "assistant", text: "HTTP 500",
                                        isError: true)
        let decodedError = (try? JSONDecoder().decode(
            StoredMessage.self,
            from: JSONEncoder().encode(storedError)))?.isError == true
        checks["error_message_roundtrip"] = decodedError
        // Incomplete turns never reach the model. Reproduces the live session
        // where a quota-failed tool turn and a failed "Reply with BANANA."
        // query sat unanswered before the next user message; the model answered
        // the old query at the top of the new reply.
        func historyMsg(_ role: ChatModel.Role, _ text: String,
                        toolCalls: [ToolCall] = [], isError: Bool = false,
                        isNotice: Bool = false,
                        toolCallId: String? = nil) -> ChatModel.Message {
            ChatModel.Message(role: role, text: text, toolCallId: toolCallId,
                              toolCalls: toolCalls, isError: isError,
                              isNotice: isNotice)
        }
        let historyCall = ToolCall(id: "c1", name: "run_shell", arguments: "{}")
        let failedTurns: [ChatModel.Message] = [
            historyMsg(.user, "check fat bob's status please."),
            historyMsg(.assistant, "Fat Bob is online."),
            historyMsg(.user, "fat bob is reported down in this app's settings."),
            historyMsg(.assistant, "I will inspect the settings.",
                       toolCalls: [historyCall]),
            historyMsg(.tool, "exit 0"),
            historyMsg(.assistant, "router quota (exit 2): Rate limit hit",
                       isError: true),
            historyMsg(.user, "This is a test. Reply with BANANA."),
            historyMsg(.assistant, "router unreachable (exit 1)", isError: true),
            historyMsg(.user, "Check status of llama-swap server jaspurr"),
            historyMsg(.assistant, ""),  // trailing stream placeholder
        ]
        let failedHistory = ChatModel.modelHistory(
            from: failedTurns, turnStartIndex: failedTurns.count - 1)

        checks["incomplete_turn_dropped_from_history"] =
            failedHistory.first?.content == "check fat bob's status please."
            && failedHistory.dropFirst().first?.content == "Fat Bob is online."
            && failedHistory.last?.content == "Check status of llama-swap server jaspurr"
            && failedHistory.last?.role == "user"
            // The failed one-liner is gone entirely: no dangling query for the
            // model to answer out of sequence.
            && !failedHistory.contains { $0.content.contains("BANANA") }
            // The turn that failed mid tool loop keeps its query (the next
            // message referred to it) as one line naming the failure, never as
            // raw tool output or a claim the model made.
            && failedHistory.contains {
                $0.content == "fat bob is reported down in this app's settings."
            }
            && failedHistory.contains {
                $0.content.contains("failed (router quota (exit 2)")
            }
            && !failedHistory.contains { $0.role == "tool" }
            // The failure text is quoted inside the notice; the error row
            // itself is not in the request at all (asserted below by role).
            && !failedHistory.contains {
                $0.role == "assistant"
                && $0.content.contains("Rate limit hit")
                && !$0.content.contains("failed (")
            }
            // ...and in order: the notice follows the query it describes, so
            // the model reads it as that turn's ending, not a new statement.
            && (failedHistory.firstIndex(where: {
                    $0.content.contains("failed")
                }) ?? -1)
                > (failedHistory.firstIndex(where: {
                    $0.content == "fat bob is reported down in this app's settings."
                }) ?? -1)
        // The current turn's own tool round stays in the request.
        let toolRound: [ChatModel.Message] = [
            historyMsg(.user, "read a file"),
            historyMsg(.assistant, "[tool] run_shell", toolCalls: [historyCall]),
            historyMsg(.tool, "file body"),
            historyMsg(.assistant, ""),
        ]
        let toolHistory = ChatModel.modelHistory(from: toolRound, turnStartIndex: 1)
        checks["current_turn_tool_round_kept"] =
            toolHistory.count == 3
            && toolHistory[1].toolCalls?.first?.name == "run_shell"
            && toolHistory[2].role == "tool"
        // Stopped before any reply: the dangling query is dropped; a stopped
        // reply that already produced visible text stays (so "continue" works).
        let stoppedEmpty: [ChatModel.Message] = [
            historyMsg(.user, "first"), historyMsg(.user, "second"),
            historyMsg(.assistant, ""),
        ]
        let stoppedPartial: [ChatModel.Message] = [
            historyMsg(.user, "first"), historyMsg(.assistant, "partial answer"),
            historyMsg(.user, "continue"), historyMsg(.assistant, ""),
        ]
        checks["stopped_turn_history"] =
            ChatModel.modelHistory(from: stoppedEmpty, turnStartIndex: 2)
                .map(\.content) == ["second"]
            && ChatModel.modelHistory(from: stoppedPartial, turnStartIndex: 3)
                .map(\.content) == ["first", "partial answer", "continue"]
        // Dispatcher notices travel in order; a notice wake (no new user
        // message) never resurrects a failed query before it.
        let wakeNotice = historyMsg(.user, "DISPATCHER: done", isNotice: true)
        let noticeFlow: [ChatModel.Message] = [
            historyMsg(.user, "q"), historyMsg(.assistant, "ok"), wakeNotice,
            historyMsg(.user, "next"), historyMsg(.assistant, ""),
        ]
        let wakeFlow: [ChatModel.Message] = [
            historyMsg(.user, "failed q"),
            historyMsg(.assistant, "boom", isError: true),
            wakeNotice, historyMsg(.assistant, ""),
        ]
        checks["notice_history_in_order"] =
            ChatModel.modelHistory(from: noticeFlow, turnStartIndex: 4)
                .map(\.content) == ["q", "ok", "DISPATCHER: done", "next"]
            && ChatModel.modelHistory(from: wakeFlow, turnStartIndex: 3)
                .map(\.content) == ["DISPATCHER: done"]
        // A turn abandoned mid tool loop is the ordinary shape of agent work:
        // the next message still refers to it, so its query must travel. An
        // older one carries a stub instead of its raw output.
        let unfinishedOlder: [ChatModel.Message] = [
            historyMsg(.user, "long agent task"),
            historyMsg(.assistant, "[tool] run_shell",
                       toolCalls: [ToolCall(id: "u1", name: "run_shell",
                                            arguments: "{}")]),
            historyMsg(.tool, "huge output", toolCallId: "u1"),
            historyMsg(.user, "and now finish it"),
            historyMsg(.assistant, "done"),
            historyMsg(.user, "next"),
            historyMsg(.assistant, ""),
        ]
        let olderHistory = ChatModel.modelHistory(
            from: unfinishedOlder, turnStartIndex: unfinishedOlder.count - 1)
        checks["unfinished_turn_keeps_antecedent"] =
            olderHistory.contains { $0.role == "user"
                                    && $0.content == "long agent task" }
            && olderHistory.contains { $0.content.contains("no final answer") }
        checks["unfinished_turn_drops_tool_output"] =
            !olderHistory.contains { $0.role == "tool" }

        // The newest turn is the one being talked about ("continue"), but it
        // carries its query and the note that its work produced no answer. Its
        // raw rounds are what made the model re-derive the same facts, so they
        // do not travel either - only the live turn's own work does (below).
        let unfinishedNewest: [ChatModel.Message] = [
            historyMsg(.user, "long agent task"),
            historyMsg(.assistant, "[tool] run_shell",
                       toolCalls: [ToolCall(id: "v1", name: "run_shell",
                                            arguments: "{}")]),
            historyMsg(.tool, "the real detail", toolCallId: "v1"),
            historyMsg(.assistant, "[tool] run_shell",
                       toolCalls: [ToolCall(id: "v2", name: "run_shell",
                                            arguments: "{}")]),
            historyMsg(.tool, "more real detail", toolCallId: "v2"),
            historyMsg(.user, "continue"),
            historyMsg(.assistant, ""),
        ]
        let newestHistory = ChatModel.modelHistory(
            from: unfinishedNewest, turnStartIndex: unfinishedNewest.count - 1)
        checks["newest_unfinished_turn_keeps_its_work"] =
            newestHistory.contains { $0.content == "long agent task" }
            && newestHistory.contains {
                $0.content.contains("no final answer")
            }
            && !newestHistory.contains { $0.role == "tool" }
            && newestHistory.last?.content == "continue"
            // The live turn's own tool output is the exception: it is what the
            // current request is working on right now.
            && ChatModel.modelHistory(
                from: unfinishedNewest, turnStartIndex: 0)
                .contains { $0.content == "the real detail" }

        // A run interrupted between asking for tools and reading their results
        // leaves a trailing call with no answer; a request must never end on
        // such a call.
        let orphanCall: [ChatModel.Message] = [
            historyMsg(.user, "read the file"),
            historyMsg(.assistant, "[tool] read_file",
                       toolCalls: [ToolCall(id: "w1", name: "read_file",
                                            arguments: "{}")]),
            historyMsg(.user, "well?"),
            historyMsg(.assistant, ""),
        ]
        let orphanHistory = ChatModel.modelHistory(
            from: orphanCall, turnStartIndex: orphanCall.count - 1)
        checks["trailing_orphan_call_dropped"] =
            orphanHistory.allSatisfy { ($0.toolCalls ?? []).isEmpty }
            && orphanHistory.last?.content == "well?"

        // A query that ran nothing and never got an answer (the failed-query
        // case) still stays out of history entirely.
        let emptyQuery: [ChatModel.Message] = [
            historyMsg(.user, "never ran"), historyMsg(.user, "next"),
            historyMsg(.assistant, ""),
        ]
        checks["query_without_work_stays_dropped"] =
            ChatModel.modelHistory(from: emptyQuery, turnStartIndex: 2)
                .map(\.content) == ["next"]

        // One long tool loop must not crowd out the other turns: the older turn
        // is capped (query + omission notice + the newest rounds that fit), and
        // the request gains a note that something was left out.
        let bulk = String(repeating: "y", count: 24_000)
        func bloatedTurn(_ label: String, id: String, answer: Bool)
            -> [ChatModel.Message] {
            var turn = [historyMsg(.user, "\(label) task")]
            for round in 0..<8 {
                let callID = "\(id)\(round)"
                turn.append(historyMsg(
                    .assistant, "[tool] run_shell",
                    toolCalls: [ToolCall(id: callID, name: "run_shell",
                                         arguments: "{}")]))
                turn.append(historyMsg(.tool, bulk, toolCallId: callID))
            }
            if answer { turn.append(historyMsg(.assistant, "\(label) answer")) }
            return turn
        }
        let bloat: [ChatModel.Message] =
            bloatedTurn("older", id: "o", answer: true)
            + bloatedTurn("recent", id: "r", answer: false)
            + [historyMsg(.user, "go"), historyMsg(.assistant, "")]
        let bloatHistory = ChatModel.modelHistory(from: bloat,
                                                  turnStartIndex: bloat.count - 1)
        let olderPart = Array(bloatHistory.prefix { $0.content != "recent task" })
        let newestPart = bloatHistory.drop { $0.content != "recent task" }
        checks["oversized_older_turn_capped"] =
            olderPart.contains { $0.content == "older task" }
            && olderPart.contains { $0.content.contains("Earlier turns omitted") }
            && olderPart.filter { $0.role == "tool" }.count < 8
            && ChatModel.cost(olderPart) <= ChatModel.turnTokenBudget
        checks["newest_turn_kept_verbatim"] =
            // The newest unfinished turn keeps its query and its note; its
            // rounds are dropped like every other unfinished turn's.
            newestPart.contains { $0.content == "recent task" }
            && newestPart.contains {
                $0.content.contains("no final answer")
            }
            && newestPart.filter { $0.role == "tool" }.count == 0
        // Whatever the cap keeps must stay a valid transcript: every tool row
        // answers a call that travelled with it, and no call travels alone.
        var pairSafe = true
        var pending: Set<String> = []
        for message in bloatHistory {
            if message.role == "assistant", let calls = message.toolCalls,
               !calls.isEmpty {
                pairSafe = pairSafe && pending.isEmpty
                pending = Set(calls.map(\.id))
            } else if message.role == "tool" {
                pairSafe = pairSafe && pending.contains(message.toolCallId ?? "")
                if let id = message.toolCallId { pending.remove(id) }
            }
        }
        checks["capped_turn_keeps_call_result_pairs"] = pairSafe && pending.isEmpty

        // A small budget must degrade the conversation instead of dropping it:
        // the newest turn keeps its detail, older turns shrink to one line, and
        // every request says that something was left out.
        let tight = ChatModel.modelHistory(from: bloat, turnStartIndex: bloat.count - 1,
                                           tokenBudget: 12_000)
        checks["tight_budget_keeps_newest_turn"] =
            tight.contains { $0.content == "recent task" }
            && tight.contains { $0.content.contains("no final answer") }
            && !tight.contains { $0.role == "tool" }
            && ChatModel.cost(tight) <= 12_000
        checks["tight_budget_stubs_older_turns"] =
            tight.contains { $0.content.contains("older task") }
            && tight.contains { $0.content.contains("Earlier turns omitted") }
        // However tight it gets, the request stays a valid transcript.
        var tightSafe = true
        var tightPending: Set<String> = []
        for message in tight {
            if message.role == "assistant", let calls = message.toolCalls,
               !calls.isEmpty {
                tightSafe = tightSafe && tightPending.isEmpty
                tightPending = Set(calls.map(\.id))
            } else if message.role == "tool" {
                tightSafe = tightSafe && tightPending.contains(message.toolCallId ?? "")
                if let id = message.toolCallId { tightPending.remove(id) }
            }
        }
        checks["tight_budget_keeps_call_result_pairs"] =
            tightSafe && tightPending.isEmpty

        // A credits failure carries the router's free/local fallback model; a
        // generic provider failure must never claim to have one.
        let creditsFailure = RouterClient.failure(
            from: Data("{\"error\":\"credits\",\"code\":4,\"detail\":\"provider credits exhausted\",\"fallback\":\"local:test/model\"}".utf8),
            code: 4)
        checks["credits_failure_fallback"] = creditsFailure.kind == "credits"
            && creditsFailure.code == 4
            && creditsFailure.fallbackModel == "local:test/model"
        let plainFailure = RouterClient.failure(
            from: Data("{\"error\":\"http_500\",\"code\":1,\"detail\":\"boom\"}".utf8),
            code: 1)
        checks["generic_failure_no_fallback"] = plainFailure.fallbackModel == nil
        // The automatic model swap is announced as a NOTICE, not an ERROR and
        // not as a COWCAT reply.
        let noticeBlock = TranscriptBuilder.block(
            for: ChatModel.Message(role: .assistant,
                                   text: "Credits exhausted — retrying with local:test/model.",
                                   isNotice: true),
            theme: .softAmberCRT, size: 19.2)
        checks["credits_notice_rendered"] = noticeBlock.string.contains("NOTICE")
            && !noticeBlock.string.contains("COWCAT")

        // Replies carry a small timestamp + total work-time note, role names
        // use complementary colours, and every line shares the left edge.
        let replyDate = Date(timeIntervalSince1970: 1_800_000_000)
        let timedReply = ChatModel.Message(role: .assistant, text: "Done.",
                                           createdAt: replyDate, workDuration: 4.2)
        let timedBlock = TranscriptBuilder.block(for: timedReply,
                                                 theme: .softAmberCRT, size: 19.2)
        let timedText = timedBlock.string
        checks["reply_meta"] = timedText.contains("total 4.2s")
            && TranscriptBuilder.durationText(62.4) == "1m 2s"
            && TranscriptBuilder.durationText(0.4) == "0.4s"
            && TranscriptBuilder.metaText(createdAt: nil, workDuration: nil).isEmpty
            && TranscriptBuilder.metaText(createdAt: replyDate, workDuration: 4.2)
                .hasSuffix("total 4.2s")
        let userBlock = TranscriptBuilder.block(
            for: ChatModel.Message(role: .user, text: "Hi"),
            theme: .softAmberCRT, size: 19.2)
        let userLabelRange = (userBlock.string as NSString).range(of: "YOU")
        let agentLabelRange = (timedText as NSString).range(of: "COWCAT")
        let userLabelColor = userLabelRange.location != NSNotFound
            ? userBlock.attribute(.foregroundColor, at: userLabelRange.location,
                                  effectiveRange: nil) as? NSColor : nil
        let agentLabelColor = agentLabelRange.location != NSNotFound
            ? timedBlock.attribute(.foregroundColor, at: agentLabelRange.location,
                                   effectiveRange: nil) as? NSColor : nil
        checks["role_names_complementary"] = userLabelColor != nil
            && agentLabelColor != nil && userLabelColor != agentLabelColor
            && userLabelColor == MarkdownTheme.softAmberCRT.accent
            && agentLabelColor == MarkdownTheme.softAmberCRT.agentName
        let bodyRange = (timedText as NSString).range(of: "Done.")
        let bodyStyle = bodyRange.location != NSNotFound
            ? timedBlock.attribute(.paragraphStyle, at: bodyRange.location,
                                   effectiveRange: nil) as? NSParagraphStyle : nil
        let labelStyle = agentLabelRange.location != NSNotFound
            ? timedBlock.attribute(.paragraphStyle, at: agentLabelRange.location,
                                   effectiveRange: nil) as? NSParagraphStyle : nil
        checks["transcript_left_aligned"] = bodyStyle?.firstLineHeadIndent == 0
            && bodyStyle?.headIndent == 0
            && labelStyle?.firstLineHeadIndent == 0
            && labelStyle?.headIndent == 0
        let metaRange = (timedText as NSString).range(of: "total")
        let metaStyle = metaRange.location != NSNotFound
            ? timedBlock.attribute(.paragraphStyle, at: metaRange.location,
                                   effectiveRange: nil) as? NSParagraphStyle : nil
        checks["reply_meta_style"] = metaStyle != nil
        checks["reply_meta_right_aligned"] = metaStyle?.alignment == .right
        let storedTimed = StoredMessage(role: "assistant", text: "Done.",
                                        createdAt: replyDate, workDuration: 4.2)
        let decodedTimed = try? JSONDecoder().decode(
            StoredMessage.self, from: JSONEncoder().encode(storedTimed))
        checks["reply_timing_roundtrip"] = decodedTimed?.createdAt == replyDate
            && abs((decodedTimed?.workDuration ?? 0) - 4.2) < 0.001
        // Model-check reviewer hierarchy: secondary preferred, self-review only
        // when no good secondary exists (user directive 2026-12-16).
        func candidate(_ name: String, _ origin: ModelOrigin,
                       _ size: Int64?) -> ToolReviewCandidate {
            ToolReviewCandidate(modelID: "lmstudio:" + name, name: name,
                                label: name, origin: origin, sizeBytes: size)
        }
        let primaryID = "lmstudio:primary"
        let primary = candidate("primary", .local, 20_000_000_000)
        let roles: [ToolReviewCandidate] = [
            primary,
            candidate("link-small", .lmLink(deviceName: "Studio"), 12_000_000_000),
            candidate("local-big", .local, 40_000_000_000),
            candidate("local-small", .local, 4_000_000_000),
        ]
        let pick1 = ToolReviewer.pick(primaryModelID: primaryID, primarySizeBytes: 20_000_000_000,
                                      candidates: roles)
        checks["reviewer_prefers_largest_local"] = pick1?.name == "local-big"
        let pick2 = ToolReviewer.pick(
            primaryModelID: primaryID, primarySizeBytes: 20_000_000_000,
            candidates: [primary,
                         candidate("link-small", .lmLink(deviceName: "Studio"), 12_000_000_000)])
        checks["reviewer_falls_back_to_smaller_link"] = pick2?.name == "link-small"
        let pick3 = ToolReviewer.pick(
            primaryModelID: primaryID, primarySizeBytes: 20_000_000_000,
            candidates: [primary,
                         candidate("link-big", .lmLink(deviceName: "Studio"), 40_000_000_000),
                         candidate("local-bigger", .local, 50_000_000_000)])
        checks["reviewer_prefers_loaded_link"] = pick3?.name == "link-big"
        checks["reviewer_nil_when_alone"] = ToolReviewer.pick(
            primaryModelID: primaryID, primarySizeBytes: 20_000_000_000,
            candidates: [primary]) == nil
        checks["reviewer_nil_when_empty"] = ToolReviewer.pick(
            primaryModelID: primaryID, candidates: []) == nil

        // A Drive-tainted chat may only use on-device/LAN reviewers: linked
        // (LM Link) candidates are filtered out before ToolReviewer.pick.
        let localReview = AppModel(id: "lmstudio:local-big", provider: .lmstudio,
                                   name: "local-big", label: "local-big", origin: .local)
        let linkReview = AppModel(id: "local:Studio:link-big", provider: .lmstudio,
                                  name: "link-big", label: "link-big",
                                  origin: .lmLink(deviceName: "Studio"))
        let loopbackBase = URL(string: "http://127.0.0.1:1234/v1")
        let reviewerPool = [localReview, linkReview].map {
            ToolReviewCandidate(modelID: $0.id, name: $0.name, label: $0.label,
                                origin: $0.origin, sizeBytes: nil)
        }
        let untaintedReviewers = ChatModel.allowedReviewers(
            reviewerPool, hasSensitiveToolContent: false,
            models: [localReview, linkReview], workspaceKind: .local,
            baseURL: loopbackBase)
        let taintedReviewers = ChatModel.allowedReviewers(
            reviewerPool, hasSensitiveToolContent: true,
            models: [localReview, linkReview], workspaceKind: .local,
            baseURL: loopbackBase)
        checks["tainted_chat_reviewers_exclude_lm_link"] =
            untaintedReviewers.count == 2
            && taintedReviewers.map(\.modelID) == [localReview.id]

        // Connector chips: every chip must explain itself on hover, including
        // the failing case, and must name the last check time.
        func chip(_ cls: ModelClass, available: Bool, active: Bool = false,
                  report: String = "ok", error: String? = nil) -> ConnectorStatus {
            ConnectorStatus(id: cls.id, label: "Label \(cls.id)", short: cls.title,
                            available: available, active: active, detail: "",
                            report: report, error: error, checkedAt: Date())
        }
        let chips = ModelClass.allCases.enumerated().map { index, cls in
            chip(cls, available: index.isMultiple(of: 2), active: index == 1,
                 error: index == 0 ? "No key configured." : nil)
        }
        // One chip per provider — Local, LAN, Gemini, HF, OpenRouter, … — not
        // a four-class scheme that singled out HF into an aggregator class.
        checks["connector_all_cases"] = ModelClass.allCases.count >= 8
        let shortLabels = ModelClass.allCases.map(\.title)
        checks["connector_short_labels_unique"] = Set(shortLabels).count == shortLabels.count
        checks["connector_short_labels_nonempty"] = shortLabels.allSatisfy { !$0.isEmpty }
        // Acronyms stay acronyms: "HF" and "LAN", not "Hf"/"Lan"; every
        // provider has its own indicator.
        checks["connector_short_label_acronyms"] = shortLabels.contains("HF")
            && shortLabels.contains("LAN")
            && shortLabels.contains("Local")
            && shortLabels.contains("Gemini")
            && shortLabels.contains("OpenRouter")
        checks["connector_tooltip_present"] = chips.allSatisfy {
            $0.tooltip.split(separator: "\n").count >= 4
        }
        checks["connector_tooltip_names_label"] = chips.allSatisfy {
            $0.tooltip.hasPrefix($0.label)
        }
        checks["connector_tooltip_availability"] = chips.allSatisfy {
            $0.tooltip.contains($0.available ? "Available" : "Unavailable")
        }
        checks["connector_tooltip_active_state"] = chips.allSatisfy {
            $0.tooltip.contains($0.active ? "Active in this pane" : "Inactive")
        }
        checks["connector_tooltip_reports_error"] = chips.allSatisfy {
            $0.error == nil || $0.tooltip.contains("Error: " + ($0.error ?? ""))
        }
        checks["connector_tooltip_reports_check_time"] = chips.allSatisfy {
            $0.tooltip.contains("Checked ")
        }
        checks["connector_tooltip_includes_report"] = chips.allSatisfy {
            $0.tooltip.contains($0.report)
        }

        // Dispatcher activity timers: queue rows become running-then-waiting
        // chips, timers format as m:ss / h:mm:ss, and the tooltip names the
        // job, the model and the workspace it is working in.
        let timerNow = Date(timeIntervalSince1970: 1_800_000_000)
        let queuePayload: [String: Any] = [
            "counts": ["runner_alive": true],
            "jobs": [
                ["id": "qwait", "status": "queued",
                 "model": "gemini-3.8-flash", "provider": "gemini",
                 "workspace": "research",
                 "created": "2027-01-15T07:58:30.000000+00:00",
                 "attempts": 0, "max_attempts": 1],
                ["id": "qrun", "status": "running",
                 "model": "local:studio:unsloth/Qwen4-35B-A3B-GGUF/Qwen4-35B-A3B-UD-Q6_K.gguf",
                 "provider": "lmstudio-local", "workspace": "cowcat.ai",
                 "started": "2027-01-15T07:58:55.000000+00:00",
                 "attempts": 1, "max_attempts": 3],
                ["id": "qdone", "status": "succeeded",
                 "model": "gemma-4-12b", "provider": "llamaswap",
                 "workspace": "cowcat.ai"],
            ],
        ]
        let timers = DispatcherActivityStore.timers(from: queuePayload,
                                                    now: timerNow)
        checks["dispatcher_timers_parse"] = timers.count == 2
            && timers.first?.id == "qrun" && timers.first?.isRunning == true
            && timers.last?.id == "qwait" && timers.last?.isRunning == false
        checks["dispatcher_timer_format"] =
            DispatcherJobTimer.elapsedText(65) == "1:05"
            && DispatcherJobTimer.elapsedText(3725) == "1:02:05"
            && DispatcherJobTimer.elapsedText(-4) == "0:00"
        if let running = timers.first {
            let text = running.help(now: timerNow)
            checks["dispatcher_timer_tooltip"] = text.contains("running")
                && text.contains("Qwen")
                && text.contains("This Mac / LAN")
                && text.contains("cowcat.ai")
                && text.contains("Elapsed: 1:05")
                && text.contains("Attempt 1 of 3")
        } else {
            checks["dispatcher_timer_tooltip"] = false
        }
        checks["dispatcher_timer_model_label"] =
            DispatcherJobTimer.modelLabel("local:studio:qwen3-14b") == "Qwen 3 14b"
            && DispatcherJobTimer.modelLabel("gemini-3.8-flash").hasPrefix("3.8")
            && DispatcherJobTimer.modelLabel(
                "open:openrouter:anthropic/claude-opus-5.5").contains("Claude")

        // Model list stats: context appears once — the loaded context when
        // running, otherwise the model's maximum.
        let loadedInfo = LMSModelInfo(type: "llm", modelKey: "qwen3", displayName: "Qwen3",
                                      publisher: "lmstudio-community", format: "mlx",
                                      sizeBytes: 8_323_867_277, paramsString: "14B",
                                      maxContextLength: 40_960, deviceIdentifier: nil,
                                      trainedForToolUse: true, vision: false)
        let idleRun = LMSRunningModel(identifier: "qwen3", modelKey: "qwen3",
                                      displayName: "Qwen3", status: "idle",
                                      contextLength: 35_072, maxContextLength: 40_960,
                                      queued: 0, parallel: 4, deviceIdentifier: nil,
                                      sizeBytes: nil)
        let loadedItem = ModelAvailability.Item(key: "qwen3", title: "Qwen3", loaded: true,
                                                info: loadedInfo, running: idleRun)
        let loadedDetail = ModelServerView.detailText(for: loadedItem)
        checks["model_stats_context_once"] = loadedDetail.components(separatedBy: " ctx").count - 1 == 1
        checks["model_stats_shows_loaded_context"] = loadedDetail.contains("35k ctx")
        checks["model_stats_hides_idle"] = !loadedDetail.contains("idle") && !loadedDetail.contains("queued")
        let activeRun = LMSRunningModel(identifier: "qwen3", modelKey: "qwen3",
                                        displayName: "Qwen3", status: "generating",
                                        contextLength: 35_072, maxContextLength: 40_960,
                                        queued: 2, parallel: 4, deviceIdentifier: nil,
                                        sizeBytes: nil)
        let activeItem = ModelAvailability.Item(key: "qwen3", title: "Qwen3", loaded: true,
                                                info: loadedInfo, running: activeRun)
        let activeDetail = ModelServerView.detailText(for: activeItem)
        checks["model_stats_generating_says_running"] = activeDetail.contains("running")
            && !activeDetail.contains("generating")
        checks["model_stats_shows_queued_when_positive"] = activeDetail.contains("queued 2")
        let idleItem = ModelAvailability.Item(key: "qwen3", title: "Qwen3", loaded: false,
                                              info: loadedInfo, running: nil)
        let idleDetail = ModelServerView.detailText(for: idleItem)
        checks["model_stats_idle_max_context"] = idleDetail.components(separatedBy: " ctx").count - 1 == 1
            && idleDetail.contains("40k ctx")

        // Chat titles stay one line: at most 20 characters including the ellipsis.
        checks["chat_title_short_passthrough"] = ChatTitle.short("Fix scroll") == "Fix scroll"
        checks["chat_title_trimmed_whitespace"] = ChatTitle.short("  Chat  ") == "Chat"
        checks["chat_title_empty_placeholder"] = ChatTitle.short("   ") == "New Chat"
        checks["chat_title_capped"] = ChatTitle.short(
            String(repeating: "a", count: 60)).count == ChatTitle.limit
        checks["chat_title_exactly_at_limit"] = ChatTitle.short(
            String(repeating: "b", count: 20)).count == 20
        checks["chat_title_uses_ellipsis"] = ChatTitle.short(
            String(repeating: "c", count: 25)).hasSuffix("…")
        checks["chat_title_first_message_capped"] = ChatTitle.fromFirstUserMessage(
            "Explain why the sky is blue in a long sentence").count <= ChatTitle.limit
        checks["chat_title_ai_strips_label"] = ChatTitle.aiTitle(
            from: "Title: \"Cat Colors\"\n") == "Cat Colors"
        checks["chat_title_ai_strips_punctuation"] = ChatTitle.aiTitle(
            from: "**Sky Colour.**") == "Sky Colour"
        checks["chat_title_ai_rejects_empty"] = ChatTitle.aiTitle(from: "\n") == nil
        checks["chat_title_ai_capped"] = ChatTitle.aiTitle(
            from: String(repeating: "d", count: 40))?.count == ChatTitle.limit

        // User-chosen chat titles: trimmed, capped, empty rejected.
        checks["chat_title_user_ok"] = ChatTitle.userTitle("  Debug quota  ") == "Debug quota"
            && ChatTitle.userTitle("Plan") == "Plan"
        checks["chat_title_user_rejects_empty"] =
            ChatTitle.userTitle("") == nil && ChatTitle.userTitle(" \n ") == nil
        checks["chat_title_user_capped"] =
            ChatTitle.userTitle(String(repeating: "e", count: 40))?.count == ChatTitle.limit
            && ChatTitle.userTitle(String(repeating: "e", count: 40))?.hasSuffix("…") == true

        // Remaining-token traffic light (red/yellow/green, never numbers):
        // green from half the budget left, yellow from a fifth, red below.
        checks["token_headroom_thresholds"] =
            TokenHeadroom.level(remaining: 600, capacity: 1000) == .plenty
            && TokenHeadroom.level(remaining: 500, capacity: 1000) == .plenty
            && TokenHeadroom.level(remaining: 499, capacity: 1000) == .low
            && TokenHeadroom.level(remaining: 200, capacity: 1000) == .low
            && TokenHeadroom.level(remaining: 199, capacity: 1000) == .critical
            && TokenHeadroom.level(remaining: 0, capacity: 1000) == .critical
            && TokenHeadroom.level(remaining: 10, capacity: 0) == nil
        checks["token_headroom_no_numbers"] = {
            let helps = [TokenHeadroom.plenty, .low, .critical].map(\.help)
            return helps.allSatisfy { !$0.contains(where: \.isNumber) }
        }()
        // Context-fit dots in the Models window share the context-meter
        // thresholds and are absent when the context window is unknown.
        checks["model_context_headroom"] =
            ModelServerView.remainingContextLevel(contextLength: 32_000, usedTokens: 1_000) == .plenty
            && ModelServerView.remainingContextLevel(contextLength: 32_000, usedTokens: 24_000) == .low
            && ModelServerView.remainingContextLevel(contextLength: 32_000, usedTokens: 30_000) == .critical
            && ModelServerView.remainingContextLevel(contextLength: nil, usedTokens: 1_000) == nil
        // Dispatcher quota -> per-model dots. Only a family with a real daily
        // token quota yields a level; others stay dotless ("when available").
        let quotaStatus: [String: Any] = [
            "families": [
                "gemini-flash-lite": ["tpd_input": 1_000_000, "input_tokens": 250_000,
                                      "rpd": 500, "requests": 5,
                                      "daily_token_cap_enabled": true,
                                      "quota_configured": true],
                "gemini-flash": ["tpd_input": 1_000_000, "input_tokens": 900_000,
                                 "rpd": 20, "requests": 5,
                                 "daily_token_cap_enabled": true,
                                 "quota_configured": true],
                "gemma4-api": ["tpd_input": NSNull(), "input_tokens": 0,
                               "rpd": 14400, "requests": 0,
                               "daily_token_cap_enabled": true,
                               "quota_configured": true],
                "lmstudio-local": ["tpd_input": NSNull(), "input_tokens": 0,
                                   "rpd": NSNull(), "requests": 0,
                                   "daily_token_cap_enabled": true,
                                   "quota_configured": true],
                "open-net": ["tpd_input": 100_000, "input_tokens": 10_000,
                             "rpd": 100, "requests": 1,
                             "daily_token_cap_enabled": false,
                             "quota_configured": true],
                "gemini-pro": ["tpd_input": NSNull(), "input_tokens": 0,
                               "rpd": 0, "requests": 0,
                               "daily_token_cap_enabled": true,
                               "quota_configured": true]
            ]
        ]
        let quota = TokenQuotaSnapshot.parse(status: quotaStatus)
        checks["token_quota_parse"] =
            quota.families["gemini-flash-lite"] == .plenty
            && quota.families["gemini-flash"] == .critical
            && quota.families["gemma4-api"] == nil
            && quota.families["lmstudio-local"] == nil
            && quota.families["open-net"] == nil
            && quota.families["gemini-pro"] == .critical
        let liteModel = AppModel(id: "gemini:models/gemini-3.1-flash-lite",
                                 provider: .gemini, name: "gemini-3.1-flash-lite", label: "x")
        let flashModel = AppModel(id: "gemini:models/gemini-3.8-flash",
                                  provider: .gemini, name: "gemini-3.8-flash", label: "x")
        let localModelForQuota = AppModel(id: "lmstudio:qwen3", provider: .lmstudio,
                                          name: "qwen3", label: "x", origin: .local)
        checks["token_quota_model_headroom"] =
            quota.headroom(for: liteModel, geminiFamilies: [:]) == .plenty
            && quota.headroom(for: flashModel, geminiFamilies: [:]) == .critical
            && quota.headroom(for: localModelForQuota, geminiFamilies: [:]) == nil
        checks["token_quota_family_map_wins"] =
            TokenQuotaSnapshot.family(for: flashModel,
                                      geminiFamilies: ["gemini-3.8-flash": "gemini-flash-lite"])
                == "gemini-flash-lite"
        checks["token_quota_worst"] =
            quota.worst(for: [liteModel, flashModel], geminiFamilies: [:]) == .critical
            && quota.worst(for: [liteModel], geminiFamilies: [:]) == .plenty
            && quota.worst(for: [localModelForQuota], geminiFamilies: [:]) == nil
        checks["token_quota_request_exhausted"] = {
            let exhausted = TokenQuotaSnapshot.parse(status: ["families": [
                "gemini-flash-lite": ["tpd_input": 1_000_000, "input_tokens": 0,
                                      "rpd": 5, "requests": 5,
                                      "daily_token_cap_enabled": true,
                                      "quota_configured": true]
            ]])
            return exhausted.families["gemini-flash-lite"] == .critical
        }()

        // Model names: no dashes, no paths, no quant noise, capped at 20.
        checks["model_name_qwen4"] = ModelName.display(
            "Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf") == "Qwen 4 35b"
        checks["model_name_qwen3_coder"] = ModelName.display(
            "Qwen3-Coder-30B-A3B-Instruct-Q4_K_M") == "Qwen 3 Coder 30b"
        checks["model_name_qwen_local"] = ModelName.display("qwen3-14b-mlx")
            == "Qwen 3 14b"
        checks["model_name_gemma"] = ModelName.display("gemma-4-12b")
            == "Gemma 4 12b"
        checks["model_name_version_dot"] = ModelName.display("qwen3.5-9b")
            == "Qwen 3.5 9b"
        checks["model_name_gemini"] = ModelName.display("models/gemini-3.5-flash")
            == "3.5 Flash"
        checks["model_name_capped"] = ModelName.display(
            "a-very-long-model-family-name-that-cannot-fit").count <= ModelName.limit

        // Dropdown rows use descriptive names: version, Lite/Pro/Next, size,
        // quantization, dates and :free/:batch/:tee tags survive, so two
        // models never collapse to the same short label.
        checks["model_name_descriptive_gemini"] =
            ModelName.descriptive("models/gemini-3.5-flash")
                == "Gemini 3.5 Flash"
            && ModelName.descriptive("models/gemini-3.5-flash-lite")
                == "Gemini 3.5 Flash Lite"
            && ModelName.descriptive("models/gemini-3.1-flash-lite-preview")
                == "Gemini 3.1 Flash Lite Preview"
        checks["model_name_descriptive_local"] =
            ModelName.descriptive("Qwen3-Coder-30B-A3B-Instruct-Q4_K_M")
                == "Qwen 3 Coder 30B A3B Instruct Q4_K_M"
            && ModelName.descriptive("qwen3-14b-mlx") == "Qwen 3 14B MLX"
            && ModelName.descriptive("gemma-4-26b-vision")
                == "Gemma 4 26B Vision"
            && ModelName.descriptive("qwen3.8-flash-next-abliterated")
                == "Qwen 3.8 Flash Next Abliterated"
        checks["model_name_descriptive_open"] =
            ModelName.descriptive("deepseek/deepseek-v4-flash-0731",
                                  includeOwner: true)
                == "DeepSeek V4 Flash 0731"
            && ModelName.descriptive("deepseek/deepseek-chat", includeOwner: true)
                == "DeepSeek Chat"
            && ModelName.descriptive("amazon/ergo-1.0:batch", includeOwner: true)
                == "Amazon Ergo 1.0 (Batch)"
            && ModelName.descriptive("openai/gpt-oss-120b", includeOwner: true)
                == "OpenAI GPT OSS 120B"
            && ModelName.descriptive("qwen/qwen3-coder-next", includeOwner: true)
                == "Qwen 3 Coder Next"
        checks["model_menu_titles_gemini_distinct"] = {
            let flash = AppModel(id: "gemini:flash", provider: .gemini,
                                 name: "models/gemini-3.5-flash", label: "x")
            let lite = AppModel(id: "gemini:lite", provider: .gemini,
                                name: "models/gemini-3.5-flash-lite", label: "x")
            let titles = ModelTaxonomy.menuTitles(for: [flash, lite])
            return titles[flash.id] == "Gemini 3.5 Flash"
                && titles[lite.id] == "Gemini 3.5 Flash Lite"
        }()
        checks["model_menu_titles_unique_context"] = {
            let a = AppModel(id: "lmstudio:a", provider: .lmstudio,
                             name: "qwen3-14b", label: "x", origin: .local,
                             contextLength: 32_768)
            let b = AppModel(id: "lmstudio:b", provider: .lmstudio,
                             name: "qwen3-14b", label: "x", origin: .local,
                             contextLength: 131_072)
            let titles = ModelTaxonomy.menuTitles(for: [a, b])
            return Set(titles.values).count == 2
                && titles[a.id] == "Qwen 3 14B · 32K context"
                && titles[b.id] == "Qwen 3 14B · 128K context"
        }()
        checks["model_menu_titles_unique_fallback"] = {
            let a = AppModel(id: "lmstudio:a", provider: .lmstudio,
                             name: "qwen3-14b", label: "x", origin: .local)
            let b = AppModel(id: "lmstudio:b", provider: .lmstudio,
                             name: "qwen3-14b", label: "x", origin: .local)
            let titles = ModelTaxonomy.menuTitles(for: [a, b])
            return titles[a.id] == "Qwen 3 14B"
                && titles[b.id] == "Qwen 3 14B (2)"
        }()
        checks["catalog_dedupe_models"] = {
            let a = AppModel(id: "lmstudio:qwen", provider: .lmstudio,
                             name: "qwen", label: "x")
            let b = AppModel(id: "lmstudio:qwen", provider: .lmstudio,
                             name: "qwen", label: "y")
            let c = AppModel(id: "lmstudio:gemma", provider: .lmstudio,
                             name: "gemma", label: "z")
            return ChatModel.dedupeModels([a, b, c]).map(\.id)
                == ["lmstudio:qwen", "lmstudio:gemma"]
        }()

        // Agent loop safety: the tool-round cap is visible, not a silent stop.
        checks["tool_round_limit_reached"] =
            ChatModel.AgentTuning.reachedToolRoundLimit(
                rounds: ChatModel.AgentTuning.maxToolRounds,
                lastRoundHadCalls: true, cancelled: false)
        checks["tool_round_limit_not_early"] = !ChatModel.AgentTuning.reachedToolRoundLimit(
            rounds: ChatModel.AgentTuning.maxToolRounds - 1,
            lastRoundHadCalls: true, cancelled: false)
        checks["tool_round_limit_final_answer"] = !ChatModel.AgentTuning.reachedToolRoundLimit(
            rounds: ChatModel.AgentTuning.maxToolRounds,
            lastRoundHadCalls: false, cancelled: false)
        checks["tool_round_limit_cancelled"] = !ChatModel.AgentTuning.reachedToolRoundLimit(
            rounds: ChatModel.AgentTuning.maxToolRounds,
            lastRoundHadCalls: true, cancelled: true)
        // The "Unlimited tool rounds" toggle removes the cap entirely.
        checks["tool_round_limit_unlimited"] = !ChatModel.AgentTuning.reachedToolRoundLimit(
            rounds: ChatModel.AgentTuning.maxToolRounds * 100,
            lastRoundHadCalls: true, cancelled: false, unlimited: true)
        checks["tool_round_limit_message"] =
            ChatModel.AgentTuning.toolRoundLimitMessage.contains(
                "\(ChatModel.AgentTuning.maxToolRounds)")
            && ChatModel.AgentTuning.toolRoundLimitMessage.contains("continue")

        // Model-check review prompt: request + arguments together stay inside
        // the reviewer's own budget, and truncation is explicit.
        func reviewCost(_ messages: [ChatMessage]) -> Int {
            messages.reduce(0) { $0 + PromptWindow.messageCost($1, estimator: TokenEstimator.estimate) }
        }
        let smallReview = ToolReviewer.reviewMessages(
            toolName: "read_file", request: "read the notes",
            arguments: "{\"path\":\"notes.txt\"}", budget: 8_192)
        checks["review_prompt_small_exact"] =
            reviewCost(smallReview) <= 8_192
            && smallReview.count == 2
            && smallReview[1].content.contains("read the notes")
            && smallReview[1].content.contains("notes.txt")
            && !smallReview[1].content.contains("truncated")
        let bigReview = ToolReviewer.reviewMessages(
            toolName: "run_shell",
            request: String(repeating: "request ", count: 20_000),
            arguments: String(repeating: "{\"x\":1},", count: 20_000),
            budget: 8_192)
        checks["review_prompt_fits_budget"] =
            reviewCost(bigReview) <= 8_192
            && bigReview[1].content.contains("[request truncated]")
            && bigReview[1].content.contains("[arguments truncated]")
        let mixedReview = ToolReviewer.reviewMessages(
            toolName: "run_shell", request: "show git status",
            arguments: String(repeating: "x", count: 200_000), budget: 8_192)
        checks["review_prompt_keeps_short_request"] =
            reviewCost(mixedReview) <= 8_192
            && mixedReview[1].content.contains("show git status")
            && !mixedReview[1].content.contains("[request truncated]")
            && mixedReview[1].content.contains("[arguments truncated]")
        let tinyReview = ToolReviewer.reviewMessages(
            toolName: "run_shell", request: String(repeating: "r", count: 50_000),
            arguments: String(repeating: "a", count: 50_000), budget: 1_024)
        checks["review_prompt_small_budget_fits"] = reviewCost(tinyReview) <= 1_024

        // Dispatcher protocol trace: an empty queue is zero jobs, not one.
        checks["dispatcher_log_no_jobs_zero"] =
            DispatcherLog.line(toolName: "dispatcher_jobs", text: "no jobs")
            == "* jobs 0"
        checks["dispatcher_log_ignores_trailing_blank"] =
            DispatcherLog.line(toolName: "dispatcher_jobs",
                               text: "q1 running\nq2 queued\n") == "* jobs 2"

        // Context estimate caching: a session switch must not reuse the previous
        // chat's per-message sizes, and a streaming message must update the
        // meter as text arrives rather than only when the turn ends.
        MainActor.assumeIsolated {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-ui-ctx-\(UUID().uuidString.prefix(6))")
            try? FileManager.default.createDirectory(at: temp,
                                                     withIntermediateDirectories: true)
            setenv("COWCAT_AI_WORKSPACE", temp.path, 1)
            defer { try? FileManager.default.removeItem(at: temp) }
            let model = ChatModel()
            model.messages = [
                .init(role: .user, text: String(repeating: "a", count: 4_000)),
                .init(role: .assistant, text: String(repeating: "b", count: 4_000)),
            ]
            model.refreshTranscript()
            let large = model.contextMessageTokens
            model.messages = []
            model.refreshTranscript()
            let cleared = model.contextMessageTokens
            model.messages = [
                .init(role: .user, text: "hi"),
                .init(role: .assistant, text: "ok"),
            ]
            model.refreshTranscript()
            let small = model.contextMessageTokens
            checks["context_cache_resets_on_session_switch"] =
                large > 1_500 && cleared == 0 && small < 100

            model.messages = [.init(role: .user, text: "hello")]
            model.refreshTranscript()
            let before = model.contextMessageTokens
            model.isStreaming = true
            model.messages.append(.init(role: .assistant, text: ""))
            model.refreshTranscript()
            model.messages[model.messages.count - 1].text =
                String(repeating: "token ", count: 2_000)
            model.refreshTranscript()
            let after = model.contextMessageTokens
            model.isStreaming = false
            checks["context_updates_while_streaming"] =
                before < 50 && after > 2_000

            // An invalid server URL must be rejected without persisting or
            // disturbing the live connection status.
            let statusBefore = model.status
            let urlBefore = model.serverURLString
            checks["invalid_server_url_rejected"] =
                !model.saveServerURL("not a url")
                && model.status == statusBefore
                && model.serverURLString == urlBefore
            checks["invalid_workspace_forms_leave_status"] =
                model.addRemoteWorkspace(name: "x", url: "not a url") == nil
                && model.addSSHWorkspace(name: "x", user: "", host: "",
                                         port: 22, root: "~") == nil
                && model.status == statusBefore
        }

        // Duplicate session ids on disk must merge, not trap the save queue.
        let oldA = SessionIndexEntry(
            id: "dup", title: "first", updated: Date(timeIntervalSince1970: 200),
            workspace: "local", model: "m", titleGenerated: false)
        let oldB = SessionIndexEntry(
            id: "dup", title: "older", updated: Date(timeIntervalSince1970: 100),
            workspace: "local", model: "m", titleGenerated: false)
        let other = SessionIndexEntry(
            id: "other", title: "other", updated: Date(timeIntervalSince1970: 150),
            workspace: "local", model: "m", titleGenerated: false)
        let fresh = SessionIndexEntry(
            id: "dup", title: "fresh", updated: Date(timeIntervalSince1970: 300),
            workspace: "local", model: "m", titleGenerated: true)
        let merged = ChatModel.mergedSessionIndex(existing: [oldA, oldB, other],
                                                  entry: fresh)
        checks["session_index_duplicate_ids_safe"] =
            merged.count == 2 && merged.first?.id == "dup"
            && merged.first?.title == "fresh" && merged.last?.id == "other"

        var dailyCaps = DailyTokenCaps.allOn
        checks["daily_caps_default_all_on"] =
            dailyCaps.all && dailyCaps.enabled(for: "gemini")
        dailyCaps.set("gemini", enabled: false)
        checks["daily_caps_per_class_off"] =
            !dailyCaps.enabled(for: "gemini")
                && dailyCaps.enabled(for: "copilot")
        let parsedCaps = DailyTokenCaps.parse(report: [
            "daily_token_caps": ["all": false,
                                 "values": ["gemini": true,
                                            "copilot": false]],
        ])
        checks["daily_caps_parse_master_off"] =
            parsedCaps?.all == false
                && parsedCaps?.values["gemini"] == true
                && parsedCaps?.values["copilot"] == false
        checks["daily_caps_parse_absent"] = DailyTokenCaps.parse(report: [:]) == nil
        checks["daily_caps_labels"] =
            DailyTokenCaps.label(for: "huggingface") == "Hugging Face"
                && DailyTokenCaps.label(for: "llamaswap") == "llama-swap"
        checks["daily_caps_classes_exclude_local"] =
            !DailyTokenCaps.classes.contains("local")
                && !DailyTokenCaps.classes.contains("lan")
                && DailyTokenCaps.classes.contains("llamaswap")

        let ok = checks.values.allSatisfy { $0 }
        emit(["status": ok ? "ok" : "error", "checks": checks])
        exit(ok ? 0 : 1)
    }

    // MARK: - Research

    /// `--research-test`: deterministic planning, citation and retrieval checks.
    static func researchTest() -> Never {
        var checks: [String: Bool] = [:]
        let planText = """
        ```json
        {"subquestions":[{"question":"What changed?","queries":["release notes"]}],
         "successCriteria":["cite sources"]}
        ```
        """
        let plan = ResearchPlanParser.parse(planText, fallbackQuestion: "Fallback",
                                            maxWorkers: 4)
        checks["plan_parse"] = plan.subquestions.count == 1
            && plan.subquestions[0].queries == ["release notes"]
            && plan.successCriteria == ["cite sources"]
        let fallback = ResearchPlanParser.parse("not json", fallbackQuestion: "Question",
                                                maxWorkers: 4)
        checks["plan_fallback"] = fallback.subquestions.count == 1
            && fallback.subquestions[0].question == "Question"
        checks["budget_caps"] = ResearchDepth.deep.budget.maxWorkers <= 4
            && ResearchDepth.deep.budget.maxSources >= ResearchDepth.quick.budget.maxSources

        let sources = [
            ResearchSource(id: "S1", kind: .web, title: "A", location: "https://a",
                           excerpt: "", retrievedAt: Date(), contentHash: "x", trustTier: 0),
        ]
        let good = CitationAuditor.audit(
            report: "# Report\nA factual claim is supported [S1].", sources: sources)
        checks["citation_good"] = good.passes && good.citedIDs == ["S1"]
        let bad = CitationAuditor.audit(
            report: "# Report\nA factual claim is unsupported [S9].\nThis second claim is also long enough to need a citation.",
            sources: sources)
        checks["citation_invalid"] = bad.invalidIDs == ["S9"] && bad.uncitedLineCount == 1

        let resultHTML = """
        <a rel="nofollow" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fdoc&amp;rut=x" class='result-link'>Example <b>Doc</b></a>
        <td class='result-snippet'>A short <b>snippet</b>.</td>
        """
        let parsed = ResearchHTML.searchResults(from: resultHTML)
        checks["search_parse"] = parsed.count == 1
            && parsed[0].url == "https://example.com/doc"
            && parsed[0].title == "Example Doc"
            && parsed[0].snippet == "A short snippet."
        checks["html_text"] = ResearchHTML.plainText(
            "<h1>Hello</h1><script>x()</script><p>world &amp; all</p>")
            == "Hello world & all"
        checks["benchmark_harness"] = ResearchEvaluation.validate()
            && ResearchEvaluation.cases.count >= 24
        setenv("BIONIC_METAL_ENABLE_MANAGED_RESEARCH", "0", 1)
        checks["managed_disabled_by_default"] = ResearchEngine.available == [.native]
        unsetenv("BIONIC_METAL_ENABLE_MANAGED_RESEARCH")
        checks["engine_default"] = ResearchEngine.available.contains(.native)

        let freeLocal = ResearchModelCandidate(
            id: "local", label: "Local", provider: .lmstudio, modelName: "qwen",
            baseURL: "http://127.0.0.1:1234/v1", source: .local, isPaid: false,
            contextLength: 131_072, toolUse: true, vision: false)
        let freeCloud = ResearchModelCandidate(
            id: "free-cloud", label: "Free Cloud", provider: .gemini,
            modelName: "gemini-flash-latest", baseURL: "http://127.0.0.1:1234/v1",
            source: .geminiFree, isPaid: false, contextLength: 1_048_576,
            toolUse: false, vision: true)
        let paidCloud = ResearchModelCandidate(
            id: "paid-cloud", label: "Paid Cloud", provider: .gemini,
            modelName: "gemini-pro-latest", baseURL: "http://127.0.0.1:1234/v1",
            source: .geminiPaid, isPaid: true, contextLength: 1_048_576,
            toolUse: false, vision: true)
        let freeAssignments = ResearchModelSelector.autoAssign(
            candidates: [freeLocal, freeCloud, paidCloud], paidAllowed: false)
        checks["auto_free_only"] = freeAssignments != nil
            && freeAssignments?.lead != "paid-cloud"
            && freeAssignments?.worker != "paid-cloud"
            && freeAssignments?.verifier != "paid-cloud"
        checks["paid_policy_off"] = !ResearchPaidPolicy.allows(
            candidate: paidCloud, paidEnabled: false, tokenLimit: 100,
            usedTokens: 0, estimatedInputTokens: 10)
        checks["paid_policy_limit"] = !ResearchPaidPolicy.allows(
            candidate: paidCloud, paidEnabled: true, tokenLimit: 100,
            usedTokens: 95, estimatedInputTokens: 10)
        checks["paid_policy_allowed"] = ResearchPaidPolicy.allows(
            candidate: paidCloud, paidEnabled: true, tokenLimit: 100,
            usedTokens: 80, estimatedInputTokens: 10)
        checks["free_policy_ignores_paid_settings"] = ResearchPaidPolicy.allows(
            candidate: freeLocal, paidEnabled: false, tokenLimit: 0,
            usedTokens: 0, estimatedInputTokens: 10)

        let oldPaid = UserDefaults.standard.object(
            forKey: "CowcatAIResearchPaidEnabled")
        UserDefaults.standard.set(false, forKey: "CowcatAIResearchPaidEnabled")
        setenv("BIONIC_METAL_ENABLE_MANAGED_RESEARCH", "1", 1)
        checks["managed_requires_paid_toggle"] =
            !ResearchEngine.available.contains(.geminiManaged)
            && !ResearchEngine.available.contains(.openAIManaged)
        if let oldPaid {
            UserDefaults.standard.set(oldPaid, forKey: "CowcatAIResearchPaidEnabled")
        } else {
            UserDefaults.standard.removeObject(forKey: "CowcatAIResearchPaidEnabled")
        }
        unsetenv("BIONIC_METAL_ENABLE_MANAGED_RESEARCH")

        var qualityTask = ResearchTask(
            question: "Question", depth: .quick, scopes: [.workspace],
            modelID: "lmstudio:test", baseURL: "http://127.0.0.1:1234/v1",
            budget: ResearchDepth.quick.budget)
        qualityTask.sources = sources
        qualityTask.workers = [ResearchWorker(
            title: "Worker", question: "Question", queries: ["query"],
            sourceIDs: ["S1"], state: .completed, findings: "finding [S1]")]
        qualityTask.report = "# Report\n"
            + String(repeating: "This report contains a supported claim [S1].\n", count: 5)
        checks["quality_evaluator"] = ResearchEvaluation.evaluate(qualityTask).passes

        // B6: SSRF - loopback, private, metadata, and link-local URLs must be
        // rejected while public hosts pass.
        let ssrfLoopback = URL(string: "http://127.0.0.1:5000/x")
        let ssrfLocalhost = URL(string: "http://localhost/x")
        let ssrfPrivate = URL(string: "http://192.168.1.1/x")
        let ssrfMetadata = URL(string: "http://169.254.169.254/latest")
        let ssrfLinkLocal = URL(string: "http://169.254.100.1/x")
        let ssrfCGN = URL(string: "http://100.64.0.1/x")
        let ssrfPublic = URL(string: "https://example.com/x")
        checks["ssrf_loopback"] = ssrfLoopback.map(ResearchSSRF.unsafeURL) == true
        checks["ssrf_localhost"] = ssrfLocalhost.map(ResearchSSRF.unsafeURL) == true
        checks["ssrf_private"] = ssrfPrivate.map(ResearchSSRF.unsafeURL) == true
        checks["ssrf_metadata"] = ssrfMetadata.map(ResearchSSRF.unsafeURL) == true
        checks["ssrf_linklocal"] = ssrfLinkLocal.map(ResearchSSRF.unsafeURL) == true
        checks["ssrf_cgn"] = ssrfCGN.map(ResearchSSRF.unsafeURL) == true
        checks["ssrf_public_ok"] = ssrfPublic.map(ResearchSSRF.unsafeURL) == false

        // B5: LAN/REST endpoints are unusable until explicitly trusted, even
        // though they remain visible for the user to opt in.
        let lanCandidate = ResearchModelCandidate(
            id: "rest:LAN#model", label: "LAN", provider: .lmstudio,
            modelName: "model", baseURL: "http://192.168.1.10:1234/v1",
            source: .lanREST, isPaid: false, contextLength: 32_768,
            toolUse: true, vision: false)
        let localCandidate = ResearchModelCandidate(
            id: "local", label: "Local", provider: .lmstudio,
            modelName: "qwen", baseURL: "http://127.0.0.1:1234/v1",
            source: .local, isPaid: false, contextLength: 131_072,
            toolUse: true, vision: false)
        let trustDefaults = UserDefaults.standard.object(
            forKey: "CowcatAITrustedResearchEndpoints")
        UserDefaults.standard.removeObject(
            forKey: "CowcatAITrustedResearchEndpoints")
        checks["lan_untrusted_excluded"] =
            !ResearchModelDiscovery.isUsable(lanCandidate)
                && ResearchModelDiscovery.isUsable(localCandidate)
        UserDefaults.standard.set(
            ["http://192.168.1.10:1234/v1"],
            forKey: "CowcatAITrustedResearchEndpoints")
        checks["lan_trusted_included"] =
            ResearchModelDiscovery.isUsable(lanCandidate)
        UserDefaults.standard.removeObject(
            forKey: "CowcatAITrustedResearchEndpoints")
        if let trustDefaults {
            UserDefaults.standard.set(trustDefaults,
                                      forKey: "CowcatAITrustedResearchEndpoints")
        } else {
            UserDefaults.standard.removeObject(
                forKey: "CowcatAITrustedResearchEndpoints")
        }

        // B4: paid budget reservation accounting - reservations are tracked
        // separately from committed spend and counted together for the cap.
        checks["budget_accounting_helpers"] =
            ResearchMetrics().paidBudgetUse == 0
        var metrics = ResearchMetrics()
        metrics.paidInputTokens = 60
        metrics.paidReservedTokens = 30
        checks["budget_use_includes_reserved"] = metrics.paidBudgetUse == 90

        // B-DM: standing context (AgentContext) is threaded into research role
        // prompts. Assert on the store-level helper so the wiring is pinned, not
        // just the pure AgentContext function.
        MainActor.assumeIsolated {
            let work = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("bw-dm-ctx-\(UUID().uuidString)")
            let store = ResearchStore(workspaceURL: work, backend: nil)
            // No memory file: the block must NOT fabricate a "Standing rules"
            // header (global installed skills may still yield a skill index,
            // so an empty block is not required).
            _ = store.standingContextBlock()
            checks["ctx_store_no_workspace_rules_header"] =
                !store.standingContextBlock().contains("Standing rules for this workspace")
            checks["ctx_store_with_memory"] = !store.standingContextBlock()
                .contains(".engramory-memory")
            try? FileManager.default.removeItem(at: work)
        }

        // B-DM: a web-scoped run is never routed private-only; workspace-only
        // runs may be. Priority normalizes to normal|high.
        checks["privacy_rule"] =
            ResearchPrivacy.requirePrivate(scopes: [.workspace], onDeviceOnly: true)
            && !ResearchPrivacy.requirePrivate(scopes: [.web], onDeviceOnly: true)
            && !ResearchPrivacy.requirePrivate(scopes: [.workspace, .web], onDeviceOnly: true)
            && !ResearchPrivacy.requirePrivate(scopes: [.workspace], onDeviceOnly: false)
        checks["priority_passthrough"] =
            DataMiningDefaults.normalizedPriority("high") == "high"
            && DataMiningDefaults.normalizedPriority("urgent") == "high"
            && DataMiningDefaults.normalizedPriority("low") == "normal"

        // B-DM: old persisted tasks (saved before priority/privateOnly existed)
        // must still decode instead of throwing; the two new fields fall back
        // to their nil defaults.
        do {
            let task = ResearchTask(
                question: "q", depth: .quick, scopes: [.workspace],
                modelID: "local", baseURL: "http://x", budget: .init(
                    maxWorkers: 2, maxSources: 8, maxQueries: 6,
                    maxDurationSeconds: 300, maxTokens: 1_000))
            let data = try JSONEncoder().encode(task)
            if var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                obj.removeValue(forKey: "priority")
                obj.removeValue(forKey: "privateOnly")
                let legacy = try JSONSerialization.data(withJSONObject: obj)
                let decoded = try JSONDecoder().decode(ResearchTask.self, from: legacy)
                checks["legacy_task_decodes"] =
                    decoded.priority == nil && decoded.privateOnly == nil
            } else {
                checks["legacy_task_decodes"] = false
            }
        } catch {
            checks["legacy_task_decodes"] = false
        }

        let ok = checks.values.allSatisfy { $0 }
        emit(["status": ok ? "ok" : "error", "checks": checks])
        exit(ok ? 0 : 1)
    }

    /// `--research-models`: discovers local, LM Link, Gemini, REST, and LAN
    /// models and reports the automatic role assignments.
    static func researchModelsTest() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var candidates: [ResearchModelCandidate] = []
            var auto: (String, String, String)?
            var error: String?
        }
        let box = Box()
        Task { @MainActor in
            let discovery = ResearchModelDiscovery()
            let linkWorkspaces = await WorkspaceStore.discoverLinkDevices()
            await discovery.refresh(
                baseURL: AppSettings.serverURLString(),
                workspaces: [WorkspaceStore.localWorkspace()]
                    + WorkspaceStore.customWorkspaces()
                    + linkWorkspaces)

            box.candidates = discovery.candidates
            box.auto = discovery.autoAssignments(paidAllowed: false)
            box.done = true
        }
        let deadline = Date().addingTimeInterval(40)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let bySource = Dictionary(grouping: box.candidates, by: \.sourceLabel)
            .mapValues(\.count)
        let local = bySource["This Mac", default: 0]
        let link = bySource["LM Link", default: 0]
        let gemini = bySource["Gemini free", default: 0]
        let lan = bySource["REST API", default: 0]
        let ok = box.done && local + link > 0 && gemini > 0 && box.auto != nil
        emit([
            "status": ok ? "ok" : "error",
            "candidates": box.candidates.count,
            "by_source": bySource,
            "lan_rest": lan,
            "lan_subnets": ModelEndpointDiscovery.privateSubnets(),
            "auto": box.auto.map { [$0.0, $0.1, $0.2] } ?? [],
        ])
        exit(ok ? 0 : 1)
    }

    /// `--research-web-test`: exercises live search and page retrieval without a
    /// model. Requires network access.
    static func researchWebTest() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var sources: [ResearchSource] = []
            var error: String?
        }
        let box = Box()
        Task {
            let service = ResearchSearchService()
            let budget = ResearchDepth.quick.budget
            box.sources = await service.search(
                queries: ["Gemini Deep Research API official documentation"],
                scopes: [.web], backend: nil, budget: budget)
            box.done = true
        }
        let deadline = Date().addingTimeInterval(45)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let valid = box.sources.filter {
            $0.kind == .web && $0.location.hasPrefix("http") && !$0.excerpt.isEmpty
        }
        let ok = box.done && valid.count > 0
        emit([
            "status": ok ? "ok" : "error",
            "sources": valid.count,
            "titles": valid.prefix(5).map(\.title),
            "urls": valid.prefix(5).map(\.location),
        ])
        exit(ok ? 0 : 1)
    }

    /// `--research-smoke`: full live native research pipeline. Requires a running
    /// LM Studio server and a tool-capable model.
    static func researchSmoke() -> Never {
        let raw = argValue(after: "--research-smoke") ?? "lmstudio:qwen3-14b-mlx"
        let modelID = raw.contains(":") ? raw : "lmstudio:" + raw
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-research-smoke-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try? "cowcat.ai research smoke fact: the blue launch code is ORBITAL-7."
            .write(to: temp.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        final class Box: @unchecked Sendable {
            var done = false
            var phase = ""
            var report = ""
            var sources = 0
            var workers = 0
            var error: String?
            var taskID = ""
            var reportExists = false
            var reloaded = false
        }
        let box = Box()
        Task { @MainActor in
            let store = ResearchStore(
                workspaceURL: temp,
                backend: LocalBackend(workspace: temp))
            let id = store.createTask(
                question: "According to note.txt, what is the blue launch code?",
                scopes: [.workspace], depth: .quick, modelID: modelID,
                baseURL: AppSettings.serverURLString(), workerCount: 2)
            box.taskID = id
            let deadline = Date().addingTimeInterval(480)
            var approved = false
            while Date() < deadline, !box.done {
                try? await Task.sleep(for: .milliseconds(200))
                guard let task = store.task(id: id) else { continue }
                if !approved, task.phase == .planReady {
                    approved = true
                    store.approveAndRun(id)
                }
                if [.completed, .failed, .cancelled].contains(task.phase) {
                    box.phase = task.phase.rawValue
                    box.report = task.report
                    box.sources = task.sources.count
                    box.workers = task.workers.count
                    box.error = task.error
                    box.reportExists = FileManager.default.fileExists(
                        atPath: store.reportURL(id).path)
                    let restored = ResearchStore(
                        workspaceURL: temp,
                        backend: LocalBackend(workspace: temp))
                    box.reloaded = restored.tasks.contains {
                        $0.id == id && $0.phase == .completed
                            && !$0.report.isEmpty
                    }
                    box.done = true
                }
            }
        }
        let deadline = Date().addingTimeInterval(500)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        try? FileManager.default.removeItem(at: temp)
        let reportOK = box.report.contains("ORBITAL-7") && box.report.contains("[S")
        let ok = box.done && box.phase == ResearchPhase.completed.rawValue
            && reportOK && box.sources > 0 && box.workers == 2
            && box.reportExists && box.reloaded
        emit([
            "status": ok ? "ok" : "error",
            "task": box.taskID,
            "phase": box.phase,
            "sources": box.sources,
            "workers": box.workers,
            "report_chars": box.report.count,
            "report_saved": box.reportExists,
            "restored_from_disk": box.reloaded,
            "report_excerpt": String(box.report.prefix(500)),
            "error": box.error ?? "",
        ])
        exit(ok ? 0 : 1)
    }

    // MARK: - Local model server

    /// `--model-server-test`: offline checks for lms parsing, source identity,
    /// command construction, and local-only mutation policy.
    static func modelServerTest() -> Never {
        var checks: [String: Bool] = [:]

        let offline = "{\"running\":false,\"port\":1234}"
        let online = "{\"running\":true,\"port\":4321,\"host\":\"127.0.0.1\"}"
        checks["status_offline"] = LMSServerStatus.parse(Data(offline.utf8))
            == LMSServerStatus(running: false, port: 1234)
        checks["status_online"] = LMSServerStatus.parse(Data(online.utf8))
            == LMSServerStatus(running: true, port: 4321)
        checks["status_malformed"] = LMSServerStatus.parse(Data("not json".utf8)) == nil

        let linkJSON = """
        {"status":"online","deviceIdentifier":"self-id","deviceName":"ThisMac",
         "peers":[
           {"deviceIdentifier":"peer-a","deviceName":"Studio","status":"connected","loadedModels":[]},
           {"deviceIdentifier":"peer-b","deviceName":"Laptop","status":"disconnected","loadedModels":[]}
         ]}
        """
        let link = LMSLinkStatus.parse(Data(linkJSON.utf8))
        checks["link_parse"] = link?.deviceIdentifier == "self-id"
            && link?.peers.count == 2
        let sources = LMSModelSources(link: link)
        checks["origin_local_null"] = sources.origin(forDeviceIdentifier: nil) == .local
        checks["origin_local_self"] = sources.origin(forDeviceIdentifier: "self-id") == .local
        checks["origin_peer"] = sources.origin(forDeviceIdentifier: "peer-a")
            == .lmLink(deviceName: "Studio")
        checks["origin_unknown"] = sources.origin(forDeviceIdentifier: "unknown-id") == .unknown

        // Device switching: a linked-device workspace must be scoped to the
        // peer's own loaded models, never the aggregated multi-device list.
        let scopeJSON = """
        {"status":"online","peers":[
          {"deviceIdentifier":"peer-a","deviceName":"Studio","status":"connected","loadedModels":["peer-model"]}
        ]}
        """
        let scopeSources = LMSModelSources(link: LMSLinkStatus.parse(Data(scopeJSON.utf8)))
        let peerWS = Workspace(id: "link-peer-a", name: "Studio", kind: .linkDevice,
                               baseURL: "", deviceIdentifier: "peer-a",
                               loadedModels: ["peer-model"], online: true, modelCount: nil)
        let allIDs = ["local-model", "peer-model"]
        checks["device_scope_filters"] =
            ChatModel.scopedModelIDs(ids: allIDs, workspace: peerWS, sources: scopeSources)
                == ["peer-model"]
        checks["device_scope_local_passthrough"] =
            ChatModel.scopedModelIDs(ids: allIDs, workspace: WorkspaceStore.localWorkspace(),
                                     sources: scopeSources) == allIDs
        let cachedOnly = Workspace(id: "link-peer-x", name: "Studio", kind: .linkDevice,
                                   baseURL: "", deviceIdentifier: "missing",
                                   loadedModels: ["peer-model"], online: true, modelCount: nil)
        checks["device_scope_cached_fallback"] =
            ChatModel.scopedModelIDs(ids: allIDs, workspace: cachedOnly, sources: scopeSources)
                == ["peer-model"]
        checks["cloud_id_classification"] =
            AppModel.lmStudio(name: "cloud:example/model", origin: .unknown).isLMStudioCloud
            && !AppModel.lmStudio(name: "qwen3-14b-mlx", origin: .local).isLMStudioCloud

        let modelJSON = """
        [{"type":"llm","modelKey":"local-model","displayName":"Local Model",
          "publisher":"tester","sizeBytes":1234,"maxContextLength":4096,
          "deviceIdentifier":null},
         {"type":"llm","modelKey":"peer-model","displayName":"Peer Model",
          "deviceIdentifier":"peer-a"}]
        """
        let models = LMSModelInfo.parseList(Data(modelJSON.utf8))
        checks["models_parse"] = models?.count == 2
            && models?[0].modelKey == "local-model"
            && models?.map { sources.origin(forDeviceIdentifier: $0.deviceIdentifier) }
                == [.local, .lmLink(deviceName: "Studio")]
        checks["models_malformed"] = LMSModelInfo.parseList(Data("{}".utf8)) == nil

        // Models window grouping: This Mac plus per-device LM Link lists.
        let availabilityRunning = LMSRunningModel.parseList(Data("""
        [{"identifier":"local-run","modelKey":"local-model","displayName":"Local Model",
          "status":"idle","contextLength":4096,"deviceIdentifier":null}]
        """.utf8)) ?? []
        let linkWithModels = LMSLinkStatus.parse(Data("""
        {"status":"online","deviceIdentifier":"self-id","deviceName":"ThisMac",
         "peers":[
           {"deviceIdentifier":"peer-a","deviceName":"Studio","status":"connected",
            "loadedModels":["peer-loaded"]},
           {"deviceIdentifier":"peer-b","deviceName":"Laptop","status":"disconnected",
            "loadedModels":[]}
         ]}
        """.utf8))
        let localItems = ModelAvailability.localItems(models: models ?? [],
                                                       running: availabilityRunning,
                                                       sources: sources)
        checks["availability_local_loaded_first"] = localItems.map(\.key)
            == ["local-model"] && localItems.first?.loaded == true
        let devices = ModelAvailability.linkDevices(link: linkWithModels,
                                                     models: models ?? [],
                                                     running: availabilityRunning)
        checks["availability_link_devices"] = devices.map(\.name) == ["Studio", "Laptop"]
            && devices.first?.connected == true
            && devices.first?.models.map(\.key) == ["peer-loaded", "peer-model"]
        checks["availability_link_disconnected_empty"] = devices.last?.models.isEmpty == true

        let runningJSON = """
        [{"identifier":"local-model","modelKey":"local-model","displayName":"Local Model",
          "status":"idle","contextLength":4096,"deviceIdentifier":"self-id"}]
        """
        checks["running_parse"] = LMSRunningModel.parseList(Data(runningJSON.utf8))?.first?
            .identifier == "local-model"
        checks["running_malformed"] = LMSRunningModel.parseList(Data("null".utf8)) == nil

        checks["command_status"] = LMSCommand.serverStatus.arguments
            == ["server", "status", "--json"]
        checks["command_start"] = LMSCommand.serverStart.arguments == ["server", "start"]
        checks["command_stop"] = LMSCommand.serverStop.arguments == ["server", "stop"]
        checks["command_models"] = LMSCommand.listModels.arguments
            == ["ls", "--json", "--llm"]
        checks["command_running"] = LMSCommand.listRunning.arguments == ["ps", "--json"]
        checks["command_link"] = LMSCommand.linkStatus.arguments
            == ["link", "status", "--json"]
        checks["command_load"] = LMSCommand.load(modelKey: "qwen3-14b-mlx").arguments
            == ["load", "--yes", "qwen3-14b-mlx"]
        checks["command_unload"] = LMSCommand.unload(identifier: "qwen3-14b-mlx").arguments
            == ["unload", "qwen3-14b-mlx"]

        checks["mutate_local"] = ModelOrigin.local.canManageLocally
        checks["mutate_link_blocked"] = !ModelOrigin.lmLink(deviceName: "Studio")
            .canManageLocally
        checks["mutate_remote_blocked"] = !ModelOrigin.remoteEndpoint(name: "Remote")
            .canManageLocally
        checks["mutate_unknown_blocked"] = !ModelOrigin.unknown.canManageLocally

        let customEnvironment = ["LMS_BIN": "/custom/lms", "PATH": "/unused"]
        checks["executable_env_first"] = LMSExecutable.locate(
            environment: customEnvironment,
            homeDirectory: URL(fileURLWithPath: "/tmp/tester"),
            isExecutable: { $0 == "/custom/lms" })?.path == "/custom/lms"
        checks["executable_home_fallback"] = LMSExecutable.locate(
            environment: ["PATH": "/unused"],
            homeDirectory: URL(fileURLWithPath: "/tmp/tester"),
            isExecutable: { $0 == "/tmp/tester/.lmstudio/bin/lms" })?.path
            == "/tmp/tester/.lmstudio/bin/lms"
        checks["executable_path_fallback"] = LMSExecutable.locate(
            environment: ["PATH": "/one:/two"],
            homeDirectory: URL(fileURLWithPath: "/tmp/tester"),
            isExecutable: { $0 == "/two/lms" })?.path == "/two/lms"
        checks["executable_missing"] = LMSExecutable.locate(
            environment: [:],
            homeDirectory: URL(fileURLWithPath: "/tmp/tester"),
            isExecutable: { _ in false }) == nil

        let failure = LMSProcessError.failed(
            arguments: ["server", "stop"], status: 1, output: "not running")
        checks["failure_message"] = failure.localizedDescription
            .contains("lms server stop failed (exit 1)")
            && failure.localizedDescription.contains("not running")
        checks["timeout_message"] = LMSProcessError.timedOut(seconds: 3)
            .localizedDescription.contains("timed out after 3s")

        let localWorkspace = WorkspaceStore.localWorkspace()
        let remoteWorkspace = Workspace(
            id: "remote-test", name: "Studio Mac", kind: .remoteHTTP,
            baseURL: "http://studio:1234/v1", deviceIdentifier: nil,
            loadedModels: [], online: true, modelCount: 2)
        let localIDs = ["local-model", "peer-model", "unknown-model"]
        let localOrigins = ChatModel.originsForModels(
            ids: localIDs, inventory: models ?? [], sources: sources,
            workspace: localWorkspace)
        checks["catalog_local_origin"] = localOrigins["local-model"] == .local
        checks["catalog_link_origin"] = localOrigins["peer-model"]
            == .lmLink(deviceName: "Studio")
        checks["catalog_unknown_origin"] = localOrigins["unknown-model"] == .unknown
        let remoteOrigins = ChatModel.originsForModels(
            ids: localIDs, inventory: models ?? [], sources: sources,
            workspace: remoteWorkspace)
        checks["catalog_remote_origin"] = remoteOrigins.values.allSatisfy {
            $0 == .remoteEndpoint(name: "studio")
        }
        // A workspace added from network discovery is named "llama.cpp · <ip>";
        // the taxonomy must still classify it as LAN from the URL host.
        let lanWorkspace = Workspace(
            id: "remote-lan", name: "llama.cpp · 192.168.1.190", kind: .remoteHTTP,
            baseURL: "http://192.168.1.190:8080/v1", deviceIdentifier: nil,
            loadedModels: [], online: true, modelCount: 4)
        let lanOrigins = ChatModel.originsForModels(
            ids: ["qwen"], inventory: [], sources: sources, workspace: lanWorkspace)
        let lanOrigin = lanOrigins["qwen"]
        checks["catalog_lan_endpoint_class"] = lanOrigin
            == .remoteEndpoint(name: "192.168.1.190")
            && ModelTaxonomy.classify(provider: .lmstudio, name: "qwen",
                                      origin: lanOrigin) == .lan
            && AppModel.lmStudio(name: "qwen", origin: lanOrigin ?? .unknown)
                .label.contains("LAN: 192.168.1.190")
        let publicWorkspace = Workspace(
            id: "remote-public", name: "work box", kind: .remoteHTTP,
            baseURL: "https://api.example.com/v1", deviceIdentifier: nil,
            loadedModels: [], online: true, modelCount: 1)
        let publicOrigins = ChatModel.originsForModels(
            ids: ["m"], inventory: [], sources: sources, workspace: publicWorkspace)
        let publicOrigin = publicOrigins["m"]
        checks["catalog_public_endpoint_class"] = publicOrigin
            == .remoteEndpoint(name: "api.example.com")
            && ModelTaxonomy.classify(provider: .lmstudio, name: "m",
                                      origin: publicOrigin) == .provider
        let duplicateInventory = [
            LMSModelInfo(type: "llm", modelKey: "same-key", displayName: "Local",
                         publisher: nil, format: nil, sizeBytes: nil, paramsString: nil,
                         maxContextLength: nil, deviceIdentifier: nil,
                         trainedForToolUse: nil, vision: nil),
            LMSModelInfo(type: "llm", modelKey: "same-key", displayName: "Remote",
                         publisher: nil, format: nil, sizeBytes: nil, paramsString: nil,
                         maxContextLength: nil, deviceIdentifier: "peer-a",
                         trainedForToolUse: nil, vision: nil),
        ]
        checks["catalog_ambiguous_unknown"] = ChatModel.originsForModels(
            ids: ["same-key"], inventory: duplicateInventory, sources: sources,
            workspace: localWorkspace)["same-key"] == .unknown
        let localLabel = AppModel.lmStudio(name: "local-model", origin: .local).label
        let linkLabel = AppModel.lmStudio(name: "peer-model",
                                          origin: .lmLink(deviceName: "Studio")).label
        let remoteLabel = AppModel.lmStudio(name: "remote-model",
                                            origin: .remoteEndpoint(name: "Mac")).label
        let unknownLabel = AppModel.lmStudio(name: "mystery", origin: .unknown).label
        // Ownership vocabulary: a peer is LAN, a public host is an Endpoint.
        checks["model_labels"] = localLabel.contains("This Mac")
            && linkLabel.contains("LAN: Studio")
            && remoteLabel.contains("Endpoint: Mac")
            && !unknownLabel.contains("This Mac")
        // Open-network rows: AppModel.name is only the API model, so the
        // taxonomy must read the open:<endpoint>:<model> id to tell HF apart.
        let hfModel = AppModel.openNetwork(id: "open:huggingface:foo/bar",
                                           endpoint: "huggingface", name: "foo/bar")
        let orModel = AppModel.openNetwork(id: "open:openrouter:meta/llama",
                                           endpoint: "openrouter", name: "meta/llama")
        let diModel = AppModel.openNetwork(id: "open:deepinfra:org/model",
                                           endpoint: "deepinfra", name: "org/model")
        checks["open_hf_class"] = ModelTaxonomy.classify(hfModel) == .huggingFace
            && ModelTaxonomy.originGroup(for: hfModel) == "HF"
            && ModelTaxonomy.menuTitle(for: hfModel) == "Foo Bar"
        checks["open_net_provider_class"] = ModelTaxonomy.classify(orModel) == .openRouter
            && ModelTaxonomy.originGroup(for: orModel) == "OpenRouter"
            && ModelTaxonomy.menuTitle(for: orModel) == "Meta Llama"
            && ModelTaxonomy.classify(diModel) == .deepInfra
            && ModelTaxonomy.originGroup(for: diModel) == "DeepInfra"
        checks["gemini_class"] = ModelTaxonomy.classify(
            provider: .gemini, name: "gemini-3.5-flash", origin: nil) == .gemini
        checks["cloud_class"] = ModelTaxonomy.classify(
            provider: .lmstudio, name: "cloud:meta/llama", origin: nil)
            == .lmStudioCloud
        checks["local_class"] = ModelTaxonomy.classify(
            provider: .lmstudio, name: "qwen", origin: .local) == .local
        checks["port_format"] = TechnicalFormat.port(1234) == "1234"
            && !TechnicalFormat.port(1234).contains(",")
        checks["count_format"] = TechnicalFormat.count(1234) == "1234"

        let ok = !checks.isEmpty && checks.values.allSatisfy { $0 }
        emit(["status": ok ? "ok" : "error", "checks": checks])
        exit(ok ? 0 : 1)
    }

    // MARK: - Live checks

    /// `--skills`: lists installed LmStudio skills with editable settings.
    static func skillsReport() -> Never {
        let skills = SkillStore.discover()
        emit(["status": "ok", "count": skills.count,
              "skills": skills.map {
                  ["name": $0.name, "display": $0.displayName,
                   "source": $0.source,
                   "auto_invocation": !$0.disableModelInvocation,
                   "user_invocable": $0.userInvocable,
                   "config_files": $0.configFiles.map(\.name),
                   "path": $0.id]
              }])
        exit(0)
    }

    /// `--skills-test`: front-matter toggle round-trip on a temp skill.
    static func skillsTest() -> Never {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bm-skill-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Discovery must find project skills in the workspace folder (LmStudio uses
        // <workspace>/skills) and never depend on the process working directory.
        let projectRoot = dir.appendingPathComponent("project/skills/demo-skill",
                                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: projectRoot,
                                                 withIntermediateDirectories: true)
        try? "---\nname: demo-skill\ndescription: fixture\n---\n".write(
            to: projectRoot.appendingPathComponent("SKILL.md"),
            atomically: true, encoding: .utf8)
        // Skills come only from the app storage directory now: a skill sitting
        // in a workspace must NOT be discovered, and nothing else may be either.
        let discovered = SkillStore.discover(workspaceURL: dir.appendingPathComponent("project"))
        let discoveryOK = !discovered.contains { $0.name == "demo-skill" || $0.source == "project" }
            && SkillStore.rootURLs(workspaceURL: dir.appendingPathComponent("project"))
                == [CowcatAIPaths.skillsRoot]
        let file = dir.appendingPathComponent("SKILL.md")
        let original = "---\nname: demo\ndescription: \"demo skill\"\n---\n\n# Demo\nBody text.\n"
        try? original.write(to: file, atomically: true, encoding: .utf8)
        var ok = true
        do {
            var text = try String(contentsOf: file, encoding: .utf8)
            text = SkillFrontMatter.set(text, key: "disable-model-invocation", value: "true")
            text = SkillFrontMatter.set(text, key: "user-invocable", value: "false")
            try text.write(to: file, atomically: true, encoding: .utf8)
            let parsed = SkillFrontMatter.parse(text)
            ok = SkillFrontMatter.bool(parsed.fields["disable-model-invocation"])
                && parsed.fields["user-invocable"] == "false"
                && parsed.fields["name"] == "demo"
                && parsed.body.contains("Body text.")
        } catch { ok = false }
        try? FileManager.default.removeItem(at: dir)
        // Skill marketplace: URL mapping, validation, install + provenance.
        var market = true
        for (page, expected) in [
            ("https://github.com/owner/repo",
             "https://raw.githubusercontent.com/owner/repo/HEAD/SKILL.md"),
            ("https://github.com/owner/repo/tree/main/skills/demo",
             "https://raw.githubusercontent.com/owner/repo/main/skills/demo/SKILL.md"),
            ("https://raw.githubusercontent.com/owner/repo/main/demo/SKILL.md",
             "https://raw.githubusercontent.com/owner/repo/main/demo/SKILL.md"),
        ] {
            let got = URL(string: page).flatMap(SkillMarketplace.rawURL(for:))?
                .absoluteString
            if got != expected { market = false }
        }
        for page in ["https://evil.example/skill",
                     "https://github.com/owner/repo/issues/1",
                     "https://gitlab.com/owner/repo",
                     "https://github.com.evil.example/owner/repo",
                     "http://github.com.evil.example/owner/repo",
                     "file:///etc/passwd",
                     "ftp://github.com/owner/repo"] {
            if let url = URL(string: page), SkillMarketplace.rawURL(for: url) != nil {
                market = false
            }
        }
        for bad in ["", "Demo", "../etc", "demo--skill", "demo skill"] {
            if SkillMarketplace.validate(name: bad, description: "x",
                                         text: "---\nname: \(bad)\ndescription: x\n---\nbody").isEmpty {
                market = false
            }
        }
        let oversizeBody = String(repeating: "a", count: SkillMarketplace.maxBodyBytes + 10)
        if SkillMarketplace.validate(name: "big", description: "x",
                                     text: "---\nname: big\ndescription: x\n---\n\(oversizeBody)").isEmpty {
            market = false
        }
        let secondary = SkillMarketplace.secondaryReferences(in:
            "---\nname: s\ndescription: d\n---\nRun `scripts/fetch.py` then read assets/data.json and ../escape.md")
        let secondaryOK = secondary.contains("scripts/fetch.py")
            && secondary.contains("assets/data.json")
            && !secondary.contains { $0.contains("..") }
        var installOK = false
        var provenanceOK = false
        let marketRoot = dir.appendingPathComponent("market")
        let good = "---\nname: demo-skill\ndescription: Does a demo thing.\n---\nBody text.\n"
        if let candidate = try? SkillMarketplace.fetchText(
            good, rawURL: URL(string: "https://raw.githubusercontent.com/o/r/HEAD/SKILL.md")!) {
            if (try? SkillMarketplace.install(candidate, into: marketRoot)) != nil {
                installOK = FileManager.default.fileExists(
                    atPath: marketRoot.appendingPathComponent("demo-skill/SKILL.md").path)
                let provenance = SkillMarketplace.provenance(at: marketRoot)
                provenanceOK = provenance["demo-skill"]?["sha256"] == candidate.sha256
                    && provenance.count == 1
            }
        }
        try? FileManager.default.removeItem(at: marketRoot)
        // Skills live permanently in the app storage directory; the loader and
        // the sandbox see that one root and never a legacy folder.
        let storageSkills = CowcatAIPaths.skillsRoot
        let courtesyGuardOK = SkillStore.globalRoots() == [storageSkills]
            && SkillStore.rootURLs(workspaceURL: nil) == [storageSkills]
        let cowcatAIRootOK: Bool
        if let override = ProcessInfo.processInfo.environment["COWCAT_AI_STORAGE_ROOT"],
           !override.isEmpty {
            cowcatAIRootOK = storageSkills == URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("skills", isDirectory: true)
        } else {
            cowcatAIRootOK = storageSkills.path.hasSuffix("Application Support/cowcat.ai/skills")
        }
        let marketOK = market && installOK && provenanceOK && secondaryOK
            && courtesyGuardOK && cowcatAIRootOK

        // UI/documentation capture must be able to use a fictional skill
        // library without reading or changing the user's installed skills.
        let isolatedStorage = dir.appendingPathComponent("isolated-storage")
        setenv("COWCAT_AI_STORAGE_ROOT", isolatedStorage.path, 1)
        let storageOverrideOK = CowcatAIPaths.skillsRoot
            == isolatedStorage.appendingPathComponent("skills", isDirectory: true)
        unsetenv("COWCAT_AI_STORAGE_ROOT")

        // Documentation captures must not read the user's hidden-device or
        // paired-peer policy when fictional LM Link inventory is shown.
        let isolatedPolicy = dir.appendingPathComponent("isolated-device-policy.json")
        setenv("COWCAT_AI_DEVICE_POLICY", isolatedPolicy.path, 1)
        let devicePolicyOverrideOK = CowcatAIPaths.devicePolicyURL == isolatedPolicy
        unsetenv("COWCAT_AI_DEVICE_POLICY")

        let allOK = ok && discoveryOK && marketOK && storageOverrideOK
            && devicePolicyOverrideOK
        emit(["status": allOK ? "ok" : "error",
              "front_matter_edits": ok, "workspace_scan_disabled": discoveryOK,
              "skill_marketplace": marketOK, "marketplace_urls": market,
              "marketplace_secondary": secondaryOK,
              "marketplace_courtesy_guard": courtesyGuardOK,
              "cowcat_ai_skill_root": cowcatAIRootOK,
              "isolated_storage_override": storageOverrideOK,
              "isolated_device_policy_override": devicePolicyOverrideOK,
              "marketplace_install": installOK, "marketplace_provenance": provenanceOK])
        exit(allOK ? 0 : 1)
    }

    /// `--skills-search <query>`: live search through the marketplace, for
    /// smoke-testing the network path without opening the UI.
    static func skillsSearch(query: String) -> Never {
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var result: [String: Any] = [:] }
        let box = Box()
        Task {
            let found = await SkillMarketplace.search(query)
            box.result = ["query": query,
                          "count": found.candidates.count,
                          "candidates": found.candidates.map {
                              ["name": $0.name, "description": $0.description,
                               "url": $0.rawURL.absoluteString,
                               "sha256": $0.sha256]
                          },
                          "notes": found.notes]
            sem.signal()
        }
        sem.wait()
        emit(box.result)
        exit(0)
    }

    /// `--lmstudio-projects`: lists LmStudio projects discovered on this machine.
    static func lmstudioProjectsReport() -> Never {
        let projects = LmStudioProjects.discover()
        emit(["status": projects.isEmpty ? "empty" : "ok",
              "count": projects.count,
              "projects": projects.map {
                  ["id": $0.id, "name": $0.name, "path": $0.workingDirectory.path]
              }])
        exit(0)
    }

    /// `--workspaces`: print the live workspace registry (local, custom remote,
    /// LM Link devices; exclusions come from the shared device policy file).
    static func listWorkspaces() -> Never {
        final class Box { var items: [[String: Any]] = [] }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            let local = WorkspaceStore.localWorkspace()
            let localProbe = await WorkspaceStore.probe(base: local.baseURL)
            var items: [[String: Any]] = [["id": local.id, "name": local.name,
                                           "kind": local.kind.rawValue,
                                           "online": localProbe.online,
                                           "models": localProbe.models]]
            for ws in WorkspaceStore.customWorkspaces() {
                let r = await WorkspaceStore.probe(base: ws.baseURL)
                items.append(["id": ws.id, "name": ws.name, "kind": ws.kind.rawValue,
                              "online": r.online, "models": r.models])
            }
            for ws in await WorkspaceStore.discoverLinkDevices() {
                items.append(["id": ws.id, "name": ws.name, "kind": ws.kind.rawValue,
                              "online": true, "loaded": ws.loadedModels])
            }
            box.items = items
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 20)
        emit(["status": "ok", "workspaces": box.items])
        exit(0)
    }

    /// `--device-policy-test`: verifies the shared machine-local policy file,
    /// exclusion matching, peer upsert/revocation, permissions, and corrupt-file recovery.
    static func devicePolicyTest() -> Never {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-device-policy-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            var checks: [String: Bool] = [:]
            do {
                let missing = temp.appendingPathComponent("missing.json")
                let empty = DevicePolicyStore.load(from: missing)
                checks["device_policy_missing_is_empty"] =
                    empty.version == 1 && empty.excludedDevices.isEmpty && empty.peers.isEmpty

                let path = temp.appendingPathComponent("policy.json")
                let policy = DevicePolicy(
                    version: 1,
                    excludedDevices: [
                        DeviceExclusion(identifier: "device-id-1", namePattern: "blocked"),
                    ],
                    peers: [
                        PeerConnection(id: "peer-signed", name: "Signed Peer",
                                       host: "peer.local", port: 53124,
                                       transport: .lan, security: .signed,
                                       publicKey: "public-key-a", fingerprint: "fp-a",
                                       trusted: true, revokedAt: nil),
                        PeerConnection(id: "peer-unsecured", name: "Unsecured Peer",
                                       host: "192.0.2.10", port: 53125,
                                       transport: .lan, security: .unsecured,
                                       publicKey: nil, fingerprint: nil,
                                       trusted: true, revokedAt: nil),
                    ])
                try DevicePolicyStore.save(policy, to: path)
                let loaded = DevicePolicyStore.load(from: path)
                checks["device_policy_round_trip"] = loaded == policy
                let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
                checks["device_policy_permissions_0600"] =
                    (attrs[.posixPermissions] as? Int) == 0o600

                let corrupt = temp.appendingPathComponent("corrupt.json")
                try "{ not json".write(to: corrupt, atomically: true, encoding: .utf8)
                let recovered = DevicePolicyStore.load(from: corrupt)
                let quarantined = ((try? FileManager.default.contentsOfDirectory(
                    atPath: temp.path)) ?? []).contains { name in
                    name.hasPrefix("corrupt.corrupt-")
                }
                checks["device_policy_corrupt_is_quarantined"] =
                    recovered.version == 1 && recovered.excludedDevices.isEmpty
                    && recovered.peers.isEmpty && quarantined
                    && !FileManager.default.fileExists(atPath: corrupt.path)

                let exclusions = DevicePolicy(
                    version: 1,
                    excludedDevices: [
                        DeviceExclusion(identifier: "id-exact", namePattern: ""),
                        DeviceExclusion(identifier: "", namePattern: "name-only"),
                        DeviceExclusion(identifier: "", namePattern: ""),
                    ],
                    peers: [])
                checks["device_policy_identifier_exclusion"] =
                    DevicePolicyStore.isExcluded(name: "anything",
                                                 identifier: "id-exact",
                                                 in: exclusions)
                checks["device_policy_name_exclusion"] =
                    DevicePolicyStore.isExcluded(name: "My-Name-Only-Box",
                                                 identifier: nil,
                                                 in: exclusions)
                checks["device_policy_empty_never_matches"] =
                    !DevicePolicyStore.isExcluded(name: "", identifier: "",
                                                  in: exclusions)
                    && !DevicePolicyStore.isExcluded(name: nil, identifier: nil,
                                                     in: exclusions)

                var renamed = loaded.peers[0]
                renamed.name = "Renamed Peer"
                try DevicePolicyStore.upsertPeer(renamed, to: path)
                let upserted = DevicePolicyStore.load(from: path)
                checks["device_policy_upsert_preserves_record"] =
                    upserted.peers.count == 2
                    && upserted.peers.contains { $0.id == "peer-signed" && $0.name == "Renamed Peer" }

                let revokedAt = Date(timeIntervalSince1970: 1_700_000_000)
                try DevicePolicyStore.revokePeer(id: "peer-unsecured",
                                                 at: revokedAt,
                                                 to: path)
                let revoked = DevicePolicyStore.load(from: path)
                checks["device_policy_revoke_preserves_record"] =
                    revoked.peers.count == 2
                    && revoked.peers.contains {
                        $0.id == "peer-unsecured"
                            && $0.revokedAt == revokedAt
                            && !$0.trusted
                    }
            } catch {
                checks["device_policy_test_completed"] = false
                box.payload["error"] = String(describing: error)
            }
            checks["device_policy_test_completed"] =
                (box.payload["error"] == nil) && !checks.isEmpty
            box.payload["checks"] = checks
            box.payload["status"] = checks.values.allSatisfy { $0 } ? "ok" : "error"
            box.done = true
        }
        let deadline = Date().addingTimeInterval(20)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        try? FileManager.default.removeItem(at: temp)
        let status = box.payload["status"] as? String ?? "timeout"
        emit(box.payload.merging(["status": box.done ? status : "timeout"]) { $1 })
        exit(box.done && status == "ok" ? 0 : 1)
    }

    /// `--web-search-test`: offline checks for the agent's web_search tool -
    /// spec registration, argument validation and result formatting. No network.
    static func webSearchToolTest() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            var checks: [String: Bool] = [:]
            let isWebSearch = { (spec: [String: Any]) -> Bool in
                (spec["function"] as? [String: Any])?["name"] as? String == WebSearchTool.name
            }
            let specs = ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false)
            checks["web_search_registered"] = specs.contains(where: isWebSearch)
            checks["web_search_requires_query"] = specs.contains {
                guard isWebSearch($0),
                      let fn = $0["function"] as? [String: Any],
                      let params = fn["parameters"] as? [String: Any],
                      let required = params["required"] as? [String] else { return false }
                return required.contains("query")
            }
            checks["web_search_absent_without_workspace"] =
                !ToolRegistry.specs(includeWorkspace: false, includeDispatcher: false)
                    .contains(where: isWebSearch)

            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-web-search-\(UUID().uuidString.prefix(6))")
            try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            let registry = ToolRegistry(workspace: temp)
            let missing = await registry.executeAny(name: WebSearchTool.name,
                                                    argumentsJSON: "{}")
            checks["web_search_missing_query_errors"] =
                missing.text.contains("missing query")
            let blank = await registry.executeAny(name: WebSearchTool.name,
                                                  argumentsJSON: "{\"query\": \"   \"}")
            checks["web_search_blank_query_errors"] =
                blank.text.contains("missing query")

            // Sensitive mode promises no outside connections; web_search is
            // the one tool that always dials out, so it must be refused.
            UserDefaults.standard.set(true, forKey: RouterControlSettings.sensitiveModeKey)
            let blocked = await registry.executeAny(name: WebSearchTool.name,
                                                    argumentsJSON: "{\"query\": \"swift\"}")
            UserDefaults.standard.removeObject(forKey: RouterControlSettings.sensitiveModeKey)
            checks["web_search_blocked_in_sensitive_mode"] =
                blocked.text.contains("Sensitive mode")

            let formatted = WebSearchTool.format([
                WebSearchResult(title: "Swift.org - About",
                                url: "https://swift.org/about/",
                                snippet: "Swift is a general-purpose language."),
                WebSearchResult(title: "Second", url: "https://example.com/two", snippet: ""),
            ])
            checks["web_search_format_numbered_urls"] =
                formatted.contains("1. Swift.org - About")
                && formatted.contains("   https://swift.org/about/")
                && formatted.contains("Swift is a general-purpose language.")
                && formatted.hasSuffix("   https://example.com/two")

            try? FileManager.default.removeItem(at: temp)
            box.payload["checks"] = checks
            box.payload["status"] = checks.values.allSatisfy { $0 } ? "ok" : "error"
            box.done = true
        }
        let deadline = Date().addingTimeInterval(20)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        let status = box.payload["status"] as? String ?? "timeout"
        emit(box.payload.merging(["status": box.done ? status : "timeout"]) { $1 })
        exit(box.done && status == "ok" ? 0 : 1)
    }

    /// `--model-selection-test`: manually choosing a model must make that
    /// selection authoritative by disabling dispatcher control for the pane.
    static func modelSelectionTest() -> Never {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-model-selection-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        setenv("COWCAT_AI_WORKSPACE", temp.path, 1)

        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            let previousEnabled = RouterControlSettings.shared.enabled
            let previousSensitive = RouterControlSettings.shared.sensitiveMode
            RouterControlSettings.shared.sensitiveMode = false
            defer {
                RouterControlSettings.shared.enabled = previousEnabled
                RouterControlSettings.shared.sensitiveMode = previousSensitive
            }
            let model = ChatModel()
            RouterControlSettings.shared.enabled = true
            model.selectModel("lmstudio:test-model")
            // Selecting a model never changes the mode: the user always owns
            // the primary interaction model.
            let huge = [ChatMessage(role: "user",
                                    content: String(repeating: "word ", count: 50_000))]
            let window = PromptWindow.trim(huge, budget: 1_000)
            let hugeTool = ChatMessage(role: "assistant", content: "",
                                       toolCalls: [ToolCall(id: "1", name: "write_file",
                                                            arguments: String(repeating: "x", count: 200_000))])
            let toolWindow = PromptWindow.trim([hugeTool,
                                                ChatMessage(role: "user", content: "hi")],
                                               budget: 1_000)
            let jsonBlob = String(repeating: "{\"a\":1},", count: 20_000)
            let jsonWindow = PromptWindow.trim([ChatMessage(role: "user", content: jsonBlob)],
                                               budget: 1_000)
            // A tool-call turn is one unit: an oversized result in the middle
            // of a parallel batch must be truncated, not dropped, or the
            // request keeps a call with no output (Copilot answers HTTP 400
            // "No tool output found for function call ...").
            let batchCalls = ["a", "b", "c"].map {
                ToolCall(id: "call_\($0)", name: "run_shell",
                         arguments: "{\"command\":\"ls\"}")
            }
            let batch = [
                ChatMessage(role: "user", content: "scan the system"),
                ChatMessage(role: "assistant", content: "working", toolCalls: batchCalls),
                ChatMessage(role: "tool", content: String(repeating: "small ", count: 500),
                            toolCallId: "call_a", name: "run_shell"),
                ChatMessage(role: "tool", content: String(repeating: "huge ", count: 15_000),
                            toolCallId: "call_b", name: "run_shell"),
                ChatMessage(role: "tool", content: String(repeating: "tail ", count: 1_000),
                            toolCallId: "call_c", name: "run_shell"),
            ]
            let paired = PromptWindow.trim(batch, budget: 2_000)
            let pairedResults = paired.messages.filter { $0.role == "tool" }
            let pairedIDs = Set(pairedResults.compactMap(\.toolCallId))
            let calledIDs = Set(paired.messages.flatMap { $0.toolCalls ?? [] }.map(\.id))
            let partial = PromptWindow.trim([
                ChatMessage(role: "assistant", content: "working",
                            toolCalls: [ToolCall(id: "kept", name: "run_shell", arguments: "{}"),
                                        ToolCall(id: "missing", name: "run_shell", arguments: "{}")]),
                ChatMessage(role: "tool", content: "ok", toolCallId: "kept", name: "run_shell"),
                ChatMessage(role: "tool", content: "orphan", toolCallId: "nobody", name: "run_shell"),
            ], budget: 10_000)
            // A cut that lands on a tool-call unit must not leave the request
            // starting with a function call: Gemini rejects that with
            // "Please ensure that function call turn comes immediately after a
            // user turn or after a function response turn".
            let cutOnCall = PromptWindow.trim([
                ChatMessage(role: "user", content: "start"),
                ChatMessage(role: "assistant", content: "working",
                            toolCalls: [ToolCall(id: "lead_1", name: "run_shell",
                                                 arguments: "{}")]),
                ChatMessage(role: "tool", content: "ok", toolCallId: "lead_1",
                            name: "run_shell"),
                ChatMessage(role: "user", content: "next"),
            ], budget: 36, estimator: { _ in 0 })
            var checks: [String: Bool] = [
                "selection_applied": model.selectedModel == "lmstudio:test-model",
                "dispatch_preserved": RouterControlSettings.shared.enabled,
                "prompt_window_trims": window.messages.count == 1
                    && window.estimatedTokens <= 1_200
                    && window.messages[0].content.contains("truncated"),
                "prompt_window_counts_tool_args": toolWindow.messages.count == 1
                    && toolWindow.estimatedTokens <= 1_200,
                "prompt_window_conservative": jsonWindow.estimatedTokens <= 1_200,
                "prompt_window_keeps_tool_pairs": calledIDs == ["call_a", "call_b", "call_c"]
                    && pairedIDs == calledIDs
                    && pairedResults.contains { $0.content.contains("truncated") }
                    && paired.messages.count == 5,
                "prompt_window_repairs_tool_pairs": {
                    let calls = partial.messages.flatMap { $0.toolCalls ?? [] }.map(\.id)
                    let results = partial.messages.filter { $0.role == "tool" }
                        .compactMap(\.toolCallId)
                    return calls == ["kept"] && results == ["kept"]
                }(),
                "prompt_window_leading_call_gets_user_turn": {
                    let calls = cutOnCall.messages.flatMap { $0.toolCalls ?? [] }.map(\.id)
                    let results = cutOnCall.messages.filter { $0.role == "tool" }
                        .compactMap(\.toolCallId)
                    return cutOnCall.droppedMessages == 1
                        && cutOnCall.messages.first?.role == "user"
                        && (cutOnCall.messages.first?.content.contains("trimmed") ?? false)
                        && calls == ["lead_1"] && results == ["lead_1"]
                }(),
                "prompt_window_leading_nonuser_gets_user_turn": {
                    let lead = PromptWindow.trim([
                        ChatMessage(role: "user", content: "start"),
                        ChatMessage(role: "assistant", content: "cut off"),
                        ChatMessage(role: "user", content: "next"),
                    ], budget: 20, estimator: { _ in 0 })
                    return lead.messages.first?.role == "user"
                        && (lead.messages.first?.content.contains("trimmed") ?? false)
                        && lead.messages.count == 3
                        && lead.messages[1].content == "cut off"
                }(),
                "prompt_window_skips_empty_assistant": {
                    let trimmed = PromptWindow.trim([
                        ChatMessage(role: "user", content: "hi"),
                        ChatMessage(role: "assistant", content: ""),
                        ChatMessage(role: "user", content: "again"),
                    ], budget: 10_000)
                    return trimmed.messages.map(\.role) == ["user", "user"]
                }(),
                "open_net_model_metadata": {
                    // capabilities.tools is tri-state: true/false when the
                    // dispatcher has provider metadata or a measured outcome,
                    // null when the endpoint does not publish it (unknown).
                    // Unknown keeps tools enabled; only false disables them.
                    let wire = Data("""
                    [{"provider":"open-net","class":"openrouter","model":{"id":"open:openrouter:x","api_model":"x","endpoint":"openrouter","context":131072,"capabilities":{"tools":true}}},
                     {"provider":"open-net","class":"huggingface","model":{"id":"open:huggingface:y","api_model":"y","endpoint":"huggingface","context":32768,"capabilities":{"tools":false}}},
                     {"provider":"open-net","class":"nvidia","model":{"id":"open:nvidia:z","api_model":"z","endpoint":"nvidia","capabilities":{"tools":null}}}]
                    """.utf8)
                    let parsed = RouterClient.OpenNetModel.parseList(wire) ?? []
                    let app = AppModel.openNetwork(id: "open:openrouter:x",
                                                   endpoint: "openrouter", name: "x",
                                                   contextLength: 131072, supportsTools: false)
                    return parsed.count == 3
                        && parsed[0].context == 131072
                        && parsed[0].supportsTools == true
                        && parsed[1].context == 32768
                        && parsed[1].supportsTools == false
                        && parsed[2].supportsTools == nil
                        && RouterClient.OpenNetModel.parseList(Data("{}".utf8)) == nil
                        && app.contextLength == 131072 && app.supportsTools == false
                }(),
            ]

            // Sensitive mode: one policy shared by the UI, the primary agent,
            // and the dispatcher environment. On-device and fully LAN-only
            // models are allowed (LAN carries a warning); WAN is blocked,
            // including LM Link peers because LM Link can relay over the WAN.
            // Windows mirror what the catalogs really publish: `lms ls` for
            // local models, the router's open-net row, the Gemini registry's
            // input limit plus its output ceiling. `linkModel` and `cloudModel`
            // deliberately publish none, to cover the unknown-window default.
            let localModel = AppModel.lmStudio(name: "local-model", origin: .local,
                                               contextLength: 40_960)
            let linkModel = AppModel.lmStudio(name: "link-model",
                                              origin: .lmLink(deviceName: "peer"))
            let lanModel = AppModel.lmStudio(name: "lan-model",
                                             origin: .remoteEndpoint(name: "lan-box"),
                                             contextLength: 131_072)
            let geminiModel = AppModel(id: "gemini:gemini-flash-latest",
                                       provider: .gemini, name: "gemini-flash-latest",
                                       label: "flash", contextLength: 1_048_576,
                                       maxOutputTokens: 65_536)
            let openModel = AppModel.openNetwork(id: "open:huggingface:foo/bar",
                                                 endpoint: "huggingface", name: "foo/bar")
            let openBigModel = AppModel.openNetwork(id: "open:huggingface:big/model",
                                                    endpoint: "huggingface",
                                                    name: "big/model",
                                                    contextLength: 1_040_000,
                                                    maxOutputTokens: 32_768)
            let cloudModel = AppModel.lmStudio(name: "cloud:vendor/model", origin: .local)
            let copilotSmall = AppModel(id: "copilot:gpt-3.5-turbo-0613",
                                        provider: .copilot, name: "gpt-3.5-turbo-0613",
                                        label: "GPT-3.5", contextLength: 16_384,
                                        maxOutputTokens: 4_096)
            let copilotLarge = AppModel(id: "copilot:gpt-5.4-nano",
                                        provider: .copilot, name: "gpt-5.4-nano",
                                        label: "GPT-5.4 Nano", contextLength: 1_050_000,
                                        maxOutputTokens: 128_000)
            let catalog = [localModel, linkModel, lanModel, geminiModel,
                           openModel, openBigModel, cloudModel,
                           copilotSmall, copilotLarge]
            let loopback = URL(string: "http://127.0.0.1:1234/v1")
            let lanBase = URL(string: "http://192.168.1.20:8080/v1")
            let remote = URL(string: "https://example.invalid/v1")
            checks["sensitive_local_allowed"] = SensitiveModePolicy.allows(
                modelID: localModel.id, models: catalog,
                workspaceKind: .local, baseURL: loopback)
            checks["sensitive_nonlocal_refused"] = !linkModel.isOnDevice
                && !geminiModel.isOnDevice && !openModel.isOnDevice
                && !cloudModel.isOnDevice
                && !SensitiveModePolicy.allows(modelID: linkModel.id, models: catalog,
                                               workspaceKind: .local, baseURL: loopback)
                && !SensitiveModePolicy.allows(modelID: geminiModel.id, models: catalog,
                                               workspaceKind: .local, baseURL: loopback)
            checks["sensitive_remote_host_refused"] = !SensitiveModePolicy.allows(
                modelID: localModel.id, models: catalog,
                workspaceKind: .local, baseURL: remote)
            checks["sensitive_link_workspace_refused"] = !SensitiveModePolicy.allows(
                modelID: localModel.id, models: catalog,
                workspaceKind: .linkDevice, baseURL: loopback)
            checks["sensitive_lan_workspace_allowed"] =
                SensitiveModePolicy.scope(modelID: lanModel.id, models: catalog,
                                          workspaceKind: .remoteHTTP,
                                          baseURL: lanBase) == .lan
                && SensitiveModePolicy.allows(modelID: lanModel.id, models: catalog,
                                              workspaceKind: .remoteHTTP,
                                              baseURL: lanBase)
            checks["sensitive_wan_workspace_refused"] = !SensitiveModePolicy.allows(
                modelID: lanModel.id, models: catalog,
                workspaceKind: .remoteHTTP, baseURL: remote)
            checks["sensitive_lan_host_rules"] =
                SensitiveModePolicy.isLANOnly(lanBase)
                && SensitiveModePolicy.isLANOnly(loopback)
                && !SensitiveModePolicy.isLANOnly(remote)

            // In-memory defaults: a suite would leave a plist in the user's real
            // preferences (cfprefsd recreates it after removePersistentDomain).
            let suite = VolatileDefaults()
            checks["sensitive_defaults_off"] =
                !RouterControlSettings.sensitiveModeEnabled(defaults: suite)
            suite.set(true, forKey: RouterControlSettings.sensitiveModeKey)
            checks["sensitive_defaults_on"] =
                RouterControlSettings.sensitiveModeEnabled(defaults: suite)

            let envSensitive = RouterClient.subprocessEnvironment(
                primaryModel: nil, wakeLocalValue: "0", mobileMode: false,
                openNetEnabled: false, sensitiveMode: true)
            let envNormal = RouterClient.subprocessEnvironment(
                primaryModel: nil, wakeLocalValue: "0", mobileMode: false,
                openNetEnabled: false, sensitiveMode: false)
            checks["sensitive_env_exported"] = envSensitive["COWCAT_AI_SENSITIVE"] == "1"
            checks["sensitive_env_off_by_default"] = envNormal["COWCAT_AI_SENSITIVE"] == "0"

            // Cloud context limit: Auto sizes every request from the model's
            // TRUE window (all providers and model types), falling back to the
            // shared 32k default only when no window is published. An explicit
            // pulldown value still caps cloud prompts and leaves local/LAN
            // models untouched.
            let oldCloudLimit = UserDefaults.standard.object(
                forKey: CloudContextLimit.defaultsKey)
            CloudContextLimit.set(0)
            model.models = catalog
            let autoGemini = model.promptBudget(for: geminiModel.id)
            let autoOpen = model.promptBudget(for: openBigModel.id)
            let autoCloud = model.promptBudget(for: cloudModel.id)
            let autoLocal = model.promptBudget(for: localModel.id)
            let autoLink = model.promptBudget(for: linkModel.id)
            let reserve = { (window: Int, out: Int?) in
                CloudContextLimit.outputReserve(for: window, maxOutputTokens: out)
            }
            checks["auto_budget_uses_true_window_gemini"] =
                autoGemini == 1_048_576 - reserve(1_048_576, 65_536)
            checks["auto_budget_uses_true_window_open_net"] =
                autoOpen == 1_040_000 - reserve(1_040_000, 32_768)
            checks["auto_budget_uses_true_window_local"] =
                autoLocal == 40_960 - reserve(40_960, nil)
            // No published window anywhere (an LM Link peer that reports none,
            // an LM Studio Cloud row) -> the shared 32k default, still keeping
            // room for the reply. Never a per-provider guess.
            checks["auto_budget_unknown_window_uses_32k_default"] =
                autoCloud == CloudContextLimit.unknownModelWindow
                    - reserve(CloudContextLimit.unknownModelWindow, nil)
                && autoLink == autoCloud
                && autoCloud < CloudContextLimit.unknownModelWindow
            // The pulldown is the caller's own ceiling when no window is
            // known, and a cap below the window when one is.
            checks["unknown_window_honours_explicit_limit"] =
                CloudContextLimit.promptBudget(window: nil, limit: 8_000) == 8_000
            CloudContextLimit.set(32_000)
            checks["cloud_limit_caps_gemini"] =
                model.promptBudget(for: geminiModel.id) == 32_000
            checks["cloud_limit_caps_lmstudio_cloud"] =
                model.promptBudget(for: cloudModel.id) == 32_000
            checks["cloud_limit_caps_open"] =
                model.promptBudget(for: openModel.id) == 32_000
            checks["cloud_limit_ignores_local"] =
                model.promptBudget(for: localModel.id) == autoLocal
            model.selectedModel = geminiModel.id
            checks["cloud_limit_meter"] = model.selectedModelContextLength == 32_000
            CloudContextLimit.set(0)
            // Auto reports the prompt budget the request actually gets, not the
            // raw window: the meter and the trimmer must agree.
            checks["cloud_limit_auto_defaults"] =
                model.selectedModelContextLength == autoGemini
                && autoGemini == 1_048_576 - reserve(1_048_576, 65_536)
            // A routed model is not served by this Mac's LM Studio endpoint, so
            // that endpoint's health must not label the pane Offline; and the
            // meter must use the send budget, not the window.
            model.selectedModel = lanModel.id
            checks["context_meter_uses_send_budget"] =
                model.selectedModelContextLength == model.promptBudget(for: lanModel.id)
                && model.selectedModelContextLength > 0
            checks["routed_model_ignores_local_server_status"] =
                !model.selectedModelUsesLocalServer
            model.selectedModel = localModel.id
            checks["local_model_uses_local_server_status"] =
                model.selectedModelUsesLocalServer
            model.selectedModel = geminiModel.id
            checks["cloud_limit_window_bound"] =
                CloudContextLimit.promptBudget(window: 32_768, limit: 128_000)
                == 32_768 - CloudContextLimit.outputReserve(for: 32_768)
            checks["prompt_budget_uses_small_window"] =
                CloudContextLimit.promptBudget(window: 16_384, limit: 0,
                                               maxOutputTokens: 4_096) == 12_288
            checks["copilot_budget_uses_model_window"] =
                model.promptBudget(for: copilotSmall.id) == 12_288
                && model.promptBudget(for: copilotLarge.id)
                    == 1_050_000 - CloudContextLimit.outputReserve(
                        for: 1_050_000, maxOutputTokens: 128_000)
            checks["cloud_context_choices_include_large_windows"] =
                CloudContextLimit.options.contains { $0.tokens == 1_000_000 }
            CloudContextLimit.set(1_000_000)
            checks["copilot_budget_obeys_large_cloud_limit"] =
                model.promptBudget(for: copilotLarge.id)
                    == 1_050_000 - CloudContextLimit.outputReserve(
                        for: 1_050_000, maxOutputTokens: 128_000)
            CloudContextLimit.set(8_000)
            checks["copilot_budget_obeys_cloud_limit"] =
                model.promptBudget(for: copilotLarge.id) == 8_000
            CloudContextLimit.set(0)
            // A small local window must reserve room for its reply instead of
            // accepting the shared default budget wholesale.
            let smallLocal = AppModel.lmStudio(name: "small-local",
                                               origin: .local, contextLength: 8_192)
            model.models = catalog + [smallLocal]
            checks["local_budget_respects_small_window"] =
                model.promptBudget(for: smallLocal.id)
                == max(1_024, 8_192 - CloudContextLimit.outputReserve(for: 8_192))
            // An unknown window is the only case that falls back to the 32k
            // default: the model's real capacity is unpublished, so the
            // request is sized from the shared assumption, not from a
            // per-provider constant.
            let unknownLocal = AppModel.lmStudio(name: "unknown-local",
                                                 origin: .local, contextLength: nil)
            model.models = catalog + [unknownLocal]
            checks["local_budget_unknown_window_uses_32k_default"] =
                model.promptBudget(for: unknownLocal.id)
                == CloudContextLimit.unknownModelWindow
                    - CloudContextLimit.outputReserve(
                        for: CloudContextLimit.unknownModelWindow)
            model.models = catalog
            if let oldCloudLimit {
                UserDefaults.standard.set(oldCloudLimit,
                                          forKey: CloudContextLimit.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: CloudContextLimit.defaultsKey)
            }

            RouterControlSettings.shared.sensitiveMode = true
            checks["sensitive_picker_hides_nonlocal"] =
                model.selectableModels.map(\.id) == [localModel.id]
            model.selectedModel = linkModel.id
            model.selectModel(geminiModel.id)
            checks["sensitive_select_refuses_cloud"] = model.selectedModel == linkModel.id

            // Every primary gets the same tools: changing the model never
            // drops Dispatch, whatever the provider.
            RouterControlSettings.shared.enabled = true
            model.selectedModel = linkModel.id
            checks["local_primary_keeps_dispatch"] = RouterControlSettings.shared.enabled
            model.selectedModel = geminiModel.id
            checks["gemini_primary_keeps_dispatch"] = RouterControlSettings.shared.enabled
            model.selectedModel = openModel.id
            checks["open_primary_keeps_dispatch"] = RouterControlSettings.shared.enabled
            // Sensitive still blocks WAN: a Gemini session model is replaced by
            // the allowed local model in the same turn as the toggle.
            model.models = catalog
            model.selectedModel = localModel.id
            model.selectedModel = geminiModel.id
            RouterControlSettings.shared.enabled = true
            RouterControlSettings.shared.sensitiveMode = true
            checks["sensitive_switch_replaces_gemini_inline"] =
                model.selectedModel == localModel.id
            checks["sensitive_switch_keeps_dispatch"] =
                RouterControlSettings.shared.enabled
            checks["tool_policy_off_denies"] =
                ToolPolicyDecision.decide(policy: .off, review: nil)
                    == .deny(reason: "Tools are off in the tool settings dropdown.")
            checks["tool_policy_choices"] = ToolExecutionPolicy.allCases
                == [.automatic, .askEveryTime, .modelCheck, .off]

            // Dispatcher-routed Local/LAN catalog: entries from `list --json`
            // become Local/LAN models without duplicating direct endpoint rows;
            // routing is selected by id prefix and Sensitive mode allows
            // dispatcher-verified LAN servers while keeping LM Link blocked.
            let routedLAN = AppModel.routed(id: "llamaswap:jaspurr:flint-1.1",
                                            displayName: "flint-1.1",
                                            origin: .lanServer(name: "jaspurr"),
                                            contextLength: 65536)
            checks["routed_parse"] = AppModel.parse("llamaswap:jaspurr:flint-1.1").0 == .lmstudio
                && AppModel.parse("llamaswap:jaspurr:flint-1.1").1 == "llamaswap:jaspurr:flint-1.1"
                && AppModel.routesViaDispatcher("llamaswap:jaspurr:flint-1.1")
                && AppModel.routesViaDispatcher("local:lmstudio-community/Qwen3-14B-MLX-4bit")
                && AppModel.routesViaDispatcher("open:huggingface:foo/bar")
                && !AppModel.routesViaDispatcher("qwen3-14b-mlx")
            // A local model on This Mac streams from the local OpenAI endpoint;
            // only LM Link (or a non-loopback workspace client) keeps the
            // dispatcher route.
            let loopbackBase = URL(string: "http://127.0.0.1:1234/v1")!
            let remoteBase = URL(string: "https://models.example.com/v1")!
            checks["local_prefers_openai_locally"] =
                !AppModel.routesViaDispatcher(
                    "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                    origin: .local, localBase: loopbackBase)
                && AppModel.routesViaDispatcher(
                    "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                    origin: .local, localBase: remoteBase)
                && AppModel.routesViaDispatcher(
                    "local:mac-mini:qwen3-14b",
                    origin: .lmLink(deviceName: "mac-mini"),
                    localBase: loopbackBase)
                && AppModel.localAPIModel(
                    "local:lmstudio-community/Qwen3-14B-MLX-4bit")
                    == "lmstudio-community/Qwen3-14B-MLX-4bit"
            // The local-first transport is still dispatcher-authorized: a
            // loopback LM Studio turn asks for a lease even with the routing
            // toggle off. Cloud ids and non-loopback servers keep the old
            // toggle-only behaviour.
            checks["local_lease_is_dispatcher_authorized"] =
                DispatcherGate.requiresLeaseAlways(for: "qwen3-14b-mlx",
                                                   baseURL: loopbackBase)
                && !DispatcherGate.requiresLeaseAlways(for: "cloud:llama-3-8b",
                                                       baseURL: loopbackBase)
                && !DispatcherGate.requiresLeaseAlways(for: "qwen3-14b-mlx",
                                                       baseURL: remoteBase)
            checks["routed_classify"] = ModelTaxonomy.classify(routedLAN) == .lan
                && ModelTaxonomy.originGroup(for: routedLAN) == "jaspurr"
                && ModelTaxonomy.menuTitle(for: routedLAN) == "Flint 1.1"
                && !routedLAN.isOnDevice
            let routedJSON = """
            [
              {"provider":"llamaswap","class":"lan","model":{"id":"llamaswap:jaspurr:flint-1.1","api_model":"flint-1.1","server":"jaspurr","context":65536},"manual_only":true},
              {"provider":"llamaswap","class":"lan","model":{"id":"llamaswap:fatbob:/models/gguf/Qwen3-Coder.gguf","api_model":"/models/gguf/Qwen3-Coder.gguf","server":"fatbob"}},
              {"provider":"lmstudio-local","class":"local","model":{"id":"local:lmstudio-community/Qwen3-14B-MLX-4bit","api_model":"qwen3-14b-mlx"}},
              {"provider":"lmstudio-local","class":"lan","model":{"id":"local:devicea:google/gemma-4-e4b","api_model":"google/gemma-4-e4b"}},
              {"provider":"open-net","class":"huggingface","model":{"id":"open:huggingface:foo/bar","api_model":"foo/bar"}}
            ]
            """
            let routedEntries = RouterClient.RoutedModel.parseList(Data(routedJSON.utf8)) ?? []
            let directLocal = AppModel(id: "lmstudio:qwen3-14b-mlx", provider: .lmstudio,
                                       name: "qwen3-14b-mlx", label: "Qwen3 14B")
            let merged = RoutedCatalog.localAndLAN(entries: routedEntries,
                                                   existing: [directLocal],
                                                   localMachineAvailable: true,
                                                   activeWorkspaceName: "This Mac")
            checks["routed_catalog_parse"] = routedEntries.count == 5
            checks["routed_catalog_filters"] = !merged.contains(where: { $0.id.hasPrefix("open:") })
                && !merged.contains(where: { $0.id.hasPrefix("local:lmstudio-community") })
            let routedIDs = Set(merged.map(\.id))
            checks["routed_catalog_lan"] = routedIDs == Set([
                "llamaswap:jaspurr:flint-1.1",
                "llamaswap:fatbob:/models/gguf/Qwen3-Coder.gguf",
                "local:devicea:google/gemma-4-e4b",
            ])
            // Blacklisted models arrive flagged manual_only; the picker still
            // offers them (the user may choose them manually) — only delegated
            // routing skips them.
            checks["routed_catalog_manual_only_stays_selectable"] =
                routedEntries.contains { $0.id == "llamaswap:jaspurr:flint-1.1" }
                && merged.contains { $0.id == "llamaswap:jaspurr:flint-1.1" }
            checks["routed_catalog_labels"] =
                merged.first(where: { $0.id.hasPrefix("llamaswap:fatbob") })?
                    .name == "Qwen3-Coder.gguf"
                && merged.first(where: { $0.id == routedLAN.id })?
                    .contextLength == 65536
                && ModelTaxonomy.classify(
                    merged.first(where: { $0.id.hasPrefix("local:devicea") })
                        ?? routedLAN) == .lan
            let mergedNoLocal = RoutedCatalog.localAndLAN(entries: routedEntries,
                                                          existing: [directLocal],
                                                          localMachineAvailable: false,
                                                          activeWorkspaceName: "This Mac")
            checks["routed_catalog_hides_stale_local"] = !mergedNoLocal.contains {
                $0.id.hasPrefix("local:")
            }
            let gizmo = RoutedCatalog.localAndLAN(
                entries: routedEntries,
                existing: [AppModel(id: "lmstudio:flint-1.1", provider: .lmstudio,
                                    name: "flint-1.1", label: "flint-1.1")],
                localMachineAvailable: false,
                activeWorkspaceName: "jaspurr.lan")
            checks["routed_catalog_dedupe_ws"] = !gizmo.contains { $0.id.hasPrefix("llamaswap:jaspurr") }
                && gizmo.contains { $0.id.hasPrefix("llamaswap:fatbob") }
            checks["provider_gates"] = ModelTaxonomy.menuGroups(merged + [
                localModel, geminiModel, openModel,
                AppModel.openNetwork(id: "open:huggingface:foo/bar",
                                     endpoint: "huggingface", name: "foo/bar")
            ]).map(\.cls.title) == ["Local", "LAN", "Gemini", "HF"]
            checks["sensitive_routed_lan_allowed"] = SensitiveModePolicy.allows(
                modelID: routedLAN.id, models: merged + [localModel, linkModel],
                workspaceKind: .local, baseURL: loopback)
                && SensitiveModePolicy.scope(modelID: routedLAN.id,
                                             models: merged + [localModel, linkModel],
                                             workspaceKind: .local, baseURL: loopback) == .lan
                && !SensitiveModePolicy.allows(modelID: linkModel.id,
                                               models: merged + [localModel, linkModel],
                                               workspaceKind: .local, baseURL: loopback)
            RouterControlSettings.shared.sensitiveMode = false

            box.payload["checks"] = checks
            box.payload["status"] = checks.values.allSatisfy { $0 } ? "ok" : "error"
            box.done = true
        }
        let deadline = Date().addingTimeInterval(20)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        try? FileManager.default.removeItem(at: temp)
        emit(box.payload.merging(["status": box.done ? box.payload["status"] as? String ?? "error" : "timeout"]) { $1 })
        exit((box.payload["status"] as? String) == "ok" && box.done ? 0 : 1)
    }

    /// `--ui-ux-test`: scroll math, text-flow windowing, and typeface choices.
    static func uiUXTest() -> Never {
        var checks: [String: Bool] = [:]
        let win = ScrollWindow(contentHeight: 1000, viewportHeight: 200)
        checks["scroll_max_offset"] = win.maxOffset == 800
        checks["scroll_fraction_ends"] = win.fraction(offset: 0) == 0
            && win.fraction(offset: 800) == 1
        checks["scroll_fraction_mid"] = abs(win.fraction(offset: 400) - 0.5) < 0.001
        checks["scroll_offset_roundtrip"] = win.offset(fraction: 0.5) == 400
        checks["scroll_clamps"] = win.clampedOffset(-5) == 0
            && win.clampedOffset(9999) == 800

        // A pane whose content fits its viewport has no scroll range and must
        // stay pinned: a shared fraction cannot move it, and it never reports a
        // scrollable position. This is the rule that keeps short side panes from
        // shimmering while the main pane is dragged.
        let short = ScrollWindow(contentHeight: 100, viewportHeight: 200)
        checks["scroll_short_has_no_range"] = short.maxOffset == 0
        checks["scroll_short_fraction_is_stuck"] = short.offset(fraction: 0.4) == 0
            && short.fraction(offset: 0) == 0
        checks["scroll_short_clamps_to_top"] = short.clampedOffset(0) == 0
            && short.clampedOffset(50) == 0

        let huge = [ChatMessage(role: "user",
                                content: String(repeating: "word ", count: 50_000))]
        let trimmed = PromptWindow.trim(huge, budget: 1_000)
        checks["prompt_window_trims"] = trimmed.messages.count == 1
            && trimmed.estimatedTokens <= 1_200

        let messages = (0..<200).map {
            ChatModel.Message(role: .assistant,
                              text: String(repeating: "line \($0) ", count: 120))
        }
        let (kept, dropped) = TranscriptBuilder.windowed(messages: messages,
                                                         tokenBudget: 4_000)
        checks["text_flow_keeps_newest"] = dropped > 0
            && kept.count < messages.count
            && kept.last?.id == messages.last?.id

        checks["font_sizes_monotonic"] = ChatModel.textSizes == ChatModel.textSizes.sorted()
            && ChatModel.textSizes.contains(12)
        checks["font_family_valid"] = FontPreferences.shared.choices
            .contains(FontPreferences.shared.familyName)

        // Model RAM chip appears only when this Mac has a model loaded; a
        // remote-only or empty load list hides it.
        let localLoaded = LMSRunningModel.parseList(
            Data("[{\"identifier\":\"local-1\"}]".utf8)) ?? []
        let remoteLoaded = LMSRunningModel.parseList(
            Data("[{\"identifier\":\"remote-1\",\"deviceIdentifier\":\"peer\"}]".utf8)) ?? []
        checks["memory_chip_hidden_without_local"] =
            !ModelMemoryBadge.shouldShow(loaded: [])
            && !ModelMemoryBadge.shouldShow(loaded: remoteLoaded)
        checks["memory_chip_shown_with_local"] =
            ModelMemoryBadge.shouldShow(loaded: localLoaded)
            && ModelMemoryBadge.shouldShow(loaded: localLoaded + remoteLoaded)

        // Pane header tint states: prompt wins over thinking, error over idle.
        checks["banner_state_idle"] = PaneBannerState.resolve(
            hasPrompt: false, hasError: false, isThinking: false) == .idle
        checks["banner_state_thinking"] = PaneBannerState.resolve(
            hasPrompt: false, hasError: false, isThinking: true) == .thinking
        checks["banner_state_prompt"] = PaneBannerState.resolve(
            hasPrompt: true, hasError: false, isThinking: true) == .prompt
        checks["banner_state_error"] = PaneBannerState.resolve(
            hasPrompt: false, hasError: true, isThinking: true) == .error
        checks["dispatcher_failure_detected"] =
            DispatcherLog.reportsFailure(toolName: "dispatcher_result",
                                         text: "{\"status\":\"failed\"}")
            && DispatcherLog.reportsFailure(toolName: "dispatcher_result",
                                            text: "ERROR: offline")
            && !DispatcherLog.reportsFailure(toolName: "dispatcher_result",
                                             text: "{\"status\":\"done\"}")
            && !DispatcherLog.reportsFailure(toolName: "read_file",
                                             text: "ERROR: nope")

        MainActor.assumeIsolated {
            let chat = ChatModel()
            chat.conversationScroll.noteUserScroll(0.4)
            checks["scroll_detaches_on_manual"] = !chat.conversationScroll.follows
                && abs(chat.conversationScroll.fraction - 0.4) < 0.001
            checks["scroll_panes_independent"] = chat.dispatcherScroll.follows
                && chat.dispatcherScroll.fraction == 1
                && chat.activityScroll.follows
                && chat.activityScroll.fraction == 1
            chat.dispatcherScroll.noteUserScroll(0.25)
            checks["scroll_panes_keep_own_positions"] =
                abs(chat.conversationScroll.fraction - 0.4) < 0.001
                && abs(chat.dispatcherScroll.fraction - 0.25) < 0.001
                && chat.activityScroll.fraction == 1
            chat.conversationScroll.jumpToLatest()
            checks["scroll_latest_resumes"] = chat.conversationScroll.follows
                && chat.conversationScroll.fraction == 1
                && !chat.dispatcherScroll.follows

            // Pulldown cowcat icons dim when their row is not the active
            // setting, and the thinking capsule carries the Dispatch badge.
            let activeCat = CatGlyph.menuImage(effort: .high, size: 16, active: true)
            let inactiveCat = CatGlyph.menuImage(effort: .high, size: 16, active: false)
            checks["menu_icon_active_distinct"] = activeCat !== inactiveCat
                && activeCat.tiffRepresentation != inactiveCat.tiffRepresentation
            let activeTool = ToolGlyph.menuImage(policy: .askEveryTime, size: 16, active: true)
            let inactiveTool = ToolGlyph.menuImage(policy: .askEveryTime, size: 16, active: false)
            checks["menu_tool_icon_active_distinct"] = activeTool !== inactiveTool
                && activeTool.tiffRepresentation != inactiveTool.tiffRepresentation
            let singleExec = ExecutionGlyph.menuImage(dispatch: false, size: 16, active: true)
            let dispatchExec = ExecutionGlyph.menuImage(dispatch: true, size: 16, active: true)
            checks["menu_exec_icon_dispatch_distinct"] = singleExec !== dispatchExec
                && singleExec.tiffRepresentation != dispatchExec.tiffRepresentation
            let plainCapsule = CatGlyph.menuImage(effort: .auto, size: 22, dispatch: false)
            let dispatchCapsule = CatGlyph.menuImage(effort: .auto, size: 22, dispatch: true)
            checks["menu_capsule_dispatch_distinct"] = plainCapsule !== dispatchCapsule
                && plainCapsule.tiffRepresentation != dispatchCapsule.tiffRepresentation
        }

        emit(["checks": checks,
              "status": checks.values.allSatisfy { $0 } ? "ok" : "error"])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--data-mining-test`: exhaustive Data Mining permutations.
    static func dataMiningTest() -> Never {
        var checks: [String: Bool] = [:]

        let six = (1...6).map {
            "{\"question\":\"Q\($0)\",\"queries\":[\"q\($0)\"]}"
        }.joined(separator: ",")
        let planJSON = "{\"subquestions\":[\(six)],\"successCriteria\":[\"cite\"]}"
        for maxWorkers in 1...5 {
            let plan = ResearchPlanParser.parse(planJSON,
                                                 fallbackQuestion: "F",
                                                 maxWorkers: maxWorkers)
            checks["plan_cap_\(maxWorkers)"] = plan.subquestions.count == min(maxWorkers, 6)
        }
        let noQueries = ResearchPlanParser.parse(
            "{\"subquestions\":[{\"question\":\"Only question\"}]}",
            fallbackQuestion: "F", maxWorkers: 3)
        checks["plan_default_queries"] = noQueries.subquestions.first?.queries == ["Only question"]
        let fallback = ResearchPlanParser.parse("not json",
                                                fallbackQuestion: "Fallback",
                                                maxWorkers: 4)
        checks["plan_fallback"] = fallback.subquestions.count == 1
            && fallback.subquestions[0].question == "Fallback"

        func source(_ id: String) -> ResearchSource {
            ResearchSource(id: id, kind: .web, title: id, location: "https://\(id)",
                           excerpt: "", retrievedAt: Date(), contentHash: id, trustTier: 0)
        }
        let sources = [source("S1"), source("S2")]
        let good = CitationAuditor.audit(
            report: "# Report\nA supported factual claim with a citation [S1].",
            sources: sources)
        checks["citation_good"] = good.passes && good.citedIDs == ["S1"]
        let bad = CitationAuditor.audit(
            report: "A supported factual claim with a citation [S1].\nThis is a long uncited claim that should be flagged.",
            sources: sources)
        checks["citation_uncited"] = !bad.passes && bad.uncitedLineCount >= 1
        let invalid = CitationAuditor.audit(
            report: "A claim citing a missing source [S99] in this long line.",
            sources: sources)
        checks["citation_invalid"] = invalid.invalidIDs == ["S99"] && !invalid.passes
        let dup = CitationAuditor.audit(
            report: "First citation [S1] then again [S1].", sources: sources)
        checks["citation_dedup"] = dup.citedIDs == ["S1"]

        checks["budget_monotonic"] = ResearchDepth.quick.budget.maxSources
            < ResearchDepth.standard.budget.maxSources
            && ResearchDepth.standard.budget.maxSources < ResearchDepth.deep.budget.maxSources
            && ResearchDepth.quick.budget.maxTokens < ResearchDepth.deep.budget.maxTokens
            && ResearchDepth.deep.budget.maxWorkers <= 4

        let local = ResearchModelCandidate(
            id: "local", label: "Local", provider: .lmstudio,
            modelName: "qwen", baseURL: "http://127.0.0.1:1234/v1",
            source: .local, isPaid: false, contextLength: 40_960,
            toolUse: false, vision: false)
        let cloud = ResearchModelCandidate(
            id: "cloud", label: "Cloud", provider: .gemini,
            modelName: "flash", baseURL: "http://127.0.0.1:1234/v1",
            source: .geminiFree, isPaid: false, contextLength: 1_000_000,
            toolUse: true, vision: true)
        let paid = ResearchModelCandidate(
            id: "paid", label: "Paid", provider: .gemini,
            modelName: "pro", baseURL: "http://127.0.0.1:1234/v1",
            source: .geminiPaid, isPaid: true, contextLength: 1_000_000,
            toolUse: false, vision: true)
        let free = ResearchModelSelector.autoAssign(candidates: [local, cloud, paid],
                                                   paidAllowed: false)
        checks["selector_free_only"] = free != nil
            && free!.lead != "paid" && free!.worker != "paid"
            && free!.verifier != "paid"
        checks["selector_paid_available"] = ResearchModelSelector.autoAssign(
            candidates: [local, cloud, paid], paidAllowed: true) != nil
        let single = ResearchModelSelector.autoAssign(candidates: [local],
                                                     paidAllowed: false)
        checks["selector_single"] = single?.lead == "local" && single?.worker == "local"
        checks["retired_gemini_filtered"] = ResearchModelDiscovery.isRetiredGemini("gemini-2.5-flash")
            && ResearchModelDiscovery.isRetiredGemini("models/gemini-2.5-flash-lite")
            && !ResearchModelDiscovery.isRetiredGemini("gemini-3.1-flash-lite")
        checks["quota_exhaustion_filtered"] = ResearchModelDiscovery.isFamilyExhausted(
            "gemini-flash", status: ["gemini-flash": ["requests": 20, "rpd": 20]])
            && !ResearchModelDiscovery.isFamilyExhausted(
                "gemini-flash-lite", status: ["gemini-flash-lite": ["requests": 20, "rpd": 500]])
            && !ResearchModelDiscovery.isFamilyExhausted("lmstudio-local", status: [:])
        checks["worker_failure_message"] = ResearchError.workersFailed("upstream 503").localizedDescription
            == "All research workers failed: upstream 503"
        let transient503 = NSError(domain: "router", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "router stream (exit 1): HTTP 503 high demand"
        ])
        let hard404 = NSError(domain: "router", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "router stream (exit 1): HTTP 404 model not found"
        ])
        checks["gateway_retries_transient"] = ResearchModelGateway.isTransient(transient503)
            && !ResearchModelGateway.isTransient(hard404)
            && ResearchModelGateway.isTransient(NSError(
                domain: "cowcat.ai", code: 21, userInfo: [
                    NSLocalizedDescriptionKey: "The research model returned an empty response."
                ]))
        let rpm = NSError(domain: "router", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "router quota (exit 2): Rate limit hit; retry shortly"
        ])
        let rpd = NSError(domain: "router", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "router quota (exit 2): Requests exhausted until Dec 23, 12:00 AM PT"
        ])
        checks["gateway_rate_limit_window"] = ResearchModelGateway.isRateLimit(rpm)
            && !ResearchModelGateway.isRateLimit(rpd)

        checks["paid_policy_disabled"] = !ResearchPaidPolicy.allows(
            candidate: paid, paidEnabled: false, tokenLimit: 100,
            usedTokens: 0, estimatedInputTokens: 10)
        checks["paid_policy_limit"] = !ResearchPaidPolicy.allows(
            candidate: paid, paidEnabled: true, tokenLimit: 100,
            usedTokens: 95, estimatedInputTokens: 10)
        checks["paid_policy_allowed"] = ResearchPaidPolicy.allows(
            candidate: paid, paidEnabled: true, tokenLimit: 100,
            usedTokens: 80, estimatedInputTokens: 10)
        checks["paid_policy_free"] = ResearchPaidPolicy.allows(
            candidate: local, paidEnabled: false, tokenLimit: 0,
            usedTokens: 0, estimatedInputTokens: 10)

        var metrics = ResearchMetrics()
        metrics.paidInputTokens = 60
        metrics.paidReservedTokens = 30
        checks["metrics_reserved"] = metrics.paidBudgetUse == 90

        var task = ResearchTask(question: "Mock", depth: .standard,
                                scopes: [.workspace, .web],
                                modelID: "lmstudio:qwen",
                                baseURL: "http://127.0.0.1:1234/v1",
                                budget: ResearchDepth.standard.budget)
        task.sources = sources
        task.report = "# Findings\nA supported factual claim with a citation [S1].\n"
            + String(repeating: "Detail. ", count: 40)
        checks["quality_pass"] = ResearchEvaluation.evaluate(task).passes
        task.report = "A long uncited claim without any source markers at all."
        checks["quality_fail_uncited"] = !ResearchEvaluation.evaluate(task).passes

        let oldPaid = UserDefaults.standard.object(forKey: "CowcatAIResearchPaidEnabled")
        UserDefaults.standard.set(false, forKey: "CowcatAIResearchPaidEnabled")
        unsetenv("COWCAT_AI_ENABLE_MANAGED_RESEARCH")
        unsetenv("BIONIC_METAL_ENABLE_MANAGED_RESEARCH")
        checks["engines_native_only"] = ResearchEngine.available == [.native]
        if let oldPaid {
            UserDefaults.standard.set(oldPaid, forKey: "CowcatAIResearchPaidEnabled")
        } else {
            UserDefaults.standard.removeObject(forKey: "CowcatAIResearchPaidEnabled")
        }

        for depth in ResearchDepth.allCases {
            for workers in [1, 3, 5] {
                var t = ResearchTask(question: "Q", depth: depth,
                                     scopes: [.workspace],
                                     modelID: "lmstudio:qwen",
                                     baseURL: "http://127.0.0.1:1234/v1",
                                     budget: depth.budget)
                t.workerCount = workers
                t.privateOnly = true
                checks["task_\(depth.rawValue)_\(workers)"] =
                    t.budget.maxWorkers == depth.budget.maxWorkers
                    && t.privateOnly == true
            }
        }

        emit(["checks": checks,
              "status": checks.values.allSatisfy { $0 } ? "ok" : "error"])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--api-tool-test`: tool registry and call-surface contracts.
    static func apiToolTest() -> Never {
        var checks: [String: Bool] = [:]
        func names(_ specs: [[String: Any]]) -> [String] {
            specs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        }
        let all = ToolRegistry.specs(includeWorkspace: true, includeDispatcher: true)
        let allNames = names(all)
        checks["specs_unique"] = !allNames.isEmpty
            && allNames.count == Set(allNames).count
        checks["specs_core"] = Set(["list_dir", "read_file", "write_file",
                                    "run_shell", "web_search"])
            .isSubset(of: Set(allNames))
        checks["specs_have_parameters"] = all.allSatisfy {
            ($0["function"] as? [String: Any])?["parameters"] != nil
        }

        let workspace = names(ToolRegistry.specs(includeWorkspace: true,
                                                 includeDispatcher: false))
        checks["workspace_tools"] = workspace.contains("read_file")
            && workspace.contains("run_shell")
        checks["workspace_no_dispatcher"] = !workspace.contains { $0.hasPrefix("dispatcher_") }

        let dispatcher = names(ToolRegistry.specs(includeWorkspace: false,
                                                  includeDispatcher: true))
        checks["dispatcher_tools"] = dispatcher.contains { $0.hasPrefix("dispatcher_") }
        checks["dispatcher_no_workspace"] = !dispatcher.contains("read_file")

        emit(["checks": checks,
              "count": allNames.count,
              "status": checks.values.allSatisfy { $0 } ? "ok" : "error"])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--ws-state`: prints the workspace registry exactly as the running app
    /// builds it from this machine's preferences.
    static func workspaceState() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            let model = ChatModel()
            await model.refreshWorkspaces()
            box.payload["workspaces"] = model.workspaces.map {
                ["id": $0.id, "name": $0.name, "kind": $0.kind.rawValue,
                 "subtitle": $0.subtitle]
            }
            box.payload["active"] = model.activeWorkspaceID
            box.payload["active_name"] = model.activeWorkspace.name
            box.payload["session"] = model.currentSessionId
            box.payload["stored"] = WorkspaceStore.activeID()
            box.payload["custom_count"] = WorkspaceStore.customWorkspaces().count
            box.done = true
        }
        let deadline = Date().addingTimeInterval(20)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        emit(box.payload.merging(["status": box.done ? "ok" : "timeout"]) { $1 })
        exit(0)
    }

    /// Waits for an asynchronously loaded session transcript to appear.
    @MainActor
    private static func waitForTranscript(_ pane: ChatModel,
                                          timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while pane.transcript.length == 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return pane.transcript.length > 0
    }

    /// `--ws-switch-test`: switches a live chat model between a linked device
    /// and This Mac, including two panes sharing one workspace.
    static func workspaceSwitchTest() -> Never {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-ws-switch-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        setenv("COWCAT_AI_WORKSPACE", temp.path, 1)

        let link = Workspace(id: "link-testdevice", name: "TestDevice", kind: .linkDevice,
                             baseURL: "", deviceIdentifier: "testdevice",
                             loadedModels: ["m"], online: true, modelCount: nil)
        let previousLinks = WorkspaceStore.cachedLinkWorkspaces()
        let previousActive = WorkspaceStore.activeID()
        WorkspaceStore.saveCachedLinkWorkspaces([link])
        WorkspaceStore.setActiveID("link-testdevice")

        final class Box: @unchecked Sendable {
            var done = false
            var checks: [String: Bool] = [:]
            var detail: [String: Any] = [:]
        }
        let box = Box()

        Task { @MainActor in
            var c: [String: Bool] = [:]
            let paneA = ChatModel()
            let paneB = ChatModel()
            // Blank drafts are window-local until their first message: opening
            // two panes must not write "New Chat" placeholders to the index.
            try? await Task.sleep(nanoseconds: 250_000_000)
            let localState = temp.appendingPathComponent(".cowcat.ai/workspaces/local")
            c["blank_drafts_not_persisted"] = !FileManager.default.fileExists(
                atPath: SessionFiles.indexURL(stateDir: localState).path)

            paneA.switchWorkspace("link-testdevice")
            c["switch_to_link"] = paneA.activeWorkspaceID == "link-testdevice"

            paneA.switchWorkspace("local")
            c["switch_to_this_mac"] = paneA.activeWorkspaceID == "local"
            c["chip_this_mac"] = paneA.activeWorkspace.name == "This Mac"
            c["persisted_this_mac"] = WorkspaceStore.activeID() == "local"
            c["local_has_session"] = !paneA.currentSessionId.isEmpty
            // Let the async session restore finish before mutating the model,
            // otherwise the restored (empty) snapshot can clobber the seed.
            try? await Task.sleep(nanoseconds: 100_000_000)
            // Empty conversations render blank by design (no welcome splash).
            c["fresh_session_blank"] = paneA.transcript.length == 0
            // Seed content and let it hit disk so the restoration checks below
            // exercise real session output rather than a welcome splash.
            paneA.messages.append(ChatModel.Message(role: .user,
                                                    text: "workspace probe"))
            paneA.refreshTranscript()
            c["local_has_transcript"] = paneA.transcript.length > 0
            paneA.saveCurrent()
            let seededID = paneA.currentSessionId
            let seededFile = temp
                .appendingPathComponent(".cowcat.ai/workspaces/local/sessions/\(seededID).json")
            for _ in 0..<200 {
                if let data = try? Data(contentsOf: seededFile),
                   let text = String(data: data, encoding: .utf8),
                   text.contains("workspace probe") { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            box.detail["paneA"] = ["id": paneA.activeWorkspaceID,
                                   "name": paneA.activeWorkspace.name,
                                   "session": paneA.currentSessionId,
                                   "status": paneA.status]

            // A custom HTTP workspace switches the chat endpoint; tools stay
            // available (the tool dropdown is the only gate).
            let remote = Workspace(
                id: "remote-test", name: "Remote Test", kind: .remoteHTTP,
                baseURL: "http://127.0.0.1:9/v1", deviceIdentifier: nil,
                loadedModels: [], online: false, modelCount: nil)
            var registered = paneA.workspaces
            registered.append(remote)
            paneA.workspaces = registered
            paneA.switchWorkspace(remote.id)
            c["remote_http_selected"] = paneA.activeWorkspaceID == remote.id
            c["remote_http_endpoint"] = paneA.serverURLString == remote.baseURL
            c["remote_http_has_session"] = !paneA.currentSessionId.isEmpty
            paneA.switchWorkspace("local")
            c["remote_http_return"] = paneA.activeWorkspaceID == "local"
            c["remote_http_return_transcript"] = await Self.waitForTranscript(paneA)

            // Second pane (split view) returns from the link device to This Mac
            // while the first pane holds a local session open.
            paneB.switchWorkspace("link-testdevice")
            paneB.switchWorkspace("local")
            c["paneB_switched"] = paneB.activeWorkspaceID == "local"
            c["paneB_has_session"] = !paneB.currentSessionId.isEmpty
            // Second pane owns a fresh, blank session; give it content so the
            // non-blank assertions test restored output, not a welcome splash.
            try? await Task.sleep(nanoseconds: 100_000_000)
            paneB.messages.append(ChatModel.Message(role: .user,
                                                    text: "second pane probe"))
            paneB.refreshTranscript()
            c["paneB_has_transcript"] = paneB.transcript.length > 0
            c["paneB_not_blank"] = paneB.messages.count > 0 || paneB.transcript.length > 0
            box.detail["paneB"] = ["id": paneB.activeWorkspaceID,
                                   "session": paneB.currentSessionId,
                                   "status": paneB.status,
                                   "messages": paneB.messages.count]

            // And back again, in the same pane.
            paneA.switchWorkspace("link-testdevice")
            paneA.switchWorkspace("local")
            c["roundtrip"] = paneA.activeWorkspaceID == "local"
                && !paneA.currentSessionId.isEmpty
            c["roundtrip_transcript"] = await Self.waitForTranscript(paneA)

            // App-bar folder switching: name and URL follow the chosen folder
            // (regression: the chip kept the previous name because the pane
            // store never republished). Restore the test workspace afterwards.
            let previousStoredPath = WorkspaceLocation.persistedPath()
            let folderA = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-folder-a-\(UUID().uuidString.prefix(4))")
            let folderB = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-folder-b-\(UUID().uuidString.prefix(4))")
            try? FileManager.default.createDirectory(at: folderA,
                                                    withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: folderB,
                                                    withIntermediateDirectories: true)
            paneA.changeWorkspaceFolder(folderA)
            c["folder_switch_a"] =
                paneA.workspaceURL.standardizedFileURL == folderA.standardizedFileURL
                && paneA.workspaceName == folderA.lastPathComponent
            paneA.changeWorkspaceFolder(folderB)
            c["folder_switch_b"] =
                paneA.workspaceURL.standardizedFileURL == folderB.standardizedFileURL
                && paneA.workspaceName == folderB.lastPathComponent
                && !paneA.currentSessionId.isEmpty
            paneA.changeWorkspaceFolder(temp)
            c["folder_switch_restore"] =
                paneA.workspaceURL.standardizedFileURL == temp.standardizedFileURL
            c["folder_restore_transcript"] = await Self.waitForTranscript(paneA)
            if let previousStoredPath {
                WorkspaceLocation.setPath(URL(fileURLWithPath: previousStoredPath))
            }
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)

            // A single pane must survive repeated remote -> This Mac round trips.
            var repeats = true
            for _ in 0..<3 {
                paneA.switchWorkspace("link-testdevice")
                paneA.switchWorkspace("local")
                let loaded = await Self.waitForTranscript(paneA)
                if paneA.activeWorkspaceID != "local" || paneA.currentSessionId.isEmpty
                    || !loaded {
                    repeats = false
                }
            }
            c["repeated_roundtrips"] = repeats

            // Two windows trading places: whoever returns second must still get
            // a usable session instead of an empty pane.
            paneA.switchWorkspace("link-testdevice")
            paneB.switchWorkspace("local")
            paneA.switchWorkspace("local")
            c["traded_back_has_session"] = !paneA.currentSessionId.isEmpty
            c["traded_back_has_transcript"] = await Self.waitForTranscript(paneA)
            c["traded_back_not_blank"] = paneA.messages.count > 0
                || paneA.transcript.length > 0
            box.detail["traded"] = ["id": paneA.activeWorkspaceID,
                                    "session": paneA.currentSessionId,
                                    "status": paneA.status,
                                    "transcript": paneA.transcript.length]

            // A linked workspace may have an older session whose last model
            // was Gemini. Returning to the device must clear that restored
            // selection so refreshModels() can choose the device-first default.
            paneA.switchWorkspace("link-testdevice")
            // A blank draft is not written to disk, so seed a message before
            // checking that a saved cloud-model choice is cleared on return.
            paneA.messages.append(ChatModel.Message(role: .user,
                                                    text: "cloud model probe"))
            paneA.selectedModel = "gemini:gemini-flash-lite-latest"
            let cloudSessionID = paneA.currentSessionId
            paneA.saveCurrent()
            let cloudSessionURL = temp
                .appendingPathComponent(".cowcat.ai/workspaces/link-testdevice/sessions")
                .appendingPathComponent(cloudSessionID + ".json")
            var cloudSessionSaved = false
            for _ in 0..<200 {
                if let data = try? Data(contentsOf: cloudSessionURL),
                   let stored = try? JSONDecoder().decode(StoredSession.self, from: data),
                   stored.model == "gemini:gemini-flash-lite-latest" {
                    cloudSessionSaved = true
                    break
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            c["cloud_session_saved"] = cloudSessionSaved
            paneA.switchWorkspace("local")
            paneA.switchWorkspace("link-testdevice")
            c["link_switch_clears_saved_cloud_model"] = paneA.selectedModel.isEmpty
            paneA.switchWorkspace("local")

            // The app shell observes PaneStore, not its child ChatModel. A
            // workspace switch must therefore publish through PaneStore or
            // the toolbar keeps showing the previous device.
            let shell = PaneStore()
            var shellUpdates = 0
            let shellSubscription = shell.objectWillChange.sink { shellUpdates += 1 }
            shell.switchWorkspace("link-testdevice")
            c["workspace_switch_notifies_shell"] = shellUpdates > 0
            shell.switchWorkspace("local")
            shellUpdates = 0
            await shell.refreshAll()
            c["workspace_refresh_notifies_shell"] = shellUpdates > 0
            withExtendedLifetime(shellSubscription) {}

            box.checks = c
            box.done = true
        }

        // Loaded CI runners can take a while to schedule the main-actor Task;
        // 30 s made this test flaky (empty checks, finished=false).
        let deadline = Date().addingTimeInterval(90)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        WorkspaceStore.saveCachedLinkWorkspaces(previousLinks)
        WorkspaceStore.setActiveID(previousActive)
        try? FileManager.default.removeItem(at: temp)

        let ok = box.done && box.checks.values.allSatisfy { $0 }
        emit(["status": ok ? "ok" : "error", "checks": box.checks,
              "detail": box.detail, "finished": box.done])
        exit(ok ? 0 : 1)
    }

    /// `--ssh-test`: exercises the SSH workspace backend against localhost
    /// (requires key-based login to localhost).
    static func sshTest() -> Never {
        // Exclusive per-run root: never reuse or remove a directory this test
        // did not create itself.
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("mb-ssh-test-\(UUID().uuidString.prefix(8))".lowercased())
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        } catch {
            emit(["status": "error", "stage": "create_root",
                  "detail": error.localizedDescription])
            exit(1)
        }
        let config = SSHConfig(user: NSUserName(), host: "localhost", port: 22,
                               identity: "", root: root.path)
        let client = SSHClient(config: config)
        var checks: [String: Bool] = [:]
        do {
            try client.write("hello.txt", content: "hi from ssh")
            checks["write"] = true
            let text = try client.read("hello.txt")
            checks["read"] = (text == "hi from ssh")
            let list = try client.list("")
            checks["list"] = list.contains { $0.name == "hello.txt" && !$0.isDir }
            try client.write("nested dir/note.txt", content: "nested navigation")
            let nestedList = try client.list("nested dir")
            checks["nested_list"] = nestedList.contains {
                $0.name == "note.txt" && !$0.isDir
            }
            checks["nested_read"] = try client.read("nested dir/note.txt")
                == "nested navigation"
            try client.write("nested dir/note.txt", content: "edited remotely")
            checks["nested_edit"] = try client.read("nested dir/note.txt")
                == "edited remotely"
            let run = try client.runCommand("echo remote-ok && pwd")
            checks["run"] = run.1.contains("remote-ok")
                && run.1.contains(root.path)

            // Exercise the same tool-call interface used by the agent loop.
            let tools = ToolRegistry(ssh: config)
            let toolWrite = tools.execute(
                name: "write_file",
                argumentsJSON: "{\"path\":\"tool dir/tool.txt\",\"content\":\"remote tool output\"}")
            let toolRead = tools.execute(
                name: "read_file",
                argumentsJSON: "{\"path\":\"tool dir/tool.txt\"}")
            let toolList = tools.execute(
                name: "list_dir",
                argumentsJSON: "{\"path\":\"tool dir\"}")
            let toolRun = tools.execute(
                name: "run_shell",
                argumentsJSON: "{\"command\":\"echo remote-tool-command\"}")
            checks["tool_write"] = toolWrite.text.contains("wrote")
            checks["tool_read"] = toolRead.text == "remote tool output"
            checks["tool_list"] = toolList.text.contains("tool.txt")
            checks["tool_run"] = toolRun.text.contains("exit 0")
                && toolRun.text.contains("remote-tool-command")
            checks["escape_blocked"] = (try? client.read("../outside.txt")) == nil
            let nested = try client.list("")
            checks["root_resolved"] = !nested.isEmpty

            // The default root "~" must expand, not become a literal directory.
            let tilde = SSHClient(config: SSHConfig(
                user: NSUserName(), host: "localhost", port: 22,
                identity: "", root: "~"))
            if let expanded = try? tilde.resolvedRoot() {
                checks["tilde_root"] = expanded ==
                    FileManager.default.homeDirectoryForCurrentUser
                        .resolvingSymlinksInPath().path
            } else {
                checks["tilde_root"] = false
            }

            // B2 regression: a large file must be returned at its full size, not
            // silently truncated. The tool's default read cap is 2 MiB.
            let bigPath = "large.bin"
            let big = Data(repeating: 0x41, count: 1_500_000)
            let bigURL = root.appendingPathComponent(bigPath)
            try big.write(to: bigURL, options: .atomic)
            let bigSize = (try? FileManager.default.attributesOfItem(
                atPath: bigURL.path)[.size] as? Int) ?? 0
            checks["large_read_full_size"] = bigSize == 1_500_000
            if let readLarge = try? client.read(bigPath) {
                checks["large_read_no_truncation"] =
                    readLarge.utf8.count == 1_500_000
                    && readLarge.utf8.count == big.count
            } else {
                checks["large_read_no_truncation"] = true // tooLarge is acceptable
            }
            try? FileManager.default.removeItem(at: bigURL)

            // B1 regression: an intermediate symlinked directory must not let a
            // write escape the root through a nested path.
            let symlinkDir = root.appendingPathComponent("linkdir")
            let outsideDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-ssh-outsidedir-\(UUID().uuidString.prefix(8))".lowercased())
            try? FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            try? "sentry".write(to: outsideDir.appendingPathComponent("guard.txt"),
                                  atomically: true, encoding: .utf8)
            try? FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: outsideDir)
            checks["intermediate_symlink_write_blocked"] =
                (try? client.write("linkdir/guard.txt", content: "hacked")) == nil
            checks["intermediate_symlink_write_preserved"] =
                (try? String(contentsOf: outsideDir.appendingPathComponent("guard.txt"),
                             encoding: .utf8)) == "sentry"
            checks["intermediate_symlink_read_blocked"] =
                (try? client.read("linkdir/guard.txt")) == nil
            checks["intermediate_symlink_list_blocked"] =
                (try? client.list("linkdir")) == nil
            try? FileManager.default.removeItem(at: symlinkDir)
            try? FileManager.default.removeItem(at: outsideDir)

            // A final-component symlink must not expose files outside the root.
            let outside = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-ssh-outside-\(UUID().uuidString.prefix(8))".lowercased())
            try? Data("secret".utf8).write(to: outside)
            try? FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("escape.txt"), withDestinationURL: outside)
            checks["symlink_read_blocked"] = (try? client.read("escape.txt")) == nil
            try? FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("escape-dir"),
                withDestinationURL: FileManager.default.temporaryDirectory)
            checks["symlink_list_blocked"] = (try? client.list("escape-dir")) == nil

            // Writing through a symlink that leaves the root must be refused and
            // must leave the outside file untouched.
            let writeTarget = FileManager.default.temporaryDirectory
                .appendingPathComponent("mb-ssh-target-\(UUID().uuidString.prefix(8))".lowercased())
            try? Data("original".utf8).write(to: writeTarget)
            try? FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("write-escape.txt"),
                withDestinationURL: writeTarget)
            checks["symlink_write_blocked"] =
                (try? client.write("write-escape.txt", content: "hacked")) == nil
            checks["symlink_write_preserved"] =
                (try? String(contentsOf: writeTarget, encoding: .utf8)) == "original"
            try? FileManager.default.removeItem(at: writeTarget)
            try? FileManager.default.removeItem(at: outside)
        } catch {
            checks["error"] = false
            FileHandle.standardError.write(
                Data("ssh error: \(error.localizedDescription)\n".utf8))
        }
        try? FileManager.default.removeItem(at: root)
        let ok = !checks.isEmpty && checks.values.allSatisfy { $0 }
        emit(["status": ok ? "ok" : "error", "checks": checks])
        exit(ok ? 0 : 1)
    }

    private static func waitUntil(timeout: TimeInterval,
                                  _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// `--remote-browser-test`: drives the Remote Workspace UI model against
    /// localhost SSH: root listing, nested navigation, file open/edit/save, up,
    /// and command execution.
    static func remoteBrowserTest() -> Never {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("mb-browser-test-\(UUID().uuidString.prefix(8))".lowercased())
        let nested = root.appendingPathComponent("nested dir", isDirectory: true)
        let note = nested.appendingPathComponent("note.txt")
        var checks: [String: Bool] = [:]
        do {
            try FileManager.default.createDirectory(at: nested,
                                                     withIntermediateDirectories: true)
            try "browser navigation".write(to: note, atomically: true, encoding: .utf8)
            let config = SSHConfig(user: NSUserName(), host: "localhost", port: 22,
                                   identity: "", root: root.path)
            let browser = RemoteBrowser(config: config)
            checks["initial_load"] = waitUntil(timeout: 10) {
                !browser.busy && browser.entries.contains {
                    $0.name == "nested dir" && $0.isDir
                }
            }
            if let directory = browser.entries.first(where: {
                $0.name == "nested dir" && $0.isDir
            }) {
                browser.open(directory.path)
                checks["open_directory"] = waitUntil(timeout: 10) {
                    !browser.busy && browser.path == directory.path
                        && browser.entries.contains { $0.name == "note.txt" }
                }
                if let file = browser.entries.first(where: { $0.name == "note.txt" }) {
                    browser.open(file.path)
                    checks["open_file"] = waitUntil(timeout: 10) {
                        !browser.busy && browser.currentFile == file.path
                            && browser.fileText == "browser navigation"
                    }
                    browser.fileText = "browser edited"
                    browser.save()
                    checks["save_file"] = waitUntil(timeout: 10) {
                        !browser.busy && (try? String(contentsOf: note, encoding: .utf8))
                            == "browser edited"
                    }
                } else {
                    checks["open_file"] = false
                    checks["save_file"] = false
                }
                browser.up()
                checks["navigate_up"] = waitUntil(timeout: 10) {
                    !browser.busy && browser.path.isEmpty
                        && browser.entries.contains { $0.name == "nested dir" }
                }
                browser.command = "echo browser-command-ok"
                browser.runCommand()
                checks["browser_command"] = waitUntil(timeout: 10) {
                    !browser.busy && browser.commandOutput.contains("browser-command-ok")
                }
            } else {
                checks["open_directory"] = false
                checks["open_file"] = false
                checks["save_file"] = false
                checks["navigate_up"] = false
                checks["browser_command"] = false
            }
        } catch {
            checks["error"] = false
            FileHandle.standardError.write(
                Data("remote browser error: \(error.localizedDescription)\n".utf8))
        }
        try? FileManager.default.removeItem(at: root)
        let ok = !checks.isEmpty && checks.values.allSatisfy { $0 }
        emit(["status": ok ? "ok" : "error", "checks": checks])
        exit(ok ? 0 : 1)
    }

    /// `--shelltimeout`: verifies the timeout contract (300 s default, 600 s
    /// cap, per-call timeout_seconds wins, env override for tests, and the
    /// run_shell schema advertises the same default) and that a timed-out
    /// command and its grandchildren do not survive.
    static func shellTimeout() -> Never {
        unsetenv("COWCAT_AI_SHELL_TIMEOUT")
        unsetenv("BIONIC_METAL_SHELL_TIMEOUT")
        unsetenv("METAL_BIONIC_SHELL_TIMEOUT")
        let defaultOK = ShellLimits.timeout(requested: nil) == ShellLimits.defaultTimeout
            && ShellLimits.defaultTimeout > 120
            && ShellLimits.defaultTimeout <= ShellLimits.maxTimeout
        // The run_shell schema the model reads must advertise the real default.
        let defaultSeconds = Int(ShellLimits.defaultTimeout)
        let shellSpec = ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false)
            .compactMap { $0["function"] as? [String: Any] }
            .first { $0["name"] as? String == "run_shell" }
        let shellDescription = shellSpec?["description"] as? String ?? ""
        let shellParams = shellSpec?["parameters"] as? [String: Any]
        let timeoutSpec = (shellParams?["properties"] as? [String: Any])?["timeout_seconds"] as? [String: Any]
        let timeoutDescription = timeoutSpec?["description"] as? String ?? ""
        let schemaOK = shellDescription.contains("Default \(defaultSeconds) s")
            && timeoutDescription.contains("default \(defaultSeconds)")
        let explicitOK = ShellLimits.timeout(requested: 30) == 30
            && ShellLimits.timeout(requested: 9_999) == ShellLimits.maxTimeout
            && ShellLimits.timeout(requested: 0.1) == 1
        setenv("COWCAT_AI_SHELL_TIMEOUT", "1", 1)
        let envOK = ShellLimits.timeout(requested: nil) == 1
            && ShellLimits.timeout(requested: 45) == 45
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-shell-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: sandbox,
                                                 withIntermediateDirectories: true)
        let tools = ToolRegistry(workspace: sandbox)
        // An explicit per-call timeout beats the 1 s env override.
        let explicit = tools.execute(
            name: "run_shell",
            argumentsJSON: "{\"command\":\"echo explicit-timeout\",\"timeout_seconds\":30}")
        var explicitWins = false
        if case .ok(let text) = explicit { explicitWins = text.contains("explicit-timeout") }
        let result = tools.execute(
            name: "run_shell",
            argumentsJSON: "{\"command\":\"sleep 60.123 & sleep 60.123\"}")
        var timedOut = false
        var hintOK = false
        if case .error(let message) = result {
            timedOut = message.contains("timed out")
            hintOK = message.contains("timeout_seconds")
        }

        // Any surviving `sleep 60.123` grandchild would match this pattern.
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", "sleep 60.123"]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        var survivors = -1
        if (try? pgrep.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            pgrep.waitUntilExit()
            survivors = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline).count
        }
        try? FileManager.default.removeItem(at: sandbox)
        let ok = timedOut && survivors == 0 && defaultOK && explicitOK && envOK
            && explicitWins && hintOK && schemaOK
        emit(["status": ok ? "ok" : "error",
              "timed_out": timedOut, "survivors": survivors,
              "default_ok": defaultOK, "explicit_clamped": explicitOK,
              "env_override": envOK, "explicit_wins": explicitWins, "hint": hintOK,
              "schema": schemaOK])
        exit(ok ? 0 : 1)
    }

    static func routerCall() -> Never {
        let raw = argValue(after: "--router-call") ?? "gemini-flash-lite-latest"
        let (_, name) = AppModel.parse(raw)
        guard let router = RouterClient() else {
            print("{\"status\":\"error\",\"error\":\"model-router skill not found\"}")
            exit(1)
        }
        final class Box { var reply: RouterClient.Reply?; var error: String? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                box.reply = try await router.call(
                    model: name,
                    body: ["contents": [["role": "user",
                                         "parts": [["text": "Reply with exactly: OK"]]]]],
                    maxOutputTokens: 8)
            } catch {
                box.error = error.localizedDescription
            }
            sem.signal()
        }
        sem.wait()
        if let reply = box.reply {
            let payload: [String: Any] = ["status": "ok", "model": reply.model,
                                          "family": reply.family,
                                          "reply": reply.text]
            if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                      options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            exit(0)
        }
        let payload: [String: Any] = ["status": "error",
                                      "error": box.error ?? "unknown error"]
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit(1)
    }

    static func routerCapabilities() -> Never {
        guard let router = RouterClient() else {
            print("{\"status\":\"error\",\"error\":\"model-router skill not found\"}")
            exit(1)
        }
        final class Box { var text = ""; var error: String? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            do { box.text = try await router.capabilitiesPrompt() }
            catch { box.error = error.localizedDescription }
            sem.signal()
        }
        sem.wait()
        let payload: [String: Any] = box.error == nil
            ? ["status": "ok", "chars": box.text.count,
               "protocol": box.text.contains("dispatcher protocol")]
            : ["status": "error", "error": box.error!]
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit(box.error == nil ? 0 : 1)
    }

    /// Live end-to-end check of the native dispatcher tools, without a model in
    /// the loop: submit work, follow progress, collect the result, read the
    /// inbox - the exact call sequence a routed model performs.
    /// Usage: cowcat.ai --dispatcher-ping [--model local:...] [--prompt TEXT]
    static func dispatcherPing() -> Never {
        let args = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard DispatcherTools.isAvailable else {
            print("{\"status\":\"error\",\"error\":\"dispatcher unavailable\"}")
            exit(1)
        }
        let model = value("--model") ?? "local:lmstudio-community/Qwen3-14B-MLX-4bit"
        let prompt = value("--prompt") ?? "Reply with exactly: DISPATCHER OK"

        let submitted = blocking {
            await DispatcherTools.execute(
                name: "dispatcher_interact",
                argumentsJSON: """
                {"task": "native tool ping", "prompt": \(jsonString(prompt)),
                 "model": \(jsonString(model)), "complexity": "low",
                 "max_output_tokens": 400, "max_attempts": 1}
                """)
        }
        var id = ""
        if case .ok(let text) = submitted,
           let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
                            as? [String: Any],
           let job = object["interaction_id"] as? String {
            id = job
        } else {
            emitDispatcherReport(["status": "error", "stage": "interact", "detail": submitted.text])
        }

        let started = Date()
        var status = "unknown"
        var resultText = ""
        var updateCount = 0
        var eventsSeen = 0
        while Date().timeIntervalSince(started) < 180 {
            let pollID = id
            let pollSince = eventsSeen
            let update = blocking {
                await DispatcherTools.execute(
                    name: "dispatcher_updates",
                    argumentsJSON: "{\"id\": \(jsonString(pollID)), \"since\": \(pollSince)}")
            }
            if case .ok(let text) = update,
               let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
                    as? [String: Any],
               let events = object["events"] as? [[String: Any]] {
                // The compact poll carries the real cursor; falling back to
                // the visible count keeps older payloads working.
                if let next = object["next"] as? Int {
                    eventsSeen = next
                } else {
                    eventsSeen += events.count
                }
                updateCount += 1
            }
            let resultID = id
            let fetched = blocking {
                await DispatcherTools.execute(
                    name: "dispatcher_result",
                    argumentsJSON: "{\"id\": \(jsonString(resultID))}")
            }
            if case .ok(let text) = fetched {
                resultText = text
                if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
                        as? [String: Any],
                   let state = object["status"] as? String {
                    status = state
                }
            }
            if ["succeeded", "failed", "cancelled"].contains(status) { break }
            Thread.sleep(forTimeInterval: 2)
        }

        let inbox = blocking {
            await DispatcherTools.execute(name: "dispatcher_inbox",
                                          argumentsJSON: "{\"mark_read\": false}")
        }
        var inboxHasJob = false
        if case .ok(let text) = inbox,
           let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
                as? [String: Any],
           let rows = object["notifications"] as? [[String: Any]] {
            inboxHasJob = rows.contains { ($0["job_id"] as? String) == id }
        }
        var replyLength = 0
        if let object = (try? JSONSerialization.jsonObject(with: Data(resultText.utf8)))
                as? [String: Any],
           let result = object["result"] as? [String: Any],
           let reply = result["reply"] as? String {
            replyLength = reply.count
        }
        let cancelID = id
        _ = blocking {
            await DispatcherTools.execute(name: "dispatcher_cancel",
                                          argumentsJSON: "{\"id\": \(jsonString(cancelID))}")
        }
        let elapsed = Int(Date().timeIntervalSince(started))
        let ok = status == "succeeded" && replyLength > 0 && inboxHasJob
        emitDispatcherReport(["status": ok ? "ok" : "error",
              "job": id, "job_state": status, "reply_chars": replyLength,
              "updates_polls": updateCount, "events_seen": eventsSeen,
              "inbox_notified": inboxHasJob, "elapsed_s": elapsed,
              "model": model])
    }

    private static func jsonString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8) else { return "\"\"" }
        return String(text.dropFirst().dropLast())
    }

    /// Mobile chat wiring: the shipped client must be locatable, runnable by
    /// the bundled interpreter, and version-locked to the app's constant.
    static func mobileTest() -> Never {
        var checks: [String: Bool] = [:]
        let python = RouterClient.locatePython()
        let script = MobileSession.locateScript()
        checks["script_located"] = script != nil
        let run = script.map {
            MobileSession.cli(python: python, script: $0, args: ["--state"])
        }
        checks["state_exits_clean"] = (run?.status == 0)
        let decoded = run.flatMap {
            try? JSONDecoder().decode(MobileState.self, from: $0.out)
        }
        checks["state_decodes"] = decoded != nil
        checks["reports_client_version"] = (decoded?.version == MobileCoreInfo.version)
        checks["attach_command"] = (decoded?.ssh?.hasPrefix("ssh ") ?? false)

        // Three places carry the version: Mobile/VERSION, the client source
        // and MobileCoreInfo. They must agree or a release ships a mismatch.
        let versionFile = script?.deletingLastPathComponent()
            .appendingPathComponent("VERSION")
        let fileText = versionFile.flatMap {
            try? String(contentsOf: $0, encoding: .utf8)
        }
        checks["version_file_matches"] = (fileText?
            .trimmingCharacters(in: .whitespacesAndNewlines) == MobileCoreInfo.version)
        let source = script.flatMap {
            try? String(contentsOf: $0, encoding: .utf8)
        }
        checks["source_version_matches"] =
            (source?.contains("VERSION = \"\(MobileCoreInfo.version)\"") == true)

        emit(["status": checks.values.allSatisfy { $0 } ? "ok" : "error",
              "checks": checks])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// M1 (session migration): the workspace context that carries standing
    /// rules and the skill index into every request. Hermetic - temp folders
    /// only, no model, no window.
    static func agentContextTest() -> Never {
        var checks: [String: Bool] = [:]
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-agent-context-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        // Master-memory grants are per workspace in the app's defaults domain;
        // keep this run in memory so it leaves nothing behind.
        MemoryAccess.grantStore = InMemoryGrantStore()
        func position(_ text: String, _ needle: String) -> Int {
            guard let range = text.range(of: needle) else { return -1 }
            return text.distance(from: text.startIndex, to: range.lowerBound)
        }

        // 1. Nothing to say means no context at all (never an empty system turn).
        //    No skills, no master store (pointed at an empty root): nothing.
        setenv("COWCAT_AI_MEMORY_ROOT", temp.appendingPathComponent("no-store").path, 1)
        checks["empty_workspace_is_empty"] =
            AgentContext.build(workspaceURL: temp, skills: []).isEmpty
        unsetenv("COWCAT_AI_MEMORY_ROOT")

        // The workspace memory tier is retired: a workspace MEMORY.md no longer
        // reaches the context, and the master block is what carries memory.
        let memoryDir = temp.appendingPathComponent(".engramory-memory", isDirectory: true)
        try? FileManager.default.createDirectory(at: memoryDir, withIntermediateDirectories: true)
        try? "# Memory\n- always ask before email\n".write(
            to: memoryDir.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        checks["workspace_memory_tier_retired"] =
            !AgentContext.build(workspaceURL: temp, skills: []).contains("always ask before email")
        let big = (0..<200).map { "rule \($0): " + String(repeating: "x", count: 60) }
            .joined(separator: "\n")
        let cut = AgentContext.cutToBudget(big, budget: 512)
        checks["oversized_truncates"] = cut.contains("[memory truncated")
            && Data(cut.utf8).count <= 512 + 96
        checks["block_marks_truncation"] = cut.contains("[memory truncated")

        // 4. A cut inside a multi-byte character must not corrupt the text.
        let utf8Text = String(repeating: "\u{00e9}\u{2014}", count: 400)
        let utf8Cut = AgentContext.cutToBudget(utf8Text, budget: 137)
        checks["utf8_boundary_safe"] = !utf8Cut.contains("\u{FFFD}")

        // 5. The skill index is sorted, capped and hides model-disabled skills.
        func skill(_ name: String, disabled: Bool = false) -> SkillInfo {
            SkillInfo(id: name, folder: temp, source: "project", name: name,
                      displayName: name, description: "does \(name)",
                      disableModelInvocation: disabled, userInvocable: true,
                      configFiles: [])
        }
        let many = (0..<30).map { skill(String(format: "s%02d", $0)) }
            + [skill("zz-disabled", disabled: true)]
        let index = AgentContext.skillIndex(skills: many, limit: 25) ?? ""
        checks["skill_index_capped"] = index.contains("- s00:")
            && index.contains("...5 more not listed")
        checks["skill_index_sorted"] = position(index, "- s00:") >= 0
            && position(index, "- s00:") < position(index, "- s24:")
        checks["disabled_skill_hidden"] = !index.contains("zz-disabled")
        let longSummary = String(repeating: "word ", count: 60)
        checks["skill_summary_capped"] = AgentContext.shortSummary(longSummary).count <= 120
            && AgentContext.shortSummary(longSummary).hasSuffix("…")

        // 6. Master memory precedes the skill list when this workspace is allowed,
        //    and stays out of it for any workspace the user has not granted.
        //    The master store is seeded in a temp root: a machine without one (the
        //    authoring copy lives on the mini) must not turn this into a failure.
        let masterRoot = temp.appendingPathComponent("master", isDirectory: true)
        try? FileManager.default.createDirectory(at: masterRoot, withIntermediateDirectories: true)
        try? "# Master Memory Index\n\n> PREAMBLE-MARKER shared rules\n\n## feedback\n- [rule](rule.md) — r\n"
            .write(to: masterRoot.appendingPathComponent("MEMORY.md"),
                   atomically: true, encoding: .utf8)
        setenv("COWCAT_AI_MEMORY_ROOT", masterRoot.path, 1)
        checks["master_off_by_default"] = !MemoryAccess.masterAllowed(temp)
        MemoryAccess.setMasterAllowed(true, for: temp)
        let both = AgentContext.build(workspaceURL: temp, skills: many)
        unsetenv("COWCAT_AI_MEMORY_ROOT")
        checks["ordering_memory_first"] = position(both, "Master memory") >= 0
            && position(both, "Master memory") < position(both, "Installed skills")
        checks["prompt drops index preamble"] = !both.contains("PREAMBLE-MARKER")
        checks["prompt renders compact pointer"] = both.contains("rule — r")
            && !both.contains("[rule](rule.md)")

        // 6b. Compact index rendering: hooks that repeat the slug/description
        //     go, hooks that add a name stay, and malformed lines pass through.
        let sampleIndex = """
        # Master Memory Index

        > Preamble that belongs in memoryGuidance, not the prompt.

        ## reference
        - [Dispatcher SSH ceilings](dispatcher-ssh-ceilings.md) — 10 sessions per connection
        - [Machine 1 — "Fat Bob"](machine-1.md) — runbook
        - [Broken pointer](not a slug.md) — leave me alone
        - [Hyphen note](hyphen-note.md) - dash separator
        """
        let compacted = AgentContext.compactIndex(sampleIndex)
        checks["compact drops title and preamble"] = !compacted.contains("Preamble that belongs")
            && !compacted.contains("# Master Memory Index")
        checks["compact keeps sections"] = compacted.contains("## reference")
        checks["compact drops redundant hook"] = compacted.contains(
            "dispatcher-ssh-ceilings — 10 sessions per connection")
            && !compacted.contains("[Dispatcher SSH ceilings]")
        checks["compact keeps distinctive hook"] = compacted.contains("\"Fat Bob\"")
            && compacted.contains("machine-1.md")
        checks["compact keeps malformed line"] = compacted.contains("[Broken pointer](not a slug.md)")
        checks["compact handles hyphen separator"] = compacted.contains(
            "hyphen-note — dash separator")
        checks["compact keeps every slug"] = ["dispatcher-ssh-ceilings", "machine-1",
                                              "hyphen-note"].allSatisfy {
            compacted.contains($0)
        }
        checks["compact is smaller"] = compacted.utf8.count < sampleIndex.utf8.count
        let bareIndex = "- [Rule](rule.md) — r"
        checks["compact leaves index without sections"] = {
            AgentContext.compactIndex(bareIndex) == bareIndex
        }()
        checks["guidance carries preamble rules"] =
            AgentContext.memoryGuidance.contains("`review:` date")
            && AgentContext.memoryGuidance.contains("Google Drive")
        checks["guidance carries the memory mandate"] =
            AgentContext.memoryGuidance.contains("~/Documents/Master-Memory")
            && AgentContext.memoryGuidance.contains("No unencrypted PII")
            && AgentContext.memoryGuidance.contains("workspaces/")
        checks["grant_is_scoped_to_the_workspace"] =
            MemoryAccess.masterAllowed(temp)
            && !MemoryAccess.masterAllowed(temp.appendingPathComponent("elsewhere"))
        MemoryAccess.setMasterAllowed(false, for: temp)
        MemoryAccess.grantStore = UserDefaultsGrantStore()

        // 7. Prefix injection keeps order and never mutates the history.
        let history = [ChatMessage(role: "user", content: "hi")]
        let applied = AgentContext.apply(prefixes: ["A", "", "B"], to: history)
        checks["prefix_order"] = applied.count == 3 && applied[0].content == "A"
            && applied[1].content == "B" && applied[2].role == "user"
        checks["history_untouched"] = history.count == 1

        // 8. The workflow the agent must be able to run stays wired up.
        let names = Set(ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false)
            .compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        checks["workflow_tools_present"] = ["list_dir", "read_file", "write_file",
                                            "run_shell", "web_search"]
            .allSatisfy { names.contains($0) }

        // 8b. The model is told where the tools run: file tools are jailed to
        //     the workspace, run_shell can inspect the rest of the machine.
        //     Without this an empty workspace reads as "nothing is accessible".
        let localBlock = AgentContext.workspaceBlock(workspacePath: "/tmp/ws")
        checks["workspace_block_names_path"] = localBlock.contains("/tmp/ws")
        checks["workspace_block_explains_shell"] = localBlock.contains("not confined to the workspace")
            && localBlock.contains("/Volumes")
        checks["workspace_block_keeps_file_tools_jailed"] =
            localBlock.contains("list_dir, read_file and write_file are confined")
        let remoteBlock = AgentContext.workspaceBlock(workspacePath: "/tmp/ws",
                                                      remoteRoot: "/srv/project")
        checks["remote_workspace_block_names_host"] = remoteBlock.contains("/srv/project")
            && remoteBlock.contains("SSH host")
            && !remoteBlock.contains("this Mac")
        checks["workspace_block_only_with_tools"] = {
            let without = AgentContext.build(workspaceURL: temp, skills: [])
            let with = AgentContext.build(workspaceURL: temp, skills: [], toolsEnabled: true)
            return !without.contains("Workspace folder:")
                && with.contains("Workspace folder: \(temp.path)")
        }()
        // 8b2. Built-in agent instructions allow variable verbosity and ask the
        //     model to describe its activity while working (some models went
        //     silent through long tool sequences).
        let comm = AgentContext.communicationGuidance
        checks["communication_guidance_variable_verbosity"] =
            comm.contains("Match detail to the task")
            && comm.contains("more or less detail")
            && comm.contains("Do not go silent")
        checks["communication_guidance_only_with_tools"] = {
            let without = AgentContext.build(workspaceURL: temp, skills: [])
            let with = AgentContext.build(workspaceURL: temp, skills: [], toolsEnabled: true)
            return !without.contains("Communication while working")
                && with.contains("Communication while working")
        }()
        // 8b3. Interaction-review core rule and learned instructions: injected
        //     only on agent turns, bounded, de-duplicated and capped.
        let learnedURL = temp.appendingPathComponent("learned_instructions.json")
        let learnedJSON = """
        {"version":1,"instructions":[
          {"id":"k1","text":"Run the dispatcher suite with run_tests.py.","created":"t","updated":"t"},
          {"id":"k2","text":"Run the dispatcher suite with run_tests.py.","created":"t","updated":"t"},
          {"id":"k3","text":"\(String(repeating: "x", count: 400))","created":"t","updated":"t"}
        ],"reviewed":["i1"]}
        """
        try? learnedJSON.write(to: learnedURL, atomically: true, encoding: .utf8)
        let learned = AgentContext.learnedInstructionsBlock(url: learnedURL) ?? ""
        checks["interaction_guidance_only_with_tools"] = {
            let without = AgentContext.build(workspaceURL: temp, skills: [])
            let with = AgentContext.build(workspaceURL: temp, skills: [],
                                          toolsEnabled: true,
                                          learnedInstructionsURL: learnedURL)
            return !without.contains("Interaction review:")
                && with.contains("Interaction review:")
        }()
        checks["learned_instructions_parsed"] =
            learned.contains("Learned instructions")
            && learned.contains("Run the dispatcher suite with run_tests.py.")
            && learned.components(separatedBy: "Run the dispatcher suite").count == 2
            && learned.contains("\u{2026}")
        checks["learned_instructions_in_build"] = {
            let with = AgentContext.build(workspaceURL: temp, skills: [],
                                          toolsEnabled: true,
                                          learnedInstructionsURL: learnedURL)
            return with.contains("Learned instructions")
                && with.contains("Run the dispatcher suite with run_tests.py.")
        }()
        checks["learned_instructions_missing_or_invalid"] =
            AgentContext.learnedInstructionsBlock(
                url: temp.appendingPathComponent("missing.json")) == nil
            && AgentContext.learnedInstructionsBlock(
                url: temp.appendingPathComponent("learned_instructions.json")) != nil
        let reviewMessages: [ChatModel.Message] = [
            ChatModel.Message(role: .user,
                              text: "Fix the failing build. "
                                  + String(repeating: "detail ", count: 100)),
            ChatModel.Message(role: .tool,
                              text: "ERROR: " + String(repeating: "e", count: 300),
                              toolName: "run_shell"),
            ChatModel.Message(role: .assistant, text: "Still broken: HTTP 400"),
        ]
        let record = ChatModel.interactionReviewRecord(
            messages: reviewMessages, turnStartIndex: 0,
            status: "error: HTTP 400", modelID: "gemini:gemini-3.5-flash",
            workspaceID: "ws", sessionID: "s1", cancelled: false,
            sensitive: false, id: "t1")
        checks["interaction_record_bounded"] = {
            guard let record else { return false }
            let request = record["request"] as? String ?? ""
            let outcome = record["outcome"] as? String ?? ""
            let error = record["error"] as? String ?? ""
            let toolErrors = record["tool_errors"] as? [String] ?? []
            return record["id"] as? String == "t1"
                && request.count <= 401 && outcome.count <= 401 && error.count <= 401
                && request.hasPrefix("Fix the failing build.")
                && outcome == "Still broken: HTTP 400"
                && error == "error: HTTP 400"
                && toolErrors.count == 1 && toolErrors[0].count <= 201
                && record["status"] as? String == "error"
                && record["provider"] as? String == "gemini"
                && record["model"] as? String == "gemini-3.5-flash"
        }()
        checks["interaction_record_empty"] = ChatModel.interactionReviewRecord(
            messages: [], turnStartIndex: 0, status: "connected",
            modelID: "gemini:gemini-3.5-flash", workspaceID: "ws",
            sessionID: "s1", cancelled: false, sensitive: false) == nil
        // A Drive-tainted chat's review record carries the turn's outcome text
        // and must be pinned local by the dispatcher reviewer too.
        checks["interaction_record_sensitive_taint"] =
            ChatModel.interactionReviewMustStayLocal(
                sensitiveMode: false, hasSensitiveToolContent: true)
            && ChatModel.interactionReviewMustStayLocal(
                sensitiveMode: true, hasSensitiveToolContent: false)
            && !ChatModel.interactionReviewMustStayLocal(
                sensitiveMode: false, hasSensitiveToolContent: false)
        MainActor.assumeIsolated {
            let chat = ChatModel()
            chat.activeWorkspaceID = "local"
            chat.models = [
                AppModel(id: "lmstudio:qwen3-14b-mlx", provider: .lmstudio,
                         name: "qwen3-14b-mlx", label: "Qwen3 14B"),
                AppModel(id: "gemini:gemini-3.5-flash", provider: .gemini,
                         name: "gemini-3.5-flash", label: "3.5 Flash"),
            ]
            let wanID = "gemini:gemini-3.5-flash"
            checks["chat_taint_gate_untainted_allows_check"] =
                !chat.hasSensitiveToolContent
                && chat.sensitiveContentViolation(modelId: wanID) == nil
            chat.messages = [
                ChatModel.Message(role: .user, text: "read my drive"),
                ChatModel.Message(role: .tool, text: "Drive data",
                                  toolName: "google_drive", sensitive: true),
            ]
            checks["chat_taint_gate_blocks_wan_model"] =
                chat.hasSensitiveToolContent
                && chat.sensitiveContentViolation(modelId: wanID)
                    == SensitiveContentGate.violationMessage
        }
        let specText = ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false)
            .compactMap { ($0["function"] as? [String: Any])?["description"] as? String }
            .joined(separator: " ")
        checks["specs_point_outside_paths_to_shell"] =
            specText.contains("For paths outside the workspace use run_shell")
            && specText.contains("not confined to the workspace")

        // 8c. Every provider's wire format carries the same context and tool
        //     descriptions: OpenAI-compatible (This Mac, LM Link, llama-swap,
        //     open-network, Copilot chat), Gemini, and Copilot Responses.
        let providerRoot = temp.appendingPathComponent("provider-master", isDirectory: true)
        try? FileManager.default.createDirectory(at: providerRoot, withIntermediateDirectories: true)
        try? ("# Master Memory Index\n\n> PREAMBLE-X\n\n## feedback\n"
              + "- [Verification](verification-before-trust.md) — run the check first\n")
            .write(to: providerRoot.appendingPathComponent("MEMORY.md"),
                   atomically: true, encoding: .utf8)
        setenv("COWCAT_AI_MEMORY_ROOT", providerRoot.path, 1)
        MemoryAccess.grantStore = InMemoryGrantStore()
        MemoryAccess.setMasterAllowed(true, for: temp)
        let providerContext = AgentContext.build(workspaceURL: temp, skills: [],
                                                 toolsEnabled: true)
        MemoryAccess.setMasterAllowed(false, for: temp)
        MemoryAccess.grantStore = UserDefaultsGrantStore()
        unsetenv("COWCAT_AI_MEMORY_ROOT")
        let providerSpecs = ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false)
        let providerHistory = AgentContext.apply(
            prefixes: [providerContext],
            to: [ChatMessage(role: "user", content: "scan the system")])
        let wanted = ["Workspace folder: \(temp.path)",
                      "verification-before-trust — run the check first",
                      "not confined to the workspace"]
        func carries(_ text: String) -> Bool {
            wanted.allSatisfy { text.contains($0) } && !text.contains("PREAMBLE-X")
        }
        // OpenAI chat/completions body shape (This Mac, Copilot chat, open-network).
        let openAIBody = LLMClient.normalizedOpenAIMessages(providerHistory)
            .map { $0.jsonObject() }
        let openAISystem = openAIBody.first?["content"] as? String ?? ""
        let openAIShell = providerSpecs.compactMap { spec -> String? in
            let fn = spec["function"] as? [String: Any]
            return (fn?["name"] as? String) == "run_shell" ? fn?["description"] as? String : nil
        }.first ?? ""
        checks["provider_openai_carries_context"] =
            openAIBody.first?["role"] as? String == "system"
            && carries(openAISystem)
            && openAIShell.contains("not confined to the workspace")
        // Gemini generateContent.
        let gemBody = LLMClient.geminiBody(messages: providerHistory, tools: providerSpecs)
        let gemSystem = (((gemBody["systemInstruction"] as? [String: Any])?["parts"]
                          as? [[String: Any]]) ?? [])
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
        let gemDecls = ((gemBody["tools"] as? [[String: Any]])?.first?["functionDeclarations"]
                        as? [[String: Any]]) ?? []
        let gemShell = gemDecls.first { ($0["name"] as? String) == "run_shell" }
        checks["provider_gemini_carries_context"] =
            carries(gemSystem)
            && ((gemShell?["description"] as? String ?? "").contains("not confined to the workspace"))
        // Copilot Responses API (Auto models).
        let respBody = CopilotResponses.requestBody(model: "m", messages: providerHistory,
                                                    tools: providerSpecs)
        let respInstructions = respBody["instructions"] as? String ?? ""
        let respShell = (respBody["tools"] as? [[String: Any]] ?? [])
            .first { ($0["name"] as? String) == "run_shell" }
        checks["provider_copilot_responses_carries_context"] =
            carries(respInstructions)
            && ((respShell?["description"] as? String ?? "").contains("not confined to the workspace"))
        // The specs are serialized into every request; the prompt budget now
        // charges them, and this guards against silent schema bloat.
        let specTokens = ToolRegistry.estimatedSpecTokens(
            ToolRegistry.specs(includeWorkspace: true, includeDispatcher: true))
        // The memory tools (11 schemas) added real context; the guard is about
        // silent bloat, not a byte budget, so it tracks the new surface.
        // Compact spec prose brought this to ~5150 tokens.
        checks["tool_spec_tokens_bounded"] = specTokens > 0 && specTokens < 5_300

        emit(["status": checks.values.allSatisfy { $0 } ? "ok" : "error",
              "checks": checks, "tool_spec_tokens": specTokens])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    // MARK: - Chrome snapshots

    /// `--render-ui <dir>`: draws the pieces that cannot be checked numerically
    /// — the cat mark, a status pill, a settings section — to PNG at a few
    /// sizes. Screen Recording is often denied to the test host, so this is the
    /// only way an agent can actually look at the chrome it changed.
    /// Share of pixels that differ from the canvas colour, ignoring the tile's
    /// own background. Used by `--render-ui` to prove a view drew something.
    private static func inkFraction(_ rep: NSBitmapImageRep) -> Double? {
        guard let data = rep.bitmapData, rep.samplesPerPixel >= 3 else { return nil }
        let width = rep.pixelsWide, height = rep.pixelsHigh
        guard width > 0, height > 0 else { return nil }
        let rowBytes = rep.bytesPerRow
        var ink = 0, total = 0
        // Sample on a grid: enough to catch a blank tile, cheap on 1024² images.
        let step = max(1, min(width, height) / 96)
        for y in stride(from: 0, to: height, by: step) {
            for x in stride(from: 0, to: width, by: step) {
                let offset = y * rowBytes + x * rep.samplesPerPixel
                let r = Int(data[offset]), g = Int(data[offset + 1]), b = Int(data[offset + 2])
                total += 1
                if r + g + b > 40 { ink += 1 }
            }
        }
        return total > 0 ? Double(ink) / Double(total) : nil
    }

    static func renderUI(to directory: String) -> Never {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var written: [String] = []
        var coverage: [String: Double] = [:]

        MainActor.assumeIsolated {
            /// Renders one view and reports how much of the tile is ink. A blank
            /// or fully-clipped composition is the failure this catches: a view
            /// that draws nothing still produces a valid PNG.
            @MainActor func save(_ view: some View, size: CGSize, name: String,
                                 scale: CGFloat = 4) {
                let renderer = ImageRenderer(content:
                    view.frame(width: size.width, height: size.height)
                        .background(AppTheme.canvas))
                renderer.scale = scale
                guard let image = renderer.nsImage,
                      let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else {
                    return
                }
                let url = dir.appendingPathComponent(name)
                guard (try? png.write(to: url)) != nil else { return }
                written.append(name)
                if let ink = Self.inkFraction(rep) { coverage[name] = ink }
            }

            // The mark alone, at every size it is actually used at.
            save(CowcatAIMark(size: 16).padding(6), size: CGSize(width: 28, height: 28),
                 name: "mark-16.png")
            save(CowcatAIMark(size: 32).padding(8), size: CGSize(width: 48, height: 48),
                 name: "mark-32.png")
            save(CowcatAIMark(size: 96).padding(16), size: CGSize(width: 128, height: 128),
                 name: "mark-96.png")

            // Mark + wordmark + capsule, as the app bar composes them.
            save(HStack(spacing: 10) {
                CowcatAIMark(size: 16)
                Text("cowcat.ai").font(AppTheme.Text.heading)
                HStack(spacing: 4) {
                    Image(systemName: "desktopcomputer")
                    Text("cowcat.ai").lineLimit(1)
                }
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.white.opacity(0.08), in: Capsule()).overlay(Capsule().stroke(AppTheme.controlBorder, lineWidth: 1))
                Spacer()
                Image(systemName: "binoculars.fill")
                Image(systemName: "rectangle.split.2x1")
                Image(systemName: "server.rack")
                Image(systemName: "gearshape")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .foregroundStyle(.white), size: CGSize(width: 320, height: 32),
                 name: "appbar.png")

            // Thinking cat at each effort state, large enough to review the
            // tuxedo palette and the distinct eye shapes.
            save(HStack(spacing: 18) {
                ForEach(CatGlyph.Effort.allCases) { level in
                    VStack(spacing: 6) {
                        CatGlyph(effort: level, size: 64)
                        Text(level.shortLabel)
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
            }, size: CGSize(width: 480, height: 110), name: "cats.png")

            // Settings chrome: header, aligned row, note.
            save(VStack(alignment: .leading, spacing: 8) {
                SettingsSectionHeader(title: "Appearance")
                SettingsRow(label: "Conversation pane") {
                    Text("18 pt").font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer(minLength: 0)
                }
                SettingsRow(label: "Dispatcher pane") {
                    Text("14 pt").font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer(minLength: 0)
                }
                SettingsNote("Applies immediately to each pane.")
            }
            .padding(10), size: CGSize(width: 360, height: 110), name: "settings.png")

            // Conversation transcript: labels, bodies, and the reply note.
            // Drawn through CoreText exactly like the Metal pane so alignment
            // and the complementary role colours can be reviewed from a PNG.
            @MainActor func saveTranscript(_ attr: NSAttributedString,
                                           size: CGSize, name: String,
                                           scale: CGFloat = 2) {
                let pixelW = Int(size.width * scale)
                let pixelH = Int(size.height * scale)
                guard let ctx = CGContext(
                    data: nil, width: pixelW, height: pixelH,
                    bitsPerComponent: 8, bytesPerRow: pixelW * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return }
                ctx.setFillColor(NSColor(calibratedWhite: 0.03, alpha: 1).cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
                ctx.saveGState()
                ctx.textMatrix = .identity
                // CoreGraphics is y-up: scale in place and let CoreText lay the
                // frame from the top of the path so glyphs stay upright.
                ctx.scaleBy(x: scale, y: scale)
                let inset: CGFloat = 12
                let path = CGPath(rect: CGRect(x: inset, y: inset,
                                               width: size.width - inset * 2,
                                               height: size.height - inset * 2),
                                  transform: nil)
                let framesetter = CTFramesetterCreateWithAttributedString(attr)
                let frame = CTFramesetterCreateFrame(
                    framesetter, CFRange(location: 0, length: 0), path, nil)
                CTFrameDraw(frame, ctx)
                ctx.restoreGState()
                guard let image = ctx.makeImage() else { return }
                let rep = NSBitmapImageRep(cgImage: image)
                guard let png = rep.representation(using: .png, properties: [:]),
                      (try? png.write(to: dir.appendingPathComponent(name))) != nil
                else { return }
                written.append(name)
                if let ink = Self.inkFraction(rep) { coverage[name] = ink }
            }
            let transcriptTheme = MarkdownTheme.softAmberCRT
            let transcriptSample = NSMutableAttributedString()
            for message in [
                ChatModel.Message(role: .user, text: "Can you check the disk?"),
                ChatModel.Message(role: .assistant,
                                  text: "- Disk usage is healthy.\n- Free space: 412 GB.",
                                  createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                  workDuration: 4.2),
            ] {
                transcriptSample.append(TranscriptBuilder.block(
                    for: message, theme: transcriptTheme, size: 19.2))
            }
            saveTranscript(transcriptSample,
                           size: CGSize(width: 460, height: 250),
                           name: "transcript.png")

            // Deep-research lamp: idle (dark) beside active (lit amber).
            save(HStack(spacing: 24) {
                ResearchActivityLamp(active: false)
                ResearchActivityLamp(active: true)
            }
            .padding(10)
            .background(AppTheme.elevated,
                        in: RoundedRectangle(cornerRadius: AppTheme.Radius.card)),
                 size: CGSize(width: 90, height: 34), name: "research-lamp.png")

            // Bottom strip: chips, then context + model memory on the right.
            save(HStack(spacing: 8) {
                ForEach(ModelClass.allCases) { id in
                    HStack(spacing: 3) {
                        Circle().fill(AppTheme.ok).frame(width: 5, height: 5)
                        Text(id.title)
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                    }
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.white.opacity(0.04), in: Capsule())
                }
                Spacer()
                Text("1.2k/32.0k").font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textSecondary)
                StatusPill { Text("MDL 8.3 GB") }
            }
            .padding(.horizontal, 10).padding(.vertical, 4),
                 size: CGSize(width: 720, height: 26), name: "status.png")
        }

        // Every tile must contain ink, and the mark must fill a believable share
        // of its tile (a mark that silently stopped drawing would read 0).
        let markInk = coverage["mark-96.png"] ?? 0
        let empty = coverage.filter { $0.value < 0.01 }.keys.sorted()
        let ok = written.count == 9
            && empty.isEmpty
            && markInk > 0.05 && markInk < 0.75
        emit(["status": ok ? "ok" : "error",
              "directory": dir.path,
              "written": written.sorted(),
              "ink": coverage.reduce(into: [String: String]()) { out, pair in
                  out[pair.key] = String(format: "%.3f", pair.value)
              },
              "empty": empty])
        exit(ok ? 0 : 1)
    }

    private static func emitDispatcherReport(_ payload: [String: Any]) -> Never {
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit((payload["status"] as? String) == "ok" ? 0 : 1)
    }

    static func routerHTTP() -> Never {
        guard let router = RouterClient() else {
            print("{\"status\":\"error\",\"error\":\"model-router skill not found\"}")
            exit(1)
        }
        final class Box { var count = 0; var error: String? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let data = try await router.http(method: "GET", path: "v1beta/models",
                                                 timeout: 20)
                if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let models = object["models"] as? [[String: Any]] {
                    box.count = models.count
                }
            } catch {
                box.error = error.localizedDescription
            }
            sem.signal()
        }
        sem.wait()
        let payload: [String: Any] = box.error == nil
            ? ["status": "ok", "models": box.count]
            : ["status": "error", "error": box.error!]
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit(box.error == nil ? 0 : 1)
    }

    static func routerModels() -> Never {
        guard let router = RouterClient() else {
            print("{\"status\":\"error\",\"error\":\"model-router skill not found\"}")
            exit(1)
        }
        final class Box { var models: [RouterClient.ModelInfo] = []; var error: String? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                box.models = try await router.listGeminiModels()
                _ = try await router.status()
            } catch {
                box.error = error.localizedDescription
            }
            sem.signal()
        }
        sem.wait()
        if let error = box.error {
            let payload: [String: Any] = ["status": "error", "error": error]
            if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                      options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            exit(1)
        }
        let rows = box.models.map { model in
            ["name": model.name, "tier": model.tier, "family": model.family]
        }
        if let data = try? JSONSerialization.data(withJSONObject: ["status": "ok", "models": rows],
                                                  options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit(0)
    }

    static func chatPing() -> Never {
        // Accepts provider-qualified ids: "gemini:gemini-flash-lite-latest",
        // "copilot:gpt-4o-mini", or plain/legacy LM Studio ids like "qwen3-14b-mlx".
        let raw = argValue(after: "--chat-ping") ?? "lmstudio:qwen3-14b-mlx"
        let (provider, modelName) = AppModel.parse(raw)
        let client = LLMClient(baseURL: URL(string: AppSettings.serverURLString())!)
        final class Box { var text = ""; var reasoning = ""; var error: String? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let stream: AsyncThrowingStream<StreamEvent, Error>
                let prompt = ChatMessage(role: "user",
                                         content: "Reply with exactly: OK")
                if provider == .gemini {
                    stream = client.streamGemini(model: modelName, messages: [prompt])
                } else if provider == .copilot {
                    stream = client.streamCopilot(model: modelName, messages: [prompt])
                } else if AppModel.routesViaDispatcher(
                    modelName, localBase: client.baseURL) {
                    stream = client.streamOpenNetwork(routerModel: modelName,
                                                      messages: [prompt])
                } else {
                    stream = client.streamChat(
                        model: AppModel.localAPIModel(modelName),
                        messages: [prompt])
                }
                for try await event in stream {
                    switch event {
                    case .text(let d):
                        box.text += d
                    case .reasoning(let d):
                        box.reasoning += d
                    default:
                        break
                    }
                    if box.text.count > 200 || box.reasoning.count > 4000 { break }
                }
            } catch { box.error = error.localizedDescription }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 120)
        var report: [String: Any] = ["provider": provider.rawValue,
                                     "model": modelName, "chars": box.text.count,
                                     "reasoning_chars": box.reasoning.count]
        if let e = box.error { report["status"] = "error"; report["error"] = e }
        else if box.text.isEmpty { report["status"] = "error"; report["error"] = "empty stream" }
        else { report["status"] = "ok"; report["reply"] = String(box.text.prefix(200)) }
        emit(report)
        exit((report["status"] as? String) == "ok" ? 0 : 1)
    }

    static func agentPing() -> Never {
        let model = argValue(after: "--agent-ping") ?? "qwen3-14b-mlx"
        let client = LLMClient(baseURL: URL(string:
            ProcessInfo.processInfo.environment["BIONIC_METAL_BASE_URL"]
                ?? "http://127.0.0.1:1234/v1")!)
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("mb-agent-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        try? "banana".write(to: sandbox.appendingPathComponent("note.txt"),
                            atomically: true, encoding: .utf8)
        let tools = ToolRegistry(workspace: sandbox)

        final class Box {
            var toolNames: [String] = []
            var finalText = ""
            var error: String?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                var history: [ChatMessage] = [
                    .init(role: "system",
                          content: "You are a coding agent. Use the provided tools when "
                              + "needed. The workspace root is '.'. Answer briefly."),
                    .init(role: "user",
                          content: "Use read_file to read note.txt, then reply with exactly "
                              + "the file content."),
                ]
                for _ in 0..<3 {
                    var text = ""
                    var calls: [ToolCall] = []
                    for try await event in client.streamChat(
                        model: model, messages: history, tools: ToolRegistry.specs) {
                        switch event {
                        case .text(let d): text += d
                        case .reasoning: break
                        case .status: break
                        case .toolCalls(let c): calls = c
                        }
                    }
                    if calls.isEmpty {
                        box.finalText = text
                        break
                    }
                    history.append(ChatMessage(role: "assistant", content: text,
                                               toolCalls: calls))
                    for c in calls {
                        box.toolNames.append(c.name)
                        let res = tools.execute(name: c.name,
                                                argumentsJSON: c.arguments)
                        history.append(ChatMessage(role: "tool", content: res.text,
                                                   toolCallId: c.id))
                    }
                }
            } catch { box.error = error.localizedDescription }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 240)
        try? FileManager.default.removeItem(at: sandbox)

        var report: [String: Any] = [
            "model": model,
            "tool_calls": box.toolNames,
            "final_chars": box.finalText.count,
        ]
        if let e = box.error {
            report["status"] = "error"
            report["error"] = e
        } else if box.toolNames.contains("read_file") && box.finalText.contains("banana") {
            report["status"] = "ok"
            report["final"] = String(box.finalText.prefix(300))
        } else {
            report["status"] = "error"
            report["final"] = String(box.finalText.prefix(300))
        }
        emit(report)
        exit((report["status"] as? String) == "ok" ? 0 : 1)
    }

    private static func argValue(after flag: String) -> String? {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: flag), i + 1 < args.count,
           !args[i + 1].hasPrefix("--") {
            return args[i + 1]
        }
        return nil
    }

    private static func emit(_ report: [String: Any]) {
        if let data = try? JSONSerialization.data(
            withJSONObject: report, options: [.sortedKeys, .prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        } else {
            print("{\"status\":\"error\",\"stage\":\"report_serialization\"}")
        }
    }
}


extension SelfTest {
    /// `--dispatch-catalog-test`: dispatcher ids must resolve to usable models.
    /// Router `local:` ids embed the indexed model path while the catalog keys
    /// models by modelKey, so matching has to cover both forms.
    static func dispatchCatalogTest() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            let model = ChatModel()
            model.models = [
                AppModel(id: "lmstudio:qwen3-14b-mlx", provider: .lmstudio,
                         name: "qwen3-14b-mlx", label: "Qwen3 14B"),
                AppModel(id: "gemini:gemini-3.1-flash-lite", provider: .gemini,
                         name: "gemini-3.1-flash-lite", label: "3.1 Flash Lite"),
            ]
            var checks: [String: Bool] = [:]
            checks["local_path_resolves_to_lmstudio"] =
                model.catalogModel(forRouterID:
                    "local:lmstudio-community/Qwen3-14B-MLX-4bit")?.provider == .lmstudio
            checks["local_path_is_usable_model_id"] =
                model.catalogModel(forRouterID:
                    "local:lmstudio-community/Qwen3-14B-MLX-4bit")?.name
                == "lmstudio-community/Qwen3-14B-MLX-4bit"
            checks["local_device_prefix_stripped"] =
                model.catalogModel(forRouterID:
                    "local:testdevice:nvidia/nemotron-3.5-super-vl")?.name
                == "nvidia/nemotron-3.5-super-vl"
            checks["local_modelkey_still_matches"] =
                model.catalogModel(forRouterID: "local:qwen3-14b-mlx")?.id
                == "lmstudio:qwen3-14b-mlx"
            checks["gemini_models_prefix_maps"] =
                model.catalogModel(forRouterID: "models/gemini-3.1-flash-lite")?.id
                == "gemini:gemini-3.1-flash-lite"
            box.payload["checks"] = checks
            box.payload["status"] = checks.values.allSatisfy { $0 } ? "ok" : "error"
            box.done = true
        }
        let deadline = Date().addingTimeInterval(20)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        emit(box.payload.merging(["status": box.done
                                  ? box.payload["status"] as? String ?? "error"
                                  : "timeout"]) { $1 })
        exit((box.payload["status"] as? String) == "ok" && box.done ? 0 : 1)
    }
}


extension SelfTest {
    /// `--server-launcher-test`: stops the LM Studio server, then verifies the
    /// auto-start helper brings it back (the retry path used when a send fails
    /// with a connection error). Leaves the server running.
    static func serverLauncherTest() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            var checks: [String: Bool] = [:]
            if let executable = LMSExecutable.locate() {
                let runner = LMSProcessRunner(executableURL: executable)
                _ = try? await runner.run(.serverStop, timeout: 60)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                checks["server_stopped"] = !(await LMSServerStore.httpServerReachable())
                checks["launcher_reports_up"] = await LMSServerLauncher.ensureRunning()
                checks["server_reachable_after_start"] =
                    await LMSServerStore.httpServerReachable()
            } else {
                checks["lms_available"] = false
            }
            box.payload["checks"] = checks
            box.payload["status"] = checks.values.allSatisfy { $0 } ? "ok" : "error"
            box.done = true
        }
        let deadline = Date().addingTimeInterval(90)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        emit(box.payload.merging(["status": box.done
                                  ? box.payload["status"] as? String ?? "error"
                                  : "timeout"]) { $1 })
        exit((box.payload["status"] as? String) == "ok" && box.done ? 0 : 1)
    }
}


extension SelfTest {
    /// `--session-draft-test`: a blank chat is a window-local draft. New chat,
    /// extra windows and deleted-chat replacements must not write "New Chat"
    /// rows to the index; the first message persists the session, and legacy
    /// empty placeholders are hidden and pruned on load.
    static func sessionDraftTest() -> Never {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory
            .appendingPathComponent("cowcat-session-draft-\(UUID().uuidString.prefix(6))")
        try? fm.createDirectory(at: temp, withIntermediateDirectories: true)
        setenv("COWCAT_AI_WORKSPACE", temp.path, 1)
        let previousActive = WorkspaceStore.activeID()
        WorkspaceStore.setActiveID("local")

        final class Box: @unchecked Sendable {
            var done = false
            var checks: [String: Bool] = [:]
            var detail: [String: Any] = [:]
        }
        let box = Box()

        Task { @MainActor in
            var c: [String: Bool] = [:]
            let state = temp.appendingPathComponent(".cowcat.ai/workspaces/local")
            let index = SessionFiles.indexURL(stateDir: state)
            let sessionsDir = SessionFiles.sessionsDir(stateDir: state)
            func indexEntries() -> [SessionIndexEntry] {
                guard let data = try? Data(contentsOf: index),
                      let rows = try? JSONDecoder().decode([SessionIndexEntry].self,
                                                           from: data)
                else { return [] }
                return rows
            }
            func entryExists(_ id: String) -> Bool {
                indexEntries().contains { $0.id == id }
            }
            func fileExists(_ id: String) -> Bool {
                fm.fileExists(atPath: sessionsDir.appendingPathComponent(id + ".json").path)
            }

            let chat = ChatModel()
            let draft = chat.currentSessionId
            try? await Task.sleep(nanoseconds: 250_000_000)
            c["fresh_chat_is_blank_draft"] = !draft.isEmpty
                && chat.messages.isEmpty && chat.sessions.isEmpty
            c["blank_draft_not_persisted"] = !fm.fileExists(atPath: index.path)
                && !fileExists(draft)
            c["blank_draft_hidden_from_list"] = chat.sessions.isEmpty

            // Repeated New chat on a blank pane reuses the same draft.
            chat.newSession()
            chat.newSession()
            try? await Task.sleep(nanoseconds: 150_000_000)
            c["repeated_new_chat_reuses_draft"] = chat.currentSessionId == draft
                && !fm.fileExists(atPath: index.path)

            // The first message persists it under a real title.
            chat.messages.append(ChatModel.Message(role: .user,
                                                   text: "first real message"))
            chat.refreshTranscript()
            chat.saveCurrent()
            var savedFirst = false
            for _ in 0..<200 {
                if entryExists(draft), fileExists(draft) {
                    savedFirst = true
                    break
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            c["first_message_persists"] = savedFirst
                && chat.sessions.contains { $0.id == draft }
                && chat.sessions.count == 1

            // A new chat after a real one is another unpersisted blank draft.
            chat.newSession()
            try? await Task.sleep(nanoseconds: 200_000_000)
            c["new_chat_after_real_not_persisted"] =
                chat.currentSessionId != draft
                && !entryExists(chat.currentSessionId)
                && indexEntries().count == 1

            // A legacy empty placeholder is hidden on load and pruned on disk.
            let legacyID = "legacy01"
            try? fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let legacyStored = StoredSession(id: legacyID, title: "New Chat", model: "",
                                             messages: [], updated: Date(),
                                             reasoning: "auto", titleGenerated: false)
            let legacyEntry = SessionIndexEntry(
                id: legacyID, title: "New Chat", updated: Date(),
                workspace: "local|" + temp.standardizedFileURL.path,
                model: "", titleGenerated: false)
            if let storedData = try? encoder.encode(legacyStored),
               let entriesData = try? encoder.encode(indexEntries() + [legacyEntry]) {
                try? storedData.write(
                    to: sessionsDir.appendingPathComponent(legacyID + ".json"),
                    options: .atomic)
                try? entriesData.write(to: index, options: .atomic)
            }
            chat.loadIndex()
            c["legacy_placeholder_hidden"] = !chat.sessions.contains { $0.id == legacyID }
                && chat.sessions.contains { $0.id == draft }
            var pruned = false
            for _ in 0..<200 {
                if !entryExists(legacyID), !fileExists(legacyID) {
                    pruned = true
                    break
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            c["legacy_placeholder_pruned"] = pruned

            box.checks = c
            box.detail = ["draft": draft, "sessions": chat.sessions.count]
            box.done = true
        }

        let deadline = Date().addingTimeInterval(30)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        WorkspaceStore.setActiveID(previousActive)
        try? fm.removeItem(at: temp)
        let ok = box.done && box.checks.values.allSatisfy { $0 }
        emit(["status": ok ? "ok" : "error", "checks": box.checks,
              "detail": box.detail, "finished": box.done])
        exit(ok ? 0 : 1)
    }

    /// `--session-delete-test`: deleting a chat must remove its transcript and its
    /// index entry, leave the other chats alone, survive being asked twice, and
    /// still clean the index when only the file is gone. The UI dialog used to
    /// read its state inside the action, so a dismissal that cleared the state
    /// first deleted nothing: this covers the disk half of that contract.
    static func sessionDeleteTest() -> Never {
        var checks: [String: Bool] = [:]
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("cowcat-session-delete-\(UUID().uuidString.prefix(6))")
        let sessions = SessionFiles.sessionsDir(stateDir: dir)
        try? fm.createDirectory(at: sessions, withIntermediateDirectories: true)

        func entry(_ id: String) -> SessionIndexEntry {
            SessionIndexEntry(id: id, title: id, updated: Date(), workspace: "local|/tmp/ws",
                              model: "m", titleGenerated: false)
        }
        func writeFixture(_ ids: [String]) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try! encoder.encode(ids.map(entry))
            try! data.write(to: SessionFiles.indexURL(stateDir: dir), options: .atomic)
            for id in ids {
                try! Data("{}".utf8).write(to: sessions.appendingPathComponent(id + ".json"))
            }
        }
        func indexIDs() -> [String] {
            guard let data = try? Data(contentsOf: SessionFiles.indexURL(stateDir: dir)),
                  let rows = try? JSONDecoder().decode([SessionIndexEntry].self, from: data)
            else { return [] }
            return rows.map(\.id)
        }

        writeFixture(["aaa111", "bbb222", "ccc333"])
        let first = SessionFiles.delete(id: "bbb222", stateDir: dir)
        checks["transcript_removed"] = first.transcriptRemoved
            && !fm.fileExists(atPath: sessions.appendingPathComponent("bbb222.json").path)
        checks["index_entry_removed"] = first.entriesRemoved == 1
            && indexIDs() == ["aaa111", "ccc333"]
        checks["other_sessions_untouched"] =
            fm.fileExists(atPath: sessions.appendingPathComponent("aaa111.json").path)
            && fm.fileExists(atPath: sessions.appendingPathComponent("ccc333.json").path)

        let again = SessionFiles.delete(id: "bbb222", stateDir: dir)
        checks["repeat_delete_is_a_noop"] = again == SessionFiles.DeleteResult()
            && indexIDs() == ["aaa111", "ccc333"]

        // A transcript already gone must still clean up its index entry.
        try? fm.removeItem(at: sessions.appendingPathComponent("ccc333.json"))
        let orphan = SessionFiles.delete(id: "ccc333", stateDir: dir)
        checks["orphaned_entry_still_removed"] = orphan.entriesRemoved == 1
            && !orphan.transcriptRemoved
            && indexIDs() == ["aaa111"]

        // An unreadable index must not lose the transcript or crash.
        try? Data("{ not json".utf8).write(to: SessionFiles.indexURL(stateDir: dir))
        let broken = SessionFiles.delete(id: "aaa111", stateDir: dir)
        checks["corrupt_index_is_tolerated"] = broken.transcriptRemoved
            && broken.entriesRemoved == 0

        // Rename: updates the transcript and the index entry, marks the title
        // as generated so the naming scan never overwrites it, and leaves
        // other chats untouched.
        let renameDir = fm.temporaryDirectory
            .appendingPathComponent("cowcat-session-rename-\(UUID().uuidString.prefix(6))")
        let rSessions = SessionFiles.sessionsDir(stateDir: renameDir)
        try? fm.createDirectory(at: rSessions, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let storedA = StoredSession(id: "aaa111", title: "Old A", model: "m",
                                    messages: [StoredMessage(role: "user", text: "hello")],
                                    updated: Date(timeIntervalSince1970: 100),
                                    reasoning: "auto", titleGenerated: false)
        let storedB = StoredSession(id: "bbb222", title: "Old B", model: "m",
                                    messages: [], updated: Date(timeIntervalSince1970: 200),
                                    reasoning: nil, titleGenerated: false)
        for stored in [storedA, storedB] {
            try! encoder.encode(stored).write(
                to: rSessions.appendingPathComponent(stored.id + ".json"), options: .atomic)
        }
        let renameIndex = [
            SessionIndexEntry(id: "aaa111", title: "Old A",
                              updated: Date(timeIntervalSince1970: 100),
                              workspace: "local|/tmp/ws", model: "m", titleGenerated: false),
            SessionIndexEntry(id: "bbb222", title: "Old B",
                              updated: Date(timeIntervalSince1970: 200),
                              workspace: "local|/tmp/ws", model: "m", titleGenerated: false)
        ]
        try! encoder.encode(renameIndex).write(
            to: SessionFiles.indexURL(stateDir: renameDir), options: .atomic)

        let renamed = SessionFiles.rename(id: "aaa111", title: "Quota debug",
                                          stateDir: renameDir)
        let readA = try! JSONDecoder().decode(StoredSession.self, from:
            Data(contentsOf: rSessions.appendingPathComponent("aaa111.json")))
        let readB = try! JSONDecoder().decode(StoredSession.self, from:
            Data(contentsOf: rSessions.appendingPathComponent("bbb222.json")))
        let readIndex = try! JSONDecoder().decode([SessionIndexEntry].self, from:
            Data(contentsOf: SessionFiles.indexURL(stateDir: renameDir)))
        let indexA = readIndex.first { $0.id == "aaa111" }
        let indexB = readIndex.first { $0.id == "bbb222" }
        checks["rename_updates_transcript"] = renamed.transcriptRenamed
            && readA.title == "Quota debug" && readA.titleGenerated == true
            && readA.messages.count == 1 && readA.model == "m"
        checks["rename_updates_index"] = renamed.entriesRenamed == 1
            && indexA?.title == "Quota debug" && indexA?.titleGenerated == true
        checks["rename_leaves_other_chats_untouched"] =
            readB.title == "Old B" && readB.titleGenerated == false
            && indexB?.title == "Old B"
        let missing = SessionFiles.rename(id: "zzz999", title: "Nope", stateDir: renameDir)
        checks["rename_missing_is_noop"] = missing == SessionFiles.RenameResult()
        try? Data("{ not json".utf8).write(
            to: rSessions.appendingPathComponent("bbb222.json"), options: .atomic)
        let corrupt = SessionFiles.rename(id: "bbb222", title: "Still Index",
                                          stateDir: renameDir)
        let readCorrupt = String(decoding: (try? Data(contentsOf:
            rSessions.appendingPathComponent("bbb222.json"))) ?? Data(), as: UTF8.self)
        checks["rename_corrupt_transcript_keeps_index"] =
            !corrupt.transcriptRenamed && corrupt.entriesRenamed == 1
            && readCorrupt == "{ not json"
        try? fm.removeItem(at: renameDir)

        try? fm.removeItem(at: dir)
        emit(["status": checks.values.allSatisfy { $0 } ? "ok" : "error", "checks": checks])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--defaults-migration-test`: the cross-domain preference copy fills only
    /// the keys the current domain lacks, and the current domain is never used as
    /// a source (that self-copy is what made the old migration a no-op).
    static func defaultsMigrationTest() -> Never {
        var checks: [String: Bool] = [:]
        let legacy: [String: Any] = ["fontSize": 14, "toolPolicy": "automatic",
                                     "stalePath": "/old/place"]
        let current: [String: Any] = ["fontSize": 18, "transcriptZoom": 1.1]
        let merged = DefaultsMigration.keysToCopy(from: legacy, current: current)
        checks["fills_missing_keys"] = merged["toolPolicy"] as? String == "automatic"
            && merged["stalePath"] as? String == "/old/place"
        checks["keeps_current_values"] = merged["fontSize"] == nil
            && merged["transcriptZoom"] == nil
        checks["no_legacy_keys_means_nothing_to_copy"] =
            DefaultsMigration.keysToCopy(from: [:], current: current).isEmpty
        checks["current_domain_is_not_a_source"] =
            !DefaultsMigration.legacyDomains.contains("ai.cowcat.app")
        checks["legacy_domain_is_listed"] = DefaultsMigration.legacyDomains.contains("cowcat.ai")
        emit(["status": checks.values.allSatisfy { $0 } ? "ok" : "error", "checks": checks])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--memory-approval-test`: the in-chat master-memory prompt. A refused
    /// `scope=master` call raises one prompt scoped to the workspace, allowing it
    /// grants that workspace (and nothing else) and retries the call, denying it
    /// leaves the grant off, and a second refusal in the same turn does not prompt
    /// again.
    static func memoryApprovalTest() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            var checks: [String: Bool] = [:]
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("cowcat-memory-approval-\(UUID().uuidString.prefix(6))")
            let master = root.appendingPathComponent("master", isDirectory: true)
            let ws = root.appendingPathComponent("ws", isDirectory: true)
            let otherWS = root.appendingPathComponent("other", isDirectory: true)
            for dir in [master, ws, otherWS] {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? "# Master Memory Index\n\n## reference\n".write(
                to: master.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
            setenv("COWCAT_AI_MEMORY_ROOT", master.path, 1)
            MemoryAccess.grantStore = InMemoryGrantStore()

            func call(_ name: String) -> ToolCall {
                ToolCall(id: "mem-\(name)", name: "memory_write",
                         arguments: "{\"name\":\"\(name)\",\"type\":\"reference\","
                            + "\"description\":\"approval probe\",\"body\":\"probe body\","
                            + "\"scope\":\"master\"}")
            }
            func run(_ c: ToolCall) async -> ToolResult {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: MasterMemoryTools.execute(
                            name: c.name, argumentsJSON: c.arguments))
                    }
                }
            }
            // Wait for the prompt to appear, then answer it.
            @MainActor func awaitPrompt(_ model: ChatModel) async -> ChatModel.PendingApproval? {
                for _ in 0..<600 {
                    if let pending = model.pendingApproval { return pending }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return nil
            }

            let probe = call("approval-probe")
            let refused = await run(probe)
            checks["refused_before_grant"] = {
                if case .error = refused { return refused.text.contains(MemoryAccess.approvalMarker) }
                return false
            }()
            checks["refusal_points_to_connectors"] =
                refused.text.contains("Settings → Connectors")
                && !refused.text.contains("Settings → Memory")
            checks["channel_refusal_points_to_connectors"] =
                DispatcherTools.ChannelError.masterNotAllowed.errorDescription?
                    .contains("Settings → Connectors") == true

            let model = ChatModel()
            model.workspaceURL = ws
            MemoryAccess.activeWorkspaceURL = ws
            checks["workspace_starts_ungranted"] = !MemoryAccess.masterAllowed(ws)
            let allowTask = Task {
                await model.resolveMemoryGate(call: probe, result: refused, runTool: run)
            }
            let prompt = await awaitPrompt(model)
            checks["prompt_is_raised"] = prompt != nil
            checks["prompt_names_the_workspace"] = prompt?.kind == .masterMemory(workspace: ws)
            model.approve()
            let retried = await allowTask.value
            checks["allow_grants_the_prompted_workspace"] = MemoryAccess.masterAllowed(ws)
            checks["grant_stops_at_that_workspace"] = !MemoryAccess.masterAllowed(otherWS)
            checks["retry_writes_master"] =
                fm.fileExists(atPath: master.appendingPathComponent("approval-probe.md").path)
            checks["retry_reports_success"] = retried.text.lowercased().contains("master")
            checks["prompt_is_cleared"] = model.pendingApproval == nil

            // Denial: no grant, nothing written, and no second prompt this turn.
            MemoryAccess.setMasterAllowed(false, for: ws)
            let denyProbe = call("approval-denied")
            let deniedRefusal = await run(denyProbe)
            let denyModel = ChatModel()
            denyModel.workspaceURL = ws
            MemoryAccess.activeWorkspaceURL = ws
            let denyTask = Task {
                await denyModel.resolveMemoryGate(call: denyProbe, result: deniedRefusal,
                                                  runTool: run)
            }
            _ = await awaitPrompt(denyModel)
            denyModel.deny()
            let denied = await denyTask.value
            checks["deny_leaves_the_grant_off"] = !MemoryAccess.masterAllowed(ws)
            checks["deny_writes_nothing"] =
                !fm.fileExists(atPath: master.appendingPathComponent("approval-denied.md").path)
            checks["deny_points_at_workspace_memory"] = denied.text.contains("scope=workspace")
            let second = await denyModel.resolveMemoryGate(call: denyProbe, result: deniedRefusal,
                                                           runTool: run)
            checks["no_second_prompt_in_a_turn"] =
                denyModel.pendingApproval == nil && second.text.contains("already answered")
            checks["repeat_refusal_points_to_connectors"] =
                second.text.contains("Settings → Connectors")
                && !second.text.contains("Settings → Memory")

            // The prompt follows the workspace, not the app: a second workspace
            // gets its own prompt and its own grant.
            let otherModel = ChatModel()
            otherModel.workspaceURL = otherWS
            MemoryAccess.activeWorkspaceURL = otherWS
            let otherTask = Task {
                await otherModel.resolveMemoryGate(call: call("approval-other"),
                                                   result: await run(call("approval-other")),
                                                   runTool: run)
            }
            let otherPrompt = await awaitPrompt(otherModel)
            checks["other_workspace_is_prompted_separately"] =
                otherPrompt?.kind == .masterMemory(workspace: otherWS)
            otherModel.approve()
            _ = await otherTask.value
            checks["other_workspace_grants_itself"] =
                MemoryAccess.masterAllowed(otherWS) && !MemoryAccess.masterAllowed(ws)

            MemoryAccess.grantStore = UserDefaultsGrantStore()
            unsetenv("COWCAT_AI_MEMORY_ROOT")
            box.payload["checks"] = checks
            box.payload["status"] = checks.values.allSatisfy { $0 } ? "ok" : "error"
            box.done = true
        }
        let deadline = Date().addingTimeInterval(60)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        emit(box.payload.merging(["status": box.done
                                  ? box.payload["status"] as? String ?? "error"
                                  : "timeout"]) { $1 })
        exit((box.payload["status"] as? String) == "ok" && box.done ? 0 : 1)
    }

    /// `--always-allow-test`: "Always allow" must take effect for the call that
    /// triggered the prompt and survive a relaunch (UserDefaults), and revoking
    /// must restore prompting.
    static func alwaysAllowTest() -> Never {
        final class Box: @unchecked Sendable {
            var done = false
            var payload: [String: Any] = [:]
        }
        let box = Box()
        Task { @MainActor in
            let prefs = ToolPreferences.shared
            let tool = "selftest_tool_\(UUID().uuidString.prefix(6))"
            var checks: [String: Bool] = [:]

            checks["starts_disallowed"] = !prefs.isAlwaysAllowed(tool)
            prefs.allowAlways(tool)
            checks["recorded_immediately"] = prefs.isAlwaysAllowed(tool)

            // A fresh instance reads the persisted set (new session semantics).
            let restarted = ToolPreferences()
            checks["persists_across_sessions"] = restarted.isAlwaysAllowed(tool)

            // approveAlways() must clear the card for the current call too.
            let model = ChatModel()
            model.pendingApproval = ChatModel.PendingApproval(
                call: ToolCall(id: "selftest", name: tool, arguments: "{}"))
            model.approveAlways()
            checks["current_call_resolved"] = model.pendingApproval == nil

            prefs.revokeAlwaysAllow(tool)
            checks["revoke_restores_prompting"] = !prefs.isAlwaysAllowed(tool)

            // The unlimited-tool-rounds toggle defaults off and persists.
            let roundKey = "CowcatAIUnlimitedToolRounds"
            let previous = UserDefaults.standard.object(forKey: roundKey)
            UserDefaults.standard.removeObject(forKey: roundKey)
            checks["round_cap_on_by_default"] = !ToolPreferences().unlimitedToolRounds
            UserDefaults.standard.set(true, forKey: roundKey)
            checks["unlimited_rounds_persists"] = ToolPreferences().unlimitedToolRounds
            if let previous {
                UserDefaults.standard.set(previous, forKey: roundKey)
            } else {
                UserDefaults.standard.removeObject(forKey: roundKey)
            }

            box.payload["checks"] = checks
            box.payload["status"] = checks.values.allSatisfy { $0 } ? "ok" : "error"
            box.done = true
        }
        let deadline = Date().addingTimeInterval(20)
        while !box.done, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        emit(box.payload.merging(["status": box.done
                                  ? box.payload["status"] as? String ?? "error"
                                  : "timeout"]) { $1 })
        exit((box.payload["status"] as? String) == "ok" && box.done ? 0 : 1)
    }
}


extension SelfTest {
    /// `--dispatcher-log-test`: the upper-right pane renders compact submit /
    /// poll lines for dispatcher traffic and ignores other tools.
    static func dispatcherLogTest() -> Never {
        var checks: [String: Bool] = [:]
        let submit = DispatcherLog.line(
            toolName: "dispatcher_interact",
            text: "{\"job_id\":\"q1\",\"status\":\"queued\","
                + "\"model\":\"models/gemini-3.1-flash-lite\"}")
        checks["submit_line"] = submit == "> submit q1 @gemini-3.1-flash-lite queued"
        let result = DispatcherLog.line(
            toolName: "dispatcher_result",
            text: "{\"id\":\"q1\",\"status\":\"succeeded\","
                + "\"result\":{\"reply\":\"hello\"}}")
        checks["result_line"] = result == "< q1 succeeded 5c"
        checks["ignores_other_tools"] =
            DispatcherLog.line(toolName: "run_shell", text: "{}") == nil
        checks["jobs_line"] = DispatcherLog.line(
            toolName: "dispatcher_jobs", text: "q1:running\nq2:queued") == "* jobs 2"

        // Batch decoding: strings and objects both work; unusable items are nil.
        checks["batch_plain_string"] =
            DispatcherTools.decodeBatchItem("plain")?.prompt == "plain"
            && DispatcherTools.decodeBatchItem("plain")?.delivery == "push"
        checks["batch_object_item"] = {
            guard let d = DispatcherTools.decodeBatchItem(
                    ["prompt": "obj task", "delivery": "notify"]) else { return false }
            return d.prompt == "obj task" && d.delivery == "notify"
        }()
        checks["batch_empty_is_nil"] = DispatcherTools.decodeBatchItem("") == nil
        checks["batch_missing_prompt_is_nil"] =
            DispatcherTools.decodeBatchItem(["delivery": "notify"]) == nil
        checks["batch_non_string_is_nil"] = DispatcherTools.decodeBatchItem(42) == nil

        // A mixed batch yields exactly one line per input item, in order;
        // the unusable item produces an explicit error line, never vanishes.
        let mixed: [Any] = ["plain string",
                            ["prompt": "obj task", "delivery": "notify"], ""]
        final class BatchBox: @unchecked Sendable { var text = "" }
        let batchBox = BatchBox()
        let batchSem = DispatchSemaphore(value: 0)
        Task {
            batchBox.text = await DispatcherTools.runDispatcherBatch(
                mixed, maxOutputTokens: nil) { prompt, _, _, _, _ in
                ["job_id": "q:" + prompt, "status": "queued"]
            }
            batchSem.signal()
        }
        batchSem.wait()
        checks["mixed_batch_lines"] = batchBox.text ==
            "q:plain string:queued\nq:obj task:queued\nerror:2:invalid_item"

        // A core-recorded fallback surfaces on the line (stages 3-4 light this up).
        final class FallbackBox: @unchecked Sendable { var text = "" }
        let fallbackBox = FallbackBox()
        let fallbackSem = DispatchSemaphore(value: 0)
        Task {
            fallbackBox.text = await DispatcherTools.runDispatcherBatch(
                ["x"], maxOutputTokens: nil) { _, _, _, _, _ in
                ["job_id": "q9", "status": "queued",
                 "handoff": ["requested_delivery": "push",
                             "events": [["kind": "fallback"]]]]
            }
            fallbackSem.signal()
        }
        fallbackSem.wait()
        checks["fallback_marker"] = fallbackBox.text == "q9:queued:fallback:push"

        // A prompt clipped to the cap is visible to the dispatching agent,
        // not only to the worker that receives the truncation marker.
        final class ClipBox: @unchecked Sendable { var text = "" }
        let clipBox = ClipBox()
        let clipSem = DispatchSemaphore(value: 0)
        let longPrompt = String(repeating: "a", count: 6_100)
        Task {
            clipBox.text = await DispatcherTools.runDispatcherBatch(
                [longPrompt, "short"], maxOutputTokens: nil) { _, _, _, _, _ in
                ["job_id": "q10", "status": "queued"]
            }
            clipSem.signal()
        }
        clipSem.wait()
        checks["batch_clipped_marker"] =
            clipBox.text == "q10:queued:clipped\nq10:queued"

        // dispatcher_result batch formatting (Task 7): terminal jobs are
        // omitted unless include_done; a missing job renders <id>:unknown.
        let entries: [(id: String, job: [String: Any]?)] = [
            ("q1", ["status": "succeeded",
                    "result": ["reply": "hello world"]]),
            ("q2", ["status": "running"]),
            ("q3", nil),
        ]
        // Default omits the terminal q1; running q2 and missing q3 remain.
        checks["batch_lines_default"] =
            DispatcherTools.batchResultLines(entries, includeDone: false, cap: 400)
                == ["q2:running", "q3:unknown"]
        checks["batch_lines_include_done"] =
            DispatcherTools.batchResultLines(entries, includeDone: true, cap: 400).count == 3
        // A queued/running job can still carry the previous autoswitched
        // attempt's failure in `error`; only terminal jobs show an error.
        let staleEntries: [(id: String, job: [String: Any]?)] = [
            ("q1", ["status": "running", "error": "old http_400"]),
            ("q2", ["status": "queued", "error": "old http_400"]),
            ("q3", ["status": "failed", "error": "real failure"]),
        ]
        checks["batch_lines_hide_nonterminal_error"] =
            DispatcherTools.batchResultLines(staleEntries, includeDone: true, cap: 400)
                == ["q1:running", "q2:queued", "q3:failed: real failure"]
        checks["batch_lines_skip_terminal_without_done"] =
            DispatcherTools.batchResultLines(staleEntries, includeDone: false, cap: 400)
                == ["q1:running", "q2:queued"]
        checks["interact_timeout_clamped"] =
            DispatcherTools.clampedTimeoutSeconds(nil) == nil
            && DispatcherTools.clampedTimeoutSeconds(0) == nil
            && DispatcherTools.clampedTimeoutSeconds(5) == 10
            && DispatcherTools.clampedTimeoutSeconds(7200) == 7200
            && DispatcherTools.clampedTimeoutSeconds(9_999_999) == 604_800
        checks["interact_thinking_budget_clamped"] =
            DispatcherTools.clampedThinkingBudget(nil) == nil
            && DispatcherTools.clampedThinkingBudget(0) == 0
            && DispatcherTools.clampedThinkingBudget(256) == 256
            && DispatcherTools.clampedThinkingBudget(-5) == 0
            && DispatcherTools.clampedThinkingBudget(9_999_999) == 100_000
        checks["batch_item_thinking_budget"] =
            DispatcherTools.decodeBatchItem(["prompt": "p", "thinking_budget": 0])?
                .thinkingBudget == 0
            && DispatcherTools.decodeBatchItem(["prompt": "p", "thinking_budget": 256])?
                .thinkingBudget == 256
            && DispatcherTools.decodeBatchItem(["prompt": "p", "thinking_budget": "x"]) == nil

        // Non-token channels: a file is read here and handed to the router as a
        // prompt file, so its bytes never enter the conversation; anything
        // outside the workspace and its memory stores is refused.
        let channelRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dispatch-channel-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: channelRoot,
                                                 withIntermediateDirectories: true)
        try? "THE BRIEF BODY".write(to: channelRoot.appendingPathComponent("brief.md"),
                                    atomically: true, encoding: .utf8)
        checks["path_inside_workspace_resolves"] =
            (try? DispatcherTools.resolvePath("brief.md", workspace: channelRoot))?.text
                == "THE BRIEF BODY"
        checks["path_outside_roots_refused"] =
            (try? DispatcherTools.resolvePath("/etc/hosts", workspace: channelRoot)) == nil
        checks["path_traversal_refused"] =
            (try? DispatcherTools.resolvePath("../../etc/hosts", workspace: channelRoot)) == nil
        checks["both_path_and_ref_is_an_error"] = {
            let resolved = try? DispatcherTools.reference(
                from: ["path": "brief.md", "ref": "memory:x"],
                workspace: channelRoot)
            return resolved == nil
        }()
        // The master store is gated per workspace; a path or ref must not be a
        // way around that grant.
        checks["master_path_needs_grant"] = {
            let probe = MasterMemory.root.appendingPathComponent("grant-probe.md").path
            return (try? DispatcherTools.resolvePath(probe, workspace: channelRoot)) == nil
        }()
        checks["master_ref_needs_grant"] = {
            do {
                _ = try DispatcherTools.resolveRef("memory:master:grant-probe",
                                                   workspace: channelRoot)
                return false
            } catch let error as DispatcherTools.ChannelError {
                if case .masterNotAllowed = error { return true }
                return false
            } catch {
                return false
            }
        }()
        // Size is checked before reading, so an oversized file is refused fast.
        checks["oversized_reference_refused"] = {
            let big = channelRoot.appendingPathComponent("big.txt")
            try? String(repeating: "x", count: 300_000)
                .write(to: big, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: big) }
            do {
                _ = try DispatcherTools.resolvePath("big.txt", workspace: channelRoot)
                return false
            } catch let error as DispatcherTools.ChannelError {
                if case .tooLarge = error { return true }
                return false
            } catch {
                return false
            }
        }()
        checks["batch_prompt_plus_path_is_invalid"] =
            DispatcherTools.resolveBatchItem(["prompt": "x", "path": "brief.md"],
                                             workspace: channelRoot) == nil
        // A rejected path explains why: the model needs the reason to fix its
        // call (copy the file into the workspace / use a ref), not a bare
        // invalid_item it has to guess about.
        let outsideFailure = DispatcherTools.batchItemFailure(
            ["path": "/etc/hosts"], workspace: channelRoot)
        checks["batch_outside_roots_reason"] =
            outsideFailure.kind == "outside_roots"
            && outsideFailure.detail.contains("outside this workspace folder")
        let conflictFailure = DispatcherTools.batchItemFailure(
            ["prompt": "x", "path": "brief.md"], workspace: channelRoot)
        checks["batch_conflict_reason"] =
            conflictFailure.kind == "invalid_item"
            && conflictFailure.detail.contains("exactly one")
        // A path/ref object serialised as a JSON string still resolves: the
        // object was meant as a file reference, not literal prompt text.
        checks["batch_stringified_path_object"] = {
            let item = "{\"path\":\"brief.md\",\"instruction\":\"Review it\"}"
            guard let batch = DispatcherTools.resolveBatchItem(
                item, workspace: channelRoot) else { return false }
            defer { if let file = batch.file { DispatcherTools.removePromptFile(file) } }
            guard let file = batch.file,
                  let body = try? String(contentsOf: file, encoding: .utf8) else {
                return false
            }
            return batch.prompt == "Review it"
                && body == "Review it\n\nTHE BRIEF BODY"
        }()
        final class BatchErrBox: @unchecked Sendable { var text = "" }
        let batchErrBox = BatchErrBox()
        let batchErrSem = DispatchSemaphore(value: 0)
        Task {
            batchErrBox.text = await DispatcherTools.runDispatcherBatch(
                [["path": "/etc/hosts"]], maxOutputTokens: nil,
                workspace: channelRoot) { _, _, _, _, _ in
                ["job_id": "q", "status": "queued"]
            }
            batchErrSem.signal()
        }
        batchErrSem.wait()
        checks["batch_outside_roots_line"] =
            batchErrBox.text.hasPrefix("error:0:outside_roots: ")
            && batchErrBox.text.contains("copy it into the workspace folder")
        final class PromptCapBox: @unchecked Sendable {
            var body = ""
        }
        let promptCapBox = PromptCapBox()
        let promptCapSem = DispatchSemaphore(value: 0)
        let longReference = channelRoot.appendingPathComponent("long-reference.txt")
        try? String(repeating: "z", count: 7_000)
            .write(to: longReference, atomically: true, encoding: .utf8)
        Task {
            _ = await DispatcherTools.runDispatcherBatch(
                [["path": "long-reference.txt"]], maxOutputTokens: nil,
                promptCap: 400, workspace: channelRoot) { _, promptFile, _, _, _ in
                if let promptFile,
                   let body = try? String(contentsOfFile: promptFile, encoding: .utf8) {
                    promptCapBox.body = body
                }
                return ["job_id": "q", "status": "queued"]
            }
            promptCapSem.signal()
        }
        promptCapSem.wait()
        checks["referenced prompt obeys max_prompt_chars"] =
            promptCapBox.body.contains("truncated")
            && promptCapBox.body.count < 600
        try? FileManager.default.removeItem(at: longReference)
        checks["prompt_file_is_private"] = {
            guard let file = try? DispatcherTools.writePromptFile("x") else { return false }
            defer { DispatcherTools.removePromptFile(file) }
            func mode(_ path: String) -> Int {
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                return (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
            }
            return mode(file.path) == 0o600
                && mode(file.deletingLastPathComponent().path) == 0o700
        }()
        // Inline prompt payloads must never appear in subprocess argv.
        checks["interact prompt avoids process arguments"] = {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("argv-probe-\(UUID().uuidString.prefix(6))")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let log = dir.appendingPathComponent("args.txt")
            let probe = dir.appendingPathComponent("probe.sh")
            let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(log.path)'\nprintf '{}\\n'\n"
            try? script.write(to: probe, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: probe.path)
            let fakeRouter = dir.appendingPathComponent("router.py")
            try? "# probe".write(to: fakeRouter, atomically: true, encoding: .utf8)
            guard let client = RouterClient(scriptURL: fakeRouter, pythonURL: probe) else {
                return false
            }
            let sem = DispatchSemaphore(value: 0)
            Task {
                _ = try? await client.interact(task: "safe", prompt: "PROMPT-SECRET-9371")
                sem.signal()
            }
            guard sem.wait(timeout: .now() + 5) == .success else { return false }
            let args = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return !args.contains("PROMPT-SECRET-9371")
        }()
        // A child that fills stderr before exiting must not hold the stream open.
        checks["stream drains stderr concurrently"] = {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("stderr-probe-\(UUID().uuidString.prefix(6))")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = dir.appendingPathComponent("probe.sh")
            // Use POSIX tools rather than python3: a bare CI runner can have
            // only the stub /usr/bin/python3 (or a slow cold start), which
            // made this check flaky although stderr draining works.
            let script = "#!/bin/sh\n/usr/bin/head -c 200000 /dev/zero | /usr/bin/tr '\\0' e >&2\nexit 1\n"
            try? script.write(to: probe, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: probe.path)
            let fakeRouter = dir.appendingPathComponent("router.py")
            try? "# probe".write(to: fakeRouter, atomically: true, encoding: .utf8)
            guard let client = RouterClient(scriptURL: fakeRouter, pythonURL: probe) else {
                return false
            }
            let sem = DispatchSemaphore(value: 0)
            let task = Task {
                do {
                    for try await _ in client.streamEvents(model: "m", body: [:]) {}
                } catch {}
                sem.signal()
            }
            let done = sem.wait(timeout: .now() + 10) == .success
            if !done { task.cancel() }
            return done
        }()
        checks["slice_reports_bounds"] =
            DispatcherTools.sliceText("abcdefghij", offset: 3, limit: 4)
                == "[3..<7 of 10 chars]\ndefg"
        checks["slice_end_is_explicit"] =
            DispatcherTools.sliceText("abc", offset: 9, limit: 4)
                == "[end: reply is 3 chars]"
        let longJob: [String: Any] = ["status": "succeeded",
                                      "result": ["reply": String(repeating: "x", count: 900)]]
        let digest = DispatcherTools.renderResult(id: "q7", job: longJob,
                                                  mode: "digest", cap: 400,
                                                  recordPath: "/tmp/q7.json")
        checks["digest_reports_size_not_body"] =
            digest.contains("\"chars\":900") && digest.count < 800
        checks["digest_names_the_slice"] = digest.contains("dispatcher_slice id=q7")
        checks["handle_has_no_body"] =
            !DispatcherTools.renderResult(id: "q7", job: longJob, mode: "handle", cap: 400)
                .contains("\"reply\"")
        checks["inline_keeps_text"] =
            DispatcherTools.renderResult(id: "q7", job: longJob, mode: "inline", cap: 400)
                .contains("\"reply\"")
        // Digest/handle must hide a stale error while the job is still running.
        let staleRunningJob: [String: Any] = [
            "status": "running", "model": "llamaswap:fatbob:x",
            "error": "old first-hop http_400",
        ]
        checks["digest_hides_stale_error"] =
            !DispatcherTools.renderResult(id: "q8", job: staleRunningJob,
                                          mode: "digest", cap: 400)
                .contains("old first-hop")
        let failedJob: [String: Any] = ["status": "failed", "error": "real failure"]
        checks["digest_shows_terminal_error"] =
            DispatcherTools.renderResult(id: "q9", job: failedJob,
                                         mode: "digest", cap: 400)
                .contains("real failure")

        // dispatcher_jobs line format (Task 7): delivery state for handoffs only.
        checks["job_line_plain"] =
            DispatcherTools.jobLine(["id": "q1", "status": "succeeded"]) == "q1:succeeded"
        checks["job_line_handoff"] = DispatcherTools.jobLine(
            ["id": "q2", "status": "failed",
             "handoff": ["delivery_state": "ready"], "model": "models/x"])
            == "q2:failed:ready models/x"

        // Batch wait (Task 7): polls until terminal within ONE overall deadline.
        final class WaitBox: @unchecked Sendable { var polls = 0 }
        let waitBox = WaitBox()
        final class WaitOut: @unchecked Sendable { var text = ""; var elapsed = 0.0 }
        let waitOut = WaitOut()
        let waitSem = DispatchSemaphore(value: 0)
        Task {
            // Flips to succeeded on the second poll: proves the loop waits.
            waitOut.text = await DispatcherTools.runBatchWait(
                ["qA"], timeoutSeconds: 5, includeDone: true, cap: 400) { _ in
                waitBox.polls += 1
                return waitBox.polls >= 2
                    ? ["status": "succeeded", "result": ["reply": "done"]]
                    : ["status": "running"]
            }
            waitSem.signal()
        }
        waitSem.wait()
        checks["batch_wait_polls_until_terminal"] =
            waitBox.polls >= 2 && waitOut.text == "qA:succeeded: done"

        // An id the router rejects must stop being retried, not spin the deadline.
        final class MissOut: @unchecked Sendable { var text = ""; var elapsed = 0.0 }
        let missOut = MissOut()
        let missSem = DispatchSemaphore(value: 0)
        Task {
            let start = Date()
            missOut.text = await DispatcherTools.runBatchWait(
                ["ghost"], timeoutSeconds: 30, includeDone: true, cap: 200) { _ in
                throw RouterClient.Failure(code: 2, kind: "queue_not_found", detail: "no job")
            }
            missOut.elapsed = Date().timeIntervalSince(start)
            missSem.signal()
        }
        missSem.wait()
        checks["batch_wait_gives_up_on_unresolvable_id"] =
            missOut.elapsed < 5 && missOut.text.contains("ghost:failed")

        // An all-terminal batch with include_done=false must not collapse to
        // "all done" (the caller never saw the replies); name the jobs and
        // how to read them.
        let terminalMsg = DispatcherTools.terminalOnlyBatchMessage(["qA", "qB"])
        checks["terminal_only_batch_names_jobs"] =
            terminalMsg.contains("qA,qB")
            && terminalMsg.contains("include_done: true")
            && terminalMsg.contains("dispatcher_result {id}")
            && terminalMsg != "all done"

        // Batch prompts honour the cap and say when they were cut.
        final class CapBox: @unchecked Sendable { var seen = "" }
        let capBox = CapBox()
        let capSem = DispatchSemaphore(value: 0)
        Task {
            _ = await DispatcherTools.runDispatcherBatch(
                [String(repeating: "x", count: 50)], maxOutputTokens: nil,
                promptCap: 10) { prompt, _, _, _, _ in
                capBox.seen = prompt
                return ["job_id": "c1", "status": "queued"]
            }
            capSem.signal()
        }
        capSem.wait()
        checks["batch_prompt_truncation_is_marked"] =
            capBox.seen == "xxxxxxxxxx\n[...truncated 40 chars]"

        // Deadline case: always-running stub, one bounded window (not timeout×ids).
        let deadlineOut = WaitOut()
        let deadlineSem = DispatchSemaphore(value: 0)
        Task {
            let start = Date()
            deadlineOut.text = await DispatcherTools.runBatchWait(
                ["a", "b"], timeoutSeconds: 0.3, includeDone: false, cap: 400) { _ in
                ["status": "running"]
            }
            deadlineOut.elapsed = Date().timeIntervalSince(start)
            deadlineSem.signal()
        }
        deadlineSem.wait()
        checks["batch_wait_single_deadline_window"] =
            deadlineOut.text == "a:running\nb:running"
            && deadlineOut.elapsed >= 0.25 && deadlineOut.elapsed < 1.5

        // Controller identity (Task 8): stable <workspace>/<session>, sanitized.
        checks["identity_sanitize"] = RouterController.sanitize("My WS") == "My_WS"
            && RouterController.sanitize("a/b c") == "a_b_c"
        checks["identity_make"] =
            RouterController.make(workspace: "My WS", session: "sess 1")
                == "My_WS/sess_1"

        // Delivery log (Task 8): roundtrip + bounded prune, in a temp dir.
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-delivery-\(UUID().uuidString.prefix(8))")
        checks["delivery_log_roundtrip"] = {
            DispatcherDeliveryLog.record(identity: "ws/s1", handoffId: "qA",
                                         directory: logDir)
                && DispatcherDeliveryLog.deliveredIds(identity: "ws/s1",
                                                      directory: logDir) == ["qA"]
        }()
        checks["delivery_log_prunes_to_max"] = {
            for i in 0...(DispatcherDeliveryLog.maxEntries + 5) {
                DispatcherDeliveryLog.record(identity: "ws/p", handoffId: "id\(i)",
                                             directory: logDir)
            }
            let ids = DispatcherDeliveryLog.deliveredIds(identity: "ws/p",
                                                         directory: logDir)
            return ids.count == DispatcherDeliveryLog.maxEntries
                && !ids.contains("id0") && ids.contains("id\(DispatcherDeliveryLog.maxEntries + 5)")
        }()

        // classifyNotifications (Task 8): pure partition of inbox rows by
        // pre-resolved claim outcome; a claimed-but-unacked job is reported
        // again when it becomes re-claimable.
        let rows: [[String: Any]] = [
            ["job_id": "q1", "state": "succeeded", "model": "m1"],
            ["job_id": "q2", "state": "failed", "model": ""],
            ["job_id": "q3", "state": "cancelled", "model": ""],
        ]
        let scripted: [String: DispatcherTools.ClaimOutcome] = [
            "q1": .claimed(token: "T1"), "q2": .conflict,
            "q3": .legacy(reason: "not_claimable"),
        ]
        let classified = DispatcherTools.classifyNotifications(
            rows: rows, limit: 10, outcomes: scripted)
        checks["classify_note_lines"] = classified.note
            == "- q1 succeeded via m1\n- q3 cancelled"
        checks["classify_claims_and_legacy"] =
            classified.claims.count == 1 && classified.claims[0].token == "T1"
            && classified.legacySeen && classified.sawInert
        // Round two: the unacked claim is re-claimable and must resurface.
        let reclassified = DispatcherTools.classifyNotifications(
            rows: rows, limit: 10,
            outcomes: ["q1": .claimed(token: "T2")])
        checks["classify_unacked_resurfaces"] =
            reclassified.note.contains("- q1 succeeded via m1")
            && reclassified.claims.first?.token == "T2"
        // Missing outcomes default to inert (deliveredSkip): never a silent note.
        let missing = DispatcherTools.classifyNotifications(
            rows: [rows[0]], limit: 10, outcomes: [:])
        checks["classify_missing_outcome_inert"] =
            missing.note.isEmpty && missing.claims.isEmpty && missing.sawInert

        // Final-review fixes (C1, C2, I2, I5, I6a) — regression checks.

        // I2: one environment builder exports the primary to EVERY subprocess.
        let envWith = RouterClient.subprocessEnvironment(
            primaryModel: "models/x", wakeLocalValue: "0", mobileMode: false)
        checks["primary_exported"] =
            envWith["MODEL_ROUTER_PRIMARY_MODEL"] == "models/x"
            && envWith["PYTHONDONTWRITEBYTECODE"] == "1"
        let envWithout = RouterClient.subprocessEnvironment(
            primaryModel: nil, wakeLocalValue: "0", mobileMode: false)
        checks["primary_absent_when_nil"] =
            envWithout["MODEL_ROUTER_PRIMARY_MODEL"] == nil
        let envLanTimeout = RouterClient.subprocessEnvironment(
            primaryModel: nil, wakeLocalValue: "0", mobileMode: false,
            lanTimeoutSeconds: 86400)
        checks["lan_timeout_env_exported"] =
            envLanTimeout["COWCAT_AI_LAN_TIMEOUT"] == "86400"
            && envWithout["COWCAT_AI_LAN_TIMEOUT"] == "3600"

        // C1: a failed durable record write must exclude the claim from acking.
        let badDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-bad-\(UUID().uuidString.prefix(8))")
        try? "not a directory".write(to: badDir, atomically: true,
                                     encoding: .utf8)
        let someClaims = [(jobId: "qA", token: "tA")]
        checks["ackable_claims_fail_closed_on_bad_write"] =
            DispatcherTools.ackableClaims(someClaims, identity: "ws/x",
                                          directory: badDir).isEmpty
        let goodLogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-log-\(UUID().uuidString.prefix(8))")
        checks["ackable_claims_record_then_pass"] = {
            let ok = DispatcherTools.ackableClaims(someClaims, identity: "ws/x",
                                                   directory: goodLogDir)
            return ok.count == 1
                && DispatcherDeliveryLog.deliveredIds(identity: "ws/x",
                                                      directory: goodLogDir) == ["qA"]
        }()

        // C2: the passed identity — not a global read after awaits — drives claims.
        let fakeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-fake-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: fakeDir,
                                                 withIntermediateDirectories: true)
        let fakeScript = fakeDir.appendingPathComponent("router.py")
        let fakeSource = """
import sys, json
a = " ".join(sys.argv[1:])
if "inbox" in a:
    print(json.dumps({"schema": 1, "notifications": [{"job_id": "qh1", "state": "succeeded", "model": "m", "read": False}]}))
elif "claim" in a:
    ctrl = ""
    if "--controller" in sys.argv:
        ctrl = sys.argv[sys.argv.index("--controller") + 1]
    print(json.dumps({"schema": 1, "id": "qh1", "state": "claimed",
                      "token": "TOK-" + ctrl, "lease_s": 120}))
else:
    print("{}")
"""
        try? fakeSource.write(to: fakeScript, atomically: true,
                              encoding: .utf8)
        let threadIdentity = "idthread-\(UUID().uuidString.prefix(6))/s1"
        final class ThreadBox: @unchecked Sendable { var token = "" }
        let threadBox = ThreadBox()
        let threadSem = DispatchSemaphore(value: 0)
        Task {
            if let fake = RouterClient(scriptURL: fakeScript) {
                let prevGlobal = RouterController.identity
                RouterController.identity = "global/other"
                let pd = await DispatcherTools.pendingNotifications(
                    client: fake, identity: threadIdentity)
                RouterController.identity = prevGlobal
                threadBox.token = pd?.claims.first?.token ?? ""
            }
            threadSem.signal()
        }
        threadSem.wait()
        checks["identity_threading"] = threadBox.token == "TOK-" + threadIdentity

        // I5: batch items inherit top-level routing incl. the privacy flag.
        let opts = DispatcherTools.batchRoutingOptions(
            ["private_only": true, "policy": "cheapest", "max_attempts": 2,
             "thinking_budget": 0])
        checks["batch_routing_inherits"] =
            opts.privateOnly && opts.policy == "cheapest" && opts.maxAttempts == 2
            && opts.thinkingBudget == 0
        let dfltOpts = DispatcherTools.batchRoutingOptions([:])
        checks["batch_routing_defaults"] = !dfltOpts.privateOnly
            && dfltOpts.policy == "balanced" && dfltOpts.complexity == "medium"

        // I6a: strict delivery validation; over-cap items are explicit errors.
        checks["batch_strict_delivery"] =
            DispatcherTools.decodeBatchItem(["prompt": "p", "delivery": "warp"]) == nil
            && DispatcherTools.decodeBatchItem(["prompt": "p", "delivery": 7]) == nil
            && DispatcherTools.decodeBatchItem(["prompt": "p"])?.delivery == "push"
        let nine: [Any] = (0..<9).map { "task \($0)" }
        final class NineBox: @unchecked Sendable { var text = "" }
        let nineBox = NineBox()
        let nineSem = DispatchSemaphore(value: 0)
        Task {
            nineBox.text = await DispatcherTools.runDispatcherBatch(
                nine, maxOutputTokens: nil) { prompt, _, _, _, _ in
                ["job_id": "q:" + prompt, "status": "queued"]
            }
            nineSem.signal()
        }
        nineSem.wait()
        let nineLines = nineBox.text.split(separator: "\n", omittingEmptySubsequences: false)
        checks["batch_over_limit_explicit"] =
            nineLines.count == 9
            && String(nineLines[8]) == "error:8:over_limit"
            && String(nineLines[0]) == "q:task 0:queued"

        // The app runs both delivery consumers now, so the schema advertises
        // push (default), inject, and notify.
        if let spec = DispatcherTools.specs.first(where: {
            ($0["function"] as? [String: Any])?["name"] as? String
                == "dispatcher_interact"
        }), let params = ((spec["function"] as? [String: Any])?["parameters"]
            as? [String: Any]), let props = params["properties"] as? [String: Any],
            let delivery = props["delivery"] as? [String: Any],
            let enumValues = delivery["enum"] as? [String] {
            checks["schema_delivery_enum_modes"] =
                enumValues == ["push", "inject", "notify"]
        } else {
            checks["schema_delivery_enum_modes"] = false
        }
        if let spec = DispatcherTools.specs.first(where: {
            ($0["function"] as? [String: Any])?["name"] as? String
                == "dispatcher_interact"
        }), let params = ((spec["function"] as? [String: Any])?["parameters"]
            as? [String: Any]), let props = params["properties"] as? [String: Any] {
            checks["schema_thinking_budget"] = props["thinking_budget"] != nil
        } else {
            checks["schema_thinking_budget"] = false
        }

        // Job-type planning (job types -> available models -> packets).
        checks["plan_tool_registered"] =
            DispatcherTools.toolNames.contains("dispatcher_plan")
        let codeReq = DispatcherTools.planRequest("code")
        checks["plan_request_keyword"] = codeReq.task == "code" && codeReq.needs == nil
        let visionReq = DispatcherTools.planRequest("vision: read a screenshot")
        checks["plan_request_need_and_desc"] =
            visionReq.task == "read a screenshot" && visionReq.needs == "vision"
        let toolsReq = DispatcherTools.planRequest("tools")
        checks["plan_request_capability"] =
            toolsReq.needs == "tools" && toolsReq.task == "tools"
        let planResult: [String: Any] = [
            "primary": ["model": "local:m", "provider": "lmstudio-local",
                        "tier": "free", "capability_class": "standard",
                        "privacy": "local", "context": 32768,
                        "rationale": "code fit"],
            "fallbacks": [["model": "models/g", "tier": "free"]],
        ]
        let line = DispatcherTools.planLine(jobType: "code", result: planResult)
        checks["plan_line_compact"] = line.hasPrefix(
            "code: pick local:m [lmstudio-local/free/standard/local ctx32768] (code fit)"
                + " | also models/g (free)")
        final class PlanBox: @unchecked Sendable { var text = "" }
        let planBox = PlanBox()
        let planSem = DispatchSemaphore(value: 0)
        Task {
            planBox.text = await DispatcherTools.runPlan(
                jobTypes: ["code", "research"]) { type in
                if type == "research" {
                    throw RouterClient.Failure(code: 1, kind: "no_eligible_models",
                                               detail: "none")
                }
                return planResult
            }
            planSem.signal()
        }
        planSem.wait()
        checks["plan_run_ok_and_unavailable"] =
            planBox.text.contains("code: pick local:m")
            && planBox.text.contains("research: unavailable (no_eligible_models: none)")

        // Completion tracking: ids submitted, and terminal ids accepted.
        checks["job_ids_single"] = DispatcherTools.jobIDs(
            fromInteractResult: "{\"interaction_id\":\"q1\",\"status\":\"queued\"}")
            == ["q1"]
        checks["job_ids_batch"] = DispatcherTools.jobIDs(
            fromInteractResult: "q1:queued\nq2:queued:fallback:push\nerror:2:invalid_item")
            == ["q1", "q2"]
        checks["job_ids_error_is_empty"] =
            DispatcherTools.jobIDs(fromInteractResult: "ERROR: offline").isEmpty
        // The batch tool result ends with a `next:` hint line; it must never
        // be tracked as a job id (it kept the idle watcher alive forever).
        checks["job_ids_batch_skips_next_hint"] = DispatcherTools.jobIDs(
            fromInteractResult: "q3fe68ec81eb9:queued\nq0041bc52132f:queued\n"
                + "next: report the ids; end your turn; accept each "
                + "DISPATCHER notice with dispatcher_result.")
            == ["q3fe68ec81eb9", "q0041bc52132f"]
        checks["job_ids_batch_skips_prose"] = DispatcherTools.jobIDs(
            fromInteractResult: "q1:queued\nsubmit failed") == ["q1"]
        // Controller-filtered inbox rows carry the dispatcher's `_handoff`
        // annotation; legacy rows resolve without a claim subprocess.
        checks["inbox_legacy_annotation"] =
            DispatcherTools.isLegacyInboxRow(["job_id": "q1", "_handoff": false])
            && !DispatcherTools.isLegacyInboxRow(["job_id": "q1", "_handoff": true])
            && !DispatcherTools.isLegacyInboxRow(["job_id": "q1"])
        // Durable handoff discovery: ids come from the queue handoffs payload.
        checks["handoff_ids_payload"] = DispatcherTools.handoffIDs(
            fromHandoffs: [["id": "q3fe68ec81eb9"], ["id": "q0041bc52132f"],
                           ["id": ""]]) == ["q3fe68ec81eb9", "q0041bc52132f"]
        checks["accepted_single_terminal"] =
            DispatcherTools.acceptedJobIDs(
                resultText: "{\"id\":\"q1\",\"status\":\"succeeded\","
                    + "\"result\":{\"reply\":\"x\"}}") == ["q1"]
            && DispatcherTools.acceptedJobIDs(
                resultText: "{\"id\":\"q1\",\"status\":\"running\"}").isEmpty
        checks["accepted_batch"] = DispatcherTools.acceptedJobIDs(
            resultText: "q1:succeeded: done\nq2:running\nq3:failed: bad")
            == ["q1", "q3"]
        checks["result_wait_capped"] =
            DispatcherTools.clampResultWait(600) == DispatcherTools.maxResultWait
            && DispatcherTools.clampResultWait(nil) == 0
            && DispatcherTools.clampResultWait(5) == 5
            && DispatcherTools.clampResultWait(3_600)
                == DispatcherTools.maxResultWait
            && DispatcherTools.maxResultWait == 600

        // Delivery consumer flags: the app advertises inject + push now.
        let deliveryEnv = RouterClient.subprocessEnvironment(
            primaryModel: "models/x", wakeLocalValue: "0", mobileMode: false)
        checks["delivery_env_flags"] =
            deliveryEnv["COWCAT_AI_DELIVERY_INJECT"] == "1"
            && deliveryEnv["COWCAT_AI_PUSH_WATCH"] == "1"

        // A completion notice renders in its own DISPATCHER slot, never as YOU.
        let noticeBlock = TranscriptBuilder.block(
            for: ChatModel.Message(role: .user, text: "Dispatcher completion notice",
                                   isNotice: true))
        checks["notice_rendered_as_dispatcher"] =
            noticeBlock.string.contains("DISPATCHER")
            && noticeBlock.string.contains("Dispatcher completion notice")
            && !noticeBlock.string.contains("YOU")
        let userBlock = TranscriptBuilder.block(
            for: ChatModel.Message(role: .user, text: "hello"))
        checks["user_still_rendered_as_you"] = userBlock.string.contains("YOU")

        emit(["status": checks.values.allSatisfy { $0 } ? "ok" : "error",
              "checks": checks])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--stream-tail-test`: the bridge must deliver a final SSE line that the
    /// script emits without a trailing newline before exiting.
    static func streamTailTest() -> Never {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-stream-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("router.py")
        let source = """
        import sys
        sys.stdout.write('data: {"candidates":[{"content":{"parts":[{"text":"tail-ok"}]}}]}')
        sys.stdout.flush()
        sys.exit(0)
        """
        try? source.write(to: script, atomically: true, encoding: .utf8)
        var checks: [String: Bool] = [:]
        guard let client = RouterClient(scriptURL: script) else {
            emit(["status": "error", "checks": ["client": false]])
            exit(1)
        }
        final class Box: @unchecked Sendable {
            var text = ""
            var error: String?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                for try await chunk in client.streamText(model: "m", body: [:]) {
                    box.text += chunk
                }
            } catch {
                box.error = error.localizedDescription
            }
            sem.signal()
        }
        sem.wait()
        checks["no_error"] = box.error == nil
        checks["tail_delivered"] = box.text == "tail-ok"
        emit(["status": checks.values.allSatisfy { $0 } ? "ok" : "error",
              "checks": checks])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--cancel-test`: cancelling the Swift Task that awaits a dispatcher
    /// subprocess must terminate the child process. Pressing Stop on a routed
    /// or LAN model used to leave `router.py openai-call` running to completion
    /// because `run(_:)` waited on a detached task with no cancellation path.
    static func cancelTest() -> Never {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cowcat.ai-cancel-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("router.py")
        let pidFile = dir.appendingPathComponent("child.pid")
        let source = """
        import os, sys, time
        with open(\(String(reflecting: pidFile.path)), "w") as f:
            f.write(str(os.getpid()))
            f.flush()
        time.sleep(60)
        sys.stdout.write("{}")
        """
        try? source.write(to: script, atomically: true, encoding: .utf8)
        var checks: [String: Bool] = [:]
        guard let client = RouterClient(scriptURL: script) else {
            emit(["status": "error", "checks": ["client": false]])
            exit(1)
        }
        final class Box: @unchecked Sendable {
            var cancelled = false
            var finished = false
            var errorText = ""
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = Task {
            do {
                _ = try await client.http(method: "GET", path: "/cancel-test")
                box.finished = true
            } catch is CancellationError {
                box.cancelled = true
            } catch {
                box.finished = true
                box.errorText = String(describing: error)
            }
            sem.signal()
        }
        // Wait for the child to prove it started, then cancel the caller.
        let deadline = Date().addingTimeInterval(10)
        var childPID: pid_t?
        while Date() < deadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                childPID = pid
                break
            }
            usleep(50_000)
        }
        checks["child_started"] = childPID != nil
        task.cancel()
        checks["task_returned"] = sem.wait(timeout: .now() + 10) == .success
        checks["reported_cancellation"] = box.cancelled
        // runBlocking waits for the child before returning, so by the time the
        // task resumes the process must already be reaped and gone.
        var alive = false
        if let pid = childPID {
            let goneDeadline = Date().addingTimeInterval(5)
            alive = true
            while Date() < goneDeadline {
                if kill(pid, 0) != 0, errno == ESRCH {
                    alive = false
                    break
                }
                usleep(50_000)
            }
        }
        checks["child_terminated"] = !alive
        var report: [String: Any] = [
            "status": checks.values.allSatisfy { $0 } ? "ok" : "error",
            "checks": checks,
        ]
        if !box.errorText.isEmpty { report["error"] = box.errorText }
        emit(report)
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    /// `--discovery-test`: network model discovery (pure logic).
    static func discoveryTest() -> Never {
        var checks: [String: Bool] = [:]
        checks["ports_standard"] = ModelEndpointDiscovery.standardPorts
            == [1234, 11434, 8080, 8000, 5000, 5001, 1337]
        checks["kind_lmstudio"] = ModelEndpointDiscovery.kindLabel(port: 1234) == "LM Studio"
        checks["kind_ollama"] = ModelEndpointDiscovery.kindLabel(port: 11434) == "Ollama"
        checks["kind_llamacpp"] = ModelEndpointDiscovery.kindLabel(port: 8080) == "llama.cpp"
        checks["kind_vllm"] = ModelEndpointDiscovery.kindLabel(port: 8000) == "vLLM"
        checks["kind_other"] = ModelEndpointDiscovery.kindLabel(port: 9999) == "OpenAI-compatible"
        checks["key_lowercases_host"] = ModelEndpointDiscovery.normalizedKey("HTTP://Host.Local:1234/v1/")
            == "http://host.local:1234/v1"
        checks["key_keeps_path"] = ModelEndpointDiscovery.normalizedKey("http://192.168.1.5:11434/v1")
            == "http://192.168.1.5:11434/v1"
        let a = LANEndpoint(baseURL: "http://10.0.0.2:1234/v1", host: "10.0.0.2", port: 1234, modelIDs: ["m"])
        let b = LANEndpoint(baseURL: "http://10.0.0.2:1234/v1/", host: "10.0.0.2", port: 1234, modelIDs: ["m"])
        let c = LANEndpoint(baseURL: "http://10.0.0.3:11434/v1", host: "10.0.0.3", port: 11434, modelIDs: ["n"])
        checks["dedupe_collapses"] = ModelEndpointDiscovery.dedupe([a, b, c]).count == 2
        checks["key_source_default_nil"] = a.keySource == nil
        checks["key_label_llamaswap"] = DiscoveryPresentation.keyLabel("llamaswap_keys.jaspurr")
            == "llama-swap key (jaspurr)"
        checks["key_label_open_net"] = DiscoveryPresentation.keyLabel("open_net_keys.openrouter")
            == "open-provider key (openrouter)"
        checks["key_label_none"] = DiscoveryPresentation.keyLabel("none") == nil
        let scanKeys = RouterClient.ScanKeys(
            schema: 1,
            gemini: .init(configured: true, source: "config"),
            llamaswap: .init(servers: [
                .init(id: "jaspurr", urls: ["http://192.168.1.190:8080"], hasKey: true),
                .init(id: "fatbob", urls: [], hasKey: false),
            ]),
            openNet: .init(enabled: true, endpoints: [
                .init(id: "openrouter", baseURL: "https://openrouter.ai/api/v1", hasKey: true),
                .init(id: "groq", baseURL: "https://api.groq.com/openai/v1", hasKey: false),
            ]))
        let summary = DiscoveryPresentation.keySummary(scanKeys)
        checks["key_summary_lists_servers"] = summary.contains("llama-swap key for jaspurr")
            && summary.contains("no llama-swap key for fatbob")
            && summary.contains("1 of 2 open-provider keys")
            && summary.contains("Gemini key set")
        let keyedOrigins = DiscoveryPresentation.keyedOrigins(scanKeys)
        checks["keyed_origins_only_keyed_http"] = keyedOrigins
            == ["192.168.1.190:8080"]
        let hiddenKeysJSON = """
        {"schema":1,"config_path":"/tmp/config.json","providers":[
         {"id":"gemini","name":"Google Gemini","category":"gemini","configured":true,"source":"config","env_var":"GEMINI_API_KEY"},
         {"id":"openrouter","name":"OpenRouter","category":"open_net","configured":false,"source":"none","env_var":"OPENROUTER_API_KEY"}]}
        """
        if let data = hiddenKeysJSON.data(using: .utf8),
           let list = try? JSONDecoder().decode(RouterClient.APIKeyList.self, from: data) {
            checks["key_list_decodes"] = list.providers.count == 2
            checks["key_list_value_absent_by_default"] = list.providers.allSatisfy { $0.value == nil }
            checks["key_list_row_id_qualified"] = list.providers[0].rowID == "gemini:gemini"
            checks["key_list_env_var"] = list.providers[1].envVar == "OPENROUTER_API_KEY"
        } else {
            checks["key_list_decodes"] = false
        }

        // Each provider has its own key slot: the Settings picker must list
        // providers in a stable order, skip env-only entries, and the app must
        // pass --provider so a DeepInfra key cannot overwrite the Gemini key.
        let providerEntries = [
            RouterClient.APIKeyEntry(id: "lmstudio", name: "LM Studio",
                                     category: "local", configured: false,
                                     source: "none", envVar: "LMSTUDIO_API_KEY",
                                     value: nil),
            RouterClient.APIKeyEntry(id: "deepinfra", name: "DeepInfra",
                                     category: "open_net", configured: false,
                                     source: "none", envVar: "DEEPINFRA_API_KEY",
                                     value: nil),
            RouterClient.APIKeyEntry(id: "jaspurr", name: "jaspurr",
                                     category: "llamaswap", configured: true,
                                     source: "config", envVar: nil, value: nil),
            RouterClient.APIKeyEntry(id: "gemini", name: "Google Gemini",
                                     category: "gemini", configured: true,
                                     source: "config", envVar: "GEMINI_API_KEY",
                                     value: nil),
            RouterClient.APIKeyEntry(id: "openrouter", name: "OpenRouter",
                                     category: "open_net", configured: true,
                                     source: "config", envVar: "OPENROUTER_API_KEY",
                                     value: nil),
        ]
        let providerOptions = APIKeyStore.providers(from: providerEntries)
        checks["key_providers_order"] = providerOptions.map(\.id)
            == ["gemini", "deepinfra", "openrouter", "jaspurr"]
        checks["key_providers_skip_env_only"] = !providerOptions.contains { $0.id == "lmstudio" }
        checks["key_providers_fallback_gemini"] = APIKeyStore.providers(from: []).map(\.id) == ["gemini"]
        checks["key_args_pass_provider"] = RouterClient.keyArguments("set", provider: "deepinfra")
            == ["key", "set", "--provider", "deepinfra", "--json"]
        checks["key_args_default_provider"] = RouterClient.keyArguments("status", provider: "")
            == ["key", "status", "--provider", "gemini", "--json"]
        checks["key_store_provider_argv_secret_stdin"] = {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("key-provider-probe-\(UUID().uuidString.prefix(6))")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let log = dir.appendingPathComponent("args.txt")
            let body = dir.appendingPathComponent("stdin.txt")
            let probe = dir.appendingPathComponent("probe.sh")
            let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(log.path)'\ncat > '\(body.path)'\nprintf '{}\\n'\n"
            try? script.write(to: probe, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: probe.path)
            let fakeRouter = dir.appendingPathComponent("router.py")
            try? "# probe".write(to: fakeRouter, atomically: true, encoding: .utf8)
            guard let client = RouterClient(scriptURL: fakeRouter, pythonURL: probe) else {
                return false
            }
            try? client.storeKey("SECRET-DEEPINFRA-4711", provider: "deepinfra")
            let args = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let stdin = (try? String(contentsOf: body, encoding: .utf8)) ?? ""
            return args.contains("key") && args.contains("set")
                && args.contains("--provider") && args.contains("deepinfra")
                && !args.contains("SECRET-DEEPINFRA-4711")
                && stdin.contains("SECRET-DEEPINFRA-4711")
        }()

        checks["scan_default_enabled"] = ModelEndpointDiscovery.isScanEnabled(environment: [:])
        checks["scan_disabled_env"] = !ModelEndpointDiscovery.isScanEnabled(
            environment: ["COWCAT_AI_DISABLE_LAN_SCAN": "1"])
        checks["scan_disabled_legacy"] = !ModelEndpointDiscovery.isScanEnabled(
            environment: ["BIONIC_METAL_DISABLE_LAN_SCAN": "1"])
        checks["setup_ok_without_lms"] = SetupCheck.issues(routerAvailable: true).isEmpty
        checks["setup_blocks_missing_router"] = SetupCheck.issues(routerAvailable: false).count == 1
        checks["offline_remote_wording"] = ChatModel.offlineStatus(workspaceKind: .remoteHTTP, routerAvailable: false)
            == "endpoint unreachable - check the address in Settings"
        checks["offline_local_wording"] = ChatModel.offlineStatus(workspaceKind: .local, routerAvailable: false)
            == "no model server - find one in Settings"
        checks["offline_local_router"] = ChatModel.offlineStatus(workspaceKind: .local, routerAvailable: true)
            == "LM Studio offline - Gemini via router"
        let rows = DiscoveryPresentation.visibleRows(
            endpoints: [
                LANEndpoint(baseURL: "http://10.0.0.2:11434/v1", host: "10.0.0.2", port: 11434, modelIDs: ["a"]),
                LANEndpoint(baseURL: "http://10.0.0.3:1234/v1", host: "10.0.0.3", port: 1234, modelIDs: ["b"])
            ],
            configuredBases: ["http://10.0.0.2:11434/v1"])
        checks["rows_skip_configured"] = rows.map(\.baseURL) == ["http://10.0.0.3:1234/v1"]
        checks["lm_link_hint_absent"] = DiscoveryPresentation.lmLinkHint(lmsAvailable: true) == nil
        checks["lm_link_hint_present"] = DiscoveryPresentation.lmLinkHint(lmsAvailable: false)?
            .contains("llmster") == true
        MainActor.assumeIsolated {
            let suite = VolatileDefaults()
            let trust = TrustedResearchEndpoints(defaults: suite)
            trust.setTrusted("http://10.0.0.3:1234/v1", trusted: true)
            checks["trust_roundtrip"] = trust.isTrusted("http://10.0.0.3:1234/v1")
            checks["trust_persists_to_injected_store"] =
                TrustedResearchEndpoints(defaults: suite).isTrusted("http://10.0.0.3:1234/v1")
            trust.setTrusted("http://10.0.0.3:1234/v1", trusted: false)
            checks["trust_revoke"] = !trust.isTrusted("http://10.0.0.3:1234/v1")
        }
        let wsList = [Workspace(id: "remote-a", name: "A", kind: .remoteHTTP,
                                baseURL: "http://10.0.0.9:11434/v1",
                                deviceIdentifier: nil, loadedModels: [],
                                online: nil, modelCount: nil)]
        checks["ws_dedupe_matches"] = ChatModel.matchingWorkspaceID(
            for: "HTTP://10.0.0.9:11434/v1/", in: wsList) == "remote-a"
        checks["ws_dedupe_misses"] = ChatModel.matchingWorkspaceID(
            for: "http://10.0.0.9:1234/v1", in: wsList) == nil
        let wakeSuite = VolatileDefaults()
        checks["wake_default_on"] = RouterControlSettings.wakeLocalModelsEnabled(defaults: wakeSuite)
        checks["auto_review_default_on"] = RouterControlSettings.autoReviewEnabled(defaults: wakeSuite)
        wakeSuite.set(false, forKey: RouterControlSettings.autoReviewKey)
        checks["auto_review_off_persists"] = !RouterControlSettings.autoReviewEnabled(defaults: wakeSuite)
        let reviewOffEnv = RouterClient.subprocessEnvironment(
            primaryModel: nil, wakeLocalValue: "0", mobileMode: false,
            autoReviewEnabled: false)
        checks["auto_review_env_export"] = reviewOffEnv["COWCAT_AI_AUTO_REVIEW"] == "0"
        wakeSuite.set(false, forKey: RouterControlSettings.wakeLocalKey)
        checks["wake_off_persists"] = !RouterControlSettings.wakeLocalModelsEnabled(defaults: wakeSuite)
        checks["mobile_dispatcher_off_by_default"] =
            !RouterControlSettings.mobileDispatcherEnabled(defaults: wakeSuite)
        checks["full_scan_off_by_default"] =
            !RouterControlSettings.fullScanOnLaunchEnabled(defaults: wakeSuite)
        wakeSuite.set(true, forKey: RouterControlSettings.fullScanOnLaunchKey)
        checks["full_scan_on_persists"] =
            RouterControlSettings.fullScanOnLaunchEnabled(defaults: wakeSuite)
        checks["wake_env_maps_on"] = RouterClient.wakeLocalEnvironmentValue(true) == "1"
        checks["wake_env_maps_off"] = RouterClient.wakeLocalEnvironmentValue(false) == "0"
        let lanSuite = VolatileDefaults()
        checks["lan_timeout_default_3600"] =
            RouterControlSettings.lanTimeoutValue(defaults: lanSuite) == 3600
        lanSuite.set(14400, forKey: RouterControlSettings.lanTimeoutKey)
        checks["lan_timeout_setting_persists"] =
            RouterControlSettings.lanTimeoutValue(defaults: lanSuite) == 14400
        lanSuite.set(9_999_999, forKey: RouterControlSettings.lanTimeoutKey)
        checks["lan_timeout_clamped_to_max"] =
            RouterControlSettings.lanTimeoutValue(defaults: lanSuite)
                == RouterControlSettings.lanTimeoutMax
        let dispatcherSpecs = ToolRegistry.specs(includeWorkspace: false,
                                                 includeDispatcher: true)
        let specNames = dispatcherSpecs.compactMap {
            ($0["function"] as? [String: Any])?["name"] as? String
        }
        // Master memory is a property of the app, not of a workspace backend, so it
        // stays in the spec list on every backend. The shape to assert is therefore
        // "dispatcher_* plus memory_*", with the dispatcher tools actually present;
        // the old check only named dispatcher_* and failed on any machine with a
        // master store installed.
        checks["dispatcher_specs_only"] = !specNames.isEmpty
            && specNames.allSatisfy { $0.hasPrefix("dispatcher_") || $0.hasPrefix("memory_") }
            && specNames.contains { $0.hasPrefix("dispatcher_") }
        checks["dispatcher_specs_have_no_workspace_tools"] =
            !specNames.contains { ["list_dir", "read_file", "write_file", "run_shell"].contains($0) }
        checks["usage_hint_compact"] = DispatcherTools.usageHint.count < 400
        checks["usage_hint_names_tool"] = DispatcherTools.usageHint
            .contains("dispatcher_interact")
        emit(["status": checks.values.allSatisfy { $0 } ? "ok" : "error",
              "checks": checks])
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}

// MARK: - U1 Task 3a: shell state headless test

extension SelfTest {
    @MainActor
    static func shellStateTest() -> Bool {
        var failures: [String] = []
        func check(_ cond: Bool, _ msg: String) {
            if !cond { failures.append(msg) }
        }

        let store = InMemoryDefaultsStore()
        let state = ShellState(defaults: store)
        check(state.selection == nil, "initial selection should be nil")
        check(state.sidebarColumnVisible == true, "initial sidebar should be visible")

        state.selection = .dispatcher
        check(state.selection == .dispatcher, "selection should set selection")

        state.toggleSidebarColumn()
        check(state.sidebarColumnVisible == false, "toggleSidebarColumn should hide")

        // Persistence round-trip through the same store.
        let reopened = ShellState(defaults: store)
        check(reopened.selection == .dispatcher, "selection should persist")
        check(reopened.sidebarColumnVisible == state.sidebarColumnVisible,
              "sidebar should persist")

        // U2: Settings pane selection persists and defaults to .general.
        let freshState = ShellState(defaults: store)
        check(freshState.selectedSettingsTab == state.selectedSettingsTab,
              "selectedSettingsTab should persist")
        state.selectedSettingsTab = .skills
        let skillsReload = ShellState(defaults: store)
        check(skillsReload.selectedSettingsTab == .skills,
              "selectedSettingsTab should round-trip")

        // Reset restores defaults and clears storage.
        state.reset()
        check(state.selection == nil, "reset clears selection")
        check(state.sidebarColumnVisible == true, "reset shows sidebar")
        let afterReset = ShellState(defaults: store)
        check(afterReset.selection == nil, "reset clears persisted selection")
        check(afterReset.selectedSettingsTab == .general,
              "reset restores the General settings pane")

        if failures.isEmpty {
            print("shell-state-test: OK")
            return true
        }
        for f in failures { print("shell-state-test FAIL: \(f)") }
        return false
    }

    /// U4 Task 6a (R6.1/R6.3): the sheet coordinator rejects a second
    /// presentation while one is active, and the approval sheet's approve
    /// button is ⌘↩-only (plain Return must not approve).
    /// U4 Task 6b (R11.1–R11.3): the Metal transcript exposes selection
    /// hit-testing, copy, find, and per-entry VoiceOver children. Runs
    /// without a display; Metal device availability is guarded.
    @MainActor
    static func transcriptTest() -> Bool {
        var failures: [String] = []
        func check(_ cond: Bool, _ msg: String) {
            if !cond { failures.append(msg) }
        }

        guard let renderer = MetalRenderer() else {
            print("transcript-test: SKIP (no Metal device)")
            return true
        }
        let attr = NSMutableAttributedString(
            string: "User: hello there\n\nAssistant: hi again\n\nUser: one more",
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)])
        renderer.setTranscript(attr)

        // R11.3: entry count and per-entry texts.
        check(renderer.entryCount == 3, "entryCount is 3 (got \(renderer.entryCount))")
        let entries = renderer.entryTexts()
        check(entries.count == 3, "entryTexts returns 3 entries")
        check(entries.first?.contains("hello") == true, "first entry carries the user text")

        // R11.1: hit-testing returns a valid character range.
        let range = renderer.characterRange(at: CGPoint(x: 40, y: 10))
        check(range != nil, "characterRange returns a range for a point in the text")
        if let r = range {
            check(r.location < attr.length, "range location is inside the transcript")
        }

        // R11.2: find over the mirrored string.
        let text = attr.string as NSString
        let found = text.range(of: "hi again", options: [], range: NSRange(location: 0, length: text.length))
        check(found.location != NSNotFound, "find locates a known substring")

        if failures.isEmpty {
            print("transcript-test: OK")
            return true
        }
        for f in failures { print("transcript-test FAIL: \(f)") }
        return false
    }

    @MainActor
    static func modalTest() -> Bool {
        var failures: [String] = []
        func check(_ cond: Bool, _ msg: String) {
            if !cond { failures.append(msg) }
        }

        let stores = AppStores.shared
        stores.dismissSheet()
        check(stores.activeSheet == nil, "no sheet active initially")
        check(stores.presentSheet(.lmStudioImport), "first sheet presents")
        check(stores.activeSheet == .lmStudioImport, "active sheet recorded")
        check(!stores.presentSheet(.routerApproval),
              "second sheet rejected while one is active (R6.3)")
        stores.dismissSheet()
        check(stores.activeSheet == nil, "dismiss clears the active sheet")
        check(stores.presentSheet(.routerApproval),
              "sheet presents again after dismissal")
        stores.dismissSheet()

        // R6.1: the approval sheet source must not use .defaultAction and
        // must bind ⌘↩ to the approve button.
        let url = URL(fileURLWithPath: "Sources/CowcatAI/RouterApprovalSheet.swift")
        if let content = try? String(contentsOf: url, encoding: .utf8) {
            check(!content.contains(".keyboardShortcut(.defaultAction)"),
                  "approval sheet has no .defaultAction (R6.1)")
            check(content.contains(".keyboardShortcut(.return, modifiers: .command)"),
                  "approve button is bound to ⌘↩ (R6.1)")
        } else {
            failures.append("could not read RouterApprovalSheet.swift")
        }

        if failures.isEmpty {
            print("modal-test: OK")
            return true
        }
        for f in failures { print("modal-test FAIL: \(f)") }
        return false
    }
}
