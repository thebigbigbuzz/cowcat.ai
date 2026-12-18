import Foundation

/// HTTPS milestone M1: resolves default URL schemes for user-entered endpoints
/// and classifies hosts by network position. Public hosts resolve to https;
/// loopback, private ranges, and .local names stay on http.
enum EndpointSchemeResolver {
    enum HostClass: Equatable { case loopback, privateNetwork, localDomain, publicInternet }

    struct Resolution: Equatable {
        let scheme: String
        let host: String
        let hostClass: HostClass
    }

    /// Accepts a bare host, host:port, bracketed IPv6, or a full URL. Pure function.
    static func resolve(_ input: String) -> Resolution {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let sep = text.range(of: "://") {
            text = String(text[text.index(after: sep.upperBound)...])
        }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }

        var host = text
        if host.hasPrefix("[") {
            if let close = host.firstIndex(of: "]") {
                host = String(host[host.index(after: host.startIndex)..<close])
            }
        } else if let colon = host.lastIndex(of: ":") {
            let portPart = host[host.index(after: colon)...]
            if !portPart.isEmpty && portPart.allSatisfy(\.isNumber) {
                host = String(host[..<colon])
            }
        }

        let cls = classify(host: host)
        return Resolution(scheme: cls == .publicInternet ? "https" : "http",
                          host: host,
                          hostClass: cls)
    }

    static func classify(host: String) -> HostClass {
        if host == "localhost" || host == "::1" || host.hasPrefix("127.") { return .loopback }
        if isLocalDomain(host) { return .localDomain }
        if isPrivateIPv4(host) || isPrivateIPv6(host) { return .privateNetwork }
        return .publicInternet
    }

    /// Names that can only resolve on a private network. `.local` is mDNS;
    /// `.lan`, `.home`, `.home.arpa` and `.localdomain` are the names people
    /// actually give LAN machines, and `.internal` is ICANN-reserved for
    /// private use. Defaulting these to https meant a typed `studio.lan:1234`
    /// became an https URL that no LM Studio server serves, so the LAN import
    /// failed before it started.
    private static func isLocalDomain(_ host: String) -> Bool {
        let suffixes = [".local", ".lan", ".home", ".home.arpa",
                        ".localdomain", ".internal"]
        return suffixes.contains { host.hasSuffix($0) }
    }

    private static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap({ Int($0) })
        guard octets.count == 4, octets.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        // RFC1918 (10/8, 172.16/12, 192.168/16) plus link-local 169.254/16.
        if octets[0] == 10 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 169 && octets[1] == 254 { return true }
        return false
    }

    private static func isPrivateIPv6(_ host: String) -> Bool {
        guard let first = host.split(separator: ":").first,
              let hextet = Int(first, radix: 16) else { return false }
        // Unique-local fd00::/8 and link-local fe80::/10.
        return (hextet & 0xfe00) == 0xfd00 || (hextet & 0xffc0) == 0xfe80
    }
}

extension URLSessionConfiguration {
    /// Ephemeral configuration with a TLS 1.2 floor for outbound HTTPS work.
    static func lmstudioSecure() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        return config
    }
}

/// HTTPS milestone M2: normalizes user-entered endpoint input. Inputs without
/// a scheme get one resolved by EndpointSchemeResolver (https for public hosts,
/// http for loopback/private/.local) before validation.
enum EndpointInput {
    static func normalizedBase(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://")
            ? trimmed
            : EndpointSchemeResolver.resolve(trimmed).scheme + "://" + trimmed
        return WorkspaceStore.chatBase(for: candidate)
    }
}

/// HTTPS milestone M2: turns transport failures on plaintext public endpoints
/// into actionable messages instead of generic offline states.
enum TransportHint {
    // cannotFindHost, couldNotConnectToHost, networkConnectionLost,
    // appTransportSecurityRequiresSecureConnection.
    private static let transportCodes: Set<Int> = [-1003, -1004, -1005, -1022]

    static func annotate(_ error: Error, baseURL: String?) -> String {
        let message = error.localizedDescription
        guard let base = baseURL?.lowercased(), let host = URL(string: base)?.host else {
            return message
        }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain, transportCodes.contains(ns.code) else {
            return message
        }
        // Loopback/LAN: the usual cause is the LM Studio server not running -
        // linked-device models are bridged through it.
        let hostClass = EndpointSchemeResolver.classify(host: host)
        if hostClass == .loopback || hostClass == .privateNetwork
            || hostClass == .localDomain {
            return message + " - is the LM Studio server running? (lms server start)"
        }
        guard base.hasPrefix("http://"),
              EndpointSchemeResolver.classify(host: host) == .publicInternet else {
            return message
        }
        return message + " - endpoint uses http; try https://\(host)"
    }
}