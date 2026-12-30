import SwiftUI
import AppKit

extension Notification.Name {
    static let showSkillsViewer = Notification.Name("cowcat.ai.ShowSkillsViewer")
    static let showModelServer = Notification.Name("cowcat.ai.ShowModelServer")
    static let showMobile = Notification.Name("cowcat.ai.ShowMobile")
    static let showShortcuts = Notification.Name("cowcat.ai.ShowShortcuts")
    static let showResearch = Notification.Name("cowcat.ai.ShowResearch")
    static let showRouter = Notification.Name("cowcat.ai.ShowRouter")
}

final class SkillEditor: ObservableObject {
    @Published var selectedFile: SkillConfigFile?
    @Published var text = ""
    @Published var message = ""

    func load(_ skill: SkillInfo) {
        selectedFile = skill.configFiles.first
        reload()
    }

    func select(_ file: SkillConfigFile) {
        selectedFile = file
        reload()
    }

    func reload() {
        guard let file = selectedFile else {
            text = ""
            message = ""
            return
        }
        text = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
        message = ""
    }
}

struct SkillsView: View {
    @StateObject private var store: SkillStore
    @StateObject private var editor = SkillEditor()
    private let workspaceURL: URL?
    /// Embedded in the Settings sheet (its own tab) rather than a standalone
    /// sheet: no sheet title, no Close button, no fixed minimum size.
    private let embedded: Bool
    @State private var showFinder = false

    init(workspaceURL: URL? = nil, embedded: Bool = false) {
        _store = StateObject(wrappedValue: SkillStore(workspaceURL: workspaceURL))
        self.workspaceURL = workspaceURL
        self.embedded = embedded
    }

    /// Installs land in the one skill library the loader reads: `skills/` in the
    /// app's storage directory. Nothing is installed into a workspace.
    private var installRoot: URL {
        CowcatAIPaths.skillsRoot
    }

    @Environment(\.dismiss) private var dismiss

