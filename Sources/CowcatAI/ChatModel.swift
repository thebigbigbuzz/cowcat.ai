import AppKit
import Combine
import SwiftUI

struct StoredMessage: Codable {
    var role: String
    var text: String
    var toolCallId: String?
    var toolName: String?
    var toolCalls: [ToolCall]?
    // M2 fidelity fields — additive but their Codable is hand-written so an
    // older stored session without them still decodes (no migration). A
    // `var x: T = default` still synthesizes a required key, so these must be
    // decodeIfPresent below.
    var order: Int = 0
    var reasoning: String? = nil
    var hidden: Bool = false
    var toolStdOut: String? = nil
    var toolStdErr: String? = nil
    var exitCode: Int? = nil
    var cancelled: Bool = false
    var isError: Bool = false
    /// A dispatcher completion notice (rendered as DISPATCHER, sent as a user
    /// message so every provider accepts it as the last conversational turn).
    var isNotice: Bool = false
    /// Completion time of a reply (shown as the small note under it).
    var createdAt: Date? = nil
    /// Total wall-clock work time for the turn that produced the reply.
    var workDuration: Double? = nil
    /// A tool result carrying content that must stay on this device or the
    /// trusted LAN (Google Drive metadata/content). Persisted so a reloaded
    /// chat stays local-only.
    var sensitive: Bool = false

    enum CodingKeys: String, CodingKey {
        case role, text, toolCallId, toolName, toolCalls
        case order, reasoning, hidden, toolStdOut, toolStdErr, exitCode, cancelled, isError
        case isNotice, createdAt, workDuration, sensitive
    }

    init(role: String, text: String, toolCallId: String? = nil, toolName: String? = nil,
         toolCalls: [ToolCall]? = nil, order: Int = 0, reasoning: String? = nil,
         hidden: Bool = false, toolStdOut: String? = nil, toolStdErr: String? = nil,
         exitCode: Int? = nil, cancelled: Bool = false, isError: Bool = false,
         createdAt: Date? = nil, workDuration: Double? = nil,
         isNotice: Bool = false, sensitive: Bool = false) {
        self.role = role; self.text = text; self.toolCallId = toolCallId
        self.toolName = toolName; self.toolCalls = toolCalls
        self.order = order; self.reasoning = reasoning; self.hidden = hidden
        self.toolStdOut = toolStdOut; self.toolStdErr = toolStdErr; self.exitCode = exitCode
        self.cancelled = cancelled; self.isError = isError
        self.createdAt = createdAt; self.workDuration = workDuration
        self.isNotice = isNotice; self.sensitive = sensitive
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(String.self, forKey: .role)
        text = try c.decode(String.self, forKey: .text)
        toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        toolCalls = try c.decodeIfPresent([ToolCall].self, forKey: .toolCalls)
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        toolStdOut = try c.decodeIfPresent(String.self, forKey: .toolStdOut)
        toolStdErr = try c.decodeIfPresent(String.self, forKey: .toolStdErr)
        exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
        cancelled = try c.decodeIfPresent(Bool.self, forKey: .cancelled) ?? false
        isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        isNotice = try c.decodeIfPresent(Bool.self, forKey: .isNotice) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
        workDuration = try c.decodeIfPresent(Double.self, forKey: .workDuration)
        sensitive = try c.decodeIfPresent(Bool.self, forKey: .sensitive) ?? false
    }
}

struct SessionIndexEntry: Codable, Identifiable {
    var id: String
    var title: String
    var updated: Date
    /// Workspace identity for this chat. nil for legacy/imported entries.
    var workspace: String? = nil
    /// Model id recorded when the chat was saved; used to hide chats whose
    /// model is no longer available in this workspace.
    var model: String? = nil
    /// True once the first-turn AI naming pass produced the title; optional so
    /// older index files decode unchanged.
    var titleGenerated: Bool? = nil
}

struct StoredSession: Codable {
    var id: String
    var title: String
    var model: String
    var messages: [StoredMessage]
    var updated: Date
    var reasoning: String?
    /// True when `title` came from the AI scan (not the first-message fallback).
    var titleGenerated: Bool? = nil
}

/// Independent scroll state for one transcript pane. The three panes each own
/// an instance, so scrolling one never moves another.
final class PaneScrollState: ObservableObject {
    /// Normalized position, 0 = top, 1 = bottom.
    @Published private(set) var fraction: Double = 1.0
    /// True while the pane follows new output; a manual scroll detaches it.
    @Published private(set) var follows = true

    /// Manual scroll in this pane: stop auto-following until the user returns
    /// to the bottom (or presses Latest).
    func noteUserScroll(_ fraction: Double) {
        let clamped = min(1, max(0, fraction))
        self.fraction = clamped
        // Only an exact bottom (the renderer reports 1.0 there) re-engages
        // auto-follow; a few pixels up must show Latest rather than silently
        // staying detached.
        follows = clamped >= 1.0
    }

    func jumpToLatest() {
        fraction = 1
        follows = true
    }
}

@MainActor
final class ChatModel: ObservableObject {
    enum Role: String { case user, assistant, system, tool }

    struct Message: Identifiable {
        let id = UUID()
        var role: Role
        var text: String
        var toolCallId: String? = nil
        var toolName: String? = nil
        var toolCalls: [ToolCall] = []
        /// A failed turn persisted in the transcript for the user to read.
        /// Never sent back to the model (see streamOnce history filter).
        var isError: Bool = false
        /// A dispatcher completion notice: appended when a handoff finishes
        /// while the pane is idle; rendered as DISPATCHER, sent as a normal
        /// user turn so every provider accepts it as the latest message.
        var isNotice: Bool = false
        /// A tool result carrying content restricted to this device / LAN
        /// (Google Drive metadata or content). Keeps the chat off WAN models.
        var sensitive: Bool = false
        /// Reply completion time, shown as a small note under the reply.
        var createdAt: Date? = nil
        /// Total work time for the turn that produced the reply.
        var workDuration: TimeInterval? = nil
    }

    struct PendingApproval: Identifiable {
        /// What the user is being asked about. A memory prompt grants one
        /// workspace access to the shared master store; a tool prompt is the
        /// ordinary per-call permission.
        enum Kind: Equatable {
            case tool
            case masterMemory(workspace: URL)
        }

        let id = UUID()
        let call: ToolCall
        var reviewReason: String? = nil
        var kind: Kind = .tool
    }

    /// Maps a stored session onto live `Message`s for chat + model payload.
    /// Hidden entries are preserved in storage but excluded here so they never
    /// leak into the transcript or the LLM request; `order` is a render/source-
    /// order concern only and is not carried into the live model.
    nonisolated static func messages(from stored: StoredSession) -> [Message] {
        return stored.messages
            .filter { !$0.hidden }
            .map {
                Message(role: Role(rawValue: $0.role) ?? .assistant, text: $0.text,
                        toolCallId: $0.toolCallId, toolName: $0.toolName,
                        toolCalls: $0.toolCalls ?? [], isError: $0.isError,
                        isNotice: $0.isNotice, sensitive: $0.sensitive,
                        createdAt: $0.createdAt, workDuration: $0.workDuration)
            }
    }

    /// One user turn: its query, the tool rounds it ran and its final reply.
    /// `answered`/`failed` describe how it ended; `toolRounds` counts only the
    /// rounds between the query and the final reply, so an answer that merely
    /// follows a tool call is not mistaken for a stopped loop.
    struct Turn {
        var messages: [Message]
        var answered = false
        var failed = false
        var toolRounds = 0
        /// First line of the error row that closed this turn, when one did.
        var failure: String? = nil

        var query: Message? {
            messages.first { $0.role == .user && !$0.isNotice }
        }
    }

    /// Splits a transcript into turns. Dispatcher notices and any leading
    /// non-user entries become a turn of their own with no query.
    nonisolated static func turns(of stored: [Message]) -> [Turn] {
        var out: [Turn] = []
        var index = 0
        while index < stored.count {
            let message = stored[index]
            guard message.role == .user, !message.isNotice else {
                // Dispatcher notices and any leading non-user entries stay.
                out.append(Turn(messages: [message]))
                index += 1
                continue
            }
            var end = index + 1
            var answered = false
            var failed = false
            var failure: String?
            var rounds = 0
            while end < stored.count {
                let next = stored[end]
                if next.role == .user { break }  // next query or notice
                if next.role == .assistant {
                    if next.isError {
                        failed = true
                        if failure == nil {
                            failure = next.text
                                .split(separator: "\n", maxSplits: 1,
                                       omittingEmptySubsequences: true)
                                .first.map(String.init)
                        }
                    } else if !next.isNotice {
                        if next.toolCalls.isEmpty {
                            if !next.text.trimmingCharacters(
                                in: .whitespacesAndNewlines).isEmpty {
                                answered = true
                            }
                        } else if !answered {
                            rounds += 1
                        }
                    }
                }
                end += 1
            }
            out.append(Turn(messages: Array(stored[index..<end]),
                            answered: answered, failed: failed,
                            toolRounds: rounds, failure: failure))
            index = end
        }
        return out
    }

    /// A turn that ran tool rounds and produced no final answer: the run was
    /// stopped, or the turn ended in an error (a rate limit, a truncated
    /// reply). Either way real work happened and the next message usually
    /// refers to it, but there is no answer to continue from. Its raw tool
    /// output is what filled the window, so an older such turn travels as the
    /// query plus one line saying what became of it.
    ///
    /// A turn that ran nothing at all is not unfinished, it is empty - a failed
    /// one-line question - and stays out of history entirely, which is what
    /// stops an old query being answered out of sequence.
    nonisolated static func hasUnfinishedWork(_ turn: Turn) -> Bool {
        !turn.answered && turn.query != nil && turn.toolRounds > 0
    }

    /// Tokens one historical turn may occupy before its oldest tool rounds are
    /// dropped: room for the query, a few real rounds and the answer, but not
    /// enough for one long loop to crowd out every other turn. The newest turn
    /// of a request is exempt - it is the one the user is still talking about.
    nonisolated static let turnTokenBudget = 24_000

    /// Stands in for the turns a trimmed request could not carry, so the model
    /// never mistakes a gap in the transcript for continuity.
    nonisolated static let turnOmittedNotice =
        "[Earlier turns omitted from history: their tool output was dropped "
        + "so the request fits the model's context window.]"

    nonisolated static func unfinishedNotice(rounds: Int,
                                             failure: String? = nil) -> String {
        let plural = rounds == 1 ? "" : "s"
        let ending: String
        if let failure, !failure.isEmpty {
            ending = "failed"
                + " (" + String(failure.prefix(200)) + ")"
        } else {
            ending = "ended with no final answer"
        }
        return "[This earlier request ran \(rounds) tool round\(plural) and "
            + ending + "; its tool output was dropped from history. Ask again "
            + "if you need that detail.]"
    }

