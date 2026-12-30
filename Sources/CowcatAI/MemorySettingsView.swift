import AppKit
import SwiftUI

/// Settings → Connectors: the master-memory store, its health, and the operations
/// that keep it honest (validate, compact, back up, sync). Reads the same
/// `MasterMemory` API the tools use, so what the user sees is what the agents get.
extension MemorySettingsView {
    /// Offscreen render used by `--memory-settings-render` and by anyone who
    /// wants to see the tab without opening the app (no display required).
    @MainActor
    static func renderPNG(to path: String, width: CGFloat = 760, height: CGFloat = 700) -> Bool {
        // AppKit hosting view, not ImageRenderer: the latter does not lay out
        // ScrollView content or AppKit controls, which is most of this tab.
        let content = MemorySettingsView()
            .frame(width: width, height: height)
            .background(AppTheme.surface)
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}

struct MemorySettingsView: View {
    @State private var report = ""
    @State private var busy = false
    @State private var query = ""
    @State private var notes: [(slug: String, description: String, type: String)]
    @State private var due: [(slug: String, due: String)]
    @State private var masterAllowed =
        MemoryAccess.masterAllowed(MemoryAccess.activeWorkspaceURL)

    init() {
        // Preload so the first frame is already correct (and an offscreen render
        // shows real content, since onAppear never fires there).
        _notes = State(initialValue: MasterMemory.notes())
        _due = State(initialValue: MasterMemory.dueNotes())
    }

    private var store: URL { MasterMemory.root }
    private var installed: Bool { MasterMemory.isInstalled }

    private var indexLine: String {
        guard let text = MasterMemory.indexText() else { return "not installed" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(lines) lines · \(text.utf8.count) bytes (soft \(MasterMemory.softIndexLines)/\(MasterMemory.softIndexBytes), hard \(MasterMemory.hardIndexLines)/\(MasterMemory.hardIndexBytes))"
    }

    private var otherGranted: Int {
        MemoryAccess.grantedWorkspaces()
            .filter { $0 != MemoryAccess.key(for: MemoryAccess.activeWorkspaceURL) }
            .count
    }

    private var workspaceNoteCount: Int {
        MasterMemory.notes(in: MemoryAccess.workspaceStore()).count
    }

    private var filtered: [(slug: String, description: String, type: String)] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return notes }
        return notes.filter {
            $0.slug.contains(needle) || $0.description.lowercased().contains(needle)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionHeader(title: "Workspace memory")
                    .accessibilityIdentifier("settings.memory")
                SettingsRow(label: "Workspace") {
                    Text(MemoryAccess.activeWorkspaceURL.path)
                        .font(AppTheme.Text.label)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Reveal in Finder") {
                        let store = MemoryAccess.workspaceStore()
                        try? FileManager.default.createDirectory(at: store,
                                                                 withIntermediateDirectories: true)
                        NSWorkspace.shared.open(store)
                    }
                }
                SettingsRow(label: "Store") {
                    Text("\(MemoryAccess.workspacesFolderName)/\(MemoryAccess.workspaceFolderName(for: MemoryAccess.activeWorkspaceURL))/ · \(workspaceNoteCount) notes")
                        .font(AppTheme.Text.label)
                        .lineLimit(1).truncationMode(.middle)
                }
                SettingsRow(label: "Master access") {
                    Toggle("Allow this workspace", isOn: $masterAllowed)
                        .toggleStyle(.switch)
                        .font(AppTheme.Text.label)
                        .accessibilityLabel("Allow this workspace")
                        .accessibilityIdentifier("settings.memory.allowWorkspace")
                        .onChange(of: masterAllowed) { _, allowed in
                            MemoryAccess.setMasterAllowed(
                                allowed, for: MemoryAccess.activeWorkspaceURL)
                            refresh()
                        }
                }
                if otherGranted > 0 {
                    SettingsRow(label: "Also allowed") {
                        Text(otherGranted == 1 ? "1 other workspace"
                                               : "\(otherGranted) other workspaces")
                            .font(AppTheme.Text.label)
                    }
                }
                SettingsNote("All memory lives under ~/Documents/Master-Memory: master notes "
                             + "and MEMORY.md at its root, and each workspace's private store "
                             + "in a folder under workspaces/. Each workspace starts without "
                             + "access to master memory. This switch grants one workspace: every "
                             + "agent and model running in it - local, LAN or cloud - then shares "
                             + "the master store. Other workspaces are unaffected until granted "
                             + "here. Unencrypted PII is never stored.")
            }

            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionHeader(title: "Master memory")
                SettingsRow(label: "Folder") {
                    Text(store.path)
                        .font(AppTheme.Text.label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Reveal in Finder") { NSWorkspace.shared.open(store) }
                        .disabled(!installed)
                }
                SettingsRow(label: "Index") { Text(indexLine).font(AppTheme.Text.label) }
                SettingsRow(label: "Notes") {
                    Text("\(notes.count) notes · \(due.count) due for review")
                        .font(AppTheme.Text.label)
                }
                if !installed {
                    SettingsNote("No store at this path. The app reads and writes "
                                 + "skills independently of memory, so nothing else is affected.")
                }
            }

