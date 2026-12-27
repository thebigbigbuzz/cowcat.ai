import Foundation

enum WorkspaceKind: String, Codable {
    case local        // LM Studio server on this machine
    case remoteHTTP   // user-provided LM Studio server URL (LAN / VPN / tunnel)
    case linkDevice   // LM Link peer; its models are bridged through the local server
    case ssh          // remote LmStudio machine files/shell over SSH
}

struct Workspace: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var kind: WorkspaceKind
    var baseURL: String          // "" for linkDevice
    var deviceIdentifier: String?
    var loadedModels: [String]
    var online: Bool?            // set by probing (remoteHTTP)
    var modelCount: Int?
    var sshUser: String? = nil
    var sshHost: String? = nil
    var sshPort: Int? = nil
    var sshIdentity: String? = nil
    var sshRoot: String? = nil

    var isLocal: Bool { kind == .local }

    /// One glyph per machine kind, so the app bar, the workspace menu and
    /// Settings cannot disagree about what a workspace is.
    var systemImage: String {
        switch kind {
        case .local: return "desktopcomputer"
        case .linkDevice: return "link"
        case .remoteHTTP: return "network"
        case .ssh: return "server.rack"
        }
    }

    var sshConfig: SSHConfig? {
        guard kind == .ssh,
              let user = sshUser, !user.isEmpty,
              let host = sshHost, !host.isEmpty else { return nil }
        return SSHConfig(user: user, host: host, port: sshPort ?? 22,
                         identity: sshIdentity ?? "", root: sshRoot ?? "~")
    }

    /// One-line state shown next to the name in the workspace menu, so the
    /// dropdown says who is reachable without opening Settings.
    var menuDetail: String {
        switch kind {
        case .local:
            return "LM Studio"
        case .linkDevice:
            guard !loadedModels.isEmpty else { return "connected" }
            return loadedModels.count == 1 ? "1 loaded" : "\(loadedModels.count) loaded"
        case .remoteHTTP:
            switch online {
            case true?: return modelCount.map { "online - \($0) models" } ?? "online"
            case false?: return "offline"
            case nil: return ""
            }
        case .ssh:
            return sshHost ?? ""
        }
    }

    var subtitle: String {
        switch kind {
        case .local: return "local server"
        case .linkDevice:
            let models = loadedModels.isEmpty ? "connected" : "connected - \(loadedModels.count) loaded"
            return "LM Link - " + models
        case .remoteHTTP:
            if let online {
                return online ? "remote - online\(modelCount.map { " - \($0) models" } ?? "")"
                              : "remote - offline"
            }
            return "remote - not checked"
        case .ssh:
            if let cfg = sshConfig { return "ssh \(cfg.user)@\(cfg.host):\(cfg.root)" }
            return "ssh - not configured"
        }
    }
}

enum WorkspaceStore {
    static let customKey = "CowcatAICustomWorkspaces"
    static let activeKey = "CowcatAIActiveWorkspace"
    static let legacyCustomKey = "CowcatAICustomWorkspaces"
    static let legacyActiveKey = "CowcatAIActiveWorkspace"
    static let cachedLinksKey = "CowcatAICachedLinkWorkspaces"

    /// Machine-local device policy (hidden devices + paired peers). All
    /// cowcat.ai instances on this Mac share the same file; tests may point
    /// this at a temporary path. Nothing about any deployment is hardcoded.
    static var devicePolicyURL: URL = DevicePolicyStore.defaultPath

    static func currentPolicy() -> DevicePolicy {
        DevicePolicyStore.load(from: devicePolicyURL)
    }

    static func isExcluded(deviceName: String?, identifier: String?) -> Bool {
        DevicePolicyStore.isExcluded(name: deviceName, identifier: identifier,
                                     in: currentPolicy())
    }

    // MARK: - Local / persistence

    static func localWorkspace() -> Workspace {
        Workspace(id: "local", name: "This Mac", kind: .local,
                  baseURL: AppSettings.serverURLString(), deviceIdentifier: nil,
                  loadedModels: [], online: true, modelCount: nil)
    }

    static func customWorkspaces() -> [Workspace] {
        // A stale, wrong-typed value must not hide the list or break any future
        // save; clear it and carry on.
        if UserDefaults.standard.object(forKey: customKey) != nil,
           UserDefaults.standard.data(forKey: customKey) == nil {
            UserDefaults.standard.removeObject(forKey: customKey)
        }
        var data = UserDefaults.standard.data(forKey: customKey)
        if data == nil, let legacy = UserDefaults.standard.data(forKey: legacyCustomKey) {
            data = legacy
            UserDefaults.standard.set(legacy, forKey: customKey)  // one-time migration
        }
        guard let data,
              let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        // Lenient decode: one corrupt entry must not hide every other workspace.
        var result: [Workspace] = []
        for item in raw {
            guard let itemData = try? JSONSerialization.data(withJSONObject: item),
                  let entry = try? JSONDecoder().decode(Workspace.self, from: itemData) else {
                continue
            }
            if entry.kind == .remoteHTTP, chatBase(for: entry.baseURL) == nil {
                continue   // drop tampered/invalid endpoints
            }
            if entry.kind == .ssh, entry.sshConfig == nil {
                continue
            }
            result.append(entry)
        }
        return result
    }

