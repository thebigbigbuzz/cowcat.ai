import Foundation
import SwiftUI

/// Documentation links surfaced in the app.
enum DispatcherDocs {
    /// End-user guide: what the dispatcher is, how it chooses a model, what the
    /// queue does, and what it never does. Lives in the repo so the GitHub
    /// rendering is the single published copy.
    static let whatIsTheDispatcher = URL(
        string: "https://github.com/thebigbigbuzz/cowcat.ai/blob/main/docs/WHAT-IS-THE-DISPATCHER.md")!
}

/// One in-flight dispatcher queue job, rendered as a timer in the pane bar.
///
/// The dispatcher owns the queue; this is a read-only mirror of the jobs it
/// reports as `queued` or `running`, refreshed by `DispatcherActivityStore`.
struct DispatcherJobTimer: Identifiable, Equatable {
    let id: String
    /// `running` or `queued`.
    let status: String
    let model: String
    let provider: String
    let workspace: String
    /// When the job started running (running) or was queued (waiting).
    let since: Date
    let attempts: Int
    let maxAttempts: Int

    var isRunning: Bool { status == "running" }

    /// Elapsed seconds for the timer, measured from `since`.
    func elapsed(now: Date) -> TimeInterval {
        max(0, now.timeIntervalSince(since))
    }

    /// `m:ss`, or `h:mm:ss` past an hour. Timers never show decimal seconds:
    /// the point is "still working", not precision.
    static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600,
                          (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Human model name: no path, no device prefix, no quantization noise.
    static func modelLabel(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = name.lastIndex(of: "/") {
            name = String(name[name.index(after: slash)...])
        }
        // `local:<device>:<key>` / `llamaswap:<server>:<key>` / `open:<ep>:<key>`
        if let colon = name.lastIndex(of: ":") {
            let tail = String(name[name.index(after: colon)...])
            if !tail.isEmpty { name = tail }
        }
        return ModelName.display(name)
    }

    /// Where the work is running, in the vocabulary the bottom strip uses.
    static func providerLabel(_ provider: String) -> String {
        switch provider {
        case "lmstudio-local": return "This Mac / LAN"
        case "lmstudio-cloud": return "LM Studio Cloud"
        case "llamaswap": return "LAN server"
        case "open-net": return "Cloud endpoint"
        case "gemini": return "Gemini"
        default: return provider.isEmpty ? "dispatcher" : provider
        }
    }

    var sourceLabel: String {
        let workspace = workspace.isEmpty ? "unknown workspace" : workspace
        return "\(Self.providerLabel(provider)) · \(workspace)"
    }

    /// Tooltip text: what the job is, which source is working on it, how long
    /// it has been going, and which attempt this is.
    func help(now: Date) -> String {
        let state = isRunning ? "running" : "waiting for a worker"
        var lines = [
            "Dispatcher job \(id) is \(state).",
            "Source: \(Self.modelLabel(model)) (\(sourceLabel)).",
            "Elapsed: \(Self.elapsedText(elapsed(now: now)))."
        ]
        if maxAttempts > 1 {
            lines.append("Attempt \(max(1, attempts)) of \(maxAttempts).")
        }
        return lines.joined(separator: "\n")
    }
}

/// Polls `queue list --json` and publishes the active jobs. Polling is slow
/// when the queue is empty and faster while work is in flight, so an idle app
/// does not spawn a python process every few seconds.
@MainActor
final class DispatcherActivityStore: ObservableObject {
    static let shared = DispatcherActivityStore()

    @Published private(set) var jobs: [DispatcherJobTimer] = []
    /// Ticks once a second while jobs exist so every chip's timer advances.
    @Published private(set) var now = Date()
    @Published private(set) var runnerAlive = false

    private var pollTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var clients = 0

    private enum Cadence {
        static let activeSeconds: UInt64 = 5
        static let idleSeconds: UInt64 = 20
    }

