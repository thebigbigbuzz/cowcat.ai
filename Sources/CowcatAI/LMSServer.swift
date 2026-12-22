import Combine
import Darwin
import Foundation

// MARK: - Model source identity

enum ModelOrigin: Equatable, Hashable {
    case local
    case lmLink(deviceName: String)
    /// A model served by a LAN-only server the dispatcher knows about
    /// (llama-swap). Routed through the dispatcher's openai-call.
    case lanServer(name: String)
    case remoteEndpoint(name: String)
    case unknown

    var label: String {
        switch self {
        // Vocabulary after review: ownership, never transport. "Remote" is
        // gone — a private host is LAN, a public one is an Endpoint.
        case .local: return "This Mac"
        case .lmLink(let name): return "LAN: \(name)"
        case .lanServer(let name): return "LAN: \(name)"
        case .remoteEndpoint(let name):
            return ModelTaxonomy.isPrivateHost(name) ? "LAN: \(name)"
                                                     : "Endpoint: \(name)"
        case .unknown: return "LM Studio"
        }
    }

    var isLocal: Bool { self == .local }
    var canManageLocally: Bool { isLocal }
    var isLink: Bool {
        if case .lmLink = self { return true }
        return false
    }
    /// Load/unload can reach linked devices through the lms CLI (load resolves
    /// via the preferred device, unload by identifier). Plain remote endpoints
    /// can only serve inference.
    var canManage: Bool {
        switch self {
        case .local, .unknown, .lmLink: return true
        case .lanServer, .remoteEndpoint: return false
        }
    }
}

// MARK: - lms JSON

struct LMSServerStatus: Decodable, Equatable {
    var running: Bool
    let port: Int?

    static func parse(_ data: Data) -> LMSServerStatus? {
        try? JSONDecoder().decode(LMSServerStatus.self, from: data)
    }

    /// The lms CLI and the HTTP API can disagree - for example when the
    /// LM Studio app itself serves :1234 and no CLI-managed server process
    /// exists. Chat works whenever the HTTP API answers, so a reachable
    /// /v1/models overrides a stale `running:false`.
    func reachableOverride(_ httpReachable: Bool) -> LMSServerStatus {
        guard !running, httpReachable else { return self }
        return LMSServerStatus(running: true, port: port)
    }
}

struct LMSLinkStatus: Decodable {
    struct Peer: Decodable {
        let deviceIdentifier: String
        let deviceName: String
        let status: String?
        let loadedModels: [String]?
    }

    let deviceIdentifier: String?
    let deviceName: String?
    let preferredDeviceIdentifier: String?
    let peers: [Peer]

    static func parse(_ data: Data) -> LMSLinkStatus? {
        try? JSONDecoder().decode(LMSLinkStatus.self, from: data)
    }

    private enum CodingKeys: String, CodingKey {
        case deviceIdentifier, deviceName, preferredDeviceIdentifier, peers
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceIdentifier = try values.decodeIfPresent(String.self, forKey: .deviceIdentifier)
        deviceName = try values.decodeIfPresent(String.self, forKey: .deviceName)
        preferredDeviceIdentifier = try values.decodeIfPresent(
            String.self, forKey: .preferredDeviceIdentifier)
        peers = try values.decodeIfPresent([Peer].self, forKey: .peers) ?? []
    }
}

struct LMSModelInfo: Decodable, Identifiable, Equatable {
    let type: String?
    let modelKey: String
    let displayName: String?
    let publisher: String?
    let format: String?
    let sizeBytes: Int64?
    let paramsString: String?
    let maxContextLength: Int?
    let deviceIdentifier: String?
    let trainedForToolUse: Bool?
    let vision: Bool?

    var id: String { modelKey + "|" + (deviceIdentifier ?? "local") }
    var title: String { displayName ?? modelKey }

    static func parseList(_ data: Data) -> [LMSModelInfo]? {
        try? JSONDecoder().decode([LMSModelInfo].self, from: data)
    }
}

