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
                 """,
                 ["tasks": ["type": "array",
                            "description": "Up to 8 self-contained prompts in one call; returns one id line per item. Keep each packet within max_prompt_chars (default 6000); split larger input. Items: string or {\"prompt\": \"...\", \"delivery\": \"push|inject|notify\"}. Prefer this over single submits.",
                            "items": ["anyOf": [["type": "string"],
                                                ["type": "object",
                                                 "properties": [
                                                     "prompt": ["type": "string"],
                                                     "delivery": ["type": "string", "enum": ["push", "inject", "notify"]],
                                                 ],
                                                 "required": ["prompt"]]]]],
                  "max_prompt_chars": ["type": "integer",
                                       "description": "Per-packet prompt cap (default 6000, max 24000). Longer prompts are truncated with a marker; split the input across packets instead."],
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
                  "max_attempts": ["type": "integer",
                                   "description": "Retries with fallback models on failure. Default 3."],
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
                 a result the user is waiting on. ids[] polls several; done \
                 jobs are omitted unless include_done.
                 """,
                 ["ids": ["type": "array", "items": ["type": "string"],
                          "description": "Batch form: poll several ids in one call."],
                  "include_done": ["type": "boolean",
                                   "description": "Include finished jobs in a batch poll. Default false."],
                  "max_chars": ["type": "integer",
                                "description": "Reply cap in characters. Default 400 (batch 200)."],
                  "id": ["type": "string"],
                  "timeout_seconds": ["type": "number",
                                      "description": "Brief wait (0-30) when the user is waiting on this exact result; never for a background job. In the ids[] batch form it is one overall deadline. Default 0."]],
                 []),
            spec("dispatcher_jobs",
                 """
                 This workspace's dispatched jobs, newest first.
                 """,
                 ["limit": ["type": "integer", "description": "Maximum jobs to return. Default 20."]],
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

    static func execute(name: String, argumentsJSON: String) async -> ToolResult {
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
                    let text = await DispatcherTools.runDispatcherBatch(
                        tasks, maxOutputTokens: int(args["max_output_tokens"])) {
                        prompt, delivery, maxOut in
                        try await router.interact(
                            task: String(prompt.prefix(200)), prompt: prompt,
                            model: routing.model, policy: routing.policy,
                            complexity: routing.complexity,
                            needs: routing.needs,
                            privateOnly: routing.privateOnly,
                            priority: routing.priority,
                            maxOutputTokens: maxOut,
                            maxAttempts: routing.maxAttempts,
                            delivery: delivery,
                            controller: RouterController.identity)
                    }
                    return .ok(text
                        + "\nnext: report the ids; end your turn; accept each "
                        + "DISPATCHER notice with dispatcher_result.")
                }
                let task = (args["task"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !task.isEmpty else { return .error("task is required") }
                // Hard prompt cap: a pasted file must not blow the budget.
                let rawPrompt = (args["prompt"] as? String).flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                } ?? task
                let promptCap = min(max(int(args["max_prompt_chars"]) ?? 6_000, 400), 24_000)
                let prompt = rawPrompt.count > promptCap
                    ? String(rawPrompt.prefix(promptCap))
                        + "\n[...truncated \(rawPrompt.count - promptCap) chars]"
                    : rawPrompt
                var payload = try await router.interact(
                    task: task, prompt: prompt,
                    model: nonEmpty(args["model"]),
                    policy: nonEmpty(args["policy"]) ?? "balanced",
                    complexity: nonEmpty(args["complexity"]) ?? "medium",
                    needs: nonEmpty(args["needs"]),
                    privateOnly: bool(args["private_only"]) ?? false,
                    priority: nonEmpty(args["priority"]) ?? "normal",
                    maxOutputTokens: int(args["max_output_tokens"]),
                    maxAttempts: int(args["max_attempts"]),
                    delivery: nonEmpty(args["delivery"]) ?? "push",
                    controller: RouterController.identity)
                // Token-lean single submit: the full interact payload carries
                // profile/local-wake/fallback blocks the primary never needs.
                var compact: [String: Any] = [:]
                for key in ["interaction_id", "job_id", "status", "model", "why"] {
                    if let value = payload[key] { compact[key] = value }
                }
                if let warnings = payload["warnings"] as? [String],
                   !warnings.isEmpty { compact["warnings"] = warnings }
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
                    let text = await DispatcherTools.runBatchWait(
                        Array(ids.prefix(16)), timeoutSeconds: timeout,
                        includeDone: includeDone, cap: cap) { id in
                        try await router.queueGet(id: id)
                    }
                    return .ok(text.isEmpty ? "all done" : text)
                }
                guard let id = nonEmpty(args["id"]) else { return .error("id is required") }
                let timeout = DispatcherTools.clampResultWait(
                    double(args["timeout_seconds"]))
                let job = timeout > 0
                    ? try await router.queueWait(id: id, timeout: timeout)
                    : try await router.queueGet(id: id)
                // Token-conservative by default: replies are truncated to
                // max_chars (800) with an explicit marker; ask for more only
                // when the job actually needs it.
                let cap = min(max(int(args["max_chars"]) ?? 400, 120), 8000)
                return .ok(jsonText(truncate(condense(job), cap: cap)))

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
                    workspace: RouterClient.workspaceID,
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
        needs: String?, privateOnly: Bool, maxAttempts: Int?) {
        (model: nonEmpty(args["model"]),
         policy: nonEmpty(args["policy"]) ?? "balanced",
         complexity: nonEmpty(args["complexity"]) ?? "medium",
         priority: nonEmpty(args["priority"]) ?? "normal",
         needs: nonEmpty(args["needs"]),
         privateOnly: bool(args["private_only"]) ?? false,
         maxAttempts: int(args["max_attempts"]))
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
        // Oldest-first; only actionable notices consume the limit budget so
        // inert rows can never starve older ready handoffs (final-review C3b).
        for row in rows {
            if noteLines.count >= max(0, limit) { break }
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
                               sawInert: sawInert)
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
                                     identity: String? = nil) async -> PendingDelivery? {
        guard let router = client ?? RouterClient() else { return nil }
        let workspace = RouterClient.workspaceID
        guard let payload = try? await router.queueInbox(workspace: workspace,
                                                         markRead: false),
              let rows = payload["notifications"] as? [[String: Any]] else { return nil }
        let unread = rows.filter { ($0["read"] as? Bool) != true }
        guard !unread.isEmpty else { return nil }

        // Final-review C2: the caller's captured identity drives every claim —
        // never a global re-read after an await a session switch may have moved.
        let who = identity ?? RouterController.identity ?? workspace
        let deliveredIds = DispatcherDeliveryLog.deliveredIds(identity: who)
        // Final-review C3b: resolve oldest-first with an early exit once the
        // note budget is full, bounded by a hard candidate cap. Delivered hints
        // are cleared at the source (ack), so this window is the safety net.
        var outcomes: [String: ClaimOutcome] = [:]
        var actionable = 0
        for row in unread.prefix(50) {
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
        var pending = classifyNotifications(rows: unread, limit: limit,
                                            outcomes: outcomes)
        guard !pending.note.isEmpty else { return nil }
        // Legacy (no-envelope) rows keep the old best-effort semantics: cleared
        // by a bulk mark-read, but only on a round with no outstanding handoff
        // claims and no inert handoff rows — marking while either exists could
        // strand an unacked handoff whose hint is the only path back to it.
        // Handoff re-delivery never depends on the read flag.
        if pending.legacySeen && pending.claims.isEmpty && !pending.sawInert {
            _ = try? await router.queueInbox(workspace: workspace, markRead: true)
        }
        let header = "DISPATCHER completion "
            + "(accept and read with dispatcher_result {id}):"
        return PendingDelivery(note: header + "\n" + pending.note,
                               claims: pending.claims,
                               legacySeen: pending.legacySeen,
                               sawInert: pending.sawInert)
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
    completion, and dispatcher_result accepts and reads it.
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
        var lines: [String] = []
        for type in jobTypes.prefix(6) {
            do {
                lines.append(planLine(jobType: type, result: try await fetch(type)))
            } catch {
                let detail: String
                if let failure = error as? RouterClient.Failure {
                    detail = "\(failure.kind): \(failure.detail)"
                } else {
                    detail = error.localizedDescription
                }
                lines.append("\(type): unavailable (\(detail))")
            }
        }
        return lines.isEmpty ? "no job types" : lines.joined(separator: "\n")
    }

    // MARK: - Completion tracking

    /// Job ids carried by a `dispatcher_interact` result: the single form is
    /// JSON with `interaction_id`/`job_id`; the batch form is one
    /// `<id>:<state>` line per item (`error:` lines are skipped).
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
            if line.hasPrefix("ERROR") || line.hasPrefix("error:") { continue }
            guard let id = line.split(separator: ":", maxSplits: 1).first,
                  !id.isEmpty else { continue }
            ids.append(String(id))
        }
        return ids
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

    /// Decode one `tasks[]` item: a plain string or an object with "prompt"
    /// (required) and optional "delivery". nil means unusable — callers emit
    /// an explicit error line so nothing vanishes silently.
    static func decodeBatchItem(_ item: Any) -> (prompt: String, delivery: String)? {
        let prompt: String
        var delivery = "push"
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
        } else {
            return nil
        }
        guard !prompt.isEmpty else { return nil }
        return (prompt, delivery)
    }

    /// Submit decoded batch items through `submit`, returning exactly one
    /// result line per input item in order: "<id>:<state>" on success (with a
    /// ":fallback:<mode>" marker when the core recorded an unavailable-mode
    /// fallback), "error:<index>:<kind>" on failure. Injectable so the offline
    /// selftest exercises the real pipeline.
    static func runDispatcherBatch(
        _ items: [Any], maxOutputTokens: Int?,
        submit: @escaping @Sendable (_ prompt: String, _ delivery: String,
                                     _ maxOutputTokens: Int?) async throws -> [String: Any]
    ) async -> String {
        var lines: [String] = []
        for (index, item) in items.enumerated() {
            if index >= 8 {
                // One line per input item contract (final-review I6a): over-cap
                // items are explicit errors, never silent drops.
                lines.append("error:\(index):over_limit")
                continue
            }
            guard let decoded = decodeBatchItem(item) else {
                lines.append("error:\(index):invalid_item")
                continue
            }
            do {
                let payload = try await submit(String(decoded.prompt.prefix(6_000)),
                                               decoded.delivery, maxOutputTokens)
                let id = payload["job_id"] as? String
                    ?? payload["id"] as? String ?? "?"
                let state = (payload["status"] as? String) ?? "queued"
                var line = "\(id):\(state)"
                if let handoff = payload["handoff"] as? [String: Any],
                   let events = handoff["events"] as? [[String: Any]],
                   events.contains(where: { ($0["kind"] as? String) == "fallback" }) {
                    line += ":fallback:\((handoff["requested_delivery"] as? String) ?? "?")"
                }
                lines.append(line)
            } catch {
                let kind = (error as? RouterClient.Failure)?.kind ?? "submit_failed"
                lines.append("error:\(index):\(kind)")
            }
        }
        return lines.isEmpty ? "submit failed" : lines.joined(separator: "\n")
    }

    static func isTerminalState(_ state: String) -> Bool {
        // Cancellation is a third terminal outcome: it will never complete.
        state == "succeeded" || state == "failed" || state == "cancelled"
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
            } else if let error = job["error"] as? String {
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
        while true {
            for index in latest.indices {
                if let job = latest[index].job,
                   isTerminalState((job["status"] as? String) ?? "") { continue }
                if let fresh = try? await fetch(latest[index].id) {
                    latest[index].job = fresh
                }
            }
            let allTerminal = latest.allSatisfy { entry in
                guard let job = entry.job else { return false }
                return isTerminalState((job["status"] as? String) ?? "")
            }
            if allTerminal || Date() >= deadline { break }
            try? await Task.sleep(nanoseconds: 400_000_000)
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
        for key in ["id", "status", "model", "provider", "error"] {
            if let value = job[key], !(value is NSNull) { out[key] = value }
        }
        out["status"] = job["status"] ?? job["state"] ?? "unknown"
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
}
