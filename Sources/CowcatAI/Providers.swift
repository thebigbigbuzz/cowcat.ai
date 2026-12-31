import Foundation

enum Provider: String, Codable {
    case lmstudio   // local + LM Link remote models, served by LM Studio's API
    case gemini     // cloud (Gemini API, free-tier models)
    case copilot    // cloud (GitHub Copilot API via the gh CLI login)
}

struct AppModel: Identifiable, Hashable {
    let id: String          // provider-qualified: "lmstudio:<model>" | "gemini:<model>" | "copilot:<model>"
    let provider: Provider
    let name: String        // raw provider model id
    let label: String
    var origin: ModelOrigin = .unknown
    var contextLength: Int? = nil
    /// Provider-published reply ceiling when the catalog carries one (Copilot
    /// `/models` does). Used to reserve enough room for the answer inside the
    /// model's context window.
    var maxOutputTokens: Int? = nil
    /// Provider API model key when it differs from `name` (dispatcher registry
    /// rows keep a path-qualified id but LM Studio serves the short key).
    var apiModel: String? = nil
    /// GitHub Copilot row whose catalog entry lists only the Responses API
    /// (`/responses`, no `/chat/completions`). Calls must use streamResponses.
    var copilotResponsesOnly: Bool = false
    /// Provider-published tool-calling capability. nil means "not reported"
    /// (keep tools enabled); false means the provider says this model cannot
    /// call tools, so offering tool specs would only waste tokens.
    var supportsTools: Bool? = nil
    /// Provider-published `reasoning_effort` capability (Copilot `/models`
    /// carries it). nil means "not reported" and falls back to the shared
    /// provider contract; false means the model rejects `reasoning_effort`
    /// with a 400, so the field is never attached.
    var supportsReasoningEffort: Bool? = nil

    var isCloud: Bool { provider == .gemini || provider == .copilot }
    /// LM Studio-hosted cloud models surfaced by the local server (`cloud:`
    /// ids). Kept distinct from Gemini so the picker can group them honestly.
    var isLMStudioCloud: Bool { provider == .lmstudio && name.hasPrefix("cloud:") }
    /// Strict on-device model for Sensitive mode: LM Studio on This Mac only.
    var isOnDevice: Bool { SensitiveModePolicy.isOnDevice(self) }

    init(id: String, provider: Provider, name: String, label: String,
         origin: ModelOrigin = .unknown, contextLength: Int? = nil,
         maxOutputTokens: Int? = nil, apiModel: String? = nil,
         copilotResponsesOnly: Bool = false,
         supportsTools: Bool? = nil,
         supportsReasoningEffort: Bool? = nil) {
        self.id = id
        self.provider = provider
        self.name = name
        self.label = label
        self.origin = origin
        self.contextLength = contextLength
        self.maxOutputTokens = maxOutputTokens
        self.apiModel = apiModel
        self.copilotResponsesOnly = copilotResponsesOnly
        self.supportsTools = supportsTools
        self.supportsReasoningEffort = supportsReasoningEffort
    }

    static func lmStudio(name: String, origin: ModelOrigin,
                         contextLength: Int? = nil) -> AppModel {
        // The picker groups LM Studio rows under a section header that already
        // names the origin, so a per-row marker character would be unneeded
        // text. `origin.label` alone ("This Mac", "LM Link - <device>", …) is
        // enough to tell rows apart inside the mixed local section. The model
        // name itself is cleaned but keeps its quant/variant detail.
        let label = "\(origin.label) - \(ModelName.descriptive(name))"
        return AppModel(id: qualify(provider: .lmstudio, name: name),
                        provider: .lmstudio, name: name, label: label,
                        origin: origin, contextLength: contextLength)
    }

    /// An open-network model surfaced by the router (`open:<endpoint>:<name>`).
    /// It is not served here — chat routes it back through the dispatcher — so
    /// the label clearly marks where it lives, and `id.hasPrefix("open:")` is the
    /// marker the picker group and send path use.
    static func openNetwork(id: String, endpoint: String, name: String,
                            contextLength: Int? = nil,
                            maxOutputTokens: Int? = nil,
                            supportsTools: Bool? = nil) -> AppModel {
        // Friendly agent-bar label ("Hugging Face · model"); the router id on
        // `id` remains the raw `open:<endpoint>:<model>` value.
        let provider = endpoint.lowercased() == "huggingface"
            ? "Hugging Face" : ModelClass.named(endpoint).title
        return AppModel(id: id, provider: .lmstudio, name: name,
                        label: "\(provider) · \(ModelName.descriptive(name, includeOwner: true))",
                        origin: .remoteEndpoint(name: endpoint),
                        contextLength: contextLength,
                        maxOutputTokens: maxOutputTokens,
                        supportsTools: supportsTools)
    }