    private var selectedSkill: SkillInfo? {
        store.skills.first { $0.id == store.selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            if embedded { embeddedHeader } else { header }
            Divider().overlay(AppTheme.border)
            HStack(spacing: 0) {
                List(selection: $store.selection) {
                    ForEach(store.skills) { skill in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(skill.displayName)
                                .font(AppTheme.Text.bodyStrong)
                            Text(skill.name + " - " + skill.source)
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        .tag(skill.id)
                    }
                }
                .frame(minWidth: 230, maxWidth: 300)
                Divider().overlay(AppTheme.border)
                detail
            }
        }
        .frame(minWidth: embedded ? 0 : 940, minHeight: embedded ? 0 : 600)
        .background(AppTheme.surface)
        .tint(AppTheme.accent)
        .onAppear {
            store.reload()
            // SkillStore selects the first skill during initialization, before
            // this view can observe a selection change. Load that initial
            // selection explicitly so its JSON editor never starts blank.
            if let skill = selectedSkill { editor.load(skill) }
        }
        .onChange(of: store.selection) { _, _ in
            if let skill = selectedSkill { editor.load(skill) }
        }
        .sheet(isPresented: $showFinder) {
            SkillFinderSheet(installRoot: installRoot) { store.reload() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            SheetTitle(systemImage: "wand.and.stars", title: "Skills")
            headerControls
            Spacer()
            Button("Refresh") { store.reload() }
            Button("Close") { dismiss() }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    /// In the Settings tab the sheet already has its title and Close button,
    /// so only the controls and the count remain.
    private var embeddedHeader: some View {
        HStack(spacing: 10) {
            headerControls
            Spacer()
            Button("Refresh") { store.reload() }
        }
        .padding(.horizontal, 2).padding(.vertical, 2)
    }

    @ViewBuilder
    private var headerControls: some View {
        Text(verbatim: TechnicalFormat.count(store.skills.count) + " installed")
            .font(AppTheme.Text.body)
            .opacity(0.7)
            // One anchor for the Settings tab probe; the outer SkillsView is a
            // container, so an identifier there would overwrite every control.
            .accessibilityIdentifier(embedded ? "settings.skills" : "skills.count")
        Button {
            showFinder = true
        } label: {
            Label("Find skills…", systemImage: "globe")
        }
        .help("Search the web for SKILL.md files and install one")
        .accessibilityIdentifier("skills.find")
        if let error = store.errorText {
            Text(error).font(AppTheme.Text.label).foregroundStyle(AppTheme.danger)
        }
    }

    /// Library- or home-relative display: absolute storage paths never appear
    /// on screen (or in a screenshot). Resolve /tmp -> /private/tmp and similar
    /// links so the app-owned root comparison works on macOS.
    private func shortPath(_ path: String) -> String {
        let root = CowcatAIPaths.skillsRoot.resolvingSymlinksInPath().path
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if resolved.hasPrefix(root + "/") {
            return "skills/" + resolved.dropFirst(root.count + 1)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return resolved.hasPrefix(home) ? "~" + resolved.dropFirst(home.count) : resolved
    }

    /// A skill that came from LM Studio is shown, never changed. When it is
    /// fully compatible we offer to copy it into cowcat.ai' own library and leave
    /// the original where it is.
    @ViewBuilder
    private func courtesyNotice(_ skill: SkillInfo) -> some View {
        if skill.source == "lmstudio" {
            // Empty problems == compatible. (The first version of this line had
            // the polarity backwards and disabled every valid skill.)
            let problems = SkillMarketplace.validate(
                name: skill.name, description: skill.description,
                text: (try? String(contentsOf: URL(fileURLWithPath: skill.id),
                                   encoding: .utf8)) ?? "")
            let compatible = problems.isEmpty
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundStyle(AppTheme.textTertiary)
                VStack(alignment: .leading, spacing: 6) {
                    Text("LM Studio source (read-only; cowcat.ai never modifies or deletes it).")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                    HStack(spacing: 8) {
                        Button("Copy to cowcat.ai") {
                            copy(skill)
                        }
                        .disabled(!compatible)
                        .help(compatible
                              ? "Copy this skill into the cowcat.ai skill library"
                              : "This skill is missing front-matter fields, so it is not copied")
                        .accessibilityIdentifier("skills.copy-to-cowcat_ai")
                        if !compatible {
                            Text("not compatible").font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.warn)
                        }
                    }
                }
            }
        }
    }

    private func copy(_ skill: SkillInfo) {
        let fm = FileManager.default
        let target = SkillStore.cowcatAIRoot().appendingPathComponent(skill.name,
                                                                    isDirectory: true)
        do {
            try fm.createDirectory(at: SkillStore.cowcatAIRoot(),
                                   withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                editor.message = "cowcat.ai already has a skill named \(skill.name)."
            } else {
                try fm.copyItem(at: skill.folder, to: target)
                editor.message = "Copied \(skill.name) to cowcat.ai. The LM Studio copy is untouched."
            }
            store.reload()
        } catch {
            editor.message = "Copy failed: \(error.localizedDescription)"
        }
    }

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let skill = selectedSkill {
                    Text(skill.displayName).font(AppTheme.Text.title)
                    Text(shortPath(skill.id))
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textSecondary)
                        .textSelection(.enabled)

                    Text(skill.description)
                        .font(AppTheme.Text.body)
                        .fixedSize(horizontal: false, vertical: true)

                    courtesyNotice(skill)

                    Divider().overlay(AppTheme.border)

                    Toggle("Agent auto-invocation", isOn: Binding(
                        get: { !skill.disableModelInvocation },
                        set: { store.setModelInvocation(skill, enabled: $0) }))
                    Text("Off: models invoke this skill only when explicitly triggered.")
                        .font(AppTheme.Text.micro).foregroundStyle(AppTheme.textSecondary)
                    Toggle("User-invocable (@name)", isOn: Binding(
                        get: { skill.userInvocable },
                        set: { store.setUserInvocable(skill, enabled: $0) }))
                    Text("Allows manual invocation with @.")
                        .font(AppTheme.Text.micro).foregroundStyle(AppTheme.textSecondary)

                    Divider().overlay(AppTheme.border)

                    if skill.configFiles.isEmpty {
                        Text("No editable JSON settings for this skill.")
                            .font(AppTheme.Text.body)
                            .foregroundStyle(AppTheme.textSecondary)
                    } else {
                        HStack {
                            Text("Settings file").font(AppTheme.Text.labelStrong)
                            Picker("", selection: Binding(
                                get: { editor.selectedFile ?? skill.configFiles[0] },
                                set: { editor.select($0) })) {
                                ForEach(skill.configFiles) { file in
                                    Text(file.name).tag(file)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 220)
                            Spacer()
                            Button("Reload") { editor.reload() }
                            Button("Save") {
                                guard let file = editor.selectedFile else { return }
                                if let error = store.saveConfig(file, text: editor.text) {
                                    editor.message = "Error: " + error
                                } else {
                                    editor.message = "Saved"
                                }
                            }
                        }
                        if !editor.message.isEmpty {
                            Text(editor.message)
                                .font(AppTheme.Text.label)
                                .foregroundStyle(editor.message.hasPrefix("Error") ? AppTheme.danger : AppTheme.ok)
                        }
                        EditableTextView(text: $editor.text)
                            .frame(minHeight: 260)
                            .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.chip)
                                .stroke(AppTheme.border, lineWidth: 1))
                        Text("Validated before write; invalid JSON is rejected.")
                            .font(AppTheme.Text.micro).foregroundStyle(AppTheme.textSecondary)
                    }
                } else {
                    Text("Select a skill").foregroundStyle(AppTheme.textSecondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Find skills online

/// Search the web for SKILL.md files and install one, with the source and hash
/// in front of the user before anything is written.
struct SkillFinderSheet: View {
    let installRoot: URL
    let onInstalled: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var busy = false
    @State private var candidates: [SkillMarketplace.Candidate] = []
    @State private var notes: [String] = []
    @State private var message = ""
    @State private var pending: SkillMarketplace.Candidate?
    @State private var reviewing: SkillMarketplace.Candidate?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetTitle(systemImage: "globe", title: "Find skills")
            Text("Skills are instructions injected into the model's context. Review before installing; nothing executes "
                 + "automatically. Only SKILL.md is installed; referenced scripts and data files are not.")
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textSecondary)

            HStack(spacing: 8) {
                TextField("Search, or paste a github.com skill URL", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await search() } }
                    .accessibilityIdentifier("skills.find.query")
                Button(busy ? "Searching…" : "Search") { Task { await search() } }
                    .disabled(busy || query.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("skills.find.search")
            }

            if !message.isEmpty {
                Text(message).font(AppTheme.Text.label).foregroundStyle(AppTheme.danger)
            }

            List(candidates) { candidate in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(candidate.name).font(AppTheme.Text.bodyStrong)
                        Text(candidate.host).font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                        Spacer()
                        Button("Install…") {
                            if candidate.secondary.isEmpty {
                                pending = candidate
                            } else {
                                reviewing = candidate
                            }
                        }
                        .accessibilityIdentifier("skills.find.install.\(candidate.name)")
                    }
                    Text(candidate.description)
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textSecondary)
                    Text(candidate.rawURL.absoluteString)
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
                .padding(.vertical, 3)
            }
            .frame(minHeight: 220)

