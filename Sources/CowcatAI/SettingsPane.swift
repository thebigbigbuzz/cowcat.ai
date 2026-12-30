import SwiftUI
import AppKit

final class SettingsDraft: ObservableObject {
    @Published var url = ""
    @Published var wsName = ""
    @Published var wsURL = ""
    @Published var sshName = ""
    @Published var sshUser = ""
    @Published var sshHost = ""
    @Published var sshPort = "22"
    @Published var sshRoot = "~"
}

/// Secondary sheets Settings can open once it closes itself.
enum SettingsTool {
    case markdown
    case shortcuts
    case remoteFiles
}

/// Tabs in the native Settings scene, one per section group.
/// U2 Task 4a (R5.2): six panes. API keys stay inside Models and the
/// workspace list inside General (unchanged). Memory folded into
/// Connectors; Version folded into General (both remain reachable).
enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case models = "Models"
    case connectors = "Connectors"
    case dispatcher = "Dispatcher"
    case tools = "Tools"
    case skills = "Skills"

    var id: String { rawValue }
}

/// A category of provider keys shown in the Settings API Keys tab.
struct APIKeyGroup: Identifiable {
    let id: String
    let title: String
    let entries: [RouterClient.APIKeyEntry]
}

struct SettingsView: View {
    @State private var apiKeyField = ""
    /// Which provider the key field saves to. Each provider has its own slot in
    /// the dispatcher config, so choosing DeepInfra here can never overwrite
    /// the Gemini key.
    @State private var keyProvider = APIKeyStore.defaultProvider
    @State private var crtStyle = CRTStyle.current
    @State private var keyStatus: APIKeyStore.Status?
    @State private var canImportKey = false
    @ObservedObject private var toolPrefs = ToolPreferences.shared
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @ObservedObject private var fontPrefs = FontPreferences.shared
    @ObservedObject var panes: PaneStore
    @ObservedObject var discovery: DiscoveryStore
    let tab: SettingsTab
    let openTool: (SettingsTool) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft = SettingsDraft()
    @State private var keyEntries: [RouterClient.APIKeyEntry] = []
    @State private var keyListUnavailable = false
    @State private var showKeyValues = false
    /// Result line from the last provider scan (Settings → Models → Refresh).
    @State private var keyScanNote = ""
    /// Inline validation for the Settings footer/workspace forms. Previously
    /// an invalid URL dismissed the sheet and an invalid add cleared the
    /// fields while the error sat behind the modal where nobody could see it.
    @State private var serverURLError: String?
    @State private var workspaceFormError: String?
    /// Per-class daily token cap switches read from and written to the
    /// dispatcher's `bounds` command (Settings → Dispatcher).
    @State private var dailyTokenCaps = DailyTokenCaps.allOn
    @State private var dailyTokenCapsAvailable = true
    @State private var dailyTokenCapsNote = ""
    /// Serialize writes and let only the newest operation update the controls.
    /// Otherwise an earlier bounds read can snap a newer toggle back and drop
    /// the user's next click while the router has already accepted the write.
    @State private var dailyTokenCapRevision = 0
    @State private var dailyTokenCapWrite: Task<Void, Never>?

    private var chat: ChatModel { panes.primary }

    private var keyProviderOptions: [APIKeyStore.Provider] {
        APIKeyStore.providers(from: keyEntries)
    }

    private var selectedKeyEntry: RouterClient.APIKeyEntry? {
        if keyProvider == APIKeyStore.defaultProvider {
            return keyEntries.first { $0.id == "gemini" && $0.category == "gemini" }
        }
        return keyEntries.first { $0.id == keyProvider && $0.category != "gemini" }
    }

    private var keyProviderName: String {
        selectedKeyEntry?.name
            ?? keyProviderOptions.first { $0.id == keyProvider }?.name
            ?? "Google Gemini"
    }

    private var keyPlaceholder: String { "paste \(keyProviderName) key" }

    private var keyStored: Bool {
        if let entry = selectedKeyEntry { return entry.configured }
        return keyProvider == APIKeyStore.defaultProvider
            ? (keyStatus?.configured ?? false) : false
    }

