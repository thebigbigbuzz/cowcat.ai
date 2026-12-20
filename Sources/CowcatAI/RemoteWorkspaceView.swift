import SwiftUI
import AppKit

/// Browser/editor for a remote LmStudio machine workspace over SSH.
final class RemoteBrowser: ObservableObject {
    let config: SSHConfig
    private let client: SSHClient
    private let queue = DispatchQueue(label: "cowcat_ai.remote-browser")

    @Published var path = ""              // "" = workspace root
    @Published var entries: [RemoteEntry] = []
    @Published var selection: String?
    @Published var currentFile: String?
    @Published var fileText = ""
    @Published var status = ""
    @Published var errorText: String?
    @Published var busy = false
    @Published var command = ""
    @Published var commandOutput = ""

    init(config: SSHConfig) {
        self.config = config
        self.client = SSHClient(config: config)
        refresh()
    }

    func refresh() {
        let rel = path
        busy = true
        errorText = nil
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let items = try self.client.list(rel)
                DispatchQueue.main.async {
                    self.entries = items
                    self.status = "\(self.config.label):\(self.config.root)"
                    self.busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.errorText = error.localizedDescription
                    self.busy = false
                }
            }
        }
    }

    func open(_ entryPath: String) {
        guard let entry = entries.first(where: { $0.path == entryPath }) else { return }
        if entry.isDir {
            path = entry.path
            selection = nil
            currentFile = nil
            fileText = ""
            refresh()
        } else {
            loadFile(entry.path)
        }
    }

    func up() {
        guard !path.isEmpty else { return }
        let parent = (path as NSString).deletingLastPathComponent
        let root = (try? client.resolvedRoot()) ?? ""
        path = (parent == root || parent.count < root.count) ? "" : parent
        selection = nil
        currentFile = nil
        fileText = ""
        refresh()
    }

    private func loadFile(_ absolutePath: String) {
        busy = true
        errorText = nil
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let text = try self.client.read(absolutePath)
                DispatchQueue.main.async {
                    self.currentFile = absolutePath
                    self.fileText = text
                    self.busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.errorText = error.localizedDescription
                    self.busy = false
                }
            }
        }
    }

    func reloadFile() {
        guard let file = currentFile else { return }
        loadFile(file)
    }

    func save() {
        guard let file = currentFile else { return }
        let text = fileText
        busy = true
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try self.client.write(file, content: text)
                DispatchQueue.main.async {
                    self.status = "saved \(text.utf8.count) bytes"
                    self.busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.errorText = error.localizedDescription
                    self.busy = false
                }
            }
        }
    }

    func runCommand() {
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        busy = true
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let (code, output) = try self.client.runCommand(cmd)
                DispatchQueue.main.async {
                    self.commandOutput = "exit \(code)\n" + output
                    self.busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.commandOutput = "ERROR: " + error.localizedDescription
                    self.busy = false
                }
            }
        }
    }
}

struct RemoteWorkspaceView: View {
    @StateObject private var browser: RemoteBrowser
    @Environment(\.dismiss) private var dismiss

    init(config: SSHConfig) {
        _browser = StateObject(wrappedValue: RemoteBrowser(config: config))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(AppTheme.border)
            HStack(spacing: 0) {
                List(selection: $browser.selection) {
                    ForEach(browser.entries) { entry in
                        Label(entry.name,
                              systemImage: entry.isDir ? "folder" : "doc.text")
                            .font(AppTheme.Text.body)
                            .tag(entry.path)
                    }
                }
                .frame(minWidth: 220, maxWidth: 300)
                .onChange(of: browser.selection) { _, newValue in
                    if let path = newValue { browser.open(path) }
                }
                Divider().overlay(AppTheme.border)
                editorPane
            }
            Divider().overlay(AppTheme.border)
            runner
        }
        .frame(minWidth: 920, minHeight: 580)
        .background(AppTheme.surface)
        .tint(AppTheme.accent)
    }

    private var header: some View {
        HStack(spacing: 10) {
            SheetTitle(systemImage: "folder.badge.gearshape",
                       title: "Remote Workspace")
            Text(browser.status)
                .font(AppTheme.Text.label)
                .opacity(0.75)
                .lineLimit(1)
            if browser.busy { ProgressView().controlSize(.small).tint(AppTheme.accent) }
            Spacer()
            Button { browser.up() } label: { Image(systemName: "arrow.up") }
                .help("Parent directory")
                .accessibilityLabel("Parent directory")
            Button { browser.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh")
                .accessibilityLabel("Refresh remote files")
            Button("Close") { dismiss() }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var editorPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(browser.currentFile ?? "Select a file to view or edit")
                    .font(AppTheme.Text.label)
                    .opacity(0.75)
                    .lineLimit(1)
                Spacer()
                if browser.currentFile != nil {
                    Button("Reload") { browser.reloadFile() }
                    Button("Save") { browser.save() }
                }
            }
            if let error = browser.errorText {
                Text(error)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.danger)
            }
            EditableTextView(text: $browser.fileText)
                .background(AppTheme.canvas)
                .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.chip)
                    .stroke(AppTheme.border, lineWidth: 1))
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var runner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Run a command in the remote workspace root...",
                          text: $browser.command)
                    .textFieldStyle(.roundedBorder)
                    .font(AppTheme.TerminalText.label)
                    .onSubmit { browser.runCommand() }
                Button("Run") { browser.runCommand() }
                    .disabled(browser.command.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
            }
            ScrollView {
                Text(browser.commandOutput.isEmpty ? " " : browser.commandOutput)
                    .font(AppTheme.TerminalText.label)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 110)
            .background(AppTheme.canvas, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.chip)
                .stroke(AppTheme.border, lineWidth: 1))
        }
        .padding(10)
    }
}

/// Editable, monospaced NSTextView bound to a SwiftUI string.
struct EditableTextView: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var binding: Binding<String>
        init(text: Binding<String>) { binding = text }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            binding.wrappedValue = view.string
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .black
        let textView = NSTextView()
        textView.isEditable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = true
        textView.backgroundColor = .black
        textView.textColor = .white
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.delegate = context.coordinator
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
    }
}
