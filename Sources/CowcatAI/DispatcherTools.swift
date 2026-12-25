import CryptoKit
import Foundation

/// Native dispatcher tools.
///
/// The dispatcher is a local service that owns every external model call: it
/// picks the model, runs the work on a durable queue, tracks progress, and
/// reports completion. These tools hand that broker to the model as ordinary
/// tool calls, so the model never has to shell out or read a skill file.
///
/// Contract:
///   dispatcher_plan     -> declare job types; the dispatcher answers with the
///                         models available now and its recommended pick
///   dispatcher_interact -> submit sized packets; returns job ids immediately,
///                         then the primary reports them and ends its turn
///   dispatcher_updates  -> incremental progress events for one job
///   dispatcher_result   -> accept and read a terminal result (one bounded wait)
///   dispatcher_jobs     -> everything this workspace has in flight
///   dispatcher_inbox    -> completions that landed since the model last looked
///   dispatcher_cancel   -> stop a queued or running job
enum DispatcherTools {
    static let toolNames: Set<String> = [
        "dispatcher_plan",
        "dispatcher_interact", "dispatcher_updates", "dispatcher_result",
        "dispatcher_slice",
        "dispatcher_jobs", "dispatcher_inbox", "dispatcher_cancel",
        "dispatcher_refresh_registry",
    ]

    /// The dispatcher drives external models, not the workspace sandbox, so
    /// these tools are available even when the backend is a remote host.
    static var isAvailable: Bool { RouterClient.isAvailable }

    static func handles(_ name: String) -> Bool { toolNames.contains(name) }

    static var specs: [[String: Any]] {
        [
            spec("dispatcher_plan",
                 """
                 Declare job types (code, research, vision, tools, json, \
                 long-context, summarization, extraction). Returns the model \
                 available now for each type, plus alternatives. Call before \
                 dispatcher_interact; then name a listed model or omit model.
                 """,
                 ["job_types": ["type": "array", "items": ["type": "string"],
                                "description": "Job types needed (up to 6): a type keyword such as code or research, or a short description such as \"research: compare sources\"."],
                  "task": ["type": "string",
                           "description": "Optional short description of the overall job."],
                  "policy": ["type": "string",
                             "enum": ["balanced", "fastest", "cheapest", "best_quality", "private", "high_stakes"],
                             "description": "Selection policy. Default balanced."],
                  "complexity": ["type": "string", "enum": ["low", "medium", "high"],
                                 "description": "Task complexity. Default medium."],
                  "private_only": ["type": "boolean",
                                   "description": "Only on-device models (nothing leaves the machine)."]],
                 ["job_types"]),
            spec("dispatcher_interact",
                 """
                 Send sized packets to the dispatcher; it routes and runs them \
                 in the background and returns job ids immediately. Report the \
                 ids and end your turn; never wait or poll. A DISPATCHER \
                 completion notice arrives later; accept it with \
                 dispatcher_result. tasks[] sends up to 8 packets in one call.
                 Workers are plain model calls: no tools, shell or filesystem — \
                 the prompt text is all they see. Never tell a worker to open a \
                 path. Prefer path/ref over pasting text: the dispatcher reads \
                 the file and sends its contents, so its bytes never enter this \
                 conversation. timeout_seconds extends slow local/LAN jobs \
                 (default 1 h for LAN/local; max 7 days). Code work runs with \
                 thinking off by default; set thinking_budget > 0 to allow \
                 reasoning, or 0 to disable thinking for any task.
                 """,
                 ["tasks": ["type": "array",
                            "description": "Up to 8 self-contained tasks in one call; returns one id line per item (id:state, plus :clipped if the prompt was cut to max_prompt_chars and :fallback:<mode> if delivery fell back). An item is a string, or an object with exactly one of prompt (inline text), path (a file in this workspace, its memory store, or dispatcher state), or ref (memory:<slug>). Path/ref content is read by the dispatcher and never enters this conversation: prefer it for anything longer than a couple of paragraphs. Keep an inline prompt within max_prompt_chars (default 6000); split larger input.",
                            "items": ["anyOf": [
                                ["type": "string"],
                                ["type": "object",
                                 "properties": [
                                     "prompt": ["type": "string", "description": "Inline prompt text."],
                                     "path": ["type": "string", "description": "Workspace-relative (or absolute, inside the workspace folder) file to read as the prompt body. Paths outside the workspace folder and its memory stores are refused; raise max_prompt_chars to fit the file (path content is clipped to it too)."],
                                     "ref": ["type": "string", "description": "memory:<slug> for this workspace's store, memory:master:<slug> for the shared store."],
                                     "instruction": ["type": "string", "description": "What to do with the referenced file; becomes the first line of the prompt."],
                                     "delivery": ["type": "string", "enum": ["push", "inject", "notify"]],
                                     "thinking_budget": ["type": "integer", "description": "Per-item override: 0 disables thinking; > 0 allows reasoning (overrides the code default)."],
                                 ],
                                 "required": []]]]],
                  "max_prompt_chars": ["type": "integer",
                                       "description": "Per-packet prompt cap (default 6000, max 100000). Longer prompts (and path/ref file contents) are truncated with a marker; raise it for a referenced file or split the input across packets."],
                  "task": ["type": "string",
                           "description": "Short description of the work; used for model selection."],
                  "prompt": ["type": "string",
                             "description": "Full instruction for the model. Defaults to the task text."],
                  "model": ["type": "string",
                            "description": "Force a model id from dispatcher_plan (e.g. models/..., local:..., llamaswap:...). Omit to let the dispatcher choose."],
                  "policy": ["type": "string",
                             "enum": ["balanced", "fastest", "cheapest", "best_quality", "private", "high_stakes"],
                             "description": "Selection policy. Default balanced."],
                  "complexity": ["type": "string", "enum": ["low", "medium", "high"],
                                 "description": "Task complexity; high enforces a capability floor."],
                  "priority": ["type": "string", "enum": ["normal", "high"]],
                  "needs": ["type": "string",
                            "description": "Comma-separated required capabilities, e.g. code,reasoning,research,vision,tools,summarization,extraction,polling,private."],
                  "private_only": ["type": "boolean",
                                   "description": "Restrict to on-device models (nothing leaves the machine)."],
                  "max_output_tokens": ["type": "integer"],
                  "thinking_budget": ["type": "integer",
                                      "description": "0 disables thinking; > 0 allows reasoning. Omit for the default: off for code tasks, model default otherwise. Inherited by tasks[] items that omit it."],
                  "max_attempts": ["type": "integer",
                                   "description": "Retries with fallback models on failure. Default 3."],
                  "timeout_seconds": ["type": "integer",
                                      "description": "Per-job timeout in seconds (10-604800). Omit for the default: 600 s hosted, 3600 s LAN/local or the app's LAN/local timeout setting. Raise it for very slow local servers."],
                  "delivery": ["type": "string", "enum": ["push", "inject", "notify"],
                               "description": "push (default): a DISPATCHER notice is added to this conversation and wakes the primary when idle; inject: the notice waits for the next turn; notify: collect with dispatcher_result yourself."]],
                 ["task"]),
            spec("dispatcher_updates",
                 """
                 Progress events for one job; wait_seconds blocks briefly for the \
                 next event.
                 """,
                 ["id": ["type": "string", "description": "Interaction id from dispatcher_interact."],
                  "since": ["type": "integer", "description": "Index of the first event to return. Default 0."],
                  "wait_seconds": ["type": "number",
                                   "description": "Block up to this long (0-60) for a new event. Default 0."]],
                 ["id"]),
            spec("dispatcher_result",
                 """
                 Job state and reply. Pass an id to accept and read a finished \
                 job (this acknowledges its completion notice). Never wait \
                 in-turn for a running job; timeout_seconds (0-30) is only for \
                 a result the user is waiting on. ids[] polls several, one \
                 compact line each; finished jobs are omitted unless \
                 include_done:true, so an all-finished batch returns a notice \
                 instead of the replies — pass include_done:true or read one id \
                 to see them. ids[] ignores mode. mode=digest (default) gives \
                 state, size, hash, record path and a short head; page the rest \
                 with dispatcher_slice. mode=inline returns more text now.
                 """,
                 ["mode": ["type": "string", "enum": ["digest", "inline", "handle"],
                           "description": "digest (default): metadata plus a short head. inline: the reply truncated to max_chars. handle: metadata only."],
                  "ids": ["type": "array", "items": ["type": "string"],
                          "description": "Batch form: poll several ids in one call."],
                  "include_done": ["type": "boolean",
                                   "description": "Include finished jobs in a batch poll. Default false."],
                  "max_chars": ["type": "integer",
                                "description": "Reply cap in characters. Default 400 (batch 200)."],
                  "id": ["type": "string"],
                  "timeout_seconds": ["type": "number",
                                      "description": "Brief wait (0-30) when the user is waiting on this exact result; never for a background job. In the ids[] batch form it is one overall deadline. Default 0."]],
                 []),
            spec("dispatcher_slice",
                 """
                 Read a slice of a finished job's reply. Use it when the digest's
                 head is not enough; page with offset/limit instead of re-reading
                 the whole reply.
                 """,
                 ["id": ["type": "string", "description": "Job id from dispatcher_interact."],
                  "offset": ["type": "integer", "description": "Characters to skip. Default 0."],
                  "limit": ["type": "integer", "description": "Characters to return (100-8000). Default 2000."]],
                 ["id"]),
            spec("dispatcher_jobs",
                 """
                 This workspace's dispatched jobs, active first then newest finished.
                 """,
                 ["limit": ["type": "integer", "description": "Maximum jobs to return. Default 20."],
                  "detail": ["type": "boolean", "description": "Raw job records for this workspace. Default false."]],
                 []),
            spec("dispatcher_inbox",
                 """
                 Completions since you last checked; marks them read.
                 """,
                 ["mark_read": ["type": "boolean", "description": "Clear the notification list. Default true."]],
                 []),
            spec("dispatcher_cancel",
                 """
                 Cancel a job and release its slot.
                 """,
                 ["id": ["type": "string"]],
                 ["id"]),
            spec("dispatcher_refresh_registry",
                 """
                 Reconcile the model catalog (only when the user asks). Returns \
                 added and removed \
                 models plus counts; relay the summary briefly.
                 """,
                 ["probe": ["type": "boolean",
                            "description": "Also make one minimal live call per model to confirm access (slower). Default false."],
                  "assist": ["type": "boolean",
                             "description": "Let an active free model classify newly added entries. Default true."]],
                 []),
        ]
    }