struct LMSRunningModel: Decodable, Identifiable, Equatable {
    let identifier: String
    let modelKey: String?
    let displayName: String?
    let status: String?
    let contextLength: Int?
    let maxContextLength: Int?
    let queued: Int?
    let parallel: Int?
    let deviceIdentifier: String?
    /// Weight footprint of the load, as `lms ps` reports it. On Apple silicon
    /// this is unified memory, so it is both the RAM and the VRAM the model
    /// occupies; on a linked device it is that peer's memory.
    let sizeBytes: Int64?

    var id: String { identifier }
    var title: String { displayName ?? modelKey ?? identifier }

    static func parseList(_ data: Data) -> [LMSRunningModel]? {
        try? JSONDecoder().decode([LMSRunningModel].self, from: data)
    }
}

struct LMSModelSources {
    let localDeviceIdentifier: String?
    let deviceNames: [String: String]
    /// Currently loaded model keys per LM Link peer, from `lms link status`.
    /// This is what makes per-device workspaces possible: a linked device
    /// exposes exactly the models loaded on it.
    let loadedModelsByDevice: [String: [String]]

    init(link: LMSLinkStatus?) {
        localDeviceIdentifier = link?.deviceIdentifier
        var names: [String: String] = [:]
        var loaded: [String: [String]] = [:]
        for peer in link?.peers ?? [] {
            names[peer.deviceIdentifier] = peer.deviceName
            loaded[peer.deviceIdentifier] = peer.loadedModels ?? []
        }
        deviceNames = names
        loadedModelsByDevice = loaded
    }

    init(localDeviceIdentifier: String?, deviceNames: [String: String]) {
        self.localDeviceIdentifier = localDeviceIdentifier
        self.deviceNames = deviceNames
        self.loadedModelsByDevice = [:]
    }

    func origin(forDeviceIdentifier identifier: String?) -> ModelOrigin {
        guard let identifier, !identifier.isEmpty else { return .local }
        if identifier == localDeviceIdentifier { return .local }
        if let name = deviceNames[identifier], !name.isEmpty {
            return .lmLink(deviceName: name)
        }
        return .unknown
    }
}

// MARK: - Executable and process execution

enum LMSExecutable {
    static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        isExecutable: (String) -> Bool = {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    ) -> URL? {
        var candidates: [String] = []
        if let configured = environment["LMS_BIN"], !configured.isEmpty {
            candidates.append(configured)
        }
        candidates.append(homeDirectory
            .appendingPathComponent(".lmstudio/bin/lms").path)
        candidates.append("/opt/homebrew/bin/lms")
        candidates.append("/usr/local/bin/lms")
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            candidates.append(String(directory) + "/lms")
        }
        guard let path = candidates.first(where: isExecutable) else { return nil }
        return URL(fileURLWithPath: path)
    }
}

struct LMSProcessResult: Equatable {
    let terminationStatus: Int32
    let stdout: Data
    let stderr: Data

    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

enum LMSProcessError: LocalizedError, Equatable {
    case executableMissing
    case launch(String)
    case timedOut(seconds: Int)
    case failed(arguments: [String], status: Int32, output: String)

    var errorDescription: String? {
        switch self {
        case .executableMissing:
            return "lms executable not found. Install LM Studio or set LMS_BIN."
        case .launch(let message):
            return "could not launch lms: \(message)"
        case .timedOut(let seconds):
            return "lms command timed out after \(seconds)s"
        case .failed(let arguments, let status, let output):
            let command = (["lms"] + arguments).joined(separator: " ")
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty
                ? "\(command) failed (exit \(status))"
                : "\(command) failed (exit \(status)): \(detail)"
        }
    }
}

struct LMSProcessRunner: Sendable {
    let executableURL: URL

    func run(_ command: LMSCommand, timeout: TimeInterval) async throws -> LMSProcessResult {
        try await run(arguments: command.arguments, timeout: timeout)
    }

    func run(arguments: [String], timeout: TimeInterval) async throws -> LMSProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                final class Box: @unchecked Sendable {
                    var stdout = Data()
                    var stderr = Data()
                }
                let box = Box()
                let readers = DispatchGroup()
                func drain(_ handle: FileHandle, into keyPath: ReferenceWritableKeyPath<Box, Data>) {
                    readers.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let cap = 1_048_576
                        while let chunk = try? handle.read(upToCount: 16 * 1024),
                              !chunk.isEmpty {
                            if box[keyPath: keyPath].count < cap {
                                box[keyPath: keyPath].append(
                                    chunk.prefix(cap - box[keyPath: keyPath].count))
                            }
                        }
                        readers.leave()
                    }
                }