    /// A Local/LAN model discovered through the dispatcher's catalog rather
    /// than this endpoint's `/v1/models`. `llamaswap:` and `open:` ids need the
    /// dispatcher's `openai-call`; a `local:` model installed on This Mac is
    /// served by the local OpenAI endpoint and streams through the workspace
    /// client instead (see `routesViaDispatcher`).
    static func routed(id: String, displayName: String, origin: ModelOrigin,
                       contextLength: Int? = nil,
                       apiModel: String? = nil) -> AppModel {
        let label = "\(origin.label) - \(ModelName.descriptive(displayName))"
        return AppModel(id: id, provider: .lmstudio, name: displayName,
                        label: label, origin: origin, contextLength: contextLength,
                        apiModel: apiModel)
    }

    /// True when the model must be executed by the dispatcher's `openai-call`:
    /// hosted open-network providers, llama-swap servers, and LM Studio models
    /// that live on another device (LM Link). A `local:` model installed on
    /// This Mac is already served by the local OpenAI endpoint, so it streams
    /// through the workspace client instead of spawning a dispatcher call.
    ///
    /// Callers that know the picker entry pass its `origin`; when the origin is
    /// unknown a `local:` id is routed through the dispatcher (fail safe), and
    /// `localBase` decides for the ambiguous case: only a loopback workspace
    /// client can reach This Mac's LM Studio directly.
    static func routesViaDispatcher(_ name: String,
                                    origin: ModelOrigin? = nil,
                                    localBase: URL? = nil) -> Bool {
        if name.hasPrefix("open:") || name.hasPrefix("llamaswap:") {
            return true
        }
        guard name.hasPrefix("local:") else { return false }
        if let origin {
            if case .lmLink = origin { return true }
            if origin != .local { return true }
        } else if RoutedCatalog.splitLocalID(name).device != nil {
            return true
        }
        return !SensitiveModePolicy.isLoopback(localBase)
    }

    /// LM Studio model key to send to the local OpenAI endpoint for a routed
    /// `local:` id (`local:<path>` -> `<path>`; an LM Link model is never sent
    /// here because it keeps the dispatcher route).
    static func localAPIModel(_ id: String) -> String {
        RoutedCatalog.splitLocalID(id).path
    }

    /// Clean display name for a Gemini model. Every Gemini name shares the same
    /// "gemini-" family prefix, and the surrounding UI already carries a
    /// "Gemini" heading, so the repeated prefix (and any "models/" path
    /// decoration) is unneeded text. Non-`gemini-` names are returned intact.
    static func geminiDisplayName(_ raw: String) -> String {
        ModelName.descriptive(raw.replacingOccurrences(of: "models/", with: ""))
    }

    static func parse(_ id: String) -> (Provider, String) {
        if id.hasPrefix("gemini:") { return (.gemini, String(id.dropFirst(7))) }
        if id.hasPrefix("copilot:") { return (.copilot, String(id.dropFirst(8))) }
        if id.hasPrefix("lmstudio:") { return (.lmstudio, String(id.dropFirst(9))) }
        return (.lmstudio, id)   // legacy stored ids without a prefix
    }

    static func qualify(provider: Provider, name: String) -> String {
        provider.rawValue + ":" + name
    }
}

/// Short display names for models: no file paths, no dashes, no quantization
/// noise, and the same 20-character budget as chat titles. The raw id is never
/// changed — this is for the capsule and compact status rows; dropdown rows use
/// `descriptive` so nothing that distinguishes two models is dropped.
enum ModelName {
    static let limit = ChatTitle.limit

    private static let brandList: [(key: String, display: String)] = [
        ("qwen", "Qwen"), ("gemma", "Gemma"), ("llama", "Llama"),
        ("mistral", "Mistral"), ("mixtral", "Mixtral"),
        ("deepseek", "DeepSeek"), ("phi", "Phi"), ("glm", "GLM"),
        ("kimi", "Kimi"), ("minimax", "MiniMax"), ("nemotron", "Nemotron"),
        ("smollm", "SmolLM"), ("gpt", "GPT"), ("claude", "Claude"),
        ("grok", "Grok"), ("command", "Command"), ("yi", "Yi"),
        ("falcon", "Falcon"), ("granite", "Granite"), ("hermes", "Hermes"),
        ("dolphin", "Dolphin"), ("openchat", "OpenChat"), ("solar", "SOLAR"),
        ("embeddinggemma", "EmbeddingGemma"),
    ].sorted { $0.key.count > $1.key.count }

    private static let words: [String: String] = [
        "coder": "Coder", "code": "Code", "vl": "VL", "vision": "Vision",
        "reasoning": "Reasoning", "abliterated": "Abliterated",
        "multilingual": "Multilingual", "embedding": "Embedding",
        "flash": "Flash", "pro": "Pro", "mini": "Mini", "max": "Max",
        "turbo": "Turbo", "nano": "Nano", "large": "Large",
        "small": "Small",
    ]