    /// Prompt cost of one model-facing message, matching PromptWindow's
    /// accounting so the turn cap and the request trimmer agree.
    nonisolated static func cost(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) {
            $0 + PromptWindow.messageCost($1, estimator: TokenEstimator.estimate)
        }
    }

    nonisolated static func turnCost(_ messages: [Message]) -> Int {
        cost(messages.map {
            ChatMessage(role: $0.role.rawValue, content: $0.text,
                        toolCallId: $0.toolCallId,
                        toolCalls: $0.toolCalls.isEmpty ? nil : $0.toolCalls,
                        name: $0.toolName)
        })
    }

    /// Trims one turn to `budget`, dropping its oldest tool rounds whole and
    /// keeping the query, an omission note and the newest rounds that fit.
    /// Call/result pairs are dropped together, so the kept window stays a
    /// valid transcript for strict providers.
    nonisolated static func capped(_ turn: Turn,
                                   budget: Int = turnTokenBudget) -> [Message] {
        guard turnCost(turn.messages) > budget, let query = turn.query else {
            return turn.messages
        }
        let body = turn.messages
        guard let queryIndex = body.firstIndex(where: { $0.id == query.id }) else {
            return turn.messages
        }
        let kept = [query, Message(role: .assistant, text: turnOmittedNotice)]
        for start in (queryIndex + 1)..<body.count
        where body[start].role == .assistant {
            let tail = Array(body[start...])
            if turnCost(kept + tail) <= budget {
                return kept + tail
            }
        }
        return kept
    }

    /// A run interrupted between asking for tools and reading their results
    /// leaves a trailing tool call with no answer. OpenAI-style APIs reject a
    /// request that ends on such a call, so the call is stripped. With no text
    /// left on the row there is nothing to send and the row goes with it.
    nonisolated static func droppingTrailingOrphanCall(
        _ turn: [Message]) -> [Message] {
        guard let last = turn.last, last.role == .assistant,
              !last.toolCalls.isEmpty else { return turn }
        var trimmed = turn
        if last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            trimmed.removeLast()
        } else {
            trimmed[trimmed.count - 1].toolCalls = []
        }
        return trimmed
    }

    /// One completed user turn (the query, its tool rounds and its final
    /// reply). A turn that ended in an error notice, was stopped before
    /// replying, or was cut off mid tool loop is dropped from the model's
    /// history but stays in the transcript for the user.
    nonisolated static func completedHistory(_ stored: [Message]) -> [Message] {
        var out: [Message] = []
        for turn in turns(of: stored) where turn.query == nil
            || (turn.answered && !turn.failed) {
            out.append(contentsOf: turn.messages)
        }
        return out
    }

    /// The model-facing history for one request.
    ///
    /// Only completed turns travel, plus the turn that triggered this run
    /// (`turnStartIndex - 1` is its trigger — the just-sent user query, a
    /// regenerated query or a dispatcher notice — and everything up to the
    /// trailing assistant placeholder is that turn's live work). Error
    /// notices and assistant notices are UI text and are filtered out;
    /// user-role dispatcher notices still travel. Without dropping incomplete
    /// turns, a failed request stays in the transcript with no answer and the
    /// model treats it as still open, answering the old query out of sequence
    /// during a later turn.
    /// Smallest per-turn budget the escalation will try before it starts
    /// dropping whole older turns.
    nonisolated static let minimumTurnTokenBudget = 4_000

    /// How one historical turn travels, before the request budget is applied.
    enum TurnPlan {
        /// Every message of the turn (minus a trailing unanswered call).
        case whole
        /// The query, an omission note, and as many newest rounds as fit.
        case capped(Int)
        /// The query plus one line saying the turn produced no answer.
        case stub
        /// Nothing at all.
        case dropped
    }

    /// The model-facing messages for one plan.
    nonisolated static func messages(for turn: Turn,
                                     plan: TurnPlan) -> [Message] {
        guard let query = turn.query else { return turn.messages }
        switch plan {
        case .whole:
            return droppingTrailingOrphanCall(turn.messages)
        case .capped(let budget):
            return capped(turn, budget: budget)
        case .stub:
            return [query,
                    Message(role: .assistant,
                            text: unfinishedNotice(rounds: turn.toolRounds,
                                                   failure: turn.failure))]
        case .dropped:
            return []
        }
    }

    /// The natural plan for one turn, before the request budget is applied.
    /// `isNewestHistory` is the turn the user is still talking about.
    nonisolated static func plan(for turn: Turn, isNewestHistory: Bool,
                                 perTurnBudget: Int) -> TurnPlan {
        guard turn.query != nil else { return .whole }
        if turn.answered && !turn.failed {
            return .capped(perTurnBudget)
        }
        guard hasUnfinishedWork(turn) else { return .dropped }
        // An unfinished turn carries only its query and the note, whatever its
        // position: its tool output is what used to fill the window, and a
        // follow-up ("continue") reads the note as the turn it refers to.
        return .stub
    }

    /// One pass: turn plans -> the messages that travel, with a note at the
    /// top when anything was left out.
    nonisolated static func historyMessages(_ history: [Turn],
                                            current: [Message],
                                            perTurnBudget: Int,
                                            stubEverything: Bool = false,
                                            dropOldest: Int = 0,
                                            capNewest: Int? = nil) -> [Message] {
        var stored: [Message] = []
        var omitted = false
        for (index, turn) in history.enumerated() {
            if index < dropOldest, turn.query != nil { continue }
            let last = index == history.count - 1
            var plan = plan(for: turn, isNewestHistory: last,
                            perTurnBudget: perTurnBudget)
            if last, let cap = capNewest {
                switch plan {
                case .whole:
                    // Even the turn the user is talking about has to fit; keep
                    // its newest rounds rather than the whole loop.
                    plan = .capped(cap)
                    omitted = true
                case .stub:
                    // The newest turn is also unfinished: cap it so its query
                    // and note stay, and mark the loss of its rounds.
                    plan = .capped(cap)
                    omitted = true
                case .capped, .dropped:
                    break
                }
            }
            if stubEverything, case .capped = plan, turn.query != nil {
                plan = .stub
                omitted = true
            }
            if case .capped(let budget) = plan,
               turnCost(turn.messages) > budget {
                omitted = true
            }
            if case .stub = plan, turn.toolRounds > 0, turn.answered {
                omitted = true
            }
            stored.append(contentsOf: messages(for: turn, plan: plan))
        }
        // A trailing unanswered call must not end the request.
        stored = droppingTrailingOrphanCall(stored)
        if !current.isEmpty {
            stored.append(contentsOf: droppingTrailingOrphanCall(current))
        }
        if omitted {
            stored.insert(Message(role: .assistant, text: turnOmittedNotice),
                          at: 0)
        }
        return stored
    }

    /// The model-facing history for one request.
    ///
    /// Only completed turns travel whole, plus the turn that triggered this run
    /// (`turnStartIndex - 1` is its trigger — the just-sent user query, a
    /// regenerated query or a dispatcher notice — and everything up to the
    /// trailing assistant placeholder is that turn's live work).
    ///
    /// Every other turn still contributes its query, so a follow-up like
    /// "continue" or "that exit 1 again" has an antecedent; what does not
    /// travel is stale tool output, which is what used to fill the window. A
    /// long turn is capped to its newest rounds, and when even that does not
    /// fit `tokenBudget` the escalation below shrinks caps, then turns old
    /// turns into one-line stubs, then drops the oldest outright — always with
    /// the omission note, so the model never reads a gap as continuity.
    ///
    /// Failed and error rows never travel as themselves: an error row closing a
    /// turn becomes part of that turn's stub, never a claim the model made.
    nonisolated static func modelHistory(from messages: [Message],
                                         turnStartIndex: Int,
                                         tokenBudget: Int? = nil) -> [ChatMessage] {
        let count = messages.count
        guard count > 0 else { return [] }
        let boundary = max(0, min(turnStartIndex - 1, count))
        let history = turns(of: Array(messages[..<boundary]))
        let current = boundary < count - 1
            ? Array(messages[boundary..<(count - 1)]) : []
        var stored = historyMessages(history, current: current,
                                     perTurnBudget: turnTokenBudget)
        if let budget = tokenBudget {
            // Escalate only as far as it takes: a full-window request keeps the
            // fine detail, a small one degrades to stubs instead of dropping
            // the whole conversation.
            let ladders: [(perTurn: Int, stubAll: Bool, drop: Int,
                           capNewest: Int?)] = [
                (turnTokenBudget, false, 0, nil),
                (8_000, false, 0, nil),
                (minimumTurnTokenBudget, false, 0, nil),
                (minimumTurnTokenBudget, true, 0, nil),
                (minimumTurnTokenBudget, true, 0, minimumTurnTokenBudget),
                (minimumTurnTokenBudget, true, 1, minimumTurnTokenBudget),
                (minimumTurnTokenBudget, true, 2, minimumTurnTokenBudget),
                (minimumTurnTokenBudget, true, 3, minimumTurnTokenBudget),
                (minimumTurnTokenBudget, true, history.count,
                 minimumTurnTokenBudget),
            ]
            for step in ladders {
                stored = historyMessages(history, current: current,
                                         perTurnBudget: step.perTurn,
                                         stubEverything: step.stubAll,
                                         dropOldest: step.drop,
                                         capNewest: step.capNewest)
                if turnCost(stored) <= budget { break }
            }
        }
        return stored
            .filter { !$0.isError && !($0.isNotice && $0.role == .assistant) }
            .map {
                ChatMessage(role: $0.role.rawValue, content: $0.text,
                            toolCallId: $0.toolCallId,
                            toolCalls: $0.toolCalls.isEmpty ? nil : $0.toolCalls,
                            name: $0.toolName)
            }
    }

    @Published var messages: [Message] = []
    /// Per-pane scroll state: the three transcript panes scroll independently.
    let conversationScroll = PaneScrollState()
    let dispatcherScroll = PaneScrollState()
    let activityScroll = PaneScrollState()

    /// A new or loaded session starts at the latest output in every pane.
    private func resetPaneScroll() {
        conversationScroll.jumpToLatest()
        dispatcherScroll.jumpToLatest()
        activityScroll.jumpToLatest()
    }

    /// The composer text lives in its own observable object so a keystroke
    /// re-renders only the input row, not the panes, the transcript views and
    /// the status strip (which cost ~11% CPU for a 40-character burst).
    final class Composer: ObservableObject {
        @Published var text = ""
    }

    let composer = Composer()

    var input: String {
        get { composer.text }
        set { composer.text = newValue }
    }
    @Published var models: [AppModel] = []
    @Published var selectedModel: String = "" {
        didSet {
            RouterPrimaryModel.identifier = selectedModel
        }
    }
    @Published var reasoning: String = "auto"
    @Published var serverURLString: String = AppSettings.serverURLString()
    @Published var isStreaming = false
    @Published var status = "connecting..."
    @Published var pendingApproval: PendingApproval?
    @Published var sessions: [SessionIndexEntry] = []
    @Published var currentSessionId: String = ""
    @Published var workspaceName = ""
    @Published var workspaces: [Workspace] = []
    @Published var activeWorkspaceID: String = WorkspaceStore.activeID()

    /// The user always owns the primary interaction model. Single mode: it
    /// executes everything itself. Dispatch mode: it stays the conversation
    /// partner and may split the task into parallel subtasks via the
    /// dispatcher tools. Selecting a model never changes the mode: every
    /// provider gets the same tools on the chat path.
    @MainActor func selectModel(_ id: String) {
        if RouterControlSettings.sensitiveModeEnabled(),
           !isSensitiveLocalModel(id) {
            status = "Sensitive mode: only on-device or LAN-only models are allowed (WAN blocked)"
            return
        }
        if let violation = sensitiveContentViolation(modelId: id) {
            status = violation
            return
        }
        selectedModel = id
    }

    /// Models the picker may offer: in Sensitive mode only on-device models
    /// and models on a fully LAN-only workspace (WAN is excluded).
    var selectableModels: [AppModel] {
        guard RouterControlSettings.sensitiveModeEnabled() else { return models }
        return models.filter {
            SensitiveModePolicy.allows(modelID: $0.id, models: models,
                                       workspaceKind: activeWorkspace.kind,
                                       baseURL: client.baseURL)
        }
    }

    /// Sensitive-mode classification of one model id in the active workspace.
    func sensitiveScope(_ id: String) -> SensitiveModePolicy.Scope {
        SensitiveModePolicy.scope(modelID: id, models: models,
                                  workspaceKind: activeWorkspace.kind,
                                  baseURL: client.baseURL)
    }

    /// True when the active selection runs on your LAN, not on This Mac, while
    /// Sensitive mode is on: allowed, but the UI warns.
    var sensitiveLANSelected: Bool {
        RouterControlSettings.sensitiveModeEnabled()
            && !selectedModel.isEmpty && sensitiveScope(selectedModel) == .lan
    }

    /// Strict Sensitive-mode membership for one model id (on-device or LAN).
    func isSensitiveLocalModel(_ id: String) -> Bool {
        SensitiveModePolicy.allows(modelID: id, models: models,
                                   workspaceKind: activeWorkspace.kind,
                                   baseURL: client.baseURL)
    }

    /// Why the current selection cannot run under Sensitive mode, or nil.
    func sensitiveModeViolation(modelId: String? = nil) -> String? {
        guard RouterControlSettings.sensitiveModeEnabled() else { return nil }
        let id = modelId ?? selectedModel
        guard SensitiveModePolicy.allowsWorkspace(activeWorkspace.kind,
                                                  baseURL: client.baseURL) else {
            return "Sensitive mode is on - WAN endpoints and LM Link are blocked; use This Mac or a LAN-only server."
        }
        guard SensitiveModePolicy.allows(modelID: id, models: models,
                                         workspaceKind: activeWorkspace.kind,
                                         baseURL: client.baseURL) else {
            return "Sensitive mode is on - only on-device or LAN-only models are allowed (WAN blocked)."
        }
        return nil
    }

    /// True once any tool result in this chat was tagged sensitive (Google
    /// Drive metadata or content). The taint is permanent for the chat: an
    /// assistant reply may already summarise the file, and stored history is
    /// replayed on every later turn.
    var hasSensitiveToolContent: Bool {
        messages.contains { $0.sensitive }
    }

    /// Why the selected model cannot see this chat's sensitive content, or
    /// nil. Drive content stays on This Mac or the trusted LAN — it may never
    /// reach a WAN-hosted model.
    func sensitiveContentViolation(modelId: String? = nil) -> String? {
        SensitiveContentGate.violation(hasSensitiveContent: hasSensitiveToolContent,
                                       scope: sensitiveScope(modelId ?? selectedModel))
    }

    /// Reconcile this pane with Sensitive mode: leave a WAN workspace and pick
    /// an allowed model, and stop any WAN stream in flight.
    @MainActor func applySensitiveMode() {
        guard RouterControlSettings.sensitiveModeEnabled() else { return }
        if !SensitiveModePolicy.allowsWorkspace(activeWorkspace.kind,
                                                baseURL: client.baseURL) {
            if isStreaming { stop() }
            if activeWorkspaceID != "local" {
                switchWorkspace("local")
                status = "Sensitive mode: switched to This Mac (WAN endpoints and LM Link blocked)"
                return
            }
            // Already on This Mac but its server URL is not loopback: nothing
            // is allowed, and switching would be a no-op that left the old
            // (WAN) model selected.
            selectedModel = ""
            status = "Sensitive mode: the model server must be on this Mac (WAN endpoints and LM Link are blocked)"
            return
        }
        if isStreaming && !isSensitiveLocalModel(selectedModel) {
            stop()
        }
        if !isSensitiveLocalModel(selectedModel) {
            if let pick = selectableModels.first {
                selectedModel = pick.id
                status = sensitiveScope(pick.id) == .lan
                    ? "Sensitive mode: LAN-only model selected - stays on your local network"
                    : "Sensitive mode: on-device model selected"
            } else {
                selectedModel = ""
                status = "Sensitive mode: no on-device or LAN-only model available"
            }
        }
    }

    @Published var workspaceURL: URL
    private var client: LLMClient
    private var tools: ToolRegistry
    /// Shared across windows: all session writes serialize through one queue so
    /// multiple tabbed windows cannot interleave index/session files.
    private static let sessionIOQueue = DispatchQueue(label: "ai.cowcat.session.io")
    /// Main-actor-only ownership map: one window per session file. Weak owners
    /// let a closed window's claim expire instead of locking the session forever.
    private final class SessionClaim {
        weak var owner: ChatModel?
        init(_ owner: ChatModel) { self.owner = owner }
    }
    private static var sessionClaims: [String: SessionClaim] = [:]
    private var ownedSessionKeys: Set<String> = []
    private var runToken = UUID()
    /// AgentContext built once per run (keyed by runToken); see streamOnce.
    private var runContextCache: (token: UUID, text: String)?
    /// Router-suggested free/local model that took over after the selected
    /// model failed with exhausted provider credits; cleared at the next turn.
    private var billingFallbackModelId: String?
    /// Throttles dispatcher inbox polls (each is a router subprocess).
    private var lastInboxPoll = Date.distantPast
    /// Current chat title: the first-message fallback until the AI
    /// scan replaces it. Always stored at or under `ChatTitle.limit`.
    private var sessionTitle: String = ""
    /// True once this chat's title scan produced a title (or the title came from
    /// disk). A scan that fails or returns nothing leaves this false so the next
    /// turn retries, bounded by `titleScanAttempts`.
    private var titleScanDone = false
    private var titleScanAttempts = 0
    private var titleScanInFlight = false
    private var titleScanTask: Task<Void, Never>?
    /// Dispatcher jobs submitted by this conversation that have not been
    /// accepted or acknowledged yet; the idle watcher polls while non-empty.
    private var trackedDispatcherJobs: Set<String> = []
    /// A push handoff asked for a wake but could not run yet (the user was
    /// typing in the composer). The idle watcher keeps ticking until the wake
    /// can run instead of dropping it.
    private var dispatcherWakePending = false
    /// The idle completion watcher (one per pane, started on demand).
    private var dispatcherWatchTask: Task<Void, Never>?
    /// A claimed completion notice that could not be inserted yet because a
    /// turn started first; delivered on the next idle tick (claims held).
    private var heldDispatcherNotice:
        (delivery: DispatcherTools.PendingDelivery, identity: String)?
    /// Same-endpoint models that may review tool calls under Model-check;
    /// refreshed with the catalog (see refreshModels).
    private var reviewCandidates: [ToolReviewCandidate] = []
    /// Bumped whenever the active client changes; stale model refreshes drop out.
    private var clientGeneration = 0
    private var streamTask: Task<Void, Never>?
    /// Start time of the in-flight turn, used to record total work time.
    private var turnStartedAt: Date?
    /// First message index of the in-flight turn (so an error turn never
    /// annotates a reply from an earlier turn).
    private var turnStartIndex = 0
    /// 0 for the first model round of a user turn, 1+ after tool results. Used
    /// to tell the model to continue its answer instead of restarting it, and
    /// to drop an exact repeat of text already produced in this turn.
    private var toolRoundDepth = 0
    private var approvalContinuation: CheckedContinuation<Bool, Never>?
    private var approvalTimeoutTask: Task<Void, Never>?
    /// Workspaces already offered a master-memory grant in this turn, so a
    /// model that retries a refused call cannot prompt the user in a loop.
    private var memoryApprovalAsked: Set<String> = []
    private var saveTask: Task<Void, Never>?
    private var sensitiveCancellable: AnyCancellable?

    @Published private(set) var transcript: NSAttributedString = NSAttributedString()
    /// Right-hand activity panel: streamed thinking + full tool output (green).
    @Published private(set) var activityTranscript = NSAttributedString()
    /// Upper-right panel: compact dispatcher<->model protocol trace.
    @Published private(set) var dispatcherTranscript = NSAttributedString()
    /// Provider thinking stream for the current run.
    @Published private(set) var thinking = ""

    /// Per-pane text sizes, adjustable from the pane toolbar and persisted.
    /// Both panes use the same face; only size and colour differ.
    @Published var conversationTextSize: CGFloat =
        ChatModel.storedSize("CowcatAILeftFontSize") {
        didSet { ChatModel.storeSize(conversationTextSize, "CowcatAILeftFontSize")
                 invalidateActivityCache()
                 rebuildTranscriptCache(); rebuildActivity() }
    }
    @Published var activityTextSize: CGFloat =
        ChatModel.storedSize("CowcatAIRightFontSize") {
        didSet { ChatModel.storeSize(activityTextSize, "CowcatAIRightFontSize")
                 invalidateActivityCache(); rebuildActivity() }
    }
    @Published var dispatcherTextSize: CGFloat =
        ChatModel.storedSize("CowcatAIDispatcherFontSize", default: 12) {
        didSet { ChatModel.storeSize(dispatcherTextSize, "CowcatAIDispatcherFontSize")
                 rebuildDispatcherTranscript() }
    }
    /// Default reading size for conversation and thinking text: 20% larger
    /// than the original 20 pt default. The Dispatcher protocol trace stays at
    /// its terminal size unless the user changes it.
    nonisolated static let defaultTextSize: CGFloat = 24
    nonisolated static let textSizes: [Int] = [10, 12, 14, 16, 18, 20, 22, 24, 28, 32]

    private static func storedSize(_ key: String,
                                   default def: CGFloat = defaultTextSize) -> CGFloat {
        let value = UserDefaults.standard.double(forKey: key)
        return value >= 8 ? CGFloat(value) : def
    }

    private static func storeSize(_ size: CGFloat, _ key: String) {
        UserDefaults.standard.set(Double(size), forKey: key)
    }
    /// Transcript themes follow the user's CRTStyle setting: Soft CRT (warm
    /// off-white body, amber headings/links) by default, Full amber optional.
    static var conversationTheme: MarkdownTheme { CRTStyle.current.conversation }
    static var activityTheme: MarkdownTheme { CRTStyle.current.activity }
    private var transcriptCache = NSMutableAttributedString()
    private var messageEstimateCache: [Int] = []
    private var lastEstimateRefresh = Date.distantPast
    private var transcriptLastBlockRange: NSRange?
    private var renderedMessageCount = -1

    /// Token budget for the rendered transcript window (~heuristic estimate).
    /// Older messages are dropped whole (never split mid-message) past this.
    static let tokenBudget = 100_000

    /// Tuning knobs for the agent loop and the streaming/approval path. Named
    /// so the magic numbers have one home and one justification each; before
    /// this they were scattered literals in five methods.
    enum AgentTuning {
        /// Default cap on tool rounds in one user turn (each round is a full
        /// generation plus any tool executions). Prevents a loop that keeps
        /// asking to run tools forever; the user can lift it with the
        /// "Unlimited tool rounds" toggle (`ToolPreferences.unlimitedToolRounds`).
        static let maxToolRounds = 8

        /// True when the loop stopped because it used its last round on tool
        /// calls instead of producing a final answer. A cancelled/superseded
        /// run is not a limit hit, and an unlimited turn has no limit.
        static func reachedToolRoundLimit(rounds: Int, lastRoundHadCalls: Bool,
                                         cancelled: Bool,
                                         unlimited: Bool = false) -> Bool {
            !unlimited && !cancelled && rounds >= maxToolRounds && lastRoundHadCalls
        }

        /// User-visible notice for the stopped turn. The model cannot see
        /// this row (errors are excluded from history); a new user turn can
        /// continue from the tool output left in the transcript.
        static let toolRoundLimitMessage =
            "Stopped after \(maxToolRounds) tool rounds without a final answer. "
            + "Reply \"continue\" to keep working on the same request, or narrow the task."
        /// Flush text deltas to the transcript at most ~12 Hz.
        static let textFlushInterval = 0.08
        /// Flush provider thinking at most ~8 Hz.
        static let thinkingFlushInterval = 0.12
        /// Cap on the activity panel's thinking buffer.
        static let thinkingMaxChars = 200_000
        /// Route-inbox poll throttle per pane (a poll is a router subprocess).
        static let inboxPollInterval: TimeInterval = 10
        /// Headroom kept back from the request budget for chat-template tokens
        /// and estimation error, so a filled window never tips over the edge.
        static let promptSafetyMargin = 256
        /// Idle dispatcher watcher cadence while jobs are in flight. Keeps the
        /// primary informed without keeping the conversation busy.
        static let idleDispatchPoll: TimeInterval = 4
        /// Auto-deny an unanswered approval after 120 s.
        static let approvalTimeout: TimeInterval = 120
        /// Bound a model-check/review round to 45 s before self-review falls back.
        static let reviewTimeout: TimeInterval = 45
    }

    // MARK: - Transcript cache (incremental assembly)

    private var showToolCalls = ToolPreferences.shared.showToolCalls

    func setShowToolCalls(_ value: Bool) {
        guard showToolCalls != value else { return }
        showToolCalls = value
        refreshTranscript(force: true)
    }

    /// Publishes an immutable snapshot of the cache. MetalView skips
    /// re-feeding when the published object's identity is unchanged, and the
    /// cache is mutated in place between flushes - publishing the same
    /// instance froze the conversation pane for entire streams (text only
    /// appeared when the message count changed). The copy is bounded by the
    /// transcript window (~24k chars) and costs microseconds per flush.
    private func publishTranscript() {
        let out = NSMutableAttributedString(attributedString: transcriptCache)
        // An empty conversation stays blank; a lone end-of-output marker made
        // the pane look failed rather than empty.
        if !out.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(Self.endMarker(size: conversationTextSize,
                                      color: Self.conversationTheme.dim))
        }
        transcript = out
    }

    private static func endMarker(size: CGFloat, color: NSColor) -> NSAttributedString {
        let font = MarkdownRenderer.mono(max(9, size - 4))
        return NSAttributedString(string: "\n── end of output ──\n", attributes: [
            .font: font,
            .foregroundColor: color.withAlphaComponent(0.8),
            .paragraphStyle: TranscriptBuilder.lineStyle(
                lineHeight: font.pointSize * 1.4, spacingBefore: 4),
        ])
    }

    /// Re-render every pane after the user changes the typeface.
    func applyFontChange() {
        transcriptCache = NSMutableAttributedString()
        transcriptLastBlockRange = nil
        renderedMessageCount = -1
        messageEstimateCache = []
        refreshTranscript(force: true)
        rebuildActivity()
        rebuildDispatcherTranscript()
    }

    /// Internal (not private) so SelfTest can drive the streaming flush path.
    func refreshTranscript(force: Bool = false) {
        if messages.isEmpty {
            transcriptCache = NSMutableAttributedString()
            transcriptLastBlockRange = nil
            renderedMessageCount = -1
            publishTranscript()
            contextMessageTokens = 0
            // A session switch passes through the empty state. Keeping the old
            // estimate array made a same-length session reuse the previous
            // messages' sizes (and window decisions) until the next rebuild.
            messageEstimateCache = []
            estimateCache = [:]
            estimateFingerprint = (-1, nil)
            lastEstimateRefresh = .distantPast
            // The right-hand panes still need their headers and empty states.
            rebuildActivity()
            return
        }
        if force || renderedMessageCount != messages.count || transcriptLastBlockRange == nil {
            rebuildTranscriptCache()
        } else {
            updateLastTranscriptBlock()
        }
    }

    /// Per-message token estimates, recomputed only when the message set changes
    /// and at most twice a second for the growing streaming message.
    /// Recompute the cached prompt total from the same estimates the
    /// transcript window uses; called only when messages change.
    private func refreshContextTokens(forceLast: Bool = false) {
        contextMessageTokens = messageEstimates(forceLast: forceLast).reduce(0, +)
    }

    // Per-message estimates are a BUDGETING heuristic: they feed the transcript
    // window and the composer meter, not billing. Running the BPE tokenizer over
    // a 5k-message session cost hundreds of milliseconds on the main actor at
    // every rebuild (and still hundreds on the head-only variant), so the
    // estimate is now pure arithmetic: ~4 characters per token plus the message
    // overhead. Results are memoised per message id, so a window change or an
    // appended message only costs the new text.
    private var estimateCache: [UUID: Int] = [:]
    /// Identity of the array the estimate cache belongs to. Count alone is not
    /// enough: switching between two chats with the same message count used to
    /// pass the count check and reuse the previous chat's token sizes.
    private var estimateFingerprint: (count: Int, lastID: UUID?) = (-1, nil)

    private func messageEstimates(forceLast: Bool = false) -> [Int] {
        let rebuilt = messageEstimateCache.count != messages.count
            || estimateFingerprint.count != messages.count
            || estimateFingerprint.lastID != messages.last?.id
        if rebuilt {
            var next = [Int]()
            next.reserveCapacity(messages.count)
            for message in messages {
                if let cached = estimateCache[message.id] {
                    next.append(cached)
                    continue
                }
                let estimate = max(1, message.text.count / 4) + 6
                estimateCache[message.id] = estimate
                next.append(estimate)
            }
            // Keep the memo bounded to the live message set.
            if estimateCache.count > messages.count * 2 {
                let live = Set(messages.map(\.id))
                estimateCache = estimateCache.filter { live.contains($0.key) }
            }
            messageEstimateCache = next
            estimateFingerprint = (messages.count, messages.last?.id)
            lastEstimateRefresh = Date()
            return messageEstimateCache
        }
        if !messages.isEmpty,
           forceLast || Date().timeIntervalSince(lastEstimateRefresh) >= 0.5,
           let last = messages.last {
            let estimate = max(1, last.text.count / 4) + 6
            estimateCache[last.id] = estimate
            messageEstimateCache[messages.count - 1] = estimate
            lastEstimateRefresh = Date()
        }
        return messageEstimateCache
    }

    private func rebuildTranscriptCache() {
        let estimates = messageEstimates()
        let visible: [(message: Message, estimate: Int)] = zip(messages, estimates)
            .filter { message, _ in
                ToolVisibility.shouldDisplay(
                    role: message.role.rawValue,
                    text: message.text,
                    hasToolCalls: !message.toolCalls.isEmpty,
                    includeToolCalls: showToolCalls)
            }
            .map { ($0.0, $0.1) }
        let visibleMessages = visible.map(\.message)
        let (window, dropped) = TranscriptBuilder.windowed(
            messages: visibleMessages, tokenBudget: Self.tokenBudget,
            estimates: visible.map(\.estimate))
        let cache = NSMutableAttributedString()
        if dropped > 0 { cache.append(TranscriptBuilder.marker(size: conversationTextSize)) }
        let ordinals = toolOrdinals()
        var lastRange = NSRange(location: 0, length: 0)
        for message in window {
            let start = cache.length
            cache.append(TranscriptBuilder.block(for: message,
                                                 theme: Self.conversationTheme,
                                                 size: conversationTextSize,
                                                 panel: .conversation,
                                                 toolOrdinal: ordinals[message.id]))
            lastRange = NSRange(location: start, length: cache.length - start)
        }
        transcriptCache = cache
        transcriptLastBlockRange = lastRange
        renderedMessageCount = messages.count
        publishTranscript()
        refreshContextTokens()
        rebuildActivity()
    }

    /// Pane header rendered inside the transcript, so it can never collide
    /// with the Metal surface below it.
    private func header(_ title: String, theme: MarkdownTheme) -> NSAttributedString {
        NSAttributedString(string: "-- \(title) --\n", attributes: [
            .font: MarkdownRenderer.mono(12, weight: .bold),
            .foregroundColor: theme.accent,
        ])
    }

    /// Rebuilds the right-hand panel: current thinking text plus the tool log
    /// (windowed by characters so the GPU texture stays within bounds).
    ///
    /// The tool section and dispatcher trace only change when the message set
    /// does, so they are cached by (count, last id): a thinking-only flush
    /// must not re-render every tool block. While a turn streams, thinking is
    /// rendered as plain text - re-parsing the whole buffer as Markdown per
    /// flush was quadratic on long reasoning streams; the finished turn
    /// re-renders once with full styling.
    private var cachedToolSection: NSAttributedString?
    private var activityFingerprint: (count: Int, lastID: UUID?) =
        (-1, nil)

    private func rebuildActivity() {
        let out = NSMutableAttributedString()
        if !thinking.isEmpty {
            if isStreaming {
                out.append(NSAttributedString(string: thinking + "\n", attributes: [
                    .font: MarkdownRenderer.mono(max(11, activityTextSize - 2)),
                    .foregroundColor: Self.activityTheme.body,
                ]))
            } else {
                out.append(MarkdownRenderer.attributed(from: thinking,
                                                       baseSize: activityTextSize,
                                                       theme: Self.activityTheme))
            }
            out.append(NSAttributedString(string: "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 6)]))
        }
        let fingerprint = (count: messages.count, lastID: messages.last?.id)
        if cachedToolSection == nil
            || activityFingerprint.count != fingerprint.count
            || activityFingerprint.lastID != fingerprint.lastID {
            cachedToolSection = makeToolSection()
            activityFingerprint = fingerprint
            rebuildDispatcherTranscript()
        }
        if let section = cachedToolSection { out.append(section) }
        // An idle thinking pane stays blank: a lone "end of output" marker made
        // the panel look like a failed render instead of an empty one.
        if !out.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(Self.endMarker(size: activityTextSize,
                                      color: Self.activityTheme.dim))
        }
        activityTranscript = out
    }

    /// Font-size changes restyle every block, so the cached section built at
    /// the old size must be dropped.
    private func invalidateActivityCache() {
        cachedToolSection = nil
        activityFingerprint = (-1, nil)
    }

    private func makeToolSection() -> NSAttributedString {
        let out = NSMutableAttributedString()
        let tools = messages.filter { $0.role == .tool }
        var kept: [Message] = []
        var chars = 0
        for message in tools.reversed() {
            if !kept.isEmpty,
               chars + message.text.count > TranscriptBuilder.characterBudget / 2 {
                break
            }
            kept.append(message)
            chars += message.text.count
        }
        if kept.count < tools.count { out.append(TranscriptBuilder.marker(size: activityTextSize)) }
        let ordinals = toolOrdinals()
        for message in kept.reversed() {
            out.append(TranscriptBuilder.block(for: message,
                                               theme: Self.activityTheme,
                                               size: activityTextSize,
                                               panel: .activity,
                                               toolOrdinal: ordinals[message.id]))
        }
        return out
    }

    /// Tool ordinals over the whole message list, memoised by message-set
    /// fingerprint: the streaming flush path used to rebuild this dictionary
    /// on every 80 ms tick.
    private var ordinalsCache: [UUID: Int] = [:]
    private var ordinalsFingerprint: (count: Int, lastID: UUID?) = (-1, nil)

    private func toolOrdinals() -> [UUID: Int] {
        if ordinalsFingerprint.count == messages.count,
           ordinalsFingerprint.lastID == messages.last?.id {
            return ordinalsCache
        }
        ordinalsCache = TranscriptBuilder.toolOrdinals(messages)
        ordinalsFingerprint = (messages.count, messages.last?.id)
        return ordinalsCache
    }

    /// Thinking text that arrived since the last activity flush.
    private var pendingThinking = ""
    private var lastThinkingFlush = Date.distantPast

    private func flushThinking() {
        guard !pendingThinking.isEmpty else { return }
        thinking += pendingThinking
        pendingThinking = ""
        if thinking.count > AgentTuning.thinkingMaxChars {
            thinking = String(thinking.suffix(150_000))
        }
        rebuildActivity()
    }

    /// Compact trace of dispatcher exchanges: submit / poll / result lines.
    private func rebuildDispatcherTranscript() {
        let exchanges = messages.filter {
            $0.role == .tool && DispatcherLog.isDispatcherTool($0.toolName)
        }
        let out = NSMutableAttributedString()
        if exchanges.isEmpty {
            // An empty trace pane is the honest picture: the banner above it
            // already names the pane, so a "nothing here yet" line only adds
            // noise before the first delegation.
            dispatcherTranscript = NSAttributedString()
            return
        }
        // Bound the trace: the last 60 exchanges are plenty to see flow.
        let recent = exchanges.suffix(60)
        if recent.count < exchanges.count {
            out.append(TranscriptBuilder.marker(size: dispatcherTextSize))
        }
        for message in recent {
            guard let line = DispatcherLog.line(toolName: message.toolName,
                                                text: message.text) else { continue }
            out.append(NSAttributedString(
                string: line + "\n",
                attributes: [.font: MarkdownRenderer.mono(dispatcherTextSize),
                             .foregroundColor: Self.activityTheme.body]))
        }
        out.append(Self.endMarker(size: dispatcherTextSize,
                                  color: Self.activityTheme.dim))
        dispatcherTranscript = out
    }

    /// Only the last (streaming) message changed: re-render just that block.
    private func updateLastTranscriptBlock() {
        guard let last = messages.last,
              ToolVisibility.shouldDisplay(
                role: last.role.rawValue, text: last.text,
                hasToolCalls: !last.toolCalls.isEmpty,
                includeToolCalls: showToolCalls),
              let range = transcriptLastBlockRange,
              range.location + range.length <= transcriptCache.length else {
            rebuildTranscriptCache()
            return
        }
        transcriptCache.deleteCharacters(in: range)
        // While tokens stream in, render plain text: a full Markdown parse of the
        // growing message on every flush is quadratic. The finished message is
        // re-rendered with Markdown once streaming ends.
        let block = NSMutableAttributedString(attributedString:
            TranscriptBuilder.block(for: last, markdown: !isStreaming,
                                    theme: Self.conversationTheme,
                                    size: conversationTextSize,
                                    panel: .conversation,
                                    toolOrdinal: toolOrdinals()[last.id]))
        // Terminal-style block cursor: a single blinking underscore while the
        // model is streaming (the flush cadence supplies the redraws).
        if isStreaming, Int(Date().timeIntervalSince1970 * 2).isMultiple(of: 2) {
            let font = MarkdownRenderer.mono(conversationTextSize)
            block.append(NSAttributedString(string: "_", attributes: [
                .font: font,
                .foregroundColor: Self.conversationTheme.body,
                .paragraphStyle: TranscriptBuilder.lineStyle(
                    lineHeight: font.pointSize * 1.4),
            ]))
        }
        transcriptCache.append(block)
        transcriptLastBlockRange = NSRange(location: range.location, length: block.length)
        publishTranscript()
        // The streaming message is part of the context total too: update the
        // meter as text arrives instead of only when the turn finishes.
        refreshContextTokens(forceLast: true)
    }

    init() {
        let resolvedWorkspace = WorkspaceLocation.resolve()
        workspaceURL = resolvedWorkspace
        workspaceName = resolvedWorkspace.lastPathComponent
        MemoryAccess.activeWorkspaceURL = resolvedWorkspace

        // Startup stays fast: only local + persisted custom workspaces here.
        // LM Link discovery spawns the `lms` CLI, so it runs asynchronously
        // (ContentView .task -> refreshWorkspaces) and never blocks launch.
        var all = [WorkspaceStore.localWorkspace()]
        all += WorkspaceStore.customWorkspaces()
        all += WorkspaceStore.cachedLinkWorkspaces()
        workspaces = all
        let wanted = WorkspaceStore.activeID()
        let active = all.first(where: { $0.id == wanted }) ?? all[0]
        activeWorkspaceID = active.id
        let baseString: String
        switch active.kind {
        case .remoteHTTP:
            baseString = WorkspaceStore.chatBase(for: active.baseURL)
                ?? AppSettings.defaultBaseURL
        default:
            baseString = WorkspaceStore.chatBase(for: AppSettings.serverURLString())
                ?? AppSettings.defaultBaseURL
        }
        client = LLMClient(baseURL: URL(string: baseString)!)
        tools = ToolRegistry(workspace: resolvedWorkspace)
        if active.kind == .ssh, let config = active.sshConfig {
            tools = ToolRegistry(ssh: config)
        }
        sensitiveCancellable = NotificationCenter.default.publisher(
            for: RouterControlSettings.sensitiveModeDidChange)
            .sink { [weak self] _ in
                // RouterControlSettings is @MainActor, so every post (and this
                // sink) is on the main actor. Reconcile synchronously inside
                // the toggle so the model capsule and the Dispatch row never
                // render a half-switched state between the toggle and the
                // follow-up task.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if RouterControlSettings.sensitiveModeEnabled() {
                        self.applySensitiveMode()
                    } else {
                        // A refresh while Sensitive was on left Gemini and
                        // open-network rows out of the catalog; reload so the
                        // picker offers them again the moment Sensitive is off.
                        Task { await self.refreshModels() }
                    }
                }
            }
        // One-time move of the old Keychain item into the dispatcher's 0600
        // file. Deferred so the app is fully up before the explanation appears.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            APIKeyStore.migrateLegacyKeychainIfNeeded()
        }
        migrateLegacyBaseDirectoryIfNeeded()
        migrateLegacySessionsIfNeeded()
        loadIndex()
        if !sessions.isEmpty {
            loadAvailableSession()
        } else if activeWorkspaceID != "local" {
            // Selected remote workspace has no history here; prefer the local
            // workspace's existing sessions instead of showing an empty pane.
            let localEntries = sessionEntries(workspaceID: "local")
            activeWorkspaceID = "local"
            WorkspaceStore.setActiveID("local")
            sessions = localEntries
            loadAvailableSession()
        } else {
            newSession()
        }
        // Persisted Sensitive mode applies from the first moment the pane
        // exists: never start the primary agent on a non-local workspace/model.
        if RouterControlSettings.sensitiveModeEnabled() {
            applySensitiveMode()
        }
    }

    func changeWorkspaceFolder(_ url: URL) {
        let target = url.standardizedFileURL
        guard target.path != workspaceURL.path else { return }
        if isStreaming { stop() }
        resetDispatcherTracking()
        saveCurrent()
        WorkspaceLocation.setPath(target)
        workspaceURL = target
        workspaceName = target.lastPathComponent
        MemoryAccess.activeWorkspaceURL = target
        tools = makeTools(for: activeWorkspace)
        sessions = []
        currentSessionId = ""
        resetChatTitle()
        messages = []
        migrateLegacyBaseDirectoryIfNeeded()
        migrateLegacySessionsIfNeeded()
        loadIndex()
        loadAvailableSession()
        refreshTranscript()
        status = "workspace folder: \(target.path)"
    }

    /// Chats for any workspace id, without switching to it (used by the
    /// Machine -> workspace -> chat dropdown menu).
    func sessions(forWorkspaceID id: String) -> [SessionIndexEntry] {
        sessionEntries(workspaceID: id)
    }

    private func sessionEntries(workspaceID: String) -> [SessionIndexEntry] {
        let idx = stateDir(workspaceID: workspaceID).appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: idx),
              let decoded = try? JSONDecoder().decode([SessionIndexEntry].self,
                                                      from: data) else { return [] }
        return decoded.sorted { $0.updated > $1.updated }
    }

    // MARK: - Workspaces

    var activeWorkspace: Workspace {
        workspaces.first(where: { $0.id == activeWorkspaceID })
            ?? WorkspaceStore.localWorkspace()
    }

    var researchBackend: WorkspaceBackend {
        if activeWorkspace.kind == .ssh, let config = activeWorkspace.sshConfig {
            return SSHBackend(config: config)
        }
        return LocalBackend(workspace: workspaceURL)
    }

    private func makeTools(for workspace: Workspace) -> ToolRegistry {
        if workspace.kind == .ssh, let config = workspace.sshConfig {
            return ToolRegistry(ssh: config)
        }
        return ToolRegistry(workspace: workspaceURL)
    }

    func refreshWorkspaces() async {
        var all = [WorkspaceStore.localWorkspace()]
        all += WorkspaceStore.customWorkspaces()
        // Discovery through the async process runner (no busy-wait).
        let links = await WorkspaceStore.discoverLinkDevices()
        if !links.isEmpty {
            WorkspaceStore.saveCachedLinkWorkspaces(links)
        }
        // Fall back to the last known LM Link devices if discovery is briefly
        // unavailable, so remote workspaces never vanish from the switcher.
        all += links.isEmpty ? WorkspaceStore.cachedLinkWorkspaces() : links
        // Probe remote endpoints in parallel, not serially. Keyed servers
        // (llama-swap) get their Bearer token from the dispatcher.
        let router = RouterClient()
        await withTaskGroup(of: (Int, Bool, Int).self) { group in
            for (index, ws) in all.enumerated() where ws.kind == .remoteHTTP {
                group.addTask {
                    let token = await router?.endpointKey(for: ws.baseURL)
                    let result = await WorkspaceStore.probe(base: ws.baseURL,
                                                           bearerToken: token)
                    return (index, result.online, result.models)
                }
            }
            for await (index, online, models) in group {
                all[index].online = online
                all[index].modelCount = models
            }
        }
        workspaces = all
        let storedID = WorkspaceStore.activeID()
        if !all.contains(where: { $0.id == activeWorkspaceID }) {
            if all.contains(where: { $0.id == storedID }) {
                // The persisted link/remote workspace appeared after discovery.
                switchWorkspace(storedID)
            } else {
                activeWorkspaceID = "local"
                WorkspaceStore.setActiveID("local")
            }
        }
    }

    func switchWorkspace(_ id: String) {
        guard id != activeWorkspaceID,
              let ws = workspaces.first(where: { $0.id == id }) else { return }
        if RouterControlSettings.sensitiveModeEnabled() {
            let base: URL?
            switch ws.kind {
            case .remoteHTTP:
                base = URL(string: WorkspaceStore.chatBase(for: ws.baseURL) ?? ws.baseURL)
            default:
                base = URL(string: WorkspaceStore.chatBase(for: AppSettings.serverURLString())
                           ?? AppSettings.serverURLString())
            }
            if !SensitiveModePolicy.allowsWorkspace(ws.kind, baseURL: base) {
                status = "Sensitive mode: WAN endpoints and LM Link are blocked; use This Mac or a LAN-only server"
                return
            }
        }
        if isStreaming { stop() }   // never append a live stream to another workspace
        resetDispatcherTracking()
        saveCurrent()
        activeWorkspaceID = id
        RouterClient.workspaceID = RouterClient.sanitizedWorkspaceID(id)
        WorkspaceStore.setActiveID(id)
        releaseSessionClaims()
        clientGeneration += 1
        sessions = []
        currentSessionId = ""
        resetChatTitle()
        selectedModel = ""
        messages = []
        loadIndex()
        loadAvailableSession()
        // A restored linked-device session may have last used a cloud model.
        // Clear it so refreshModels() applies the device-first default instead
        // of treating that restored cloud id as a valid device selection.
        if ws.kind == .linkDevice { selectedModel = "" }
        switch ws.kind {
        case .remoteHTTP:
            if let base = WorkspaceStore.chatBase(for: ws.baseURL),
               let url = URL(string: base) {
                client = LLMClient(baseURL: url)
                serverURLString = base
                status = "remote workspace: \(ws.name)"
            } else {
                status = "invalid remote workspace URL"
            }
        case .ssh:
            let local = WorkspaceStore.chatBase(for: AppSettings.serverURLString())
                ?? AppSettings.defaultBaseURL
            client = LLMClient(baseURL: URL(string: local)!)
            serverURLString = local
            if let cfg = ws.sshConfig {
                status = "ssh workspace: \(cfg.user)@\(cfg.host):\(cfg.root)"
            } else {
                status = "ssh workspace misconfigured"
            }
        default:
            let local = WorkspaceStore.chatBase(for: AppSettings.serverURLString())
                ?? AppSettings.defaultBaseURL
            client = LLMClient(baseURL: URL(string: local)!)
            serverURLString = local
            status = ws.kind == .linkDevice
                ? "linked workspace: \(ws.name) - models via LM Studio bridge"
                : "connected"
        }
        tools = makeTools(for: ws)
        Task { await refreshModels() }
    }

    @discardableResult
    func addSSHWorkspace(name: String, user: String, host: String,
                         port: Int, root: String) -> String? {
        let trimmedUser = user.trimmingCharacters(in: .whitespaces)
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        guard !trimmedUser.isEmpty, !trimmedHost.isEmpty else {
            // The Settings form shows this inline; a rejected draft must not
            // overwrite the live connection status.
            return nil
        }
        var custom = WorkspaceStore.customWorkspaces()
        let ws = Workspace(id: "ssh-" + String(UUID().uuidString.prefix(8)).lowercased(),
                           name: name.trimmingCharacters(in: .whitespaces).isEmpty
                               ? trimmedHost : name,
                           kind: .ssh, baseURL: "", deviceIdentifier: nil,
                           loadedModels: [], online: nil, modelCount: nil)
        var configured = ws
        configured.sshUser = trimmedUser
        configured.sshHost = trimmedHost
        configured.sshPort = port > 0 ? port : 22
        configured.sshRoot = root.trimmingCharacters(in: .whitespaces).isEmpty
            ? "~" : root
        custom.append(configured)
        WorkspaceStore.saveCustom(custom)
        Task {
            await refreshWorkspaces()
            switchWorkspace(configured.id)
        }
        return configured.id
    }

    @discardableResult
    func addRemoteWorkspace(name: String, url: String) -> String? {
        guard let base = EndpointInput.normalizedBase(url) else {
            // Callers show the rejected draft inline.
            return nil
        }
        // Double-click / double-submit: an endpoint that is already a workspace
        // resolves to that workspace instead of a duplicate entry.
        if let existing = ChatModel.matchingWorkspaceID(for: base, in: workspaces) {
            switchWorkspace(existing)
            return existing
        }
        var custom = WorkspaceStore.customWorkspaces()
        let ws = Workspace(id: "remote-" + String(UUID().uuidString.prefix(8)).lowercased(),
                           name: name.trimmingCharacters(in: .whitespaces).isEmpty
                               ? "Remote" : name,
                           kind: .remoteHTTP, baseURL: base,
                           deviceIdentifier: nil, loadedModels: [],
                           online: nil, modelCount: nil)
        custom.append(ws)
        WorkspaceStore.saveCustom(custom)
        Task {
            await refreshWorkspaces()
            switchWorkspace(ws.id)
        }
        return ws.id
    }

    func removeWorkspace(id: String) {
        // SSH workspaces are stored with an `ssh-` id; HTTP remotes with
        // `remote-`. Accept both so every saved custom workspace is removable.
        guard id.hasPrefix("remote-") || id.hasPrefix("ssh-") else { return }
        var custom = WorkspaceStore.customWorkspaces()
        custom.removeAll { $0.id == id }
        WorkspaceStore.saveCustom(custom)
        if activeWorkspaceID == id { switchWorkspace("local") }
        Task { await refreshWorkspaces() }
    }

    // MARK: - Models

    var geminiKeyAvailable: Bool { RouterClient.isAvailable }

    /// Rough prompt size for the next request, shown in the input bar. Uses the
    /// same estimator the transcript window uses, so the number moves with the
    /// conversation without a second tokenizer pass.
    /// Prompt size shown next to the composer. Computed from a cached
    /// message total (refreshed when the transcript rebuilds) plus a cheap
    /// character heuristic for the text being typed - the previous version ran
    /// the BPE tokenizer over the whole 5k-message session on every keystroke
    /// and pinned a core while typing.
    var contextEstimate: Int {
        contextMessageTokens + (input.isEmpty ? 0 : max(1, input.count / 4))
    }

    /// The latest user text, matching how Copilot Auto keys its selection
    /// cache (`LLMClient.streamCopilotAuto`). Used only to look up the cached
    /// selection's real context metadata.
    private var copilotAutoPrompt: String {
        messages.last(where: { $0.role == .user })?.text ?? ""
    }

    /// The model's true context window, when the provider publishes one.
    ///
    /// Every catalog carries its own window: local/LAN inventories report
    /// `maxContextLength`, open-network rows their provider's context, Gemini
    /// rows the registry's input limit, and Copilot its per-model window
    /// (including the model its Auto router picked). `nil` means genuinely
    /// unknown - the caller then sizes the request from the shared 32k
    /// default instead of a per-provider guess, so the meter, the trimmer and
    /// the provider all agree on one number.
    func modelWindow(for modelID: String) -> Int? {
        if let model = models.first(where: { $0.id == modelID }),
           let context = model.contextLength, context > 0 {
            return context
        }
        let (provider, name) = AppModel.parse(modelID)
        if provider == .copilot, name.caseInsensitiveCompare("auto") == .orderedSame,
           let selection = CopilotAuto.cachedSelection(forPrompt: copilotAutoPrompt),
           let context = selection.contextLength, context > 0 {
            return context
        }
        return nil
    }

    /// Provider-published reply ceiling for one model id, when the catalog or
    /// a cached Copilot Auto selection carries one.
    private func modelMaxOutputTokens(for modelID: String) -> Int? {
        if let model = models.first(where: { $0.id == modelID }),
           let maxOut = model.maxOutputTokens, maxOut > 0 {
            return maxOut
        }
        let (provider, name) = AppModel.parse(modelID)
        if provider == .copilot, name.caseInsensitiveCompare("auto") == .orderedSame,
           let selection = CopilotAuto.cachedSelection(forPrompt: copilotAutoPrompt),
           let maxOut = selection.maxOutputTokens, maxOut > 0 {
            return maxOut
        }
        return nil
    }

    /// True for hosted providers (Gemini, LM Studio Cloud, HF, OpenRouter,
    /// public remote endpoints). Local, LM Link, private-LAN, and
    /// unknown-origin LM Studio models run on your own hardware and are not
    /// cloud models.
    func isCloudModel(_ modelID: String) -> Bool {
        let (provider, name) = AppModel.parse(modelID)
        if provider == .gemini || provider == .copilot { return true }
        if name.hasPrefix("cloud:") || name.hasPrefix("open:") { return true }
        if let model = models.first(where: { $0.id == modelID }),
           case .remoteEndpoint(let host) = model.origin {
            return !ModelTaxonomy.isPrivateHost(host)
        }
        return false
    }

    /// Prompt-token budget for one request, whatever the provider.
    ///
    /// A published window is filled minus room for the model's own reply, so a
    /// normal turn's tool output fits instead of being trimmed against an
    /// arbitrary default; a window no provider publishes falls back to the
    /// shared 32k default (`CloudContextLimit.unknownModelWindow`). The cloud
    /// context pulldown still caps cloud requests below their window, and local
    /// and LAN models stay exempt from it - they answer to their own hardware.
    func promptBudget(for modelID: String) -> Int {
        CloudContextLimit.promptBudget(
            window: modelWindow(for: modelID),
            limit: isCloudModel(modelID) ? CloudContextLimit.stored() : 0,
            maxOutputTokens: modelMaxOutputTokens(for: modelID))
    }

    /// Denominator of the context meter: the tokens a request may actually
    /// carry, which is `promptBudget`, never the raw window.
    ///
    /// The meter used to divide by the model's window (49.2K for a LAN model,
    /// 1M for Gemini Auto) while the request was capped at 20K, so a long
    /// conversation read as "170% of the window" while the pipeline was
    /// silently dropping three quarters of it. A meter that says one number and
    /// a trimmer that uses another is worse than no meter.
    var selectedModelContextLength: Int {
        promptBudget(for: selectedModel)
    }

    /// True when this Mac's LM Studio endpoint is the thing that serves the
    /// selected model. Cloud routes and LAN/llama-swap models the dispatcher
    /// drives do not, so that endpoint going down must not paint the pane
    /// Offline while those models answer normally.
    var selectedModelUsesLocalServer: Bool {
        if isCloudModel(selectedModel) { return false }
        let (provider, name) = AppModel.parse(selectedModel)
        let origin = models.first {
            $0.id == AppModel.qualify(provider: provider, name: name)
        }?.origin
        // The full id is tested, not the parsed name: a llamaswap id keeps its
        // provider prefix only in the qualified form.
        return !AppModel.routesViaDispatcher(selectedModel, origin: origin,
                                             localBase: client.baseURL)
    }

    /// Sum of per-message token estimates, rebuilt with the transcript window.
    private(set) var contextMessageTokens = 0

    func refreshModels() async {
        clientGeneration += 1
        let generation = clientGeneration
        let workspace = activeWorkspace
        // Keyed remote workspace: resolve the Bearer token through the
        // dispatcher so model lists and chat streams authenticate.
        if workspace.kind == .remoteHTTP, let router = RouterClient() {
            let token = await router.endpointKey(for: workspace.baseURL)
            guard generation == clientGeneration else { return }
            client.bearerToken = token
        } else {
            // Never carry a keyed workspace's token onto a local/LM Link client.
            client.bearerToken = nil
        }
        let activeClient = client
        var inventory: [LMSModelInfo] = []
        var sources = LMSModelSources(link: nil)
        if workspace.kind != .remoteHTTP,
           let snapshot = await LMSInventory.load() {
            inventory = snapshot.models
            sources = snapshot.sources
        }
        RouterClient.workspaceID = RouterClient.sanitizedWorkspaceID(workspace.id)
        var catalog: [AppModel] = []
        // A dead local HTTP server must not blank linked-device workspaces:
        // their models come from link status + `lms ls` inventory, which work
        // without the server. Treat a failed endpoint list as "no live ids"
        // and keep building the catalog from inventory.
        let live = try? await activeClient.listModels()
        var ids = live ?? []
        guard generation == clientGeneration else { return }
        if workspace.kind != .remoteHTTP {
            // The endpoint list can lag the on-disk inventory (and some
            // servers only report loaded/aggregated models). Union in
            // everything `lms ls` knows about so downloads never vanish.
            for info in inventory where !ids.contains(info.modelKey) {
                ids.append(info.modelKey)
            }
        }
        ids = Self.scopedModelIDs(ids: ids, workspace: workspace, sources: sources,
                                  inventory: inventory)
        let origins = Self.originsForModels(
            ids: ids, inventory: inventory, sources: sources, workspace: workspace)
        let contexts = Dictionary(inventory.compactMap { info -> (String, Int)? in
            guard let context = info.maxContextLength, context > 0 else { return nil }
            return (info.modelKey, context)
        }, uniquingKeysWith: { first, _ in first })
        catalog = ids.filter { !$0.contains("embedding") }.map {
            AppModel.lmStudio(name: $0, origin: origins[$0] ?? .unknown,
                              contextLength: contexts[$0])
        }
        status = live == nil
            ? ChatModel.offlineStatus(workspaceKind: workspace.kind,
                                      routerAvailable: RouterClient.isAvailable)
            : (workspace.kind == .linkDevice && catalog.isEmpty
                ? "no models loaded on \(workspace.name) - load one in LM Studio"
                : "connected")
        guard generation == clientGeneration else { return }
        // Local/LAN models the dispatcher knows about (llama-swap servers and
        // LM Studio devices) are not on this endpoint's /v1/models. Merge them
        // so the provider-gated picker lists every provider the bottom strip
        // reports; selecting one routes through the dispatcher's openai-call.
        if let router = RouterClient(),
           let routed = try? await router.listRoutedModels() {
            let localMachineAvailable = !inventory.isEmpty
                || (workspace.kind != .remoteHTTP && live != nil)
            catalog += RoutedCatalog.localAndLAN(
                entries: routed,
                existing: catalog,
                localMachineAvailable: localMachineAvailable,
                activeWorkspaceName: workspace.name)
            guard generation == clientGeneration else { return }
        }
        if !RouterControlSettings.sensitiveModeEnabled() {
            catalog += await ModelCatalog.geminiModels(using: RouterClient())
            // GitHub Copilot models appear when a token is resolvable (gh CLI
            // login or GH_TOKEN); with no login the list is empty and the
            // provider simply stays out of the picker.
            catalog += await ModelCatalog.copilotModels()
            // Open LLM models join the picker only when the user enabled the
            // toggle; the router already hides ones whose endpoint key is
            // missing, so a key-required model stays out until its key exists.
            if RouterControlSettings.openNetModelsEnabled(),
                let router = RouterClient(),
                let openNet = try? await router.listOpenNetModels() {
                catalog += openNet.map {
                    AppModel.openNetwork(id: $0.id, endpoint: $0.endpoint,
                                         name: $0.name,
                                         contextLength: $0.context,
                                         maxOutputTokens: $0.maxOutput,
                                         supportsTools: $0.supportsTools)
                }
            }
        }
        models = Self.dedupeModels(catalog)
        // Reviewer pool for the Model-check policy: same-endpoint, non-cloud
        // chat models with inventory sizes where the workspace has them. Open
        // models are excluded (they are external, not candidate reviewers).
        reviewCandidates = catalog
            .filter { $0.provider == .lmstudio && !$0.isLMStudioCloud
                      && !$0.id.hasPrefix("open:")
                      && !$0.name.lowercased().contains("embedding")
                      && (!RouterControlSettings.sensitiveModeEnabled()
                          || SensitiveModePolicy.allows(
                              modelID: $0.id, models: catalog,
                              workspaceKind: workspace.kind,
                              baseURL: activeClient.baseURL)) }
            .map { model in
                ToolReviewCandidate(
                    modelID: model.id,
                    name: model.name,
                    label: model.label,
                    origin: model.origin,
                    sizeBytes: inventory.first { $0.modelKey == model.name }?
                        .sizeBytes)
            }
        if RouterControlSettings.sensitiveModeEnabled() {
            let workspaceOK = SensitiveModePolicy.allowsWorkspace(
                workspace.kind, baseURL: activeClient.baseURL)
            if !workspaceOK {
                selectedModel = ""
                status = "sensitive mode: WAN endpoints and LM Link are blocked"
            } else {
                if !SensitiveModePolicy.allows(modelID: selectedModel,
                                               models: catalog,
                                               workspaceKind: workspace.kind,
                                               baseURL: activeClient.baseURL) {
                    selectedModel = catalog.first(where: {
                        SensitiveModePolicy.allows(
                            modelID: $0.id, models: catalog,
                            workspaceKind: workspace.kind,
                            baseURL: activeClient.baseURL)
                    })?.id ?? ""
                }
                let lanSelected = !selectedModel.isEmpty
                    && SensitiveModePolicy.scope(
                        modelID: selectedModel, models: catalog,
                        workspaceKind: workspace.kind,
                        baseURL: activeClient.baseURL) == .lan
                if selectedModel.isEmpty {
                    status = "sensitive mode: no on-device or LAN-only model available"
                } else if status == "connected" {
                    status = lanSelected
                        ? "connected (sensitive: LAN-only model - stays on your local network)"
                        : "connected (sensitive: on-device only)"
                }
            }
        } else if selectedModel.isEmpty || !catalog.contains(where: { $0.id == selectedModel }) {
            // On a linked device, prefer that device's own models - never
            // silently fall back to a This-Mac model after a device switch.
            // Never auto-select an open model: those are opt-in and external.
            let onMachine = catalog.first(where: { !$0.id.hasPrefix("open:") })?.id
            selectedModel = (workspace.kind == .linkDevice ? onMachine : nil)
                ?? catalog.first(where: { $0.id.hasPrefix("lmstudio:qwen3-14b") })?.id
                ?? onMachine ?? ""
        }
    }

    /// One picker row per model id. The catalog merges live listings,
    /// `lms ls` inventory and the dispatcher overlay; the same id can arrive
    /// from two sources, which used to render as two identical dropdown rows.
    nonisolated static func dedupeModels(_ models: [AppModel]) -> [AppModel] {
        var seen = Set<String>()
        return models.filter { seen.insert($0.id).inserted }
    }

    /// A linked-device workspace exposes only that device's own models, so
    /// switching devices actually changes what chat runs on. The link status
    /// reports each peer's currently loaded models - the ones routable
    /// through the local bridge. Falls back to the cached workspace entry if
    /// the live link status is briefly unavailable.
    nonisolated static func scopedModelIDs(ids: [String], workspace: Workspace,
                                           sources: LMSModelSources,
                                           inventory: [LMSModelInfo] = []) -> [String] {
        guard workspace.kind == .linkDevice else { return ids }
        let deviceModels: Set<String>
        if let ident = workspace.deviceIdentifier,
           let loaded = sources.loadedModelsByDevice[ident], !loaded.isEmpty {
            deviceModels = Set(loaded)
        } else {
            deviceModels = Set(workspace.loadedModels)
        }
        if !deviceModels.isEmpty {
            return ids.filter { deviceModels.contains($0) }
        }
        // Nothing loaded on the peer (or link status unavailable): show all of
        // that device's inventory so the picker is never silently empty; LM
        // Studio loads models on demand when chat requests them.
        guard let ident = workspace.deviceIdentifier else { return [] }
        let owned = Set(inventory.filter {
            $0.deviceIdentifier == ident
        }.map(\.modelKey))
        return ids.filter { owned.contains($0) }
    }

    nonisolated static func originsForModels(ids: [String], inventory: [LMSModelInfo],
                                 sources: LMSModelSources,
                                 workspace: Workspace) -> [String: ModelOrigin] {
        if workspace.kind == .remoteHTTP {
            // ModelTaxonomy classifies an endpoint by reading this origin name
            // as a host. Use the URL host, not the workspace label: a label
            // like "llama.cpp · 192.168.1.190" is not a host and would file
            // the entire LAN workspace under Provider.
            let host = URLComponents(string: workspace.baseURL)?.host ?? workspace.name
            return Dictionary(uniqueKeysWithValues: ids.map {
                ($0, .remoteEndpoint(name: host))
            })
        }
        let grouped = Dictionary(grouping: inventory, by: \.modelKey)
        var result: [String: ModelOrigin] = [:]
        for id in ids {
            guard let candidates = grouped[id], !candidates.isEmpty else {
                result[id] = .unknown
                continue
            }
            let origins = Set(candidates.map {
                sources.origin(forDeviceIdentifier: $0.deviceIdentifier)
            })
            result[id] = origins.count == 1 ? origins.first : .unknown
        }
        return result
    }

    @discardableResult
    func saveServerURL(_ value: String) -> Bool {
        // http(s) only, no embedded credentials.
        guard let base = WorkspaceStore.chatBase(for: value),
              let url = URL(string: base) else {
            // Callers surface the rejected draft inline. Rejecting it must not
            // touch the live connection status or the saved server URL.
            return false
        }
        AppSettings.saveServerURL(base)
        serverURLString = base
        client = LLMClient(baseURL: url)
        clientGeneration += 1
        Task { await refreshModels() }
        return true
    }

    // MARK: - Agent loop

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming else { return }
        guard !selectedModel.isEmpty else {
            status = "pick a model first"
            return
        }
        if let violation = sensitiveModeViolation() {
            status = "error: \(violation)"
            return
        }
        if let violation = sensitiveContentViolation() {
            status = "error: \(violation)"
            return
        }
        input = ""
        // A new turn always follows its output from the start, even if the
        // pane was detached to read earlier text.
        resetPaneScroll()
        messages.append(Message(role: .user, text: text))
        // Name the chat the moment it has a first message, so the chat list and
        // the pane bar never show a row of identical placeholders while the
        // naming scan is still pending. The scan refines it after the reply.
        let placeholder = sessionTitle.isEmpty || sessionTitle == "New Chat"
            || sessionTitle == "New session"
        if placeholder {
            sessionTitle = ChatTitle.fromFirstUserMessage(text)
            // Persist it now, not at the end of the turn: the chat list should
            // stop showing a placeholder the moment the chat has a message.
            saveCurrentDebounced()
        }
        refreshTranscript()
        runAgent()
    }

    func regenerate() {
        guard !isStreaming,
              messages.contains(where: { $0.role == .user && !$0.isNotice }),
              !selectedModel.isEmpty else { return }
        if let violation = sensitiveModeViolation() {
            status = "error: \(violation)"
            return
        }
        if let violation = sensitiveContentViolation() {
            status = "error: \(violation)"
            return
        }
        while let last = messages.last, last.role == .assistant || last.role == .tool {
            messages.removeLast()
        }
        resetPaneScroll()
        refreshTranscript()
        runAgent()
    }

    func stop() {
        runToken = UUID()          // invalidate in-flight tool results
        streamTask?.cancel()
        streamTask = nil
        if approvalContinuation != nil {
            pendingApproval = nil
            approvalContinuation?.resume(returning: false)
            approvalContinuation = nil
            approvalTimeoutTask?.cancel()
            approvalTimeoutTask = nil
        }
        isStreaming = false
        status = "stopped"
        if let last = messages.last, last.role == .assistant,
           last.text.isEmpty, last.toolCalls.isEmpty {
            messages.removeLast()
        }
        if let started = turnStartedAt {
            stampTurnReply(started: started)
            turnStartedAt = nil
        }
        refreshTranscript()
        saveCurrentDebounced()
        ensureDispatcherWatch()
    }

    func approve() { resolveApproval(true) }
    func deny() { resolveApproval(false) }

    /// Approve and remember the tool for future sessions - recorded before the
    /// decision is resumed, so the call that triggered the prompt runs too.
    func approveAlways() {
        // A memory prompt grants a workspace, not a tool; "always" has no
        // meaning there and must not be able to widen a grant.
        if case .tool = pendingApproval?.kind, let tool = pendingApproval?.call.name {
            ToolPreferences.shared.allowAlways(tool)
        }
        resolveApproval(true)
    }

    private func resolveApproval(_ approved: Bool) {
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil
        pendingApproval = nil
        guard let cont = approvalContinuation else { return }  // no double-resume
        approvalContinuation = nil
        cont.resume(returning: approved)
    }

    /// Keep the dispatcher's controller identity aligned with the conversation
    /// this pane owns so handoff completions land here and nowhere else.
    private func syncDispatcherIdentity() {
        RouterController.identity = RouterController.make(
            workspace: activeWorkspaceID, session: currentSessionId)
    }

    private func runAgent() {
        // Any turn (a user send or a dispatcher wake) supersedes a pending
        // wake request.
        dispatcherWakePending = false
        if let violation = sensitiveModeViolation() {
            status = "error: \(violation)"
            return
        }
        if let violation = sensitiveContentViolation() {
            status = "error: \(violation)"
            return
        }
        syncDispatcherIdentity()
        thinking = ""
        pendingThinking = ""
        rebuildActivity()
        let modelId = selectedModel
        let (provider, modelName) = AppModel.parse(modelId)
        runToken = UUID()
        let token = runToken
        let turnStarted = Date()
        turnStartedAt = turnStarted
        turnStartIndex = messages.count
        billingFallbackModelId = nil
        isStreaming = true
        status = "thinking via \(modelName) (\(provider.rawValue))"
        streamTask = Task { [weak self] in
            guard let self else { return }
            var rounds = 0
            var lastRoundHadCalls = false
            toolRoundDepth = 0
            memoryApprovalAsked.removeAll()
            // Read the toggle live: flipping it mid-turn lifts (or restores)
            // the cap on the next round.
            while (ToolPreferences.shared.unlimitedToolRounds
                   || rounds < ChatModel.AgentTuning.maxToolRounds), !Task.isCancelled {
                rounds += 1
                // Reset per round: only the round that actually ends the loop
                // decides whether the cap stopped a pending tool call. A final
                // answer on the last round must not inherit the previous
                // round's tool calls and report a false limit error.
                lastRoundHadCalls = false
                toolRoundDepth = rounds - 1
                let calls = await self.streamOnce(modelId: self.billingFallbackModelId ?? modelId,
                                                  token: token)
                if Task.isCancelled || calls.isEmpty { break }
                lastRoundHadCalls = true
                for call in calls {
                    if Task.isCancelled { break }
                    // Every tool call - workspace, web and dispatcher - follows
                    // the tool-calling dropdown. Only Automatic or an explicit
                    // "Always allow" runs a call without the dropdown's policy.
                    let policy = ToolPreferences.shared.executionPolicy
                    var review: ToolCheckReview?
                    if policy == .modelCheck {
                        self.status = "checking \(call.name)..."
                        review = await self.modelCheck(call, token: token)
                    }
                    if Task.isCancelled { break }
                    var approved = false
                    var deniedReason: String?
                    switch ToolPolicyDecision.decide(policy: policy, review: review) {
                    case .execute:
                        approved = true
                    case .ask(let reason):
                        approved = await self.requestApproval(call, reason: reason)
                    case .deny(let reason):
                        deniedReason = reason
                    }
                    if Task.isCancelled { break }
                    // Re-validate immediately before execution: approval can
                    // sit unanswered for minutes while the user is away, and a
                    // Stop or workspace switch in that window supersedes this
                    // run. A superseded run's side effects must never execute,
                    // even when their result would be discarded afterwards.
                    guard token == self.runToken, !Task.isCancelled else { return }
                    // Run tools off the main actor: shell calls can wait up to 30 s
                    // and must never freeze the MTKView or the Stop button.
                    let registry = self.tools
                    // Bind the workspace here: the detached task must not read
                    // the app-wide global after another window changes it.
                    let toolWorkspace = self.workspaceURL
                    let toolWorkspaceID = RouterClient.sanitizedWorkspaceID(self.activeWorkspaceID)
                    // A Drive-tainted chat stays local: dispatcher delegation
                    // could route the prompt to a WAN model.
                    let localOnlyContent = self.hasSensitiveToolContent
                    var result: ToolResult
                    if approved {
                        self.status = "running \(call.name)..."
                        result = await Task.detached(priority: .userInitiated) {
                            await registry.executeAny(name: call.name,
                                                      argumentsJSON: call.arguments,
                                                      workspace: toolWorkspace,
                                                      workspaceID: toolWorkspaceID,
                                                      localOnlyContent: localOnlyContent)
                        }.value
                    } else {
                        result = .error(deniedReason
                                        ?? "User denied permission for \(call.name).")
                    }
                    // A stopped or superseded run must never publish its result.
                    guard token == self.runToken, !Task.isCancelled else { return }
                    // A memory tool that wanted the shared store and found no grant
                    // for this workspace asks the user here, once per turn.
                    result = await self.resolveMemoryGate(call: call, result: result)
                    guard token == self.runToken, !Task.isCancelled else { return }
                    self.messages.append(Message(role: .tool, text: result.text,
                                                 toolCallId: call.id,
                                                 toolName: call.name,
                                                 sensitive: result.isSensitive))
                    self.refreshTranscript()
                    self.noteDispatcherTraffic(call: call, result: result)
                }
                guard token == self.runToken else { return }
                self.saveCurrentDebounced()
            }
            guard token == self.runToken else { return }
            if ChatModel.AgentTuning.reachedToolRoundLimit(
                rounds: rounds, lastRoundHadCalls: lastRoundHadCalls,
                cancelled: Task.isCancelled,
                unlimited: ToolPreferences.shared.unlimitedToolRounds) {
                status = "error: stopped after \(ChatModel.AgentTuning.maxToolRounds) tool rounds"
                recordError(ChatModel.AgentTuning.toolRoundLimitMessage)
            }
            self.stampTurnReply(started: turnStarted)
            self.turnStartedAt = nil
            self.isStreaming = false
            // Re-render the finished message with full Markdown styling.
            self.rebuildTranscriptCache()
            if !Task.isCancelled && !self.status.hasPrefix("error") {
                self.status = "connected"
            }
            self.saveCurrentDebounced()
            // Feed the dispatcher's background interaction review with a small,
            // bounded record of this turn. Best-effort and silent.
            self.recordInteractionForReview(turnStart: turnStartIndex,
                                            modelID: modelId,
                                            cancelled: Task.isCancelled)
            // After the first turn, name the chat with one tiny scan. Silent:
            // the fallback title stays if the scan fails or the model is busy.
            self.maybeNameChat()
            // Jobs still in flight: watch for completions while the pane is idle.
            self.ensureDispatcherWatch()
        }
    }

    // MARK: - Background interaction review

    /// Compact record handed to the dispatcher's background interaction review
    /// for one finished turn. Pure and bounded: only the turn's user request,
    /// final outcome text, errors and model identity are kept (never the
    /// transcript or successful tool output), so WAN review tokens stay small.
    nonisolated static func interactionReviewRecord(
        messages: [Message], turnStartIndex: Int, status: String,
        modelID: String, workspaceID: String, sessionID: String,
        cancelled: Bool, sensitive: Bool,
        id: String = UUID().uuidString
    ) -> [String: Any]? {
        let start = max(0, min(turnStartIndex, messages.count))
        let slice = messages[start..<messages.count]
        func clip(_ text: String, _ limit: Int) -> String {
            let one = text.split(whereSeparator: \.isNewline)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return one.count > limit ? String(one.prefix(limit)) + "…" : one
        }
        let request = slice.first(where: { $0.role == .user })
            .map { clip($0.text, 400) } ?? ""
        let outcome = slice.last(where: {
            $0.role == .assistant && !$0.isError && !$0.text.isEmpty
        }).map { clip($0.text, 400) } ?? ""
        var error = ""
        if status.hasPrefix("error") {
            error = clip(status, 400)
        } else if let failed = slice.last(where: {
            $0.role == .assistant && $0.isError && !$0.text.isEmpty
        }) {
            error = clip(failed.text, 400)
        }
        let toolErrors = slice.filter {
            $0.role == .tool && $0.text.hasPrefix("ERROR:")
        }.suffix(3).map { clip($0.text, 200) }
        guard !request.isEmpty || !outcome.isEmpty || !error.isEmpty
                || !toolErrors.isEmpty else { return nil }
        let (provider, modelName) = AppModel.parse(modelID)
        var record: [String: Any] = [
            "id": id,
            "workspace": workspaceID,
            "session": sessionID,
            "provider": provider.rawValue,
            "model": modelName,
            "status": cancelled ? "cancelled" : (error.isEmpty ? "ok" : "error"),
            "request": request,
            "outcome": outcome,
            "error": error,
            "sensitive": sensitive,
        ]
        if !toolErrors.isEmpty { record["tool_errors"] = toolErrors }
        return record
    }

    /// Best-effort handoff to the dispatcher; never blocks or alters the turn.
    private func recordInteractionForReview(turnStart: Int, modelID: String,
                                            cancelled: Bool) {
        guard RouterControlSettings.shared.enabled, DispatcherTools.isAvailable,
              !modelID.isEmpty else { return }
        guard let record = Self.interactionReviewRecord(
            messages: messages, turnStartIndex: turnStart, status: status,
            modelID: modelID,
            workspaceID: RouterClient.sanitizedWorkspaceID(activeWorkspaceID),
            sessionID: currentSessionId,
            cancelled: cancelled,
            sensitive: Self.interactionReviewMustStayLocal(
                sensitiveMode: RouterControlSettings.sensitiveModeEnabled(),
                hasSensitiveToolContent: hasSensitiveToolContent)
        ) else { return }
        let payload = record
        Task.detached(priority: .utility) {
            guard let router = RouterClient() else { return }
            _ = await router.recordInteraction(payload)
        }
    }

    /// True when a background interaction record must stay on This Mac / LAN:
    /// Sensitive mode is on, or this chat already holds a sensitive tool
    /// result (Google Drive). The record carries the turn's outcome text,
    /// which can quote Drive content, so the dispatcher reviewer must not be
    /// a WAN model for a tainted chat.
    nonisolated static func interactionReviewMustStayLocal(
        sensitiveMode: Bool, hasSensitiveToolContent: Bool) -> Bool {
        sensitiveMode || hasSensitiveToolContent
    }

    // MARK: - Dispatcher idle delivery

    /// Track jobs submitted in this conversation so completions can reach the
    /// primary while it is idle; a terminal result it reads counts as
    /// accepting that handoff.
    private func noteDispatcherTraffic(call: ToolCall, result: ToolResult) {
        guard DispatcherTools.isAvailable else { return }
        switch call.name {
        case "dispatcher_interact":
            guard case .ok(let text) = result else { return }
            let ids = DispatcherTools.jobIDs(fromInteractResult: text)
            guard !ids.isEmpty else { return }
            trackedDispatcherJobs.formUnion(ids)
        case "dispatcher_result":
            guard case .ok(let text) = result else { return }
            // Only jobs this conversation submitted are accepted here, so a
            // reply body that happens to contain "<id>:succeeded" cannot ack
            // some unrelated handoff.
            let accepted = DispatcherTools.acceptedJobIDs(resultText: text)
                .filter { trackedDispatcherJobs.contains($0) }
            guard !accepted.isEmpty else { return }
            trackedDispatcherJobs.subtract(accepted)
            let identity = RouterController.identity ?? RouterClient.workspaceID
            Task { await DispatcherTools.markAccepted(accepted, identity: identity) }
        default:
            return
        }
        if trackedDispatcherJobs.isEmpty {
            stopDispatcherWatch()
        } else if !isStreaming {
            ensureDispatcherWatch()
        }
    }

    /// Start the idle watcher when jobs are in flight and the pane is idle.
    /// One task per ChatModel; it exits when nothing is left to watch.
    private func ensureDispatcherWatch() {
        guard dispatcherWatchTask == nil,
              !trackedDispatcherJobs.isEmpty || dispatcherWakePending,
              RouterControlSettings.shared.enabled, DispatcherTools.isAvailable
        else { return }
        dispatcherWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: UInt64(AgentTuning.idleDispatchPoll * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                if !(await self.pollDispatcherWhileIdle()) { break }
            }
            guard let self, !Task.isCancelled else { return }
            self.dispatcherWatchTask = nil
        }
    }

    private func stopDispatcherWatch() {
        dispatcherWatchTask?.cancel()
        dispatcherWatchTask = nil
    }

    /// Drop the idle watcher and its tracked jobs: they belong to the previous
    /// controller identity and must never be claimed into another conversation.
    private func resetDispatcherTracking() {
        stopDispatcherWatch()
        trackedDispatcherJobs.removeAll()
        dispatcherWakePending = false
        heldDispatcherNotice = nil
    }

    /// Re-adopt handoffs this conversation is still owed after a restart or a
    /// session switch. The in-memory tracked set is lost with the pane, but
    /// the dispatcher keeps the durable handoff envelope (`controller`,
    /// `delivery_state`), so pending work is still watched and a later
    /// completion still wakes the primary.
    private func rediscoverDispatcherTracking() {
        guard RouterControlSettings.shared.enabled, DispatcherTools.isAvailable,
              !currentSessionId.isEmpty else { return }
        let identity = RouterController.make(workspace: activeWorkspaceID,
                                             session: currentSessionId)
        Task { [weak self] in
            let ids = await DispatcherTools.pendingHandoffIDs(identity: identity)
            guard !ids.isEmpty, !Task.isCancelled else { return }
            // Pending handoffs do not progress if the previous runner died with
            // the app (or a crash): make sure one is alive again.
            await DispatcherTools.ensureQueueRunner()
            guard let self, !Task.isCancelled else { return }
            // A session/workspace switch while the lookup ran owns its own
            // tracking; never adopt another conversation's jobs into it.
            guard RouterController.make(workspace: self.activeWorkspaceID,
                                        session: self.currentSessionId) == identity
            else { return }
            self.trackedDispatcherJobs.formUnion(ids)
            if !self.isStreaming { self.ensureDispatcherWatch() }
        }
    }

    // MARK: - Chat titles

    /// Drop the current title state: a new or reopened chat starts from its
    /// first-message fallback until its own naming scan runs.
    private func resetChatTitle() {
        titleScanTask?.cancel()
        titleScanTask = nil
        sessionTitle = ""
        titleScanDone = false
        titleScanAttempts = 0
        titleScanInFlight = false
    }

    /// After the first completed turn, ask the model for a short title once per
    /// chat (it used to wait five turns, which left every new chat called the
    /// same thing). The scan runs in the background; the capped first-message
    /// title set at send time remains if it fails, is blocked, or the pane
    /// starts another turn.
    private func maybeNameChat() {
        guard !titleScanDone, !titleScanInFlight, !isStreaming,
              !selectedModel.isEmpty else { return }
        // A model that answers a 32-token, tool-free prompt with nothing must not
        // be asked every single turn forever.
        guard titleScanAttempts < 3 else { return }
        let userTurns = messages.filter {
            $0.role == .user && !$0.isNotice
        }.count
        guard userTurns >= 1,
              let first = messages.first(where: {
                  $0.role == .user && !$0.isNotice
              })?.text else { return }
        guard sensitiveModeViolation() == nil else { return }
        // The naming prompt carries the first user message and the last
        // reply; a Drive-tainted chat may only send them to on-device/LAN
        // models, never to a WAN model.
        guard sensitiveContentViolation() == nil else { return }
        let lastReply = messages.last(where: {
            $0.role == .assistant && !$0.text.isEmpty
        })?.text ?? ""
        titleScanAttempts += 1
        titleScanInFlight = true
        let session = currentSessionId
        titleScanTask?.cancel()
        titleScanTask = Task { [weak self] in
            await self?.scanChatTitle(sessionID: session, firstUser: first,
                                      lastReply: lastReply)
        }
    }

    /// True when this model must run through the dispatcher's `openai-call`.
    /// `local:` models installed on This Mac stream from the local OpenAI
    /// endpoint instead; LM Link models keep the dispatcher route because the
    /// dispatcher owns the device mapping.
    private func routesToDispatcher(_ name: String, provider: Provider) -> Bool {
        let qualified = AppModel.qualify(provider: provider, name: name)
        let origin = models.first { $0.id == qualified }?.origin
        return AppModel.routesViaDispatcher(name, origin: origin,
                                            localBase: client.baseURL)
    }

    /// Model key to send to the local OpenAI endpoint. A routed `local:` id is
    /// served by LM Studio under its plain key (`local:a/b` -> `a/b`), so the
    /// prefix never reaches the server.
    private func localEndpointModel(_ name: String) -> String {
        guard name.hasPrefix("local:") else { return name }
        let qualified = AppModel.qualify(provider: .lmstudio, name: name)
        if let api = models.first(where: { $0.id == qualified })?.apiModel,
           !api.isEmpty {
            return api
        }
        return AppModel.localAPIModel(name)
    }

    /// One tiny, tool-free model call that returns a 2-4 word title. Kept out
    /// of the transcript and out of the turn budget: nothing is appended to
    /// `messages`, and the reply only changes the session title.
    private func scanChatTitle(sessionID: String, firstUser: String,
                                lastReply: String) async {
        let prompt = ChatTitle.scanPrompt(firstUser: firstUser,
                                          lastReply: lastReply)
        let history = [ChatMessage(role: "user", content: prompt)]
        let (provider, modelName) = AppModel.parse(selectedModel)
        let stream: AsyncThrowingStream<StreamEvent, Error>
        switch provider {
        // A reasoning model spends a small budget in `reasoning_content` and
        // returns an empty answer, so a 32-token scan asked for a title and got
        // nothing. Local servers ignore `reasoning_effort` for some models, so
        // the budget has to leave room for the thinking *and* the title.
        case .lmstudio where routesToDispatcher(modelName, provider: provider):
            stream = client.streamOpenNetwork(routerModel: modelName,
                                              messages: history, tools: nil,
                                              maxOutputTokens: 400)
        case .lmstudio:
            stream = client.streamChat(model: localEndpointModel(modelName),
                                       messages: history,
                                       tools: nil, reasoning: "off",
                                       maxOutputTokens: 400)
        case .gemini:
            stream = client.streamGemini(model: modelName, messages: history,
                                         tools: nil, maxOutputTokens: 96)
        case .copilot:
            stream = client.streamCopilot(model: modelName, messages: history,
                                          tools: nil, maxOutputTokens: 96)
        }
        defer { titleScanInFlight = false }
        var reply = ""
        do {
            for try await event in stream {
                if Task.isCancelled { return }
                if case .text(let delta) = event { reply += delta }
            }
        } catch {
            return   // retried on a later turn, bounded by titleScanAttempts
        }
        guard !Task.isCancelled, sessionID == currentSessionId,
              !isStreaming,
              let title = ChatTitle.aiTitle(from: reply) else { return }
        titleScanDone = true
        sessionTitle = title
        // A debounced save scheduled before the scan carries the fallback
        // title; cancel it so it cannot overwrite the generated one.
        saveTask?.cancel()
        saveCurrent()
    }

    /// One idle watcher tick: claim completed handoffs for this conversation,
    /// append their completion notice as a DISPATCHER message, acknowledge the
    /// claims, and for `push` deliveries wake the primary when the pane is
    /// idle and the user is not typing. Returns false when nothing is left.
    private func pollDispatcherWhileIdle() async -> Bool {
        guard RouterControlSettings.shared.enabled, DispatcherTools.isAvailable,
              !trackedDispatcherJobs.isEmpty || dispatcherWakePending else {
            return false
        }
        guard !isStreaming, pendingApproval == nil else { return true }
        let identity = RouterController.identity ?? RouterClient.workspaceID
        if let held = heldDispatcherNotice {
            heldDispatcherNotice = nil
            await deliverDispatcherNotice(held.delivery, identity: held.identity)
            return !trackedDispatcherJobs.isEmpty || dispatcherWakePending
        }
        // A push notice delivered while the user was typing waits here until
        // the composer is clear: the wake must never be dropped silently.
        if dispatcherWakePending {
            tryDispatcherWake()
            return !trackedDispatcherJobs.isEmpty || dispatcherWakePending
        }
        guard let pending = await DispatcherTools.pendingNotifications(
            identity: identity,
            workspaceID: RouterClient.sanitizedWorkspaceID(activeWorkspaceID)) else {
            return !trackedDispatcherJobs.isEmpty || dispatcherWakePending
        }
        // Re-check after the await: a user turn or approval may have started.
        guard !isStreaming, pendingApproval == nil else {
            heldDispatcherNotice = (pending, identity)
            return true
        }
        await deliverDispatcherNotice(pending, identity: identity)
        return !trackedDispatcherJobs.isEmpty || dispatcherWakePending
    }

    /// Insert one claimed completion notice into the conversation, ack the
    /// claim, and wake the primary for a `push` handoff when it is safe to do
    /// so. If a turn started while the push mode was being read, the notice is
    /// held for the next idle tick instead (never inserted mid-stream).
    private func deliverDispatcherNotice(_ pending: DispatcherTools.PendingDelivery,
                                         identity: String) async {
        let wake = await DispatcherTools.requestsPush(pending.claims.map(\.jobId))
        guard !isStreaming, pendingApproval == nil else {
            heldDispatcherNotice = (pending, identity)
            return
        }
        messages.append(Message(role: .user, text: pending.note, isNotice: true))
        refreshTranscript()
        saveCurrentDebounced()
        await DispatcherTools.finishDelivery(pending.claims, identity: identity)
        for claim in pending.claims { trackedDispatcherJobs.remove(claim.jobId) }
        if wake {
            // The handoff asked for push delivery: wake the primary. If the
            // user is mid-composition, the wake is held for a later idle tick
            // rather than dropped (the notice already sits in the transcript
            // and the watcher keeps running while dispatcherWakePending).
            dispatcherWakePending = true
            tryDispatcherWake()
        }
    }

    /// Run the turn a `push` handoff asked for, when it is safe: idle pane, no
    /// approval pending, no half-typed composer text. A typing user defers the
    /// wake (flag stays set; the idle watcher retries); an unusable model or a
    /// sensitive-mode block clears it instead of waking forever.
    private func tryDispatcherWake() {
        guard dispatcherWakePending, !isStreaming, pendingApproval == nil else { return }
        guard !messages.isEmpty, !selectedModel.isEmpty,
              sensitiveModeViolation() == nil,
              sensitiveContentViolation() == nil else {
            dispatcherWakePending = false
            return
        }
        let typing = !composer.text
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !typing else { return }
        dispatcherWakePending = false
        runAgent()
    }

    func catalogModel(forRouterID id: String) -> AppModel? {
        if id.hasPrefix("models/") {
            return models.first { $0.id == "gemini:" + String(id.dropFirst(7)) }
        }
        if id.hasPrefix("gemini:") || id.hasPrefix("lmstudio:")
            || id.hasPrefix("open:") || id.hasPrefix("llamaswap:") {
            return models.first { $0.id == id || $0.name == id }
        }
        if id.hasPrefix("local:") {
            if let exact = models.first(where: { $0.id == id }) { return exact }
            // Router ids embed the indexed model path (optionally behind a
            // device segment) while the catalog keys models by modelKey, so
            // match on both, and otherwise hand the path straight to LM
            // Studio - the local server accepts indexed paths as model ids.
            let rest = String(id.dropFirst("local:".count))
            let path = rest.contains(":")
                ? String(rest.split(separator: ":").last ?? "")
                : rest
            if let match = models.first(where: {
                $0.provider == .lmstudio
                    && ($0.name == rest || $0.name == path
                        || rest.hasSuffix($0.name) || path.hasSuffix($0.name))
            }) {
                return match
            }
            guard !path.isEmpty else { return nil }
            let label = path.split(separator: "/").last.map(String.init) ?? path
            return AppModel(id: "lmstudio:" + path, provider: .lmstudio,
                            name: path, label: label)
        }
        if id.hasPrefix("cloud:") { return nil }
        return models.first { $0.id == id || $0.name == id }
    }


    /// Build the streaming transport for one primary turn. Provider quirks
    /// (routed vs direct LM Studio, Copilot Responses-only and capability
    /// metadata) live here so every caller makes the same decision.
    private func primaryStream(provider: Provider,
                               modelName: String,
                               modelId: String,
                               history: [ChatMessage],
                               tools: [[String: Any]]?,
                               reasoning: String?) -> AsyncThrowingStream<StreamEvent, Error> {
        switch provider {
        case .lmstudio where routesToDispatcher(modelName, provider: provider):
            // Open-network, llama-swap and LM Link models route through
            // the dispatcher's `openai-call` with the same tools as any
            // other primary.
            // A reasoning model given the 4096-token transport default can
            // spend it all thinking and return nothing (router exit 1,
            // truncated). Give it the provider-published ceiling instead.
            return client.streamOpenNetwork(routerModel: modelName,
                                            messages: history, tools: tools,
                                            maxOutputTokens: modelMaxOutputTokens(for: modelId))
        case .lmstudio:
            // A local model on This Mac streams from the local OpenAI
            // endpoint: same server, no subprocess per turn.
            return client.streamChat(model: localEndpointModel(modelName),
                                     messages: history, tools: tools,
                                     reasoning: reasoning)
        case .gemini:
            return client.streamGemini(model: modelName, messages: history,
                                       tools: tools)
        case .copilot:
            // Responses-only Copilot models (e.g. gpt-5.4-nano on Free)
            // must be called on /responses, not /chat/completions.
            let matched = models.first { $0.id == modelId || $0.name == modelName }
            return client.streamCopilot(model: modelName,
                                        messages: history, tools: tools,
                                        responsesOnly: matched?.copilotResponsesOnly ?? false,
                                        reasoningEffortSupported: matched?.supportsReasoningEffort)
        }
    }

    private func streamOnce(modelId: String, token: UUID,
                            serverRetried: Bool = false,
                            billingFallback: Bool = false) async -> [ToolCall] {
        // The user's chosen model always runs the conversation. Dispatch mode
        // only adds delegation tools; it never swaps the model.
        let effectiveModelId = modelId
        if let violation = sensitiveModeViolation(modelId: effectiveModelId) {
            status = "error: \(violation)"
            recordError(violation)
            return []
        }
        if let violation = sensitiveContentViolation(modelId: effectiveModelId) {
            status = "error: \(violation)"
            recordError(violation)
            return []
        }
        let (provider, modelName) = AppModel.parse(effectiveModelId)
        guard token == runToken else { return [] }
        messages.append(Message(role: .assistant, text: ""))
        refreshTranscript()
        // Copilot Auto picks the model server-side. Resolve the selection before
        // budgeting the prompt so the chosen model's window and output ceiling
        // size this request; streamCopilotAuto then reuses the cached selection.
        if provider == .copilot,
           modelName.caseInsensitiveCompare("auto") == .orderedSame,
           let copilotToken = CopilotAuth.token() {
            let prompt = messages.last(where: { $0.role == .user })?.text ?? ""
            if !prompt.isEmpty {
                _ = try? await CopilotAuto.select(token: copilotToken, prompt: prompt)
            }
        }
        var calls: [ToolCall] = []
        // Claims for notifications carried by this request; acknowledged only
        // after the stream completes successfully (see finishDelivery).
        var deferredClaims: [(jobId: String, token: String)] = []
        // Captured once per round (final-review C2): claims, notes and acks in
        // this round all use THIS identity — never a global re-read after an
        // await that a session switch may have changed.
        let controllerIdentity = RouterController.identity ?? RouterClient.workspaceID
        do {
            // Error notices are for the user, not the model: keep them out
            // of the request so a failed turn does not poison the next one.
            // The assistant notice announcing a credits fallback is UI text
            // too; only user-role dispatcher notices still travel to the model.
            // Incomplete turns (failed/stopped/cut off) are dropped whole so
            // their unanswered query is never re-answered out of sequence.
            // Never send more than the model can hold: an over-long prompt
            // surfaces as a connection/HTTP error and loses the turn. The
            // budget covers the WHOLE request: system prefixes and the tool
            // specs are charged first, then history is trimmed into what is
            // left (they used to be added after trimming, which could overflow
            // a small local window even with a short conversation).
            let promptBudget = self.promptBudget(for: effectiveModelId)
            // A model whose provider says it cannot call tools (Authoritative
            // metadata: Copilot `capabilities.supports.tool_calls`, OpenRouter
            // `supported_parameters`) gets no tool specs, workspace tool
            // block, or dispatcher guidance: paying ~5k tool tokens on every
            // round only for the model to ignore them wastes request budget.
            let supportsTools = models.first(where: { $0.id == effectiveModelId })?
                .supportsTools ?? true
            let toolsEnabled = ToolPreferences.shared.executionPolicy != .off
                && supportsTools
            let dispatcherActive = RouterControlSettings.shared.enabled
                && DispatcherTools.isAvailable && toolsEnabled
            var prefixes: [String] = []
            // Standing rules and the skill index travel with the workspace, so a
            // workflow moved in from another harness keeps its conventions.
            // Built once per run: the agent loop re-enters streamOnce for every
            // tool round, and the build scans the skills folder and memory file
            // on disk. A stable prefix also keeps the server-side prompt cache
            // hot across rounds (real token savings).
            let context: String
            if let cached = runContextCache, cached.token == token {
                context = cached.text
            } else {
                // An SSH workspace's shell and file tools run on the host at
                // its configured root, not in the local memory folder.
                let remoteRoot: String? = activeWorkspace.kind == .ssh
                    ? (activeWorkspace.sshConfig?.root ?? "~")
                    : nil
                context = AgentContext.build(workspaceURL: workspaceURL,
                                             toolsEnabled: toolsEnabled,
                                             remoteWorkspaceRoot: remoteRoot)
                runContextCache = (token, context)
            }
            if !context.isEmpty { prefixes.append(context) }
            if toolRoundDepth > 0 {
                // Tool output belongs to the answer already in progress. Models
                // that treat every round as a fresh request otherwise restate
                // the whole answer, which reads as several replies to one prompt.
                // A one-line progress note is allowed (and encouraged when it
                // helps the user follow along): only verbatim repetition is banned.
                prefixes.append("Tool output above belongs to the current request. "
                                + "Continue the same answer from where you stopped; "
                                + "do not repeat or restate earlier text. A brief "
                                + "progress line (what you learned or will do next) "
                                + "is welcome when it helps the user follow along; "
                                + "skip it for routine steps or when the output adds "
                                + "nothing new.")
            }
            // Dispatcher guidance only travels when its tools actually exist:
            // otherwise the prompt would name callable tools the model does
            // not have (and the tool-calling Off setting would be contradicted).
            if dispatcherActive {
                let capabilities = await RouterCapabilityContext.shared.prompt()
                if !capabilities.isEmpty {
                    prefixes.append(capabilities
                                    + "\nCurrently routed to: \(effectiveModelId)")
                }
                // Deliver completions the model would otherwise have to
                // remember to poll for, then tell it how to use the broker.
                // The inbox poll is a router subprocess on the request path;
                // the agent loop re-enters streamOnce for every tool round, so
                // it is throttled to one poll per few seconds per pane and
                // skipped entirely once this conversation has no jobs in
                // flight (the first round of a session always checks, so a
                // completion from before a restart still surfaces).
                let firstPoll = lastInboxPoll == Date.distantPast
                let needsPoll = firstPoll || !trackedDispatcherJobs.isEmpty
                if needsPoll,
                   Date().timeIntervalSince(lastInboxPoll) >= AgentTuning.inboxPollInterval {
                    lastInboxPoll = Date()
                    if let pending = await DispatcherTools.pendingNotifications(
                            identity: controllerIdentity,
                            workspaceID: RouterClient.sanitizedWorkspaceID(activeWorkspaceID)) {
                        prefixes.append(pending.note)
                        deferredClaims = pending.claims
                    }
                }
                prefixes.append(DispatcherTools.usageHint)
            }
            // Tools are offered to every primary, whatever its provider or
            // workspace; the tool-calling dropdown is the only gate (Off sends
            // no tool specs at all).
            let toolSpecs: [[String: Any]]? = toolsEnabled
                ? ToolRegistry.specs(includeWorkspace: true,
                                     includeDispatcher: dispatcherActive)
                : nil
            func cost(_ blocks: [String]) -> Int {
                blocks.reduce(0) { total, prefix in
                    total + PromptWindow.messageCost(
                        ChatMessage(role: "system", content: prefix),
                        estimator: TokenEstimator.estimate)
                }
            }
            var prefixCost = cost(prefixes)
            let specCost = ToolRegistry.estimatedSpecTokens(toolSpecs)
            // Tiny windows (8k models): if the fixed overhead leaves no room
            // for even a short turn, drop the workspace context block first
            // (memory + skill index) instead of overflowing the window. The
            // dispatcher guidance and tool specs are the part the turn needs.
            if prefixCost + specCost + AgentTuning.promptSafetyMargin + 1_024
                > promptBudget,
               !context.isEmpty,
               let contextIndex = prefixes.firstIndex(of: context) {
                prefixes.remove(at: contextIndex)
                prefixCost = cost(prefixes)
            }
            let historyBudget = max(1_024, promptBudget - prefixCost - specCost
                                    - AgentTuning.promptSafetyMargin)
            // Sized to the budget here, not after the fact: the turn walker can
            // drop stale tool output and whole dead turns, which a flat
            // most-recent-messages trimmer cannot (it would leave a request
            // full of tool rows and no queries).
            let rawHistory = ChatModel.modelHistory(from: messages,
                                                    turnStartIndex: turnStartIndex,
                                                    tokenBudget: historyBudget)
            let window = PromptWindow.trim(rawHistory, budget: historyBudget)
            if window.droppedMessages > 0 || window.truncated {
                NSLog("cowcat.ai: prompt trimmed to %d history tokens "
                      + "(%d older messages dropped; %d prefix + %d tool-spec tokens charged)",
                      window.estimatedTokens, window.droppedMessages,
                      prefixCost, specCost)
            }
            // When older turns are dropped, keep the original request as a
            // one-line anchor if it still fits: the model keeps the task
            // intent instead of seeing only the middle of a long conversation.
            var windowMessages = window.messages
            if window.droppedMessages > 0,
               let firstUser = rawHistory.first(where: { $0.role == "user" }),
               !windowMessages.contains(where: {
                   $0.role == "user" && $0.content == firstUser.content
               }) {
                let anchor = ChatMessage(
                    role: "system",
                    content: "[Earlier request for context] "
                        + String(firstUser.content.prefix(300)))
                let anchorCost = PromptWindow.messageCost(
                    anchor, estimator: TokenEstimator.estimate)
                if window.estimatedTokens + anchorCost <= historyBudget {
                    windowMessages.insert(anchor, at: 0)
                }
            }
            // System messages are rebuilt per request and never stored, so the
            // transcript and session files stay free of injected context.
            let history = AgentContext.apply(prefixes: prefixes,
                                             to: windowMessages)
            let stream = primaryStream(provider: provider,
                                       modelName: modelName,
                                       modelId: modelId,
                                       history: history,
                                       tools: toolSpecs,
                                       reasoning: reasoning)
            // Coalesce streamed tokens: publish UI/transcript updates at ~20 Hz
            // instead of once per token (keeps long transcripts responsive).
            var pendingText = ""
            var lastFlush = Date.distantPast
            // The router can announce a quota-window wait before any tokens
            // arrive. Show it in the status line, then restore the previous
            // status on the first content event (or when the stream ends).
            var statusBeforeWait: String?
            func restoreStatusAfterWait() {
                if let previous = statusBeforeWait {
                    status = previous
                    statusBeforeWait = nil
                }
            }
            for try await event in stream {
                // A workspace switch or Stop invalidates this run: never append
                // its tokens to whatever conversation is current now.
                guard token == runToken, !Task.isCancelled else { return [] }
                switch event {
                case .status(let note):
                    if statusBeforeWait == nil { statusBeforeWait = status }
                    status = note
                case .text(let delta):
                    restoreStatusAfterWait()
                    pendingText += delta
                    let now = Date()
                    if now.timeIntervalSince(lastFlush) >= AgentTuning.textFlushInterval {
                        if let i = messages.indices.last {
                            messages[i].text += pendingText
                        }
                        pendingText = ""
                        lastFlush = now
                        refreshTranscript()
                    }
                case .reasoning(let delta):
                    restoreStatusAfterWait()
                    // Provider thinking streams to the right panel only.
                    // Buffered and flushed on the text cadence: an uncoalesced
                    // rebuild per delta re-rendered the whole activity panel
                    // (and its tool log) once per token.
                    pendingThinking += delta
                    let now = Date()
                    if now.timeIntervalSince(lastThinkingFlush)
                        >= AgentTuning.thinkingFlushInterval {
                        flushThinking()
                        lastThinkingFlush = now
                    }
                case .toolCalls(let c):
                    restoreStatusAfterWait()
                    calls = c
                }
            }
            restoreStatusAfterWait()
            if !pendingText.isEmpty {
                if let i = messages.indices.last {
                    messages[i].text += pendingText
                }
                refreshTranscript()
            }
            flushThinking()
        } catch {
            guard token == runToken else { return [] }
            // Cancellation is a Stop, not a provider failure: never surface it
            // as an error banner or a transcript notice.
            if Task.isCancelled || error is CancellationError {
                flushThinking()
                return []
            }
            flushThinking()   // keep partial reasoning visible on failure
            // Provider credits are exhausted: the router suggests a free or
            // local model so the turn can finish instead of failing flat.
            // Retry once per turn and keep using the fallback for any
            // remaining tool rounds; a visible notice explains the swap.
            if !billingFallback, !Task.isCancelled,
               let failure = error as? RouterClient.Failure,
               failure.kind == "credits",
               let fallback = failure.fallbackModel,
               !fallback.isEmpty, fallback != effectiveModelId {
                if let last = messages.indices.last,
                   messages[last].role == .assistant,
                   messages[last].text.isEmpty, messages[last].toolCalls.isEmpty {
                    messages.removeLast()
                }
                messages.append(Message(
                    role: .assistant,
                    text: "Credits exhausted for \(effectiveModelId) — retrying this turn with \(fallback).",
                    isNotice: true))
                refreshTranscript()
                billingFallbackModelId = fallback
                status = "credits exhausted - retrying with \(fallback)"
                return await streamOnce(modelId: fallback, token: token,
                                        serverRetried: serverRetried,
                                        billingFallback: true)
            }
            // Local and linked-device models ride on the LM Studio server. If
            // it is down, start it once and retry instead of failing the turn.
            if provider == .lmstudio,
               !routesToDispatcher(modelName, provider: provider),
               !serverRetried, !Task.isCancelled,
               await LMSServerLauncher.ensureRunning() {
                status = "started the LM Studio server - retrying"
                return await streamOnce(modelId: modelId, token: token,
                                        serverRetried: true)
            }
            let detail = TransportHint.annotate(error, baseURL: serverURLString)
            status = "error: \(detail)"
            recordError(detail)
            return []
        }
        guard token == runToken else { return [] }
        if !deferredClaims.isEmpty {
            // The request carrying these notices completed: record the durable
            // insertions and acknowledge so they never re-deliver. Failure
            // paths above leave claims to expire instead (re-delivery, not loss).
            await DispatcherTools.finishDelivery(deferredClaims,
                                                 identity: controllerIdentity)
            for claim in deferredClaims { trackedDispatcherJobs.remove(claim.jobId) }
        }
        // A later round that reproduces an earlier answer verbatim is the same
        // reply, not a second one: drop it so one prompt shows one answer.
        if calls.isEmpty, toolRoundDepth > 0, let last = messages.indices.last,
           messages[last].role == .assistant,
           isRepeatedTurnText(messages[last].text, upTo: last) {
            messages.removeLast()
        }
        if let last = messages.indices.last {
            if calls.isEmpty && messages[last].text.isEmpty {
                messages.removeLast()
                // A blank round after tool output ends the turn on the raw tool
                // result: the user sees no answer and no error, and cannot tell
                // whether the model refused, ran out of room, or crashed. Say
                // it. The dispatcher already treats an empty completion as a
                // hard failure (`empty_reply`); the in-app path was silent.
                if toolRoundDepth > 0 {
                    recordError("The model returned no answer after its tool output. "
                                + "Retry the request, or shorten the tool output.")
                }
            } else if !calls.isEmpty {
                messages[last].toolCalls = calls
                if messages[last].text.isEmpty {
                    messages[last].text = "[tool] " + calls.map(\.name).joined(separator: ", ")
                }
            }
        }
        guard token == runToken else { return [] }
        refreshTranscript()
        return calls
    }

    /// Persist a failed turn in the transcript so the detail survives reload
    /// instead of living only in the banner's generic `Error` label.
    private func recordError(_ detail: String) {
        if let last = messages.last, last.role == .assistant,
           last.text.isEmpty, last.toolCalls.isEmpty {
            messages.removeLast()
        }
        let now = Date()
        let elapsed = turnStartedAt.map { now.timeIntervalSince($0) }
        messages.append(Message(role: .assistant, text: detail, isError: true,
                                createdAt: now, workDuration: elapsed))
        refreshTranscript()
    }

    /// True when `text` repeats (ignoring case and whitespace) an assistant
    /// message already produced in this turn, before `index`.
    private func isRepeatedTurnText(_ text: String, upTo index: Int) -> Bool {
        let norm = text.lowercased().filter { !$0.isWhitespace }
        guard !norm.isEmpty else { return false }
        var i = turnStartIndex
        while i < index {
            if messages[i].role == .assistant, messages[i].toolCalls.isEmpty {
                let other = messages[i].text.lowercased().filter { !$0.isWhitespace }
                if other == norm { return true }
            }
            i += 1
        }
        return false
    }

    /// Stamps the visible reply of the current turn with its completion time
    /// and total work time (including tool rounds and approval waits).
    private func stampTurnReply(started: Date) {
        let now = Date()
        let start = max(0, turnStartIndex)
        guard let index = messages.indices.reversed().first(where: { i in
            i >= start && messages[i].role == .assistant && !messages[i].isError
                && messages[i].toolCalls.isEmpty && !messages[i].text.isEmpty
                && !messages[i].text.hasPrefix("[tool] ")
        }) else { return }
        messages[index].createdAt = now
        messages[index].workDuration = now.timeIntervalSince(started)
    }

    /// The memory gate, applied to one finished tool call. Returns the result
    /// untouched unless the call was refused for want of a master-memory grant;
    /// then it asks the user once per turn and retries the same call after the
    /// grant lands. `runTool` is injectable so a headless test can drive the gate
    /// without a live model or a workspace registry.
    func resolveMemoryGate(call: ToolCall, result: ToolResult,
                           runTool: ((ToolCall) async -> ToolResult)? = nil) async -> ToolResult {
        guard case .error(let text) = result,
              text.contains(MemoryAccess.approvalMarker) else { return result }
        let workspace = workspaceURL
        guard memoryApprovalAsked.insert(MemoryAccess.key(for: workspace)).inserted else {
            return .error("master memory is still not allowed for "
                + "\(workspace.lastPathComponent). This turn already answered that prompt, "
                + "so \(call.name) did not run again. The toggle is in Settings → Connectors.")
        }
        guard await requestMemoryApproval(call, workspace: workspace) else {
            return .error("master memory was not allowed for "
                + "\(workspace.lastPathComponent), so \(call.name) did not run. "
                + "Workspace memory (scope=workspace) needs no grant.")
        }
        MemoryAccess.setMasterAllowed(true, for: workspace)
        status = "running \(call.name)..."
        if let runTool { return await runTool(call) }
        let registry = tools
        let toolWorkspace = workspaceURL
        let toolWorkspaceID = RouterClient.sanitizedWorkspaceID(activeWorkspaceID)
        let localOnlyContent = hasSensitiveToolContent
        return await Task.detached(priority: .userInitiated) {
            await registry.executeAny(name: call.name, argumentsJSON: call.arguments,
                                      workspace: toolWorkspace,
                                      workspaceID: toolWorkspaceID,
                                      localOnlyContent: localOnlyContent)
        }.value
    }

    /// Ask the user to give this workspace access to master memory. The grant is
    /// the same one Settings → Connectors writes, so answering here and answering
    /// there are the same decision.
    private func requestMemoryApproval(_ call: ToolCall, workspace: URL) async -> Bool {
        if MemoryAccess.masterAllowed(workspace) { return true }
        return await withCheckedContinuation { cont in
            pendingApproval = PendingApproval(call: call,
                                              kind: .masterMemory(workspace: workspace))
            approvalContinuation = cont
            status = "approval needed: master memory for \(workspace.lastPathComponent)"
            // Same 120 s ceiling as a tool approval: an unanswered prompt must
            // never leave the agent loop waiting on a backgrounded app.
            let timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds:
                UInt64(AgentTuning.approvalTimeout * 1_000_000_000))
                if !Task.isCancelled { self?.resolveApproval(false) }
            }
            approvalTimeoutTask = timeout
        }
    }

    private func requestApproval(_ call: ToolCall,
                                 reason: String? = nil) async -> Bool {
        // "Always allow" short-circuits the very first prompt as well as later
        // ones: the decision is consulted before asking.
        if ToolPreferences.shared.isAlwaysAllowed(call.name) {
            status = "allowed: \(call.name)"
            return true
        }
        return await withCheckedContinuation { cont in
            pendingApproval = PendingApproval(call: call, reviewReason: reason)
            approvalContinuation = cont
            status = "approval needed: \(call.name)"
            // Auto-deny after 120 s so the agent loop can never hang forever on
            // an approval the user never answers (backgrounded app, no focus).
            // Cancelled by resolveApproval/stop() so a stale fire can't hit a
            // newer approval prompt.
            let timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds:
                UInt64(AgentTuning.approvalTimeout * 1_000_000_000))
                if !Task.isCancelled { self?.resolveApproval(false) }
            }
            approvalTimeoutTask = timeout
        }
    }

    /// Reviewers allowed for a chat. A Drive-tainted chat may only send the
    /// review prompt (user request + tool arguments) to an on-device or LAN
    /// model, never to an LM Link / other WAN reviewer.
    nonisolated static func allowedReviewers(
        _ candidates: [ToolReviewCandidate], hasSensitiveToolContent: Bool,
        models: [AppModel], workspaceKind: WorkspaceKind, baseURL: URL?
    ) -> [ToolReviewCandidate] {
        guard hasSensitiveToolContent else { return candidates }
        return candidates.filter {
            SensitiveModePolicy.allows(modelID: $0.modelID, models: models,
                                       workspaceKind: workspaceKind,
                                       baseURL: baseURL)
        }
    }

    private func modelCheck(_ call: ToolCall, token: UUID) async -> ToolCheckReview {
        let (provider, primaryName) = AppModel.parse(selectedModel)
        // Prefer a good secondary (see ToolReviewer): a model reviewing its own
        // tool calls can be talked into approving them by the same text that
        // proposed the call. Self-review is the fallback for when no credible
        // second model is reachable - never the silent default.
        let primarySize = reviewCandidates
            .first { $0.modelID == selectedModel }?.sizeBytes
        let secondary = ToolReviewer.pick(
            primaryModelID: selectedModel, primarySizeBytes: primarySize,
            candidates: Self.allowedReviewers(
                reviewCandidates, hasSensitiveToolContent: hasSensitiveToolContent,
                models: models, workspaceKind: activeWorkspace.kind,
                baseURL: client.baseURL))
        let reviewModel = secondary?.name ?? primaryName
        let request = messages.last(where: { $0.role == .user && !$0.isNotice })?.text ?? ""
        // Size request + arguments together inside the reviewer's real prompt
        // budget. The previous half-budget caps could overflow when both fields
        // were large (or when a small model forced two 4k minimums).
        let reviewMessages = ToolReviewer.reviewMessages(
            toolName: call.name, request: request, arguments: call.arguments,
            budget: promptBudget(for: secondary?.modelID ?? selectedModel))
        func collect(_ stream: AsyncThrowingStream<StreamEvent, Error>)
            async -> Result<String, Error> {
            var text = ""
            // Bounded: an unloaded secondary can JIT-load for minutes, and the
            // approval path must never look hung. A timeout counts as "no good
            // secondary available" and falls back to self-review.
            let deadline = Date().addingTimeInterval(AgentTuning.reviewTimeout)
            do {
                for try await event in stream {
                    if Task.isCancelled || token != runToken || Date() > deadline {
                        break
                    }
                    if case .text(let delta) = event { text += delta }
                }
            } catch {
                return .failure(error)
            }
            return .success(text)
        }
        // The secondary is an LM Studio-hosted model on this endpoint; the
        // primary can be any provider, so it reviews through its own transport.
        func runSecondary(_ model: String) async -> Result<String, Error> {
            await collect(client.streamChat(model: model, messages: reviewMessages,
                                            tools: nil, reasoning: "off"))
        }
        func runPrimary() async -> Result<String, Error> {
            await collect(primaryStream(provider: provider,
                                        modelName: primaryName,
                                        modelId: selectedModel,
                                        history: reviewMessages,
                                        tools: nil,
                                        reasoning: "off"))
        }

        var reviewerNote = ""
        var text: String
        if secondary != nil {
            switch await runSecondary(reviewModel) {
            case .success(let value)
                where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                text = value
            case .success, .failure:
                let error = NSError(
                    domain: "cowcat.ai", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "empty or failed review response"])
                // Secondary unreachable: self-review is allowed here because no
                // good secondary was available in practice.
                reviewerNote = "secondary reviewer \(reviewModel) unavailable (\(error.localizedDescription)); primary reviewed its own call"
                text = (try? await runPrimary().get()) ?? ""
            }
        } else {
            text = (try? await runPrimary().get()) ?? ""
        }
        guard token == runToken else { return .malformed(reason: "run stopped") }
        var review = ToolCheckReview.parse(text)
        if case .malformed = review, !reviewerNote.isEmpty {
            review = .malformed(reason: reviewerNote)
        }
        return review
    }

    // MARK: - Sessions (workspace-local persistence)

    private var baseStateDir: URL {
        workspaceURL.appendingPathComponent(CowcatAIPaths.workspaceStateFolderName, isDirectory: true)
    }

    private func stateDir(workspaceID: String) -> URL {
        // Only [A-Za-z0-9._-] may reach the filesystem; everything else maps to _.
        // The result is bounded and never empty: an empty id would collapse to
        // the workspaces root, and an unbounded one can exceed path limits.
        var safe = String(workspaceID.map { ch -> Character in
            (ch.isLetter || ch.isNumber || "._-".contains(ch)) ? ch : "_"
        }.prefix(64))
        if safe.isEmpty { safe = "default" }
        return baseStateDir.appendingPathComponent("workspaces/\(safe)", isDirectory: true)
    }

    private var sessionsDir: URL {
        stateDir(workspaceID: activeWorkspaceID)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    private var indexURL: URL {
        stateDir(workspaceID: activeWorkspaceID).appendingPathComponent("index.json")
    }

    /// One-time move of the pre-rename state directory (`.cowcat.ai` ->
    /// `.cowcat.ai`) so existing sessions survive the rename.
    private func migrateLegacyBaseDirectoryIfNeeded() {
        let fm = FileManager.default
        let legacy = workspaceURL.appendingPathComponent(CowcatAIPaths.workspaceStateFolderName, isDirectory: true)
        let current = baseStateDir
        guard fm.fileExists(atPath: legacy.path),
              !fm.fileExists(atPath: current.path) else { return }
        try? fm.moveItem(at: legacy, to: current)
    }

    /// One-time move of the pre-workspace session layout
    /// (`.cowcat.ai/{index.json,sessions/}`) into the local workspace folder.
    private func migrateLegacySessionsIfNeeded() {
        let fm = FileManager.default
        let legacyIndex = baseStateDir.appendingPathComponent("index.json")
        let legacySessions = baseStateDir.appendingPathComponent("sessions", isDirectory: true)
        let newDir = stateDir(workspaceID: "local")
        let newIndex = newDir.appendingPathComponent("index.json")
        guard fm.fileExists(atPath: legacyIndex.path),
              !fm.fileExists(atPath: newIndex.path) else { return }
        do {
            try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
            try fm.moveItem(at: legacyIndex, to: newIndex)
        } catch {
            print("cowcat.ai migration: index move failed: \(error)")
            return
        }
        let newSessions = newDir.appendingPathComponent("sessions")
        if fm.fileExists(atPath: legacySessions.path) {
            do {
                try fm.moveItem(at: legacySessions, to: newSessions)
            } catch {
                print("cowcat.ai migration: sessions move failed: \(error); copying")
                try? fm.copyItem(at: legacySessions, to: newSessions)
            }
        }
    }

    func loadIndex() {
        let currentKey = workspaceKey(for: activeWorkspaceID)
        let currentID = activeWorkspaceID
        let state = stateDir(workspaceID: currentID)
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([SessionIndexEntry].self, from: data)
        else { sessions = []; return }
        var droppedPlaceholders = false
        sessions = decoded.filter { entry in
            // Workspace-scoped: only entries tagged for this workspace (or
            // legacy/imported entries with no tag) are accessible.
            if let ws = entry.workspace, ws != currentKey, ws != currentID {
                return false
            }
            // Hide entries whose transcript file is gone.
            let file = state
                .appendingPathComponent("sessions/\(entry.id).json")
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            // Older builds saved a blank "New Chat" the moment New chat was
            // pressed or a window opened. Never show those empty rows.
            if SessionFiles.isBlankPlaceholder(entry, stateDir: state) {
                droppedPlaceholders = true
                return false
            }
            return true
        }.sorted { $0.updated > $1.updated }
        if droppedPlaceholders {
            // Clean the index and files on the session I/O queue so the delete
            // stays serialized with concurrent session saves.
            Self.sessionIOQueue.async {
                SessionFiles.pruneBlankPlaceholders(stateDir: state)
            }
        }
    }

    /// Stable workspace identity for session records. Folder workspaces share
    /// the `local` id, so include the folder path.
    private func workspaceKey(for workspaceID: String) -> String {
        guard workspaceID == activeWorkspaceID else { return workspaceID }
        return workspaceID + "|" + workspaceURL.standardizedFileURL.path
    }

    /// A fresh chat that exists only in this window: no messages and no index
    /// entry yet. Blank drafts are not persisted until the first message, so
    /// New chat and extra windows never add empty "New Chat" rows to the list.
    private var isBlankDraft: Bool {
        !currentSessionId.isEmpty && messages.isEmpty
            && !sessions.contains { $0.id == currentSessionId }
    }

    func newSession() {
        // Starting a chat while the pane is already on a blank draft keeps
        // that draft instead of minting another id; repeated New chat (or
        // opening windows) must not accumulate empty "New Chat" entries.
        if isBlankDraft {
            resetChatTitle()
            syncDispatcherIdentity()
            refreshTranscript()
            status = status.isEmpty ? "new session" : status
            return
        }
        // Switching away from a live stream must stop it first: otherwise the
        // in-flight reply keeps writing deltas/tool results into the fresh
        // session's message array.
        if isStreaming { stop() }
        saveCurrent()
        resetDispatcherTracking()
        let fresh = String(UUID().uuidString.prefix(8)).lowercased()
        _ = takeOwnership(of: "\(activeWorkspaceID)/\(fresh)")
        currentSessionId = fresh
        resetChatTitle()
        syncDispatcherIdentity()
        messages = []
        resetPaneScroll()
        refreshTranscript()
        status = status.isEmpty ? "new session" : status
        // The blank draft is saved only when its first message lands (see
        // saveSession), so this does not add a "New Chat" row to the list.
    }

    func selectSession(_ id: String) {
        guard let safe = safeSessionID(id), safe != currentSessionId else { return }
        if isStreaming { stop() }
        saveCurrent()
        resetDispatcherTracking()
        loadSession(id: safe)
    }

    /// Delete a session file and its index entry. Deleting the open session
    /// starts a fresh one so the pane never points at a missing file.
    @MainActor func deleteSession(_ id: String) {
        guard let safe = safeSessionID(id) else { return }
        if isStreaming { stop() }
        let workspaceID = activeWorkspaceID
        let state = stateDir(workspaceID: workspaceID)
        sessions.removeAll { $0.id == safe }
        if safe == currentSessionId {
            currentSessionId = String(UUID().uuidString.prefix(8)).lowercased()
            _ = takeOwnership(of: "\(workspaceID)/\(currentSessionId)")
            resetChatTitle()
            syncDispatcherIdentity()
            resetDispatcherTracking()
            messages = []
            resetPaneScroll()
            refreshTranscript()
            // The replacement is a blank draft; it is saved only on its first
            // message, so deleting a chat never leaves a "New Chat" row behind.
        }
        Self.sessionIOQueue.async {
            SessionFiles.delete(id: safe, stateDir: state)
        }
        status = "session deleted"
    }

    /// Rename a chat. A user-chosen title wins: it is cleaned and capped like
    /// every other chat title, the background AI naming scan is marked done
    /// so it can never replace the name, and the change is written to both
    /// the transcript and the index. Works for the open chat and for any chat
    /// listed in the menu without switching to it.
    @MainActor func renameSession(_ id: String, to rawTitle: String,
                                  workspaceID: String? = nil) {
        guard let safe = safeSessionID(id),
              let title = ChatTitle.userTitle(rawTitle) else { return }
        let workspace = workspaceID ?? activeWorkspaceID
        if workspace == activeWorkspaceID, safe == currentSessionId {
            titleScanTask?.cancel()
            titleScanTask = nil
            titleScanInFlight = false
            titleScanDone = true
            sessionTitle = title
            // The debounced save may carry the old title; cancel it so it
            // cannot overwrite the rename a moment later.
            saveTask?.cancel()
            saveCurrent()
            status = "chat renamed"
        } else {
            if workspace == activeWorkspaceID,
               let i = sessions.firstIndex(where: { $0.id == safe }) {
                sessions[i].title = title
                sessions[i].titleGenerated = true
            }
            let state = stateDir(workspaceID: workspace)
            Self.sessionIOQueue.async { [weak self] in
                let result = SessionFiles.rename(id: safe, title: title, stateDir: state)
                // Only claim success once something actually reached disk.
                let saved = result.transcriptRenamed || result.entriesRenamed > 0
                Task { @MainActor in
                    self?.status = saved ? "chat renamed" : "rename could not be saved"
                }
            }
        }
    }

    /// Session ids come from an on-disk index; never let one reach the path
    /// unvalidated (defense-in-depth against a tampered index.json).
    func safeSessionID(_ id: String) -> String? {
        guard !id.isEmpty, !id.contains(".."),
              id.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }) else {
            return nil
        }
        return id
    }

    /// Bumped per load; a stale completion (user switched again mid-read) is
    /// dropped instead of overwriting the newer session.
    private var sessionLoadGeneration = 0

    /// Reads and decodes the session file on the session I/O queue: a long
    /// history is megabytes of JSON, and decoding it on the main actor stalled
    /// the window on every session switch. Ownership and `currentSessionId`
    /// are claimed synchronously, so callers can still rely on them
    /// immediately; only the message array arrives a beat later.
    private func loadSession(id: String) {
        guard let id = safeSessionID(id) else { messages = []; return }
        let key = "\(activeWorkspaceID)/\(id)"
        guard takeOwnership(of: key) else {
            status = "session \(id) is open in another window"
            return
        }
        sessionLoadGeneration &+= 1
        let generation = sessionLoadGeneration
        currentSessionId = id
        resetChatTitle()
        syncDispatcherIdentity()
        // Re-adopt any handoffs this conversation is still owed from before
        // a restart or session switch.
        rediscoverDispatcherTracking()
        let workspaceID = activeWorkspaceID
        let url = sessionsDir.appendingPathComponent(id + ".json")
        // Never leave the previous conversation visible under the new title
        // while the file is being read.
        messages = []
        refreshTranscript()
        Self.sessionIOQueue.async { [weak self] in
            let data = try? Data(contentsOf: url)
            let stored = data.flatMap {
                try? JSONDecoder().decode(StoredSession.self, from: $0)
            }
            DispatchQueue.main.async {
                guard let self,
                      generation == self.sessionLoadGeneration,
                      workspaceID == self.activeWorkspaceID,
                      self.currentSessionId == id else { return }
                guard let stored else {
                    // Missing or unreadable history must not present an empty
                    // workspace: open a fresh session instead of a blank pane.
                    self.messages = []
                    self.currentSessionId = ""
                    self.status = "session \(id) could not be opened - started a new session"
                    self.newSession()
                    return
                }
                self.messages = Self.messages(from: stored)
                self.sessionTitle = ChatTitle.short(stored.title)
                self.titleScanDone = stored.titleGenerated ?? false
                // A scan started for the previous chat must not block this one.
                self.titleScanAttempts = 0
                self.titleScanInFlight = false
                if !stored.model.isEmpty {
                    self.selectedModel = stored.model  // provider-qualified; legacy ids too
                }
                if RouterControlSettings.sensitiveModeEnabled() {
                    self.applySensitiveMode()
                }
                self.reasoning = stored.reasoning ?? "auto"
                self.resetPaneScroll()
                self.refreshTranscript()
            }
        }
    }

    /// True when a different live window owns the session file.
    private func isClaimedByOther(_ key: String) -> Bool {
        if let holder = Self.sessionClaims[key]?.owner, holder !== self { return true }
        return false
    }

    /// Loads the newest session this window can actually own. Sessions held by
    /// another window are skipped, and a fresh one is created if none is free,
    /// so switching workspaces never leaves the pane blank.
    private func loadAvailableSession() {
        let prefix = activeWorkspaceID + "/"
        if let first = sessions.first(where: { !isClaimedByOther(prefix + $0.id) }) {
            loadSession(id: first.id)
        }
        if currentSessionId.isEmpty {
            newSession()
        }
    }

    /// Takes exclusive ownership of a session file for this window.
    private func takeOwnership(of key: String) -> Bool {
        if let holder = Self.sessionClaims[key]?.owner, holder !== self { return false }
        releaseSessionClaims()
        Self.sessionClaims[key] = SessionClaim(self)
        ownedSessionKeys = [key]
        return true
    }

    private func releaseSessionClaims() {
        for key in ownedSessionKeys where Self.sessionClaims[key]?.owner === self {
            Self.sessionClaims.removeValue(forKey: key)
        }
        ownedSessionKeys.removeAll()
    }

    func saveCurrentDebounced() {
        saveTask?.cancel()
        // Capture identity + content + settings at schedule time: a late fire must
        // never write one session's messages under a different (newly switched)
        // id, workspace or reasoning level.
        let sessionId = currentSessionId
        let snapshot = messages
        let model = selectedModel
        let workspaceID = activeWorkspaceID
        let reasoningSnapshot = reasoning
        let titleSnapshot = sessionTitle
        let generatedSnapshot = titleScanDone
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled {
                self?.saveSession(workspaceID: workspaceID, id: sessionId,
                                  messages: snapshot, model: model,
                                  reasoning: reasoningSnapshot,
                                  title: titleSnapshot,
                                  titleGenerated: generatedSnapshot)
            }
        }
    }

    func saveCurrent() {
        saveSession(workspaceID: activeWorkspaceID, id: currentSessionId,
                    messages: messages, model: selectedModel, reasoning: reasoning,
                    title: sessionTitle, titleGenerated: titleScanDone)
    }

    /// Merge one saved session entry into an existing index. Duplicate ids on
    /// disk (older migrations or a hand-edited file) must not trap the saving
    /// queue: keep the first copy, let the fresh entry win, and sort newest
    /// first like the in-memory list.
    nonisolated static func mergedSessionIndex(existing: [SessionIndexEntry],
                                               entry: SessionIndexEntry)
        -> [SessionIndexEntry] {
        var byID = Dictionary(existing.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        byID[entry.id] = entry
        return byID.values.sorted { $0.updated > $1.updated }
    }

    private func saveSession(workspaceID: String, id: String,
                             messages msgs: [Message], model: String,
                             reasoning reason: String,
                             title: String, titleGenerated: Bool) {
        guard !id.isEmpty else { return }
        // A blank draft is not a chat yet. Persisting empty placeholders here
        // is what made every New chat press or extra window add another
        // "New Chat" row to the chat list and index; send() saves the session
        // once its first message exists.
        guard !msgs.isEmpty else { return }
        let derived = msgs.first(where: { $0.role == .user && !$0.isNotice })?.text
            ?? ""
        let resolvedTitle = ChatTitle.short(title.isEmpty
            ? ChatTitle.fromFirstUserMessage(derived) : title)
        let stored = StoredSession(
            id: id,
            title: resolvedTitle.isEmpty ? "New Chat" : resolvedTitle,
            model: model,
            messages: msgs.map {
                StoredMessage(role: $0.role.rawValue, text: $0.text,
                              toolCallId: $0.toolCallId, toolName: $0.toolName,
                              toolCalls: $0.toolCalls.isEmpty ? nil : $0.toolCalls,
                              isError: $0.isError,
                              createdAt: $0.createdAt, workDuration: $0.workDuration,
                              isNotice: $0.isNotice, sensitive: $0.sensitive)
            },
            updated: Date(),
            reasoning: reason,
            titleGenerated: titleGenerated)
        let entry = SessionIndexEntry(id: stored.id, title: stored.title,
                                      updated: stored.updated,
                                      workspace: workspaceKey(for: workspaceID),
                                      model: stored.model,
                                      titleGenerated: titleGenerated)
        if workspaceID == activeWorkspaceID, id == currentSessionId {
            sessions = Self.mergedSessionIndex(existing: sessions, entry: entry)
        }

        let dir = stateDir(workspaceID: workspaceID)
            .appendingPathComponent("sessions", isDirectory: true)
        let idx = stateDir(workspaceID: workspaceID)
            .appendingPathComponent("index.json")
        // Serial background queue (shared process-wide): keeps disk I/O off the
        // main thread without letting out-of-order writes regress the index.
        Self.sessionIOQueue.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: dir,
                                                        withIntermediateDirectories: true)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                       ofItemAtPath: dir.path)
                let enc = JSONEncoder()
                enc.outputFormatting = [.sortedKeys]
                let sessionURL = dir.appendingPathComponent(id + ".json")
                try enc.encode(stored).write(to: sessionURL, options: .atomic)
                // Chat history is private: owner-only permissions.
                try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                       ofItemAtPath: sessionURL.path)
                // Merge only this session's entry into the on-disk index so other
                // windows and other workspaces keep their history.
                var merged = [entry]
                if let existingData = try? Data(contentsOf: idx),
                   let existing = try? JSONDecoder().decode(
                       [SessionIndexEntry].self, from: existingData) {
                    merged = Self.mergedSessionIndex(existing: existing, entry: entry)
                }
                try enc.encode(merged).write(to: idx, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                       ofItemAtPath: idx.path)
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in
                    self?.status = "session save failed: \(message)"
                }
            }
        }
    }
}

