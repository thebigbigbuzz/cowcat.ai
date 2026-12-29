import SwiftUI
import AppKit
import MetalKit

struct ChatPaneView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var panes: PaneStore
    @ObservedObject private var toolPrefs = ToolPreferences.shared
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @StateObject private var tokenQuota = TokenQuotaStore()
    @State private var sessionPendingDelete: SessionIndexEntry?
    @State private var sessionPendingRename: RenameTarget?
    @State private var renameDraft = ""
    @State private var dropActive = false
    /// Width of the right-hand activity panel; drag the divider to resize.
    @State private var activityWidth: CGFloat = 420
    @State private var showActivity = true
    @FocusState private var composerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Opens Settings (owned by the sheet host, not the pane) for workspace
    /// management from the pane bar's workspace chooser.
    let onManageWorkspaces: () -> Void

    /// The badge already says "Connecting"; printing "connecting..." next to it
    /// is noise. Suppress the text when it only restates the badge.
    private var activity: ChatActivity {
        ChatStatusClassifier.activity(
            isStreaming: chat.isStreaming,
            hasApproval: chat.pendingApproval != nil,
            status: chat.status,
            activeModelIsRemote: !chat.selectedModelUsesLocalServer)
    }

    private var activityDetail: String {
        var parts = [activity.label]
        if activity == .error {
            let lower = chat.status.lowercased()
            let detail = lower.hasPrefix("error:")
                ? String(chat.status.dropFirst("error:".count))
                    .trimmingCharacters(in: .whitespaces)
                : chat.status
            if !detail.isEmpty { parts.append(detail) }
        } else if chat.isStreaming,
                  let tool = currentTurnTools.last?.toolName, !tool.isEmpty {
            // Current turn only: a tool from an earlier turn must not linger in
            // the banner while a plain answer streams.
            parts.append(tool)
        }
        return parts.joined(separator: " · ")
    }

    /// Tool results produced in the current turn (after the latest user
    /// message). Used so a failed tool tints the headers red until the next
    /// turn rather than lingering forever.
    private var currentTurnTools: [ChatModel.Message] {
        guard let start = chat.messages.lastIndex(where: { $0.role == .user })
        else { return [] }
        return chat.messages[(start + 1)...].filter { $0.role == .tool }
    }

    private var activityHasError: Bool {
        activity == .error
            || currentTurnTools.contains { $0.text.hasPrefix("ERROR: ") }
    }

    private var dispatcherHasError: Bool {
        activity == .error || currentTurnTools.contains {
            DispatcherLog.reportsFailure(toolName: $0.toolName, text: $0.text)
        }
    }

    private var conversationBannerState: PaneBannerState {
        PaneBannerState.resolve(hasPrompt: chat.pendingApproval != nil,
                                hasError: activityHasError,
                                isThinking: chat.isStreaming)
    }

    private var dispatcherBannerState: PaneBannerState {
        PaneBannerState.resolve(hasPrompt: chat.pendingApproval != nil,
                                hasError: dispatcherHasError,
                                isThinking: routerControl.enabled && chat.isStreaming)
    }

    private var activityBannerState: PaneBannerState {
        PaneBannerState.resolve(hasPrompt: chat.pendingApproval != nil,
                                hasError: activityHasError,
                                isThinking: chat.isStreaming)
    }

    var body: some View {
        VStack(spacing: 6) {
            paneBar
            // Split transcript: conversation/tool notices (amber) on the left,
            // thinking and full tool output (green) on the right. Both panels
            // scroll independently; the divider resizes them.
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PaneBanner(scroll: chat.conversationScroll,
                               title: "Agent mode",
                               detail: modelTitle,
                               state: conversationBannerState,
                               color: chat.isStreaming
                                   ? AppTheme.accent : AppTheme.textSecondary,
                               identifier: "banner.conversation",
                               trailing: EmptyView())
                    ZStack {
                        MetalView(transcript: chat.transcript,
                                  isStreaming: chat.isStreaming,
                                  scroll: chat.conversationScroll,
                                  label: "Conversation")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            // Small black gutter above and below the text so
                            // scrolled lines never touch the pane header or
                            // bottom edge.
                            .padding(.vertical, 6)
                            .background(AppTheme.canvas)
                        if chat.transcript.length == 0 && !chat.isStreaming {
                            paneHint(symbol: "text.bubble",
                                     title: "Awaiting input",
                                     detail: "Type a message below to start.",
                                     identifier: "hint.conversation")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showActivity {
                ResizeHandleView(onDrag: { dx in
                    activityWidth = min(max(240, activityWidth - dx), 900)
                }, onEnd: {}, onReset: { activityWidth = 420 })
                    .frame(width: 18)
                VStack(spacing: 0) {
                    // Upper right: dispatcher <-> model protocol trace.
                    PaneBanner(scroll: chat.dispatcherScroll,
                               title: "Dispatcher",
                               detail: routerControl.enabled
                                   ? (chat.isStreaming ? "live" : "armed") : "off",
                               state: dispatcherBannerState,
                               color: routerControl.enabled
                                   ? AppTheme.accent : AppTheme.textSecondary,
                               identifier: "banner.dispatcher",
                               trailing: EmptyView())
                    ZStack {
                        MetalView(transcript: chat.dispatcherTranscript,
                                  isStreaming: chat.isStreaming,
                                  scroll: chat.dispatcherScroll,
                                  label: "Dispatcher")
                            .frame(maxHeight: .infinity)
                            .padding(.vertical, 6)
                            .background(AppTheme.canvas)
                        if chat.dispatcherTranscript.length == 0 && !chat.isStreaming {
                            paneHint(symbol: "arrow.triangle.branch",
                                     title: routerControl.enabled
                                         ? "Waiting for dispatch" : "Dispatcher is off",
                                     detail: routerControl.enabled
                                         ? "Protocol trace appears here when a subtask runs."
                                         : "Turn on Dispatch in the cowcat menu.",
                                     linkTitle: routerControl.enabled
                                         ? nil : "What is the Dispatcher?",
                                     linkURL: routerControl.enabled
                                         ? nil : DispatcherDocs.whatIsTheDispatcher,
                                    identifier: "hint.dispatcher")
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.bottom, 5)
                    // One character of breathing room above and below the
                    // horizontal divider between the two right panes.
                    Rectangle()
                        .fill(AppTheme.separator)
                        .frame(height: 1)
                        .padding(.vertical, AppTheme.charWidth)
                    // Lower right: thinking + full tool output.
                    PaneBanner(scroll: chat.activityScroll,
                               title: "Thinking & tools",
                               detail: activityDetail,
                               state: activityBannerState,
                               color: activity.color,
                               identifier: "banner.activity",
                               trailing: EmptyView())
                    ZStack {
                        MetalView(transcript: chat.activityTranscript,
                                  isStreaming: chat.isStreaming,
                                  scroll: chat.activityScroll,
                                  label: "Thinking & tools")
                            .frame(maxHeight: .infinity)
                            .padding(.vertical, 6)
                            .background(AppTheme.canvas)
                        if chat.activityTranscript.length == 0 && !chat.isStreaming {
                            paneHint(symbol: "sparkles",
                                     title: "No activity yet",
                                     detail: activity == .offline
                                         ? "The model server is offline. Start it or pick another model."
                                         : "Model reasoning and tool output appear here while a reply runs.",
                                     identifier: "hint.activity")
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .padding(.bottom, 5)
                }
                .frame(width: activityWidth)
                .frame(maxHeight: .infinity)
                }
            }
            .frame(maxHeight: .infinity)
        }
        // The composer is a bottom inset, so transcript content can never be
        // covered by the text bar (it scrolls above it instead).
        .safeAreaInset(edge: .bottom, spacing: 6) { inputBar }
        .padding(.horizontal, AppTheme.charWidth)
        .padding(.top, AppTheme.charWidth)
        .padding(.bottom, AppTheme.charWidth)
        .background(AppTheme.surface)
        // Approval is a modal overlay: no layout shift, no lost input focus.
        .overlay {
            if let pending = chat.pendingApproval {
                ZStack {
                    Color.black.opacity(0.62)
                        .ignoresSafeArea()
                    approvalCard(pending)
                        .frame(maxWidth: 560)
                        .padding(28)
                        .shadow(color: .black.opacity(0.65), radius: 20, y: 8)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: chat.pendingApproval != nil)
        .onAppear { chat.setShowToolCalls(toolPrefs.showToolCalls) }
        .onChange(of: toolPrefs.showToolCalls) { _, value in
            chat.setShowToolCalls(value)
        }
        .onReceive(NotificationCenter.default.publisher(for: .fontPreferencesChanged)) { _ in
            chat.applyFontChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .crtStyleDidChange)) { _ in
            chat.applyFontChange()
        }
    }

    /// Title of the open chat, shown in the pane bar so the active conversation
    /// is identifiable at a glance instead of hiding behind a bare icon.
    private var currentChatTitle: String {
        shortTitle(chat.sessions.first { $0.id == chat.currentSessionId }?.title
                   ?? "New Chat")
    }

    /// Chat titles are capped at 20 characters in the pane bar and menu.
    private func shortTitle(_ title: String) -> String {
        ChatTitle.short(title)
    }

    // MARK: Machine → workspace → chat

    /// The machine this pane's models run on. A workspace carries the machine
    /// identity — this Mac, an LM Link device, a remote endpoint, an SSH host —
    /// so the grouping is derived, never configured twice.
    private var currentMachine: MachineGroup? {
        chat.workspaces.machineGroups.first { group in
            group.workspaces.contains { $0.id == chat.activeWorkspaceID }
        }
    }

    /// Top of the path: where the work runs. Picking a workspace here switches
    /// the pane to it; adding one goes to workspace management.
    private func machineMenu(compact: Bool = false) -> some View {
        Menu {
            ForEach(chat.workspaces.machineGroups) { group in
                Menu(group.name) {
                    ForEach(group.workspaces) { ws in
                        Button {
                            panes.switchWorkspace(ws.id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: ws.systemImage)
                                Text(ws.name)
                                if ws.id == chat.activeWorkspaceID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Add workspace on \(group.name)…") { onManageWorkspaces() }
                }
            }
            Divider()
            Button("Refresh devices") { Task { await panes.refreshAll() } }
            Button("Manage workspaces…") { onManageWorkspaces() }
        } label: {
            if compact {
                Image(systemName: "desktopcomputer")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textPrimary)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "desktopcomputer")
                    Text(currentMachine?.name ?? chat.activeWorkspace.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
            }
        }
        .menuStyle(.borderlessButton)
        .frame(width: compact ? 44 : 128,
               alignment: compact ? .center : .leading)
        .capsuleChrome()
        .help("Machine that runs this conversation's models")
        .accessibilityLabel("Machine")
        .accessibilityHint("Choose the machine, then its workspace.")
        .accessibilityIdentifier("pane.machine")
    }

    /// Next step of the path: this machine's workspaces, each opening onto its
    /// chats, plus "New chat". One machine with one workspace collapses the
    /// middle level instead of making the user click through a menu of one.
    private func sessionMenu(compact: Bool = false) -> some View {
        Menu {
            if let machine = currentMachine {
                if machine.workspaces.count == 1 {
                    chatRows(machine.workspaces[0])
                } else {
                    ForEach(machine.workspaces) { ws in
                        Menu(ws.name) { chatRows(ws) }
                    }
                }
                Divider()
                // ⌘N is owned by the File > New Chat menu command (a
                // keyboardShortcut inside this dropdown never took effect and
                // collided with SwiftUI's default New Window).
                Button("New chat") { chat.newSession() }
                if let current = chat.sessions.first(where: {
                    $0.id == chat.currentSessionId
                }) {
                    Button("Rename this chat…") {
                        beginRename(current, workspaceID: chat.activeWorkspaceID)
                    }
                    Button("Delete this chat…", role: .destructive) {
                        sessionPendingDelete = current
                    }
                }
                Divider()
                Button("Add workspace on \(machine.name)…") { onManageWorkspaces() }
            } else {
                Text("No workspaces on this machine yet")
                Button("Add workspace…") { onManageWorkspaces() }
            }
            Divider()
            Button(showActivity ? "Hide activity" : "Show activity") {
                showActivity.toggle()
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
        } label: {
            if compact {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textPrimary)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text(currentChatTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
            }
        }
        .menuStyle(.borderlessButton)
        .frame(width: compact ? 44 : 164,
               alignment: compact ? .center : .leading)
        .capsuleChrome()
        .help("Chats: switch, create, delete, or toggle activity")
        .accessibilityLabel("Chat")
        .accessibilityHint("Choose a chat in this workspace, or start a new chat.")
        .accessibilityIdentifier("pane.session")
        // `presenting:` hands the session to the action instead of reading the
        // state there. Dismissing a dialog clears the state through the binding,
        // and when that runs before the button action the old code saw nil and
        // deleted nothing: the dialog closed and the chat stayed put.
        .confirmationDialog(
            "Delete \u{201C}\(shortTitle(sessionPendingDelete?.title ?? "session"))\u{201D}?",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }),
            presenting: sessionPendingDelete) { session in
            Button("Delete", role: .destructive) { chat.deleteSession(session.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Deletes this chat and its transcript permanently.")
        }
        .alert(
            "Rename chat",
            isPresented: Binding(
                get: { sessionPendingRename != nil },
                set: { if !$0 { sessionPendingRename = nil } }),
            presenting: sessionPendingRename) { target in
            TextField("Chat name", text: $renameDraft)
                .accessibilityIdentifier("chat.rename.field")
            Button("Rename") {
                chat.renameSession(target.sessionID, to: renameDraft,
                                   workspaceID: target.workspaceID)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Shown in the chat menu and capped at \(ChatTitle.limit) characters.")
        }
    }

    private struct RenameTarget: Identifiable {
        let sessionID: String
        let workspaceID: String
        var id: String { workspaceID + "/" + sessionID }
    }

    private func beginRename(_ session: SessionIndexEntry, workspaceID: String) {
        renameDraft = session.title == "New Chat" ? "" : session.title
        sessionPendingRename = RenameTarget(sessionID: session.id, workspaceID: workspaceID)
    }

    @ViewBuilder
    private func chatRows(_ ws: Workspace) -> some View {
        let chats = chat.sessions(forWorkspaceID: ws.id)
        if chats.isEmpty {
            Text("No chats yet")
        }
        ForEach(chats) { session in
            // Each row is its own submenu so a chat can be opened *or* deleted
            // from the list. Only the open chat used to offer delete, which made
            // "delete this session" fail for every other one.
            Menu {
                Button("Open") { openSession(ws, sessionID: session.id) }
                Button("Rename…") {
                    beginRename(session, workspaceID: ws.id)
                }
                .accessibilityIdentifier("chat.rename.\(session.id)")
                Button("Delete…", role: .destructive) {
                    sessionPendingDelete = session
                }
                .accessibilityIdentifier("chat.delete.\(session.id)")
            } label: {
                HStack(spacing: 6) {
                    Text(shortTitle(session.title))
                        .lineLimit(1)
                    if ws.id == chat.activeWorkspaceID,
                       session.id == chat.currentSessionId {
                        Image(systemName: "checkmark")
                    }
                }
            }
        }
    }

    private func openSession(_ ws: Workspace, sessionID: String?) {
        if ws.id != chat.activeWorkspaceID { panes.switchWorkspace(ws.id) }
        if let sessionID {
            chat.selectSession(sessionID)
        } else {
            chat.newSession()
        }
    }

    /// The machine capsule already names the origin, so the model capsule drops
    /// a repeated "This Mac - " / "LM Link - fatboy - " prefix and shows the
    /// model alone.
    private var modelTitle: String {
        guard let model = chat.models.first(where: { $0.id == chat.selectedModel })
        else { return chat.models.isEmpty ? "Loading models…" : "Choose a model" }
        let origin = model.origin.label
        for sep in [" - ", " · "] where model.label.hasPrefix(origin + sep) {
            return String(model.label.dropFirst((origin + sep).count))
        }
        return model.label
    }

    private var effort: CatGlyph.Effort {
        CatGlyph.Effort(rawValue: chat.reasoning) ?? .auto
    }

    /// Second bar: session scope on the left (machine → workspace → chat →
    /// model) and per-pane settings on the right (thinking effort, tool
    /// execution). Control-left / status-right balances the bar; at narrow
    /// widths the machine and chat menus collapse to icon-only capsules.
    private var paneBar: some View {
        ViewThatFits(in: .horizontal) {
            paneBarRow(compact: false)
            paneBarRow(compact: true)
        }
        .padding(8)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(AppTheme.separator, lineWidth: 1))
        .onAppear { DispatcherActivityStore.shared.retain() }
        .onDisappear { DispatcherActivityStore.shared.release() }
        // Remaining-token dots in the model picker: refresh when the catalog
        // changes, and poll so the dot follows usage through the day.
        .task(id: chat.models.count) {
            while !Task.isCancelled {
                await tokenQuota.refresh()
                do {
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                } catch {
                    break
                }
            }
        }
        .onChange(of: chat.isStreaming) { _, streaming in
            if !streaming { Task { await tokenQuota.refresh() } }
        }
        .onChange(of: chat.activeWorkspaceID) { _, _ in
            Task { await tokenQuota.refresh() }
        }
    }

    private func paneBarRow(compact: Bool) -> some View {
        HStack(spacing: 8) {
            machineMenu(compact: compact)
            sessionMenu(compact: compact)
            modelPickerMenu(compact: compact)

            // Status lives in the row, between two flexible spacers, so the
            // lamp and timers can never overlap the menus: they take real
            // layout width instead of sitting in a centered overlay.
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                ResearchActivityIndicator()
                DispatcherActivityTimers(maxChips: compact ? 1 : 3)
            }
            .layoutPriority(2)
            Spacer(minLength: 8)

            // Per-pane settings: thinking effort (the cowcat) and tool
            // execution. Kept at the far right so the bar is not left-heavy.
            reasoningMenu
            toolModeMenu
        }
    }

    /// The user always picks the primary interaction model; Dispatch mode only
    /// changes which tools that model has (delegation).
    private func modelPickerMenu(compact: Bool) -> some View {
        let selectableModels = chat.selectableModels
        return Menu {
            // Sensitive mode restricts the picker to on-device and LAN-only
            // models (WAN is blocked).
            if selectableModels.isEmpty {
                Text(routerControl.sensitiveMode
                     ? "No on-device or LAN-only models available"
                     : "No models available")
            }
            if routerControl.sensitiveMode && chat.sensitiveLANSelected {
                Text("Sensitive · LAN model: stays on your local network")
            }
            // One provider gate per ModelClass (Local, LAN, Gemini, HF,
            // OpenRouter, ...): models live inside their provider's submenu
            // instead of one long flat dropdown. LAN with more than one
            // machine gets one more gate per machine.
            ForEach(ModelTaxonomy.menuGroups(selectableModels), id: \.cls) { group in
                let groupModels = group.origins.flatMap(\.models)
                let level = tokenQuota.worst(for: groupModels)
                Menu {
                    if group.origins.count > 1 {
                        ForEach(group.origins, id: \.name) { origin in
                            Menu(origin.name) {
                                modelChoiceRows(origin.models)
                            }
                        }
                    } else if let origin = group.origins.first {
                        modelChoiceRows(origin.models)
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let level {
                            Image(nsImage: level.menuImage())
                        }
                        Text(group.cls.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                if let level = selectedModelHeadroom {
                    TokenHeadroomDot(level: level, size: 7)
                }
                Text(modelTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(AppTheme.Text.label)
            .foregroundStyle(AppTheme.textPrimary)
        }
        .menuStyle(.borderlessButton)
        .frame(width: compact ? 160 : 230, alignment: .leading)
        .capsuleChrome()
        .help("Model that answers in this pane")
        .accessibilityLabel("Model")
        .accessibilityHint("Choose the model for this pane.")
        .accessibilityIdentifier("pane.model")
    }

    /// Rows for one sibling list get unique descriptive titles: the same
    /// model on two context windows or with an ambiguous name is qualified
    /// rather than shown twice with the same text.
    @ViewBuilder
    private func modelChoiceRows(_ models: [AppModel]) -> some View {
        let titles = ModelTaxonomy.menuTitles(for: models)
        ForEach(models) { model in
            modelChoiceRow(model,
                           title: titles[model.id] ?? ModelTaxonomy.menuTitle(for: model))
        }
    }

    private func modelChoiceRow(_ model: AppModel, title rowTitle: String) -> some View {
        let title = (model.id == chat.selectedModel ? "✓ " : "") + rowTitle
        let level = tokenQuota.headroom(for: model)
        return Button {
            chat.selectModel(model.id)
        } label: {
            if let level {
                HStack(spacing: 6) {
                    Image(nsImage: level.menuImage())
                    Text(title)
                }
            } else {
                Text(title)
            }
        }
        .help(ModelTaxonomy.facts(for: model)
              + (level.map { " · " + $0.help } ?? ""))
    }

    /// Remaining-token dot for the selected model, when the dispatcher knows
    /// its provider's daily token quota.
    private var selectedModelHeadroom: TokenHeadroom? {
        guard let model = chat.models.first(where: { $0.id == chat.selectedModel })
        else { return nil }
        return tokenQuota.headroom(for: model)
    }

    /// Execution + thinking menu: the icon-only cowcat changes costume as
    /// thinking increases — asleep (z) → plain/auto → one spark → glasses +
    /// two sparks → graduation cap + sparks.
    private var reasoningMenu: some View {
        Menu {
            Section {
                // Dispatcher control belongs on the chat page: it decides which
                // model serves the next message. Every primary gets the same
                // tools, so Dispatch is never disabled by provider.
                Toggle(isOn: Binding(
                    get: { !routerControl.enabled },
                    set: { if $0 { routerControl.enabled = false } })) {
                    Label {
                        Text("Single: primary executes all work")
                    } icon: {
                        Image(nsImage: ExecutionGlyph.menuImage(dispatch: false, size: 16,
                                                               active: !routerControl.enabled))
                    }
                }
                .help("Primary executes every step itself.")
                Toggle(isOn: Binding(
                    get: { routerControl.enabled },
                    set: { if $0 { routerControl.enabled = true } })) {
                    Label {
                        Text("Dispatch: delegate subtasks via dispatcher")
                    } icon: {
                        Image(nsImage: ExecutionGlyph.menuImage(dispatch: true, size: 16,
                                                               active: routerControl.enabled))
                    }
                }
                .help("Primary keeps the conversation; independent subtasks run through the dispatcher.")
                .accessibilityLabel("Dispatcher control")
                if routerControl.sensitiveMode {
                    Label("Sensitive: dispatcher limited to This Mac and LAN-only models",
                          systemImage: "info.circle")
                }
            } header: {
                Text("EXECUTION: primary vs dispatcher")
            }

            Divider()

            Section {
                ForEach(CatGlyph.Effort.allCases) { level in
                    Toggle(isOn: Binding(
                        get: { chat.reasoning == level.rawValue },
                        set: { if $0 { chat.reasoning = level.rawValue } })) {
                        Label {
                            Text(level.menuTitle)
                        } icon: {
                            Image(nsImage: CatGlyph.menuImage(effort: level, size: 16,
                                                              active: chat.reasoning == level.rawValue))
                        }
                    }
                }
            } header: {
                Text("THINKING EFFORT: reasoning budget")
            }
        } label: {
            Image(nsImage: CatGlyph.menuImage(effort: effort, size: 22,
                                                   dispatch: routerControl.enabled))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .capsuleChrome()
        .help("Thinking effort: \(effort.menuTitle)")
        .accessibilityLabel("Thinking effort")
        .accessibilityValue(effort.shortLabel)
        .accessibilityHint("Choose how much reasoning the model spends before answering.")
        .accessibilityIdentifier("pane.reasoning")
    }

    /// Tool settings menu: same capsule dropdown convention as the thinking
    /// dropdown above — icon-only cowcat (wearing the policy's badge), rows as
    /// Toggles with 16 pt glyphs, CAPS section headers, and an accessibility
    /// value that names the current choice.
    private var toolModeMenu: some View {
        Menu {
            Section {
                ForEach(ToolExecutionPolicy.allCases) { policy in
                    Toggle(isOn: Binding(
                        get: { toolPrefs.executionPolicy == policy },
                        set: { if $0 { toolPrefs.executionPolicy = policy } })) {
                        Label {
                            Text(policy.menuTitle)
                        } icon: {
                            Image(nsImage: ToolGlyph.menuImage(policy: policy, size: 16,
                                                                   active: toolPrefs.executionPolicy == policy))
                        }
                    }
                }
            } header: {
                Text("TOOL CALLING: how tool calls are approved")
            }

            Label(toolPrefs.executionPolicy.detail, systemImage: "info.circle")
            if toolPrefs.executionPolicy == .automatic {
                Label("Every tool call, including dispatcher calls, runs without confirmation.",
                      systemImage: "info.circle")
            }

            Divider()

            Section {
                Toggle(isOn: $toolPrefs.showToolCalls) {
                    Label {
                        Text("Show tool calls")
                    } icon: {
                        Image(nsImage: CatGlyph.menuImage(effort: toolPrefs.showToolCalls ? .low : .off,
                                                              size: 16))
                    }
                }
            } header: {
                Text("TOOL CALLS: transcript visibility")
            }

            Divider()

            Section {
                Toggle(isOn: $toolPrefs.unlimitedToolRounds) {
                    Label {
                        Text("Unlimited tool rounds")
                    } icon: {
                        Image(nsImage: CatGlyph.menuImage(effort: toolPrefs.unlimitedToolRounds ? .low : .off,
                                                              size: 16))
                    }
                }
            } header: {
                Text("AGENT LOOP: tool-round cap")
            }

            Label(toolPrefs.unlimitedToolRounds
                  ? "No round cap: the agent keeps working until it answers. Stop still ends the turn."
                  : "Stops after \(ChatModel.AgentTuning.maxToolRounds) tool rounds per message.",
                  systemImage: "info.circle")
        } label: {
            Image(nsImage: ToolGlyph.menuImage(policy: toolPrefs.executionPolicy, size: 19))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .capsuleChrome()
        .help("Tool calling: \(toolPrefs.executionPolicy.label)")
        .accessibilityLabel("Tool calling settings")
        .accessibilityValue(toolPrefs.executionPolicy.label)
        .accessibilityHint("Choose whether tool calls run automatically, ask first, are model-checked, or are off.")
        .accessibilityIdentifier("pane.tools")
    }


    private func approvalCard(_ pending: ChatModel.PendingApproval) -> some View {
        let memoryWorkspace: URL? = {
            if case .masterMemory(let workspace) = pending.kind { return workspace }
            return nil
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: memoryWorkspace == nil ? "lock.shield" : "brain")
                Text(memoryWorkspace == nil
                     ? "Approval required - \(pending.call.name)"
                     : "Allow master memory for this workspace?")
                    .font(AppTheme.Text.heading)
            }
            if let workspace = memoryWorkspace {
                Text("\(workspace.lastPathComponent) wants to read and write the shared "
                     + "master memory. Allowing covers this workspace only: every agent and "
                     + "model you run here then shares it, and your other workspaces stay "
                     + "off until you allow them. Workspace notes are never affected.")
                    .font(AppTheme.Text.body)
                Text(pending.call.name)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textTertiary)
            } else {
                if let reason = pending.reviewReason {
                    Text(reason)
                        .font(AppTheme.Text.body)
                        .foregroundStyle(AppTheme.warn.opacity(0.9))
                }
                ScrollView {
                    Text(pending.call.arguments)
                        .font(AppTheme.Text.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 110)
            }
            HStack {
                Spacer()
                // Deny is the escape hatch (Esc). Approve deliberately has NO
                // keyboard shortcut: a stray Return while typing in the message
                // field must never approve a tool call (QA-8 default-deny).
                Button(memoryWorkspace == nil ? "Deny" : "Not now") { chat.deny() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval.deny")
                if memoryWorkspace == nil {
                    Button("Always allow \(pending.call.name)") { chat.approveAlways() }
                        .help("Allow this tool without further prompts")
                        .accessibilityIdentifier("approval.always")
                }
                Button(memoryWorkspace == nil
                       ? "Approve"
                       : "Allow this workspace") { chat.approve() }
                    .accessibilityIdentifier("approval.approve")
            }
        }
        // A real container: its label and id belong to the group, while the
        // buttons keep their own ids/labels. Without `.contain`, the id leaked
        // onto every child and VoiceOver announced unnamed buttons.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(memoryWorkspace == nil
                            ? "Tool approval required" : "Master memory approval")
        .accessibilityIdentifier(memoryWorkspace == nil
                                 ? "approval.sheet.tool" : "approval.sheet.memory")
        .padding(12)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(AppTheme.warn.opacity(0.85), lineWidth: 1))
        .frame(maxWidth: 560)
    }

    /// Own view so typing invalidates just this row (SwiftUI re-renders any
    /// view observing the object whose @Published value changed).
    private struct ComposerField: View {
        @ObservedObject var composer: ChatModel.Composer
        var focus: FocusState<Bool>.Binding
        let onSubmit: () -> Void

        var body: some View {
            TextField("Message…", text: $composer.text,
                      prompt: Text("Message…")
                        .foregroundStyle(AppTheme.textTertiary.opacity(0.7)))
                .textFieldStyle(.plain)
                .font(AppTheme.Text.bodyLarge)
                .focused(focus)
                .accessibilityIdentifier("composer")
                .onSubmit(onSubmit)
        }
    }

    /// Subtle centered cue for an empty pane. It confirms the pane is live and
    /// idle rather than a broken black rectangle; hidden from accessibility
    /// because the pane banner already announces the state.
    private func paneHint(symbol: String, title: String, detail: String,
                          linkTitle: String? = nil,
                          linkURL: URL? = nil,
                          identifier: String? = nil) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(AppTheme.textTertiary.opacity(0.55))
            Text(title)
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textSecondary)
            Text(detail)
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let linkTitle, let linkURL {
                // A plain Button rather than `Link`: the system link colour is
                // blue, and this hint sits in an amber-on-charcoal pane.
                Button {
                    NSWorkspace.shared.open(linkURL)
                } label: {
                    Text(linkTitle)
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.accent)
                        .underline()
                }
                .buttonStyle(.plain)
                .help("Opens the end-user guide on GitHub")
                .accessibilityIdentifier("hint.dispatcherGuide")
            }
        }
        .frame(maxWidth: 260)
        .padding(.horizontal, 12)
        // Hints are click-through decoration; a hint that carries a link is
        // the one exception, so the link stays reachable.
        .allowsHitTesting(linkURL != nil)
        // Announced, not hidden: "this pane is empty, and why" is the one thing
        // a screen reader needs that the pane banner does not say. The identifier
        // also lets the UI test tell an empty pane from a stuck one.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityIdentifier(identifier ?? "hint")
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            ComposerField(composer: chat.composer, focus: $composerFocused,
                          onSubmit: { chat.send() })
            // Send + resend live in their own view observing the composer so
            // the Send button enables (and lights up) on the first keystroke
            // without re-rendering the panes.
            ComposerActions(chat: chat, composer: chat.composer)
        }
        .padding(10)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        // Keyboard focus and a drop target use the amber accent edge; no white
        // highlight ring around the message frame.
        .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
            .stroke(composerFocused || dropActive ? AppTheme.accent
                    : AppTheme.controlBorder,
                    lineWidth: composerFocused || dropActive ? 2 : 1))
        // Files dropped on the input are added to the prompt as workspace
        // paths, so the agent can read them (requested on the launch thread).
        .onDrop(of: [.fileURL], isTargeted: $dropActive) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async {
                        let path = url.path
                        let quoted = path.contains(" ") ? "\"" + path + "\"" : path
                        chat.input += (chat.input.isEmpty ? "" : " ") + quoted
                    }
                }
            }
            return true
        }
    }
}

// MARK: - Settings


// MARK: - Window tabbing / indicators

/// Configures the hosting window for native macOS window tabbing.