    private var keyStatusText: String {
        if let entry = selectedKeyEntry {
            if entry.source == "env" {
                return "\(entry.name): key from \(entry.envVar ?? "environment")"
            }
            return entry.configured
                ? "\(entry.name): key stored for the dispatcher"
                : "\(entry.name): no key stored - add one above"
        }
        guard keyProvider == APIKeyStore.defaultProvider else {
            return keyStatus == nil
                ? "\(keyProviderName): dispatcher unavailable"
                : "\(keyProviderName): no key stored - add one above"
        }
        guard let status = keyStatus else {
            return "Google Gemini: dispatcher unavailable"
        }
        if status.envOverride { return "Google Gemini: key from GEMINI_API_KEY" }
        return status.configured
            ? "Google Gemini: key stored for the dispatcher"
            : "Google Gemini: no key stored - add one above"
    }

    private func loadDailyTokenCaps() async {
        let revision = dailyTokenCapRevision
        guard let client = RouterClient() else {
            dailyTokenCapsAvailable = false
            dailyTokenCapsNote = "Dispatcher unavailable."
            return
        }
        do {
            let report = try await client.boundsStatus()
            guard revision == dailyTokenCapRevision else { return }
            if let parsed = DailyTokenCaps.parse(report: report) {
                dailyTokenCaps = parsed
                dailyTokenCapsAvailable = true
                dailyTokenCapsNote = ""
            } else {
                dailyTokenCapsAvailable = false
                dailyTokenCapsNote = "The bundled dispatcher does not report daily token cap settings."
            }
        } catch {
            guard revision == dailyTokenCapRevision else { return }
            dailyTokenCapsAvailable = false
            dailyTokenCapsNote = "Could not read daily token caps: \(error.localizedDescription)"
        }
    }

    private func applyDailyTokenCap(_ target: String, enabled: Bool) {
        dailyTokenCapRevision += 1
        let revision = dailyTokenCapRevision
        dailyTokenCaps.set(target, enabled: enabled)
        guard let client = RouterClient() else {
            dailyTokenCapsAvailable = false
            dailyTokenCapsNote = "Dispatcher unavailable."
            return
        }
        let previousWrite = dailyTokenCapWrite
        dailyTokenCapWrite = Task {
            await previousWrite?.value
            do {
                _ = try await client.setDailyTokenCap(target: target, enabled: enabled)
                let report = try await client.boundsStatus()
                guard revision == dailyTokenCapRevision else { return }
                if let parsed = DailyTokenCaps.parse(report: report) {
                    dailyTokenCaps = parsed
                    dailyTokenCapsAvailable = true
                    dailyTokenCapsNote = ""
                }
            } catch {
                guard revision == dailyTokenCapRevision else { return }
                let message = "Could not update daily token caps: \(error.localizedDescription)"
                // Reload the stored values after a failed optimistic update,
                // but preserve the error: loadDailyTokenCaps clears notes on
                // success, which otherwise hid why the toggle snapped back.
                await loadDailyTokenCaps()
                guard revision == dailyTokenCapRevision else { return }
                dailyTokenCapsNote = message
            }
        }
    }

