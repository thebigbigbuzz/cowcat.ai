import Foundation
import Darwin

protocol WorkspaceBackend: Sendable {
    func list(path: String) -> ToolResult
    func read(path: String) -> ToolResult
    func write(path: String, content: String) -> ToolResult
    func run(command: String, timeout: TimeInterval?) -> ToolResult
}

/// Bounds for the agent's `run_shell` tool. The default is five minutes so a
/// normal release build or test suite fits without an explicit timeout; long
/// commands can still ask for more time with `timeout_seconds`.
enum ShellLimits {
    static let defaultTimeout: TimeInterval = 300
    static let maxTimeout: TimeInterval = 600
    static let outputBytes = 64 * 1024

    /// An explicit per-call timeout wins (clamped to 1...max); otherwise the
    /// environment override used by tests and advanced setups; otherwise the
    /// default.
    static func timeout(requested: TimeInterval?) -> TimeInterval {
        if let requested, requested > 0 {
            return min(max(requested, 1), maxTimeout)
        }
        let env = ProcessInfo.processInfo.environment
        let setting = env["COWCAT_AI_SHELL_TIMEOUT"]
            ?? env["BIONIC_METAL_SHELL_TIMEOUT"]
            ?? env["METAL_BIONIC_SHELL_TIMEOUT"]
        if let value = Double(setting ?? ""), value > 0 {
            return min(value, maxTimeout)
        }
        return defaultTimeout
    }
}

/// Turns a shell parse failure into actionable feedback for the agent (and the
/// user reading the activity pane). A model that writes placeholder tokens such
/// as `***` or `…` inside a command, or leaves a quote/parenthesis unclosed,
/// gets a terse `zsh:1: parse error near ')'` and tends to retry the same broken
/// shape. The hint names the real causes so it can rewrite the command once.
enum ShellDiagnostics {
    static func parseErrorHint(status: Int32, output: String) -> String? {
        guard status != 0 else { return nil }
        let head = String(output.prefix(400)).lowercased()
        let patterns = ["parse error", "syntax error", "unexpected token",
                        "unexpected eof", "unexpected end of file", "unmatched"]
        guard patterns.contains(where: { head.contains($0) }) else { return nil }
        return "[shell] The shell could not parse this command, so nothing ran. "
            + "Check for unbalanced quotes, parentheses or brackets, an unterminated "
            + "heredoc, or placeholder text (such as *** or …) left inside the command. "
            + "Write valid shell: keep command substitutions like $(...) intact with the "
            + "real command inside; never substitute a placeholder for part of the command."
    }

    static func result(status: Int32, output: String) -> String {
        var text = "exit \(status)\n" + output
        if let hint = parseErrorHint(status: status, output: output) {
            if !text.hasSuffix("\n") { text += "\n" }
            text += "\n" + hint + "\n"
        }
        return text
    }
}

// MARK: - Local (sandboxed) backend

final class LocalBackend: WorkspaceBackend, @unchecked Sendable {
    let workspace: URL
    /// Absolute roots the model may **read** but never write: the installed
    /// skill libraries. Without this, the skill index is a dead pointer — the
    /// model is told to read a SKILL.md it is not allowed to open.
    let readOnlyRoots: [URL]

    init(workspace: URL, readOnlyRoots: [URL] = SkillStore.globalRoots()) {
        self.workspace = workspace.standardizedFileURL.resolvingSymlinksInPath()
        // Canonicalise up front: a prefix test against an unresolved root is
        // bypassable by a symlink.
        self.readOnlyRoots = readOnlyRoots.map {
            $0.standardizedFileURL.resolvingSymlinksInPath()
        }
    }

    private func resolve(_ relative: String, forWrite: Bool = false) throws -> URL {
        let trimmed = relative.isEmpty ? "." : relative
        let url = URL(fileURLWithPath: trimmed, relativeTo: workspace).standardizedFileURL
        var existing = url
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path),
              existing.path != "/" {
            tail.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in tail { resolved.appendPathComponent(component) }
        if Self.isInside(resolved, root: workspace) { return resolved }
        if !forWrite, readOnlyRoots.contains(where: { Self.isInside(resolved, root: $0) }) {
            return resolved
        }
        // This workspace's own private memory store lives under the memory
        // root; it stays readable through the file tools whatever the master
        // grant says.
        if !forWrite, Self.isInside(resolved, root: MemoryAccess.workspaceStoreURL(workspace)) {
            return resolved
        }
        // Master memory is granted per workspace and can be toggled at runtime
        // (Settings or the approval prompt), so it is checked on every read
        // rather than baked into init. Writes stay refused: the store is shared.
        // Another workspace's private store stays private even with a grant.
        if !forWrite, MemoryAccess.masterAllowed(workspace),
           Self.isInside(resolved, root: Self.masterRoot),
           !MemoryAccess.isAnotherWorkspaceStore(resolved, workspace: workspace) {
            return resolved
        }
        // Name the root the call has to stay inside: the agent can retry with a
        // correct path instead of guessing, and the user reading the error knows
        // where the sandbox actually is.
        throw NSError(domain: "cowcat.ai", code: 2, userInfo:
            [NSLocalizedDescriptionKey:
                "path escapes workspace sandbox: \(relative) "
                + "(workspace is \(workspace.path))"])
    }

