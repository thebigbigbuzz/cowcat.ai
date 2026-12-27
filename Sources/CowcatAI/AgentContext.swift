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
    /// Cap on how many skills are listed, so a large skill folder cannot crowd
    /// out the conversation.
    static let defaultSkillLimit = 25

    /// Bounds on the learned-instruction block: a runaway store can never crowd
    /// out the conversation or blow a WAN model's prompt budget.
    static let learnedInstructionLimit = 30
    static let learnedInstructionChars = 280
    static let learnedInstructionsFileByteLimit = 64_000

    /// Built-in communication rules for agent turns. Verbosity is chosen per
    /// task, not fixed: some models default to silent tool use, which leaves
    /// the user staring at a frozen transcript while work happens offline in
    /// the activity pane.
    static let communicationGuidance = """
    Communication while working:
    - Match detail to the task: brief for a quick question; a working account for multi-step or system-touching work.
    - Before a significant step, say what you will do and why; after it, say what came back and what is next. Do not go silent through a long tool sequence.
    - Skip trivial mechanics and output already visible; state failures, surprises and blockers plainly.
    - The user may ask for more or less detail at any time; follow that preference for the rest of the task.
    """

    /// Core rule for the interaction-review loop. Every turn is reviewed in the
    /// background by the dispatcher; durable lessons become the learned
    /// instructions injected below. The model is told both to honor them and to
    /// feed the loop with a one-line rule when it is corrected or a step fails.
    /// Kept short because it is paid for on every agent request.
    static let interactionReviewGuidance = """
    Interaction review:
    - Completed turns are reviewed in the background when dispatcher review is on; durable lessons become the learned instructions in this context without asking.
    - When the user corrects you or a step fails, fix the root cause now and state the reusable rule in one line in your reply. Never repeat a correction a learned instruction already carries.
    - Rules must be short, general and testable; never include secrets, emails or transcripts.
    """

    /// How to use memory, injected with the indexes whenever a store exists.
    ///
    /// These rules used to live in a skill, which meant the tools, the stores
    /// and the instructions could drift apart. They belong to the system, so
    /// they are built from the same constants the tools enforce.
    static let memoryGuidance = """
    Memory rules:
    - Storage: all memory under ~/Documents/Master-Memory — master notes and MEMORY.md at root, each workspace's private store under workspaces/. Never inside a workspace or repo.
    - Recall first: memory_search the task's terms, then memory_read the note; index lines are pointers, not facts.
    - Record one durable fact per note when done, with a description that makes future-you open it. No file contents, keys or transcripts.
    - No unencrypted PII, ever: names, emails, phones, postal addresses, government/financial IDs, private/API keys never enter a note; store a pointer or encrypted form. Matching writes are refused.
    - Scope: default is this workspace's store; with master allowed, reads/searches include master (scope=workspace|master pins one). Ungranted master writes return \(MemoryAccess.approvalMarker); ask once, do not retry.
    - Placement: project state, drafts, session detail stay in the workspace; general rules, preferences, shared-hardware facts go to master via memory_promote after a poll. Operational references (machines, network, access) in master must stay general and carry a `review:` date. Master notes mirror to Google Drive, one .md per note.
    - Curate: one fact per note, under \(MasterMemory.noteByteLimit / 1000) KB; split rather than grow; the index is capped. memory_due lists due reviews; memory_validate before trusting the index. Promotion/deletion are poll-gated.
    """


    // MARK: - Public API

    /// Builds the context block, or "" when there is nothing to say.
    /// Each memory block carries its own byte budget (`workspaceMemoryBlock`,
    /// `masterMemoryBlock`); there is no cross-block budget to pass in.
    nonisolated static func build(workspaceURL: URL,
                                  skills: [SkillInfo]? = nil,
                                  skillLimit: Int = defaultSkillLimit,
                                  toolsEnabled: Bool = false,
                                  remoteWorkspaceRoot: String? = nil,
                                  learnedInstructionsURL: URL? = nil) -> String {
        var blocks: [String] = []
        // Where the tools run travels with the request whenever tools are
        // offered: an empty workspace folder plus a sandbox-only description
        // made models report the whole machine as inaccessible.
        if toolsEnabled {
            blocks.append(workspaceBlock(workspacePath: workspaceURL.path,
                                         remoteRoot: remoteWorkspaceRoot))
            blocks.append(communicationGuidance)
            blocks.append(interactionReviewGuidance)
            if let learned = learnedInstructionsBlock(
                url: learnedInstructionsURL) {
                blocks.append(learned)
            }
        }
        // Workspaces are isolated by default: their own store first, and the
        // shared master store only when the user has allowed it for this one.
        // The rules ride along with whichever stores are visible, and stay out
        // of the prompt entirely when neither exists.
        var memory: [String] = []
        if let workspace = workspaceMemoryBlock(workspaceURL: workspaceURL), !workspace.isEmpty {
            memory.append(workspace)
        }
        if MemoryAccess.masterAllowed(workspaceURL),
           let master = masterMemoryBlock(), !master.isEmpty {
            memory.append(master)
        }
        if !memory.isEmpty {
            blocks.append(memoryGuidance)
            blocks.append(contentsOf: memory)
        }
        let discovered = skills ?? SkillStore.discover(workspaceURL: workspaceURL)
        if let index = skillIndex(skills: discovered, limit: skillLimit), !index.isEmpty {
            blocks.append(index)
        }
        return blocks.joined(separator: "\n\n")
    }

    /// Where the agent's tools run. File tools stay inside the workspace
    /// folder; `run_shell` is a normal shell on the machine that owns the
    /// workspace (this Mac, or the SSH host) and reaches the rest of the
    /// system. Without this a model sees an empty workspace (`list_dir` skips
    /// dotfiles) and tells the user the machine cannot be seen, even though
    /// the shell can inspect it.
    nonisolated static func workspaceBlock(workspacePath: String,
                                           remoteRoot: String? = nil) -> String {
        let shellRule = "run_shell executes command text verbatim as valid shell. "
            + "Never replace command substitutions like $(...), variables, or arguments with "
            + "placeholders such as *** or …; keep secrets in variables or files."
        if let remoteRoot {
            return "Workspace: \(remoteRoot) on the SSH host.\n"
                + "list_dir, read_file and write_file stay inside that folder. "
                + "run_shell runs a normal shell on the SSH host as your user and is not "
                + "confined to the folder: use it to inspect paths outside the workspace. "
                + shellRule
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "Workspace folder: \(workspacePath) on this Mac (home \(home); "
            + "external drives mount under /Volumes).\n"
            + "list_dir, read_file and write_file are confined to that folder. "
            + "run_shell runs a normal user shell on this Mac, starting in the folder, and "
            + "is not confined to the workspace: use it to inspect the rest of the system "
            + "(home, /Applications, /Volumes) when a task needs a path outside it. "
            + shellRule
    }

    /// Learned instructions maintained by the dispatcher's background
    /// interaction review. nil when the store is missing, empty or invalid.
    /// The read is bounded and every line is trimmed, de-duplicated and capped
    /// so a corrupt store can never inflate a WAN model's context.
    nonisolated static func learnedInstructionsBlock(
        url: URL? = nil,
        maxCount: Int = learnedInstructionLimit
    ) -> String? {
        let fileURL = url ?? CowcatAIPaths.learnedInstructionsURL
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(
            upToCount: learnedInstructionsFileByteLimit + 1),
              data.count <= learnedInstructionsFileByteLimit,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["instructions"] as? [[String: Any]]
        else { return nil }
        var lines: [String] = []
        var seen = Set<String>()
        for item in items.prefix(max(0, maxCount)) {
            guard let raw = item["text"] as? String else { continue }
            let text = raw.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let capped = text.count > learnedInstructionChars
                ? String(text.prefix(learnedInstructionChars)) + "…"
                : text
            let key = capped.lowercased()
            guard seen.insert(key).inserted else { continue }
            lines.append("- " + capped)
        }
        guard !lines.isEmpty else { return nil }
        return "Learned instructions (from background review of past "
            + "interactions; follow unless the user overrides):\n"
            + lines.joined(separator: "\n")
    }

    /// This workspace's own memory index (empty when it has no store yet).
    nonisolated static func workspaceMemoryBlock(workspaceURL: URL,
                                                 budgetBytes: Int = 2_000) -> String? {
        let store = MemoryAccess.workspaceStore(workspaceURL)
        guard let text = MasterMemory.indexText(limit: budgetBytes * 2, in: store) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Do not tell an allowed workspace that master is unavailable: that
        // header contradicted the block printed right below it.
        let header = MemoryAccess.masterAllowed(workspaceURL)
            ? "Workspace memory (private to this workspace). Index:"
            : "Workspace memory (private to this workspace; master is not "
                + "available here unless the user allows it). Index:"
        return header + "\n" + cutToBudget(trimmed, budget: budgetBytes)
    }

    /// Master memory: the one store shared by every workspace. The index is
    /// bounded by the store's own soft cap (20 KB) and is meant to be loaded
    /// into every session; the old 3 KB cap silently hid a third of a normal
    /// index from an allowed workspace. When it does truncate, the notice names
    /// the tool call that returns the rest instead of saying "read the file"
    /// without a path.
    nonisolated static func masterMemoryBlock(budgetBytes: Int = MasterMemory.softIndexBytes) -> String? {
        guard let raw = MasterMemory.indexText(limit: budgetBytes * 2) else { return nil }
        // The prompt gets the compact view (`slug — description`); the file
        // keeps its Markdown pointers, preamble and Drive mirror unchanged.
        let trimmed = compactIndex(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var header = "Master memory (shared by every workspace on this machine)."
        let due = MasterMemory.dueNotes()
        if !due.isEmpty {
            header += " \(due.count) note(s) are due for review (memory_due): "
                + due.prefix(4).map(\.slug).joined(separator: ", ") + "."
        }
        if let warning = MasterMemory.softCapWarning(for: raw) {
            header += " " + warning
        }
        header += " Read a note with memory_read name=<slug>; search with memory_search."
        return header + "\nIndex:\n"
            + cutToBudget(trimmed, budget: budgetBytes,
                          notice: "master index truncated at \(budgetBytes) bytes; "
                            + "call memory_index with scope=master for the full index")
    }

    /// Renders a memory index for the prompt: section headings and one line
    /// per note (`slug — description`) instead of the on-disk Markdown link.
    /// The file's title and blockquote preamble are dropped because the block
    /// header and `memoryGuidance` carry those rules; anything else before the
    /// first section is kept. A hook title is dropped only when every word in
    /// it already appears in the slug or description (so a name like
    /// "Fat Bob" survives); other pointers keep their original line. An index
    /// with no `## ` sections is returned unchanged.
    nonisolated static func compactIndex(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.contains(where: { $0.hasPrefix("## ") }) else { return text }
        var out: [String] = []
        var seenSection = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                seenSection = true
                if !out.isEmpty { out.append("") }
                out.append(line)
                continue
            }
            if trimmed.isEmpty { continue }
            if !seenSection, trimmed.hasPrefix("# ") || trimmed.hasPrefix(">") { continue }
            out.append(compactPointer(line) ?? line)
        }
        return out.joined(separator: "\n")
    }

    /// One pointer line as `slug — description` when its hook adds no word the
    /// slug and description do not already carry, else the line unchanged.
    /// nil for anything that is not a well-formed pointer, so the caller can
    /// pass it through verbatim.
    nonisolated static func compactPointer(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("- ["),
              let open = trimmed.range(of: "["),
              let close = trimmed.range(of: "](", range: open.upperBound..<trimmed.endIndex),
              let closeParen = trimmed.range(of: ")", range: close.upperBound..<trimmed.endIndex)
        else { return nil }
        let hook = String(trimmed[open.upperBound..<close.lowerBound])
        let target = String(trimmed[close.upperBound..<closeParen.lowerBound])
        guard target.hasSuffix(".md") else { return nil }
        let slug = String(target.dropLast(3))
        guard MasterMemory.slugIsValid(slug) else { return nil }
        var rest = trimmed[closeParen.upperBound...].trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("—") || rest.hasPrefix("–") {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else if rest.hasPrefix("-") {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else if !rest.isEmpty {
            return nil
        }
        let description = String(rest)
        if !hook.isEmpty, hookAddsWords(hook, slug: slug, description: description) {
            // Keep the distinctive cue, but drop Markdown link syntax.
            let target = target.trimmingCharacters(in: .whitespaces)
            if description.isEmpty { return "\(target) — \(hook)" }
            return "\(target) — \(hook) — \(description)"
        }
        return description.isEmpty ? slug : "\(slug) — \(description)"
    }

    /// True when the hook carries a word (three letters or more) that neither
    /// the slug nor the description carries: a cue worth keeping.
    nonisolated static func hookAddsWords(_ hook: String, slug: String, description: String) -> Bool {
        let known = Set(indexWords(slug + " " + description))
        return indexWords(hook).contains { !known.contains($0) }
    }

    private nonisolated static func indexWords(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 3 }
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
    nonisolated static func cutToBudget(_ text: String, budget: Int,
                                        notice: String? = nil) -> String {
        guard budget > 0 else { return "" }
        let utf8 = Array(text.utf8)
        if utf8.count <= budget { return text }
        var cut = min(budget, utf8.count - 1)
        while cut > 0, (utf8[cut] & 0xC0) == 0x80 { cut -= 1 }  // drop a partial character
        var head = String(decoding: utf8.prefix(cut), as: UTF8.self)
        if let newline = head.lastIndex(of: "\n") {
            head = String(head[head.startIndex..<newline])
        }
        let tail = notice ?? "memory truncated at \(budget) bytes; read the file for the rest"
        return head + "\n[" + tail + "]"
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