    private static let drop: Set<String> = [
        "gguf", "mlx", "instruct", "it", "ud", "qat", "fp16", "bf16",
        "fp8", "chat", "base", "preview", "latest", "exp", "safetensors",
        "bin", "k", "m", "s", "of",
    ]

    /// Clean one raw model id/name into a short display name.
    /// `Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf` -> `Qwen 4 35b`.
    static func display(_ raw: String) -> String {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return "Model" }
        var name = base.replacingOccurrences(of: "models/", with: "")
        if name.lowercased().hasPrefix("gemini-") {
            name = String(name.dropFirst("gemini-".count))
        }
        let parts = tokens(name)
        guard !parts.isEmpty else { return "Model" }

        var brand = ""
        var version = ""
        var start = 0
        // Prefer a known brand token anywhere in the path (owners such as
        // `unsloth` or `lmstudio-community` sit before it and are noise).
        for (index, part) in parts.enumerated() {
            if let match = splitBrand(part) {
                brand = match.display
                version = match.rest
                start = index + 1
                break
            }
        }
        if brand.isEmpty {
            if let first = parts.first, let v = versionToken(first) {
                // Version-first name (Gemini "3.5-flash" after the family word
                // is dropped): keep the version and let the next word be the
                // detail.
                version = v
                start = 1
            } else {
                // Unknown family: the first word with letters is the brand.
                start = 0
                while start < parts.count {
                    let lower = parts[start].lowercased()
                    if lower.rangeOfCharacter(from: .letters) != nil,
                       !drop.contains(lower), !isNoise(lower) {
                        brand = titleCase(lower)
                        start += 1
                        break
                    }
                    start += 1
                }
            }
        }
        if version.isEmpty, start < parts.count,
           let v = versionToken(parts[start]) {
            version = v
            start += 1
        }

        var size = ""
        var detail = ""
        var extras: [String] = []
        for token in parts[start...] {
            let lower = token.lowercased()
            if lower.isEmpty || drop.contains(lower) || isNoise(lower) { continue }
            if size.isEmpty, let s = sizeToken(lower) { size = s; continue }
            if detail.isEmpty, let word = words[lower] { detail = word; continue }
            if lower.rangeOfCharacter(from: .letters) != nil,
               lower.count <= 12, extras.count < 2 {
                extras.append(titleCase(lower))
            }
        }
        if detail.isEmpty { detail = extras.first ?? "" }