/// Builds transcript attributed strings for the Metal texture path.
enum TranscriptBuilder {
    static let trimMarker = "... earlier context trimmed ...\n\n"

    static func marker(size: CGFloat = ChatModel.defaultTextSize) -> NSAttributedString {
        let font = MarkdownRenderer.mono(max(10, size * 0.62))
        return NSAttributedString(string: trimMarker, attributes: [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.70, alpha: 1.0),
            .paragraphStyle: lineStyle(lineHeight: font.pointSize * 1.4),
        ])
    }

    /// One paragraph style for every conversation line, so role labels, body
    /// text and reply metadata share one predictable line box.
    static func lineStyle(indent: CGFloat = 0,
                          lineHeight: CGFloat,
                          spacingBefore: CGFloat = 0,
                          alignment: NSTextAlignment = .left) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineSpacing = 0
        style.paragraphSpacingBefore = spacingBefore
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        return style
    }

    /// Small note shown under a reply: its completion time and the total work
    /// time for the turn that produced it.
    static func metaText(createdAt: Date?, workDuration: TimeInterval?) -> String {
        var parts: [String] = []
        if let createdAt {
            parts.append(createdAt.formatted(date: .omitted, time: .shortened))
        }
        if let workDuration {
            parts.append("total " + durationText(workDuration))
        }
        return parts.joined(separator: " · ")
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 { return String(format: "%.1fs", clamped) }
        let total = Int(clamped.rounded())
        let minutes = total / 60
        let secs = total % 60
        return secs == 0 ? "\(minutes)m" : "\(minutes)m \(secs)s"
    }

    /// Which half of the split pane a block is rendered for.
    enum Panel { case conversation, activity }

    /// One message rendered as label + body + spacer. Rendering a single block
    /// lets the streaming path re-render only the growing message.
    /// `.conversation` (left/amber) shows chat text plus a compact tool notice;
    /// `.activity` (right/green) shows full tool output.
    static func block(for m: ChatModel.Message,
                      markdown: Bool = true,
                      theme: MarkdownTheme = .highContrast,
                      size: CGFloat = MarkdownRenderer.baseSize,
                      panel: Panel = .conversation,
                      toolOrdinal: Int? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if panel == .activity {
            guard m.role == .tool else { return out }
            out.append(NSAttributedString(styledTool: m.text, color: theme.body, size: size))
            out.append(NSAttributedString(string: "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 6)]))
            return out
        }
        switch m.role {
        case .user:
            if m.isNotice {
                // A dispatcher completion notice: sent to the model as a user
                // turn (so every provider accepts it), shown here in its own
                // neutral slot rather than as the user's words.
                appendLabel("DISPATCHER", color: theme.dim, size: size, to: out)
                out.append(MarkdownRenderer.attributed(from: m.text, baseSize: size,
                                                      theme: theme))
            } else {
                // Input and output are told apart by the name labels (amber YOU,
                // complementary-colour COWCAT); both bodies stay plain text on the
                // pane background and share the same left edge as their label.
                appendLabel("YOU", color: theme.accent, size: size, to: out)
                out.append(MarkdownRenderer.attributed(from: m.text, baseSize: size,
                                                      theme: theme))
            }
        case .assistant:
            if m.text.isEmpty && m.toolCalls.isEmpty { return out }
            if m.isNotice {
                appendLabel("NOTICE", color: theme.dim, size: size, to: out)
                out.append(MarkdownRenderer.attributed(from: m.text, baseSize: size,
                                                      theme: theme))
            } else if m.isError {
                appendLabel("ERROR", color: Self.errorColor, size: size, to: out)
                let body = NSMutableAttributedString(
                    attributedString: MarkdownRenderer.attributed(
                        from: m.text, baseSize: size, theme: theme))
                if body.length > 0 {
                    body.addAttribute(.foregroundColor, value: Self.errorColor,
                                      range: NSRange(location: 0, length: body.length))
                }
                out.append(body)
                appendMeta(for: m, theme: theme, size: size, to: out)
            } else if !m.text.isEmpty {
                appendLabel("COWCAT", color: theme.agentName, size: size, to: out)
                out.append(markdown
                    ? MarkdownRenderer.attributed(from: m.text, baseSize: size,
                                                  theme: theme)
                    : plainBody(m.text, size: size, theme: theme))
                appendMeta(for: m, theme: theme, size: size, to: out)
            }
        case .tool:
            break   // full output lives in the activity pane
        case .system:
            return out
        }
        out.append(blockSpacer())
        return out
    }

    /// Plain (unparsed) streaming body with the same line metrics as the
    /// Markdown renderer, so text never shifts when the final render lands.
    private static func plainBody(_ text: String, size: CGFloat,
                                  theme: MarkdownTheme) -> NSAttributedString {
        let font = MarkdownRenderer.mono(size)
        return NSAttributedString(string: text + "\n", attributes: [
            .font: font,
            .foregroundColor: theme.body,
            .paragraphStyle: lineStyle(lineHeight: font.pointSize * 1.4,
                                       spacingBefore: 3),
        ])
    }

    /// Deterministic gap between message blocks.
    private static func blockSpacer() -> NSAttributedString {
        NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 6),
            .paragraphStyle: lineStyle(lineHeight: 6),
        ])
    }

    /// Small timestamp + total work-time note, right-justified on the far right
    /// of the conversation pane under its reply. Intermediate tool-round
    /// notices are not replies and carry no note.
    private static func appendMeta(for m: ChatModel.Message,
                                   theme: MarkdownTheme,
                                   size: CGFloat,
                                   to out: NSMutableAttributedString) {
        guard m.toolCalls.isEmpty else { return }
        let text = metaText(createdAt: m.createdAt, workDuration: m.workDuration)
        guard !text.isEmpty else { return }
        let font = MarkdownRenderer.mono(max(10, size * 0.56))
        out.append(NSAttributedString(string: text + "\n", attributes: [
            .font: font,
            .foregroundColor: theme.dim.withAlphaComponent(0.85),
            .kern: 0.3,
            .paragraphStyle: lineStyle(lineHeight: font.pointSize * 1.4,
                                       spacingBefore: 4, alignment: .right),
        ]))
    }

    /// Tool calls numbered in message order so the conversation notice and the
    /// activity banner cross-reference the same delegation ("1", "2", ...).
    static func toolOrdinals(_ messages: [ChatModel.Message]) -> [UUID: Int] {
        var result: [UUID: Int] = [:]
        var n = 0
        for message in messages where message.role == .tool {
            n += 1
            result[message.id] = n
        }
        return result
    }

    /// Heuristic token window: drops oldest messages (whole) until within budget.
    /// Character ceiling for the rendered transcript. The GPU texture is capped
    /// at 4096 px, which holds roughly this many characters at the default
    /// type size; keeping the window under it means nothing is invisible.
    static let characterBudget = 24_000

    static func windowed(messages: [ChatModel.Message], tokenBudget: Int,
                         characterBudget: Int = TranscriptBuilder.characterBudget,
                         estimates cached: [Int]? = nil)
        -> (messages: ArraySlice<ChatModel.Message>, dropped: Int) {
        guard !messages.isEmpty else { return (messages[0...], 0) }
        let estimates: [Int]
        if let cached, cached.count == messages.count {
            estimates = cached
        } else {
            estimates = messages.map { TokenEstimator.estimate($0.text) + 6 }
        }
        var total = estimates.reduce(0, +)
        var drop = 0
        while drop < messages.count - 1 && total > tokenBudget {
            total -= estimates[drop]
            drop += 1
        }
        // Also bound by characters so every kept message fits the texture.
        var chars = 0
        for message in messages[drop...] { chars += message.text.count }
        while drop < messages.count - 1 && chars > characterBudget {
            chars -= messages[drop].text.count
            drop += 1
        }
        return (messages[drop...], drop)
    }

    static func build(messages: [ChatModel.Message], tokenBudget: Int = 100_000)
        -> (attr: NSAttributedString, dropped: Int) {
        let (window, dropped) = windowed(messages: messages, tokenBudget: tokenBudget)
        let out = NSMutableAttributedString()
        if dropped > 0 { out.append(marker()) }
        for message in window { out.append(block(for: message)) }
        return (out, dropped)
    }

    static let errorColor = NSColor(calibratedRed: 0.95, green: 0.42, blue: 0.40,
                                    alpha: 1.0)

    /// Labels/badges scale with the pane so [n] indicators and banner rules
    /// stay aligned with the body text at every size.
    private static func appendLabel(_ text: String, color: NSColor,
                                    size: CGFloat = ChatModel.defaultTextSize,
                                    to out: NSMutableAttributedString) {
        let font = MarkdownRenderer.mono(max(10, size * 0.64), weight: .semibold)
        out.append(NSAttributedString(string: text + "\n", attributes: [
            .font: font,
            .foregroundColor: color,
            .kern: 0.8,
            .paragraphStyle: lineStyle(lineHeight: font.pointSize * 1.4,
                                       spacingBefore: 8),
        ]))
    }
}

