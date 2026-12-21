import Foundation

/// Per-request workspace context: standing memory plus a bounded index of
/// installed skills.
///
/// A workflow that lives in another harness carries its rules as files; this is
/// how cowcat.ai makes them visible without anyone naming a path. Pure and
/// side-effect free so it can be tested without a server or a window, and the
/// result is injected as a system message per request - never stored in the
/// transcript or the session file.
enum AgentContext {
    /// Hard cap on the memory block; oversized files are cut at a line boundary.
    static let defaultMemoryBudget = 4096
    /// Cap on how many skills are listed, so a large skill folder cannot crowd
    /// out the conversation.
    static let defaultSkillLimit = 25


    // MARK: - Public API

    /// Builds the context block, or "" when there is nothing to say.
    nonisolated static func build(workspaceURL: URL,
                                  skills: [SkillInfo]? = nil,
                                  memoryBudgetBytes: Int = defaultMemoryBudget,
                                  skillLimit: Int = defaultSkillLimit) -> String {
        var blocks: [String] = []
        // Workspaces are isolated by default: their own store first, and the
        // shared master store only when the user has allowed it for this one.
        if let workspace = workspaceMemoryBlock(workspaceURL: workspaceURL), !workspace.isEmpty {
            blocks.append(workspace)
        }
        if MemoryAccess.masterAllowed(workspaceURL),
           let master = masterMemoryBlock(), !master.isEmpty {
            blocks.append(master)
        }
        let discovered = skills ?? SkillStore.discover(workspaceURL: workspaceURL)
        if let index = skillIndex(skills: discovered, limit: skillLimit), !index.isEmpty {
            blocks.append(index)
        }
        return blocks.joined(separator: "\n\n")
    }

    /// This workspace's own memory index (empty when it has no store yet).
    nonisolated static func workspaceMemoryBlock(workspaceURL: URL,
                                                 budgetBytes: Int = 2_000) -> String? {
        let store = MemoryAccess.workspaceStore(workspaceURL)
        guard let text = MasterMemory.indexText(limit: budgetBytes * 2, in: store) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let header = "Workspace memory (private to this workspace). Read a note with "
            + "memory_read, search with memory_search, record with memory_write; all default "
            + "to this store. Master memory is not available here unless the user allows it. Index:"
        return header + "\n" + cutToBudget(trimmed, budget: budgetBytes)
    }

    /// Master memory: the one store shared by every workspace. Bounded like the
    /// workspace block, with a pointer to the tools that read and write it.
    nonisolated static func masterMemoryBlock(budgetBytes: Int = 3_000) -> String? {
        guard let text = MasterMemory.indexText(limit: budgetBytes * 2) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var header = "Master memory (shared by every workspace on this machine). "
            + "Read a note with memory_read, search with memory_search, record something "
            + "with memory_write."
        let due = MasterMemory.dueNotes()
        if !due.isEmpty {
            header += " \(due.count) note(s) are due for review (memory_due): "
                + due.prefix(4).map(\.slug).joined(separator: ", ") + "."
        }
        if let warning = MasterMemory.softCapWarning(for: text) {
            header += " " + warning
        }
        return header + "\nIndex:\n" + cutToBudget(trimmed, budget: budgetBytes)
    }

    /// A compact list of skills the model may invoke. nil when there are none.
    nonisolated static func skillIndex(skills: [SkillInfo], limit: Int = defaultSkillLimit) -> String? {
        let invocable = skills.filter { !$0.disableModelInvocation }
            .sorted { $0.name < $1.name }
        guard !invocable.isEmpty else { return nil }
        var lines = ["Installed skills (read a SKILL.md before using one):"]
        for skill in invocable.prefix(limit) {
            let summary = skill.description
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            lines.append(summary.isEmpty
                         ? "- \(skill.name)"
                         : "- \(skill.name): \(Self.shortSummary(summary))")
        }
        if invocable.count > limit {
            lines.append("- ...\(invocable.count - limit) more not listed")
        }
        return lines.joined(separator: "\n")
    }

    /// One-line skill descriptions keep the index cheap: enough to choose a
    /// skill, never the whole SKILL.md (the model reads the file when it acts).
    nonisolated static func shortSummary(_ text: String, limit: Int = 120) -> String {
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        if let space = head.lastIndex(of: " ") {
            return String(head[head.startIndex..<space]) + "…"
        }
        return String(head) + "…"
    }

    // MARK: - Helpers

    /// Cuts to `budget` bytes at a line boundary and says so explicitly, rather
    /// than truncating mid-sentence or splitting a UTF-8 sequence. Named apart
    /// from Darwin's global `truncate()` on purpose.
    nonisolated static func cutToBudget(_ text: String, budget: Int) -> String {
        guard budget > 0 else { return "" }
        let utf8 = Array(text.utf8)
        if utf8.count <= budget { return text }
        var cut = min(budget, utf8.count - 1)
        while cut > 0, (utf8[cut] & 0xC0) == 0x80 { cut -= 1 }  // drop a partial character
        var head = String(decoding: utf8.prefix(cut), as: UTF8.self)
        if let newline = head.lastIndex(of: "\n") {
            head = String(head[head.startIndex..<newline])
        }
        return head + "\n[memory truncated at \(budget) bytes; read the file for the rest]"
    }

    /// History plus system prefixes, in order. Pure so the injection rules are
    /// testable without a model: prefixes come first and nothing is mutated.
    nonisolated static func apply(prefixes: [String], to history: [ChatMessage]) -> [ChatMessage] {
        var result = history
        // Reversed so the caller's order survives: the first prefix stays first.
        for prefix in prefixes.reversed() where !prefix.isEmpty {
            result.insert(ChatMessage(role: "system", content: prefix), at: 0)
        }
        return result
    }
}