                do {
                    try process.run()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                } catch {
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    continuation.resume(throwing: LMSProcessError.launch(
                        error.localizedDescription))
                    return
                }
                drain(stdoutPipe.fileHandleForReading, into: \Box.stdout)
                drain(stderrPipe.fileHandleForReading, into: \Box.stderr)

                let deadline = Date().addingTimeInterval(timeout)
                while process.isRunning, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                let didTimeOut = process.isRunning
                if didTimeOut {
                    process.terminate()
                    let killDeadline = Date().addingTimeInterval(2)
                    while process.isRunning, Date() < killDeadline {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
                process.waitUntilExit()
                if readers.wait(timeout: .now() + 2) == .timedOut {
                    // A child can inherit the pipes and outlive the CLI. Close the
                    // read ends so a detached daemon cannot stall the UI forever.
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    readers.wait()
                }

                if didTimeOut {
                    continuation.resume(throwing: LMSProcessError.timedOut(
                        seconds: max(1, Int(timeout.rounded()))))
                    return
                }
                let result = LMSProcessResult(
                    terminationStatus: process.terminationStatus,
                    stdout: box.stdout,
                    stderr: box.stderr)
                if result.terminationStatus != 0 {
                    let output = result.stderrText.isEmpty
                        ? result.stdoutText : result.stderrText
                    continuation.resume(throwing: LMSProcessError.failed(
                        arguments: arguments, status: result.terminationStatus,
                        output: output))
                    return
                }
                continuation.resume(returning: result)
            }
        }
    }
}

struct LMSInventorySnapshot {
    let models: [LMSModelInfo]
    let sources: LMSModelSources
}

enum LMSInventory {
    static func load(
        executableURL: URL? = LMSExecutable.locate()
    ) async -> LMSInventorySnapshot? {
        guard let executableURL else { return nil }
        let runner = LMSProcessRunner(executableURL: executableURL)
        do {
            let linkData = try? await runner.run(.linkStatus, timeout: 15)
            let modelsData = try await runner.run(.listModels, timeout: 30)
            guard let models = LMSModelInfo.parseList(modelsData.stdout) else {
                return nil
            }
            let link = linkData.flatMap { LMSLinkStatus.parse($0.stdout) }
            return LMSInventorySnapshot(models: models,
                                        sources: LMSModelSources(link: link))
        } catch {
            return nil
        }
    }
}

// MARK: - Available model grouping

/// Grouping for the Models window: what can run on This Mac and what each
/// LM Link device currently exposes. Pure so it can be checked offline.
enum ModelAvailability {
    struct Item: Identifiable, Equatable {
        let key: String
        let title: String
        let loaded: Bool
        let info: LMSModelInfo?
        let running: LMSRunningModel?
        var id: String { key }
    }

    struct LinkDevice: Identifiable, Equatable {
        let identifier: String
        let name: String
        let connected: Bool
        let models: [Item]
        var id: String { identifier }
    }

