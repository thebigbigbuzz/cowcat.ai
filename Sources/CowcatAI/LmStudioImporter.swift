import CryptoKit
import Foundation
import SQLite3

private let lmstudioImporterTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One visible LmStudio session that can be imported into cowcat.ai.
struct LmStudioImportCandidate: Identifiable, Hashable, Sendable {
    /// Stable imported id: `lmstudio-` plus a hash of project + session.
    let id: String
    let projectID: String
    let projectName: String
    let lmstudioSessionID: String
    let title: String
    let updated: Date
    let messageCount: Int
    let skippedEntryCount: Int
    let model: String

    /// Internal: the LmStudio session database and raw row data. Not shown in UI.
    let databaseURL: URL
    let headEntryID: String?
    let rawSessionJSON: String
}

struct LmStudioImportedSession: Sendable {
    let id: String
    let title: String
    let messageCount: Int
}

struct LmStudioImportReport: Sendable {
    var dryRun: Bool
    var imported: [LmStudioImportedSession]
    var skippedExisting: Int
    var skippedEntries: [String: Int]
    var errors: [String]

    var importedCount: Int { imported.count }
    var messageCount: Int { imported.reduce(0) { $0 + $1.messageCount } }
}

enum LmStudioImportError: Error, LocalizedError {
    case lmstudioFolderMissing(URL)
    case registryMissing(URL)
    case malformedRegistry
    case databaseMissing(URL)
    case sqlite(String)
    case indexUnreadable(URL)
    case workspaceNotWritable(URL)

    var errorDescription: String? {
        switch self {
        case .lmstudioFolderMissing(let url):
            return "LmStudio data folder not found at \(url.path)"
        case .registryMissing(let url):
            return "LmStudio project registry not found at \(url.path)"
        case .malformedRegistry:
            return "LmStudio project registry could not be read"
        case .databaseMissing(let url):
            return "LmStudio session database not found at \(url.path)"
        case .sqlite(let message):
            return "SQLite error: \(message)"
        case .indexUnreadable(let url):
            return "Session index is unreadable; refusing to overwrite it: \(url.path)"
        case .workspaceNotWritable(let url):
            return "Workspace folder is not writable: \(url.path)"
        }
    }
}

private struct LmStudioRawSession {
    let id: String
    let name: String?
    let head: String?
    let updated: Int64
    let sessionJSON: String
}

/// Read-only access to one `ng-sessions.sqlite` file. Never writes.
private final class LmStudioSessionReader {
    private var db: OpaquePointer?

    /// Opens a snapshot file. Snapshots are temporary copies made by
    /// `snapshot(_:)`; they may be opened read-write because the original is
    /// never touched.
    init(path: URL) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path.path, &handle,
                                 SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw LmStudioImportError.sqlite("could not open \(path.lastPathComponent)")
        }
        db = handle
    }

    deinit { if let db { sqlite3_close(db) } }

    func sessions() throws -> [LmStudioRawSession] {
        // Current schema carries visibility flags; older files may not.
        if let rows = try? querySessions("""
            select session_id, session_name, committed_head_entry_id,
                   updated_timestamp, session_json, is_transient, is_temporary
            from sessions
            """) {
            return rows.filter { !$0.transient && !$0.temporary }.map {
                LmStudioRawSession(id: $0.id, name: $0.name, head: $0.head,
                                 updated: $0.updated, sessionJSON: $0.sessionJSON)
            }
        }
        let legacy = try querySessions("""
            select session_id, session_name, committed_head_entry_id,
                   updated_timestamp, session_json
            from sessions
            """)
        return legacy.map { LmStudioRawSession(id: $0.id, name: $0.name, head: $0.head,
                                             updated: $0.updated,
                                             sessionJSON: $0.sessionJSON) }
    }

    private struct RawRow {
        let id: String
        let name: String?
        let head: String?
        let updated: Int64
        let sessionJSON: String
        let transient: Bool
        let temporary: Bool
    }

    private func querySessions(_ sql: String) throws -> [RawRow] {
        guard let db else { throw LmStudioImportError.sqlite("database is closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw LmStudioImportError.sqlite(sqliteMessage()) }
        defer { sqlite3_finalize(stmt) }
        var rows: [RawRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = text(stmt, 0), !id.isEmpty else { continue }
            let hasFlags = sqlite3_column_count(stmt) > 5
            rows.append(RawRow(
                id: id,
                name: text(stmt, 1),
                head: text(stmt, 2),
                updated: sqlite3_column_int64(stmt, 3),
                sessionJSON: text(stmt, 4) ?? "",
                transient: hasFlags && sqlite3_column_int(stmt, 5) != 0,
                temporary: hasFlags && sqlite3_column_int(stmt, 6) != 0))
        }
        return rows
    }

    func entryJSON(id: String) throws -> String? {
        guard let db else { throw LmStudioImportError.sqlite("database is closed") }
        let sql = "select entry_json from chat_entries where id = ? limit 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw LmStudioImportError.sqlite(sqliteMessage()) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, lmstudioImporterTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return text(stmt, 0)
    }

    private func text(_ stmt: OpaquePointer?, _ column: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: ptr)
    }

    private func sqliteMessage() -> String {
        guard let db else { return "unknown" }
        return String(cString: sqlite3_errmsg(db))
    }
}