// TokenEstimator lives in Tokenizer.swift (real BPE tokenizer + heuristic fallback).

private extension NSAttributedString {
    /// Full tool output for the Thinking & tools pane. It used to take only the
    /// first 4,000 characters, silently cutting off the bottom of long output
    /// (and ignoring the pane's text size); the activity window budget already
    /// bounds how much is kept, so render the whole message at the chosen size.
    convenience init(styledTool text: String, color: NSColor, size: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        style.headIndent = 12
        style.firstLineHeadIndent = 12
        let body = NSMutableAttributedString(
            attributedString: MarkdownRenderer.ansiAttributed(
                text + "\n",
                font: MarkdownRenderer.mono(max(10, size)),
                defaultColor: color))
        if body.length > 0 {
            body.addAttribute(.paragraphStyle, value: style,
                              range: NSRange(location: 0, length: body.length))
        }
        self.init(attributedString: body)
    }
}

extension ChatModel {
    /// Normalized base URL used to recognise the same endpoint across entries.
    nonisolated static func normalizedWorkspaceBase(_ url: String) -> String? {
        EndpointInput.normalizedBase(url).map(ModelEndpointDiscovery.normalizedKey)
    }

    /// Existing workspace (if any) pointing at the same normalized endpoint.
    nonisolated static func matchingWorkspaceID(for url: String,
                                                in list: [Workspace]) -> String? {
        guard let base = normalizedWorkspaceBase(url) else { return nil }
        return list.first {
            normalizedWorkspaceBase($0.baseURL) == base
        }?.id
    }

