import Foundation

/// Conversation-side dedup record for dispatcher handoff delivery: the ids
/// already durably inserted into one conversation. It survives app restarts,
/// is bounded to the last `maxEntries` per controller, and lives beside the
/// dispatcher's other app-support state (written 0600 via atomic rename).
///
/// This is what makes delivery exactly-once *durable*: claim/ack in the core
/// plus this record means a crash between insertion and acknowledgement
/// re-delivers nothing — the next round sees the id here and only closes the
/// loop in the core (claim -> ack) without inserting again.
enum DispatcherDeliveryLog {
    static let maxEntries = 200

    static func defaultDirectory() -> URL {
        CowcatAIPaths.deliveryLogDirectory
    }

    /// Identities contain one "/"; the file name flattens it so each controller
    /// gets exactly one safe path.
    static func fileURL(identity: String, directory: URL? = nil) -> URL {
        (directory ?? defaultDirectory())
            .appendingPathComponent(RouterController.sanitize(identity) + ".json")
    }

    static func deliveredIds(identity: String, directory: URL? = nil) -> Set<String> {
        Set(readEntries(identity: identity, directory: directory).compactMap {
            $0["handoff_id"] as? String
        })
    }

    /// Serialises the read-modify-write so two completions cannot drop an entry.
    private static let lock = NSLock()

    @discardableResult
    static func record(identity: String, handoffId: String, generation: Int = 1,
                       directory: URL? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var entries = readEntries(identity: identity, directory: directory)
        entries.append(["handoff_id": handoffId, "generation": generation,
                        "ts": ISO8601DateFormatter().string(from: Date())])
        if entries.count > maxEntries {
            entries = Array(entries.suffix(maxEntries))
        }
        return writeEntries(entries, to: fileURL(identity: identity, directory: directory))
    }

    private static func readEntries(identity: String, directory: URL?) -> [[String: Any]] {
        let url = fileURL(identity: identity, directory: directory)
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = obj["delivered"] as? [[String: Any]] else { return [] }
        return entries
    }

    private static func writeEntries(_ entries: [[String: Any]], to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: ["delivered": entries])
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }
}