            ForEach(Array(notes.prefix(4).enumerated()), id: \.offset) { _, note in
                Text(note).font(AppTheme.Text.micro).foregroundStyle(AppTheme.textTertiary)
            }

            HStack {
                Text(verbatim: "Installs into \(installRoot.lastPathComponent)/")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
                Spacer()
                Button("Close") { dismiss() }
            }
        }
        .padding(16)
        .frame(minWidth: 640, minHeight: 480)
        .background(AppTheme.surface)
        .sheet(item: $reviewing) { candidate in
            SecondaryFilesApproval(candidate: candidate) {
                reviewing = nil
                pending = candidate
            } onCancel: {
                reviewing = nil
            }
        }
        .confirmationDialog(
            "Install \(pending?.name ?? "skill")?",
            isPresented: Binding(get: { pending != nil },
                                 set: { if !$0 { pending = nil } }),
            presenting: pending) { candidate in
            Button("Install") { install(candidate) }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { candidate in
            Text("Source: \(candidate.rawURL.absoluteString)\nSHA-256: \(candidate.sha256.prefix(16))…\n\nA skill is instructions a model will follow; install only trusted sources.")
        }
    }

    private func search() async {
        busy = true
        message = ""
        notes = []
        defer { busy = false }
        let typed = query.trimmingCharacters(in: .whitespaces)
        if let url = URL(string: typed), url.scheme != nil {
            guard let raw = SkillMarketplace.rawURL(for: url) else {
                candidates = []
                message = SkillMarketplace.Failure
                    .unsupportedURL(url.absoluteString).localizedDescription
                return
            }
            do {
                candidates = [try await SkillMarketplace.fetch(rawURL: raw,
                                                               sourcePage: url.absoluteString)]
            } catch {
                candidates = []
                message = error.localizedDescription
            }
            return
        }
        let found = await SkillMarketplace.search(query)
        candidates = found.candidates
        notes = found.notes
    }

    private func install(_ candidate: SkillMarketplace.Candidate) {
        do {
            try SkillMarketplace.install(candidate, into: installRoot)
            pending = nil
            message = ""
            onInstalled()
            dismiss()
        } catch {
            message = error.localizedDescription
            pending = nil
        }
    }
}


// MARK: - Secondary files approval

/// A visible, blocking modal: a skill whose instructions point at other files
/// (scripts, data) is asking for more trust than "read this markdown". Nothing
/// is installed until the user says so, and the files themselves are still not
/// downloaded — this is about trusting the instructions, not fetching payloads.
struct SecondaryFilesApproval: View {
    let candidate: SkillMarketplace.Candidate
    let onApprove: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(AppTheme.warn)
                Text("This skill expects \(candidate.secondary.count) more file\(candidate.secondary.count == 1 ? "" : "s")")
                    .font(AppTheme.Text.heading)
            }
            Text("Instructions reference files not included in this download. They are not installed; "
                 + "the model may attempt to fetch them later.")
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(candidate.secondary, id: \.self) { path in
                        Text(path).font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.accent)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .padding(8)
            .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))

            Text("Source: \(candidate.rawURL.absoluteString)")
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
                .lineLimit(1).truncationMode(.middle)

            HStack {
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Install anyway: I trust these") { onApprove() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("skills.find.approve-secondary")
            }
        }
        .padding(18)
        .frame(width: 520)
        .background(AppTheme.surface)
    }
}