            HStack(spacing: 8) {
                Button("Validate") { run("validate") }
                    .accessibilityIdentifier("settings.memory.validate")
                Button("Compaction report") { run("compact") }
                    .accessibilityIdentifier("settings.memory.compact")
                Button("Back up now") { runScript("~/.local/bin/memory-backup.sh") }
                    .accessibilityIdentifier("settings.memory.backup")
                Button("Sync with mini") { runScript("~/.local/bin/memory-sync.sh") }
                    .accessibilityIdentifier("settings.memory.sync")
                if busy { ProgressView().controlSize(.small) }
            }
            .disabled(!installed || busy)

            if !report.isEmpty {
                ScrollView {
                    Text(report)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(minHeight: 60, maxHeight: 120)
                .padding(8)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 6))
            }

            if !due.isEmpty {
                SettingsSectionHeader(title: "Due for review")
                ForEach(due, id: \.slug) { item in
                    HStack(spacing: 8) {
                        Text(item.slug).font(AppTheme.Text.labelStrong)
                        Text("review was due \(item.due)")
                            .font(AppTheme.Text.label)
                            .foregroundStyle(AppTheme.warn)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { open(item.slug) }
                    .help("Open \(item.slug).md")
                }
            }

            SettingsSectionHeader(title: "Notes")
            TextField("filter notes", text: $query)
                .textFieldStyle(.roundedBorder)
                .font(AppTheme.Text.label)
                .frame(width: 260)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(filtered, id: \.slug) { note in
                        HStack(spacing: 8) {
                            Text(note.type)
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                                .lineLimit(1)
                                .frame(width: 92, alignment: .leading)
                            Text(note.slug).font(AppTheme.Text.labelStrong)
                            Text(note.description)
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.textSecondary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { open(note.slug) }
                        .help("Open \(note.slug).md")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 220)
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        notes = MasterMemory.notes()
        due = MasterMemory.dueNotes()
        masterAllowed = MemoryAccess.masterAllowed(MemoryAccess.activeWorkspaceURL)
    }

    private func open(_ slug: String) {
        NSWorkspace.shared.open(MasterMemory.noteURL(slug))
    }

    private func run(_ what: String) {
        report = what == "validate"
            ? (MasterMemory.validate().isEmpty ? "clean: no lint findings"
                : MasterMemory.validate().joined(separator: "\n"))
            : MasterMemory.compactReport()
        refresh()
    }

    private func runScript(_ path: String) {
        busy = true
        report = ""
        let expanded = (path as NSString).expandingTildeInPath
        DispatchQueue.global(qos: .userInitiated).async {
            var text: String
            if FileManager.default.isExecutableFile(atPath: expanded) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: expanded)
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                    process.waitUntilExit()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    text = String(decoding: data, as: UTF8.self)
                    if text.isEmpty { text = "done (exit \(process.terminationStatus))" }
                } catch {
                    text = "could not run \(expanded): \(error.localizedDescription)"
                }
            } else {
                text = "\(expanded) is not installed on this machine"
            }
            DispatchQueue.main.async {
                report = text
                busy = false
                refresh()
            }
        }
    }
}
