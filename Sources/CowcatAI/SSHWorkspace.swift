import Foundation

struct SSHConfig: Codable, Hashable {
    var user: String
    var host: String
    var port: Int = 22
    var identity: String = ""
    var root: String = "~"

    var label: String { "\(user)@\(host)" }
}

struct RemoteEntry: Identifiable, Hashable {
    let name: String
    let path: String      // absolute remote path
    let isDir: Bool
    var id: String { path }
}

private extension Character {
    var isQuote: Bool { self == "\"" || self == "'" || self == "`" }
}

enum SSHError: Error, LocalizedError {
    case commandFailed(String)
    case unsafePath(String)
    case tooLarge
    case unavailable

    var errorDescription: String? {
        switch self {
        case .commandFailed(let message): return message
        case .unsafePath(let path): return "path escapes the workspace root: \(path)"
        case .tooLarge: return "file is too large to open here"
        case .unavailable: return "ssh is not available"
        }
    }
}

/// Minimal, dependency-free SSH transport for remote LmStudio workspaces.
/// Uses the system OpenSSH client in BatchMode with connection multiplexing.
final class SSHClient {
    let config: SSHConfig
    private var rootCache: String?
    private let cacheLock = NSLock()

    init(config: SSHConfig) { self.config = config }

    private static func sq(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Rejects endpoint values that OpenSSH would read as options (argv
    /// injection) or that would smuggle an extra `user@host` hop. The values
    /// are interpolated into the `user@host` argument, so a leading `-` would
    /// otherwise be parsed as a flag such as `-oProxyCommand=...`.
    private func validateEndpoint() throws {
        func valid(_ value: String, _ label: String) throws {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed == value,
                  !value.hasPrefix("-"),
                  !value.contains("@"),
                  !value.contains("\n"), !value.contains("\r"),
                  !value.contains("\u{0}"),
                  !value.contains(where: { $0.isWhitespace || $0.isQuote })
            else {
                throw SSHError.commandFailed(
                    "invalid SSH \(label) '\(value)': expected a plain host or user name")
            }
        }
        try valid(config.user, "user")
        try valid(config.host, "host")
    }

    private func hostArguments() -> [String] {
        var args = [
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\(NSHomeDirectory())/.ssh/known_hosts",
            "-o", "ConnectTimeout=6",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(NSHomeDirectory())/.ssh/cowcat.ai-%C",
            "-o", "ControlPersist=60",
            "-p", String(config.port),
        ]
        if !config.identity.isEmpty {
            args += ["-i", (config.identity as NSString).expandingTildeInPath]
        }
        args.append("\(config.user)@\(config.host)")
        return args
    }

    @discardableResult
    func run(_ script: String, timeout: TimeInterval = 20,
             stdin: Data? = nil,
             outputCap: Int = 1_048_576) throws -> (status: Int32, output: String, error: String) {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else {
            throw SSHError.unavailable
        }
        try validateEndpoint()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // ssh joins argv with spaces; pass the script as ONE command string so
        // remote quoting survives.
        process.arguments = hostArguments() + [script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe

        final class Buffer: @unchecked Sendable {
            var out = Data()
            var err = Data()
            let group = DispatchGroup()
        }
        let buffer = Buffer()
        let cap = outputCap
        func drain(_ handle: FileHandle, into assign: @escaping (Data) -> Void) {
            var kept = Data()
            while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                if kept.count <= cap {
                    kept.append(chunk.prefix(cap + 1 - kept.count))
                }
            }
            assign(kept)
        }
        buffer.group.enter()
        DispatchQueue.global(qos: .utility).async {
            drain(outPipe.fileHandleForReading) { buffer.out = $0 }
            buffer.group.leave()
        }
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            drain(errPipe.fileHandleForReading) { buffer.err = $0 }
            errGroup.leave()
        }

        do { try process.run() } catch {
            try? inPipe.fileHandleForWriting.close()
            throw SSHError.commandFailed("ssh failed to launch: \(error.localizedDescription)")
        }
        if let stdin {
            DispatchQueue.global(qos: .utility).async {
                try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        } else {
            try? inPipe.fileHandleForWriting.close()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning {
            process.terminate()
            usleep(200_000)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        buffer.group.wait()
        errGroup.wait()
        return (process.terminationStatus,
                String(decoding: buffer.out, as: UTF8.self),
                String(decoding: buffer.err, as: UTF8.self))
    }

    func check() throws -> String {
        let result = try run("pwd -P && uname -srm")
        guard result.status == 0 else {
            throw SSHError.commandFailed(result.error.isEmpty ? result.output : result.error)
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Quotes a remote path, letting a leading `~` (or `~/...`) expand.
    private static func shellPath(_ raw: String) -> String {
        if raw == "~" { return "~" }
        if raw.hasPrefix("~/") { return "~/" + sq(String(raw.dropFirst(2))) }
        return sq(raw)
    }

    func resolvedRoot() throws -> String {
        cacheLock.lock()
        if let cached = rootCache { cacheLock.unlock(); return cached }
        cacheLock.unlock()

        let result = try run("cd \(Self.shellPath(config.root)) && pwd -P")
        guard result.status == 0 else {
            throw SSHError.commandFailed(result.error.isEmpty ? result.output : result.error)
        }
        let root = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        cacheLock.lock()
        rootCache = root
        cacheLock.unlock()
        return root
    }

    /// Canonicalizes a remote path. Existing leaves (including symlinks) resolve
    /// through `realpath`; missing leaves resolve through their canonical parent.
    private func canonicalPath(_ path: String) throws -> String {
        let script = """
        p=\(Self.sq(path))
        if [ -e "$p" ] || [ -L "$p" ]; then
          realpath "$p" 2>/dev/null || echo "$p"
        else
          d=$(dirname "$p"); b=$(basename "$p")
          cd "$d" && printf '%s/%s\\n' "$(pwd -P)" "$b"
        fi
        """
        let result = try run(script)
        guard result.status == 0 else {
            throw SSHError.commandFailed(result.error.isEmpty ? result.output : result.error)
        }
        let real = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return real.isEmpty ? path : real
    }

    private func assertWithinRoot(_ real: String, input: String) throws {
        let root = try resolvedRoot()
        guard real == root || real.hasPrefix(root + "/") else {
            throw SSHError.unsafePath(input)
        }
    }

    private func absolutePath(_ input: String) throws -> String {
        let root = try resolvedRoot()
        let path: String
        if input.hasPrefix("/") {
            path = input
        } else {
            let components = input
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .split(separator: "/").map(String.init)
            path = ([root] + components).joined(separator: "/")
        }
        guard !path.split(separator: "/").contains("..") else {
            throw SSHError.unsafePath(input)
        }
        guard path == root || path.hasPrefix(root + "/") else {
            throw SSHError.unsafePath(input)
        }
        return path
    }

    func list(_ relative: String) throws -> [RemoteEntry] {
        let path = try absolutePath(relative)
        let real = try canonicalPath(path)
        try assertWithinRoot(real, input: relative)
        let result = try run("cd \(Self.sq(real)) && LC_ALL=C ls -1Ap")
        guard result.status == 0 else {
            throw SSHError.commandFailed(result.error.isEmpty ? result.output : result.error)
        }
        if relative.hasPrefix("/") {
            // Absolute inputs may name the root itself; resolve once for display.
        }
        let base = real
        let lines = result.output.split(whereSeparator: \.isNewline).map(String.init)
        guard !lines.isEmpty else { return [] }
        let entries: [RemoteEntry] = lines.compactMap { line in
            guard line != "./" && line != "../" && !line.isEmpty else { return nil }
            let isDir = line.hasSuffix("/")
            let name = isDir ? String(line.dropLast()) : line
            return RemoteEntry(name: name, path: base + "/" + name, isDir: isDir)
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDir != rhs.isDir { return lhs.isDir }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }
    }

    func read(_ relative: String, maxBytes: Int = 2_000_000) throws -> String {
        let path = try absolutePath(relative)
        let real = try canonicalPath(path)
        try assertWithinRoot(real, input: relative)
        // One bounded round-trip: never buffer more than the cap from the remote.
        let cap = max(0, min(maxBytes, 16 * 1024 * 1024))
        let result = try run("head -c \(cap + 1) \(Self.sq(real))",
                             outputCap: cap + 1)
        guard result.status == 0 else {
            throw SSHError.commandFailed(result.error.isEmpty ? result.output : result.error)
        }
        if result.output.utf8.count > cap { throw SSHError.tooLarge }
        return result.output
    }

    /// Writes a file inside the SSH workspace root.
    ///
    /// Containment: every step canonicalizes and re-validates against the root
    /// allowlist, and the final write is an atomic temp-file + `mv` inside the
    /// validated directory. A residual TOCTOU window remains between leaf
    /// validation and the `mv`: a *concurrent* process with write access to the
    /// remote workspace could swap the leaf for an out-of-root symlink in that
    /// instant. This is accepted as full-remote-admin trust (the SSH root is the
    /// user's own machine/directory) - closing it fully would require remote-side
    /// O_NOFOLLOW semantics unavailable over plain SSH.
    func write(_ relative: String, content: String) throws {
        let path = try absolutePath(relative)
        let root = try resolvedRoot()
        let payload = Data(content.utf8).base64EncodedString() + "\n"
        let allowed = "case \"$1\" in \(Self.sq(root))|\(Self.sq(root))/*) ;; "
            + "*) echo \"path escapes the workspace root\" >&2; exit 3 ;; esac"
        let script = """
        set -e
        p=\(Self.sq(path))
        d=$(dirname "$p")
        # Walk up to the nearest existing ancestor and canonicalize it.
        a="$d"
        while [ ! -d "$a" ] && [ "$a" != "/" ]; do a=$(dirname "$a"); done
        real=$(cd "$a" && pwd -P)
        set -- "$real"; \(allowed)
        mkdir -p "$d"
        real2=$(cd "$d" && pwd -P)
        set -- "$real2"; \(allowed)
        # Canonicalize the leaf, then validate the canonical path exactly like
        # read/list do (a symlinked intermediate can no longer escape).
        leaf="$real2/$(basename "$p")"
        if [ -e "$leaf" ] || [ -L "$leaf" ]; then
          target=$(realpath "$leaf" 2>/dev/null || echo "$leaf")
        else
          target="$leaf"
        fi
        set -- "$target"; \(allowed)
        if [ -e "$target" ] || [ -L "$target" ]; then isNew=0; else isNew=1; fi
        tmp="$real2/.cowcat.ai-write-$$-$(date +%s)"
        trap 'rm -f "$tmp"' EXIT
        base64 -D > "$tmp" 2>/dev/null || base64 -d > "$tmp"
        mv -f "$tmp" "$target"
        # Set restrictive mode on newly created files only; preserve overrides.
        if [ "$isNew" = 1 ]; then chmod 600 "$target" 2>/dev/null || true; fi
        """
        let result = try run("set -- " + Self.sq(path) + "\n" + script, stdin: Data(payload.utf8))
        guard result.status == 0 else {
            let message = result.error.isEmpty ? result.output : result.error
            throw SSHError.commandFailed(message.isEmpty ? "remote write failed" : message)
        }
    }

    func runCommand(_ command: String, timeout: TimeInterval = 30) throws -> (Int32, String) {
        let root = try resolvedRoot()
        let result = try run("cd \(Self.sq(root)) && \(command)", timeout: timeout)
        return (result.status, result.output + result.error)
    }
}
