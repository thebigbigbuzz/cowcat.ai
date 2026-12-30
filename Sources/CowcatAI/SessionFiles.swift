import Foundation

/// On-disk side of chat-session deletion.
///
/// Kept out of the view model so the contract can be tested headlessly: deleting
/// a chat must leave neither a transcript nor an index entry behind, and asking
/// twice must not corrupt the index or touch another session.
enum SessionFiles {
    static func sessionsDir(stateDir: URL) -> URL {
        stateDir.appendingPathComponent("sessions", isDirectory: true)
    }

    static func indexURL(stateDir: URL) -> URL {
        stateDir.appendingPathComponent("index.json")
    }

    /// The sessions a caller expects to find on disk for one index entry.
    struct DeleteResult: Equatable {
        var transcriptRemoved = false
        var entriesRemoved = 0
    }

    /// Delete one session: its transcript file and every index entry naming it.
    @discardableResult
    static func delete(id: String, stateDir: URL) -> DeleteResult {
        var result = DeleteResult()
        let transcript = sessionsDir(stateDir: stateDir)
            .appendingPathComponent(id + ".json")
        if (try? FileManager.default.removeItem(at: transcript)) != nil {
            result.transcriptRemoved = true
        }

        let index = indexURL(stateDir: stateDir)
        guard let data = try? Data(contentsOf: index),
              let existing = try? JSONDecoder().decode([SessionIndexEntry].self,
                                                       from: data) else {
            return result
        }
        let remaining = existing.filter { $0.id != id }
        result.entriesRemoved = existing.count - remaining.count
        guard result.entriesRemoved > 0 else { return result }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let out = try? encoder.encode(remaining) {
            try? out.write(to: index, options: .atomic)
        }
        return result
    }

    /// True when an index entry is a legacy blank "New Chat" placeholder: the
    /// default title and an empty stored transcript (or no transcript file at
    /// all). Earlier builds wrote one of these every time New chat was pressed
    /// or a window opened, which filled the chat list with identical rows.
    static func isBlankPlaceholder(_ entry: SessionIndexEntry,
                                   stateDir: URL) -> Bool {
        guard entry.title == "New Chat", entry.titleGenerated != true else {
            return false
        }
        let url = sessionsDir(stateDir: stateDir)
            .appendingPathComponent(entry.id + ".json")
        guard let data = try? Data(contentsOf: url) else { return true }
        guard let stored = try? JSONDecoder().decode(StoredSession.self, from: data)
        else { return false }
        return stored.messages.isEmpty
    }

    /// Remove legacy blank "New Chat" placeholders from the index and delete
    /// their empty transcript files. Must run on the session I/O queue so it
    /// cannot race a concurrent session save. Returns how many were removed.
    @discardableResult
    static func pruneBlankPlaceholders(stateDir: URL) -> Int {
        let index = indexURL(stateDir: stateDir)
        guard let data = try? Data(contentsOf: index),
              let existing = try? JSONDecoder().decode([SessionIndexEntry].self,
                                                       from: data) else { return 0 }
        let victims = existing.filter { isBlankPlaceholder($0, stateDir: stateDir) }
        guard !victims.isEmpty else { return 0 }
        let ids = Set(victims.map(\.id))
        let remaining = existing.filter { !ids.contains($0.id) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let out = try? encoder.encode(remaining) else { return 0 }
        do {
            try out.write(to: index, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: index.path)
        } catch {
            return 0
        }
        let sessions = sessionsDir(stateDir: stateDir)
        for id in ids {
            try? FileManager.default.removeItem(
                at: sessions.appendingPathComponent(id + ".json"))
        }
        return ids.count
    }

    struct RenameResult: Equatable {
        var transcriptRenamed = false
        var entriesRenamed = 0
    }

    /// Give one session a user-chosen title: updates its transcript and its
    /// index entry, marking the title as generated so the background naming
    /// scan never replaces it. Other sessions are untouched; a missing or
    /// corrupt transcript leaves the file alone instead of losing history.
    @discardableResult
    static func rename(id: String, title: String, stateDir: URL) -> RenameResult {
        var result = RenameResult()
        let transcript = sessionsDir(stateDir: stateDir)
            .appendingPathComponent(id + ".json")
        if let data = try? Data(contentsOf: transcript),
           var stored = try? JSONDecoder().decode(StoredSession.self, from: data) {
            stored.title = title
            stored.titleGenerated = true
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let out = try? encoder.encode(stored) {
                try? out.write(to: transcript, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                       ofItemAtPath: transcript.path)
                result.transcriptRenamed = true
            }
        }

        let index = indexURL(stateDir: stateDir)
        if let data = try? Data(contentsOf: index),
           var entries = try? JSONDecoder().decode([SessionIndexEntry].self,
                                                   from: data) {
            var changed = false
            for i in entries.indices where entries[i].id == id {
                entries[i].title = title
                entries[i].titleGenerated = true
                changed = true
                result.entriesRenamed += 1
            }
            if changed {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                if let out = try? encoder.encode(entries) {
                    try? out.write(to: index, options: .atomic)
                }
            }
        }
        return result
    }
}
