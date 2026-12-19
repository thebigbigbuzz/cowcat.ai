import Foundation

/// Strict dispatcher gate.
///
/// With Dispatch switched on, every model call is dispatcher-mediated and
/// dispatcher-bounded:
///
/// - Gemini and open-network calls already run through `router.py`
///   (`stream` / `call`), which enforces the hard bounds before it dials out.
/// - LM Studio local models are session-managed — the app owns the stream — so
///   this gate asks `router.py authorize` for a lease *inside* the stream task,
///   before a single byte is requested. No lease, no call: `streamChat` throws
///   the dispatcher's own refusal message.
///
/// There is deliberately no override here: no setting, no retry, no fallback to
/// a direct call. The bounds live in the dispatcher (config `bounds`), are
/// always enforced, and book the request at admission.
enum DispatcherGate {
    /// Same key `RouterControlSettings` persists, read without the main actor.
    static let enabledKey = "CowcatAIDispatcherControlsRouting"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// Ask for a lease before a session-managed turn. Throws `ClientError` with
    /// the dispatcher's reason when a bound or quota is met.
    static func requireLease(model: String, estimatedTokens: Int = 0) async throws {
        guard isEnabled else { return }
        guard let router = RouterClient() else {
            throw LLMClient.ClientError.provider(
                "Dispatch is on but the dispatcher script was not found, so this "
                + "call is blocked. Restore the dispatcher to continue.")
        }
        do {
            let payload = try await router.authorize(family: "lmstudio-local",
                                                     model: model,
                                                     tokens: estimatedTokens)
            guard let lease = payload["lease"] as? String, !lease.isEmpty else {
                throw LLMClient.ClientError.provider("The dispatcher granted no lease; call blocked.")
            }
        } catch let failure as RouterClient.Failure {
            throw LLMClient.ClientError.provider("Dispatcher refused this call: \(failure.detail)")
        }
    }
}