    /// Panes retain the store while visible; the last release stops polling.
    func retain() {
        clients += 1
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let delay = (self?.jobs.isEmpty ?? true)
                    ? Cadence.idleSeconds : Cadence.activeSeconds
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
        }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !self.jobs.isEmpty else { continue }
                self.now = Date()
            }
        }
    }

    func release() {
        clients = max(0, clients - 1)
        guard clients == 0 else { return }
        pollTask?.cancel(); pollTask = nil
        tickTask?.cancel(); tickTask = nil
        jobs = []
    }

    private func refresh() async {
        guard let router = RouterClient() else {
            jobs = []
            return
        }
        guard let payload = try? await router.queueList(limit: 30) else { return }
        runnerAlive = ((payload["counts"] as? [String: Any])?["runner_alive"]
                       as? Bool) ?? false
        jobs = Self.timers(from: payload)
        now = Date()
    }

    /// Parse the `queue list --json` payload. Running jobs come first (oldest
    /// first), then queued jobs by wait time, so the chips read like a queue.
    nonisolated static func timers(from payload: [String: Any],
                                   now: Date = Date()) -> [DispatcherJobTimer] {
        let rows = payload["jobs"] as? [[String: Any]] ?? []
        var out: [DispatcherJobTimer] = []
        for row in rows {
            guard let id = row["id"] as? String,
                  let status = row["status"] as? String,
                  status == "running" || status == "queued" else { continue }
            let since = parseISODate(row["started"] as? String)
                ?? parseISODate(row["created"] as? String)
                ?? now
            out.append(DispatcherJobTimer(
                id: id,
                status: status,
                model: (row["model"] as? String) ?? "",
                provider: (row["provider"] as? String) ?? "",
                workspace: (row["workspace"] as? String) ?? "",
                since: since,
                attempts: (row["attempts"] as? Int) ?? 0,
                maxAttempts: (row["max_attempts"] as? Int) ?? 1))
        }
        return out.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.since < rhs.since
        }
    }

    /// Python writes microsecond ISO-8601 with an offset; `ISO8601DateFormatter`
    /// only takes millisecond precision, so trim the fraction before parsing.
    nonisolated static func parseISODate(_ raw: String?) -> Date? {
        guard var text = raw?.trimmingCharacters(in: .whitespaces),
              !text.isEmpty else { return nil }
        if let dot = text.firstIndex(of: "."),
           let tz = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            let head = text[..<dot]
            let fraction = text[text.index(after: dot)..<tz].prefix(3)
            text = "\(head).\(fraction)\(text[tz...])"
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

/// Active dispatcher timers, centered in the pane bar beside the deep-research
/// lamp. Hidden when the queue is idle. `maxChips` keeps the row fitting: a
/// compact bar shows one timer and a "+N" chip instead of pushing the menus.
struct DispatcherActivityTimers: View {
    @ObservedObject private var store = DispatcherActivityStore.shared
    var maxChips: Int = 3

    private var visible: [DispatcherJobTimer] {
        Array(store.jobs.prefix(max(1, maxChips)))
    }
    private var overflow: Int { max(0, store.jobs.count - visible.count) }

    var body: some View {
        if !store.jobs.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, job in
                    chip(job)
                        .accessibilityIdentifier("pane.dispatcherTimer.\(index)")
                }
                if overflow > 0 {
                    Text("+\(overflow)")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.canvas))
                        .overlay(Capsule().stroke(AppTheme.border, lineWidth: 1))
                        .fixedSize()
                        .help(overflowHelp)
                        .accessibilityLabel("\(overflow) more dispatcher jobs")
                }
            }
            .help(groupHelp)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Dispatcher activity")
            .accessibilityValue("\(store.jobs.count) active")
            .accessibilityIdentifier("pane.dispatcherTimers")
        }
    }

    private func chip(_ job: DispatcherJobTimer) -> some View {
        HStack(spacing: 5) {
            Image(systemName: job.isRunning ? "bolt.horizontal.circle.fill" : "clock")
                .font(.system(size: 9, weight: .semibold))
            Text(DispatcherJobTimer.elapsedText(job.elapsed(now: store.now)))
                .font(AppTheme.Text.label)
                .monospacedDigit()
        }
        .foregroundStyle(job.isRunning ? AppTheme.accent : AppTheme.textSecondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(job.isRunning
                                   ? AppTheme.accent.opacity(0.16)
                                   : AppTheme.canvas))
        .overlay(Capsule().stroke(job.isRunning
                                  ? AppTheme.accent.opacity(0.65)
                                  : AppTheme.border,
                                  lineWidth: 1))
        .fixedSize(horizontal: true, vertical: false)
        .help(job.help(now: store.now))
        .accessibilityLabel(job.isRunning
                            ? "Dispatcher job running"
                            : "Dispatcher job waiting")
        .accessibilityValue("\(DispatcherJobTimer.modelLabel(job.model)), "
                            + "\(DispatcherJobTimer.elapsedText(job.elapsed(now: store.now)))")
    }

    private var groupHelp: String {
        let header = "Dispatcher: \(store.jobs.count) active job"
            + (store.jobs.count == 1 ? "" : "s")
            + (store.runnerAlive ? "" : " (no runner process is alive)")
        return ([header] + store.jobs.map {
            "• \($0.id) \($0.isRunning ? "running" : "waiting") "
                + "\(DispatcherJobTimer.elapsedText($0.elapsed(now: store.now))) — "
                + "\(DispatcherJobTimer.modelLabel($0.model)) · \($0.sourceLabel)"
        }).joined(separator: "\n")
    }

    private var overflowHelp: String {
        let rest = store.jobs.dropFirst(visible.count)
        guard !rest.isEmpty else { return "" }
        return (["More dispatcher jobs:"]
                + rest.map {
                    "• \($0.id) \($0.isRunning ? "running" : "waiting") — "
                        + "\(DispatcherJobTimer.modelLabel($0.model)) · \($0.sourceLabel)"
                }).joined(separator: "\n")
    }
}
