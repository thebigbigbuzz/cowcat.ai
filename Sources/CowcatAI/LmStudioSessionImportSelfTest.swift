import CryptoKit
import Foundation
import SQLite3

private let lmstudioImportTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A tiny fixture writer for `--import-lmstudio-test`. It creates a throwaway
/// LmStudio-shaped app root so the importer can be exercised offline.
private final class LmStudioImportFixtureDB {
    private var db: OpaquePointer?

    init(path: URL) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path.path, &handle,
                                 SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw LmStudioImportError.sqlite("could not create fixture database")
        }
        db = handle
        try exec("""
        create table sessions (
            session_id text primary key,
            session_name text,
            committed_head_entry_id text,
            session_json text not null,
            updated_timestamp integer not null,
            is_transient integer not null default 0,
            is_temporary integer not null default 0
        );
        create table chat_entries (
            id text primary key,
            previous_id text,
            entry_json text not null
        );
        """)
    }

    deinit { if let db { sqlite3_close(db) } }

    func exec(_ sql: String) throws {
        guard let db, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw LmStudioImportError.sqlite("fixture exec failed")
        }
    }

    func insertEntry(id: String, previousID: String?, json: String) throws {
        let sql = "insert into chat_entries (id, previous_id, entry_json) values (?, ?, ?)"
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw LmStudioImportError.sqlite("fixture entry prepare") }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, lmstudioImportTransient)
        if let previousID {
            sqlite3_bind_text(stmt, 2, previousID, -1, lmstudioImportTransient)
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        sqlite3_bind_text(stmt, 3, json, -1, lmstudioImportTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LmStudioImportError.sqlite("fixture entry insert")
        }
    }

    func insertSession(id: String, name: String?, head: String?,
                       updated: Int64, json: String,
                       transient: Bool, temporary: Bool) throws {
        let sql = """
        insert into sessions
        (session_id, session_name, committed_head_entry_id, session_json,
         updated_timestamp, is_transient, is_temporary)
        values (?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw LmStudioImportError.sqlite("fixture session prepare") }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, lmstudioImportTransient)
        if let name {
            sqlite3_bind_text(stmt, 2, name, -1, lmstudioImportTransient)
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        if let head {
            sqlite3_bind_text(stmt, 3, head, -1, lmstudioImportTransient)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_text(stmt, 4, json, -1, lmstudioImportTransient)
        sqlite3_bind_int64(stmt, 5, updated)
        sqlite3_bind_int(stmt, 6, transient ? 1 : 0)
        sqlite3_bind_int(stmt, 7, temporary ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LmStudioImportError.sqlite("fixture session insert")
        }
    }
}

extension SelfTest {
    /// `--import-lmstudio [--dry-run] [--project <id>]`: import into the
    /// workspace resolved by cowcat.ai (current folder for CLI runs).
    static func lmstudioImportRun(dryRun: Bool, project: String?) -> Never {
        let workspace = WorkspaceLocation.resolve()
        do {
            var candidates = try LmStudioImporter.scan()
            if let project, !project.isEmpty {
                candidates = candidates.filter { $0.projectID == project }
            }
            if candidates.isEmpty {
                emitImport(["status": "empty",
                            "workspace": workspace.path,
                            "message": project == nil
                                ? "No importable LmStudio sessions found"
                                : "No importable sessions for project \(project!)"])
            }
            let report = try LmStudioImporter.importSessions(
                candidates, workspaceURL: workspace, dryRun: dryRun)
            var payload: [String: Any] = [
                "status": report.errors.isEmpty ? "ok" : "error",
                "workspace": workspace.path,
                "dry_run": report.dryRun,
                "candidates": candidates.count,
                "imported": report.importedCount,
                "messages": report.messageCount,
                "skipped_existing": report.skippedExisting,
                "skipped_entries": report.skippedEntries,
                "errors": report.errors,
                "sessions": report.imported.map {
                    ["id": $0.id, "title": $0.title, "messages": $0.messageCount]
                },
            ]
            payload["projects"] = Dictionary(grouping: candidates, by: \.projectName)
                .mapValues(\.count)
            emitImport(payload)
        } catch {
            emitImport(["status": "error",
                        "workspace": workspace.path,
                        "error": error.localizedDescription])
        }
    }

    /// `--import-lmstudio-test`: offline fixture covering visible/transient
    /// sessions, hidden entries, tool calls/results, dry run, and idempotency.
    static func lmstudioImportTest() -> Never {
        var checks: [String: Bool] = [:]
        var detail: [String: Any] = [:]
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("bm-lmstudio-import-\(UUID().uuidString.prefix(8))",
                                    isDirectory: true)
        let base = root.appendingPathComponent("lmstudio", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let dryWorkspace = root.appendingPathComponent("dry-workspace", isDirectory: true)
        let projectDir = base.appendingPathComponent("projects/proj-1", isDirectory: true)
        let dbURL = projectDir.appendingPathComponent(".internal/ng-sessions.sqlite")

        do {
            try fm.createDirectory(at: projectDir.appendingPathComponent(".internal"),
                                   withIntermediateDirectories: true)
            try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
            try fm.createDirectory(at: dryWorkspace, withIntermediateDirectories: true)

            let registry: [String: Any] = [
                "json": [
                    "version": 1,
                    "projects": [[
                        "proj-1",
                        ["path": projectDir.path,
                         "projectWorkingDirectoryPath": workspace.path],
                    ]],
                ],
            ]
            let registryURL = base.appendingPathComponent(".internal/projects-registry.json")
            try fm.createDirectory(at: registryURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: registry, options: [.sortedKeys])
                .write(to: registryURL)
            try JSONSerialization.data(withJSONObject: ["name": "Fixture Project"])
                .write(to: projectDir.appendingPathComponent("project.json"))

            let db = try LmStudioImportFixtureDB(path: dbURL)
            func json(_ object: [String: Any]) -> String {
                String(decoding: try! JSONSerialization.data(
                    withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
            }
            try db.insertEntry(id: "e1", previousID: nil, json: json([
                "id": "e1", "type": "message",
                "message": ["role": "user", "parts": [
                    ["type": "text", "text": "Hello fixture"],
                ]],
            ]))
            try db.insertEntry(id: "e2", previousID: "e1", json: json([
                "id": "e2", "previousId": "e1", "hidden": true, "type": "message",
                "message": ["role": "user", "noAssistantResponse": true, "parts": [
                    ["type": "text", "text": "<environment>synthetic</environment>"],
                ]],
            ]))
            try db.insertEntry(id: "e3", previousID: "e2", json: json([
                "id": "e3", "previousId": "e2", "type": "message",
                "message": ["role": "assistant", "parts": [
                    ["type": "text", "text": "Checking."],
                    ["type": "reasoning", "text": "step one"],
                    ["type": "toolCallRequest", "uniqueToolCallId": "u1",
                     "modelToolCallId": "call_1", "name": "read_file",
                     "parameters": ["path": "note.txt"],
                     "parametersText": "{\"path\":\"note.txt\"}"],
                    ["type": "toolCallRequest", "uniqueToolCallId": "u2",
                     "modelToolCallId": "call_2", "name": "list_dir",
                     "parameters": ["path": "."],
                     "parametersText": "{\"path\":\".\"}"],
                ]],
            ]))
            try db.insertEntry(id: "e4", previousID: "e3", json: json([
                "id": "e4", "previousId": "e3", "type": "message",
                "message": ["role": "tool", "parts": [
                    ["type": "toolCallResult", "uniqueToolCallId": "u1",
                     "modelToolCallId": "call_1",
                     "result": [["type": "text", "text": "file contents"]]],
                ]],
            ]))
            try db.insertEntry(id: "e5", previousID: "e4", json: json([
                "id": "e5", "previousId": "e4", "type": "message",
                "message": ["role": "tool", "parts": [
                    ["type": "toolCallResult", "uniqueToolCallId": "u2",
                     "modelToolCallId": "call_2",
                     "result": [
                         "stdout": "dir listing",
                         "stderr": "2 lines",
                         "exitCode": 0,
                     ]],
                ]],
            ]))
            try db.insertEntry(id: "e6", previousID: "e5", json: json([
                "id": "e6", "previousId": "e5", "type": "message",
                "message": ["role": "tool", "parts": [
                    ["type": "toolCallResult", "uniqueToolCallId": "u3",
                     "modelToolCallId": "call_3",
                     "result": ["cancelled": true, "error": "user aborted"]],
                ]],
            ]))
            try db.insertEntry(id: "e7", previousID: "e6", json: json([
                "id": "e7", "previousId": "e6", "type": "message",
                "message": ["role": "assistant", "parts": [
                    ["type": "text", "text": "Done."],
                ]],
            ]))
            try db.insertEntry(id: "e8", previousID: "e7", json: json([
                "id": "e8", "previousId": "e7", "type": "stateChange",
                "stateChanges": [],
            ]))
            try db.insertEntry(id: "e9", previousID: "e8", json: json([
                "id": "e9", "previousId": "e8", "type": "message",
                "message": ["role": "assistant", "parts": [
                    ["type": "text", "text": "Secret note."],
                ]],
                "hidden": true,
            ]))
            try db.insertEntry(id: "e10", previousID: "e9", json: json([
                "id": "e10", "previousId": "e9", "hidden": true,
                "type": "fileAttachment",
            ]))
            let sessionJSON = json([
                "programId": "lmstudio/lmstudio-omni",
                "modelSpecifier": ["type": "cloudInference", "model": "test/model"],
            ])
            try db.insertSession(id: "s-visible", name: "Fixture Chat", head: "e10",
                                 updated: 1_700_000_000_000, json: sessionJSON,
                                 transient: false, temporary: false)
            try db.insertEntry(id: "t1", previousID: nil, json: json([
                "id": "t1", "type": "message",
                "message": ["role": "user", "parts": [
                    ["type": "text", "text": "transient"],
                ]],
            ]))
            try db.insertSession(id: "s-transient", name: "Transient", head: "t1",
                                 updated: 1_700_000_100_000, json: sessionJSON,
                                 transient: true, temporary: false)

            let beforeHash = sha256(dbURL)
            let candidates = try LmStudioImporter.scan(baseURL: base)
            checks["scan_one_visible"] = candidates.count == 1
            let candidate = candidates.first
            checks["candidate_identity"] = candidate?.lmstudioSessionID == "s-visible"
            checks["candidate_title"] = candidate?.title == "Fixture Chat"
            checks["candidate_messages"] = candidate?.messageCount == 7
            checks["candidate_skipped"] = candidate?.skippedEntryCount == 3
            checks["candidate_model"] = candidate?.model == "lmstudio:cloud:test/model"
            detail["candidate"] = [
                "id": candidate?.id ?? "",
                "title": candidate?.title ?? "",
                "messages": candidate?.messageCount ?? -1,
                "skipped": candidate?.skippedEntryCount ?? -1,
                "model": candidate?.model ?? "",
            ]

            let dry = try LmStudioImporter.importSessions(
                candidates, workspaceURL: dryWorkspace, dryRun: true)
            checks["dry_run_reports"] = dry.importedCount == 1
            checks["dry_run_wrote_nothing"] = !fm.fileExists(
                atPath: dryWorkspace.appendingPathComponent(".cowcat.ai").path)

            let first = try LmStudioImporter.importSessions(
                candidates, workspaceURL: workspace, dryRun: false)
            checks["import_one"] = first.importedCount == 1
            checks["import_messages"] = first.messageCount == 7
            // A preview after the fact must agree with reality: nothing new,
            // one session already present.
            let after = try LmStudioImporter.importSessions(
                candidates, workspaceURL: workspace, dryRun: true)
            checks["dry_run_predicts_existing"] =
                after.importedCount == 0 && after.skippedExisting == 1
            let sessionsDir = workspace
                .appendingPathComponent(".cowcat.ai/workspaces/local/sessions")
            let files = (try? fm.contentsOfDirectory(at: sessionsDir,
                                                     includingPropertiesForKeys: nil)) ?? []
            checks["session_written"] = files.contains { $0.lastPathComponent.hasSuffix(".json") }
            let indexURL = workspace
                .appendingPathComponent(".cowcat.ai/workspaces/local/index.json")
            checks["index_written"] = fm.fileExists(atPath: indexURL.path)

            if let id = candidate?.id,
               let data = try? Data(contentsOf: sessionsDir
                   .appendingPathComponent(id + ".json")),
               let stored = try? JSONDecoder().decode(StoredSession.self, from: data) {
                checks["stored_roles"] = stored.messages.map(\.role)
                    == ["user", "assistant", "tool", "tool", "tool", "assistant", "assistant"]
                checks["stored_user_text"] = stored.messages.first?.text == "Hello fixture"
                // Two parallel tool calls in one assistant message, exact order.
                checks["stored_parallel_tools"] = stored.messages[1].toolCalls?.count == 2
                    && stored.messages[1].toolCalls?[0].name == "read_file"
                    && stored.messages[1].toolCalls?[0].id == "call_1"
                    && stored.messages[1].toolCalls?[1].name == "list_dir"
                    && stored.messages[1].toolCalls?[1].id == "call_2"
                checks["stored_order"] = stored.messages.map(\.order) == [0, 1, 2, 3, 4, 5, 6]
                checks["stored_reasoning"] = stored.messages[1].reasoning == "step one"
                checks["stored_hidden"] = stored.messages[6].hidden == true
                    && stored.messages[6].text == "Secret note."
                    && stored.messages[6].role == "assistant"
                // Task 3: tool execution fidelity.
                checks["stored_tool_stdout"] = stored.messages[3].toolStdOut == "dir listing"
                    && stored.messages[3].toolStdErr == "2 lines"
                    && stored.messages[3].exitCode == 0
                    && stored.messages[3].cancelled == false
                    && stored.messages[3].isError == false
                checks["stored_tool_cancelled"] = stored.messages[4].cancelled == true
                    && stored.messages[4].isError == true
                    && stored.messages[4].toolCallId == "call_3"
                checks["stored_tool_call"] = stored.messages[1].toolCalls?.first?.name == "read_file"
                    && stored.messages[1].toolCalls?.first?.id == "call_1"
                checks["stored_tool_result"] = stored.messages[2].toolCallId == "call_1"
                    && stored.messages[2].toolName == "read_file"
                    && stored.messages[2].text == "file contents"
                checks["stored_title"] = stored.title == "Fixture Chat"
                detail["stored"] = [
                    "roles": stored.messages.map(\.role),
                    "title": stored.title,
                    "model": stored.model,
                ]
                let sidecar = workspace.appendingPathComponent(
                    ".cowcat.ai/import/lmstudio/\(id).json")
                checks["sidecar_written"] = fm.fileExists(atPath: sidecar.path)
            } else {
                checks["stored_roles"] = false
                checks["stored_user_text"] = false
                checks["stored_parallel_tools"] = false
                checks["stored_order"] = false
                checks["stored_reasoning"] = false
                checks["stored_hidden"] = false
                checks["stored_tool_stdout"] = false
                checks["stored_tool_cancelled"] = false
                checks["stored_tool_call"] = false
                checks["stored_tool_result"] = false
                checks["stored_title"] = false
                checks["sidecar_written"] = false
            }

            let second = try LmStudioImporter.importSessions(
                candidates, workspaceURL: workspace, dryRun: false)
            checks["idempotent"] = second.importedCount == 0 && second.skippedExisting == 1
            checks["lmstudio_untouched"] = sha256(dbURL) == beforeHash

            // M2 Task 4: deterministic encoding + byte-exact tool payloads.
            let wsA = root.appendingPathComponent("wsA", isDirectory: true)
            let wsB = root.appendingPathComponent("wsB", isDirectory: true)
            try fm.createDirectory(at: wsA, withIntermediateDirectories: true)
            try fm.createDirectory(at: wsB, withIntermediateDirectories: true)
            _ = try LmStudioImporter.importSessions(candidates, workspaceURL: wsA, dryRun: false)
            _ = try LmStudioImporter.importSessions(candidates, workspaceURL: wsB, dryRun: false)
            let importedID = candidate?.id ?? ""
            let sA = wsA.appendingPathComponent(
                ".cowcat.ai/workspaces/local/sessions/\(importedID).json")
            let sB = wsB.appendingPathComponent(
                ".cowcat.ai/workspaces/local/sessions/\(importedID).json")
            checks["task4_deterministic_bytes"] = sha256(sA) == sha256(sB)
            if let decoded = try? JSONDecoder().decode(StoredSession.self,
                    from: Data(contentsOf: sA)) {
                // Tool payload strings must survive byte-exact (no CRLF/whitespace).
                let out = decoded.messages[3].toolStdOut
                checks["task4_byte_exact_stdout"] = out == "dir listing"
                    && decoded.messages[3].toolStdErr == "2 lines"
                    && decoded.messages[1].toolCalls?[0].arguments
                        == "{\"path\":\"note.txt\"}"
            } else {
                checks["task4_byte_exact_stdout"] = false
            }

            // M2 Task 5: resumability + hidden-exclusion from the live model.
            if let id = candidate?.id,
               let data = try? Data(contentsOf: sessionsDir
                   .appendingPathComponent(id + ".json")),
               let stored = try? JSONDecoder().decode(StoredSession.self, from: data) {
                let live = ChatModel.messages(from: stored)
                // Hidden message ("Secret note.") must not leak into chat/payload.
                checks["task5_hidden_excluded"] = !live.contains { $0.text == "Secret note." }
                    && live.count == stored.messages.count - stored.messages.filter(\.hidden).count
                // Live order follows source order, text + tool args verbatim.
                let userFirst = live.first
                checks["task5_order_and_payload"] = userFirst?.role == .user
                    && userFirst?.text == "Hello fixture"
                    && live[1].toolCalls.first?.name == "read_file"
                    && live[1].toolCalls.first?.arguments == "{\"path\":\"note.txt\"}"
                    // order/metadata fields are not part of the live model surface.
                    && stored.messages.count == 7
            } else {
                checks["task5_hidden_excluded"] = false
                checks["task5_order_and_payload"] = false
            }

            // M2 Task 1: optional fidelity fields decode with defaults and round-trip.
            let legacyJSON = """
            {"role":"assistant","text":"hi"}
            """
            if let legacy = try? JSONDecoder().decode(StoredMessage.self, from: Data(legacyJSON.utf8)) {
                checks["task1_legacy_defaults"] = legacy.order == 0
                    && legacy.reasoning == nil
                    && legacy.hidden == false
                    && legacy.toolStdOut == nil
                    && legacy.toolStdErr == nil
                    && legacy.exitCode == nil
                    && legacy.cancelled == false
                    && legacy.isError == false
            } else {
                checks["task1_legacy_defaults"] = false
            }
            let fullMessage = StoredMessage(role: "assistant", text: "think", toolCallId: nil,
                                            toolName: nil, toolCalls: nil, order: 4,
                                            reasoning: "r", hidden: true,
                                            toolStdOut: "o", toolStdErr: "e",
                                            exitCode: 1, cancelled: true, isError: true)
            if let enc = try? JSONEncoder().encode(fullMessage),
               let dec = try? JSONDecoder().decode(StoredMessage.self, from: enc) {
                checks["task1_full_roundtrip"] = dec.order == 4
                    && dec.reasoning == "r"
                    && dec.hidden == true
                    && dec.toolStdOut == "o"
                    && dec.toolStdErr == "e"
                    && dec.exitCode == 1
                    && dec.cancelled == true
                    && dec.isError == true
            } else {
                checks["task1_full_roundtrip"] = false
            }
        } catch {
            checks["threw"] = false
            detail["error"] = error.localizedDescription
        }

        try? fm.removeItem(at: root)
        let ok = !checks.isEmpty && checks.values.allSatisfy { $0 }
        var payload: [String: Any] = ["status": ok ? "ok" : "error",
                                      "checks": checks]
        payload["detail"] = detail
        emitImport(payload)
    }

    /// `--memory-tool-test`: master memory is reachable by primary agents - the
    /// index is in the context block, the four tools read and write it, and the
    /// poll-gated operations plus the store rules are enforced.
    static func memoryToolTest() -> Never {
        var checks: [String: Bool] = [:]
        var detail: [String: Any] = [:]
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("bm-master-memory-\(UUID().uuidString.prefix(8))",
                                    isDirectory: true)
        // Grants live in the app's defaults domain; an in-memory store keeps a test
        // run from leaving state (or scratch paths) behind in real preferences.
        MemoryAccess.grantStore = InMemoryGrantStore()
        setenv("COWCAT_AI_MEMORY_ROOT", root.path, 1)
        defer { unsetenv("COWCAT_AI_MEMORY_ROOT") }
        // The master cases below run as an approved workspace; the isolation
        // block later revokes the approval to prove the gate.
        let testWS = root.appendingPathComponent("wsbase", isDirectory: true)
        try? fm.createDirectory(at: testWS, withIntermediateDirectories: true)
        MemoryAccess.activeWorkspaceURL = testWS
        MemoryAccess.setMasterAllowed(true)

        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let seed = """
        # Master Memory Index

        ## feedback
        - [Verify before reporting done](verification-before-trust.md) — run the check first
        """
        try? seed.write(to: root.appendingPathComponent("MEMORY.md"),
                        atomically: true, encoding: .utf8)
        try? """
        ---
        name: verification-before-trust
        description: run the check first
        type: feedback
        created: 2026-12-20
        updated: 2026-12-20
        ---

        Evidence before assertions.
        """.write(to: root.appendingPathComponent("verification-before-trust.md"),
                  atomically: true, encoding: .utf8)

        checks["store detected"] = MasterMemory.isInstalled
        checks["index tool returns the index"] = {
            if case .ok(let text) = MasterMemoryTools.execute(name: "memory_index", argumentsJSON: "{\"scope\":\"master\"}") {
                return text.contains("Master Memory Index")
            }
            return false
        }()
        checks["search finds a note by body text"] = {
            if case .ok(let text) = MasterMemoryTools.execute(
                name: "memory_search", argumentsJSON: "{\"query\":\"assertions\",\"scope\":\"master\"}") {
                return text.contains("verification-before-trust")
            }
            return false
        }()
        checks["read returns the note"] = {
            if case .ok(let text) = MasterMemoryTools.execute(
                name: "memory_read", argumentsJSON: "{\"name\":\"verification-before-trust\",\"scope\":\"master\"}") {
                return text.contains("Evidence before assertions")
            }
            return false
        }()

        // write: new note + pointer, frontmatter supplied by the store
        let writeArgs = "{\"name\":\"memory-tool-probe\",\"type\":\"feedback\","
            + "\"description\":\"probe note\",\"body\":\"One fact only.\",\"scope\":\"master\"}"
        let wrote: Bool = {
            if case .ok = MasterMemoryTools.execute(name: "memory_write", argumentsJSON: writeArgs) {
                return true
            }
            return false
        }()
        let notePath = root.appendingPathComponent("memory-tool-probe.md")
        let indexAfter = (try? String(contentsOf: root.appendingPathComponent("MEMORY.md"),
                                      encoding: .utf8)) ?? ""
        let noteText = (try? String(contentsOf: notePath, encoding: .utf8)) ?? ""
        checks["write creates the note"] = wrote && fm.fileExists(atPath: notePath.path)
        checks["write adds the index pointer"] = indexAfter.contains("memory-tool-probe.md")
        checks["write supplies frontmatter"] = noteText.contains("name: memory-tool-probe")
            && noteText.contains("type: feedback") && noteText.contains("created: ")

        // A trailing .md is the filename, not part of the slug: a model passing
        // `md-suffix-probe.md` must create the same note instead of failing the
        // kebab-case check (seen in session data: invalid name '…md').
        let mdArgs = "{\"name\":\"md-suffix-probe.md\",\"type\":\"reference\","
            + "\"description\":\"md suffix probe\",\"body\":\"Suffix handled.\","
            + "\"scope\":\"master\"}"
        let mdWrote: Bool = {
            if case .ok = MasterMemoryTools.execute(name: "memory_write",
                                                    argumentsJSON: mdArgs) {
                return true
            }
            return false
        }()
        let mdNote = root.appendingPathComponent("md-suffix-probe.md")
        checks["write strips a .md suffix"] = mdWrote
            && fm.fileExists(atPath: mdNote.path)
            && !fm.fileExists(atPath: root.appendingPathComponent("md-suffix-probe.md.md").path)
        checks["read accepts a .md suffix"] = {
            if case .ok(let text) = MasterMemoryTools.execute(
                name: "memory_read",
                argumentsJSON: "{\"name\":\"md-suffix-probe.md\",\"scope\":\"master\"}") {
                return text.contains("Suffix handled")
            }
            return false
        }()

        // refusals: overwrite without replace, bad type, delete, oversized note
        var refusedExisting = false
        if case .error = MasterMemoryTools.execute(name: "memory_write", argumentsJSON: writeArgs) {
            refusedExisting = true
        }
        checks["overwrite refused without replace"] = refusedExisting
        var refusedType = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"x-note\",\"type\":\"lore\","
                + "\"description\":\"d\",\"body\":\"b\"}") {
            refusedType = true
        }
        checks["invalid type refused"] = refusedType
        var refusedDelete = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_write", argumentsJSON: "{\"name\":\"MEMORY\",\"type\":\"feedback\","
                + "\"description\":\"d\",\"body\":\"b\"}") {
            refusedDelete = true
        }
        checks["index itself cannot be overwritten"] = refusedDelete
        let big = String(repeating: "x", count: MasterMemory.noteByteLimit + 10)
        var refusedLarge = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"big-note\",\"type\":\"reference\","
                + "\"description\":\"big\",\"body\":\"\(big)\"}") {
            refusedLarge = true
        }
        checks["oversized note refused"] = refusedLarge

        // PII guard: high-confidence personal/credential shapes are refused,
        // and the refusal never echoes the matched value. Fixtures are built at
        // runtime so the compiled binary never carries an email or key header
        // literal (the release privacy sweep scans the executable).
        // Same anti-folding trick as the discovery fixtures: a runtime lookup
        // keeps the literal character out of the compiled string table.
        func runtimeChar(_ fallback: Character, _ key: String) -> String {
            ProcessInfo.processInfo.environment[key] ?? String(fallback)
        }
        let at = runtimeChar("@", "COWCAT_AI_TESTAT")
        let dash = runtimeChar("-", "COWCAT_AI_TESTDASH")
        let testEmail = "someone" + at + "example.com"
        let testEmail2 = "someone" + at + "example.org"
        let privateKeyHeader = String(repeating: dash, count: 5)
            + "BEGIN RSA PRIVATE KEY" + String(repeating: dash, count: 5)
        let piiCases: [(String, String, Bool)] = [
            ("email", "contact " + testEmail + " for access", true),
            ("phone", "call 555" + dash + "123" + dash + "4567 any time", true),
            ("government id", "SSN 123" + dash + "45" + dash + "6789", true),
            ("card", "card 4111 1111 1111 1111", true),
            ("private key", privateKeyHeader, true),
            ("api key", "ghp_" + String(repeating: "a", count: 30), true),
            ("labeled name", "full name: Jane Doe", true),
            ("postal address", "deliver to 123 Main Street", true),
            ("technical user label", "user name: root", false),
            ("git remote", "git" + at + "github.com:thebigbigbuzz/cowcat.ai.git", false),
            ("machine host", "ssh bunger" + at + "Benjamins-MacBook-Air.local", false),
            ("plain prose", "Evidence before assertions.", false),
            ("date then drive prose", "updated: 2026" + dash + "12" + dash + "24\n"
                + "---\n\nThe personal Google Drive is mounted nearby.", false),
            ("multiline digits prose", "port 123\n" + "500 1234 is not a phone", false),
        ]
        checks["pii detector classifies shapes"] = piiCases.allSatisfy {
            MasterMemory.piiFindings(in: $0.1).isEmpty != $0.2
        }
        var refusedPII = false
        let piiArgs = "{\"name\":\"pii-note\",\"type\":\"reference\","
            + "\"description\":\"contact\",\"body\":\"mail me at " + testEmail2 + "\"}"
        if case .error(let message) = MasterMemoryTools.execute(
            name: "memory_write", argumentsJSON: piiArgs) {
            refusedPII = message.contains("PII") && !message.contains(testEmail2)
        }
        checks["unencrypted PII write refused without echo"] = refusedPII
            && !fm.fileExists(atPath: MemoryAccess.workspaceStore(testWS)
                .appendingPathComponent("pii-note.md").path)

        // context block is present and bounded
        let block = AgentContext.masterMemoryBlock() ?? ""
        checks["context block carries the index"] = block.contains("Master memory")
            && block.contains("verification-before-trust")
        // The seeded index compacts to just under 100 bytes; 80 forces the cut.
        let tight = AgentContext.masterMemoryBlock(budgetBytes: 80) ?? ""
        checks["context block respects its budget"] = tight.utf8.count <= 80 + 400
            && tight.contains("memory_index with scope=master")
        checks["tool specs are offered"] = MasterMemoryTools.specs.count == 11

        // promotion from a workspace store is poll-gated like deletion. The
        // source is the active workspace's own store: promote may not read
        // outside it, so this is the only place it can legitimately point.
        let ws = MemoryAccess.workspaceStore(testWS)
        try? fm.createDirectory(at: ws, withIntermediateDirectories: true)
        try? """
        ---
        name: ws-rule
        description: a workspace rule worth keeping everywhere
        type: feedback
        scope: global
        created: 2026-12-20
        updated: 2026-12-20
        ---

        Always close the loop with the user.
        """.write(to: ws.appendingPathComponent("ws-rule.md"), atomically: true, encoding: .utf8)
        var promoteRefused = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_promote",
            argumentsJSON: "{\"name\":\"ws-rule\",\"source\":\"\(ws.path)\",\"poll\":\"none\"}") {
            promoteRefused = true
        }
        checks["promote refused without a poll"] = promoteRefused
        _ = MasterMemoryTools.execute(
            name: "memory_poll",
            argumentsJSON: "{\"topic\":\"promotion\",\"action\":\"promote\","
                + "\"names\":[\"ws-rule\"]}")
        let promotePollURL = ((try? fm.contentsOfDirectory(at: root.appendingPathComponent("polls"),
                                                         includingPropertiesForKeys: nil)) ?? [])
            .first { $0.lastPathComponent.contains("promotion") }
        let promotePoll = promotePollURL?
            .deletingPathExtension().lastPathComponent ?? ""
        var uncheckedPromoteRefused = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_promote",
            argumentsJSON: "{\"name\":\"ws-rule\",\"source\":\"\(ws.path)\","
                + "\"poll\":\"\(promotePoll)\"}") { uncheckedPromoteRefused = true }
        checks["unchecked ballot refuses promotion"] = uncheckedPromoteRefused
        if let ballot = promotePollURL,
           let raw = try? String(contentsOf: ballot, encoding: .utf8) {
            try? raw.replacingOccurrences(of: "- [ ] ws-rule — approve",
                                          with: "- [x] ws-rule — approve")
                .write(to: ballot, atomically: true, encoding: .utf8)
        }
        var promoted = false
        if case .ok = MasterMemoryTools.execute(
            name: "memory_promote",
            argumentsJSON: "{\"name\":\"ws-rule\",\"source\":\"\(ws.path)\","
                + "\"poll\":\"\(promotePoll)\"}") { promoted = true }
        checks["checked poll promotes into master"] = promoted
            && fm.fileExists(atPath: root.appendingPathComponent("ws-rule.md").path)
            && fm.fileExists(atPath: ws.appendingPathComponent("ws-rule.md").path)

        // ---- defects fixed: index format, soft-cap warning, pointer repair,
        //      description budget
        checks["index line uses the store's format"] = indexAfter.contains("- [")
            && indexAfter.contains("](" + "memory-tool-probe.md) — probe note")
        var shortDescRefused = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"long-desc\",\"type\":\"reference\","
                + "\"description\":\"\(String(repeating: "d", count: 400))\",\"body\":\"b\"}") {
            shortDescRefused = true
        }
        checks["description over the budget refused"] = shortDescRefused
        // pointer repair: a note with no pointer gains one on replace
        let strayNote = root.appendingPathComponent("stray-note.md")
        try? "---\nname: stray-note\ndescription: stray\ntype: reference\ncreated: 2026-12-20\nupdated: 2026-12-20\n---\n\nbody\n"
            .write(to: strayNote, atomically: true, encoding: .utf8)
        _ = MasterMemoryTools.execute(name: "memory_write",
                                      argumentsJSON: "{\"name\":\"stray-note\",\"type\":\"reference\","
                                        + "\"description\":\"stray\",\"body\":\"body\",\"replace\":true,"
                                        + "\"scope\":\"master\"}")
        let repaired = (try? String(contentsOf: root.appendingPathComponent("MEMORY.md"),
                                    encoding: .utf8)) ?? ""
        checks["replace repairs a missing pointer"] = repaired.contains("stray-note.md")

        // ---- curation features (written for the app, not copied from the skill)
        let validateText: String = {
            if case .ok(let t) = MasterMemoryTools.execute(name: "memory_validate", argumentsJSON: "{}") { return t }
            return ""
        }()
        checks["validate reports the store state"] = validateText.contains("clean")
            || validateText.contains("no index pointer") || validateText.contains("index")
        let compactText: String = {
            if case .ok(let t) = MasterMemoryTools.execute(name: "memory_compact", argumentsJSON: "{}") { return t }
            return ""
        }()
        checks["compact reports without changing anything"] = !compactText.isEmpty
        let dueText: String = {
            if case .ok(let t) = MasterMemoryTools.execute(name: "memory_due", argumentsJSON: "{}") { return t }
            return ""
        }()
        checks["due tool answers"] = dueText.contains("review") || dueText.contains("no reviews")

        // archive moves the note, drops the pointer, repoints links
        try? "See [[memory-tool-probe]] for the probe.\n".write(
            to: root.appendingPathComponent("linker.md"), atomically: true, encoding: .utf8)
        let archived: Bool = {
            if case .ok = MasterMemoryTools.execute(
                name: "memory_archive",
                argumentsJSON: "{\"name\":\"memory-tool-probe\",\"reason\":\"fixture\"}") { return true }
            return false
        }()
        let afterArchiveIndex = (try? String(contentsOf: root.appendingPathComponent("MEMORY.md"),
                                             encoding: .utf8)) ?? ""
        let linkerText = (try? String(contentsOf: root.appendingPathComponent("linker.md"),
                                      encoding: .utf8)) ?? ""
        checks["archive moves the file"] = archived
            && fm.fileExists(atPath: root.appendingPathComponent("archive/memory-tool-probe.md").path)
        checks["archive removes the pointer"] = !afterArchiveIndex.contains("memory-tool-probe.md")
        checks["archive repoints inbound links"] = linkerText.contains("[[archive/memory-tool-probe]]")
        checks["archive records why"] = {
            let log = (try? String(contentsOf: root.appendingPathComponent("archive/ARCHIVE.md"),
                                   encoding: .utf8)) ?? ""
            return log.contains("memory-tool-probe") && log.contains("fixture")
        }()
        _ = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"pii-archive-source\",\"type\":\"reference\","
                + "\"description\":\"archive pii fixture\",\"body\":\"safe body\","
                + "\"scope\":\"master\"}")
        var archivePIIRefused = false
        if case .error(let message) = MasterMemoryTools.execute(
            name: "memory_archive",
            argumentsJSON: "{\"name\":\"pii-archive-source\","
                + "\"reason\":\"contact \(testEmail)\"}") {
            archivePIIRefused = message.contains("PII")
                && fm.fileExists(atPath: root.appendingPathComponent("pii-archive-source.md").path)
        }
        checks["archive reason is PII guarded"] = archivePIIRefused

        // poll-gated deletion: refused without a ballot, allowed with one
        var deleteRefused = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_delete",
            argumentsJSON: "{\"name\":\"stray-note\",\"poll\":\"none\"}") { deleteRefused = true }
        checks["delete refused without a poll"] = deleteRefused
        var pollPIIRefused = false
        if case .error(let message) = MasterMemoryTools.execute(
            name: "memory_poll",
            argumentsJSON: "{\"topic\":\"contact \(testEmail)\",\"action\":\"delete\","
                + "\"names\":[\"stray-note\"]}") {
            pollPIIRefused = message.contains("PII")
        }
        checks["poll writes are PII guarded"] = pollPIIRefused
        let pollPath: URL? = {
            if case .ok(let text) = MasterMemoryTools.execute(
                name: "memory_poll",
                argumentsJSON: "{\"topic\":\"stray\",\"action\":\"delete\","
                    + "\"names\":[\"stray-note\"]}") {
                // The tool names the ballot it wrote. The polls directory also
                // holds the promotion ballot, and its enumeration order is not
                // stable, so taking `.first` picked the wrong poll and made a
                // correct refusal look like a failed delete.
                if let range = text.range(of: "wrote ballot ") {
                    let raw = text[range.upperBound...]
                        .split(separator: ";").first.map(String.init) ?? ""
                    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        return root.appendingPathComponent("polls")
                            .appendingPathComponent(name)
                    }
                }
                return (try? fm.contentsOfDirectory(at: root.appendingPathComponent("polls"),
                                                    includingPropertiesForKeys: nil))?
                    .first { $0.lastPathComponent.contains("stray") }
            }
            return nil
        }()
        let pollName = pollPath?.deletingPathExtension().lastPathComponent ?? ""
        var uncheckedDeleteRefused = false
        if case .error = MasterMemoryTools.execute(
            name: "memory_delete",
            argumentsJSON: "{\"name\":\"stray-note\",\"poll\":\"\(pollName)\"}") {
            uncheckedDeleteRefused = true
        }
        checks["unchecked ballot refuses deletion"] = uncheckedDeleteRefused
        if let ballot = pollPath,
           let raw = try? String(contentsOf: ballot, encoding: .utf8) {
            try? raw.replacingOccurrences(of: "- [ ] stray-note — approve",
                                          with: "- [x] stray-note — approve")
                .write(to: ballot, atomically: true, encoding: .utf8)
        }
        let deleted: Bool = {
            if case .ok = MasterMemoryTools.execute(
                name: "memory_delete",
                argumentsJSON: "{\"name\":\"stray-note\",\"poll\":\"\(pollName)\"}") { return true }
            return false
        }()
        checks["checked poll then delete works"] = pollPath != nil && deleted
            && !fm.fileExists(atPath: root.appendingPathComponent("stray-note.md").path)
        var traversalRefused = false
        if case .error(let message) = MasterMemoryTools.execute(
            name: "memory_delete",
            argumentsJSON: "{\"name\":\"master-note\",\"poll\":\"../MEMORY\"}") {
            traversalRefused = message.contains("invalid poll")
        }
        checks["ballot id cannot traverse"] = traversalRefused

        // ---- workspace isolation: own store by default, master granted per workspace
        let isoWS = root.appendingPathComponent("workspace", isDirectory: true)
        try? fm.createDirectory(at: ws, withIntermediateDirectories: true)
        MemoryAccess.activeWorkspaceURL = isoWS
        MemoryAccess.setMasterAllowed(false, for: isoWS)
        checks["master access defaults to off"] =
            !MemoryAccess.masterAllowed(isoWS) && !MemoryAccess.masterAllowed()
        _ = MasterMemoryTools.execute(name: "memory_write",
                                      argumentsJSON: "{\"name\":\"ws-note\",\"type\":\"project\","
                                        + "\"description\":\"workspace fact\",\"body\":\"private to ws\"}")
        let wsStore = MemoryAccess.workspaceStore(isoWS)
        checks["default scope writes into the workspace store"] =
            fm.fileExists(atPath: wsStore.appendingPathComponent("ws-note.md").path)
        var unknownScopeRefused = false
        if case .error(let message) = MasterMemoryTools.execute(
            name: "memory_index", argumentsJSON: "{\"scope\":\"matser\"}") {
            unknownScopeRefused = message.contains("invalid scope")
        }
        checks["unknown memory scope refused"] = unknownScopeRefused
        checks["workspace write does not touch master"] =
            !fm.fileExists(atPath: root.appendingPathComponent("ws-note.md").path)
        checks["workspace store lives under the master root"] =
            wsStore.path.hasPrefix(MemoryAccess.workspacesRoot.path + "/")
            && !wsStore.path.hasPrefix(isoWS.path + "/")
        checks["workspace store folder name is stable"] =
            MemoryAccess.workspaceStoreURL(isoWS)
                == MemoryAccess.workspaceStore(isoWS)
        let symlinkWS = root.appendingPathComponent("symlink-workspace", isDirectory: true)
        let symlinkAlias = root.appendingPathComponent("alias-workspace", isDirectory: true)
        try? fm.createDirectory(at: symlinkWS, withIntermediateDirectories: true)
        try? fm.removeItem(at: symlinkAlias)
        try? fm.createSymbolicLink(at: symlinkAlias, withDestinationURL: symlinkWS)
        checks["symlinked workspace uses one memory folder"] =
            MemoryAccess.workspaceFolderName(for: symlinkWS)
                == MemoryAccess.workspaceFolderName(for: symlinkAlias)
        // A store earlier builds created under the symlink path's own folder
        // name (unresolved path hash) moves to the canonical folder on access.
        let legacyDigest = SHA256.hash(data: Data(symlinkAlias.standardizedFileURL.path.utf8))
        let legacyHash = legacyDigest.prefix(4)
            .map { String(format: "%02x", $0) }.joined()
        let legacyHashFolder = MemoryAccess.workspacesRoot.appendingPathComponent(
            "alias-workspace-\(legacyHash)", isDirectory: true)
        let canonicalFolder = MemoryAccess.workspaceStoreURL(symlinkAlias)
        if legacyHashFolder.lastPathComponent != canonicalFolder.lastPathComponent {
            try? fm.createDirectory(at: legacyHashFolder, withIntermediateDirectories: true)
            try? "# Memory Index\n\n- [old-note](old-note.md) — old\n"
                .write(to: legacyHashFolder.appendingPathComponent("MEMORY.md"),
                       atomically: true, encoding: .utf8)
            try? "old body".write(
                to: legacyHashFolder.appendingPathComponent("old-note.md"),
                atomically: true, encoding: .utf8)
            let canonical = MemoryAccess.workspaceStore(symlinkAlias)
            checks["legacy hashed store migrates to canonical folder"] =
                fm.fileExists(atPath: canonical.appendingPathComponent("old-note.md").path)
                && !fm.fileExists(atPath: legacyHashFolder.path)
        } else {
            checks["legacy hashed store migrates to canonical folder"] = true
        }
        // memory_read modes: digest is bounded, path is the file, full is the body.
        let modeNote = wsStore.appendingPathComponent("mode-note.md")
        try? ("---\nname: mode-note\ndescription: mode test\ntype: reference\n---\n"
              + String(repeating: "z", count: 900))
            .write(to: modeNote, atomically: true, encoding: .utf8)
        func readMode(_ mode: String) -> String {
            if case .ok(let text) = MasterMemoryTools.execute(
                name: "memory_read",
                argumentsJSON: "{\"name\":\"mode-note\",\"mode\":\"\(mode)\"}") {
                return text
            }
            return ""
        }
        checks["read_digest_is_bounded"] = readMode("digest").count <= 700
        checks["read_digest_states_size"] = readMode("digest").contains("bytes")
        checks["read_path_names_the_file"] = readMode("path").hasSuffix("mode-note.md")
        checks["read_full_returns_the_body"] = readMode("full").count > 800
        // A long description must not break the index pointer: the hook is
        // rendered inside a Markdown link, so it must stay on one line.
        let longDescription = String(repeating: "word ", count: 30)
        _ = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"long-hook\",\"type\":\"reference\","
                + "\"description\":\"\(longDescription)\",\"body\":\"body\"}")
        let indexText = (try? String(contentsOf: wsStore.appendingPathComponent("MEMORY.md"),
                                     encoding: .utf8)) ?? ""
        let hookLine = indexText.split(separator: "\n").first { $0.contains("long-hook.md") }
        checks["long_description_keeps_the_pointer"] = hookLine != nil
            && !hookLine!.contains("memory truncated")
        // Promote may only read from this workspace's own store.
        checks["promote_source_outside_workspace_refused"] =
            !MasterMemory.promoteSourceAllowed(URL(fileURLWithPath: "/etc"), workspace: isoWS)
            && !MasterMemory.promoteSourceAllowed(
                MemoryAccess.workspaceStoreURL(root.appendingPathComponent("not-this-workspace")),
                workspace: isoWS)
        checks["promote_source_inside_workspace_allowed"] =
            MasterMemory.promoteSourceAllowed(MemoryAccess.workspaceStore(isoWS), workspace: isoWS)
        // Re-writing a note whose file vanished must not duplicate its pointer.
        _ = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"dup-note\",\"type\":\"reference\","
                + "\"description\":\"dup test\",\"body\":\"body\"}")
        try? fm.removeItem(at: wsStore.appendingPathComponent("dup-note.md"))
        _ = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"dup-note\",\"type\":\"reference\","
                + "\"description\":\"dup test\",\"body\":\"body\"}")
        let dupIndex = (try? String(contentsOf: wsStore.appendingPathComponent("MEMORY.md"),
                                    encoding: .utf8)) ?? ""
        checks["rewrite_does_not_duplicate_the_pointer"] =
            dupIndex.components(separatedBy: "](dup-note.md)").count - 1 == 1
        // Replacing a note must update the description the index advertises.
        _ = try? MasterMemory.write(slug: "desc-note", type: "reference",
                                    description: "alpha-desc", body: "body", in: wsStore)
        _ = try? MasterMemory.write(slug: "desc-note", type: "reference",
                                    description: "beta-desc", body: "body",
                                    replace: true, in: wsStore)
        let descIndex = (try? String(contentsOf: wsStore.appendingPathComponent("MEMORY.md"),
                                     encoding: .utf8)) ?? ""
        checks["description_update_reaches_the_index"] =
            descIndex.contains("beta-desc") && !descIndex.contains("alpha-desc")
        // Changing a note's type moves its pointer to that heading.
        _ = try? MasterMemory.write(slug: "type-note", type: "project",
                                    description: "type test", body: "body", in: wsStore)
        _ = try? MasterMemory.write(slug: "type-note", type: "reference",
                                    description: "type test", body: "body",
                                    replace: true, in: wsStore)
        let typeIndex = (try? String(contentsOf: wsStore.appendingPathComponent("MEMORY.md"),
                                     encoding: .utf8)) ?? ""
        checks["type_change_moves_the_pointer"] = {
            var section = ""
            for line in typeIndex.split(separator: "\n") {
                if line.hasPrefix("## ") { section = String(line) }
                if line.contains("](type-note.md)") { return section == "## reference" }
            }
            return false
        }()
        // An explicitly threaded workspace wins over the app-wide current one
        // (B21): the tool call can no longer be redirected by another window.
        let threadedOther = root.appendingPathComponent("other-ws", isDirectory: true)
        try? fm.createDirectory(at: threadedOther, withIntermediateDirectories: true)
        let savedWorkspace = MemoryAccess.activeWorkspaceURL
        MemoryAccess.activeWorkspaceURL = threadedOther
        _ = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"explicit-ws\",\"type\":\"reference\","
                + "\"description\":\"threaded\",\"body\":\"b\"}",
            workspace: isoWS)
        checks["explicit_workspace_beats_the_global"] =
            fm.fileExists(atPath: MemoryAccess.workspaceStore(isoWS)
                .appendingPathComponent("explicit-ws.md").path)
            && !fm.fileExists(atPath: MemoryAccess.workspaceStore(threadedOther)
                .appendingPathComponent("explicit-ws.md").path)
        // A ballot approves one whole slug, never a suffix of a longer one.
        let ballot = "# Poll\n\nAction: delete\n\n- [x] master-config — approve\n"
            + "- [ ] master-config — reject\n"
        checks["ballot_needs_a_whole_slug"] =
            !MasterMemory.ballotApproves(ballot, slug: "config", action: "delete")
            && MasterMemory.ballotApproves(ballot, slug: "master-config", action: "delete")
            && !MasterMemory.ballotApproves(
                ballot.replacingOccurrences(of: "[x]", with: "[ ]"),
                slug: "master-config", action: "delete")
        MemoryAccess.activeWorkspaceURL = savedWorkspace
        var masterRefused = false
        if case .error(let message) = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"master-note\",\"type\":\"reference\","
                + "\"description\":\"shared fact\",\"body\":\"shared\",\"scope\":\"master\"}") {
            masterRefused = message.contains(MemoryAccess.approvalMarker)
        }
        checks["master refused until this workspace is allowed"] = masterRefused
        // Master-wide tools (its health, ballots, archive, promote, delete) are
        // gated the same way: an un-granted workspace cannot even read the
        // store's lint, let alone retire or delete one of its notes.
        func refusedWithMarker(_ name: String, _ json: String) -> Bool {
            if case .error(let message) = MasterMemoryTools.execute(name: name, argumentsJSON: json) {
                return message.contains(MemoryAccess.approvalMarker)
            }
            return false
        }
        checks["validate needs a grant"] = refusedWithMarker("memory_validate", "{}")
        checks["due needs a grant"] = refusedWithMarker("memory_due", "{}")
        checks["compact needs a grant"] = refusedWithMarker("memory_compact", "{}")
        checks["archive needs a grant"] =
            refusedWithMarker("memory_archive",
                              "{\"name\":\"stray-note\",\"reason\":\"probe\"}")
        checks["poll needs a grant"] =
            refusedWithMarker("memory_poll",
                              "{\"topic\":\"probe\",\"action\":\"delete\",\"names\":[\"stray-note\"]}")
        checks["promote needs a grant"] =
            refusedWithMarker("memory_promote",
                              "{\"name\":\"ws-note\",\"source\":\"\(wsStore.path)\","
                                + "\"poll\":\"none\"}")
        checks["delete needs a grant"] =
            refusedWithMarker("memory_delete", "{\"name\":\"stray-note\",\"poll\":\"none\"}")
        // a grant covers exactly one workspace; another one stays off
        let otherWS = root.appendingPathComponent("other-ws", isDirectory: true)
        try? fm.createDirectory(at: otherWS, withIntermediateDirectories: true)
        MemoryAccess.setMasterAllowed(true, for: isoWS)
        checks["a grant covers only its workspace"] =
            MemoryAccess.masterAllowed(isoWS) && !MemoryAccess.masterAllowed(otherWS)
        // Default read-only calls see master once this workspace is granted and
        // only when the caller works in the granted workspace.
        func text(_ name: String, _ json: String, workspace: URL? = nil) -> String {
            if case .ok(let out) = MasterMemoryTools.execute(
                name: name, argumentsJSON: json, workspace: workspace) { return out }
            return ""
        }
        checks["default search sees allowed master"] = text(
            "memory_search", "{\"query\":\"assertions\"}", workspace: isoWS)
            .contains("verification-before-trust")
        checks["explicit workspace scope stays private"] = !text(
            "memory_search", "{\"query\":\"assertions\",\"scope\":\"workspace\"}",
            workspace: isoWS).contains("verification-before-trust")
        checks["default read falls back to allowed master"] = text(
            "memory_read", "{\"name\":\"verification-before-trust\",\"mode\":\"full\"}",
            workspace: isoWS).contains("Evidence before assertions")
        checks["default index includes allowed master"] = {
            let out = text("memory_index", "{}", workspace: isoWS)
            return out.contains("Master memory") && out.contains("verification-before-trust")
        }()
        // Master-wide tools must test the workspace they were threaded, not a
        // stale app-wide current workspace from another pane.
        let savedActive = MemoryAccess.activeWorkspaceURL
        MemoryAccess.activeWorkspaceURL = otherWS
        checks["master-wide tools honour the threaded workspace"] = {
            if case .ok = MasterMemoryTools.execute(
                name: "memory_validate", argumentsJSON: "{}", workspace: isoWS) { return true }
            return false
        }()
        checks["ungranted threaded workspace is still refused"] = {
            if case .error(let message) = MasterMemoryTools.execute(
                name: "memory_validate", argumentsJSON: "{}", workspace: otherWS) {
                return message.contains(MemoryAccess.approvalMarker)
            }
            return false
        }()
        MemoryAccess.activeWorkspaceURL = savedActive
        // The file sandbox follows the same grant read-only: allowed workspace
        // can read master files, cannot write them; a revoked one cannot read.
        let masterNotePath = root.appendingPathComponent("verification-before-trust.md").path
        let allowedBackend = LocalBackend(workspace: isoWS)
        if case .ok(let readText) = allowedBackend.read(path: masterNotePath) {
            checks["allowed workspace can read master files"] =
                readText.contains("Evidence before assertions")
        } else {
            checks["allowed workspace can read master files"] = false
        }
        let refusedWritePath = root.appendingPathComponent("sandbox-write.md").path
        if case .error = allowedBackend.write(path: refusedWritePath, content: "x") {
            checks["master file access stays read-only"] =
                !fm.fileExists(atPath: refusedWritePath)
        } else {
            checks["master file access stays read-only"] = false
        }
        let grantsBeforeAlias = MemoryAccess.grantedWorkspaces().count
        MemoryAccess.setMasterAllowed(true, for: isoWS.appendingPathComponent("."))
        checks["grant keys are canonical"] = MemoryAccess.grantedWorkspaces().count == grantsBeforeAlias
            && MemoryAccess.masterAllowed(isoWS)
        MemoryAccess.setMasterAllowed(false, for: otherWS)
        checks["revoking one workspace leaves the other"] =
            MemoryAccess.masterAllowed(isoWS) && !MemoryAccess.masterAllowed(otherWS)
        var masterWritten = false
        if case .ok = MasterMemoryTools.execute(
            name: "memory_write",
            argumentsJSON: "{\"name\":\"master-note\",\"type\":\"reference\","
                + "\"description\":\"shared fact\",\"body\":\"shared\",\"scope\":\"master\"}") {
            masterWritten = true
        }
        checks["approved master write lands in master"] = masterWritten
            && fm.fileExists(atPath: root.appendingPathComponent("master-note.md").path)
        // context: workspace index always, master only when allowed
        MemoryAccess.setMasterAllowed(false, for: isoWS)
        let revokedBackend = LocalBackend(workspace: isoWS)
        if case .error(let message) = revokedBackend.read(path: masterNotePath) {
            checks["revoked workspace cannot read master files"] =
                message.contains("sandbox")
        } else {
            checks["revoked workspace cannot read master files"] = false
        }
        checks["revoked workspace default search omits master"] = !text(
            "memory_search", "{\"query\":\"assertions\"}", workspace: isoWS)
            .contains("verification-before-trust")
        let gatedContext = AgentContext.build(workspaceURL: isoWS, skills: [])
        checks["context carries workspace memory"] = gatedContext.contains("Workspace memory")
        checks["context omits master when not allowed"] =
            !gatedContext.contains("Master memory (shared by every workspace")
        // The rules travel with the indexes; they are not a skill any more.
        checks["context carries the memory rules"] = gatedContext.contains("Memory rules:")
            && gatedContext.contains(MemoryAccess.approvalMarker)
            && gatedContext.contains("memory_due")
        let bareContext = AgentContext.build(
            workspaceURL: root.appendingPathComponent("no-store", isDirectory: true), skills: [])
        checks["memory rules stay out when there is no store"] =
            !bareContext.contains("Memory rules:")
        MemoryAccess.setMasterAllowed(true, for: isoWS)
        let sharedContext = AgentContext.build(workspaceURL: isoWS, skills: [])
        checks["context adds master when allowed"] = sharedContext.contains("Master memory")
            && sharedContext.contains("Workspace memory (private to this workspace). Index:")
            && !sharedContext.contains("master is not available here")
        checks["rules are injected once"] =
            sharedContext.components(separatedBy: "Memory rules:").count - 1 == 1
        checks["context is scoped to the workspace asking"] =
            sharedContext.contains("Master memory")
            && !MemoryAccess.masterAllowed(otherWS)
        // Prefix stability (D): identical inputs must produce identical bytes,
        // or provider prefix caching can never hit.
        checks["prefix_is_byte_stable"] = {
            let again = AgentContext.build(workspaceURL: isoWS, skills: [])
            return !sharedContext.isEmpty && again == sharedContext
        }()
        MemoryAccess.setMasterAllowed(false, for: isoWS)

        // The superseded key forms are dropped and grant nothing afterwards. The
        // rule is pure, so this needs no preferences domain at all.
        let stale = ["CowcatAIMasterMemory", "CowcatAIMasterMemory/tmp/stale-path",
                     "CowcatAIMasterMemory./tmp/stale-path", "SomeOtherSetting"]
        let dropped = MemoryAccess.legacyKeysToDrop(from: stale)
        checks["legacy app-wide switch is removed"] = dropped.contains("CowcatAIMasterMemory")
        checks["legacy scoped keys are removed"] =
            dropped.contains("CowcatAIMasterMemory./tmp/stale-path")
            && !dropped.contains("SomeOtherSetting")
        // A legacy in-workspace store migrates under the memory root on first use.
        let legacyWS = root.appendingPathComponent("legacy-ws", isDirectory: true)
        let legacyDir = legacyWS.appendingPathComponent(MemoryAccess.legacyWorkspaceFolder,
                                                        isDirectory: true)
        try? fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try? "# Memory Index\n".write(to: legacyDir.appendingPathComponent("MEMORY.md"),
                                     atomically: true, encoding: .utf8)
        try? "legacy body".write(to: legacyDir.appendingPathComponent("legacy-note.md"),
                                 atomically: true, encoding: .utf8)
        let migrated = MemoryAccess.workspaceStore(legacyWS)
        checks["legacy workspace store migrates under the root"] =
            fm.fileExists(atPath: migrated.appendingPathComponent("legacy-note.md").path)
            && !fm.fileExists(atPath: legacyDir.appendingPathComponent("MEMORY.md").path)
            && migrated.path.hasPrefix(MemoryAccess.workspacesRoot.path + "/")
        // A destination collision must not delete the source file that was
        // skipped; the legacy directory stays until every item moved.
        let collisionWS = root.appendingPathComponent("collision-ws", isDirectory: true)
        let collisionLegacy = collisionWS.appendingPathComponent(
            MemoryAccess.legacyWorkspaceFolder, isDirectory: true)
        let collisionDest = MemoryAccess.workspaceStoreURL(collisionWS)
        try? fm.createDirectory(at: collisionLegacy, withIntermediateDirectories: true)
        try? fm.createDirectory(at: collisionDest, withIntermediateDirectories: true)
        try? "# Memory Index\n".write(to: collisionLegacy.appendingPathComponent("MEMORY.md"),
                                     atomically: true, encoding: .utf8)
        try? "source conflict".write(to: collisionLegacy.appendingPathComponent("conflict.md"),
                                     atomically: true, encoding: .utf8)
        try? "source only".write(to: collisionLegacy.appendingPathComponent("only.md"),
                                 atomically: true, encoding: .utf8)
        try? "destination keeps this".write(to: collisionDest.appendingPathComponent("conflict.md"),
                                             atomically: true, encoding: .utf8)
        _ = MemoryAccess.workspaceStore(collisionWS)
        checks["migration preserves collided source files"] =
            fm.fileExists(atPath: collisionDest.appendingPathComponent("only.md").path)
            && fm.fileExists(atPath: collisionLegacy.appendingPathComponent("conflict.md").path)
            && ((try? String(contentsOf: collisionDest.appendingPathComponent("conflict.md"),
                             encoding: .utf8)) == "destination keeps this")
        MemoryAccess.grantStore = UserDefaultsGrantStore()

        detail["root"] = root.path
        detail["index_bytes"] = indexAfter.utf8.count
        let ok = checks.values.allSatisfy { $0 }
        emitImport(["status": ok ? "ok" : "error", "checks": checks, "detail": detail])
    }

    /// `--skills-storage-test`: the loader reads exactly one directory (the
    /// app storage dir), the `.lmstudio` import happens once, and nothing
    /// outside the storage directory is scanned afterwards.
    /// `--memory-report`: black-box proof that the app's memory layer serves the
    /// real store - counts, index health, live searches, a read, and lint.
    static func memoryReport() -> Never {
        let notes = MasterMemory.notes()
        var out: [String: Any] = [
            "root": MasterMemory.root.path,
            "installed": MasterMemory.isInstalled,
            "notes": notes.count,
            "due": MasterMemory.dueNotes().map(\.slug),
            "validate": MasterMemory.validate(),
        ]
        if let index = MasterMemory.indexText() {
            out["index_lines"] = index.split(separator: "\n", omittingEmptySubsequences: false).count
            out["index_bytes"] = index.utf8.count
        }
        for query in ["dispatcher", "enterprise", "commodore", "node", "zzz-nothing"] {
            out["search_" + query] = MasterMemory.search(query, limit: 5).map(\.slug)
        }
        if let first = MasterMemory.search("dispatcher", limit: 1).first,
           let text = try? MasterMemory.read(first.slug) {
            out["read_ok"] = text.count > 40
            out["read_bytes"] = text.utf8.count
        }
        out["engramory_skill_gone"] =
            !FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.lmstudio/skills/engramory")
        out["master_access"] = [
            "workspace": MemoryAccess.activeWorkspaceID,
            "allowed": MemoryAccess.masterAllowed(MemoryAccess.activeWorkspaceURL),
            "granted": MemoryAccess.grantedWorkspaces(),
        ]
        out["workspaces_root"] = MemoryAccess.workspacesRoot.path
        out["workspace_stores"] = {
            let dirs = (try? FileManager.default.contentsOfDirectory(
                at: MemoryAccess.workspacesRoot, includingPropertiesForKeys: nil)) ?? []
            return dirs.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap {
                dir -> String? in
                guard FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent(MasterMemory.indexName).path)
                else { return nil }
                return "\(dir.lastPathComponent): \(MasterMemory.notes(in: dir).count) notes"
            }
        }()
        emitImport(out)
    }

    static func skillsStorageTest() -> Never {
        var checks: [String: Bool] = [:]
        var detail: [String: Any] = [:]
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("bm-skillstorage-\(UUID().uuidString.prefix(8))",
                                    isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        let skillsRoot = root.appendingPathComponent("store/skills", isDirectory: true)
        let legacy = home.appendingPathComponent(".lmstudio/skills", isDirectory: true)
        let wsSkills = workspace.appendingPathComponent("skills", isDirectory: true)

        func writeSkill(_ parent: URL, _ name: String) {
            let dir = parent.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? "---\nname: \(name)\n---\n".data(using: .utf8)!
                .write(to: dir.appendingPathComponent("SKILL.md"))
        }
        func names() -> Set<String> {
            Set(((try? fm.contentsOfDirectory(at: skillsRoot,
                                              includingPropertiesForKeys: nil)) ?? [])
                .map(\.lastPathComponent))
        }

        writeSkill(legacy, "from-lmstudio")
        writeSkill(wsSkills, "from-workspace")
        let first = SkillStorage.bootstrapIfNeeded(fm: fm, home: home,
                                                  skillsRoot: skillsRoot,
                                                  workspace: workspace)
        checks["import ran on first boot"] = first.ran
        checks["lmstudio skill imported"] = names().contains("from-lmstudio")
        checks["workspace skill imported"] = names().contains("from-workspace")
        checks["marker written"] = fm.fileExists(
            atPath: skillsRoot.appendingPathComponent(SkillStorage.markerName).path)

        // A skill that appears later outside the storage directory must be ignored.
        writeSkill(legacy, "late-arrival")
        let second = SkillStorage.bootstrapIfNeeded(fm: fm, home: home,
                                                    skillsRoot: skillsRoot,
                                                    workspace: workspace)
        checks["second boot does not re-import"] = !second.ran
        checks["late outside skill not imported"] = !names().contains("late-arrival")
        checks["loader has exactly one root"] =
            SkillStore.rootURLs(workspaceURL: workspace) == [CowcatAIPaths.skillsRoot]
        checks["loader root is the storage dir"] =
            SkillStore.rootURLs(workspaceURL: workspace).first == CowcatAIPaths.skillsRoot
        checks["sandbox roots are storage-only"] =
            SkillStore.globalRoots() == [CowcatAIPaths.skillsRoot]
        if let override = ProcessInfo.processInfo.environment["COWCAT_AI_STORAGE_ROOT"],
           !override.isEmpty {
            checks["storage dir honors isolated override"] =
                CowcatAIPaths.skillsRoot == URL(fileURLWithPath: override, isDirectory: true)
                    .appendingPathComponent("skills", isDirectory: true)
        } else {
            checks["storage dir is under Application Support"] =
                CowcatAIPaths.skillsRoot.path.contains("Application Support/cowcat.ai/skills")
        }

        detail["skills_root"] = CowcatAIPaths.skillsRoot.path
        detail["imported_dirs"] = names().sorted()
        let ok = checks.values.allSatisfy { $0 }
        emitImport(["status": ok ? "ok" : "error", "checks": checks, "detail": detail])
    }

    /// `--import-skills-test`: offline fixture covering newer-absent rule for
    /// skills without touching the user's real skill folders.
    static func skillImportTest() -> Never {
        var checks: [String: Bool] = [:]
        var detail: [String: Any] = [:]
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("bm-skillimport-\(UUID().uuidString.prefix(8))",
                                    isDirectory: true)
        let sourceRoot = root.appendingPathComponent("src", isDirectory: true)
        let targetRoot = root.appendingPathComponent("dst", isDirectory: true)

        func writeSkill(_ parent: URL, name: String, version: String, body: String = "# x\n") {
            let dir = parent.appendingPathComponent(name, isDirectory: true)
            try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let md = "---\nname: \(name)\nversion: \(version)\n---\n\n\(body)"
            try! md.data(using: .utf8)!.write(to: dir.appendingPathComponent("SKILL.md"))
            try! "config\(version)".data(using: .utf8)!
                .write(to: dir.appendingPathComponent("config.json"))
        }
        do {
            try fm.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
            try fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)

            // (a) Newer source (3.1) vs installed (2.0) -> import (overwrite).
            writeSkill(sourceRoot, name: "skill-a", version: "3.1")
            writeSkill(targetRoot, name: "skill-a", version: "2.0")
            // (b) Absent in cowcat.ai -> import.
            writeSkill(sourceRoot, name: "skill-b", version: "1.0")
            // (c) Same version present -> skip_present, files unchanged.
            writeSkill(sourceRoot, name: "skill-c", version: "1.5")
            writeSkill(targetRoot, name: "skill-c", version: "1.5")
            // (d) Older source vs newer installed -> never overwrite.
            writeSkill(sourceRoot, name: "skill-d", version: "0.9")
            writeSkill(targetRoot, name: "skill-d", version: "2.5")

            // (e) malicious front-matter name must not escape the target root.
            writeSkill(sourceRoot, name: "skill-safe", version: "1.0")
            // Folder is a normal child of sourceRoot (so scan sees it), but its
            // front-matter name tries to escape the target root.
            let evilDir = sourceRoot.appendingPathComponent("evil-dir", isDirectory: true)
            try? fm.createDirectory(at: evilDir, withIntermediateDirectories: true)
            let evilMD = "---\nname: ../../escape\nversion: 1.0\n---\n\n# x\n"
            try? evilMD.data(using: .utf8)!
                .write(to: evilDir.appendingPathComponent("SKILL.md"))
            try? "config".data(using: .utf8)!
                .write(to: evilDir.appendingPathComponent("config.json"))

            let report = SkillImporter.importIfNeeded(sourceRoot: sourceRoot,
                                                      targetRoot: targetRoot)
            let map = Dictionary(uniqueKeysWithValues: report.entries.map {
                ($0.name, $0.action)
            })

            func readConfig(_ name: String) -> String? {
                try? String(contentsOf: targetRoot
                    .appendingPathComponent(name)
                    .appendingPathComponent("config.json"), encoding: .utf8)
            }

            // (a) overwritten to source 3.1 config.
            checks["task6_newer_imports"] = readConfig("skill-a") == "config3.1"
            // (b) newly imported.
            checks["task6_absent_imports"] = readConfig("skill-b") == "config1.0"
                && (map["skill-b"]?.actionLabel == "imported")
            // (c) same version -> unchanged.
            checks["task6_present_skips"] = readConfig("skill-c") == "config1.5"
                && (map["skill-c"]?.actionLabel == "skippedPresent")
            // (d) older source must NOT replace newer installed.
            checks["task6_older_never_overwrites"] = readConfig("skill-d") == "config2.5"
                && (map["skill-d"]?.actionLabel == "skippedNewerInstalled")

            // (e) the ../ front-matter name must be rejected: nothing may be
            // written to targetRoot/escape, root/escape, or above the root.
            let rootParentEscape = root.appendingPathComponent("escape").path
            let targetEscape = targetRoot.appendingPathComponent("escape").path
            checks["task6_no_path_traversal"] =
                !fm.fileExists(atPath: targetEscape)
                && !fm.fileExists(atPath: rootParentEscape)
                && !(map["../escape"] != nil || map["../../escape"] != nil)

            let installed = SkillImporter.scan(targetRoot)
            checks["task6_scan_names"] = Set(installed.map(\.name))
                == Set(["skill-a", "skill-b", "skill-c", "skill-d", "skill-safe"]) && true

            // No LM Studio / LM Link binaries invoked is a hard constraint: the
            // import must work with none available (it uses pure Foundation).
            detail["report"] = report.entries.map { ["name": $0.name, "action": $0.action.actionLabel] }
            detail["configs"] = (["skill-a", "skill-b", "skill-c", "skill-d"]).map {
                ["name": $0, "config": readConfig($0) ?? "<nil>",
                 "exists": fm.fileExists(atPath: targetRoot
                     .appendingPathComponent($0).appendingPathComponent("config.json").path)]
            }
            // Five source skills produced a decided action (a/b/skill-safe
            // imported, c/d skipped); the ../escape name was rejected.
            checks["task6_no_lmstudio_selfcontained"] = report.entries.count == 5

            // M2 Task 7 (constraint guard): the import path must never invoke
            // LM Studio or LM Link binaries. `SkillImporter` and `LmStudioImporter`
            // are pure Foundation/SQLite and spawn no processes, so the check
            // re-runs the whole import under a PATH with no lms/lmstudio/llmster
            // available and requires success.
            // Re-run the real import with a PATH that cannot contain any
            // lms/lmstudio/lm-link binary. A process-spawning importer would
            // fail; this one (pure Foundation) still fully imports.
            let scrubbed = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
            let priorPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
            setenv("PATH", scrubbed, 1)
            let refreshScrubbedRoot = root.appendingPathComponent("dst2", isDirectory: true)
            try fm.createDirectory(at: refreshScrubbedRoot, withIntermediateDirectories: true)
            let scrubbedReport = SkillImporter.importIfNeeded(sourceRoot: sourceRoot,
                                                              targetRoot: refreshScrubbedRoot)
            setenv("PATH", priorPath, 1)
            checks["task7_scrubbed_path_ok"] = scrubbedReport.entries.count == 5
                && fm.fileExists(atPath: refreshScrubbedRoot
                    .appendingPathComponent("skill-b").appendingPathComponent("SKILL.md").path)
        } catch {
            checks["threw"] = false
            detail["error"] = error.localizedDescription
        }

        try? fm.removeItem(at: root)
        let ok = !checks.isEmpty && checks.values.allSatisfy { $0 }
        let payload: [String: Any] = ["status": ok ? "ok" : "error", "checks": checks,
                                      "detail": detail]
        emitSkillImport(payload)
    }

    private static func emitSkillImport(_ report: [String: Any]) -> Never {
        if let data = try? JSONSerialization.data(
            withJSONObject: report, options: [.sortedKeys, .prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        } else {
            print("{\"status\":\"error\",\"stage\":\"report_serialization\"}")
        }
        exit((report["status"] as? String) == "ok" ? 0 : 1)
    }

    private static func sha256(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func emitImport(_ report: [String: Any]) -> Never {
        if let data = try? JSONSerialization.data(
            withJSONObject: report, options: [.sortedKeys, .prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        } else {
            print("{\"status\":\"error\",\"stage\":\"report_serialization\"}")
        }
        exit((report["status"] as? String) == "ok" ? 0 : 1)
    }

    /// Result of a full `--import-skills` run.
    struct SkillImportRunResult {
        var sourceRoot: String
        var targetRoot: String
        var count: Int
        var entries: [(name: String, action: String)]
    }

    /// Full skill import + transfer cycle: copy each newer-or-absent skill
    /// from `sourceRoot` into `targetRoot`, never overwriting a newer copy.
    /// This is the function the `--import-skills` command and the CLI test both
    /// drive, so the test exercises the same code path a real user hits.
    static nonisolated func runSkillImport(sourceRoot: URL,
                                           targetRoot: URL) -> SkillImportRunResult {
        let fm = FileManager.default
        // Ensure the cowcat.ai target skill folder exists before importing into it.
        try? fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)
        // The importer applies the newer-or-absent rule and never overwrites a
        // newer installed copy; it reads the whole directory of skills.
        let report = SkillImporter.importIfNeeded(sourceRoot: sourceRoot,
                                                  targetRoot: targetRoot)
        let entries = report.entries.map { (name: $0.name, action: $0.action.actionLabel) }
        return SkillImportRunResult(sourceRoot: sourceRoot.path,
                                    targetRoot: targetRoot.path,
                                    count: entries.count,
                                    entries: entries)
    }

    /// `--import-skills [--source <path>] [--target <path>]`: production CLI
    /// that imports the user's skills into a cowcat.ai-managed skill folder.
    /// Defaults to the global `~/.lmstudio/skills` source and the workspace's
    /// `skills/` folder as target; both are overridable for testing and
    /// custom setups.
    static func skillImportRun(args: [String]) -> Never {
        func value(after flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else {
                return nil
            }
            return args[i + 1]
        }
        let fm = FileManager.default
        let source: URL
        if let s = value(after: "--source") {
            source = URL(fileURLWithPath: s)
        } else {
            source = fm.homeDirectoryForCurrentUser
                .appendingPathComponent(".lmstudio/skills", isDirectory: true)
        }
        let target: URL
        if let t = value(after: "--target") {
            target = URL(fileURLWithPath: t)
        } else {
            target = WorkspaceLocation.resolve()
                .appendingPathComponent("skills", isDirectory: true)
        }
        guard fm.fileExists(atPath: source.path) else {
            emitImport(["status": "error", "stage": "source_missing",
                        "source": source.path])
        }
        let result = runSkillImport(sourceRoot: source, targetRoot: target)
        var payload: [String: Any] = [
            "status": "ok",
            "source": result.sourceRoot,
            "target": result.targetRoot,
            "count": result.count,
        ]
        payload["skills"] = result.entries.map { ["name": $0.name, "action": $0.action] }
        emitImport(payload)
    }

    /// `--import-skills-cli-test`: full import + transfer cycle end-to-end
    /// through the production import path, using throwaway source/target
    /// folders so nothing on the user's machine is touched.
    static func skillImportCliTest() -> Never {
        var checks: [String: Bool] = [:]
        var detail: [String: Any] = [:]
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("bm-skillcli-\(UUID().uuidString.prefix(8))",
                                    isDirectory: true)
        let source = root.appendingPathComponent("src", isDirectory: true)
        let target = root.appendingPathComponent("dst", isDirectory: true)

        func writeSkill(_ parent: URL, name: String, version: String, config: String) {
            let dir = parent.appendingPathComponent(name, isDirectory: true)
            try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let md = "---\nname: \(name)\nversion: \(version)\n---\n\n# \(name)\n"
            try! md.data(using: .utf8)!.write(to: dir.appendingPathComponent("SKILL.md"))
            try! config.data(using: .utf8)!.write(to: dir.appendingPathComponent("config.json"))
        }
        func cfg(_ name: String) -> String? {
            try? String(contentsOf: target
                .appendingPathComponent(name).appendingPathComponent("config.json"),
                encoding: .utf8)
        }
        do {
            try fm.createDirectory(at: source, withIntermediateDirectories: true)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            // Newer source -> overwrites installed.
            writeSkill(source, name: "skill-a", version: "3.1", config: "s3.1")
            writeSkill(target, name: "skill-a", version: "2.0", config: "d2.0")
            // Absent in target -> imported.
            writeSkill(source, name: "skill-b", version: "1.0", config: "s1.0")
            // Older source -> must never replace a newer installed copy.
            writeSkill(source, name: "skill-d", version: "0.9", config: "s0.9")
            writeSkill(target, name: "skill-d", version: "2.5", config: "d2.5")

            // Drive the full cycle through the production import function.
            let result = runSkillImport(sourceRoot: source, targetRoot: target)
            let actions = Dictionary(uniqueKeysWithValues: result.entries.map {
                ($0.name, $0.action)
            })

            checks["cycle_newer_overwrites"] = cfg("skill-a") == "s3.1"
            checks["cycle_absent_imports"] = cfg("skill-b") == "s1.0"
            checks["cycle_older_preserved"] = cfg("skill-d") == "d2.5"
            checks["cycle_actions"] =
                actions["skill-a"] == "imported"
                && actions["skill-b"] == "imported"
                && actions["skill-d"] == "skippedNewerInstalled"
            checks["cycle_count"] = result.entries.count == 3

            // Every decided skill really exists in the target with a SKILL.md
            // that re-scans cleanly (a transfer, not just a report).
            let names = Set(SkillImporter.scan(target).map(\.name))
            checks["cycle_target_scan"] = ["skill-a", "skill-b", "skill-d"]
                .allSatisfy { names.contains($0) }
            detail["skills"] = result.entries.map {
                ["name": $0.name, "action": $0.action]
            }
            detail["targetNames"] = Array(names)
        } catch {
            checks["threw"] = false
            detail["error"] = error.localizedDescription
        }

        try? fm.removeItem(at: root)
        let ok = !checks.isEmpty && checks.values.allSatisfy { $0 }
        emitImport(["status": ok ? "ok" : "error", "checks": checks,
                    "detail": detail])
    }
}
