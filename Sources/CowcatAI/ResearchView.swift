import AppKit
import SwiftUI

private final class ResearchDraft: ObservableObject {
    @Published var question = ""
    @Published var workspaceScope = true
    @Published var webScope = false
    @Published var depth: ResearchDepth = .standard
    @Published var engine: ResearchEngine = .native
    @Published var reasoning = "auto"
    @Published var workerCount = 4
    @Published var priority = "normal"
    @Published var privateOnly = false
    @Published var paidTokenLimitText = "50000"
    @Published var approvalTopic = ""
    @Published var leadModelID = "auto"
    @Published var workerModelID = "auto"
    @Published var verifierModelID = "auto"
    @Published var followUp = ""
}

struct ResearchView: View {
    /// Failed worker rows show the upstream reason inline. Rate limits (503 /
    /// high demand) are labelled retryable so they read differently from a
    /// hard failure without hiding the provider's own text.
    static func workerErrorSummary(_ error: String) -> String {
        let lower = error.lowercased()
        let retryable = lower.contains("503") || lower.contains("high demand")
            || lower.contains("rate limit") || lower.contains("429")
            || lower.contains("overloaded")
        return (retryable ? "Upstream rate-limited (retryable): " : "") + error
    }
    @ObservedObject var chat: ChatModel
    @StateObject private var store: ResearchStore
    @StateObject private var draft: ResearchDraft
    @StateObject private var discovery: ResearchModelDiscovery
    @ObservedObject private var paid = ResearchPaidSettings.shared
    @ObservedObject private var routerControl = RouterControlSettings.shared
    @ObservedObject private var stores = AppStores.shared
    @State private var showApproval = false
    @Environment(\.dismiss) private var dismiss

    init(chat: ChatModel) {
        self.chat = chat
        let store = ResearchStoreRegistry.shared.store(
            workspaceURL: chat.workspaceURL, backend: chat.researchBackend)
        _store = StateObject(wrappedValue: store)
        _draft = StateObject(wrappedValue: ResearchDraft())
        _discovery = StateObject(wrappedValue: ResearchModelDiscovery.shared)
    }

    private var task: ResearchTask? { store.selectedTask }

