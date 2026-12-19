import AppKit
import SwiftUI

/// Mobile chat: start and stop the one phone session from the app.
///
/// The conversation itself stays on the terminal (SSH + screen); this pane
/// shows what is running, which folder it serves, and the command to attach
/// from a phone. All session rules live in Mobile/wsk.py, so the skill and
/// this pane cannot disagree.
struct MobileView: View {
    let workspace: URL
    let workspaceIsLocal: Bool

    @ObservedObject private var session = MobileSession.shared
    @Environment(\.dismiss) private var dismiss

    private var running: Bool { session.state.running }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetTitle(systemImage: "iphone", title: "Mobile chat")
            statusRow

            if running {
                runningDetails
            } else {
                stoppedDetails
            }

            Divider()
            modelRow
            actionRow

            if let error = session.lastError {
                Text(error)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("One session system-wide, held by a lock in ~/.wsk. The chat "
                 + "runs in a detached screen window, so it survives quitting "
                 + "cowcat.ai. Type @mobile in the chat to stop it.")
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .frame(width: 520, alignment: .leading)
        .background(AppTheme.surface)
        .task { await poll() }
    }

    // MARK: - Sections

    private var statusRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(running ? Color.green : AppTheme.textTertiary)
                .frame(width: 8, height: 8)
            Text(running ? "Running" : "Stopped")
                .font(AppTheme.Text.heading)
            if session.busy {
                ProgressView().controlSize(.small)
            }
            Spacer()
            if let version = session.state.version {
                Text(verbatim: "client v\(version)")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }

    private var runningDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            detail("folder", session.state.workspace ?? workspace.path)
            if let model = session.state.model {
                detail("model", model)
            }
            if let since = session.state.since {
                detail("since", since)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Attach from your phone (SSH with Remote Login enabled)")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
                HStack(spacing: 8) {
                    Text(verbatim: session.state.ssh ?? "ssh <user>@<host> -t screen -r wsk-mobile")
                        .font(AppTheme.Text.label)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            session.state.ssh ?? "", forType: .string)
                    }
                    .font(AppTheme.Text.label)
                }
                .padding(8)
                .background(AppTheme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
            }
        }
    }

    private var stoppedDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            detail("folder", workspace.path)
            if !workspaceIsLocal {
                Text("The active workspace is not on this Mac. Switch to a "
                     + "local workspace to serve it to your phone.")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !session.isAvailable {
                Text("Mobile/wsk.py is missing from this build.")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(.red)
            }
        }
    }

    private var modelRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Model")
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
            TextField("workspace default", text: $session.model)
                .textFieldStyle(.roundedBorder)
                .frame(width: 340)
                .disabled(running)
            Text("Leave blank to use the model already saved for this folder.")
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button("Start") {
                Task { await session.start(workspace: workspace) }
            }
            .disabled(running || session.busy || !workspaceIsLocal || !session.isAvailable)

            Button("Stop") {
                Task { await session.stop() }
            }
            .disabled(!running || session.busy)

            Button("Refresh") {
                Task { await session.refresh() }
            }
            .disabled(session.busy)
            Spacer()
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
                .frame(width: 44, alignment: .leading)
            Text(value)
                .font(AppTheme.Text.label)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    // MARK: - State polling

    private func poll() async {
        await session.refresh()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return }
            await session.refresh()
        }
    }
}
