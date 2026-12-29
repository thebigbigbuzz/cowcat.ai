import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension Notification.Name {
    static let showMarkdownViewer = Notification.Name("cowcat.ai.ShowMarkdownViewer")
    static let showSettingsSheet = Notification.Name("cowcat.ai.ShowSettings")
}

struct MarkdownFile: Identifiable, Hashable {
    let id: String       // absolute path
    let url: URL

    var name: String { url.lastPathComponent }
}

/// Scans the workspace for markdown files and renders one at a time with the
/// app's own MarkdownRenderer, shown in a read-only NSTextView.
final class MarkdownLibrary: ObservableObject {
    @Published var files: [MarkdownFile] = []
    @Published var selection: String? {
        didSet { loadCurrent() }
    }
    @Published var current: NSAttributedString?
    @Published var currentTitle = "Select a markdown file"
    @Published var errorText: String?

    let workspace: URL

    init(workspace: URL) {
        self.workspace = workspace
        reload()
    }

    // MARK: - Scanning

    static func scanFiles(workspace: URL) -> [MarkdownFile] {
        let fm = FileManager.default
        let skipDirectories: Set<String> = [".git", ".build", CowcatAIPaths.workspaceStateFolderName,
                                            "node_modules", "DerivedData", ".output"]
        guard let enumerator = fm.enumerator(
            at: workspace, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var found: [MarkdownFile] = []
        for case let url as URL in enumerator {
            if skipDirectories.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let ext = url.pathExtension.lowercased()
            guard ext == "md" || ext == "markdown" else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            guard (values?.fileSize ?? 0) <= 2_000_000 else { continue }
            found.append(MarkdownFile(id: url.path, url: url))
            if found.count >= 200 { break }
        }
        return found.sorted { $0.id < $1.id }
    }

    func reload() {
        files = Self.scanFiles(workspace: workspace)
        if selection == nil || !files.contains(where: { $0.id == selection }) {
            selection = files.first?.id
        } else {
            loadCurrent()
        }
    }

    // MARK: - Loading

    private func loadCurrent() {
        guard let id = selection,
              let file = files.first(where: { $0.id == id }) else {
            current = nil
            currentTitle = "Select a markdown file"
            return
        }
        currentTitle = file.name
        do {
            let text = try String(contentsOf: file.url, encoding: .utf8)
            current = MarkdownRenderer.attributed(from: text)
            errorText = nil
        } catch {
            current = NSAttributedString(
                string: "Could not read file: \(error.localizedDescription)",
                attributes: [.font: NSFont.systemFont(ofSize: 16.8),
                             .foregroundColor: AppTheme.danger])
            errorText = error.localizedDescription
        }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        var types: [UTType] = [.plainText]
        if let md = UTType(filenameExtension: "md") { types.append(md) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let file = MarkdownFile(id: url.path, url: url)
        if !files.contains(where: { $0.id == file.id }) {
            files.append(file)
            files.sort { $0.id < $1.id }
        }
        selection = file.id
    }
}

struct MarkdownViewerView: View {
    @StateObject private var library: MarkdownLibrary
    @Environment(\.dismiss) private var dismiss

    init(workspace: URL) {
        _library = StateObject(wrappedValue: MarkdownLibrary(workspace: workspace))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SheetTitle(systemImage: "doc.text.magnifyingglass",
                           title: "Markdown Viewer")
                Text(library.currentTitle)
                    .font(AppTheme.Text.body)
                    .opacity(0.7)
                Spacer()
                Button("Open...") { library.openPanel() }
                Button("Reload") { library.reload() }
                Button("Close") { dismiss() }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider().overlay(AppTheme.border)
            HStack(spacing: 0) {
                List(selection: $library.selection) {
                    ForEach(library.files) { file in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.name).font(AppTheme.Text.bodyStrong)
                            Text(file.url.deletingLastPathComponent().lastPathComponent)
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        .tag(file.id)
                    }
                }
                .frame(minWidth: 190, maxWidth: 260)
                Divider().overlay(AppTheme.border)
                Group {
                    if let attributed = library.current {
                        MarkdownTextView(attributed: attributed)
                    } else {
                        Text("No markdown files in this workspace.\nUse Open... to pick one.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(AppTheme.textSecondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(minWidth: 780, minHeight: 520)
        .background(AppTheme.surface)
        .tint(AppTheme.accent)
    }
}

/// Read-only AppKit text view so the MarkdownRenderer attributed string
/// (fonts, colors, paragraph styles) renders exactly as authored.
struct MarkdownTextView: NSViewRepresentable {
    let attributed: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.verticalScroller?.controlSize = .small
        // R8.1: chrome surfaces come from the AppTheme token sheet, not
        // local hex literals.
        scrollView.drawsBackground = true
        scrollView.backgroundColor = AppTheme.surface.nsColor
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = AppTheme.surface.nsColor
        textView.selectedTextAttributes = [
            .backgroundColor: AppTheme.selection.nsColor,
            .foregroundColor: AppTheme.textPrimary.nsColor,
        ]
        textView.textContainerInset = NSSize(width: 14, height: 10)
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.textStorage?.setAttributedString(attributed)
        textView.scrollToBeginningOfDocument(nil)
    }
}
