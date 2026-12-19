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
    @State private var showFinder = false

    init(workspaceURL: URL? = nil) {
        _store = StateObject(wrappedValue: SkillStore(workspaceURL: workspaceURL))
        self.workspaceURL = workspaceURL
    }

    /// Online installs land in the workspace's `skills/` so they stay reviewable
    /// with the project; a global install is a deliberate second step.
    private var installRoot: URL {
        if let workspaceURL {
            return workspaceURL.appendingPathComponent("skills", isDirectory: true)
        }
        // No workspace: install into cowcat.ai' own visible library.
        return SkillStore.cowcatAIRoot()
    }

    @Environment(\.dismiss) private var dismiss

    private var selectedSkill: SkillInfo? {
        store.skills.first { $0.id == store.selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.2))
            HStack(spacing: 0) {
                List(selection: $store.selection) {
                    ForEach(store.skills) { skill in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(skill.displayName)
                                .font(AppTheme.Text.bodyStrong)
                            Text(skill.name + " - " + skill.source)
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(.secondary)
                        }
                        .tag(skill.id)
                    }
                }
                .frame(minWidth: 230, maxWidth: 300)
                Divider().overlay(Color.white.opacity(0.2))
                detail
            }
        }
        .frame(minWidth: 940, minHeight: 600)
        .background(AppTheme.surface)
        .tint(AppTheme.accent)
        .onAppear { store.reload() }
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
            Text(verbatim: TechnicalFormat.count(store.skills.count) + " installed")
                .font(AppTheme.Text.body)
                .opacity(0.7)
            Button {
                showFinder = true
            } label: {
                Label("Find skills…", systemImage: "globe")
            }
            .help("Search the web for SKILL.md files and install one")
            .accessibilityIdentifier("skills.find")
            if let error = store.errorText {
                Text(error).font(AppTheme.Text.label).foregroundStyle(.red)
            }
            Spacer()
            Button("Refresh") { store.reload() }
            Button("Close") { dismiss() }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    /// Home-relative display: a user's home path must never appear on screen
    /// (or in a screenshot).
    private func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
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
                    Text("Read from LM Studio as a courtesy. cowcat.ai never modifies or removes it.")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                    HStack(spacing: 8) {
                        Button("Copy to cowcat.ai") {
                            copy(skill)
                        }
                        .disabled(!compatible)
                        .help(compatible
                              ? "Copy this skill into ~/Documents/cowcat.ai/Skills"
                              : "This skill is missing front-matter fields, so it is not copied")
                        .accessibilityIdentifier("skills.copy-to-cowcat_ai")
                        if !compatible {
                            Text("not compatible").font(AppTheme.Text.micro)
                                .foregroundStyle(.orange)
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
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    Text(skill.description)
                        .font(AppTheme.Text.body)
                        .fixedSize(horizontal: false, vertical: true)

                    courtesyNotice(skill)

                    Divider().overlay(Color.white.opacity(0.15))

                    Toggle("Agent auto-invocation", isOn: Binding(
                        get: { !skill.disableModelInvocation },
                        set: { store.setModelInvocation(skill, enabled: $0) }))
                    Text("When off, agents only use this skill when explicitly triggered.")
                        .font(AppTheme.Text.micro).foregroundStyle(.secondary)
                    Toggle("User-invocable (@name)", isOn: Binding(
                        get: { skill.userInvocable },
                        set: { store.setUserInvocable(skill, enabled: $0) }))
                    Text("Controls whether the skill can be triggered manually with @.")
                        .font(AppTheme.Text.micro).foregroundStyle(.secondary)

                    Divider().overlay(Color.white.opacity(0.15))

                    if skill.configFiles.isEmpty {
                        Text("No editable JSON settings for this skill.")
                            .font(AppTheme.Text.body)
                            .foregroundStyle(.secondary)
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
                                .foregroundStyle(editor.message.hasPrefix("Error") ? .red : .green)
                        }
                        EditableTextView(text: $editor.text)
                            .frame(minHeight: 260)
                            .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.chip)
                                .stroke(Color.white.opacity(0.2), lineWidth: 1))
                        Text("JSON is validated before writing; invalid edits are rejected.")
                            .font(AppTheme.Text.micro).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Select a skill").foregroundStyle(.secondary)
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
            Text("A skill is instructions a model will follow. Read it before installing; nothing here runs "
                 + "automatically. Only SKILL.md is installed — a skill that needs bundled scripts or data "
                 + "files will not have them.")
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
                Text(message).font(AppTheme.Text.label).foregroundStyle(.red)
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
            Text("Source: \(candidate.rawURL.absoluteString)\nSHA-256: \(candidate.sha256.prefix(16))…\n\nOnly install skills you trust: a skill is text a model will follow.")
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
                    .foregroundStyle(.orange)
                Text("This skill expects \(candidate.secondary.count) more file\(candidate.secondary.count == 1 ? "" : "s")")
                    .font(AppTheme.Text.heading)
            }
            Text("The instructions reference files that are **not** part of this download. "
                 + "They will not be installed, and the model may try to find or fetch them later.")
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
                Button("Install anyway — I trust these") { onApprove() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("skills.find.approve-secondary")
            }
        }
        .padding(18)
        .frame(width: 520)
        .background(AppTheme.surface)
    }
}