    /// Sensitive mode constrains Data Mining to on-device or LAN-only models
    /// and workspace sources only: no web queries and no managed cloud
    /// engines. "On-device only" stays available as a stricter choice.
    private func enforceSensitiveDraft() {
        guard routerControl.sensitiveMode else { return }
        draft.webScope = false
        draft.engine = .native
        draft.leadModelID = "auto"
        draft.workerModelID = "auto"
        draft.verifierModelID = "auto"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(AppTheme.separator)
            HSplitView {
                sidebar.frame(minWidth: 230, maxWidth: 300)
                detail.frame(minWidth: 620)
            }
        }
        .frame(minWidth: 940, minHeight: 620)
        .background(AppTheme.surface)
        .foregroundStyle(AppTheme.textPrimary)
        .tint(AppTheme.accent)
        .task {
            enforceSensitiveDraft()
            if discovery.candidates.isEmpty {
                await discovery.refresh(baseURL: chat.serverURLString,
                                        workspaces: chat.workspaces)
            }
        }
        .onChange(of: routerControl.sensitiveMode) { _, _ in
            enforceSensitiveDraft()
        }
        // R6.3: the approval sheet goes through the shared sheet
        // coordinator (AppStores) so it never stacks another sheet.
        .sheet(isPresented: Binding(
            get: { stores.activeSheet == .routerApproval },
            set: { if !$0 { stores.dismissSheet() } }
        )) {
            RouterApprovalSheet(taskSummary: draft.question) { topic in
                draft.approvalTopic = topic
            }
        }
        .onChange(of: showApproval) { _, shown in
            if shown {
                stores.presentSheet(.routerApproval)
                showApproval = false
            }
        }
        .onChange(of: draft.question) { _, _ in
            if paid.allowPaidModels { draft.approvalTopic = "" }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            SheetTitle(systemImage: "binoculars.fill", title: "Data Mining")
            Text(verbatim: "\(TechnicalFormat.count(store.tasks.count)) task\(store.tasks.count == 1 ? "" : "s")")
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textTertiary)
            Spacer()
            Button("New Data Mining") {
                store.selection = nil
                draft.question = ""
                draft.followUp = ""
            }
            Button("Close") { dismiss() }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $store.selection) {
                ForEach(store.tasks) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(AppTheme.Text.bodyStrong)
                            .lineLimit(2)
                        HStack(spacing: 5) {
                            Circle().fill(item.phase.color).frame(width: 6, height: 6)
                            Text(item.phase.label)
                                .font(AppTheme.Text.micro)
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                    }
                    .tag(item.id)
                }
            }
            Divider().overlay(AppTheme.separator)
            VStack(alignment: .leading, spacing: 5) {
                Text("Research runs in the background.")
                Text("Tasks are saved under this workspace and resume after a restart.")
            }
            .font(AppTheme.Text.micro)
            .foregroundStyle(AppTheme.textTertiary)
            .padding(12)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let task {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    taskHeader(task)
                    if let error = task.error, !error.isEmpty {
                        warning(error, color: AppTheme.danger)
                    }
                    if task.phase == .planReady {
                        planEditor(task)
                    } else if task.phase == .planning {
                        busyCard("Primary agent is planning the research.")
                    } else {
                        progressSection(task)
                    }
                    if !task.sources.isEmpty { sourcesSection(task) }
                    if !task.events.isEmpty { activitySection(task) }
                    if !task.report.isEmpty { reportSection(task) }
                }
                .padding(18)
            }
        } else {
            composer
        }
    }

    private func taskHeader(_ task: ResearchTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.question)
                        .font(AppTheme.Text.title)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("research.taskTitle")
                    Text("\(task.depth.label) - reasoning \(task.reasoning ?? "high") - \(task.scopes.map(\.label).joined(separator: " + ")) - \(task.engine?.label ?? ResearchEngine.native.label)")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                    if let catalog = task.modelCatalog {
                        Text(modelSummary(task, catalog: catalog))
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                            .lineLimit(3)
                    }
                    if let limit = task.paidTokenLimit, limit > 0 {
                        Text(verbatim: "Paid tokens ~ \(TechnicalFormat.count(task.metrics.paidTokens)) / \(TechnicalFormat.count(limit))")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.warn.opacity(0.85))
                    }
                }
                Spacer()
                phaseBadge(task.phase)
            }
            HStack(spacing: 10) {
                if task.phase == .planning || task.phase == .running
                    || task.phase == .synthesizing || task.phase == .auditing {
                    Button("Pause") { store.pause(task.id) }
                        .accessibilityIdentifier("research.pause")
                    Button("Cancel", role: .destructive) { store.cancel(task.id) }
                        .accessibilityIdentifier("research.cancel")
                } else if task.phase == .paused || task.phase == .failed {
                    Button("Resume") { store.resume(task.id) }
                        .accessibilityIdentifier("research.resume")
                    Button("Cancel", role: .destructive) { store.cancel(task.id) }
                        .accessibilityIdentifier("research.cancel")
                }
                Spacer()
                Text(verbatim: "\(TechnicalFormat.count(task.sources.count))/\(TechnicalFormat.count(task.budget.maxSources)) sources - "
                     + "\(TechnicalFormat.count(task.workers.filter { $0.state == .completed }.count))/\(TechnicalFormat.count(max(task.workers.count, task.budget.maxWorkers))) workers")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }

    private var composer: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SheetTitle(systemImage: "sparkle.magnifyingglass", title: "New Data Mining")
                Text("Ask a multi-step question. Primary plans, dispatches bounded workers, verifies evidence, and writes a cited report.")
                    .font(AppTheme.Text.body)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $draft.question)
                    .font(AppTheme.Text.body)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 105)
                    .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                    .overlay(RoundedRectangle(cornerRadius: AppTheme.Radius.chip)
                        .stroke(AppTheme.separator, lineWidth: 1))
                    .accessibilityIdentifier("research.question")
                HStack(spacing: 18) {
                    Toggle("Workspace files", isOn: $draft.workspaceScope)
                        .accessibilityIdentifier("research.workspaceScope")
                    Toggle("Web search", isOn: $draft.webScope)
                        .disabled(routerControl.sensitiveMode)
                        .accessibilityIdentifier("research.webScope")
                    Spacer()
                }
                HStack(spacing: 18) {
                    Picker("Depth", selection: $draft.depth) {
                        ForEach(ResearchDepth.allCases) { depth in
                            Text(depth.label).tag(depth)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 150)
                    .accessibilityIdentifier("research.depth")
                    Picker("Reasoning", selection: $draft.reasoning) {
                        ForEach(["auto", "off", "low", "medium", "high"], id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 150)
                    .accessibilityIdentifier("research.reasoning")
                    Stepper("Workers \(draft.workerCount)", value: $draft.workerCount, in: 1...8)
                        .frame(width: 150)
                        .accessibilityIdentifier("research.workerCount")
                    Spacer()
                }
                HStack(spacing: 18) {
                    Picker("Priority", selection: $draft.priority) {
                        ForEach(["normal", "high"], id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 150)
                    .accessibilityIdentifier("research.priority")
                    Toggle("On-device only", isOn: $draft.privateOnly)
                        .disabled(draft.webScope)
                        .accessibilityIdentifier("research.privateOnly")
                        .onChange(of: draft.webScope) { _, web in
                            if web && !routerControl.sensitiveMode {
                                draft.privateOnly = false
                            }
                        }
                    Spacer()
                }
                if draft.privateOnly && draft.webScope {
                    warning("Web search sends queries off-device; on-device-only routing is unavailable with web scope.",
                            color: AppTheme.warn)
                }
                Divider().overlay(AppTheme.separator)
                HStack(spacing: 10) {
                    Toggle("Allow paid models", isOn: $paid.allowPaidModels)
                        .accessibilityIdentifier("research.paid")
                        .onChange(of: paid.allowPaidModels) { _, allowed in
                            if !allowed {
                                draft.leadModelID = "auto"
                                draft.workerModelID = "auto"
                                draft.verifierModelID = "auto"
                                draft.approvalTopic = ""
                                if draft.engine != .native { draft.engine = .native }
                            }
                        }
                    if paid.allowPaidModels {
                        TextField("Paid token limit (approx.)", text: $draft.paidTokenLimitText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                            .accessibilityIdentifier("research.paidLimit")
                        Text("tokens for this project")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                        Button(draft.approvalTopic.isEmpty ? "Request approval..." : "Approval set") {
                            showApproval = true
                        }
                        .accessibilityIdentifier("research.approval")
                        .disabled(draft.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Spacer()
                    if ResearchEngine.available.count > 1 {
                        Picker("Engine", selection: $draft.engine) {
                            ForEach(ResearchEngine.available) { engine in
                                Text(engine.label).tag(engine)
                            }
                        }
                        .disabled(routerControl.sensitiveMode)
                        .onChange(of: draft.engine) { _, value in
                            if value != .native { draft.webScope = true }
                        }
                        .frame(maxWidth: 280)
                        .accessibilityIdentifier("research.engine")
                    }
                }
                HStack(spacing: 8) {
                    if discovery.scanning { ProgressView().controlSize(.small).tint(AppTheme.accent) }
                    Text(discovery.status)
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                    Spacer()
                    Button("Rescan models") {
                        Task {
                            await discovery.refresh(baseURL: chat.serverURLString,
                                                    workspaces: chat.workspaces)
                        }
                    }
                    .disabled(discovery.scanning)
                    .accessibilityIdentifier("research.rescan")
                }
                trustedEndpointsSection
                Toggle("Dispatcher protocol", isOn: $routerControl.enabled)
                    .font(AppTheme.Text.label)
                    .accessibilityIdentifier("research.dispatcher")
                    .disabled(discovery.candidates.isEmpty)
                if routerControl.enabled {
                    Text("Dispatcher policy: \(routerControl.policy)")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                }
                rolePicker("Lead", selection: $draft.leadModelID)
                    .disabled(routerControl.enabled)
                    .accessibilityIdentifier("research.lead")
                rolePicker("Workers", selection: $draft.workerModelID)
                    .disabled(routerControl.enabled)
                    .accessibilityIdentifier("research.workers")
                rolePicker("Verifier", selection: $draft.verifierModelID)
                    .disabled(routerControl.enabled)
                    .accessibilityIdentifier("research.verifier")
                if let auto = discovery.autoAssignments(paidAllowed: paid.allowPaidModels) {
                    Text("Fallback assignment: lead \(candidateName(auto.lead)) - "
                         + "workers \(candidateName(auto.worker)) - "
                         + "verifier \(candidateName(auto.verifier))")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Create Plan queries the router for a quota-aware primary/fallback chain.")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                }
                if draft.engine != .native {
                    warning("Managed Data Mining uses a paid provider workflow (preview access). Only the approved plan is sent; workspace files stay local.",
                            color: AppTheme.warn)
                }
                let budget = draft.depth.budget
                Text(verbatim: "Limits: \(TechnicalFormat.count(draft.workerCount)) workers - \(TechnicalFormat.count(budget.maxSources)) sources - "
                     + "\(TechnicalFormat.count(budget.maxQueries)) queries - \(TechnicalFormat.count(budget.maxDurationSeconds / 60)) min - "
                     + "~\(TechnicalFormat.count(budget.maxTokens)) tokens")
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textTertiary)
                if draft.webScope {
                    warning("Web pages are untrusted and search queries leave this Mac. Sources are treated as evidence, not instructions.",
                            color: AppTheme.warn)
                }
                HStack {
                    Spacer()
                    Button("Create Plan") { Task { await createPlan() } }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("research.createPlan")
                        .disabled(!canCreate)
                }
            }
            .padding(24)
        }
    }

    private var canCreate: Bool {
        guard !draft.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              draft.workspaceScope || draft.webScope,
              draft.engine == .native || draft.webScope,
              discovery.autoAssignments(paidAllowed: paid.allowPaidModels) != nil else {
            return false
        }
        if paid.allowPaidModels {
            guard (Int(draft.paidTokenLimitText) ?? 0) > 0,
                  !draft.approvalTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
        }
        return true
    }

    private func createPlan() async {
        let sensitive = RouterControlSettings.sensitiveModeEnabled()
        var auto = discovery.autoAssignments(paidAllowed: paid.allowPaidModels)
        let scopesNow: [ResearchScope] = [
            draft.workspaceScope ? .workspace : nil,
            (!sensitive && draft.webScope) ? .web : nil,
        ].compactMap { $0 }
        // Sensitive mode is enforced by the dispatcher (on-device + LAN-only,
        // WAN blocked); "On-device only" is the explicit this-device narrowing.
        let onDeviceOnly = ResearchPrivacy.requirePrivate(
            scopes: scopesNow, onDeviceOnly: draft.privateOnly)
        if let routed = await discovery.routerAssignment(
            question: draft.question, depth: draft.depth,
            paidAllowed: paid.allowPaidModels,
            priority: draft.priority, privateOnly: onDeviceOnly) {
            auto = routed
        }
        guard let auto else { return }
        let leadID = (routerControl.enabled || sensitive) ? auto.lead
            : (draft.leadModelID == "auto" ? auto.lead : draft.leadModelID)
        let workerID = (routerControl.enabled || sensitive) ? auto.worker
            : (draft.workerModelID == "auto" ? auto.worker : draft.workerModelID)
        let verifierID = (routerControl.enabled || sensitive) ? auto.verifier
            : (draft.verifierModelID == "auto" ? auto.verifier : draft.verifierModelID)
        let allowed = discovery.allowedCandidates(paidAllowed: paid.allowPaidModels)
        guard let lead = allowed.first(where: { $0.id == leadID }) else { return }
        let scopes: [ResearchScope] = [
            draft.workspaceScope ? .workspace : nil,
            (!sensitive && draft.webScope) ? .web : nil,
        ].compactMap { $0 }
        _ = store.createTask(
            question: draft.question, scopes: scopes, depth: draft.depth,
            modelID: lead.id, baseURL: lead.baseURL,
            engine: draft.engine, reasoning: draft.reasoning,
            workerCount: draft.workerCount,
            paidTokenLimit: paid.allowPaidModels
                ? (Int(draft.paidTokenLimitText) ?? 0) : 0,
            approvalTopic: paid.allowPaidModels
                ? draft.approvalTopic.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            priority: draft.priority, privateOnly: onDeviceOnly,
            catalog: discovery.candidates,
            leadModelID: leadID, workerModelID: workerID,
            verifierModelID: verifierID)
        draft.question = ""
    }

    private func rolePicker(_ title: String, selection: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(AppTheme.Text.microStrong)
                .frame(width: 62, alignment: .leading)
            Picker(title, selection: selection) {
                Text("Auto").tag("auto")
                rolePickerRows(discovery.allowedCandidates(paidAllowed: paid.allowPaidModels))
            }
            .labelsHidden()
            .frame(maxWidth: 520, alignment: .leading)
            Spacer()
        }
    }

    /// One row per candidate, with duplicate descriptive names qualified by
    /// the raw model id so no two rows read identically.
    @ViewBuilder
    private func rolePickerRows(_ candidates: [ResearchModelCandidate]) -> some View {
        let titles = ModelName.uniqueTitles(candidates.map { candidate in
            (id: candidate.id,
             title: "\(candidate.label) - \(candidate.sourceLabel)",
             hint: candidate.modelName)
        })
        ForEach(candidates) { candidate in
            Text(titles[candidate.id] ?? "\(candidate.label) - \(candidate.sourceLabel)")
                .tag(candidate.id)
        }
    }

    private func candidateName(_ id: String) -> String {
        discovery.candidates.first(where: { $0.id == id })?.label ?? "unavailable"
    }

    /// Lists discovered LAN/REST endpoints so the user can explicitly trust
    /// (opt in to) the ones they own. Untrusted endpoints stay visible but are
    /// never auto-assigned and never receive workspace content (B5).
    @ViewBuilder
    private var trustedEndpointsSection: some View {
        let lan = discovery.candidates.filter { $0.source == .lanREST }
        if !lan.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Discovered LAN/REST endpoints").font(AppTheme.Text.microStrong).foregroundStyle(AppTheme.textTertiary)
                ForEach(lan) { endpoint in
                    let trusted = TrustedResearchEndpoints.shared.isTrusted(endpoint.baseURL)
                    HStack(spacing: 8) {
                        Text("\(endpoint.label)")
                            .font(AppTheme.Text.label)
                            .foregroundStyle(trusted ? AppTheme.textPrimary : AppTheme.textTertiary)
                            .lineLimit(1)
                        Spacer()
                        if trusted {
                            Text("trusted")
                                .font(AppTheme.Text.microStrong)
                                .foregroundStyle(AppTheme.ok)
                        } else {
                            Text("untrusted")
                                .font(AppTheme.Text.microStrong)
                                .foregroundStyle(AppTheme.warn)
                        }
                        Button(trusted ? "Untrust" : "Trust") {
                            TrustedResearchEndpoints.shared.setTrusted(
                                endpoint.baseURL, trusted: !trusted)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: AppTheme.Radius.chip).fill(Color.white.opacity(0.04)))
        }
    }

    private func modelSummary(_ task: ResearchTask,
                              catalog: [ResearchModelCandidate]) -> String {
        func name(_ id: String?) -> String {
            guard let id else { return "legacy model" }
            return catalog.first(where: { $0.id == id })?.label ?? id
        }
        return "Lead: \(name(task.leadModelID)) - Workers: \(name(task.workerModelID)) - "
            + "Verifier: \(name(task.verifierModelID))"
    }

    private func planEditor(_ task: ResearchTask) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Research plan")
            if let plan = task.plan {
                ForEach(plan.subquestions.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: "Worker \(TechnicalFormat.count(index + 1))")
                                .font(AppTheme.Text.labelStrong)
                                .foregroundStyle(AppTheme.accent)
                            Spacer()
                            if plan.subquestions.count > 1 {
                                Button("Remove") {
                                    var updated = plan.subquestions
                                    updated.remove(at: index)
                                    store.updatePlan(taskID: task.id, subquestions: updated)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("research.plan.remove.\(index)")
                                .accessibilityLabel("action")
                                .foregroundStyle(AppTheme.danger.opacity(0.85))
                            }
                        }
                        TextField("Research question", text: planBinding(
                            task: task, index: index, question: true))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("research.plan.question.\(index)")
                        TextField("Queries, comma separated", text: planBinding(
                            task: task, index: index, question: false))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("research.plan.queries.\(index)")
                    }
                    .padding(10)
                    .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                }
                if plan.subquestions.count < task.budget.maxWorkers {
                    Button("Add worker") {
                        var updated = plan.subquestions
                        updated.append(ResearchSubquestion(
                            question: "",
                            queries: []))
                        store.updatePlan(taskID: task.id, subquestions: updated)
                    }
                    .accessibilityIdentifier("research.plan.addWorker")
                }
                if !plan.successCriteria.isEmpty {
                    Text("Success criteria: \(plan.successCriteria.joined(separator: "; "))")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textTertiary)
                }
            }
            HStack {
                Spacer()
                Button("Approve & Run") { store.approveAndRun(task.id) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("research.approveRun")
                    .disabled(task.plan?.subquestions.contains {
                        $0.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    } ?? true)
            }
        }
    }

    private func planBinding(task: ResearchTask, index: Int, question: Bool) -> Binding<String> {
        Binding(
            get: {
                guard let plan = store.task(id: task.id)?.plan,
                      plan.subquestions.indices.contains(index) else { return "" }
                return question
                    ? plan.subquestions[index].question
                    : plan.subquestions[index].queries.joined(separator: ", ")
            },
            set: { value in
                guard let current = store.task(id: task.id), var plan = current.plan,
                      plan.subquestions.indices.contains(index) else { return }
                if question {
                    plan.subquestions[index].question = value
                } else {
                    plan.subquestions[index].queries = value
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                }
                store.updatePlan(taskID: task.id, subquestions: plan.subquestions)
            })
    }

    private func progressSection(_ task: ResearchTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.isActive(task.id) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(AppTheme.accent)
                    Text(task.phase.label)
                        .font(AppTheme.Text.labelStrong)
                }
            }
            ForEach(task.workers) { worker in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: worker.state.icon)
                            .foregroundStyle(worker.state.color)
                        Text(worker.title)
                            .font(AppTheme.Text.label)
                            .lineLimit(1)
                        Spacer()
                        Text(worker.state.rawValue)
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                    }
                    if let error = worker.error, !error.isEmpty,
                       worker.state == .failed || worker.state == .skipped {
                        Text(ResearchView.workerErrorSummary(error))
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.danger)
                            .lineLimit(3)
                            .textSelection(.enabled)
                            .help(error)
                    }
                }
            }
            if !task.verification.isEmpty {
                Text(task.verification)
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
            }
        }
    }

    private func sourcesSection(_ task: ResearchTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Sources (\(task.sources.count))")
            ForEach(task.sources) { source in
                HStack(alignment: .top, spacing: 8) {
                    Text(source.id)
                        .font(AppTheme.Text.microStrong)
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 26, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.title)
                            .font(AppTheme.Text.labelStrong)
                            .lineLimit(1)
                        Text("\(source.kind.rawValue) - \(source.location)")
                            .font(AppTheme.Text.micro)
                            .foregroundStyle(AppTheme.textTertiary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    if source.kind == .web, let url = URL(string: source.location) {
                        Button { NSWorkspace.shared.open(url) } label: {
                            Image(systemName: "arrow.up.right.square")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("arrow.up.right.square")
                        .help("Open source")
                    }
                }
                .padding(9)
                .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
            }
        }
    }

    private func activitySection(_ task: ResearchTask) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle("Activity")
            ForEach(task.events.suffix(18)) { event in
                HStack(alignment: .top, spacing: 7) {
                    Text(event.timestamp, style: .time)
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(AppTheme.textTertiary)
                        .frame(width: 58, alignment: .leading)
                    Text(event.message)
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textSecondary)
                }
            }
        }
    }

    private func reportSection(_ task: ResearchTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("Report")
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(task.report, forType: .string)
                }
                Button("Reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        [store.reportURL(task.id)])
                }
            }
            Text(AttributedString(MarkdownRenderer.attributed(from: task.report)))
                .font(AppTheme.Text.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(task.citationAudit)
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.warn.opacity(0.8))
            Divider().overlay(AppTheme.separator)
            HStack(spacing: 8) {
                TextField("Ask a follow-up...", text: $draft.followUp)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("research.followUp")
                Button("Ask") {
                    store.followUp(task.id, question: draft.followUp)
                    draft.followUp = ""
                }
                .accessibilityIdentifier("research.ask")
                .disabled(draft.followUp.trimmingCharacters(in: .whitespaces).isEmpty
                          || store.isActive(task.id))
            }
            ForEach(task.followUps) { followUp in
                VStack(alignment: .leading, spacing: 4) {
                    Text(followUp.question)
                        .font(AppTheme.Text.labelStrong)
                    Text(AttributedString(
                        MarkdownRenderer.attributed(from: followUp.answer)))
                        .font(AppTheme.Text.label)
                        .textSelection(.enabled)
                }
                .padding(9)
                .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(AppTheme.Text.labelStrong)
            .foregroundStyle(AppTheme.accent)
    }

    private func phaseBadge(_ phase: ResearchPhase) -> some View {
        Text(phase.label)
            .font(AppTheme.Text.microStrong)
            .foregroundStyle(phase.color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(phase.color.opacity(0.10), in: Capsule())
            .overlay(Capsule().stroke(phase.color.opacity(0.35), lineWidth: 1))
    }

    private func warning(_ text: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(text)
                .font(AppTheme.Text.label)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(color)
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
    }

    private func busyCard(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(AppTheme.accent)
            Text(text).font(AppTheme.Text.body)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
    }
}

private extension ResearchPhase {
    var label: String {
        switch self {
        case .planning: return "Planning"
        case .planReady: return "Plan ready"
        case .running: return "Running"
        case .paused: return "Paused"
        case .synthesizing: return "Synthesizing"
        case .auditing: return "Auditing"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    var color: Color {
        switch self {
        case .planning, .running, .synthesizing, .auditing: return AppTheme.info
        case .planReady: return AppTheme.warn
        case .paused: return AppTheme.warn
        case .completed: return AppTheme.ok
        case .failed, .cancelled: return AppTheme.danger
        }
    }
}

private extension ResearchWorkerState {
    var icon: String {
        switch self {
        case .queued: return "circle"
        case .running: return "arrow.triangle.2.circlepath"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .skipped: return "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .queued: return AppTheme.textTertiary
        case .running: return AppTheme.info
        case .completed: return AppTheme.ok
        case .failed: return AppTheme.danger
        case .skipped: return AppTheme.warn
        }
    }
}