    private func refreshKeyState() {
        keyStatus = APIKeyStore.status()
        canImportKey = !(keyStatus?.configured ?? false)
            && APIKeyStore.legacyItemExists()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetTitle(systemImage: "gearshape", title: "Settings")
                .padding(.bottom, 12)
            // Settings outgrew a laptop screen; the sections scroll so the
            // footer (Cancel / Save & Reconnect) is always reachable.
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if tab == .general {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Workspace")
                        SettingsRow(label: "Folder") {
                            Text(chat.workspaceURL.path)
                                .font(AppTheme.Text.label)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.open(chat.workspaceURL)
                            }
                            Button("Choose…") { chooseFolder() }
                        }
                        SettingsNote("Stores chat sessions and the agent sandbox root.")
                    }
                    // Per-pane text sizes: a once-in-a-while adjustment that used to
                    // sit in the working bar of every chat pane.
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Appearance")
                        SettingsRow(label: "Font") {
                            Picker("", selection: $fontPrefs.familyName) {
                                ForEach(fontPrefs.choices, id: \.self) { family in
                                    Text(family).tag(family)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 240)
                            .accessibilityLabel("Conversation font")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Conversation pane") {
                            PaneSizePicker(chat: chat,
                                           keyPath: \.conversationTextSize,
                                           label: "Conversation pane text size",
                                           identifier: "settings.size.conversation")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Dispatcher pane") {
                            PaneSizePicker(chat: chat,
                                           keyPath: \.dispatcherTextSize,
                                           label: "Dispatcher pane text size",
                                           identifier: "settings.size.dispatcher")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Thinking & tools") {
                            PaneSizePicker(chat: chat,
                                           keyPath: \.activityTextSize,
                                           label: "Thinking and tools text size",
                                           identifier: "settings.size.activity")
                            Spacer(minLength: 0)
                        }
                        SettingsRow(label: "Transcript") {
                            Picker("", selection: $crtStyle) {
                                ForEach(CRTStyle.allCases) { style in
                                    Text(style.label).tag(style)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 260)
                            .accessibilityLabel("Transcript theme")
                            .onChange(of: crtStyle) { _, style in
                                CRTStyle.set(style)
                            }
                            Spacer(minLength: 0)
                        }
                        SettingsNote("Applies immediately to each pane. Soft CRT uses warm off-white body text with amber headings and links; Full amber keeps the phosphor body.")
                    }
                    }
                    if tab == .models {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Model server")
                        SettingsRow(label: "Base URL") {
                            TextField("http://127.0.0.1:1234/v1", text: $draft.url)
                                .textFieldStyle(.roundedBorder)
                                .font(AppTheme.Text.label)
                                .frame(width: 400)
                                .accessibilityLabel("Model server base URL")
                                .accessibilityIdentifier("settings.serverURL")
                                .onChange(of: draft.url) { _, _ in
                                    serverURLError = nil
                                }
                            Spacer(minLength: 0)
                        }
                        SettingsNote("OpenAI-compatible /v1 base URL: LM Studio, LAN host, or HTTPS endpoint.")
                        if let serverURLError {
                            Text(serverURLError)
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.serverError")
                        }
                    }
                    }
                    if tab == .models {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Provider API keys")
                        HStack(spacing: 8) {
                            Picker("Provider", selection: $keyProvider) {
                                ForEach(keyProviderOptions) { option in
                                    Text(option.name).tag(option.id)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 190)
                            .accessibilityLabel("Key provider")
                            .accessibilityIdentifier("settings.key.provider")
                            SecureField(keyPlaceholder, text: $apiKeyField)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 300)
                                .accessibilityLabel("Key for \(keyProviderName)")
                                .accessibilityIdentifier("settings.key.field")
                            Button("Save") {
                                let trimmed = apiKeyField
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty {
                                    APIKeyStore.store(trimmed, provider: keyProvider)
                                }
                                apiKeyField = ""
                                refreshKeyState()
                                Task { await loadKeyList() }
                            }
                            .accessibilityIdentifier("settings.key.save")
                            Button("Clear") {
                                APIKeyStore.clear(provider: keyProvider)
                                apiKeyField = ""
                                refreshKeyState()
                                Task { await loadKeyList() }
                            }
                            .accessibilityIdentifier("settings.key.clear")
                            if canImportKey && keyProvider == APIKeyStore.defaultProvider {
                                Button("Import from Keychain") {
                                    APIKeyStore.importLegacyKey()
                                    refreshKeyState()
                                    Task { await loadKeyList() }
                                }
                                .help("Move the key an older build stored in your login Keychain")
                            }
                        }
                        HStack(spacing: 6) {
                            Image(systemName: keyStored
                                  ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            Text(keyStatusText)
                        }
                        .font(AppTheme.Text.label)
                        .accessibilityIdentifier("settings.key.status")
                        SettingsNote("Choose the provider first, then paste its key. Each provider has its own slot, so saving one key never replaces another provider's key (for example, a DeepInfra key cannot overwrite your Gemini key). Stored by the dispatcher in ~/.cowcat.ai/dispatcher/config.json (mode 0600).")
                    }
                    .onAppear { refreshKeyState() }
                    .onChange(of: keyProvider) { _, _ in
                        apiKeyField = ""
                        refreshKeyState()
                    }
                    Divider()
                    allKeysSection
                    }
                    if tab == .dispatcher {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Dispatcher behaviour")
                        Toggle("Wake local models before dispatch",
                               isOn: $routerControl.wakeLocalModels)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Wake local models before dispatch")
                            .accessibilityIdentifier("settings.dispatcher.wakeLocal")
                        SettingsNote("Starts LM Studio's server and JIT-loads local or LM Link models on demand during dispatch.")
                        Toggle("Treat dispatcher calls as mobile",
                               isOn: $routerControl.mobileDispatcher)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Treat dispatcher calls as mobile")
                            .accessibilityIdentifier("settings.dispatcher.mobileMode")
                            .padding(.top, 4)
                        SettingsNote("Latency-biased routing, 700-token output cap, terse system prompt. Applies to every dispatcher call from this Mac.")
                        HStack(spacing: 8) {
                            Text("LAN/local timeout")
                            Spacer(minLength: 8)
                            Picker("", selection: $routerControl.lanTimeoutSeconds) {
                                ForEach(RouterControlSettings.lanTimeoutChoices) { choice in
                                    Text(choice.label).tag(choice.seconds)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170)
                            .accessibilityLabel("LAN/local timeout")
                            .accessibilityIdentifier("settings.dispatcher.lanTimeout")
                        }
                        .padding(.top, 4)
                        SettingsNote("Default per-job timeout for local and LAN models (dispatcher jobs and direct LAN requests). Raise it for very slow local servers such as a large llama-swap model; an explicit per-job timeout still wins.")
                        Toggle("Review finished queue jobs",
                               isOn: $routerControl.autoReviewEnabled)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Review finished queue jobs")
                            .accessibilityIdentifier("settings.dispatcher.autoReview")
                            .padding(.top, 4)
                        SettingsNote("Runs a silent second-model quality review after each successful queue job. Turn off to save model calls and tokens; dispatch keeps learning from explicit feedback and job outcomes.")
                        Divider().padding(.vertical, 4)
                        SettingsSectionHeader(title: "Daily token caps")
                        Toggle("Enforce daily token caps",
                               isOn: Binding(
                                   get: { dailyTokenCaps.all },
                                   set: { applyDailyTokenCap("all", enabled: $0) }))
                            .toggleStyle(.switch)
                            .accessibilityLabel("Enforce daily token caps")
                            .accessibilityIdentifier("settings.dispatcher.dailyCapAll")
                            .disabled(!dailyTokenCapsAvailable)
                        SettingsNote("Master switch for the daily token cap on every hosted model class. Turn it off to stop only the daily token limits; request, rate, spend and loop bounds stay in force. Local and LAN models are always exempt.")
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)],
                                  alignment: .leading, spacing: 6) {
                            ForEach(DailyTokenCaps.classes, id: \.self) { cls in
                                Toggle(DailyTokenCaps.label(for: cls), isOn: Binding(
                                    get: { dailyTokenCaps.values[cls] ?? true },
                                    set: { applyDailyTokenCap(cls, enabled: $0) }))
                                    .toggleStyle(.checkbox)
                                    .disabled(!dailyTokenCaps.all || !dailyTokenCapsAvailable)
                                    .accessibilityLabel("Daily token cap for \(DailyTokenCaps.label(for: cls))")
                                    .accessibilityIdentifier("settings.dispatcher.dailyCap.\(cls)")
                            }
                        }
                        .padding(.top, 2)
                        if !dailyTokenCapsNote.isEmpty {
                            SettingsNote(dailyTokenCapsNote)
                        }
                        Toggle("Open-network models",
                               isOn: $routerControl.openNetModelsEnabled)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Open-network models")
                            .accessibilityIdentifier("settings.dispatcher.openNet")
                            .disabled(routerControl.sensitiveMode)
                            .padding(.top, 4)
                        SettingsNote("Enables open-network endpoints (Hugging Face, OpenRouter, NVIDIA, Groq, …). Off by default; a configured key is also required.")
                        Toggle("Sensitive mode: on-device and LAN-only",
                               isOn: $routerControl.sensitiveMode)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Sensitive mode")
                            .accessibilityIdentifier("settings.dispatcher.sensitiveMode")
                            .padding(.top, 4)
                        SettingsNote("Restricts the app and dispatcher to This Mac and fully LAN-only llama-swap servers. Blocks all WAN providers and LM Link; LAN selections are flagged.")
                    }
                    .task { await loadDailyTokenCaps() }
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(
                            title: "Always-allowed tools ("
                                + TechnicalFormat.count(toolPrefs.alwaysAllowed.count) + ")")
                        if toolPrefs.alwaysAllowed.isEmpty {
                            SettingsNote("None. Every tool prompts.")
                        } else {
                            ForEach(toolPrefs.alwaysAllowed.sorted(), id: \.self) { tool in
                                HStack {
                                    Image(systemName: "checkmark.circle")
                                        .foregroundStyle(AppTheme.textTertiary)
                                    Text(tool).font(AppTheme.Text.body)
                                    Spacer()
                                    Button("Revoke") { toolPrefs.revokeAlwaysAllow(tool) }
                                        .font(AppTheme.Text.label)
                                }
                            }
                        }
                    }
                    }
                    if tab == .general {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            SettingsSectionHeader(title: "Workspaces")
                            Spacer()
                            Button("Refresh devices") { Task { await panes.refreshAll() } }
                                .font(AppTheme.Text.label)
                        }
                        ForEach(chat.workspaces) { ws in
                            HStack(spacing: 8) {
                                Image(systemName: ws.systemImage)
                                    .frame(width: 16)
                                    .foregroundStyle(ws.id == chat.activeWorkspaceID
                                                     ? AppTheme.accent : .white.opacity(0.7))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ws.name)
                                        .font(AppTheme.Text.labelStrong)
                                    Text(ws.subtitle)
                                        .font(AppTheme.Text.label)
                                        .foregroundStyle(AppTheme.textSecondary)
                                }
                                Spacer()
                                if ws.id != chat.activeWorkspaceID {
                                    Button("Use") { panes.switchWorkspace(ws.id) }
                                }
                                if ws.kind == .remoteHTTP || ws.kind == .ssh {
                                    Button("Remove") {
                                        chat.removeWorkspace(id: ws.id)
                                        Task { await panes.refreshAll() }
                                    }
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            TextField("Name", text: $draft.wsName).frame(width: 110)
                            TextField("host:1234 or https://host:1234", text: $draft.wsURL).frame(width: 210)
                            Button("Add remote") {
                                if let id = chat.addRemoteWorkspace(name: draft.wsName,
                                                                    url: draft.wsURL) {
                                    workspaceFormError = nil
                                    draft.wsName = ""
                                    draft.wsURL = ""
                                    Task {
                                        await panes.refreshAll()
                                        panes.switchWorkspace(id)
                                    }
                                } else {
                                    workspaceFormError =
                                        "Enter a valid host[:port] or http(s) URL for the remote workspace."
                                }
                            }
                        }
                        if let preview = EndpointInput.normalizedBase(draft.wsURL),
                           preview != draft.wsURL.trimmingCharacters(in: .whitespaces) {
                            Text("saves as \(preview)")
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        HStack(spacing: 6) {
                            TextField("Name", text: $draft.sshName).frame(width: 90)
                            TextField("user", text: $draft.sshUser).frame(width: 80)
                            TextField("host", text: $draft.sshHost).frame(width: 130)
                            TextField("22", text: $draft.sshPort).frame(width: 42)
                            TextField("~/path", text: $draft.sshRoot).frame(width: 110)
                            Button("Add SSH") {
                                let portText = draft.sshPort
                                    .trimmingCharacters(in: .whitespaces)
                                let port = portText.isEmpty ? 22 : Int(portText)
                                if let port, (1...65_535).contains(port),
                                   let id = chat.addSSHWorkspace(
                                    name: draft.sshName,
                                    user: draft.sshUser,
                                    host: draft.sshHost,
                                    port: port,
                                    root: draft.sshRoot) {
                                    workspaceFormError = nil
                                    draft.sshName = ""
                                    draft.sshUser = ""
                                    draft.sshHost = ""
                                    draft.sshRoot = "~"
                                    Task {
                                        await panes.refreshAll()
                                        panes.switchWorkspace(id)
                                    }
                                } else if port == nil || !(1...65_535).contains(port ?? 0) {
                                    workspaceFormError = "SSH port must be a number from 1 to 65535."
                                } else {
                                    workspaceFormError = "SSH user and host are required."
                                }
                            }
                        }
                        if let workspaceFormError {
                            Text(workspaceFormError)
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.workspaceError")
                        }
                        SettingsNote("Requires Remote Login on the target host. Agent tools execute remotely under the given path.")
                    }
                    }
                    if tab == .tools {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Tools")
                        HStack(spacing: 8) {
                            Button("Markdown Viewer…") { openTool(.markdown) }
                                .accessibilityIdentifier("settings.tools.markdown")
                            Button("Keyboard Shortcuts…") { openTool(.shortcuts) }
                                .accessibilityIdentifier("settings.tools.shortcuts")
                            Button("Remote Workspace Files…") { openTool(.remoteFiles) }
                                .disabled(chat.activeWorkspace.sshConfig == nil)
                                .accessibilityIdentifier("settings.tools.remoteFiles")
                        }
                        SettingsNote("Remote Workspace Files requires an active SSH workspace.")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsSectionHeader(title: "Agent loop")
                        Toggle("Unlimited tool rounds",
                               isOn: $toolPrefs.unlimitedToolRounds)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Unlimited tool rounds")
                            .accessibilityIdentifier("settings.tools.unlimitedRounds")
                        SettingsNote(toolPrefs.unlimitedToolRounds
                            ? "No round cap: the agent keeps calling tools until it produces a final answer. Stop still ends the turn."
                            : "The agent stops after \(ChatModel.AgentTuning.maxToolRounds) tool rounds per message without a final answer. Turn this on for long multi-file tasks.")
                    }
                    }
                    if tab == .models {
                    Divider()
                    DiscoverySection(panes: panes, discovery: discovery)
                    }
                    if tab == .connectors {
                    ConnectorsSettingsView()
                    }
                    if tab == .skills {
                    SkillsView(workspaceURL: chat.workspaceURL, embedded: true)
                        .frame(height: 512)
                    }
                    if tab == .connectors {
                    MemorySettingsView()
                    }
                    if tab == .general {
                    versionPane
                    }
                }
                .padding(.trailing, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 540)
            Divider()
                .padding(.top, 8)
            HStack {
                Spacer()
                Button("Cancel") {
                    resetDraft()
                    dismiss()
                }
                    .accessibilityIdentifier("settings.cancel")
                if tab == .connectors {
                    // Connector credentials have their own Save/Connect actions;
                    // the sheet's server-URL save has nothing to apply here.
                    Button("Done") {
                        resetDraft()
                        dismiss()
                    }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("settings.save")
                } else {
                    Button("Save & Reconnect") {
                        if chat.saveServerURL(draft.url) {
                            resetDraft()
                            dismiss()
                        } else {
                            serverURLError =
                                "Enter an http(s) URL with a host, for example http://127.0.0.1:1234/v1."
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.save")
                }
            }
            .padding(.top, 10)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
        // The Skills tab is a two-column manager; widen the window for it.
        // Connectors needs room for the OAuth setup notes; the other tabs keep
        // the compact width.
        .frame(minWidth: tab == .skills ? 920 : (tab == .connectors ? 720 : 660))
        .background(AppTheme.surface)
        .onAppear {
            resetDraft()
            refreshKeyState()
        }
        .onDisappear { resetDraft() }
        .task { await loadKeyList() }
    }

    /// Discard unsaved drafts so Cancel (and reopening the Settings scene)
    /// never shows a rejected URL or half-typed workspace/SSH form.
    private func resetDraft() {
        draft.url = chat.serverURLString
        draft.wsName = ""
        draft.wsURL = ""
        draft.sshName = ""
        draft.sshUser = ""
        draft.sshHost = ""
        draft.sshPort = "22"
        draft.sshRoot = "~"
        serverURLError = nil
        workspaceFormError = nil
        apiKeyField = ""
        showKeyValues = false
    }

    /// Settings -> API Keys: every provider the dispatcher can call, with its
    /// key source. Values stay masked until the user turns on Show key values;
    /// the dispatcher omits them from the listing while the toggle is off.
    @ViewBuilder
    private var allKeysSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SettingsSectionHeader(title: "All API keys")
                Spacer()
                Toggle("Show key values", isOn: $showKeyValues)
                    .toggleStyle(.switch)
                    .accessibilityLabel("Show key values")
                    .accessibilityIdentifier("settings.keys.reveal")
                    .onChange(of: showKeyValues) { _, reveal in
                        Task { await loadKeyList(reveal: reveal) }
                    }
                Button("Refresh") {
                    Task {
                        await loadKeyList()
                        await scanKeyedProviders()
                    }
                }
                .accessibilityIdentifier("settings.keys.refresh")
            }
            SettingsNote("Every provider the dispatcher can call and where its key comes from. Values stay masked until Show key values is on. Refresh also scans keyed providers so a newly added key shows as connected.")
            if !keyScanNote.isEmpty {
                SettingsNote(keyScanNote)
            }
            if keyListUnavailable {
                SettingsNote("Dispatcher unavailable - the key listing could not be loaded.")
            } else if keyEntries.isEmpty {
                SettingsNote("No providers reported.")
            } else {
                ForEach(keyGroups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.title)
                            .font(AppTheme.Text.microStrong)
                            .foregroundStyle(AppTheme.textTertiary)
                            .padding(.top, 4)
                        ForEach(group.entries, id: \.rowID) { entry in
                            apiKeyRow(entry)
                        }
                    }
                }
            }
        }
    }

    private var keyGroups: [APIKeyGroup] {
        let categories: [(id: String, title: String)] = [
            ("gemini", "Gemini"),
            ("open_net", "Open-network providers"),
            ("llamaswap", "llama-swap servers"),
            ("local", "Local"),
        ]
        return categories.compactMap { item in
            let entries = keyEntries.filter { $0.category == item.id }
            guard !entries.isEmpty else { return nil }
            return APIKeyGroup(id: item.id, title: item.title, entries: entries)
        }
    }

    private func apiKeyRow(_ entry: RouterClient.APIKeyEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: entry.configured ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(entry.configured ? AppTheme.accent : AppTheme.textTertiary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(AppTheme.Text.labelStrong)
                Text(keySourceLabel(entry))
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
            Spacer(minLength: 12)
            if entry.configured {
                Text(entry.value ?? String(repeating: "•", count: 12))
                    .font(AppTheme.Text.label)
                    .foregroundStyle(entry.value == nil
                                     ? AppTheme.textTertiary : AppTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.key.value.\(entry.rowID)")
                if let value = entry.value {
                    Button("Copy") { copyToPasteboard(value) }
                        .font(AppTheme.Text.label)
                }
            } else {
                Text("Not configured")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }

    private func keySourceLabel(_ entry: RouterClient.APIKeyEntry) -> String {
        guard entry.configured else { return "no key configured" }
        if entry.source == "env" {
            return "from " + (entry.envVar ?? "environment")
        }
        return "stored in dispatcher config"
    }

    private func loadKeyList(reveal: Bool? = nil) async {
        let wantValues = reveal ?? showKeyValues
        guard let router = RouterClient() else {
            keyEntries = []
            keyListUnavailable = true
            return
        }
        do {
            let list = try await router.listKeys(reveal: wantValues)
            keyEntries = list.providers
            keyListUnavailable = false
            let options = APIKeyStore.providers(from: list.providers)
            if !options.contains(where: { $0.id == keyProvider }) {
                keyProvider = APIKeyStore.defaultProvider
            }
        } catch {
            keyEntries = []
            keyListUnavailable = true
        }
    }

    /// Refresh's second half: ask the dispatcher to probe the keyed providers and
    /// record their catalogues, which is what turns "key stored" into "connected"
    /// in the sidebar's Status section.
    private func scanKeyedProviders() async {
        guard let router = RouterClient() else { keyScanNote = ""; return }
        do {
            let result = try await router.probeOpenNet()
            let summary = (result["summary"] as? [String: Any]) ?? [:]
            let reachable = summary.filter {
                (($0.value as? [String: Any])?["kind"] as? String) == "ok"
            }.count
            let catalogued = result["probed"] as? Int ?? summary.count
            keyScanNote = catalogued == 0
                ? "No providers to scan."
                : "Scanned \(catalogued) providers: \(reachable) reachable with their key."
        } catch {
            keyScanNote = "Provider scan failed: \(error.localizedDescription)"
        }
        await loadKeyList()
        // The picker caches its catalog; a provider that just became reachable
        // (LAN after its keys arrived, an open-net catalogue after a probe) has
        // to be re-listed or its models stay missing until the next launch.
        await chat.refreshModels()
    }

    /// Settings → General → Version, with copy buttons for support and diagnostics.
    private var versionPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionHeader(title: "Version")
            SettingsRow(label: "cowcat.ai") {
                Text(AppVersionInfo.display)
                    .font(AppTheme.Text.body)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Copy") { copyToPasteboard(AppVersionInfo.display) }
                    .accessibilityIdentifier("settings.version.app")
            }
            SettingsRow(label: "Build") {
                Text(AppVersionInfo.build.isEmpty ? "-" : AppVersionInfo.build)
                    .font(AppTheme.Text.body)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Copy") {
                    if !AppVersionInfo.build.isEmpty {
                        copyToPasteboard(AppVersionInfo.build)
                    }
                }
                .disabled(AppVersionInfo.build.isEmpty)
            }
            SettingsRow(label: "Dispatcher core") {
                Text(DispatcherCoreInfo.version)
                    .font(AppTheme.Text.body)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Copy") { copyToPasteboard(DispatcherCoreInfo.version) }
                    .accessibilityIdentifier("settings.version.dispatcher")
            }
            SettingsNote("The app version is stamped into the bundle at build time; the dispatcher core version is compiled into cowcat.ai and shown in the dispatcher protocol trace.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = chat.workspaceURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        panes.changeWorkspaceFolder(url)
    }
}

/// One per-pane text-size picker for the Settings sheet.
///
/// It observes `ChatModel` itself: `SettingsView` holds only `PaneStore`, so
/// a `Picker` built directly in the sheet did not re-render when the size
/// changed — the value persisted and the pane rebuilt, but the control kept
/// showing the size it opened with. Observing the model here fixes the display.

private struct PaneSizePicker: View {
    @ObservedObject var chat: ChatModel
    let keyPath: ReferenceWritableKeyPath<ChatModel, CGFloat>
    let label: String
    let identifier: String

    var body: some View {
        let current = Int(chat[keyPath: keyPath])
        // Keep an unexpected stored value visible instead of an empty control.
        let options = ChatModel.textSizes.contains(current)
            ? ChatModel.textSizes
            : (ChatModel.textSizes + [current]).sorted()
        Picker("", selection: Binding(
            get: { Int(chat[keyPath: keyPath]) },
            set: { chat[keyPath: keyPath] = CGFloat($0) })) {
            ForEach(options, id: \.self) { size in
                Text(verbatim: "\(size) pt").tag(size)
            }
        }
        .labelsHidden()
        .frame(width: 90)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - U2 Task 4a: real Settings scene host (R5.1, R5.3)

/// Host for the `Settings` scene. Owns its stores (the scene has no
/// ContentView) and binds the pane selection to persisted ShellState.
/// Tool buttons post the same notifications the menu bar uses, so opening
/// a tool from Settings works without a UIState (R5.4: no nested sheets).
struct SettingsRootView: View {
    @EnvironmentObject private var shellState: ShellState
    @StateObject private var panes = PaneStore()
    @StateObject private var discovery = DiscoveryStore()

    var body: some View {
        TabView(selection: $shellState.selectedSettingsTab) {
            ForEach(SettingsTab.allCases) { tab in
                SettingsView(
                    panes: panes,
                    discovery: discovery,
                    tab: tab
                ) { tool in
                    switch tool {
                    case .markdown:
                        NotificationCenter.default.post(name: .showMarkdownViewer,
                                                        object: nil)
                    case .shortcuts:
                        NotificationCenter.default.post(name: .showShortcuts,
                                                        object: nil)
                    case .remoteFiles:
                        // Remote Files has no notification of its own; the
                        // main window's UIState flag is reached through the
                        // settings-remote-files notification added in U2.
                        NotificationCenter.default.post(
                            name: .settingsOpenRemoteFiles, object: nil)
                    }
                }
                .tabItem { Label(tab.rawValue, systemImage: iconName(for: tab)) }
                .tag(tab)
            }
        }
        // Leave room for the pane's 540 pt scroll view plus its title and
        // pinned footer; the native tab/title chrome sits outside this frame.
        .frame(width: 720, height: 640)
    }

    private func iconName(for tab: SettingsTab) -> String {
        switch tab {
        case .general: return "gearshape"
        case .models: return "cpu"
        case .connectors: return "cable.connector"
        case .dispatcher: return "point.3.connected.trianglepath.dotted"
        case .tools: return "wrench.and.screwdriver"
        case .skills: return "sparkles"
        }
    }
}

extension Notification.Name {
    /// U2: Settings scene asks the main window to open Remote Files.
    static let settingsOpenRemoteFiles = Notification.Name(
        "cowcat.ai.SettingsOpenRemoteFiles")
}
