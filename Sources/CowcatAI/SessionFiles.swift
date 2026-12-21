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
}
