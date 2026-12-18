import Foundation

/// Machine-local device policy shared by every cowcat.ai instance on this Mac:
/// devices hidden from workspace discovery, plus paired LAN peers. Stored as
/// snake_case JSON at `~/Library/Application Support/cowcat.ai/device-policy.json`
/// with owner-only (0600) permissions. Nothing about any deployment is hardcoded;
/// all policy content comes from this file and the GUI that edits it.

/// One hidden-device rule. Empty fields never match, so a half-filled entry
/// only applies to the field it populates.
struct DeviceExclusion: Codable, Equatable, Hashable {
    var identifier: String   // exact match against an LM Link deviceIdentifier
    var namePattern: String  // case-insensitive substring of a device name
}

enum PeerTransport: String, Codable, Equatable, Hashable {
    case lan                 // direct TCP on the local network (Milestone 1)
}

enum PeerSecurity: String, Codable, Equatable, Hashable {
    case signed              // Ed25519-signed requests with timestamp + nonce
    case unsecured           // explicit user opt-in; private LAN only, always labeled
}

struct PeerConnection: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var name: String
    var host: String
    var port: Int
    var transport: PeerTransport
    var security: PeerSecurity
    var publicKey: String?   // base64 Ed25519 public key (nil when unsecured)
    var fingerprint: String? // short human-checkable digest of the public key
    var trusted: Bool
    var revokedAt: Date?     // set on revocation; record is kept for audit/re-pair
}

struct DevicePolicy: Codable, Equatable {
    static let currentVersion = 1

    var version: Int
    var excludedDevices: [DeviceExclusion]
    var peers: [PeerConnection]

    init(version: Int = DevicePolicy.currentVersion,
         excludedDevices: [DeviceExclusion] = [],
         peers: [PeerConnection] = []) {
        self.version = version
        self.excludedDevices = excludedDevices
        self.peers = peers
    }

    static var empty: DevicePolicy { DevicePolicy() }
}

enum DevicePolicyStore {
    /// Shared policy file location. All cowcat.ai instances on the machine
    /// read and write this same path.
    static var defaultPath: URL {
        let target = CowcatAIPaths.devicePolicyURL
        if !FileManager.default.fileExists(atPath: target.path) {
            // One-time move from any pre-relocate Application Support location so
            // exclusions and paired peers survive the move into ~/.cowcat.ai.
            let support = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            for old in ["BionicMetal", "cowcat.ai"].map({ support.appendingPathComponent($0) }) {
                let oldFile = old.appendingPathComponent("device-policy.json")
                guard FileManager.default.fileExists(atPath: oldFile.path) else { continue }
                try? FileManager.default.createDirectory(
                    at: CowcatAIPaths.secureRoot, withIntermediateDirectories: true)
                try? FileManager.default.moveItem(at: oldFile, to: target)
                break
            }
        }
        return target
    }

    // MARK: - JSON plumbing (snake_case keys, ISO8601 dates with fractions)

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(iso8601.string(from: date))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = Self.iso8601.date(from: text) else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "invalid ISO8601 date: \(text)")
            }
            return date
        }
        return decoder
    }

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // MARK: - Load / save

    /// Loads the policy. A missing file yields an empty policy; a corrupt file
    /// is quarantined to a `<name>.corrupt-<timestamp>` sibling and an empty
    /// policy is returned, so one bad write never bricks workspace discovery.
    static func load(from url: URL) -> DevicePolicy {
        guard let data = try? Data(contentsOf: url) else { return .empty }
        if let policy = try? makeDecoder().decode(DevicePolicy.self, from: data),
           policy.version == DevicePolicy.currentVersion {
            return policy
        }
        quarantine(url)
        return .empty
    }

    /// Atomically persists the policy with owner-only permissions.
    static func save(_ policy: DevicePolicy, to url: URL) throws {
        let data = try makeEncoder().encode(policy)
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "cowcat.ai", code: 97, userInfo: [
                NSLocalizedDescriptionKey: "device policy did not encode as UTF-8"])
        }
        try secureWrite(text, to: url)
    }

    private static func quarantine(_ url: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        let base = url.deletingPathExtension().lastPathComponent
        let dest = url.deletingLastPathComponent()
            .appendingPathComponent("\(base).corrupt-\(stamp)")
        try? FileManager.default.moveItem(at: url, to: dest)
    }

    // MARK: - Exclusion matching

    /// True when a device matches any exclusion rule: exact identifier match or
    /// case-insensitive substring name-pattern match. Empty fields never match.
    static func isExcluded(name: String?, identifier: String?, in policy: DevicePolicy) -> Bool {
        let loweredName = name?.lowercased() ?? ""
        for exclusion in policy.excludedDevices {
            if !exclusion.identifier.isEmpty,
               let identifier, identifier == exclusion.identifier {
                return true
            }
            if !exclusion.namePattern.isEmpty, !loweredName.isEmpty,
               loweredName.contains(exclusion.namePattern.lowercased()) {
                return true
            }
        }
        return false
    }

    // MARK: - Peer convenience

    static func peer(id: String, in policy: DevicePolicy) -> PeerConnection? {
        policy.peers.first { $0.id == id }
    }

    /// Inserts or replaces a peer record by id, preserving all other records.
    static func upsertPeer(_ peer: PeerConnection, to url: URL) throws {
        var policy = load(from: url)
        if let index = policy.peers.firstIndex(where: { $0.id == peer.id }) {
            policy.peers[index] = peer
        } else {
            policy.peers.append(peer)
        }
        try save(policy, to: url)
    }

    /// Marks a peer revoked (trusted=false) while preserving the record for
    /// audit and re-pairing.
    static func revokePeer(id: String, at date: Date, to url: URL) throws {
        var policy = load(from: url)
        guard let index = policy.peers.firstIndex(where: { $0.id == id }) else { return }
        policy.peers[index].revokedAt = date
        policy.peers[index].trusted = false
        try save(policy, to: url)
    }
}