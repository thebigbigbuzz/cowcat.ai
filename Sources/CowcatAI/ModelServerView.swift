import AppKit
import SwiftUI

private final class ModelServerFilter: ObservableObject {
    @Published var query = ""
}

struct ModelServerView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var store: LMSServerStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var filter = ModelServerFilter()
    @State private var loadContext = ""
    @State private var loadGPU = "auto"     // auto | max | off | 0-1 ratio
    @State private var loadTTL = ""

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

    private var filteredModels: [LMSModelInfo] {
        let term = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return store.models }
        return store.models.filter { model in
            let origin = store.origin(for: model)
            return model.title.localizedCaseInsensitiveContains(term)
                || model.modelKey.localizedCaseInsensitiveContains(term)
                || (model.publisher?.localizedCaseInsensitiveContains(term) ?? false)
                || origin.label.localizedCaseInsensitiveContains(term)
        }
    }

    private var remoteEndpoints: [Workspace] {
        chat.workspaces.filter { $0.kind == .remoteHTTP }
    }

    private var activeEndpointIsLocal: Bool {
        chat.activeWorkspace.kind != .remoteHTTP
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.18))
            serverCard
                .padding(.horizontal, 18)
                .padding(.top, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    loadedSection
                    availableSection
                    remoteSection
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            if let error = store.errorText {
                errorBanner(error)
            }
            footer
        }
        .frame(minWidth: 680, minHeight: 620)
        .background(AppTheme.surface)
        .foregroundStyle(.white)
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
            SheetTitle(systemImage: "server.rack", title: "Local Model Server")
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
            Text(store.server == nil ? "Unknown" : (store.isRunning ? "Running" : "Stopped"))
            if let port = store.server?.port {
                Text(verbatim: "- :" + TechnicalFormat.port(port))
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
        .font(AppTheme.Text.label)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(.white.opacity(0.08), in: Capsule()).overlay(Capsule().stroke(AppTheme.controlBorder, lineWidth: 1))
    }

    private var statusColor: Color {
        guard store.server != nil else { return .gray }
        return store.isRunning ? .green : .red
    }

    private var serverCard: some View {
        card {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.isRunning ? "Serving on this Mac" : "Server is stopped")
                        .font(.system(size: 13, weight: .semibold))
                    Text(store.isRunning
                         ? "OpenAI-compatible requests are available on the configured port."
                         : "Loaded models can remain in memory while the HTTP server is off.")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(.white.opacity(0.65))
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
                .help("Refresh server and model state")
                .accessibilityLabel("Refresh server and model state")
            }
        }
    }

    private var loadedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Loaded models", count: store.loaded.count)
            if store.loaded.isEmpty && !store.hasLoadedInventory && store.isRefreshing {
                loadingRow("Reading loaded models...")
            } else if store.loaded.isEmpty {
                emptyRow("No models are currently resident.")
            } else {
                ForEach(store.loaded) { model in
                    let origin = store.origin(for: model)
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.title)
                                .font(.system(size: 12, weight: .semibold))
                            Text(runningDetails(model))
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                        Spacer()
                        originBadge(origin)
                        if origin.canManage {
                            Button("Unload") {
                                mutate { await store.unload(model) }
                            }
                            .disabled(store.isBusy)
                        } else {
                            Text("Remote - read-only")
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(.white.opacity(0.62))
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private var availableSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("Available LLMs", count: store.models.count)
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.white.opacity(0.62))
                    TextField("Filter by name or source", text: $filter.query)
                        .textFieldStyle(.plain)
                        .font(AppTheme.Text.body)
                        .frame(width: 210)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.white.opacity(0.07), in: Capsule())
            }
            // Per-load model settings (lms load flags). Apply to This Mac and
            // LM Link loads alike; empty fields mean "LM Studio default".
            HStack(spacing: 8) {
                Text("LOAD OPTIONS")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.62))
                TextField("context tokens", text: $loadContext)
                    .textFieldStyle(.plain)
                    .frame(width: 110)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                Picker("", selection: $loadGPU) {
                    Text("GPU auto").tag("auto")
                    Text("GPU max").tag("max")
                    Text("GPU off").tag("off")
                    Text("GPU 50%").tag("0.5")
                }
                .labelsHidden()
                .frame(width: 100)
                TextField("ttl seconds", text: $loadTTL)
                    .textFieldStyle(.plain)
                    .frame(width: 100)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                Spacer()
            }
            .font(AppTheme.Text.label)
            if !store.hasLoadedInventory && store.isRefreshing {
                loadingRow("Reading downloaded models...")
            } else if filteredModels.isEmpty {
                emptyRow(filter.query.isEmpty
                         ? "No downloaded LLMs found."
                         : "No models match '\(filter.query)'.")
            } else {
                ForEach(filteredModels) { model in
                    let origin = store.origin(for: model)
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.title)
                                .font(.system(size: 12, weight: .semibold))
                            Text(modelDetails(model))
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                                .lineLimit(1)
                        }
                        Spacer()
                        originBadge(origin)
                        if origin.canManage {
                            Button(isLoaded(model) ? "Loaded" : "Load") {
                                mutate { await store.load(model, options: loadOptions) }
                            }
                            .disabled(store.isBusy || isLoaded(model))
                            .help(origin.isLink
                                  ? "Loads on \(origin.label) via the preferred-device resolution"
                                  : "Loads on this Mac")
                        } else {
                            Text("Remote - read-only")
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(.white.opacity(0.62))
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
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
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(workspace.name)
                                .font(.system(size: 12, weight: .semibold))
                            Text(workspace.baseURL)
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                        Spacer()
                        Text(workspace.online == true ? "online" : "offline")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(workspace.online == true ? .green : .red)
                        if let count = workspace.modelCount {
                            Text(verbatim: "- " + TechnicalFormat.count(count)
                                 + (count == 1 ? " model" : " models"))
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Text("Backend")
                .foregroundStyle(.white.opacity(0.62))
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
                    .foregroundStyle(.cyan.opacity(0.8))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Preferred LM Link device for model resolution (lms link set-preferred-device)")
            Text("- downloads/deletes run in LM Studio on the device")
                .foregroundStyle(.white.opacity(0.62))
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
                .foregroundStyle(.white.opacity(0.62))
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(12)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(.white.opacity(0.16), lineWidth: 1))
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
        .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(AppTheme.Text.label)
            .foregroundStyle(.white.opacity(0.62))
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(text)
                .font(AppTheme.Text.label)
                .foregroundStyle(.white.opacity(0.9))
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
        .background(Color.red.opacity(0.12))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.red.opacity(0.62)).frame(height: 1)
        }
    }

    private func originBadge(_ origin: ModelOrigin) -> some View {
        HStack(spacing: 4) {
            Image(systemName: originIcon(origin))
            Text(origin.label)
        }
        .font(.system(size: 8, weight: .semibold, design: .monospaced))
        .foregroundStyle(originColor(origin))
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(originColor(origin).opacity(0.10), in: Capsule())
        .overlay(Capsule().stroke(originColor(origin).opacity(0.35), lineWidth: 1))
    }

    private func originIcon(_ origin: ModelOrigin) -> String {
        switch origin {
        case .local: return "desktopcomputer"
        case .lmLink: return "link"
        case .remoteEndpoint: return "network"
        case .unknown: return "questionmark.circle"
        }
    }

    private func originColor(_ origin: ModelOrigin) -> Color {
        switch origin {
        case .local: return .cyan
        case .lmLink: return .yellow
        case .remoteEndpoint: return .orange
        case .unknown: return .white.opacity(0.65)
        }
    }

    private func isLoaded(_ model: LMSModelInfo) -> Bool {
        store.loaded.contains {
            $0.modelKey == model.modelKey && store.origin(for: $0).isLocal
        }
    }

    private func modelDetails(_ model: LMSModelInfo) -> String {
        var parts = [model.modelKey]
        if let publisher = model.publisher, !publisher.isEmpty { parts.append(publisher) }
        if let params = model.paramsString { parts.append(params) }
        if let size = model.sizeBytes { parts.append(byteString(size)) }
        if let context = model.maxContextLength { parts.append(contextString(context)) }
        return parts.joined(separator: " - ")
    }

    private func runningDetails(_ model: LMSRunningModel) -> String {
        var parts: [String] = []
        if let status = model.status { parts.append(status) }
        if let context = model.contextLength { parts.append(contextString(context)) }
        if let queue = model.queued { parts.append("queued \(queue)") }
        if let parallel = model.parallel { parts.append("parallel \(parallel)") }
        return parts.joined(separator: " - ")
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func contextString(_ tokens: Int) -> String {
        if tokens >= 1_000 {
            return "\(tokens / 1_000)k ctx"
        }
        return "\(tokens) ctx"
    }

    private func mutate(_ operation: @escaping () async -> Bool) {
        Task {
            if await operation(), activeEndpointIsLocal {
                await chat.refreshModels()
            }
        }
    }
}