        let full = join([brand, version, detail, size])
        let withoutDetail = join([brand, version, size])
        let compact = join([brand, size])
        for candidate in [full, withoutDetail, compact,
                          join([brand, version]), brand] where !candidate.isEmpty {
            if candidate.count <= limit { return candidate }
        }
        // Nothing fit (a very long family name): use the shared title cap.
        return ChatTitle.short(full.isEmpty ? titleCase(name) : full)
    }

    private static func tokens(_ name: String) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(name)
        for (index, ch) in chars.enumerated() {
            if ch == "." {
                let prevDigit = index > 0 && chars[index - 1].isNumber
                let nextDigit = index + 1 < chars.count && chars[index + 1].isNumber
                if prevDigit && nextDigit { current.append(ch); continue }
                if !current.isEmpty { out.append(current); current = "" }
                continue
            }
            let separator = ch == "-" || ch == "_" || ch == "/" || ch == "\\"
                || ch.isWhitespace
            if separator {
                if !current.isEmpty { out.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    private static func splitBrand(_ token: String)
        -> (display: String, rest: String)? {
        let lower = token.lowercased()
        for item in brandList where lower.hasPrefix(item.key) {
            let rest = String(lower.dropFirst(item.key.count))
            if rest.isEmpty || rest.allSatisfy({ $0.isNumber || $0 == "." }) {
                return (item.display, rest)
            }
        }
        return nil
    }

    private static func versionToken(_ token: String) -> String? {
        let lower = token.lowercased()
        let halves = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard !halves.isEmpty, halves.count <= 2,
              let whole = halves.first, !whole.isEmpty, whole.count <= 2,
              whole.allSatisfy({ $0.isNumber }) else { return nil }
        if halves.count == 2, !halves[1].allSatisfy({ $0.isNumber }) {
            return nil
        }
        return lower
    }

    private static func sizeToken(_ token: String) -> String? {
        let lower = token.lowercased()
        guard lower.count >= 2, let unit = lower.last, "bmk".contains(unit) else {
            return nil
        }
        let number = String(lower.dropLast())
        guard !number.isEmpty,
              number.allSatisfy({ $0.isNumber || $0 == "." }),
              number.contains(where: { $0.isNumber }) else { return nil }
        return number + String(unit)
    }

    private static func isNoise(_ token: String) -> Bool {
        let lower = token.lowercased()
        if lower.allSatisfy({ $0.isNumber }) { return lower.count > 2 }
        // Quantization: q4, q4k, q8_0 (already split), ...
        if lower.hasPrefix("q"), lower.count >= 2,
           lower.dropFirst().first?.isNumber == true { return true }
        // MoE active-parameter suffix: a3b, a4b.
        if lower.count >= 3, lower.first == "a", lower.last == "b",
           lower.dropFirst().dropLast().allSatisfy({ $0.isNumber }) { return true }
        // 4bit / 8bit.
        if lower.hasSuffix("bit"),
           lower.dropLast(3).allSatisfy({ $0.isNumber }) { return true }
        return false
    }

    private static func titleCase(_ token: String) -> String {
        guard let first = token.first else { return token }
        return String(first).uppercased() + token.dropFirst().lowercased()
    }

    private static func join(_ pieces: [String]) -> String {
        pieces.filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: - Descriptive names (dropdown rows, capsules, tooltips)

    /// Long-form display name for a model id. Unlike `display`, nothing that
    /// distinguishes two rows is dropped: version, variant (Lite/Pro/Next),
    /// size, quantization, dates and `:free`/`:batch`/`:tee` tags all survive,
    /// and an open-network publisher is kept unless the model name already
    /// carries it. Long names are never squeezed to the 20-character chat-title
    /// budget; menus can grow to fit them.
    static func descriptive(_ raw: String, includeOwner: Bool = false) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "Model" }
        if text.hasPrefix("cloud:") { text = String(text.dropFirst("cloud:".count)) }
        if text.hasPrefix("models/") { text = String(text.dropFirst("models/".count)) }
        text = text.replacingOccurrences(of: "models/", with: "")

        // Routing variants (`:free`, `:batch`, `:tee`) stay visible.
        var tag = ""
        if let colon = text.lastIndex(of: ":") {
            let suffix = String(text[text.index(after: colon)...])
            let head = String(text[..<colon])
            if !head.isEmpty, !suffix.isEmpty, suffix.count <= 12,
               suffix.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
                tag = suffix
                text = head
            }
        }

        let segments = text.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        var model = segments.last ?? text
        let owner = segments.count >= 2 ? segments[segments.count - 2] : ""
        let lowerModel = model.lowercased()
        for ext in [".gguf", ".safetensors", ".bin"] where lowerModel.hasSuffix(ext) {
            model = String(model.dropLast(ext.count))
            break
        }
        if let shard = model.range(of: #"-\d{5}-of-\d{5}$"#, options: .regularExpression) {
            model.removeSubrange(shard)
        }
        if model.isEmpty { model = text }

        let ownerText = includeOwner ? ownerDisplay(owner) : ""
        let ownerTokens = Set(
            (ownerText + " " + owner)
                .lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
                .filter { $0.count >= 3 })

        var tokens: [String] = []
        for part in model.split(whereSeparator: { "-/ ".contains($0) }) {
            let token = String(part)
            if token.isEmpty { continue }
            if isQuantToken(token) {
                tokens.append(token)
            } else {
                tokens.append(contentsOf: token.split(separator: "_").map(String.init))
            }
        }
        var normalized: [String] = []
        for token in tokens {
            let lower = token.lowercased()
            if lower == "of" { continue }
            let word = descriptiveToken(token, ownerTokens: ownerTokens)
            // Collapse a repeated brand ("DeepSeek DeepSeek", "MiMo MiMo").
            if let last = normalized.last {
                let a = last.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
                let b = word.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
                if !a.isEmpty, a == b { continue }
            }
            normalized.append(word)
        }
        var modelName = normalized.joined(separator: " ")
        if modelName.isEmpty { modelName = titleCasePreserving(model) }

        var prefix = ""
        if includeOwner, !owner.isEmpty, !ownerText.isEmpty {
            let ownerAlnum = String(ownerText + owner).lowercased()
                .filter { $0.isLetter || $0.isNumber }
            let modelAlnum = modelName.lowercased()
                .filter { $0.isLetter || $0.isNumber }
            let firstToken = normalized.first?
                .split(separator: " ").first.map(String.init)?.lowercased()
                .filter { $0.isLetter || $0.isNumber } ?? ""
            let sharedWord = ownerTokens.contains { word in
                (word.count >= 4 && modelAlnum.contains(word))
                    || (!firstToken.isEmpty
                        && (firstToken.hasPrefix(word) || word.hasPrefix(firstToken)))
            }
            let firstInsideOwner = !firstToken.isEmpty && firstToken.count >= 3
                && ownerAlnum.contains(firstToken)
            if !sharedWord && !firstInsideOwner { prefix = ownerText }
        }
        var name = prefix.isEmpty ? modelName : prefix + " " + modelName
        if !tag.isEmpty { name += " (\(titleCase(tag)))" }
        if name.count > 80 {
            name = String(name.prefix(79)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return name
    }

    /// Make titles unique within one dropdown. Exact duplicates get a hint
    /// (context length, raw id), and a numbered suffix is the final guarantee
    /// so two rows can never read identically.
    static func uniqueTitles(_ rows: [(id: String, title: String, hint: String)])
        -> [String: String] {
        var groups: [String: [Int]] = [:]
        for (index, row) in rows.enumerated() {
            groups[row.title, default: []].append(index)
        }
        var assigned = rows.map(\.title)
        for (title, indexes) in groups where indexes.count > 1 {
            let hints = indexes.map {
                rows[$0].hint.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let hintsUnique = hints.allSatisfy { !$0.isEmpty }
                && Set(hints).count == hints.count
            for (position, index) in indexes.enumerated() where hintsUnique || position > 0 {
                assigned[index] = hintsUnique
                    ? "\(title) · \(hints[position])"
                    : "\(title) (\(position + 1))"
            }
        }
        var used = Set<String>()
        var out: [String: String] = [:]
        for (index, row) in rows.enumerated() {
            var title = assigned[index]
            var suffix = 2
            while used.contains(title) {
                title = "\(assigned[index]) (\(suffix))"
                suffix += 1
            }
            used.insert(title)
            out[row.id] = title
        }
        return out
    }

    private static let ownerNames: [String: String] = [
        "openai": "OpenAI", "meta": "Meta", "meta-llama": "Meta",
        "deepseek": "DeepSeek", "deepseek-ai": "DeepSeek",
        "qwen": "Qwen", "nvidia": "NVIDIA", "amazon": "Amazon",
        "mistral": "Mistral", "mistralai": "Mistral AI",
        "cohere": "Cohere", "coherelabs": "Cohere",
        "aion-labs": "Aion Labs", "prime-intellect": "Prime Intellect",
        "thinkingmachines": "Thinking Machines", "xiaomimimo": "Xiaomi MiMo",
        "minimax": "MiniMax", "minimaxai": "MiniMax",
        "morph": "Morph", "relace": "Relace", "google": "Google",
        "anthropic": "Anthropic", "moonshotai": "Moonshot AI",
        "liquidai": "Liquid AI", "microsoft": "Microsoft",
        "facebook": "Meta", "lmstudio-community": "LM Studio",
    ]

    private static let descriptiveWords: [String: String] = [
        "oss": "OSS", "vl": "VL", "vlm": "VLM", "ai": "AI",
        "moe": "MoE", "mlx": "MLX", "it": "IT", "rp": "RP",
        "c4ai": "C4AI", "pii": "PII", "mxfp4": "MXFP4", "fp8": "FP8",
        "fp16": "FP16", "bf16": "BF16", "f16": "F16", "f32": "F32",
        "int4": "INT4", "int8": "INT8", "gpt": "GPT", "glm": "GLM",
        "solar": "SOLAR", "smollm": "SmolLM", "minimax": "MiniMax",
        "deepseek": "DeepSeek", "qwen": "Qwen", "gemma": "Gemma",
        "llama": "Llama", "claude": "Claude", "gemini": "Gemini",
        "nemotron": "Nemotron", "kimi": "Kimi", "mimo": "MiMo",
        "coder": "Coder", "code": "Code", "chat": "Chat",
        "reasoning": "Reasoning", "vision": "Vision", "lite": "Lite",
        "pro": "Pro", "mini": "Mini", "max": "Max", "ultra": "Ultra",
        "turbo": "Turbo", "nano": "Nano", "flash": "Flash", "fast": "Fast",
        "small": "Small", "large": "Large", "medium": "Medium",
        "base": "Base", "instruct": "Instruct", "preview": "Preview",
        "latest": "Latest", "next": "Next", "free": "Free",
        "batch": "Batch", "tee": "Tee", "thinking": "Thinking",
        "think": "Think", "abliterated": "Abliterated",
        "multilingual": "Multilingual", "embedding": "Embedding",
        "embed": "Embed", "text": "Text", "nomic": "Nomic",
        "search": "Search", "decision": "Decision",
        "decisions": "Decisions", "lightning": "Lightning",
        "scout": "Scout", "maverick": "Maverick", "glimmer": "Glimmer",
        "inkling": "Inkling", "intellect": "Intellect", "ergo": "Ergo",
        "aion": "Aion", "morph": "Morph", "relace": "Relace",
        "codestral": "Codestral", "nova": "Nova", "micro": "Micro",
        "arctic": "Arctic", "dolphin": "Dolphin", "hermes": "Hermes",
        "granite": "Granite", "phi": "Phi", "mistral": "Mistral",
        "command": "Command", "plus": "Plus", "v": "V",
    ]

    private static func ownerDisplay(_ owner: String) -> String {
        let clean = owner.trimmingCharacters(in: CharacterSet(charactersIn: "~"))
        let lower = clean.lowercased()
        if let known = ownerNames[lower] { return known }
        return clean.split(whereSeparator: { "-_ ".contains($0) })
            .map { part -> String in
                let low = part.lowercased()
                if let word = descriptiveWords[low] { return word }
                return titleCasePreserving(String(part))
            }
            .joined(separator: " ")
    }

    private static func descriptiveToken(_ token: String,
                                         ownerTokens: Set<String>) -> String {
        let lower = token.lowercased()
        if let word = descriptiveWords[lower] { return word }
        if ownerTokens.contains(lower) {
            return descriptiveWords[lower] ?? titleCasePreserving(lower)
        }
        for item in brandList where lower.hasPrefix(item.key) {
            let rest = String(lower.dropFirst(item.key.count))
            guard !rest.isEmpty, rest.contains(where: { $0.isNumber }),
                  versionToken(rest) != nil else { continue }
            return item.display + " " + rest
        }
        if isQuantToken(token) { return token.uppercased() }
        if isSizeToken(token) { return token.uppercased() }
        if lower.hasPrefix("v"), versionToken(String(lower.dropFirst())) != nil {
            return "V" + token.dropFirst()
        }
        // Keep deliberate internal capitals (DeepSeek, MiniMax, MiMo, LiquidAI).
        if token.dropFirst().contains(where: { $0.isUppercase }) { return token }
        return titleCase(lower)
    }

    private static func titleCasePreserving(_ token: String) -> String {
        guard let first = token.first else { return token }
        return String(first).uppercased() + token.dropFirst()
    }

    private static func isQuantToken(_ token: String) -> Bool {
        let lower = token.lowercased()
        if ["f16", "fp16", "bf16", "f32", "fp8", "mxfp4", "int4", "int8"]
            .contains(lower) { return true }
        if lower.hasSuffix("bit") {
            let number = String(lower.dropLast(3))
            return !number.isEmpty && number.allSatisfy { $0.isNumber }
        }
        var rest = lower
        if rest.hasPrefix("iq") { rest.removeFirst(2) }
        else if rest.hasPrefix("q") { rest.removeFirst() }
        else { return false }
        guard let first = rest.first, first.isNumber else { return false }
        return rest.allSatisfy { $0.isNumber || $0.isLetter || $0 == "_" }
    }

    private static func isSizeToken(_ token: String) -> Bool {
        let lower = token.lowercased()
        guard let last = lower.last, "bmk".contains(last) else { return false }
        var body = String(lower.dropLast())
        if body.hasPrefix("a") || body.hasPrefix("e") { body.removeFirst() }
        guard !body.isEmpty, body.contains(where: { $0.isNumber }),
              body.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
        return true
    }
}

/// Merges dispatcher catalog entries for Local/LAN into the app's model list.
/// Pure so the provider-gating rules can be checked offline.
enum RoutedCatalog {
    static func splitLocalID(_ id: String) -> (device: String?, path: String) {
        guard id.hasPrefix("local:") else { return (nil, id) }
        let rest = String(id.dropFirst(6))
        if let colon = rest.firstIndex(of: ":") {
            let device = String(rest[..<colon])
            let path = String(rest[rest.index(after: colon)...])
            return (device.isEmpty ? nil : device, path)
        }
        return (nil, rest)
    }

    static func displayName(for entry: RouterClient.RoutedModel) -> String {
        let raw: String
        if let api = entry.apiModel, !api.isEmpty {
            raw = api
        } else if entry.provider == "llamaswap" {
            let parts = entry.id.split(separator: ":", maxSplits: 2)
            raw = parts.count == 3 ? String(parts[2]) : entry.id
        } else {
            raw = splitLocalID(entry.id).path
        }
        if raw.hasPrefix("/") || raw.split(separator: "/").count > 2 {
            return raw.split(separator: "/").last.map(String.init) ?? raw
        }
        return raw
    }

    /// Append dispatcher-known Local/LAN models that are not already in the
    /// direct catalog. `localMachineAvailable` is false when this Mac has no
    /// LM Studio server or inventory, so stale registry entries are not
    /// offered as if they were usable.
    static func localAndLAN(entries: [RouterClient.RoutedModel],
                            existing: [AppModel],
                            localMachineAvailable: Bool,
                            activeWorkspaceName: String) -> [AppModel] {
        var out: [AppModel] = []
        let workspaceLabel = activeWorkspaceName.lowercased()
        for entry in entries {
            let isLlamaSwap = entry.provider == "llamaswap"
            let isLocalLM = entry.provider == "lmstudio-local"
            guard isLlamaSwap || isLocalLM,
                  entry.modelClass == "local" || entry.modelClass == "lan" else { continue }
            if isLocalLM && !localMachineAvailable { continue }
            let api = (entry.apiModel ?? "").lowercased()
            let localPath = splitLocalID(entry.id).path.lowercased()
            let duplicate = existing.contains { model in
                guard model.provider == .lmstudio else { return false }
                if isLlamaSwap {
                    guard let server = entry.server?.lowercased(), !server.isEmpty,
                          workspaceLabel.contains(server) else { return false }
                }
                let name = model.name.lowercased()
                return (!api.isEmpty && (name == api || name.hasSuffix("/" + api)
                                         || api.hasSuffix("/" + name)))
                    || (!localPath.isEmpty && (name == localPath
                                               || name.hasSuffix("/" + localPath)
                                               || localPath.hasSuffix("/" + name)))
            }
            if duplicate { continue }
            let origin: ModelOrigin
            if isLlamaSwap {
                origin = .lanServer(name: entry.server ?? "LAN")
            } else {
                let (device, _) = splitLocalID(entry.id)
                // LM Studio device models are not on This Mac; keep them LAN
                // and let the dispatcher privacy rules decide Sensitive mode.
                origin = device.map { .lmLink(deviceName: $0) } ?? .local
            }
            out.append(AppModel.routed(id: entry.id,
                                       displayName: displayName(for: entry),
                                       origin: origin,
                                       contextLength: entry.context,
                                       apiModel: entry.apiModel))
        }
        return out
    }
}

enum ModelCatalog {
    /// Settings and the sidebar can refresh the catalog concurrently. The
    /// router await resumes off the caller's actor, so unsynchronized static
    /// arrays/dictionaries can be destroyed while another task reads them.
    /// Replace and copy each Gemini snapshot under one lock; readers never
    /// observe a partially updated model/tier/family triple.
    private static let geminiLock = NSLock()
    private static var storedGeminiTiers: [String: String] = [:]
    private static var storedGeminiFamilies: [String: String] = [:]
    private static var storedLastGoodGemini: [RouterClient.ModelInfo] = []

    /// Last router-reported Gemini tiers, keyed by canonical model name.
    static var geminiTiers: [String: String] {
        geminiLock.withLock { storedGeminiTiers }
    }

    /// Last router-reported Gemini quota families, keyed by canonical model
    /// name: the model picker reads remaining-token quota per family.
    static var geminiFamilies: [String: String] {
        geminiLock.withLock { storedGeminiFamilies }
    }

    /// Last successful Gemini listing. A transient router failure (slow CLI,
    /// locked state) must not blank the cloud section of the model picker.
    static var lastGoodGemini: [RouterClient.ModelInfo] {
        geminiLock.withLock { storedLastGoodGemini }
    }

    private static func replaceGeminiCache(with models: [RouterClient.ModelInfo]) {
        geminiLock.withLock {
            storedLastGoodGemini = models
            storedGeminiTiers = Dictionary(
                uniqueKeysWithValues: models.map { ($0.name, $0.tier) })
            storedGeminiFamilies = models.reduce(into: [String: String]()) { out, model in
                out[model.name] = model.family
            }
        }
    }

    static func geminiCatalog(using router: RouterClient?,
                              includeBlacklisted: Bool = false)
        async -> [RouterClient.ModelInfo] {
        guard let router else { return lastGoodGemini }
        if let models = try? await router.listGeminiModels(
            includeBlacklisted: includeBlacklisted), !models.isEmpty {
            replaceGeminiCache(with: models)
            return models
        }
        return lastGoodGemini
    }

    static func geminiModels(using router: RouterClient?) async -> [AppModel] {
        await geminiCatalog(using: router)
            .filter(\.isFree)
            .map {
                // Carry the registry's window and reply ceiling so the prompt
                // budget is sized from this model's real context, not a
                // provider constant.
                AppModel(id: AppModel.qualify(provider: .gemini, name: $0.name),
                         provider: .gemini, name: $0.name,
                         label: AppModel.geminiDisplayName($0.name),
                         contextLength: $0.knownContext,
                         maxOutputTokens: $0.knownMaxOutput)
            }
    }

    static func isPaidGemini(_ name: String) -> Bool {
        let bare = name.replacingOccurrences(of: "models/", with: "")
        if let tier = geminiTiers[bare] { return tier != "free" }
        return bare.lowercased().contains("pro")
    }

    /// Copilot has the same concurrent refresh/read boundary as Gemini.
    private static let copilotLock = NSLock()
    private static var storedLastGoodCopilot: [AppModel] = []

    /// Last successful GitHub Copilot listing: a transient failure (gh slow,
    /// network blip) must not blank the cloud section of the model picker.
    static var lastGoodCopilot: [AppModel] {
        copilotLock.withLock { storedLastGoodCopilot }
    }

    /// Parse the Copilot `/models` catalog into picker rows.
    ///
    /// Keeps only models this app can chat with:
    /// - `policy.state == "disabled"`: not enabled for this account/plan;
    /// - embedding and non-chat capability types: no chat endpoint;
    /// - `supported_endpoints`: models served by `/chat/completions` use the
    ///   chat stream; models served only by `/responses` are marked
    ///   `copilotResponsesOnly` and use the Responses stream. Rows that list
    ///   neither endpoint are dropped;
    /// - on auto-only plans (Copilot Free/Student), `autoOnlyPlan` drops
    ///   metered rows (`billing.token_prices.batch_size > 0`) and rows
    ///   restricted to paid plans. GitHub still lists them, but calling one
    ///   answers `model_not_supported`, so offering them only produces
    ///   "not supported" errors.
    static func parseCopilotModels(_ data: Data, autoOnlyPlan: Bool = false) -> [AppModel] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["data"] as? [[String: Any]] else { return [] }
        var out: [AppModel] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            if id.lowercased().contains("embedding") { continue }
            let caps = row["capabilities"] as? [String: Any]
            if let type = caps?["type"] as? String, type.lowercased() != "chat" { continue }
            if let policy = row["policy"] as? [String: Any],
               (policy["state"] as? String)?.lowercased() == "disabled" { continue }
            let endpoints = row["supported_endpoints"] as? [String] ?? []
            let supportsChat = endpoints.isEmpty || endpoints.contains("/chat/completions")
            let responsesOnly = !supportsChat && endpoints.contains("/responses")
            if !supportsChat && !responsesOnly { continue }
            if autoOnlyPlan, !isFreeCallableCopilotRow(row) { continue }
            let limits = caps?["limits"] as? [String: Any]
            let context = limits?["max_context_window_tokens"] as? Int
            let maxOutput = limits?["max_output_tokens"] as? Int
            let supports = caps?["supports"] as? [String: Any]
            let supportsTools = supports?["tool_calls"] as? Bool
            // Copilot publishes `reasoning_effort` as a bool or a list of
            // supported efforts; either form collapses to "can take the field".
            let reasoningEffort: Bool?
            if let flag = supports?["reasoning_effort"] as? Bool {
                reasoningEffort = flag
            } else if let list = supports?["reasoning_effort"] as? [Any] {
                reasoningEffort = !list.isEmpty
            } else {
                reasoningEffort = nil
            }
            out.append(AppModel(id: AppModel.qualify(provider: .copilot, name: id),
                                provider: .copilot, name: id,
                                label: ModelName.descriptive(id),
                                contextLength: context,
                                maxOutputTokens: maxOutput,
                                copilotResponsesOnly: responsesOnly,
                                supportsTools: supportsTools,
                                supportsReasoningEffort: reasoningEffort))
        }
        if autoOnlyPlan {
            // Free/Student plans are auto-only: the official path is Copilot's
            // server-side router, which picks a model per session.
            out.append(AppModel(id: AppModel.qualify(provider: .copilot, name: "auto"),
                                provider: .copilot, name: "auto",
                                label: "Auto (Copilot chooses)"))
        }
        return out.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// A Copilot row a Free/Student account can call directly: unmetered
    /// (`batch_size == 0`) and not restricted to paid plans.
    private static func isFreeCallableCopilotRow(_ row: [String: Any]) -> Bool {
        let billing = row["billing"] as? [String: Any] ?? [:]
        let prices = billing["token_prices"] as? [String: Any] ?? [:]
        let batch = (prices["batch_size"] as? NSNumber)?.intValue
            ?? (prices["batch_size"] as? Int) ?? 0
        if batch > 0 { return false }
        if let restricted = billing["restricted_to"] as? [String],
           !restricted.isEmpty, !restricted.contains("free") {
            return false
        }
        return true
    }

    /// Live GitHub Copilot model list. Empty when no token can be resolved
    /// (gh not signed in, GH_TOKEN unset) so the provider simply stays out of
    /// the picker; the last good list survives a failed refresh.
    static func copilotModels() async -> [AppModel] {
        guard let token = CopilotAuth.token() else { return [] }
        var req = URLRequest(url: CopilotAuth.baseURL.appendingPathComponent("models"))
        req.timeoutInterval = 8
        CopilotAuth.applyHeaders(&req, token: token)
        guard let (data, resp) = try? await ProviderHTTP.session.data(for: req),
              let http = resp as? HTTPURLResponse else { return lastGoodCopilot }
        if http.statusCode == 401 || http.statusCode == 403 {
            CopilotAuth.invalidate()
            return []
        }
        guard http.statusCode == 200 else { return lastGoodCopilot }
        // Only ask for the plan after the catalog answered: an offline refresh
        // should pay one timeout, and the plan lookup is an optimization.
        let autoOnly = await CopilotAuth.isAutoOnlyPlan(token: token)
        let models = parseCopilotModels(data, autoOnlyPlan: autoOnly)
        if !models.isEmpty {
            copilotLock.withLock { storedLastGoodCopilot = models }
        }
        return models.isEmpty ? lastGoodCopilot : models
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
