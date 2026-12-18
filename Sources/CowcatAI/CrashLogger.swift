import Foundation

private func metalLmStudioCrashDirectory() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/cowcat.ai", isDirectory: true)
}

private func metalLmStudioHandleUncaught(_ exception: NSException) {
    let dir = metalLmStudioCrashDirectory()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let stamp = Int(Date().timeIntervalSince1970)
    let url = dir.appendingPathComponent("crash-\(stamp).log")
    let text = """
    Uncaught exception: \(exception.name.rawValue)
    Reason: \(exception.reason ?? "unknown")
    Stack:
    \(exception.callStackSymbols.joined(separator: "\n"))
    """
    try? secureWrite(text, to: url)
}

/// Uncaught exceptions are logged to
/// ~/Library/Logs/cowcat.ai/crash-<timestamp>.log
enum CrashLogger {
    static let logDirectory: URL = metalLmStudioCrashDirectory()

    static func install() {
        try? FileManager.default.createDirectory(at: logDirectory,
                                                 withIntermediateDirectories: true)
        NSSetUncaughtExceptionHandler(metalLmStudioHandleUncaught)
    }
}