    // MARK: - Execution

    /// `workspace` is the caller's workspace, threaded explicitly so a tool call
    /// cannot pick up another window's workspace if that global moves while this
    /// call is suspended. nil keeps the legacy behaviour for tests/CLI.
    static func execute(name: String, argumentsJSON: String,
                        workspace: URL? = nil,
                        workspaceID: String? = nil) async -> ToolResult {
        let context = MemoryAccess.resolve(workspace)
        // The router groups inbox rows by workspace label, which is not derivable
        // from the path; take the caller's label so a background session reads
        // its own inbox.
        let workflowLabel = workspaceID ?? RouterClient.workspaceID
        guard let router = RouterClient() else {
            return .error("dispatcher is not installed (model-router script not found; set MODEL_ROUTER_SCRIPT)")
        }
        guard let args = parse(argumentsJSON) else {
            return .error("arguments are not a JSON object")
        }
        do {
            switch name {
            case "dispatcher_plan":
                let requested = (args["job_types"] as? [String])
                    ?? (args["job_types"] as? String).map { [$0] } ?? []
                let types = requested.map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                guard !types.isEmpty else { return .error("job_types is required") }
                let overall = nonEmpty(args["task"])
                let policy = nonEmpty(args["policy"]) ?? "balanced"
                let complexity = nonEmpty(args["complexity"]) ?? "medium"
                let privateOnly = bool(args["private_only"]) ?? false
                let text = await DispatcherTools.runPlan(jobTypes: types) { type in
                    let req = DispatcherTools.planRequest(type)
                    let task = [req.task, overall]
                        .compactMap { $0 }.filter { !$0.isEmpty }
                        .joined(separator: " ")
                    return try await router.dispatch(
                        task: task.isEmpty ? type : task,
                        complexity: complexity, priority: "normal",
                        policy: policy, needs: req.needs,
                        privateOnly: privateOnly, risk: "normal")
                }
                return .ok(text)

            case "dispatcher_interact":
                // Batch form: tasks[] submits several subtasks in one call and
                // returns their ids as compact "id:state" lines. Items are
                // strings or {prompt, delivery} objects; every input item gets
                // exactly one result line (errors explicit, never silent skips).
                if let tasks = args["tasks"] as? [Any], !tasks.isEmpty {
                    // Final-review I5: every item inherits the top-level
                    // routing — a private_only request must never route off-device.
                    let routing = DispatcherTools.batchRoutingOptions(args)
                    let batchCap = min(max(int(args["max_prompt_chars"]) ?? 6_000, 400), 100_000)
                    let text = await DispatcherTools.runDispatcherBatch(
                        tasks, maxOutputTokens: int(args["max_output_tokens"]),
                        promptCap: batchCap,
                        workspace: context,
                        thinkingBudget: routing.thinkingBudget) {
                        prompt, promptFile, delivery, maxOut, thinkingBudget in
                        try await router.interact(
                            task: String(prompt.prefix(200)),
                            prompt: promptFile == nil ? prompt : nil,
                            promptFile: promptFile,
                            model: routing.model, policy: routing.policy,
                            complexity: routing.complexity,
                            needs: routing.needs,
                            privateOnly: routing.privateOnly,
                            priority: routing.priority,
                            maxOutputTokens: maxOut,
                            thinkingBudget: thinkingBudget,
                            maxAttempts: routing.maxAttempts,
                            timeout: routing.timeoutSeconds,
                            delivery: delivery,
                            controller: RouterController.identity)
                    }
                    return .ok(text
                        + "\nnext: report the ids; end your turn; accept each "
                        + "DISPATCHER notice with dispatcher_result.")
                }
                var task = (args["task"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var inlinePrompt = nonEmpty(args["prompt"])
                var promptFile: URL?
                defer { if let promptFile { DispatcherTools.removePromptFile(promptFile) } }
                let promptCap = min(max(int(args["max_prompt_chars"]) ?? 6_000, 400), 100_000)
                var clippedNote: String?
                do {
                    // Non-token channel: a path or memory ref is read here and
                    // handed to the router as a file, so its bytes never enter
                    // this conversation. Apply the advertised prompt cap to
                    // the final composed file too, not only inline prompts.
                    if let reference = try DispatcherTools.reference(
                        from: args, workspace: context) {
                        let instruction = nonEmpty(args["instruction"])
                            ?? (task.isEmpty ? "Review the referenced file." : task)
                        let full = [instruction, reference.text].joined(separator: "\n\n")
                        if full.count > promptCap {
                            clippedNote = DispatcherTools.clippedNote(full.count, cap: promptCap)
                        }
                        let body = DispatcherTools.boundedPrompt(full, cap: promptCap)
                        promptFile = try DispatcherTools.writePromptFile(body)
                        task = String(instruction.prefix(200))
                        inlinePrompt = nil
                    }
                } catch {
                    return .error(DispatcherTools.referenceErrorText(error))
                }
                guard !task.isEmpty else {
                    return .error("task, prompt, path, or ref is required")
                }
                // Hard prompt cap: a pasted file must not blow the budget.
                let rawPrompt = inlinePrompt ?? task
                if promptFile == nil, rawPrompt.count > promptCap {
                    clippedNote = DispatcherTools.clippedNote(rawPrompt.count, cap: promptCap)
                }
                let prompt = DispatcherTools.boundedPrompt(rawPrompt, cap: promptCap)
                // The task line is routing metadata, not a payload: keep it short.
                task = String(task.prefix(200))
                let payload = try await router.interact(
                    task: task, prompt: promptFile == nil ? prompt : nil,
                    promptFile: promptFile?.path,
                    model: nonEmpty(args["model"]),
                    policy: nonEmpty(args["policy"]) ?? "balanced",
                    complexity: nonEmpty(args["complexity"]) ?? "medium",
                    needs: nonEmpty(args["needs"]),
                    privateOnly: bool(args["private_only"]) ?? false,
                    priority: nonEmpty(args["priority"]) ?? "normal",
                    maxOutputTokens: int(args["max_output_tokens"]),
                    thinkingBudget: DispatcherTools.clampedThinkingBudget(
                        int(args["thinking_budget"])),
                    maxAttempts: int(args["max_attempts"]),
                    timeout: DispatcherTools.clampedTimeoutSeconds(
                        int(args["timeout_seconds"])),
                    delivery: nonEmpty(args["delivery"]) ?? "push",
                    controller: RouterController.identity)
                // Token-lean single submit: the full interact payload carries
                // profile/local-wake/fallback blocks the primary never needs.
                var compact: [String: Any] = [:]
                for key in ["interaction_id", "job_id", "status", "model", "why"] {
                    if let value = payload[key] { compact[key] = value }
                }
                if let budget = payload["thinking_budget"] {
                    compact["thinking_budget"] = budget
                }
                var warnings = (payload["warnings"] as? [String]) ?? []
                if let clippedNote { warnings.append(clippedNote) }
                if !warnings.isEmpty { compact["warnings"] = warnings }
                compact["next"] = "Report the id; end your turn; accept the "
                    + "DISPATCHER notice with dispatcher_result."
                return .ok(jsonText(compact))

            case "dispatcher_updates":
                guard let id = nonEmpty(args["id"]) else { return .error("id is required") }
                let payload = try await router.queueUpdates(
                    id: id, since: int(args["since"]) ?? 0,
                    wait: min(max(double(args["wait_seconds"]) ?? 0, 0), 60))
                // Compact progress: status plus the last few events without
                // the repeated job fields and timestamps of the raw payload.
                // JSON shape is kept: the dispatcher-ping loop parses it.
                let events = (payload["events"] as? [[String: Any]]) ?? []
                var compact: [String: Any] = [
                    "schema": 1,
                    "job_id": id,
                    "status": (payload["status"] as? String) ?? "unknown",
                    "next": payload["next"] ?? 0,
                ]
                compact["events"] = events.suffix(8).map { event -> [String: Any] in
                    var row: [String: Any] = [
                        "state": (event["state"] as? String) ?? "?",
                        "message": String(((event["message"] as? String) ?? "")
                            .prefix(160)),
                    ]
                    if let error = event["error"] as? String, !error.isEmpty {
                        row["error"] = String(error.prefix(120))
                    }
                    return row
                }
                return .ok(jsonText(compact))

            case "dispatcher_result":
                // Batch form: ids[] polls several jobs in one call. Finished
                // jobs are omitted unless include_done is set, so a poll loop
                // does not re-pay for state it already knows.
                if let ids = args["ids"] as? [String], !ids.isEmpty {
                    let includeDone = args["include_done"] as? Bool ?? false
                    let cap = min(max(int(args["max_chars"]) ?? 200, 120), 8000)
                    // One overall deadline for the whole batch — never timeout × ids.
                    let timeout = DispatcherTools.clampResultWait(
                        double(args["timeout_seconds"]))
                    let requested = Array(ids.prefix(16))
                    let text = await DispatcherTools.runBatchWait(
                        requested, timeoutSeconds: timeout,
                        includeDone: includeDone, cap: cap) { id in
                        try await router.queueGet(id: id)
                    }
                    return .ok(text.isEmpty
                        ? DispatcherTools.terminalOnlyBatchMessage(requested)
                        : text)
                }
                guard let id = nonEmpty(args["id"]) else { return .error("id is required") }
                let timeout = DispatcherTools.clampResultWait(
                    double(args["timeout_seconds"]))
                let job = timeout > 0
                    ? try await router.queueWait(id: id, timeout: timeout)
                    : try await router.queueGet(id: id)
                // Token-conservative by default: digest gives state, size, a
                // hash and the record path plus a short head; the rest is paged
                // with dispatcher_slice. mode=inline keeps the old behaviour.
                let cap = min(max(int(args["max_chars"]) ?? 400, 120), 8000)
                let mode = (nonEmpty(args["mode"]) ?? "digest").lowercased()
                let record = await DispatcherTools.recordPath(id: id, router: router)
                return .ok(DispatcherTools.renderResult(id: id, job: job,
                                                        mode: mode, cap: cap,
                                                        recordPath: record))

            case "dispatcher_slice":
                guard let id = nonEmpty(args["id"]) else { return .error("id is required") }
                let job = try await router.queueGet(id: id)
                let reply = DispatcherTools.resultText(job) ?? ""
                let offset = max(int(args["offset"]) ?? 0, 0)
                let limit = min(max(int(args["limit"]) ?? 2_000, 100), 8_000)
                return .ok(DispatcherTools.sliceText(reply, offset: offset, limit: limit))

            case "dispatcher_jobs":
                let limit = min(max(int(args["limit"]) ?? 20, 1), 100)
                let payload = try await router.queueList(limit: limit)
                // Compact by default: id + state only, unless detail is asked.
                if args["detail"] as? Bool == true { return .ok(jsonText(payload)) }
                let jobs = (payload["jobs"] as? [[String: Any]]) ?? []
                let lines = jobs.prefix(limit).map { DispatcherTools.jobLine($0) }
                return .ok(lines.isEmpty ? "no jobs" : lines.joined(separator: "\n"))

            case "dispatcher_inbox":
                let payload = try await router.queueInbox(
                    workspace: workflowLabel,
                    markRead: bool(args["mark_read"]) ?? true)
                return .ok(jsonText(payload))

            case "dispatcher_cancel":
                guard let id = nonEmpty(args["id"]) else { return .error("id is required") }
                try await router.queueCancel(id: id)
                return .ok("cancelled \(id)")

            case "dispatcher_refresh_registry":
                let payload = try await router.refreshRegistry(
                    probe: bool(args["probe"]) ?? false,
                    assist: bool(args["assist"]) ?? true)
                return .ok(jsonText(payload))

            default:
                return .error("unknown dispatcher tool: \(name)")
            }
        } catch {
            return .error(failureText(error))
        }
    }

    // MARK: - Handoff delivery (claim/ack)

    /// What a notification round produced: the note text, the claims to
    /// acknowledge after the request carrying the note succeeds, and flags the
    /// bulk mark-read safety rule needs.
    struct PendingDelivery {
        let note: String
        let claims: [(jobId: String, token: String)]
        let legacySeen: Bool
        let sawInert: Bool
        /// True when the classifier examined every unread row. A bulk
        /// mark-read is only safe then: clearing rows nobody looked at would
        /// discard handoff notices that were never delivered.
        let scannedAll: Bool
    }

    enum ClaimOutcome {
        case claimed(token: String)
        case deliveredSkip          // core says already delivered: inert
        case ackedOnly              // delivery log had it; core loop closed, no note
        case conflict               // lease held (e.g. an earlier round): inert now
        case legacy(reason: String) // no handoff envelope: best-effort once
    }

    /// Routing options inherited by every batch item from the top-level call
    /// (final-review I5): privacy and selection controls must reach each real
    /// submission, not just the single form.
    static func batchRoutingOptions(_ args: [String: Any]) -> (
        model: String?, policy: String, complexity: String, priority: String,
        needs: String?, privateOnly: Bool, maxAttempts: Int?,
        timeoutSeconds: Int?, thinkingBudget: Int?) {
        (model: nonEmpty(args["model"]),
         policy: nonEmpty(args["policy"]) ?? "balanced",
         complexity: nonEmpty(args["complexity"]) ?? "medium",
         priority: nonEmpty(args["priority"]) ?? "normal",
         needs: nonEmpty(args["needs"]),
         privateOnly: bool(args["private_only"]) ?? false,
         maxAttempts: int(args["max_attempts"]),
         timeoutSeconds: clampedTimeoutSeconds(int(args["timeout_seconds"])),
         thinkingBudget: clampedThinkingBudget(int(args["thinking_budget"])))
    }

    /// Per-dispatch thinking budget for dispatcher_interact: nil keeps the
    /// dispatcher default (off for code tasks, model default otherwise); 0
    /// disables thinking; > 0 allows reasoning. Clamped to 0 ... 100000.
    static func clampedThinkingBudget(_ value: Int?) -> Int? {
        guard let value else { return nil }
        return min(max(value, 0), 100_000)
    }

    /// Per-job timeout in seconds for dispatcher_interact: nil/0 keeps the
    /// location-aware default; otherwise clamped to 10 s ... 7 days.
    static func clampedTimeoutSeconds(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return min(max(value, 10), 604_800)
    }

    /// Pure partition of inbox rows by pre-resolved claim outcomes. Rows are
    /// considered oldest-first; only actionable notices consume the `limit`
    /// budget, and a missing outcome is inert so an unresolved job can never
    /// produce a silent duplicate note.
    static func classifyNotifications(rows: [[String: Any]], limit: Int,
                                      outcomes: [String: ClaimOutcome]) -> PendingDelivery {
        var noteLines: [String] = []
        var claims: [(jobId: String, token: String)] = []
        var legacySeen = false
        var sawInert = false
        var scannedAll = true
        // Oldest-first; only actionable notices consume the limit budget so
        // inert rows can never starve older ready handoffs (final-review C3b).
        for row in rows {
            if noteLines.count >= max(0, limit) { scannedAll = false; break }
            let id = row["job_id"] as? String ?? "?"
            switch outcomes[id] ?? .deliveredSkip {
            case .claimed(let token):
                noteLines.append(noteLine(for: row))
                claims.append((jobId: id, token: token))
            case .legacy:
                noteLines.append(noteLine(for: row))
                legacySeen = true
            case .deliveredSkip, .ackedOnly, .conflict:
                sawInert = true
            }
        }
        return PendingDelivery(note: noteLines.joined(separator: "\n"),
                               claims: claims, legacySeen: legacySeen,
                               sawInert: sawInert, scannedAll: scannedAll)
    }

    private static func noteLine(for row: [String: Any]) -> String {
        let id = row["job_id"] as? String ?? "?"
        let state = row["state"] as? String ?? "?"
        let model = row["model"] as? String ?? ""
        var line = "- \(id) \(state)" + (model.isEmpty ? "" : " via \(model)")
        if let error = row["error"] as? String, !error.isEmpty {
            line += " - error: \(error)"
        }
        return line
    }

    /// Resolve one inbox row into a claim outcome against the core. The
    /// conversation-side delivery log short-circuits ids already inserted
    /// (crash between insert and ack): close the loop in the core without
    /// re-inserting. Controller mismatches are inert — another session owns it.
    private static func resolveClaimOutcome(_ row: [String: Any], router: RouterClient,
                                            identity: String,
                                            deliveredIds: Set<String>) async -> ClaimOutcome {
        let id = row["job_id"] as? String ?? "?"
        // A controller-filtered inbox annotates every row with whether its job
        // carries a handoff envelope. A legacy row (no envelope) can never be
        // claimed: resolve it directly instead of spawning a doomed claim.
        if isLegacyInboxRow(row) { return .legacy(reason: "no handoff envelope") }
        if deliveredIds.contains(id) {
            if let claim = try? await router.queueClaim(id: id, controller: identity),
               let token = claim["token"] as? String {
                _ = try? await router.queueAck(id: id, token: token, via: "notify")
                return .ackedOnly
            }
            return .deliveredSkip
        }
        do {
            let claim = try await router.queueClaim(id: id, controller: identity)
            if (claim["state"] as? String) == "delivered" { return .deliveredSkip }
            if let token = claim["token"] as? String { return .claimed(token: token) }
            return .conflict
        } catch {
            if let failure = error as? RouterClient.Failure {
                switch failure.kind {
                case "not_claimable": return .legacy(reason: failure.detail)
                case "controller_mismatch", "claim_conflict": return .conflict
                default: return .deliveredSkip // stale hint or IO issue: inert
                }
            }
            return .deliveredSkip
        }
    }

    /// Unread completions for this pane's conversation, as a system-prompt note.
    ///
    /// This is how an issuing model gets *told* rather than having to remember
    /// to poll — and delivery is claim-gated, never mark-read-gated: the core's
    /// delivery state (claim/ack) plus the conversation-side delivery log decide
    /// what re-surfaces. The old flow marked the whole inbox read before the
    /// request completed; a crash, Stop, or session switch then lost the notice
    /// forever. Claims are acknowledged only after the request that carries the
    /// note completes successfully (finishDelivery); a failed or cancelled
    /// request leaves the claim to expire and the notice re-delivers.
    static func pendingNotifications(limit: Int = 10, client: RouterClient? = nil,
                                     identity: String? = nil,
                                     workspaceID: String? = nil) async -> PendingDelivery? {
        guard let router = client ?? RouterClient() else { return nil }
        let workspace = workspaceID ?? RouterClient.workspaceID
        // Final-review C2: the caller's captured identity drives every claim —
        // never a global re-read after an await a session switch may have moved.
        let who = identity ?? RouterController.identity ?? workspace
        // Ask only for rows this controller can act on (its own handoffs plus
        // legacy rows). Foreign handoffs are filtered out in the dispatcher:
        // they could never be claimed here, and a backlog of them used to push
        // a fresh completion past the scan window.
        guard let payload = try? await router.queueInbox(workspace: workspace,
                                                         markRead: false,
                                                         controller: who),
              let rows = payload["notifications"] as? [[String: Any]] else { return nil }
        let unread = rows.filter { ($0["read"] as? Bool) != true }
        guard !unread.isEmpty else { return nil }
        let deliveredIds = DispatcherDeliveryLog.deliveredIds(identity: who)
        // Final-review C3b: resolve oldest-first with an early exit once the
        // note budget is full, bounded by a hard candidate cap. Delivered hints
        // are cleared at the source (ack), so this window is the safety net.
        // Legacy rows (annotated by the dispatcher) resolve without a claim
        // subprocess, so the whole window is affordable.
        var outcomes: [String: ClaimOutcome] = [:]
        var actionable = 0
        for row in unread.prefix(500) {
            if actionable >= max(1, limit) { break }
            guard let id = row["job_id"] as? String else { continue }
            let outcome = await resolveClaimOutcome(row, router: router,
                                                    identity: who,
                                                    deliveredIds: deliveredIds)
            outcomes[id] = outcome
            switch outcome {
            case .claimed, .legacy: actionable += 1
            default: break
            }
        }
        let pending = classifyNotifications(rows: unread, limit: limit,
                                            outcomes: outcomes)
        guard !pending.note.isEmpty else { return nil }
        // Legacy (no-envelope) rows keep the old best-effort semantics: cleared
        // by a bulk mark-read, but only on a round with no outstanding handoff
        // claims and no inert handoff rows — marking while either exists could
        // strand an unacked handoff whose hint is the only path back to it.
        // Handoff re-delivery never depends on the read flag.
        if pending.legacySeen && pending.claims.isEmpty && !pending.sawInert
            && pending.scannedAll {
            _ = try? await router.queueInbox(workspace: workspace, markRead: true,
                                             controller: who)
        }
        let header = "DISPATCHER completion "
            + "(accept and read with dispatcher_result {id}):"
        return PendingDelivery(note: header + "\n" + pending.note,
                               claims: pending.claims,
                               legacySeen: pending.legacySeen,
                               sawInert: pending.sawInert,
                               scannedAll: pending.scannedAll)
    }

    /// Claims whose durable dedup record succeeded — only these may be acked.
    /// A failed write leaves the claim to expire (re-delivery), never marking
    /// delivered work the conversation cannot prove it received (final-review C1).
    static func ackableClaims(_ claims: [(jobId: String, token: String)],
                              identity: String,
                              directory: URL? = nil) -> [(jobId: String, token: String)] {
        claims.filter { claim in
            DispatcherDeliveryLog.record(identity: identity,
                                         handoffId: claim.jobId,
                                         directory: directory)
        }
    }

    /// Record durable insertions and acknowledge claims after the request that
    /// carried a notification completed successfully. Failures leave claims to
    /// expire so the notice re-delivers on a later round instead of vanishing.
    static func finishDelivery(_ claims: [(jobId: String, token: String)],
                               identity: String? = nil,
                               directory: URL? = nil) async {
        guard !claims.isEmpty else { return }
        let who = identity ?? RouterController.identity ?? RouterClient.workspaceID
        let router = RouterClient()
        for claim in ackableClaims(claims, identity: who, directory: directory) {
            if let router {
                _ = try? await router.queueAck(id: claim.jobId, token: claim.token,
                                               via: "notify")
            }
        }
    }

    /// One-line hint appended to the capability prompt so a routed model knows
    /// the broker is available natively rather than through a shell.
    static let usageHint = """
    Dispatch: dispatcher_plan(job_types) -> dispatcher_interact(tasks[]) -> \
    report ids -> end turn. Never poll; a DISPATCHER notice carries each \
    completion, and dispatcher_result accepts and reads it. Workers have no \
    tools or filesystem: for files pass a {path, instruction} task \
    (inside this workspace; raise max_prompt_chars). Code tasks run with \
    thinking off (thinking_budget > 0 allows it).
    """

    // MARK: - Job-type planning

    /// Map a requested job type onto the dispatcher's `dispatch` inputs. A
    /// plain type keyword ("code", "research", ...) becomes the task text so
    /// the dispatcher classifies it; capability words ("vision", "tools",
    /// "json", "long-context") also ride in `needs`. A "type: description"
    /// form keeps the description as the task text.
    static func planRequest(_ jobType: String) -> (task: String, needs: String?) {
        let raw = jobType.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = raw.split(separator: ":", maxSplits: 1,
                              omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let head = (parts.first ?? "").lowercased()
        let rest = parts.count > 1 ? parts[1] : ""
        let capabilities: Set<String> = ["vision", "tools", "json", "long-context"]
        let need = capabilities.contains(head) ? head : nil
        let task = rest.isEmpty ? raw : rest
        return (task, need)
    }

    /// Compact one-line rendering of one `dispatch` recommendation: the
    /// dispatcher's pick, then up to three fallbacks (never the full catalog).
    static func planLine(jobType: String, result: [String: Any]) -> String {
        func summary(_ model: [String: Any]) -> String {
            let name = (model["model"] as? String) ?? "?"
            let provider = (model["provider"] as? String) ?? "?"
            let tier = (model["tier"] as? String) ?? "?"
            let klass = (model["capability_class"] as? String) ?? "?"
            let privacy = (model["privacy"] as? String) ?? "?"
            var text = "\(name) [\(provider)/\(tier)/\(klass)/\(privacy)"
            if let ctx = model["context"] as? Int, ctx > 0 { text += " ctx\(ctx)" }
            text += "]"
            if let why = model["rationale"] as? String, !why.isEmpty {
                text += " (\(String(why.prefix(120))))"
            }
            return text
        }
        var parts: [String] = []
        if let primary = result["primary"] as? [String: Any] {
            parts.append("pick " + summary(primary))
        }
        if let fallbacks = result["fallbacks"] as? [[String: Any]], !fallbacks.isEmpty {
            let alts = fallbacks.prefix(3).map { fallback -> String in
                let name = (fallback["model"] as? String) ?? "?"
                let tier = (fallback["tier"] as? String) ?? "?"
                return "\(name) (\(tier))"
            }
            parts.append("also " + alts.joined(separator: ", "))
        }
        return "\(jobType): "
            + (parts.isEmpty ? "no eligible model" : parts.joined(separator: " | "))
    }

    /// Ask the dispatcher for the available models of each requested job type:
    /// one recommendation per type. A type with no eligible model renders an
    /// explicit `unavailable (...)` line, never a silent skip.
    static func runPlan(
        jobTypes: [String],
        fetch: @escaping @Sendable (_ jobType: String) async throws -> [String: Any]
    ) async -> String {
        let wanted = Array(jobTypes.prefix(6))
        var ordered = [String?](repeating: nil, count: wanted.count)
        // Bounded concurrency (3) keeps registry/network probes from stampeding
        // while cutting up to six sequential subprocess round-trips.
        for start in stride(from: 0, to: wanted.count, by: 3) {
            let end = min(start + 3, wanted.count)
            await withTaskGroup(of: (Int, String).self) { group in
                for index in start..<end {
                    let type = wanted[index]
                    group.addTask {
                        do {
                            return (index, planLine(jobType: type,
                                                    result: try await fetch(type)))
                        } catch {
                            let detail: String
                            if let failure = error as? RouterClient.Failure {
                                detail = "\(failure.kind): \(failure.detail)"
                            } else {
                                detail = error.localizedDescription
                            }
                            return (index, "\(type): unavailable (\(detail))")
                        }
                    }
                }
                for await (index, line) in group { ordered[index] = line }
            }
        }
        let lines = ordered.compactMap { $0 }
        return lines.isEmpty ? "no job types" : lines.joined(separator: "\n")
    }

    // MARK: - Completion tracking

    /// Job ids carried by a `dispatcher_interact` result: the single form is
    /// JSON with `interaction_id`/`job_id`; the batch form is one
    /// `<id>:<state>` line per item (`error:` lines and the trailing `next:`
    /// hint are skipped).
    static func jobIDs(fromInteractResult text: String) -> [String] {
        if let data = text.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any] {
            if let id = (object["interaction_id"] as? String)
                ?? (object["job_id"] as? String) ?? (object["id"] as? String),
               !id.isEmpty { return [id] }
            return []
        }
        var ids: [String] = []
        for rawLine in text.split(separator: "\n") {
            let line = String(rawLine)
            let lower = line.lowercased()
            if line.hasPrefix("ERROR") || lower.hasPrefix("error:")
                || lower.hasPrefix("next:") { continue }
            // A real id line is `<id>:<state>`: never prose with whitespace.
            guard let id = line.split(separator: ":", maxSplits: 1).first,
                  !id.isEmpty,
                  !id.contains(where: { $0.isWhitespace }) else { continue }
            ids.append(String(id))
        }
        return ids
    }

    /// True when a controller-filtered inbox row proves it has no handoff
    /// envelope (dispatcher annotation `_handoff: false`), so it resolves as
    /// legacy without a claim subprocess. Rows from an older dispatcher lack
    /// the annotation and take the normal claim path.
    static func isLegacyInboxRow(_ row: [String: Any]) -> Bool {
        (row["_handoff"] as? Bool) == false
    }

    /// Job ids from a `queue handoffs` payload.
    static func handoffIDs(fromHandoffs rows: [[String: Any]]) -> [String] {
        rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            return id
        }
    }

    /// Non-delivered handoff ids owned by this controller identity. Durable
    /// recovery for the idle watcher: the in-memory tracked set does not
    /// survive a restart or a session switch, but the dispatcher's handoff
    /// envelopes do, so pending work can be re-adopted instead of lost.
    static func pendingHandoffIDs(identity: String,
                                  client: RouterClient? = nil) async -> [String] {
        guard let router = client ?? RouterClient() else { return [] }
        guard let rows = try? await router.queueHandoffs(controller: identity)
        else { return [] }
        return handoffIDs(fromHandoffs: rows)
    }

    /// Make sure the dispatcher's queue runner is alive. Pending handoffs do
    /// not progress if the previous runner died with the app (or a crash);
    /// starting it from the app keeps the runner under the app's lifecycle and
    /// Local Network permission. A no-op when a runner already holds the lock.
    static func ensureQueueRunner(client: RouterClient? = nil) async {
        guard let router = client ?? RouterClient() else { return }
        _ = try? await router.ensureQueueRunner()
    }

    /// Job ids whose `dispatcher_result` payload is terminal: the handoffs the
    /// primary has chosen to accept (single JSON or batch lines).
    static func acceptedJobIDs(resultText text: String) -> [String] {
        if let data = text.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any] {
            guard let id = object["id"] as? String, !id.isEmpty else { return [] }
            let state = (object["status"] as? String)
                ?? (object["state"] as? String) ?? ""
            return isTerminalState(state) ? [id] : []
        }
        var ids: [String] = []
        for rawLine in text.split(separator: "\n") {
            let parts = rawLine.split(separator: ":", maxSplits: 2)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, !parts[0].isEmpty,
                  isTerminalState(parts[1]) else { continue }
            ids.append(parts[0])
        }
        return ids
    }