    /// Status line when the active endpoint cannot be listed. A remote
    /// workspace has no LM Studio to restart, so it gets its own wording.
    nonisolated static func offlineStatus(workspaceKind: WorkspaceKind,
                                          routerAvailable: Bool) -> String {
        switch workspaceKind {
        case .remoteHTTP:
            return "endpoint unreachable - check the address in Settings"
        case .local, .linkDevice, .ssh:
            return routerAvailable
                ? "LM Studio offline - Gemini via router"
                : "no model server - find one in Settings"
        }
    }
}

/// Chat titles are capped so the pane bar and workspace menu stay one line.
/// The limit counts the ellipsis: 19 characters plus `…` is 20.
enum ChatTitle {
    static let limit = 20

    static func short(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "New Chat" }
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }

    /// A title the user typed in the rename prompt. Empty input is rejected
    /// (nil) rather than silently becoming "New Chat"; anything else is
    /// trimmed and capped like every other chat title.
    static func userTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return short(trimmed)
    }

    /// The fallback title for a chat: its first user message, flattened to one
    /// line and capped at the same 20-character limit.
    static func fromFirstUserMessage(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flat.isEmpty else { return "New Chat" }
        return short(flat)
    }

    /// Clean one AI reply into a chat title: first line only, no "Title:"
    /// label, no quotes or markdown, no trailing punctuation, and capped.
    static func aiTitle(from reply: String) -> String? {
        var line = reply.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .first.map(String.init) ?? ""
        line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = line.firstIndex(of: ":"),
           line[..<colon].lowercased().contains("title") {
            line = String(line[line.index(after: colon)...])
        }
        line = line.trimmingCharacters(
            in: CharacterSet(charactersIn: " \t\"'`#*-•\u{201C}\u{201D}"))
        while let last = line.last, ".,;:!?…".contains(last) { line.removeLast() }
        line = line.replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        return short(line)
    }

    /// Tiny, tool-free prompt for the first-turn naming scan.
    static func scanPrompt(firstUser: String, lastReply: String) -> String {
        let first = firstUser.replacingOccurrences(of: "\n", with: " ").prefix(200)
        let last = lastReply.replacingOccurrences(of: "\n", with: " ").prefix(200)
        return """
        Title this chat: 2-4 words, 20 characters max. Reply with the title only.
        First: \(first)
        Latest: \(last)
        """
    }
}
