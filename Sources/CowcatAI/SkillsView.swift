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

    init(workspaceURL: URL? = nil) {
        _store = StateObject(wrappedValue: SkillStore(workspaceURL: workspaceURL))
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
                                .font(.system(size: 12, weight: .semibold))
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
    }

    private var header: some View {
        HStack(spacing: 10) {
            SheetTitle(systemImage: "wand.and.stars", title: "Skills")
            Text(verbatim: TechnicalFormat.count(store.skills.count) + " installed")
                .font(AppTheme.Text.body)
                .opacity(0.7)
            if let error = store.errorText {
                Text(error).font(.system(size: 11)).foregroundStyle(.red)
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

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let skill = selectedSkill {
                    Text(skill.displayName).font(.system(size: 16, weight: .bold))
                    Text(shortPath(skill.id))
                        .font(AppTheme.Text.label)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    Text(skill.description)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)

                    Divider().overlay(Color.white.opacity(0.15))

                    Toggle("Agent auto-invocation", isOn: Binding(
                        get: { !skill.disableModelInvocation },
                        set: { store.setModelInvocation(skill, enabled: $0) }))
                    Text("When off, agents only use this skill when explicitly triggered.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    Toggle("User-invocable (@name)", isOn: Binding(
                        get: { skill.userInvocable },
                        set: { store.setUserInvocable(skill, enabled: $0) }))
                    Text("Controls whether the skill can be triggered manually with @.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)

                    Divider().overlay(Color.white.opacity(0.15))

                    if skill.configFiles.isEmpty {
                        Text("No editable JSON settings for this skill.")
                            .font(AppTheme.Text.body)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("Settings file").font(.system(size: 11, weight: .semibold))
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
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.2), lineWidth: 1))
                        Text("JSON is validated before writing; invalid edits are rejected.")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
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
