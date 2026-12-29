import SwiftUI

/// Human-in-the-loop gate for paid Gemini research. Runs the router's required
/// independent poll on two free models, records the verdicts with `decision`,
/// and hands the approved topic back to the research draft.
struct RouterApprovalSheet: View {
    let taskSummary: String
    let onUse: (String) -> Void

    @State private var topic = "paid-research-\(Int(Date().timeIntervalSince1970))"
    @State private var status = "Not run"
    @State private var details = ""
    @State private var approvals = 0
    @State private var denials = 0
    @State private var busy = false
    @State private var billingActive: Bool?
    @State private var proDisabled = false
    @State private var approvedTopic: String?
    @Environment(\.dismiss) private var dismiss

    private let reviewers = ["gemini-flash-lite-latest", "gemini-3.1-flash-lite"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetTitle(systemImage: "checkmark.shield.fill",
                       title: "Paid-model approval")
            Text("Free reviewers must approve paid Gemini usage before the router will admit it. The poll is recorded under a separate approval workspace.")
                .font(AppTheme.Text.label)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Approval topic").font(AppTheme.Text.microStrong)
                    .foregroundStyle(AppTheme.textTertiary)
                TextField("topic", text: $topic)
                    .textFieldStyle(.roundedBorder)
                    .font(AppTheme.Text.body)
                    .accessibilityIdentifier("approval.topic")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Task summary").font(AppTheme.Text.microStrong)
                    .foregroundStyle(AppTheme.textTertiary)
                Text(taskSummary.isEmpty ? "(no question yet)" : String(taskSummary.prefix(600)))
                    .font(AppTheme.Text.label)
                    .foregroundStyle(AppTheme.textSecondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
            }

            Text("Reviewers: \(reviewers.joined(separator: ", "))")
                .font(AppTheme.Text.micro)
                .foregroundStyle(AppTheme.textTertiary)

            if billingActive == false {
                Text("The router reports billing_active=false. You can record a poll, but paid calls will still be refused until billing is verified in registry.json.")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if proDisabled {
                Text("Gemini Pro is currently disabled by router policy (quota rpd=0 and blacklisted). Approval will not make pro calls succeed until the registry directive is lifted.")
                    .font(AppTheme.Text.micro)
                    .foregroundStyle(AppTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button("Run independent poll") { Task { await runPoll() } }
                    .accessibilityIdentifier("approval.poll")
                    .disabled(busy || taskSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let billingActive {
                    Text(billingActive ? "router billing: active" : "router billing: inactive")
                        .font(AppTheme.Text.micro)
                        .foregroundStyle(billingActive ? AppTheme.ok : AppTheme.warn)
                }
                Spacer()
                Button("Use approval") {
                    if let approvedTopic { onUse(approvedTopic) }
                    dismiss()
                }
                // R6.1: plain Return must not approve; approval requires an
                // explicit click or ⌘↩.
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("approval.use")
                .disabled(approvedTopic == nil)
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("approval.cancel")
            }

            Text(status)
                .font(AppTheme.Text.labelStrong)
                .foregroundStyle(approvals >= 2 && approvals > denials ? AppTheme.ok : AppTheme.textSecondary)
            if !details.isEmpty {
                ScrollView {
                    Text(details)
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(minWidth: 620, minHeight: 420)
        .background(AppTheme.surface)
        .foregroundStyle(AppTheme.textPrimary)
        .tint(AppTheme.accent)
        .onChange(of: topic) { _, _ in
            approvedTopic = nil
            approvals = 0
            denials = 0
            status = "Not run"
            details = ""
        }
        .task {
            if let router = RouterClient(), let status = try? await router.status() {
                billingActive = status["billing_active"] as? Bool
                proDisabled = status["gemini_pro_disabled"] as? Bool ?? false
            }
        }
    }

    private func runPoll() async {
        guard let router = RouterClient() else {
            status = "model-router skill not found"
            return
        }
        let cleanTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTopic.isEmpty else {
            status = "Approval topic must be non-empty"
            return
        }
        busy = true
        status = "Polling \(reviewers.count) free reviewers..."
        details = ""
        approvals = 0
        denials = 0
        let prompt = """
        You are an independent budget reviewer for an AI research system.
        A paid Gemini model may be used for the task below. Approve only if the
        task is high-value and cannot reasonably be done by a free or local model.
        Reply with exactly APPROVE or DENY on the first line, then one sentence.

        Task: \(String(taskSummary.prefix(2_000)))
        """
        let body = LLMClient.geminiBody(messages: [
            ChatMessage(role: "system", content: "Be strict, terse, and independent."),
            ChatMessage(role: "user", content: prompt),
        ])
        for model in reviewers {
            for attempt in 0..<2 {
                do {
                    // Reviewers are tiny classify calls normally answered in
                    // ~1s. A 25s cap (plus one retry) keeps an upstream stall
                    // from holding the sheet on "Polling..." for minutes.
                    let reply = try await router.call(model: model, body: body,
                                                      maxOutputTokens: 48,
                                                      timeout: 25)
                    let first = reply.text
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .uppercased()
                    let approved = first.hasPrefix("APPROVE") && !first.hasPrefix("DENY")
                    if approved { approvals += 1 } else { denials += 1 }
                    let oneLine = reply.text.replacingOccurrences(of: "\n", with: " ")
                    details += "\(model): \(approved ? "APPROVE" : "DENY") - "
                        + String(oneLine.prefix(240)) + "\n"
                    break
                } catch {
                    if attempt == 0 { continue }
                    denials += 1
                    details += "\(model): ERROR - \(error.localizedDescription)\n"
                }
            }
        }
        do {
            _ = try await router.decision(topic: cleanTopic, approves: approvals,
                                          denies: denials,
                                          workspace: "CowcatAIApproval",
                                          note: "reviewers: \(reviewers.joined(separator: ", "))")
            if approvals >= 2 && approvals > denials {
                approvedTopic = cleanTopic
                status = "Approved \(approvals)-\(denials). Use this topic for the research run."
            } else {
                approvedTopic = nil
                status = "Not approved (\(approvals) approve / \(denials) deny)."
            }
        } catch {
            status = "Poll finished but recording failed: \(error.localizedDescription)"
        }
        busy = false
    }
}