    private static var masterRoot: URL {
        MasterMemory.root.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Containment on canonical paths, with the separator guard so
    /// `/skill-extra` cannot pass as a child of `/skill`.
    private static func isInside(_ url: URL, root: URL) -> Bool {
        if url.path == root.path { return true }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix)
    }

    func list(path: String) -> ToolResult {
        do {
            let url = try resolve(path)
            let items = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])
            let lines = items.map { item -> String in
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?
                    .isDirectory ?? false
                return item.lastPathComponent + (isDir ? "/" : "")
            }.sorted()
            return .ok(lines.isEmpty ? "(empty)" : lines.joined(separator: "\n"))
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func read(path: String) -> ToolResult {
        do {
            let url = try resolve(path)
            // Read at most cap+1 bytes instead of loading the whole file first.
            let cap = 64 * 1024
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: cap + 1)) ?? Data()
            let capped = data.prefix(cap)
            let text = String(data: capped, encoding: .utf8)
                ?? String(decoding: capped, as: UTF8.self)
            return .ok(data.count > cap ? text + "\n...(truncated)" : text)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func write(path: String, content: String) -> ToolResult {
        do {
            // forWrite: skill roots are readable, never writable.
            let url = try resolve(path, forWrite: true)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            return .ok("wrote \(content.utf8.count) bytes to \(path)")
        } catch {
            return .error(error.localizedDescription)
        }
    }

    // ---- shell (process-group safe) ----

    private final class ShellBuffer: @unchecked Sendable {
        var data = Data()
        let group = DispatchGroup()
    }

    private func childPIDs(of pid: pid_t) -> [pid_t] {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        pgrep.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0) }
    }

    private func descendantPIDs(of pid: pid_t) -> [pid_t] {
        var all: [pid_t] = []
        for child in childPIDs(of: pid) {
            all.append(child)
            all.append(contentsOf: descendantPIDs(of: child))
        }
        return all
    }

    func run(command: String, timeout: TimeInterval? = nil) -> ToolResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = workspace
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let buffer = ShellBuffer()
        buffer.group.enter()
        DispatchQueue.global(qos: .utility).async {
            // Keep draining the pipe (so the child never blocks) while retaining
            // at most 64 KiB + 1 of output.
            let cap = 64 * 1024
            let handle = pipe.fileHandleForReading
            var kept = Data()
            while let chunk = try? handle.read(upToCount: 16 * 1024), !chunk.isEmpty {
                if kept.count <= cap {
                    kept.append(chunk.prefix(cap + 1 - kept.count))
                }
            }
            buffer.data = kept
            buffer.group.leave()
        }
        do {
            try process.run()
            try? pipe.fileHandleForWriting.close()
        } catch {
            try? pipe.fileHandleForWriting.close()
            _ = buffer.group.wait(timeout: .now() + 2)
            return .error("failed to launch shell: \(error.localizedDescription)")
        }
        let limit = ShellLimits.timeout(requested: timeout)
        let deadline = Date().addingTimeInterval(limit)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning {
            let descendants = descendantPIDs(of: process.processIdentifier)
            process.terminate()
            let killDeadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < killDeadline { usleep(50_000) }
            for pid in descendants.reversed() { kill(pid, SIGKILL) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            _ = buffer.group.wait(timeout: .now() + 2)
            return .error("command timed out after \(Int(limit))s and was terminated. "
                + "Re-run with a larger timeout_seconds (up to \(Int(ShellLimits.maxTimeout))s) "
                + "or split the work into a narrower command.")
        }
        process.waitUntilExit()
        // Reap stragglers and force pipe EOF so a background grandchild holding
        // the output pipe cannot keep the tool call blocked past its timeout.
        for pid in descendantPIDs(of: process.processIdentifier).reversed() {
            kill(pid, SIGKILL)
        }
        try? pipe.fileHandleForReading.close()
        _ = buffer.group.wait(timeout: .now() + 2)
        let output = String(decoding: buffer.data.prefix(64 * 1024), as: UTF8.self)
        return .ok(ShellDiagnostics.result(status: process.terminationStatus,
                                           output: output))
    }
}

// MARK: - SSH backend (remote LmStudio workspace)

final class SSHBackend: WorkspaceBackend, @unchecked Sendable {
    let client: SSHClient

    init(config: SSHConfig) { client = SSHClient(config: config) }

    func list(path: String) -> ToolResult {
        do {
            let entries = try client.list(path)
            if entries.isEmpty { return .ok("(empty)") }
            return .ok(entries.map { $0.name + ($0.isDir ? "/" : "") }.joined(separator: "\n"))
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func read(path: String) -> ToolResult {
        do { return .ok(try client.read(path)) }
        catch { return .error(error.localizedDescription) }
    }

    func write(path: String, content: String) -> ToolResult {
        do {
            try client.write(path, content: content)
            return .ok("wrote \(content.utf8.count) bytes to \(path)")
        } catch { return .error(error.localizedDescription) }
    }

    func run(command: String, timeout: TimeInterval? = nil) -> ToolResult {
        do {
            let limit = ShellLimits.timeout(requested: timeout)
            let (status, output) = try client.runCommand(command, timeout: limit)
            return .ok(ShellDiagnostics.result(status: status, output: output))
        } catch { return .error(error.localizedDescription) }
    }
}