    /// Last discovered LM Link devices, persisted so they stay visible even
    /// when `lms link status` is briefly unavailable.
    static func cachedLinkWorkspaces() -> [Workspace] {
        guard let data = UserDefaults.standard.data(forKey: cachedLinksKey),
              let ws = try? JSONDecoder().decode([Workspace].self, from: data) else {
            return []
        }
        return ws.filter {
            $0.kind == .linkDevice
                && !isExcluded(deviceName: $0.name, identifier: $0.deviceIdentifier)
        }
    }

    static func saveCachedLinkWorkspaces(_ ws: [Workspace]) {
        let links = ws.filter { $0.kind == .linkDevice }
        if let data = try? JSONEncoder().encode(links) {
            UserDefaults.standard.set(data, forKey: cachedLinksKey)
        }
    }

    static func saveCustom(_ ws: [Workspace]) {
        if let data = try? JSONEncoder().encode(ws) {
            UserDefaults.standard.set(data, forKey: customKey)
        }
    }

    static func activeID() -> String {
        if let current = UserDefaults.standard.string(forKey: activeKey),
           !current.isEmpty {
            return current
        }
        if let legacy = UserDefaults.standard.string(forKey: legacyActiveKey),
           !legacy.isEmpty {
            UserDefaults.standard.set(legacy, forKey: activeKey)
            return legacy
        }
        return "local"
    }

    static func setActiveID(_ id: String) {
        UserDefaults.standard.set(id, forKey: activeKey)
    }

    // MARK: - URL helpers

    /// Normalizes an HTTP base URL to end with `/v1`.
    static func chatBase(for raw: String) -> String? {
        var b = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !b.isEmpty, let url = URL(string: b),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil,
              url.user == nil, url.password == nil else { return nil }  // no embedded creds
        while b.hasSuffix("/") { b.removeLast() }   // collapse all trailing slashes
        if !b.hasSuffix("/v1") { b += "/v1" }
        return b
    }

    static func modelsURL(for base: String) -> URL? {
        guard let chatBase = chatBase(for: base) else { return nil }
        return URL(string: chatBase + "/models")
    }

    // MARK: - LM Link discovery

    /// Single source of truth for a link workspace's stable id.
    static func linkWorkspaceID(_ deviceIdentifier: String) -> String {
        "link-" + String(deviceIdentifier.prefix(12))
    }

    static func workspaces(fromLinkStatusJSON data: Data) -> [Workspace] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peers = obj["peers"] as? [[String: Any]] else { return [] }
        return peers.compactMap { peer in
            guard (peer["status"] as? String) == "connected",
                  let name = peer["deviceName"] as? String,
                  let ident = peer["deviceIdentifier"] as? String else { return nil }
            // Device exclusions are user/deployment configuration, not code.
            if isExcluded(deviceName: name, identifier: ident) { return nil }
            return Workspace(
                id: linkWorkspaceID(ident),
                name: name, kind: .linkDevice, baseURL: "",
                deviceIdentifier: ident,
                loadedModels: peer["loadedModels"] as? [String] ?? [],
                online: true, modelCount: nil)
        }
    }

    /// Async discovery through the shared process runner: pipes are drained
    /// while the CLI runs, and the timeout is generous enough for a cold
    /// `lms` start. The previous implementation busy-waited 3 s and then
    /// terminated the process before reading its output, which made LM Link
    /// devices vanish whenever the CLI was slow.
    static func discoverLinkDevices(
        executableURL: URL? = LMSExecutable.locate()
    ) async -> [Workspace] {
        guard let executableURL else { return [] }
        let runner = LMSProcessRunner(executableURL: executableURL)
        guard let result = try? await runner.run(.linkStatus, timeout: 12),
              result.terminationStatus == 0 else { return [] }
        return workspaces(fromLinkStatusJSON: result.stdout)
    }

    // MARK: - Probing

    /// Async reachability probe for a remote LM Studio endpoint. Pass
    /// `bearerToken` for keyed servers (llama-swap) resolved via the dispatcher.
    static func probe(base: String,
                      bearerToken: String? = nil) async -> (online: Bool, models: Int) {
        guard let url = modelsURL(for: base) else { return (false, 0) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        if let bearerToken {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, resp) = try await ProviderHTTP.session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                return (false, 0)
            }
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let count = (obj?["data"] as? [[String: Any]])?.count ?? 0
            return (true, count)
        } catch {
            return (false, 0)
        }
    }
}