    /// Upper bound for a `dispatcher_result` wait. A long in-turn wait parks
    /// the whole conversation (Send is disabled while streaming), so the
    /// primary must never block on a background job.
    static let maxResultWait: TimeInterval = 30

    static func clampResultWait(_ value: Double?) -> TimeInterval {
        min(max(value ?? 0, 0), maxResultWait)
    }

    /// Close the delivery loop for handoffs the primary accepted by reading a
    /// terminal `dispatcher_result`: claim, record durable delivery, ack.
    /// Already-delivered or claimed handoffs skip - nothing re-delivers.
    static func markAccepted(_ ids: [String], identity: String? = nil,
                             directory: URL? = nil) async {
        guard !ids.isEmpty, let router = RouterClient() else { return }
        let who = identity ?? RouterController.identity ?? RouterClient.workspaceID
        for id in ids {
            guard let claim = try? await router.queueClaim(id: id, controller: who),
                  let token = claim["token"] as? String else { continue }
            guard DispatcherDeliveryLog.record(identity: who, handoffId: id,
                                               directory: directory) else { continue }
            _ = try? await router.queueAck(id: id, token: token, via: "accept")
        }
    }

    /// True when any of these handoffs asked for `push` delivery (wake the
    /// idle conversation). Reads the job's immutable handoff envelope.
    static func requestsPush(_ ids: [String], client: RouterClient? = nil) async -> Bool {
        guard !ids.isEmpty, let router = client ?? RouterClient() else { return false }
        for id in ids {
            guard let job = try? await router.queueGet(id: id),
                  let handoff = job["handoff"] as? [String: Any] else { continue }
            if (handoff["requested_delivery"] as? String) == "push" { return true }
        }
        return false
    }

