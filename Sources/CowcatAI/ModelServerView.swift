import AppKit
import SwiftUI

private final class ModelServerFilter: ObservableObject {
    @Published var query = ""
}

/// Models window: lists what is available on This Mac and through each LM Link
/// device, with Load / Unload / Use actions and the local server controls.
struct ModelServerView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var store: LMSServerStore
    @ObservedObject var panes: PaneStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var filter = ModelServerFilter()
    @State private var loadContext = ""
    @State private var loadGPU = "auto"     // auto | max | off | 0-1 ratio
    @State private var loadTTL = ""
    @State private var note: String?
    @State private var useInFlight: String?

    /// Per-load model settings from the options row, mapped to lms flags.
    private var loadOptions: LMSLoadOptions {
        var options = LMSLoadOptions()
        if let context = Int(loadContext.trimmingCharacters(in: .whitespaces)), context > 0 {
            options.contextLength = context
        }
        if loadGPU != "auto" { options.gpu = loadGPU }
        if let ttl = Int(loadTTL.trimmingCharacters(in: .whitespaces)), ttl > 0 {
            options.ttl = ttl
        }
        return options
    }

    private var preferredDeviceName: String {
        guard let id = store.preferredDevice else { return "unset" }
        if id == store.sources.localDeviceIdentifier { return "This Mac" }
        return store.sources.deviceNames[id] ?? String(id.prefix(8))
    }

    private var term: String {
        filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matches(_ text: String) -> Bool {
        term.isEmpty || text.localizedCaseInsensitiveContains(term)
    }

    private var localItems: [ModelAvailability.Item] {
        let items = store.localItems
        guard !term.isEmpty else { return items }
        return items.filter { matches($0.title) || matches($0.key) }
    }

    /// LM Link devices: live `lms link status` when available, otherwise the
    /// app's known link workspaces so a missing lms never hides known peers.
    private var linkDevices: [ModelAvailability.LinkDevice] {
        let devices: [ModelAvailability.LinkDevice]
        if store.link != nil {
            devices = store.linkDevices
        } else {
            devices = chat.workspaces.filter { $0.kind == .linkDevice }.map { ws in
                ModelAvailability.LinkDevice(
                    identifier: ws.deviceIdentifier ?? ws.id,
                    name: ws.name,
                    connected: ws.online == true,
                    models: ws.loadedModels.map {
                        ModelAvailability.Item(key: $0, title: $0, loaded: true,
                                               info: nil, running: nil)
                    })
            }
        }
        guard !term.isEmpty else { return devices }
        return devices.compactMap { device in
            if matches(device.name) { return device }
            let models = device.models.filter { matches($0.title) || matches($0.key) }
            guard !models.isEmpty else { return nil }
            return ModelAvailability.LinkDevice(identifier: device.identifier,
                                                name: device.name,
                                                connected: device.connected,
                                                models: models)
        }
    }

    private var remoteEndpoints: [Workspace] {
        chat.workspaces.filter { $0.kind == .remoteHTTP }
    }

    private var activeEndpointIsLocal: Bool {
        chat.activeWorkspace.kind != .remoteHTTP
    }

    private var lmsAvailable: Bool { store.executablePath != nil }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(AppTheme.border)
            serverCard
                .padding(.horizontal, 18)
                .padding(.top, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    filterField
                    thisMacSection
                    linkSection
                    remoteSection
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            if let note {
                noteBanner(note)
            }
            if let error = store.errorText {
                errorBanner(error)
            }
            footer
        }
        .frame(minWidth: 680, minHeight: 620)
        .background(AppTheme.surface)
        .foregroundStyle(AppTheme.textPrimary)
        .preferredColorScheme(.dark)
        .task {
            await store.refreshAll()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    break
                }
                if Task.isCancelled { break }
                await store.refreshRuntime()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            SheetTitle(systemImage: "square.stack.3d.up",
                       title: "Models: This Mac & LM Link")
            statusPill
            Spacer()
            if let action = store.action {
                ProgressView().controlSize(.small).tint(AppTheme.accent)
                Text(action)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.accent)
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var statusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(store.server == nil ? "Unknown" : (store.isRunning ? "Serving" : "Stopped"))
            if let port = store.server?.port {
                Text(verbatim: "- :" + TechnicalFormat.port(port))
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
        .font(AppTheme.Text.label)
        .capsuleChrome()
    }

    private var statusColor: Color {
        guard store.server != nil else { return AppTheme.textTertiary }
        return store.isRunning ? AppTheme.ok : AppTheme.danger
    }

    private var serverCard: some View {
        card {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.isRunning ? "Serving on this Mac" : "Server is stopped")
                        .font(AppTheme.Text.heading)
                    Text(store.isRunning
                         ? "OpenAI-compatible requests are available on the configured port."
                         : "Loaded models can remain in memory while the HTTP server is off.")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textTertiary)
                }
                Spacer()
                Button {
                    mutate {
                        store.isRunning ? await store.stopServer() : await store.startServer()
                    }
                } label: {
                    Label(store.isRunning ? "Stop" : "Start",
                          systemImage: store.isRunning ? "stop.fill" : "play.fill")
                }
                .disabled(store.isBusy || store.executablePath == nil)
                .help(store.isRunning ? "Stop the local server" : "Start the local server")
                Button {
                    Task { await store.refreshAll(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.isBusy)
                .help("Refresh server, local models, and LM Link devices")
                .accessibilityLabel("Refresh server, local models, and LM Link devices")
            }
        }
    }

    private var filterField: some View {
        HStack {
            Spacer()
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AppTheme.textTertiary)
                TextField("Filter models or devices", text: $filter.query)
                    .textFieldStyle(.plain)
                    .font(AppTheme.Text.body)
                    .frame(width: 230)
                    .accessibilityLabel("Filter models or devices")
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().stroke(AppTheme.controlBorder, lineWidth: 1))
        }
    }

    private var thisMacSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("This Mac: available models", count: localItems.count)
            loadOptionsRow
            if store.localItems.isEmpty && !store.hasLoadedInventory && store.isRefreshing {
                loadingRow("Reading local models...")
            } else if localItems.isEmpty {
                emptyRow(term.isEmpty
                         ? "No local LLMs found. Download a model in LM Studio, or start its server."
                         : "No local models match '\(filter.query)'.")
            } else {
                ForEach(localItems) { item in
                    itemRow(item, device: nil)
                }
            }
        }
    }

    private var loadOptionsRow: some View {
        // Per-load model settings (lms load flags). Apply to This Mac and
        // LM Link loads alike; empty fields mean "LM Studio default".
        HStack(spacing: 8) {
            Text("LOAD OPTIONS")
                .font(AppTheme.Text.microStrong)
                .foregroundStyle(AppTheme.textTertiary)
            TextField("context tokens", text: $loadContext)
                .textFieldStyle(.plain)
                .frame(width: 110)
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                .accessibilityLabel("Load context length")
            Picker("", selection: $loadGPU) {
                Text("GPU auto").tag("auto")
                Text("GPU max").tag("max")
                Text("GPU off").tag("off")
                Text("GPU 50%").tag("0.5")
            }
            .labelsHidden()
            .frame(width: 100)
            .accessibilityLabel("Load GPU offload")
            TextField("ttl seconds", text: $loadTTL)
                .textFieldStyle(.plain)
                .frame(width: 100)
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                .accessibilityLabel("Load time to live")
            Spacer()
        }
        .font(AppTheme.Text.label)
    }

    private var linkSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("LM Link devices", count: linkDevices.count)
            if !lmsAvailable {
                emptyRow("LM Link needs llmster (lms): install LM Studio or llmster, then run "
                         + "`lms login` and `lms link enable`.")
            } else if linkDevices.isEmpty {
                emptyRow(term.isEmpty
                         ? "No LM Link devices reported. Enable LM Link in LM Studio on both Macs, then Refresh."
                         : "No LM Link devices match '\(filter.query)'.")
            } else {
                ForEach(linkDevices) { device in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: device.connected ? "link.circle.fill" : "link")
                                .foregroundStyle(device.connected ? AppTheme.ok : AppTheme.textTertiary)
                            Text(device.name)
                                .font(AppTheme.Text.bodyStrong)
                            Text(device.connected ? "Connected" : "Disconnected")
                                .font(AppTheme.Text.microStrong)
                                .foregroundStyle(device.connected ? AppTheme.ok : AppTheme.textTertiary)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background((device.connected ? AppTheme.ok : AppTheme.textTertiary).opacity(0.14),
                                            in: Capsule())
                            Spacer()
                            Text(verbatim: "\(device.models.count) model\(device.models.count == 1 ? "" : "s")")
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                        if device.models.isEmpty {
                            Text(device.connected
                                 ? "No models loaded on this device yet. Load one in LM Studio to use it here."
                                 : "Disconnected. Connect LM Link on this device to share its models.")
                                .font(AppTheme.Text.label)
                                .foregroundStyle(AppTheme.textTertiary)
                                .padding(.vertical, 2)
                        } else {
                            ForEach(device.models) { item in
                                itemRow(item, device: device)
                            }
                        }
                    }
                    .padding(12)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
                        .stroke(AppTheme.border, lineWidth: 1))
                }
            }
            if lmsAvailable {
                Text("Each device lists its models, with loaded models marked LOADED. "
                     + "Downloads and deletes happen in LM Studio on the device.")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }

    private func itemRow(_ item: ModelAvailability.Item,
                         device: ModelAvailability.LinkDevice?) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(AppTheme.Text.bodyStrong)
                    if let level = contextHeadroom(for: item) {
                        TokenHeadroomDot(level: level, size: 7,
                                         helpPrefix: "Remaining context for this chat")
                    }
                    if item.loaded {
                        Text("LOADED")
                            .font(AppTheme.Text.microStrong)
                            .foregroundStyle(AppTheme.ok)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(AppTheme.ok.opacity(0.12), in: Capsule())
                    }
                }
                Text(itemDetails(item))
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            if let device {
                originBadge(.lmLink(deviceName: device.name))
            }
            if let running = item.running, store.origin(for: running).canManage {
                Button("Unload") {
                    mutate { await store.unload(running) }
                }
                .disabled(store.isBusy)
            } else if let info = item.info, !item.loaded {
                Button("Load") {
                    mutate { await store.load(info, options: loadOptions) }
                }
                .disabled(store.isBusy)
                .help(device.map { "Loads on \($0.name)" } ?? "Loads on this Mac")
            }
            Button(useInFlight == item.key ? "Using..." : "Use") {
                use(item, device: device)
            }
            .disabled(useInFlight != nil || store.isBusy)
            .help("Switch this pane to this model")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
    }

    private var remoteSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Remote endpoints", count: remoteEndpoints.count)
            if remoteEndpoints.isEmpty {
                emptyRow("No custom remote LM Studio endpoints are configured.")
            } else {
                ForEach(remoteEndpoints) { workspace in
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.up.right")
                            .foregroundStyle(AppTheme.warn)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(workspace.name)
                                .font(AppTheme.Text.bodyStrong)
                            Text(workspace.baseURL)
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                        Spacer()
                        Text(workspace.online == true ? "online" : "offline")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(workspace.online == true ? AppTheme.ok : AppTheme.danger)
                        if let count = workspace.modelCount {
                            Text(verbatim: "- " + TechnicalFormat.count(count)
                                 + (count == 1 ? " model" : " models"))
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Text("Backend")
                .foregroundStyle(AppTheme.textTertiary)
            // Show only the binary name; the full path lives in the tooltip so
            // home directories never appear on screen (or in screenshots).
            Text(store.executablePath.map { ($0 as NSString).lastPathComponent }
                 ?? "lms not found - install LM Studio or set LMS_BIN")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(store.executablePath ?? "lms not found")
            Spacer()
            Menu {
                if let local = store.sources.localDeviceIdentifier {
                    Button("This Mac") { mutate { await store.setPreferredDevice(local) } }
                }
                ForEach(store.sources.deviceNames.sorted { $0.value < $1.value },
                        id: \.key) { entry in
                    Button(entry.value) {
                        mutate { await store.setPreferredDevice(entry.key) }
                    }
                }
            } label: {
                Text("Resolve: \(preferredDeviceName)")
                    .foregroundStyle(AppTheme.info.opacity(0.8))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Preferred LM Link device for model resolution (lms link set-preferred-device)")
            Text("- downloads/deletes run in LM Studio on the device")
                .foregroundStyle(AppTheme.textTertiary)
        }
        .font(AppTheme.Text.micro)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(AppTheme.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.separator).frame(height: 1)
        }
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .font(AppTheme.Text.labelStrong)
                .foregroundStyle(AppTheme.accent)
            Text(verbatim: TechnicalFormat.count(count))
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(12)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.card)
                .stroke(AppTheme.border, lineWidth: 1))
    }

    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(AppTheme.accent)
            Text(text)
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textTertiary)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(AppTheme.Text.label)
            .foregroundStyle(AppTheme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
    }

    private func noteBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(AppTheme.warn)
            Text(text)
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
                .textSelection(.enabled)
            Spacer()
            Button("Dismiss") { note = nil }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(AppTheme.warn.opacity(0.10))
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.warn.opacity(0.5)).frame(height: 1)
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(AppTheme.danger)
            Text(text)
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textPrimary)
                .textSelection(.enabled)
            Spacer()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            .help("Copy error details")
            Button("Retry") {
                Task { await store.refreshAll() }
            }
            .disabled(store.isBusy)
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background(AppTheme.danger.opacity(0.12))
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.danger.opacity(0.62)).frame(height: 1)
        }
    }

    private func originBadge(_ origin: ModelOrigin) -> some View {
        HStack(spacing: 4) {
            Image(systemName: originIcon(origin))
            Text(origin.label)
        }
        .font(AppTheme.Text.microStrong)
        .foregroundStyle(originColor(origin))
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(originColor(origin).opacity(0.10), in: Capsule())
        .overlay(Capsule().stroke(originColor(origin).opacity(0.35), lineWidth: 1))
    }

    private func originIcon(_ origin: ModelOrigin) -> String {
        switch origin {
        case .local: return "desktopcomputer"
        case .lmLink: return "link"
        case .lanServer, .remoteEndpoint: return "network"
        case .unknown: return "questionmark.circle"
        }
    }

    private func originColor(_ origin: ModelOrigin) -> Color {
        switch origin {
        case .local: return AppTheme.info
        case .lmLink: return AppTheme.warn
        case .lanServer, .remoteEndpoint: return AppTheme.warn
        case .unknown: return .white.opacity(0.65)
        }
    }

    private func itemDetails(_ item: ModelAvailability.Item) -> String {
        Self.detailText(for: item)
    }

    /// Remaining conversation context for one model row: a traffic-light dot
    /// when the model's context window is known, and nothing when it is not
    /// (some linked-device rows carry no context metadata).
    static func remainingContextLevel(contextLength: Int?,
                                      usedTokens: Int) -> TokenHeadroom? {
        TokenHeadroom.contextLevel(usedTokens: usedTokens, contextLength: contextLength)
    }

    /// The context window a loaded model actually runs with wins over the
    /// model's maximum; either one may be absent.
    private func contextHeadroom(for item: ModelAvailability.Item) -> TokenHeadroom? {
        Self.remainingContextLevel(
            contextLength: item.running?.contextLength ?? item.info?.maxContextLength,
            usedTokens: chat.contextEstimate)
    }

    /// Stats line for one model row. Context is shown once: the loaded runtime
    /// context when the model is running, otherwise the model's maximum.
    static func detailText(for item: ModelAvailability.Item) -> String {
        var parts: [String] = []
        if !item.key.isEmpty { parts.append(item.key) }
        if let info = item.info {
            if let publisher = info.publisher, !publisher.isEmpty { parts.append(publisher) }
            if let params = info.paramsString { parts.append(params) }
            if let size = info.sizeBytes { parts.append(byteString(size)) }
        }
        if let context = item.running?.contextLength ?? item.info?.maxContextLength {
            parts.append(contextString(context))
        }
        if let running = item.running {
            if let status = statusLabel(running.status) { parts.append(status) }
            if let queued = running.queued, queued > 0 { parts.append("queued \(queued)") }
        }
        return parts.joined(separator: " - ")
    }

    /// Row status text: a loaded model that is actively working says "running";
    /// idle adds nothing (the LOADED badge already says it is in memory).
    private static func statusLabel(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "generating", "running": return "running"
        case "idle": return nil
        default: return raw
        }
    }

    private static func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func contextString(_ tokens: Int) -> String {
        if tokens >= 1_000 {
            return "\(tokens / 1_000)k ctx"
        }
        return "\(tokens) ctx"
    }

    /// Switch the primary pane to this model's workspace and select it.
    private func use(_ item: ModelAvailability.Item,
                     device: ModelAvailability.LinkDevice?) {
        guard useInFlight == nil else { return }
        let modelID = AppModel.qualify(provider: .lmstudio, name: item.key)
        let targetID: String
        var unavailableMessage: String?
        if let device {
            if let ws = chat.workspaces.first(where: {
                $0.kind == .linkDevice && $0.deviceIdentifier == device.identifier
            }) {
                targetID = ws.id
            } else {
                targetID = WorkspaceStore.linkWorkspaceID(device.identifier)
                if !chat.workspaces.contains(where: { $0.id == targetID }) {
                    unavailableMessage = "\(device.name) is not connected as a workspace yet. "
                        + "Connect LM Link on the device, then Refresh."
                }
            }
        } else {
            targetID = "local"
        }
        if let unavailableMessage {
            note = unavailableMessage
            return
        }
        useInFlight = item.key
        Task {
            if chat.activeWorkspaceID != targetID {
                panes.switchWorkspace(targetID)
            }
            await panes.refreshAll()
            if chat.models.contains(where: { $0.id == modelID }) {
                chat.selectModel(modelID)
                dismiss()
            } else {
                let where_ = device?.name ?? "This Mac"
                note = "Switched to \(where_), but \(item.key) is not in its model list yet. "
                    + "Start the local server or load it first."
            }
            useInFlight = nil
        }
    }

    private func mutate(_ operation: @escaping () async -> Bool) {
        Task {
            if await operation(), activeEndpointIsLocal {
                await chat.refreshModels()
            }
        }
    }
}