enum LmStudioImporter {
    /// LmStudio stores its app data here. Tests inject a different root.
    static var defaultBaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/apps/lmstudio", isDirectory: true)
    }

    // MARK: - Scan (read-only)

    /// Lists visible sessions in every LmStudio project. Read-only.
    static func scan(baseURL: URL = defaultBaseURL) throws -> [LmStudioImportCandidate] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: baseURL.path) else {
            throw LmStudioImportError.lmstudioFolderMissing(baseURL)
        }
        let registryURL = baseURL.appendingPathComponent(".internal/projects-registry.json")
        guard fm.fileExists(atPath: registryURL.path),
              let data = try? Data(contentsOf: registryURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let json = root["json"] as? [String: Any],
              let projects = json["projects"] as? [[Any]] else {
            throw LmStudioImportError.registryMissing(registryURL)
        }

        var candidates: [LmStudioImportCandidate] = []
        for entry in projects {
            guard entry.count == 2,
                  let projectID = entry[0] as? String,
                  let info = entry[1] as? [String: Any] else { continue }
            let projectPath = (info["path"] as? String) ?? baseURL
                .appendingPathComponent("projects/\(projectID)").path
            let databaseURL: URL
            if projectID == "default-project-identifier" {
                databaseURL = baseURL.appendingPathComponent(".internal/ng-sessions.sqlite")
            } else {
                databaseURL = URL(fileURLWithPath: projectPath)
                    .appendingPathComponent(".internal/ng-sessions.sqlite")
            }
            guard fm.fileExists(atPath: databaseURL.path) else { continue }

            var projectName = projectID == "default-project-identifier"
                ? "Default project" : projectID
            let projectJSON = URL(fileURLWithPath: projectPath)
                .appendingPathComponent("project.json")
            if let pdata = try? Data(contentsOf: projectJSON),
               let obj = try? JSONSerialization.jsonObject(with: pdata) as? [String: Any],
               let name = obj["name"] as? String, !name.isEmpty {
                projectName = name
            }

            // Scan a consistent snapshot so LmStudio can keep writing while we read.
            let snapshotURL: URL
            do { snapshotURL = try snapshot(databaseURL) } catch { continue }
            defer { try? fm.removeItem(at: snapshotURL.deletingLastPathComponent()) }
            guard let reader = try? LmStudioSessionReader(path: snapshotURL),
                  let rawSessions = try? reader.sessions() else { continue }
            for session in rawSessions {
                guard let head = session.head, !head.isEmpty else { continue }
                if let candidate = buildCandidate(reader: reader, projectID: projectID,
                                                  projectName: projectName,
                                                  databaseURL: databaseURL,
                                                  session: session) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates.sorted {
            if $0.projectName != $1.projectName {
                return $0.projectName.localizedCaseInsensitiveCompare($1.projectName) == .orderedAscending
            }
            return $0.updated > $1.updated
        }
    }

    private static func buildCandidate(reader: LmStudioSessionReader, projectID: String,
                                       projectName: String, databaseURL: URL,
                                       session: LmStudioRawSession) -> LmStudioImportCandidate? {
        guard let head = session.head else { return nil }
        do {
            let entries = try entryChain(reader, head: head)
            let parsed = parseEntries(entries)
            guard !parsed.messages.isEmpty else { return nil }
            let title = importTitle(sessionName: session.name, messages: parsed.messages)
            return LmStudioImportCandidate(
                id: importedSessionID(projectID: projectID, sessionID: session.id),
                projectID: projectID,
                projectName: projectName,
                lmstudioSessionID: session.id,
                title: title,
                updated: date(fromMilliseconds: session.updated),
                messageCount: parsed.messages.count,
                skippedEntryCount: parsed.skipped.reduce(0) { $0 + $1.value },
                model: importedModel(sessionJSON: session.sessionJSON),
                databaseURL: databaseURL,
                headEntryID: head,
                rawSessionJSON: session.sessionJSON)
        } catch {
            return nil
        }
    }

    // MARK: - Import (writes only inside the workspace)

    /// Imports the selected sessions. LmStudio's database is only ever read.
    /// Existing imported sessions are skipped; nothing in cowcat.ai is deleted.
    static func importSessions(_ candidates: [LmStudioImportCandidate],
                               workspaceURL: URL,
                               workspaceID: String = "local",
                               dryRun: Bool) throws -> LmStudioImportReport {
        let fm = FileManager.default
        guard fm.fileExists(atPath: workspaceURL.path),
              fm.fileExists(atPath: workspaceURL.path, isDirectory: nil),
              fm.isWritableFile(atPath: workspaceURL.path) else {
            throw LmStudioImportError.workspaceNotWritable(workspaceURL)
        }

        let stateDir = workspaceURL.appendingPathComponent(CowcatAIPaths.workspaceStateFolderName, isDirectory: true)
            .appendingPathComponent("workspaces/\(workspaceID)", isDirectory: true)
        let sessionsDir = stateDir.appendingPathComponent("sessions", isDirectory: true)
        let indexURL = stateDir.appendingPathComponent("index.json")

        // Refuse to touch an index we cannot read; never overwrite it blind.
        var indexEntries: [SessionIndexEntry] = []
        if fm.fileExists(atPath: indexURL.path),
           let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([SessionIndexEntry].self, from: data) {
            indexEntries = decoded
        } else if fm.fileExists(atPath: indexURL.path) {
            throw LmStudioImportError.indexUnreadable(indexURL)
        }

        var report = LmStudioImportReport(dryRun: dryRun, imported: [], skippedExisting: 0,
                                        skippedEntries: [:], errors: [])
        if dryRun {
            // The preview must predict the real run: sessions already in this
            // workspace count as skipped, not as imports.
            for candidate in candidates {
                let sessionURL = sessionsDir.appendingPathComponent(candidate.id + ".json")
                if fm.fileExists(atPath: sessionURL.path)
                    || indexEntries.contains(where: { $0.id == candidate.id }) {
                    report.skippedExisting += 1
                    continue
                }
                report.imported.append(LmStudioImportedSession(
                    id: candidate.id, title: candidate.title,
                    messageCount: candidate.messageCount))
            }
            return report
        }

        try fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDir.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessionsDir.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        for (databaseURL, group) in Dictionary(grouping: candidates, by: \.databaseURL) {
            let snapshotURL: URL
            do { snapshotURL = try snapshot(databaseURL) } catch {
                report.errors.append("\(databaseURL.lastPathComponent): \(error.localizedDescription)")
                continue
            }
            defer { try? fm.removeItem(at: snapshotURL.deletingLastPathComponent()) }

            let reader: LmStudioSessionReader
            do { reader = try LmStudioSessionReader(path: snapshotURL) } catch {
                report.errors.append("\(databaseURL.lastPathComponent): \(error.localizedDescription)")
                continue
            }

            for candidate in group.sorted(by: { $0.updated < $1.updated }) {
                let sessionURL = sessionsDir.appendingPathComponent(candidate.id + ".json")
                if fm.fileExists(atPath: sessionURL.path) {
                    report.skippedExisting += 1
                    continue
                }
                do {
                    guard let head = candidate.headEntryID else {
                        report.errors.append("\(candidate.title): missing entry chain")
                        continue
                    }
                    let entries = try entryChain(reader, head: head)
                    let parsed = parseEntries(entries)
                    for (kind, count) in parsed.skipped {
                        report.skippedEntries[kind, default: 0] += count
                    }
                    guard !parsed.messages.isEmpty else {
                        report.errors.append("\(candidate.title): no importable messages")
                        continue
                    }
                    let stored = StoredSession(
                        id: candidate.id,
                        title: candidate.title,
                        model: candidate.model,
                        messages: parsed.messages,
                        updated: candidate.updated,
                        reasoning: "auto")
                    try writeJSON(encoder.encode(stored), to: sessionURL)
                    try writeSidecar(candidate, workspaceURL: workspaceURL)
                    indexEntries.removeAll { $0.id == stored.id }
                    indexEntries.append(SessionIndexEntry(id: stored.id, title: stored.title,
                                                          updated: stored.updated))
                    indexEntries.sort { $0.updated > $1.updated }
                    try writeJSON(encoder.encode(indexEntries), to: indexURL)
                    report.imported.append(LmStudioImportedSession(
                        id: stored.id, title: stored.title, messageCount: stored.messages.count))
                } catch {
                    report.errors.append("\(candidate.title): \(error.localizedDescription)")
                }
            }
        }

        report.imported.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        return report
    }

    // MARK: - Entry chain and mapping

    private static func entryChain(_ reader: LmStudioSessionReader, head: String) throws -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        var current: String? = head
        while let id = current, !seen.contains(id), ids.count < 200_000 {
            guard let json = try reader.entryJSON(id: id) else { break }
            ids.append(json)
            seen.insert(id)
            if let data = json.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                current = object["previousId"] as? String
            } else {
                current = nil
            }
        }
        return ids.reversed()
    }

    private struct ParsedMessages {
        var messages: [StoredMessage]
        var skipped: [String: Int]
    }

    /// Maps LmStudio's linked entry list onto cowcat.ai's flat session shape.
    /// Hidden messages, reasoning, state changes, forks, and attachments: hidden
    /// and reasoning are imported into the fidelity fields; state changes,
    /// forks, and attachments are counted but not imported (raw JSON is
    /// archived in a sidecar instead).
    private static func parseEntries(_ entries: [String]) -> ParsedMessages {
        var messages: [StoredMessage] = []
        var skipped: [String: Int] = [:]
        var toolNames: [String: String] = [:]
        var order = 0

        for json in entries {
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String else {
                skipped["unparsed", default: 0] += 1
                continue
            }
            guard type == "message" else {
                skipped[type, default: 0] += 1
                continue
            }
            let entryHidden = object["hidden"] as? Bool ?? false
            guard let message = object["message"] as? [String: Any],
                  let role = message["role"] as? String else {
                skipped["malformed_message", default: 0] += 1
                continue
            }
            if role == "user" && message["noAssistantResponse"] as? Bool == true {
                skipped["synthetic_context", default: 0] += 1
                continue
            }

            var textParts: [String] = []
            var reasoningTexts: [String] = []
            var toolCalls: [ToolCall] = []
            var resultTexts: [String] = []
            var resultCallID: String?
            var resultStdOuts: [String] = []
            var resultStdErrs: [String] = []
            var resultExit: Int?
            var resultCancelled = false
            var resultIsError = false
            let parts = message["parts"] as? [[String: Any]] ?? []
            for part in parts {
                switch part["type"] as? String {
                case "text":
                    if let text = part["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        textParts.append(text)
                    }
                case "reasoning":
                    if let text = part["text"] as? String, !text.isEmpty {
                        reasoningTexts.append(text)
                    }
                case "toolCallRequest":
                    let callID = (part["modelToolCallId"] as? String)
                        ?? (part["uniqueToolCallId"] as? String) ?? UUID().uuidString
                    let name = part["name"] as? String ?? "unknown_tool"
                    toolNames[callID] = name
                    let arguments: String
                    if let text = part["parametersText"] as? String, !text.isEmpty {
                        arguments = text
                    } else if let parameters = part["parameters"],
                              let encoded = try? JSONSerialization.data(withJSONObject: parameters),
                              let string = String(data: encoded, encoding: .utf8) {
                        arguments = string
                    } else {
                        arguments = "{}"
                    }
                    toolCalls.append(ToolCall(id: callID, name: name, arguments: arguments))
                case "toolCallResult":
                    resultCallID = (part["modelToolCallId"] as? String)
                        ?? (part["uniqueToolCallId"] as? String)
                    let detail = resultDetail(part["result"])
                    resultTexts.append(detail.text)
                    if let out = detail.stdout, !out.isEmpty { resultStdOuts.append(out) }
                    if let err = detail.stderr, !err.isEmpty { resultStdErrs.append(err) }
                    if let code = detail.exitCode { resultExit = code }
                    if detail.cancelled { resultCancelled = true }
                    if detail.isError { resultIsError = true }
                case "fileAttachment", "image", "imageUrl":
                    textParts.append("[attachment omitted]")
                default:
                    skipped["unknown_part", default: 0] += 1
                }
            }

            let text = capped(textParts.joined(separator: "\n"))
            let reasoning = reasoningTexts.isEmpty ? nil : capped(reasoningTexts.joined(separator: "\n"))
            switch role {
            case "assistant":
                guard !text.isEmpty || !toolCalls.isEmpty else {
                    skipped["empty_message", default: 0] += 1
                    continue
                }
                messages.append(StoredMessage(role: role, text: text, toolCallId: nil,
                                              toolName: nil, toolCalls: toolCalls.isEmpty ? nil : toolCalls,
                                              order: order, reasoning: reasoning, hidden: entryHidden))
            case "tool":
                let result = capped(resultTexts.joined(separator: "\n"))
                guard !result.isEmpty || resultCallID != nil else {
                    skipped["empty_message", default: 0] += 1
                    continue
                }
                messages.append(StoredMessage(role: role, text: result,
                                              toolCallId: resultCallID,
                                              toolName: resultCallID.flatMap { toolNames[$0] },
                                              toolCalls: nil, order: order, hidden: entryHidden,
                                              toolStdOut: resultStdOuts.isEmpty ? nil : capped(resultStdOuts.joined(separator: "\n")),
                                              toolStdErr: resultStdErrs.isEmpty ? nil : capped(resultStdErrs.joined(separator: "\n")),
                                              exitCode: resultExit,
                                              cancelled: resultCancelled,
                                              isError: resultIsError))
            default:
                guard !text.isEmpty else {
                    skipped["empty_message", default: 0] += 1
                    continue
                }
                messages.append(StoredMessage(role: role, text: text, toolCallId: nil,
                                              toolName: nil, toolCalls: nil,
                                              order: order, reasoning: reasoning, hidden: entryHidden))
            }
            order += 1
        }
        return ParsedMessages(messages: messages, skipped: skipped)
    }

    /// Structured detail parsed from a `toolCallResult` part's `result` value.
    private struct ToolResultDetail {
        var text: String = ""
        var stdout: String?
        var stderr: String?
        var exitCode: Int?
        var cancelled: Bool = false
        var isError: Bool = false
    }

    /// Parses a `toolCallResult` payload into text plus fidelity fields
    /// (stdout/stderr/exitCode/cancelled/isError). Handles a plain string, an
    /// array of content blocks, or a structured object.
    private static func resultDetail(_ value: Any?) -> ToolResultDetail {
        var detail = ToolResultDetail()
        if let string = value as? String {
            detail.text = string
            detail.stdout = string
            return detail
        }
        if let dict = value as? [String: Any] {
            // Structured shape: { stdout, stderr, exitCode, cancelled, error, text }.
            if let out = dict["stdout"] {
                detail.stdout = string(of: out)
                detail.text = detail.text.isEmpty ? (detail.stdout ?? "") : detail.text
            }
            if let err = dict["stderr"] {
                detail.stderr = string(of: err)
            }
            if let code = dict["exitCode"] as? Int {
                detail.exitCode = code
            } else if let code = dict["exit_code"] as? Int {
                detail.exitCode = code
            }
            if dict["cancelled"] as? Bool == true || dict["interrupted"] as? Bool == true {
                detail.cancelled = true
            }
            if dict["isError"] as? Bool == true || dict["error"] != nil {
                detail.isError = true
            }
            if let textVal = dict["text"] {
                detail.text = string(of: textVal)
            }
            if detail.text.isEmpty, let err = detail.stderr, !err.isEmpty {
                detail.text = err
            }
            return detail
        }
        guard let blocks = value as? [[String: Any]] else { return detail }
        var textParts: [String] = []
        var errParts: [String] = []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String { textParts.append(text) }
            case "stderr":
                if let text = text(of: block) { errParts.append(text) }
            case "error":
                detail.isError = true
                if let text = block["text"] as? String { errParts.append(text) }
            case "image", "imageUrl":
                textParts.append("[image omitted]")
            default:
                textParts.append("[\(block["type"] as? String ?? "content")]")
            }
        }
        let joined = textParts.joined(separator: "\n")
        detail.text = capped(joined)
        if !textParts.isEmpty { detail.stdout = detail.stdout ?? capped(joined) }
        if !errParts.isEmpty { detail.stderr = detail.stderr ?? capped(errParts.joined(separator: "\n")) }
        return detail
    }

    private static func string(of value: Any?) -> String {
        if let text = value as? String { return text }
        guard let data = try? JSONSerialization.data(withJSONObject: value ?? ""),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    private static func text(of block: [String: Any]) -> String? {
        if let t = block["text"] as? String { return t }
        if let t = block["content"] as? String { return t }
        return nil
    }

    private static func resultText(_ value: Any?) -> String {
        if let string = value as? String { return capped(string) }
        guard let blocks = value as? [[String: Any]] else { return "" }
        var parts: [String] = []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String { parts.append(text) }
            case "image", "imageUrl":
                parts.append("[image omitted]")
            default:
                parts.append("[\(block["type"] as? String ?? "content")]")
            }
        }
        return capped(parts.joined(separator: "\n"))
    }

    private static func capped(_ text: String, limit: Int = 500_000) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n...(truncated)"
    }

    // MARK: - Metadata helpers

    private static func importedSessionID(projectID: String, sessionID: String) -> String {
        let digest = SHA256.hash(data: Data("\(projectID):\(sessionID)".utf8))
        return "lmstudio-" + digest.map { String(format: "%02x", $0) }.joined().prefix(12)
    }

    private static func importTitle(sessionName: String?, messages: [StoredMessage]) -> String {
        if let name = sessionName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let firstUser = messages.first(where: { $0.role == "user" })?.text
            .trimmingCharacters(in: .whitespacesAndNewlines), !firstUser.isEmpty {
            return String(firstUser.prefix(60)).replacingOccurrences(of: "\n", with: " ")
        }
        return "Imported session"
    }

    private static func importedModel(sessionJSON: String) -> String {
        guard let data = sessionJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let specifier = object["modelSpecifier"] as? [String: Any],
              let model = specifier["model"] as? String, !model.isEmpty else { return "" }
        switch specifier["type"] as? String {
        case "cloudInference":
            return model.hasPrefix("cloud:") ? "lmstudio:" + model : "lmstudio:cloud:" + model
        case "localInference":
            return "lmstudio:" + model
        default:
            return ""
        }
    }

    private static func date(fromMilliseconds ms: Int64) -> Date {
        guard ms > 0 else { return Date() }
        return Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    // MARK: - Writes (workspace only)

    private static func writeJSON(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: url.path)
    }

    private static func writeSidecar(_ candidate: LmStudioImportCandidate,
                                     workspaceURL: URL) throws {
        let fm = FileManager.default
        let dir = workspaceURL.appendingPathComponent(CowcatAIPaths.workspaceStateFolderName + "/import/lmstudio",
                                                      isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let url = dir.appendingPathComponent(candidate.id + ".json")
        guard !fm.fileExists(atPath: url.path) else { return }

        var payload: [String: Any] = [
            "projectID": candidate.projectID,
            "projectName": candidate.projectName,
            "lmstudioSessionID": candidate.lmstudioSessionID,
            "importedAt": ISO8601DateFormatter().string(from: Date()),
        ]
        if let data = candidate.rawSessionJSON.data(using: .utf8),
           let raw = try? JSONSerialization.jsonObject(with: data) {
            payload["rawSession"] = raw
        } else {
            payload["rawSessionText"] = candidate.rawSessionJSON
        }
        guard let encoded = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        try writeJSON(encoded, to: url)
    }

    private static func normalizeJournal(_ db: OpaquePointer?) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, "pragma journal_mode=delete", -1,
                                         &stmt, nil) == SQLITE_OK else { return nil }
        _ = sqlite3_step(stmt)
        return stmt
    }

    /// Copies a LmStudio database (plus its WAL, if present) into a temporary
    /// directory. The source is never opened by SQLite, so LmStudio's files are
    /// not checkpointed, recovered, or locked by the import.
    private static func snapshot(_ source: URL) throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            throw LmStudioImportError.databaseMissing(source)
        }
        let dir = fm.temporaryDirectory.appendingPathComponent(
            "CowcatAIImport-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let destination = dir.appendingPathComponent("snapshot.sqlite")

        do {
            try fm.copyItem(at: source, to: destination)
            // Copy the WAL so recent committed turns survive; SQLite rebuilds
            // the -shm index itself. Never copy a stale -shm.
            let wal = source.deletingPathExtension().appendingPathExtension("sqlite-wal")
            if fm.fileExists(atPath: wal.path) {
                try fm.copyItem(at: wal, to: dir.appendingPathComponent("snapshot.sqlite-wal"))
            }
        } catch {
            throw LmStudioImportError.sqlite("could not copy \(source.lastPathComponent)")
        }

        var destinationHandle: OpaquePointer?
        guard sqlite3_open_v2(destination.path, &destinationHandle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let destinationHandle else {
            throw LmStudioImportError.sqlite("could not open snapshot")
        }
        // Replay the copied WAL and normalize to a plain journal so any reader
        // can open the copy without write access.
        if let stmt = normalizeJournal(destinationHandle) { sqlite3_finalize(stmt) }
        sqlite3_close(destinationHandle)
        return destination
    }
}