    // MARK: - Batch handoffs

    /// Delivery modes batch items may request. The decoder accepts all three
    /// for forward compatibility; v1 schemas advertise notify only and the
    /// core validates availability and records fallbacks at submission.
    static let batchDeliveries: Set<String> = ["notify", "inject", "push"]

    /// One decoded `tasks[]` item. `file` is the non-token channel: the
    /// dispatcher reads it, so its bytes never enter this conversation.
    struct BatchItem {
        let prompt: String
        let delivery: String
        let file: URL?
        let thinkingBudget: Int?
    }

    /// Decode one `tasks[]` item: a plain string or an object with "prompt"
    /// (required) and optional "delivery". nil means unusable — callers emit
    /// an explicit error line so nothing vanishes silently.
    static func decodeBatchItem(_ item: Any) -> BatchItem? {
        let prompt: String
        var delivery = "push"
        var thinkingBudget: Int? = nil
        if let s = item as? String {
            prompt = s.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let obj = item as? [String: Any] {
            guard let p = obj["prompt"] as? String else { return nil }
            prompt = p.trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw = obj["delivery"] {
                // Strict (final-review I6a): an unknown or non-string mode is a
                // validation error, never a silent default. Absent = push.
                guard let d = raw as? String, batchDeliveries.contains(d) else {
                    return nil
                }
                delivery = d
            }
            if obj["thinking_budget"] != nil {
                guard let b = int(obj["thinking_budget"]) else { return nil }
                thinkingBudget = clampedThinkingBudget(b)
            }
        } else {
            return nil
        }
        guard !prompt.isEmpty else { return nil }
        return BatchItem(prompt: prompt, delivery: delivery, file: nil,
                         thinkingBudget: thinkingBudget)
    }

    /// A path/ref object that arrived as a JSON string inside `tasks[]` is
    /// decoded back into the object it meant. Models occasionally serialise
    /// the item instead of sending an object; taking the string literally sent
    /// the worker the raw JSON text (clipped to the prompt cap) instead of the
    /// referenced file, which looks like the file was sent but never arrived.
    static func normalizedBatchItem(_ item: Any) -> Any {
        guard let text = item as? String,
              let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any],
              obj["path"] != nil || obj["ref"] != nil,
              obj.keys.allSatisfy({
                  ["path", "ref", "instruction", "delivery", "prompt",
                   "thinking_budget"].contains($0)
              }) else { return item }
        return obj
    }

