import Darwin
import Foundation

/// One reachable OpenAI-compatible model server found by discovery.
struct LANEndpoint: Sendable, Equatable, Identifiable {
    let baseURL: String
    let host: String
    let port: Int
    let modelIDs: [String]
    /// Key source label when the probe authenticated (e.g.
    /// `llamaswap_keys.jaspurr`). nil for unauthenticated probes.
    var keySource: String? = nil

    var id: String { ModelEndpointDiscovery.normalizedKey(baseURL) }
}

/// Probes well-known OpenAI-compatible model servers on this Mac and the
/// private LAN. A 200 from `GET /v1/models` with at least one model id is the
/// only validity criterion; the standard port list just shortens the search.
enum ModelEndpointDiscovery {
    /// Default ports of the common OpenAI-compatible servers:
    /// LM Studio, Ollama, llama.cpp/LocalAI, vLLM,
    /// text-generation-webui, KoboldCpp, Jan.
    static let standardPorts: [Int] = [1234, 11434, 8080, 8000, 5000, 5001, 1337]

    static func kindLabel(port: Int) -> String {
        switch port {
        case 1234: return "LM Studio"
        case 11434: return "Ollama"
        case 8080: return "llama.cpp"
        case 8000: return "vLLM"
        case 5000: return "text-generation-webui"
        case 5001: return "KoboldCpp"
        case 1337: return "Jan"
        default: return "OpenAI-compatible"
        }
    }

    /// Comparison key for de-duplication: scheme and host lowercased, trailing
    /// slashes removed, path preserved.
    static func normalizedKey(_ baseURL: String) -> String {
        var text = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard let parts = URLComponents(string: text),
              let scheme = parts.scheme, let host = parts.host else {
            return text.lowercased()
        }
        var result = scheme.lowercased() + "://" + host.lowercased()
        if let port = parts.port { result += ":\(port)" }
        result += parts.path
        return result
    }

    static func dedupe(_ endpoints: [LANEndpoint]) -> [LANEndpoint] {
        var seen = Set<String>()
        return endpoints.filter { seen.insert(normalizedKey($0.baseURL)).inserted }
    }

    static func isScanEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        (environment["COWCAT_AI_DISABLE_LAN_SCAN"]
            ?? environment["BIONIC_METAL_DISABLE_LAN_SCAN"]) != "1"
    }

    /// Every private IPv4 /24 the machine is attached to.
    static func privateSubnets() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var subnets = Set<String>()
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let item = pointer {
            defer { pointer = item.pointee.ifa_next }
            guard let address = item.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addr = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr
            }
            guard inet_ntop(AF_INET, &addr, &ip, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let value = String(cString: ip)
            let parts = value.split(separator: ".")
            guard parts.count == 4 else { continue }
            let second = Int(parts[1]) ?? -1
            let isPrivate = parts[0] == "10"
                || (parts[0] == "192" && second == 168)
                || (parts[0] == "172" && (16...31).contains(second))
            if isPrivate {
                subnets.insert("\(parts[0]).\(parts[1]).\(parts[2])")
            }
        }
        return subnets.sorted()
    }

    /// Optional authenticated fallback used when an unauthenticated probe
    /// receives 401/403. Returning a LANEndpoint marks the server as keyed.
    typealias KeyedProbe = @Sendable (_ host: String, _ port: Int) async -> LANEndpoint?

    static func scan(ports: [Int] = standardPorts,
                     includeLocalhost: Bool = true,
                     keyedProbe: KeyedProbe? = nil) async -> [LANEndpoint] {
        guard isScanEnabled(), !ports.isEmpty else { return [] }
        var hosts: [String] = []
        if includeLocalhost { hosts.append("127.0.0.1") }
        hosts += scanHosts()
        guard !hosts.isEmpty else { return [] }
        var pairs: [(host: String, port: Int)] = []
        pairs.reserveCapacity(hosts.count * ports.count)
        for host in hosts {
            for port in ports { pairs.append((host, port)) }
        }
        var config = URLSessionConfiguration.lmstudioSecure()
        config.timeoutIntervalForRequest = 0.8
        config.timeoutIntervalForResource = 0.8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var found: [LANEndpoint] = []
        let chunkSize = 48
        var offset = 0
        while offset < pairs.count {
            if Task.isCancelled { break }
            let chunk = Array(pairs[offset..<min(offset + chunkSize, pairs.count)])
            offset += chunk.count
            let results = await withTaskGroup(of: LANEndpoint?.self) { group in
                for pair in chunk {
                    group.addTask {
                        await probe(host: pair.host, port: pair.port, session: session,
                                    keyedProbe: keyedProbe)
                    }
                }
                var values: [LANEndpoint] = []
                for await value in group {
                    if let value { values.append(value) }
                }
                return values
            }
            found.append(contentsOf: results)
        }
        return dedupe(found).sorted { $0.baseURL < $1.baseURL }
    }

    /// Expands every private IPv4 interface using its actual netmask. Very large
    /// networks are bounded to the local /24 to avoid an unbounded sweep.
    static func scanHosts() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var result = Set<String>()
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let item = pointer {
            defer { pointer = item.pointee.ifa_next }
            guard let address = item.pointee.ifa_addr,
                  let netmask = item.pointee.ifa_netmask,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard mask != 0, mask != UInt32.max else { continue }
            guard Self.isPrivate(ip) else { continue }
            var network = ip & mask
            var broadcast = network | ~mask
            var count = Int(broadcast - network - 1)
            if count > 4_096 {
                network = ip & 0xffffff00
                broadcast = network | 0x000000ff
                count = Int(broadcast - network - 1)
            }
            guard count > 0 else { continue }
            for value in (network + 1)...(broadcast - 1) {
                guard value != ip else { continue }
                if let text = Self.string(value) { result.insert(text) }
            }
        }
        return result.sorted()
    }

    private static func isPrivate(_ value: UInt32) -> Bool {
        let a = (value >> 24) & 0xff
        let b = (value >> 16) & 0xff
        return a == 10 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31)
    }

    private static func string(_ value: UInt32) -> String? {
        var address = in_addr(s_addr: value.bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer,
                        socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buffer)
    }

    private static func probe(host: String, port: Int,
                              session: URLSession,
                              keyedProbe: KeyedProbe?) async -> LANEndpoint? {
        guard let url = URL(string: "http://\(host):\(port)/v1/models") else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { return nil }
            // A 401/403 means the server exists but requires a key. Let the
            // dispatcher retry with the configured Bearer token when one is
            // known for this origin.
            if http.statusCode == 401 || http.statusCode == 403 {
                if let keyedProbe { return await keyedProbe(host, port) }
                return nil
            }
            guard http.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["data"] as? [[String: Any]] else { return nil }
            let ids = rows.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
            guard !ids.isEmpty else { return nil }
            return LANEndpoint(baseURL: "http://\(host):\(port)/v1",
                               host: host, port: port, modelIDs: ids)
        } catch {
            return nil
        }
    }

    /// Authenticated probe delegated to the dispatcher so the app does not
    /// read stored keys on the scan path. The dispatcher attaches the key and
    /// reports only the key source label.
    static func keyedProbe(host: String, port: Int,
                           router: RouterClient) async -> LANEndpoint? {
        guard (1...65_535).contains(port) else { return nil }
        let base = "http://\(host):\(port)/v1"
        guard let probe = try? await router.probeEndpoint(base),
              probe.kind == "ok", !probe.models.isEmpty else { return nil }
        return LANEndpoint(baseURL: base, host: host, port: port,
                           modelIDs: probe.models, keySource: probe.keySource)
    }
}