    /// Local models: running ones first, then the rest of the local inventory.
    static func localItems(models: [LMSModelInfo],
                           running: [LMSRunningModel],
                           sources: LMSModelSources) -> [Item] {
        let inventory = models.filter {
            sources.origin(forDeviceIdentifier: $0.deviceIdentifier) == .local
        }
        let runs = running.filter {
            sources.origin(forDeviceIdentifier: $0.deviceIdentifier) == .local
        }
        var byKey: [String: LMSModelInfo] = [:]
        for info in inventory where byKey[info.modelKey] == nil {
            byKey[info.modelKey] = info
        }
        var seen = Set<String>()
        var items: [Item] = []
        for run in runs {
            guard let key = run.modelKey, seen.insert(key).inserted else { continue }
            items.append(Item(key: key, title: run.title, loaded: true,
                              info: byKey[key], running: run))
        }
        for info in inventory where seen.insert(info.modelKey).inserted {
            items.append(Item(key: info.modelKey, title: info.title, loaded: false,
                              info: info, running: nil))
        }
        return items.sorted { lhs, rhs in
            if lhs.loaded != rhs.loaded { return lhs.loaded }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// One entry per LM Link device with the models available through it:
    /// models the peer reports as loaded plus any inventory or running record
    /// tagged with that device. Connected devices come first.
    static func linkDevices(link: LMSLinkStatus?,
                            models: [LMSModelInfo],
                            running: [LMSRunningModel]) -> [LinkDevice] {
        guard let link else { return [] }
        let inventoryByDevice = Dictionary(grouping: models.filter {
            !($0.deviceIdentifier ?? "").isEmpty
        }, by: { $0.deviceIdentifier ?? "" })
        let runningByDevice = Dictionary(grouping: running.filter {
            !($0.deviceIdentifier ?? "").isEmpty
        }, by: { $0.deviceIdentifier ?? "" })
        var seenDevices = Set<String>()
        var devices: [LinkDevice] = []
        for peer in link.peers where seenDevices.insert(peer.deviceIdentifier).inserted {
            let connected = (peer.status ?? "").lowercased() == "connected"
            let inventory = inventoryByDevice[peer.deviceIdentifier] ?? []
            let runs = runningByDevice[peer.deviceIdentifier] ?? []
            var infoByKey: [String: LMSModelInfo] = [:]
            for info in inventory where infoByKey[info.modelKey] == nil {
                infoByKey[info.modelKey] = info
            }
            var runByKey: [String: LMSRunningModel] = [:]
            for run in runs {
                if let key = run.modelKey, runByKey[key] == nil { runByKey[key] = run }
            }
            let loadedKeys = peer.loadedModels ?? []
            var keys: [String] = []
            var seenKeys = Set<String>()
            for key in loadedKeys where seenKeys.insert(key).inserted { keys.append(key) }
            for info in inventory where seenKeys.insert(info.modelKey).inserted {
                keys.append(info.modelKey)
            }
            for run in runs {
                if let key = run.modelKey, seenKeys.insert(key).inserted { keys.append(key) }
            }
            let items = keys.map { key -> Item in
                let info = infoByKey[key]
                let run = runByKey[key]
                let loaded = run != nil || loadedKeys.contains(key)
                let title = info?.title ?? run?.title ?? key
                return Item(key: key, title: title, loaded: loaded,
                            info: info, running: run)
            }.sorted { lhs, rhs in
                if lhs.loaded != rhs.loaded { return lhs.loaded }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            devices.append(LinkDevice(identifier: peer.deviceIdentifier,
                                      name: peer.deviceName, connected: connected,
                                      models: items))
        }
        return devices.sorted { lhs, rhs in
            if lhs.connected != rhs.connected { return lhs.connected }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

// MARK: - Observable model-server state

@MainActor
final class LMSServerStore: ObservableObject {
    @Published private(set) var server: LMSServerStatus?
    @Published private(set) var models: [LMSModelInfo] = []
    @Published private(set) var loaded: [LMSRunningModel] = []
    @Published private(set) var sources = LMSModelSources(link: nil)
    /// Current `lms link` preferred-device resolution target (nil = unset).
    @Published private(set) var preferredDevice: String?
    @Published private(set) var link: LMSLinkStatus?
    @Published private(set) var errorText: String?
    @Published private(set) var action: String?
    @Published private(set) var executablePath: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var hasLoadedInventory = false

    private let executableURL: URL?
    private var refreshInFlight = false

    init(executableURL: URL? = LMSExecutable.locate()) {
        self.executableURL = executableURL
        executablePath = executableURL?.path
    }

    var isBusy: Bool { action != nil }
    var isRunning: Bool { server?.running == true }

    func origin(for model: LMSModelInfo) -> ModelOrigin {
        sources.origin(forDeviceIdentifier: model.deviceIdentifier)
    }

    func origin(for model: LMSRunningModel) -> ModelOrigin {
        sources.origin(forDeviceIdentifier: model.deviceIdentifier)
    }

    /// Local (This Mac) models for the Models window: loaded first, then the
    /// rest of the downloaded local inventory.
    var localItems: [ModelAvailability.Item] {
        ModelAvailability.localItems(models: models, running: loaded,
                                     sources: sources)
    }

    /// LM Link devices with the models available through each one.
    var linkDevices: [ModelAvailability.LinkDevice] {
        ModelAvailability.linkDevices(link: link, models: models, running: loaded)
    }

    /// HTTP reachability of the configured server: authoritative for chat,
    /// because `lms server status` can lag or miss app-served instances.
    static func httpServerReachable() async -> Bool {
        guard let url = WorkspaceStore.modelsURL(for: AppSettings.serverURLString()) else {
            return false
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    /// Opening the model-server sheet used to shell out to lms three times
    /// every time (ls, ps, link status). Results are cached briefly; the
    /// Refresh button forces a real read.
    private var lastFullRefresh = Date.distantPast

    func refreshAll(force: Bool = false) async {
        if !force, !models.isEmpty,
           Date().timeIntervalSince(lastFullRefresh) < 10 { return }
        guard !refreshInFlight else { return }
        guard let executableURL else {
            errorText = LMSProcessError.executableMissing.localizedDescription
            return
        }
        refreshInFlight = true
        isRefreshing = true
        defer {
            refreshInFlight = false
            isRefreshing = false
        }
        let runner = LMSProcessRunner(executableURL: executableURL)
        do {
            let linkData = try? await runner.run(.linkStatus, timeout: 15)
            async let statusResult = runner.run(.serverStatus, timeout: 15)
            async let modelsResult = runner.run(.listModels, timeout: 30)
            async let loadedResult = runner.run(.listRunning, timeout: 15)
            let (statusData, modelsData, loadedData) =
                try await (statusResult, modelsResult, loadedResult)

            guard let status = LMSServerStatus.parse(statusData.stdout),
                  let models = LMSModelInfo.parseList(modelsData.stdout),
                  let loaded = LMSRunningModel.parseList(loadedData.stdout) else {
                throw NSError(domain: "cowcat.ai", code: 7, userInfo: [
                    NSLocalizedDescriptionKey: "lms returned malformed JSON",
                ])
            }
            let link = linkData.flatMap { LMSLinkStatus.parse($0.stdout) }
            server = status.reachableOverride(await Self.httpServerReachable())
            self.link = link
            preferredDevice = link?.preferredDeviceIdentifier
            sources = LMSModelSources(link: link)
            self.models = models.sorted { $0.title.localizedStandardCompare($1.title)
                == .orderedAscending }
            lastFullRefresh = Date()
            self.loaded = loaded
            hasLoadedInventory = true
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    func refreshRuntime() async {
        guard !isBusy, !refreshInFlight, let executableURL else { return }
        let runner = LMSProcessRunner(executableURL: executableURL)
        do {
            async let statusResult = runner.run(.serverStatus, timeout: 15)
            async let loadedResult = runner.run(.listRunning, timeout: 15)
            async let linkResult = runner.run(.linkStatus, timeout: 15)
            let (statusData, loadedData, linkData) =
                try await (statusResult, loadedResult, linkResult)
            guard let status = LMSServerStatus.parse(statusData.stdout),
                  let loaded = LMSRunningModel.parseList(loadedData.stdout) else {
                throw NSError(domain: "cowcat.ai", code: 7, userInfo: [
                    NSLocalizedDescriptionKey: "lms returned malformed JSON",
                ])
            }
            server = status.reachableOverride(await Self.httpServerReachable())
            self.loaded = loaded
            // Keep LM Link device status and loaded models fresh while the
            // Models window is open.
            if let link = LMSLinkStatus.parse(linkData.stdout) {
                self.link = link
                sources = LMSModelSources(link: link)
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    @discardableResult
    func startServer() async -> Bool {
        await mutate("Starting server...", command: .serverStart, timeout: 120)
    }

    @discardableResult
    func stopServer() async -> Bool {
        await mutate("Stopping server...", command: .serverStop, timeout: 60)
    }

    @discardableResult
    func load(_ model: LMSModelInfo, options: LMSLoadOptions = .default) async -> Bool {
        let origin = origin(for: model)
        guard origin.canManage else {
            errorText = "\(origin.label) models are managed on their endpoint."
            return false
        }
        var restoreDevice: (device: String, previous: String?)?
        if origin.isLink, let device = model.deviceIdentifier {
            // `lms load` resolves ambiguous keys to the preferred device; point
            // that at the owning device for the duration of this load, then
            // restore the user's previous preference after the load returns.
            let previous = preferredDevice
            guard await setPreferredDevice(device) else {
                errorText = "Could not target \(origin.label) for loading."
                return false
            }
            restoreDevice = (device, previous)
        }
        let loaded = await mutate("Loading \(model.title)...",
                                  command: .load(modelKey: model.modelKey, options: options),
                                  timeout: 600)
        if let restoreDevice, restoreDevice.previous != restoreDevice.device,
           let previous = restoreDevice.previous {
            _ = await setPreferredDevice(previous)
        }
        return loaded
    }

    @discardableResult
    func setPreferredDevice(_ identifier: String) async -> Bool {
        await mutate("Setting preferred device...",
                     command: .setPreferredDevice(identifier: identifier), timeout: 30)
    }

    @discardableResult
    func unload(_ model: LMSRunningModel) async -> Bool {
        guard origin(for: model).canManage else {
            errorText = "\(origin(for: model).label) models are managed on their device."
            return false
        }
        return await mutate("Unloading \(model.title)...",
                             command: .unload(identifier: model.identifier), timeout: 120)
    }

    private func mutate(_ label: String, command: LMSCommand,
                        timeout: TimeInterval) async -> Bool {
        guard !isBusy else { return false }
        guard let executableURL else {
            errorText = LMSProcessError.executableMissing.localizedDescription
            return false
        }
        action = label
        errorText = nil
        defer { action = nil }
        do {
            _ = try await LMSProcessRunner(executableURL: executableURL)
                .run(command, timeout: timeout)
            await refreshAll()
            return errorText == nil
        } catch {
            errorText = error.localizedDescription
            return false
        }
    }
}

/// Optional per-load model settings, mapped onto `lms load` flags.
struct LMSLoadOptions: Equatable {
    var contextLength: Int?
    var gpu: String?        // "off" | "max" | 0.0...1.0 | nil = LM Studio default
    var ttl: Int?

    static let `default` = LMSLoadOptions()

    var isDefault: Bool {
        contextLength == nil && (gpu ?? "").isEmpty && ttl == nil
    }
}

/// Starts the local LM Studio server on demand. Local and linked-device models
/// are served through it, so a stopped server looks like "could not connect".
enum LMSServerLauncher {
    static func ensureRunning(timeout: TimeInterval = 25) async -> Bool {
        if await LMSServerStore.httpServerReachable() { return true }
        guard let executable = LMSExecutable.locate() else { return false }
        let runner = LMSProcessRunner(executableURL: executable)
        _ = try? await runner.run(.serverStart, timeout: 60)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await LMSServerStore.httpServerReachable() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }
}

// MARK: - Commands

enum LMSCommand: Equatable {
    case serverStatus
    case serverStart
    case serverStop
    case listModels
    case listRunning
    case linkStatus
    case load(modelKey: String, options: LMSLoadOptions = .default)
    case unload(identifier: String)
    case setPreferredDevice(identifier: String)

    var arguments: [String] {
        switch self {
        case .serverStatus: return ["server", "status", "--json"]
        case .serverStart: return ["server", "start"]
        case .serverStop: return ["server", "stop"]
        case .listModels: return ["ls", "--json", "--llm"]
        case .listRunning: return ["ps", "--json"]
        case .linkStatus: return ["link", "status", "--json"]
        case .load(let modelKey, let options):
            var args = ["load", "--yes", modelKey]
            if let contextLength = options.contextLength {
                args += ["-c", String(contextLength)]
            }
            if let gpu = options.gpu, !gpu.isEmpty {
                args += ["--gpu", gpu]
            }
            if let ttl = options.ttl {
                args += ["--ttl", String(ttl)]
            }
            return args
        case .unload(let identifier): return ["unload", identifier]
        case .setPreferredDevice(let identifier):
            return ["link", "set-preferred-device", identifier]
        }
    }
}