    /// Decode an item that may carry `path` or `ref` instead of inline text.
    /// A referenced file is composed with its instruction and written to a
    /// private prompt file; the item still yields exactly one result line.
    static func resolveBatchItem(_ item: Any, workspace: URL?,
                                 promptCap: Int = 6_000) -> BatchItem? {
        let normalized = normalizedBatchItem(item)
        guard let obj = normalized as? [String: Any] else {
            return decodeBatchItem(normalized)
        }
        if obj["prompt"] != nil {
            // Same rule as the single form: one input, never a silent preference.
            let hasPath = !((obj["path"] as? String) ?? "").isEmpty
            let hasRef = !((obj["ref"] as? String) ?? "").isEmpty
            if hasPath || hasRef { return nil }
            return decodeBatchItem(obj)
        }
        let resolved: Reference?
        do { resolved = try reference(from: obj, workspace: workspace) }
        catch { return nil }
        guard let reference = resolved else { return nil }
        var delivery = "push"
        if let raw = obj["delivery"] {
            guard let d = raw as? String, batchDeliveries.contains(d) else { return nil }
            delivery = d
        }
        var thinkingBudget: Int? = nil
        if obj["thinking_budget"] != nil {
            guard let b = int(obj["thinking_budget"]) else { return nil }
            thinkingBudget = clampedThinkingBudget(b)
        }
        let instruction = (obj["instruction"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body = boundedPrompt(
            [instruction, reference.text].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            cap: min(max(promptCap, 400), 100_000))
        guard let file = try? writePromptFile(body) else { return nil }
        return BatchItem(prompt: instruction.isEmpty ? "Review the referenced file." : instruction,
                         delivery: delivery, file: file,
                         thinkingBudget: thinkingBudget)
    }

    /// Why one batch item could not be decoded: a stable kind plus a one-line
    /// hint the model can act on. An opaque `invalid_item` gave the agent no
    /// way to tell a rejected path (outside the workspace) from a malformed
    /// task, so it blamed the worker models and resubmitted empty prompts.
    static func batchItemFailure(_ item: Any, workspace: URL?)
        -> (kind: String, detail: String) {
        let normalized = normalizedBatchItem(item)
        guard let obj = normalized as? [String: Any] else {
            return ("invalid_item", "")
        }
        let path = (obj["path"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ref = (obj["ref"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasPath = !path.isEmpty
        let hasRef = !ref.isEmpty
        if obj["prompt"] != nil, hasPath || hasRef {
            return ("invalid_item", "give exactly one of prompt, path or ref")
        }
        if hasPath || hasRef {
            do {
                _ = try reference(from: obj, workspace: workspace)
            } catch let error as ChannelError {
                switch error {
                case .outsideRoots(let p):
                    return ("outside_roots",
                            "\(p) is outside this workspace folder and its memory stores; "
                            + "copy it into the workspace folder or save it as a memory note")
                case .tooLarge(let n):
                    return ("too_large",
                            "file is \(n) bytes (limit \(maxReferenceBytes)); split it")
                case .unreadable(let p):
                    return ("unreadable", "cannot read \(p) as text")
                case .badRef(let r):
                    return ("bad_ref", "\(r) is not memory:<slug>")
                case .ambiguous:
                    return ("invalid_item", "give exactly one of prompt, path or ref")
                case .masterNotAllowed:
                    return ("master_not_allowed",
                            "this workspace has no master-memory grant")
                }
            } catch {
                return ("invalid_item", "")
            }
            if let raw = obj["delivery"],
               !(raw is String && batchDeliveries.contains(raw as? String ?? "")) {
                return ("invalid_item", "delivery must be push, inject or notify")
            }
            return ("invalid_item", "could not prepare the referenced prompt")
        }
        if obj["prompt"] == nil {
            return ("invalid_item", "item needs prompt, path or ref")
        }
        if obj["delivery"] != nil, let raw = obj["delivery"],
           !(raw is String && batchDeliveries.contains(raw as? String ?? "")) {
            return ("invalid_item", "delivery must be push, inject or notify")
        }
        if let prompt = obj["prompt"] as? String,
           prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ("invalid_item", "")
        }
        return ("invalid_item", "")
    }

    /// One `error:` line for a batch item, with its detail kept single-line
    /// and bounded so the result stays compact.
    private static func batchErrorLine(_ index: Int, kind: String,
                                       detail: String) -> String {
        let clean = detail.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let short = clean.count > 160 ? String(clean.prefix(160)) + "..." : clean
        return short.isEmpty ? "error:\(index):\(kind)"
            : "error:\(index):\(kind): \(short)"
    }

    /// Submit decoded batch items through `submit`, returning exactly one
    /// result line per input item in order: "<id>:<state>" on success (with a
    /// ":clipped" marker when the prompt hit max_prompt_chars and a
    /// ":fallback:<mode>" marker when the core recorded an unavailable-mode
    /// fallback), "error:<index>:<kind>" on failure. Injectable so the offline
    /// selftest exercises the real pipeline.
    static func runDispatcherBatch(
        _ items: [Any], maxOutputTokens: Int?, promptCap: Int = 6_000,
        workspace: URL? = nil, thinkingBudget: Int? = nil,
        submit: @escaping @Sendable (_ prompt: String, _ promptFile: String?,
                                     _ delivery: String,
                                     _ maxOutputTokens: Int?,
                                     _ thinkingBudget: Int?) async throws -> [String: Any]
    ) async -> String {
        let prepared = Array(items.enumerated()).prefix(8)
        let overLimit = items.dropFirst(8).enumerated().map {
            "error:\($0.offset + 8):over_limit"
        }
        var ordered = [String?](repeating: nil, count: prepared.count)
        // Submit in bounds of four, preserving one ordered line per input item.
        for start in stride(from: 0, to: prepared.count, by: 4) {
            let end = min(start + 4, prepared.count)
            await withTaskGroup(of: (Int, String).self) { group in
                for position in start..<end {
                    let index = prepared[position].offset
                    let item = prepared[position].element
                    let copy = promptCap
                    group.addTask {
                        guard let decoded = resolveBatchItem(
                            item, workspace: workspace, promptCap: copy) else {
                            let failure = batchItemFailure(item, workspace: workspace)
                            return (position, batchErrorLine(
                                index, kind: failure.kind, detail: failure.detail))
                        }
                        defer { if let file = decoded.file { removePromptFile(file) } }
                        do {
                            let clipped = decoded.prompt.count > copy
                            let bounded = boundedPrompt(decoded.prompt, cap: copy)
                            let payload = try await submit(
                                bounded, decoded.file?.path, decoded.delivery,
                                maxOutputTokens,
                                decoded.thinkingBudget ?? thinkingBudget)
                            let id = payload["interaction_id"] as? String
                                ?? payload["job_id"] as? String
                                ?? payload["id"] as? String ?? "?"
                            let state = (payload["status"] as? String) ?? "queued"
                            var line = "\(id):\(state)"
                            if clipped { line += ":clipped" }
                            if let handoff = payload["handoff"] as? [String: Any],
                               let events = handoff["events"] as? [[String: Any]],
                               events.contains(where: {
                                   ($0["kind"] as? String) == "fallback"
                               }) {
                                line += ":fallback:\((handoff["requested_delivery"] as? String) ?? "?")"
                            }
                            return (position, line)
                        } catch {
                            if let failure = error as? RouterClient.Failure {
                                return (position, batchErrorLine(
                                    index, kind: failure.kind, detail: failure.detail))
                            }
                            return (position, batchErrorLine(
                                index, kind: "submit_failed",
                                detail: error.localizedDescription))
                        }
                    }
                }
                for await (position, line) in group { ordered[position] = line }
            }
        }
        let lines = ordered.compactMap { $0 } + overLimit
        return lines.isEmpty ? "submit failed" : lines.joined(separator: "\n")
    }

    static func isTerminalState(_ state: String) -> Bool {
        // Cancellation is a third terminal outcome: it will never complete.
        state == "succeeded" || state == "failed" || state == "cancelled"
    }

    /// Batch-poll reply when every requested job is already terminal and
    /// include_done is false (so no lines are produced). "all done" hid the
    /// replies from the caller; name the jobs and how to actually read them.
    static func terminalOnlyBatchMessage(_ ids: [String]) -> String {
        "all \(ids.count) requested job(s) are already terminal and omitted "
            + "because include_done is false: \(ids.joined(separator: ",")) "
            + "— read a reply with dispatcher_result {id} or pass "
            + "include_done: true to include finished replies."
    }

    /// Format one compact line per polled job (the dispatcher_result batch
    /// format): terminal jobs are omitted unless includeDone; replies cap at
    /// `cap` chars; a missing job renders "<id>:unknown".
    static func batchResultLines(_ entries: [(id: String, job: [String: Any]?)],
                                 includeDone: Bool, cap: Int) -> [String] {
        var lines: [String] = []
        for entry in entries {
            guard let job = entry.job else {
                lines.append("\(entry.id):unknown")
                continue
            }
            let state = (job["status"] as? String) ?? "?"
            if isTerminalState(state) && !includeDone { continue }
            if let result = job["result"] as? [String: Any],
               let reply = result["reply"] as? String {
                lines.append("\(entry.id):\(state): " + String(reply.prefix(cap)))
            } else if let error = job["error"] as? String,
                      isTerminalState(state) {
                // Only a terminal job has a current error. A queued/running job
                // can still carry the previous autoswitched attempt's failure;
                // printing it made healthy retries look dead.
                lines.append("\(entry.id):\(state): \(error.prefix(160))")
            } else {
                lines.append("\(entry.id):\(state)")
            }
        }
        return lines
    }

    /// Poll ids until all are terminal or ONE overall deadline elapses (never
    /// timeout × ids). `fetch` is injectable so the offline selftest exercises
    /// the real loop. A failed poll keeps the last known state and is retried
    /// within the window; timeout 0 means a single immediate poll.
    static func runBatchWait(
        _ ids: [String], timeoutSeconds: Double, includeDone: Bool, cap: Int,
        fetch: @escaping @Sendable (_ id: String) async throws -> [String: Any]
    ) async -> String {
        let deadline = Date().addingTimeInterval(max(0, min(timeoutSeconds, 600)))
        var latest: [(id: String, job: [String: Any]?)] = ids.map { ($0, nil) }
        var misses = [Int](repeating: 0, count: ids.count)
        while true {
            // Poll the batch concurrently: the wait is bounded by the slowest
            // single fetch, not by ids x latency.
            var fetched: [Int: [String: Any]] = [:]
            var failed: [Int] = []
            await withTaskGroup(of: (Int, [String: Any]?).self) { group in
                for index in latest.indices {
                    if let job = latest[index].job,
                       isTerminalState((job["status"] as? String) ?? "") { continue }
                    let id = latest[index].id
                    group.addTask { (index, try? await fetch(id)) }
                }
                for await (index, job) in group {
                    if let job { fetched[index] = job } else { failed.append(index) }
                }
            }
            for (index, job) in fetched {
                latest[index].job = job
                misses[index] = 0
            }
            for index in failed {
                // An id the router cannot resolve would otherwise be retried
                // for the whole deadline; give up after three tries.
                misses[index] += 1
                if misses[index] >= 3 {
                    latest[index].job = ["id": latest[index].id,
                                         "status": "failed",
                                         "error": "unavailable"]
                }
            }
            let allTerminal = latest.allSatisfy { entry in
                guard let job = entry.job else { return false }
                return isTerminalState((job["status"] as? String) ?? "")
            }
            if allTerminal || Date() >= deadline { break }
            if Task.isCancelled { break }
            // One-second cadence: a subprocess per ID every 400 ms was costly
            // and the router results are durable; terminal jobs are never missed.
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let wait = UInt64(min(1.0, remaining) * 1_000_000_000)
            do { try await Task.sleep(nanoseconds: wait) } catch { break }
        }
        return batchResultLines(latest, includeDone: includeDone, cap: cap)
            .joined(separator: "\n")
    }

    /// Compact dispatcher_jobs line; handoff jobs append their delivery state.
    static func jobLine(_ job: [String: Any]) -> String {
        let id = job["id"] as? String ?? "?"
        let state = (job["status"] as? String) ?? "?"
        var line = "\(id):\(state)"
        if let handoff = job["handoff"] as? [String: Any],
           let ds = handoff["delivery_state"] as? String, !ds.isEmpty {
            line += ":\(ds)"
        }
        if let model = job["model"] as? String { line += " \(model.suffix(24))" }
        return line
    }

    // MARK: - Helpers

    private static func spec(_ name: String, _ description: String,
                             _ properties: [String: Any],
                             _ required: [String]) -> [String: Any] {
        ["type": "function", "function": [
            "name": name,
            "description": description,
            "parameters": ["type": "object", "properties": properties,
                           "required": required] as [String: Any],
        ]]
    }

    private static func parse(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let d = value as? Double { return Int(d) }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let n = value as? Int { return Double(n) }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? Int { return n != 0 }
        if let s = value as? String {
            switch s.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        }
        return nil
    }

    private static func failureText(_ error: Error) -> String {
        if let failure = error as? RouterClient.Failure {
            let hint: String
            switch failure.kind {
            case "registry": hint = "The dispatcher's registry is missing or corrupt; reinstall cowcat.ai."
            case "unknown_model": hint = "That model is not in the dispatcher registry; pick another or ask it to refresh."
            case "paid_disabled": hint = "Paid models are off; enable them in the Dispatcher dashboard."
            case "network": hint = "The provider could not be reached; check the server or network."
            case "timeout": hint = "The provider did not answer in time; retry or pick another model."
            default: hint = "Check the Dispatcher dashboard for details."
            }
            return "Dispatcher error (\(failure.kind), code \(failure.code)): "
                + "\(failure.detail). \(hint)"
        }
        return "Dispatcher failed: \(error.localizedDescription). "
            + "Check the Dispatcher dashboard for details."
    }

    /// Keep the model's context small: a full job record carries paths,
    /// timestamps and heartbeat fields that matter to the CLI, not to a model.
    /// Caps long reply text so a poll costs a bounded number of tokens.
    private static func truncate(_ job: [String: Any], cap: Int) -> [String: Any] {
        guard var result = job["result"] as? [String: Any],
              let reply = result["reply"] as? String, reply.count > cap else {
            return job
        }
        var out = job
        result["reply"] = String(reply.prefix(cap))
        result["reply_chars"] = reply.count
        result["truncated"] = true
        out["result"] = result
        return out
    }

    private static func condense(_ job: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in ["id", "status", "model", "provider"] {
            if let value = job[key], !(value is NSNull) { out[key] = value }
        }
        let state = (job["status"] as? String)
            ?? (job["state"] as? String) ?? "unknown"
        out["status"] = state
        // Only a terminal job has a current error: after an autoswitch the
        // previous attempt's failure lingers in `error` while the replacement
        // runs, and showing it made healthy retries look dead.
        if isTerminalState(state), let error = job["error"], !(error is NSNull) {
            out["error"] = error
        }
        if let events = job["events"] as? [[String: Any]], events.count > 0,
           job["include_events"] as? Bool == true {
            out["events"] = events.suffix(8).map { event in
                ["ts": event["ts"] ?? "", "state": event["state"] ?? "",
                 "message": event["message"] ?? ""]
            }
        }
        if let result = job["result"] as? [String: Any] {
            var trimmed: [String: Any] = [:]
            // Usage/accounting fields are for the dashboard, not the model.
            for key in ["reply", "finish_reason"] {
                if let value = result[key] { trimmed[key] = value }
            }
            out["result"] = trimmed
        }
        return out
    }

    private static func jsonText(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    // MARK: - Non-token channels (paths, refs, handles)

    /// A file or memory note handed to the dispatcher instead of pasted text.
    struct Reference {
        let text: String
        let label: String
    }

    enum ChannelError: LocalizedError {
        case outsideRoots(String)
        case unreadable(String)
        case tooLarge(Int)
        case badRef(String)
        case ambiguous
        case masterNotAllowed

        var errorDescription: String? {
            switch self {
            case .outsideRoots(let p):
                return "path is outside the workspace and its memory stores: \(p)"
            case .unreadable(let p):
                return "cannot read \(p) as text"
            case .tooLarge(let n):
                return "file is \(n) bytes; a referenced file must be under "
                    + "\(DispatcherTools.maxReferenceBytes) bytes - dispatch a path "
                    + "to a worker that can summarize it instead"
            case .badRef(let r):
                return "unrecognised ref '\(r)' (use memory:<slug> or memory:master:<slug>)"
            case .ambiguous:
                return "give exactly one of prompt, path or ref"
            case .masterNotAllowed:
                return "this workspace has not been allowed to use master memory; "
                    + "ask the user to grant it in Settings -> Memory"
            }
        }
    }

    /// A referenced file is read whole, so it is capped: past this size the
    /// right move is a worker that summarizes, not a bigger prompt.
    static let maxReferenceBytes = 262_144

    /// Directories a path reference may read from: the workspace and its own
    /// store under the memory root, plus master memory when this workspace is
    /// granted. Anything else (a home directory, ~/.ssh, dispatcher state,
    /// another workspace's private store) is refused, so a model cannot hand
    /// a secret to a cloud worker by path.
    static func inputRoots(workspace: URL?) -> [URL] {
        let base = workspace ?? MemoryAccess.activeWorkspaceURL
        var roots = [base, MemoryAccess.workspaceStore(base)]
        // The master store is shared and gated per workspace. Adding it
        // unconditionally would make `path` a way around that gate.
        if MemoryAccess.masterAllowed(base) {
            roots.append(MasterMemory.root)
        }
        return roots.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
    }

    /// Resolve `path` or `ref` on a tool-call object, or nil when neither is
    /// present. Both at once is an error rather than a silent preference.
    static func reference(from args: [String: Any], workspace: URL?) throws -> Reference? {
        let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = (args["ref"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPath = !(path ?? "").isEmpty
        let hasRef = !(ref ?? "").isEmpty
        if hasPath && hasRef { throw ChannelError.ambiguous }
        if hasRef { return try resolveRef(ref ?? "", workspace: workspace) }
        if hasPath { return try resolvePath(path ?? "", workspace: workspace) }
        return nil
    }

    /// Note for the caller when the prompt was clipped. The truncation marker
    /// inside the prompt is seen by the worker, not by the agent that
    /// dispatched it; this makes sure the dispatcher knows the input was cut.
    static func clippedNote(_ total: Int, cap: Int) -> String {
        "prompt clipped to \(cap) of \(total) chars; raise max_prompt_chars or split input"
    }

    /// Applies the advertised prompt cap once, with a visible truncation marker.
    static func boundedPrompt(_ raw: String, cap: Int) -> String {
        guard raw.count > cap else { return raw }
        return String(raw.prefix(cap))
            + "\n[...truncated \(raw.count - cap) chars]"
    }

    static func resolveRef(_ raw: String, workspace: URL?) throws -> Reference {
        guard raw.hasPrefix("memory:") else { throw ChannelError.badRef(raw) }
        var rest = String(raw.dropFirst("memory:".count))
        let store: URL
        if rest.hasPrefix("master:") {
            guard MemoryAccess.masterAllowed(workspace ?? MemoryAccess.activeWorkspaceURL) else {
                throw ChannelError.masterNotAllowed
            }
            rest = String(rest.dropFirst("master:".count))
            store = MasterMemory.root
        } else {
            store = MemoryAccess.workspaceStore(workspace ?? MemoryAccess.activeWorkspaceURL)
        }
        guard !rest.isEmpty, MasterMemory.slugIsValid(rest) else {
            throw ChannelError.badRef(raw)
        }
        let noteURL = store.appendingPathComponent(rest + ".md")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: noteURL.path),
              (attributes[.type] as? FileAttributeType) != .typeDirectory else {
            throw ChannelError.unreadable(raw)
        }
        // Check the original file size before read's truncating limit: an
        // oversized note must be refused as too large, never accepted clipped.
        let originalBytes = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard originalBytes <= maxReferenceBytes else {
            throw ChannelError.tooLarge(originalBytes)
        }
        guard let text = try? MasterMemory.read(rest, in: store,
                                               limit: maxReferenceBytes) else {
            throw ChannelError.unreadable(raw)
        }
        return Reference(text: text, label: rest)
    }

    static func resolvePath(_ raw: String, workspace: URL?) throws -> Reference {
        let base = (workspace ?? MemoryAccess.activeWorkspaceURL).standardizedFileURL
        let expanded = (raw as NSString).expandingTildeInPath
        let url = (expanded.hasPrefix("/")
                   ? URL(fileURLWithPath: expanded)
                   : base.appendingPathComponent(expanded))
            .standardizedFileURL.resolvingSymlinksInPath()
        let roots = inputRoots(workspace: workspace)
        let inside = roots.contains {
            url.path == $0.path || url.path.hasPrefix($0.path + "/")
        }
        // A master grant opens master memory at the root, not other
        // workspaces' private stores under workspaces/.
        guard inside, !MemoryAccess.isAnotherWorkspaceStore(url, workspace: workspace) else {
            throw ChannelError.outsideRoots(raw)
        }
        // Stat before reading: a multi-gigabyte file must be refused, not loaded
        // into memory and then rejected.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) != .typeDirectory else {
            throw ChannelError.unreadable(raw)
        }
        let bytes = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard bytes <= maxReferenceBytes else { throw ChannelError.tooLarge(bytes) }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            throw ChannelError.unreadable(raw)
        }
        return Reference(text: text, label: url.lastPathComponent)
    }

    /// Writes the composed prompt to a private temporary file the router reads.
    static func writePromptFile(_ text: String) throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("cowcat-dispatch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        do {
            let file = dir.appendingPathComponent("prompt.txt")
            try text.write(to: file, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file
        } catch {
            // Never leave a half-written prompt (or its directory) behind.
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    /// Removes the prompt file and its private directory after submission.
    static func removePromptFile(_ file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    static func referenceErrorText(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    /// The reply text of a finished job, whichever shape the router used.
    static func resultText(_ job: [String: Any]) -> String? {
        if let result = job["result"] as? [String: Any] {
            if let reply = result["reply"] as? String { return reply }
            if let text = result["text"] as? String { return text }
        }
        if let text = job["result"] as? String { return text }
        return nil
    }

    /// `dispatcher_result` rendering. digest (default) keeps the record small:
    /// state, size, hash, record path and a head; the rest is paged by
    /// dispatcher_slice. inline preserves the previous truncate-and-return.
    static func renderResult(id: String, job: [String: Any], mode: String,
                             cap: Int, recordPath: String? = nil) -> String {
        if mode == "inline" {
            return jsonText(truncate(condense(job), cap: cap))
        }
        let reply = resultText(job) ?? ""
        var out = condense(job)
        // condense() keeps the whole reply; a digest or handle must never ship it.
        out.removeValue(forKey: "result")
        out["id"] = id
        out["chars"] = reply.count
        if let recordPath { out["file"] = recordPath }
        if !reply.isEmpty {
            out["sha256"] = shortHash(reply)
            if mode != "handle" {
                let head = String(reply.prefix(min(cap, 400)))
                out["result"] = ["reply": head]
                if reply.count > head.count {
                    out["more"] = "\(head.count) of \(reply.count) chars shown; "
                        + "dispatcher_slice id=\(id) offset=\(head.count)"
                }
            }
        }
        return jsonText(out)
    }

    /// One page of a reply, with explicit bounds so the model knows where it is.
    static func sliceText(_ text: String, offset: Int, limit: Int) -> String {
        let offset = max(offset, 0)
        let total = text.count
        guard total > 0 else { return "no reply text" }
        guard offset < total else { return "[end: reply is \(total) chars]" }
        let start = text.index(text.startIndex, offsetBy: offset)
        let end = text.index(start, offsetBy: min(limit, total - offset))
        let bounds = "[\(offset)..<\(min(offset + limit, total)) of \(total) chars]"
        return bounds + "\n" + String(text[start..<end])
    }

    static func shortHash(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
    }

    /// Where the router keeps a job's record. Asked of the router (`queue
    /// status` reports its state dir) and cached, so a checkout and a bundle
    /// both resolve without duplicating the home rules here.
    nonisolated(unsafe) private static var cachedStateDir: URL?
    private static let stateDirLock = NSLock()

    private static func stateDirSnapshot() -> URL? {
        stateDirLock.lock()
        defer { stateDirLock.unlock() }
        return cachedStateDir
    }

    private static func cacheStateDir(_ base: URL) {
        stateDirLock.lock()
        cachedStateDir = base
        stateDirLock.unlock()
    }

    static func recordPath(id: String, router: RouterClient) async -> String? {
        if let cached = stateDirSnapshot() {
            return cached.appendingPathComponent("queue/jobs/\(id).json").path
        }
        guard let status = try? await router.queueStatus(),
              let dir = status["state_dir"] as? String, !dir.isEmpty else { return nil }
        let base = URL(fileURLWithPath: dir, isDirectory: true)
        cacheStateDir(base)
        return base.appendingPathComponent("queue/jobs/\(id).json").path
    }
}
