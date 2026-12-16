import Foundation

/// The mobile chat client shipped in the app bundle (Resources/Mobile/wsk.py).
///
/// The Python side owns the session rules — one global lock, one `screen`
/// window, guarded kills. The app only drives it through `--state`,
/// `--start` and `--stop` and renders the JSON, so the skill and the app can
/// never disagree about what is running.
enum MobileCoreInfo {
    /// Must match Mobile/VERSION; scripts/release_check.sh enforces it.
    static let version = "2.9.0"
}

/// Shape of the JSON printed by `wsk.py --state` (and `--start`/`--stop`).
struct MobileState: Decodable, Equatable {
    var running = false
    var pid: Int?
    var screen: String?
    var workspace: String?
    var model: String?
    var since: String?
    var version: String?
    var attach: String?
    var ssh: String?
    /// Present on `--start` results only.
    var started: Bool?
    var reason: String?
}

@MainActor
final class MobileSession: ObservableObject {
    static let shared = MobileSession()

    @Published private(set) var state = MobileState()
    @Published private(set) var busy = false
    @Published private(set) var lastError: String?
    @Published var model: String {
        didSet { UserDefaults.standard.set(model, forKey: Self.modelKey) }
    }

    private static let modelKey = "CowcatAIMobileModel"
    private let queue = DispatchQueue(label: "cowcat_ai.mobile", qos: .utility)

    private init() {
        model = UserDefaults.standard.string(forKey: Self.modelKey) ?? ""
    }

    var isAvailable: Bool { Self.locateScript() != nil }

    /// Bundle first: the app must never run an older copy installed into a
    /// skill folder (the rule the dispatcher already follows).
    nonisolated static func locateScript() -> URL? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("Mobile/wsk.py"))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("Mobile/wsk.py"))
        candidates.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/skills/mobile/wsk.py"))
        return candidates.first {
            FileManager.default.isReadableFile(atPath: $0.path)
        }
    }

    // MARK: - Actions

    /// Re-read the session state. Cheap enough to poll from the sheet.
    func refresh() async {
        guard let data = await call(["--state"]) else { return }
        if let decoded = try? JSONDecoder().decode(MobileState.self, from: data) {
            state = decoded
        }
    }

    func start(workspace: URL) async {
        guard !busy else { return }
        busy = true
        lastError = nil
        defer { busy = false }
        var args = ["--start", "--dir", workspace.path]
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { args += ["--model", trimmed] }
        guard let data = await call(args) else { return }
        guard let decoded = try? JSONDecoder().decode(MobileState.self, from: data) else {
            lastError = "unexpected response from the mobile client"
            return
        }
        state = decoded
        if decoded.started != true {
            lastError = decoded.reason ?? "the session did not start"
        }
    }

    func stop() async {
        guard !busy else { return }
        busy = true
        lastError = nil
        defer { busy = false }
        guard let data = await call(["--stop"]) else { return }
        if let decoded = try? JSONDecoder().decode(MobileState.self, from: data) {
            state = decoded
        }
    }

    // MARK: - Process plumbing

    private func call(_ args: [String]) async -> Data? {
        guard let script = Self.locateScript() else {
            lastError = "Mobile/wsk.py is missing from the app bundle"
            return nil
        }
        let python = RouterClient.locatePython()
        let result = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Self.cli(python: python,
                                                       script: script,
                                                       args: args))
            }
        }
        if result.status != 0 {
            let detail = result.err.trimmingCharacters(in: .whitespacesAndNewlines)
            // --start exits 0 with {started:false}; a non-zero exit means the
            // client could not even run.
            lastError = detail.isEmpty
                ? "mobile client exited \(result.status)" : detail
            return result.out.isEmpty ? nil : result.out
        }
        guard !result.out.isEmpty else {
            lastError = "mobile client returned no state"
            return nil
        }
        return result.out
    }

    /// Run the client headlessly. `-B` keeps `__pycache__` out of the signed
    /// bundle, the same rule the dispatcher follows.
    nonisolated static func cli(python: URL, script: URL,
                                args: [String]) -> (status: Int32, out: Data, err: String) {
        let process = Process()
        process.executableURL = python
        var argv: [String] = []
        if python.path != "/usr/bin/env" { argv.append("-B") }
        argv.append(script.path)
        argv += args
        process.arguments = argv
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return (1, Data(), "cannot launch the mobile client: \(error.localizedDescription)")
        }
        // --start waits for the lock; a wedged child must not wedge the app.
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30,
                                                       execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        return (process.terminationStatus, data, String(decoding: errData, as: UTF8.self))
    }
}
