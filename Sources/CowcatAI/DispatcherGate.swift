import Foundation

/// Strict dispatcher gate.
///
/// Every model call the app makes is dispatcher-mediated and dispatcher-bounded:
///
/// - Gemini and open-network calls already run through `router.py`
///   (`stream` / `call`), which enforces the hard bounds before it dials out.
/// - LM Studio local models are session-managed — the app owns the stream — so
///   this gate asks `router.py authorize` for a lease *inside* the stream task,
///   before a single byte is requested. No lease, no call: `streamChat` throws
///   the dispatcher's own refusal message.
///
/// Local turns on This Mac ask for that lease with the routing toggle on or
/// off: preferring the local OpenAI endpoint for transport must not turn into
/// an authorization bypass. With the toggle on, refusal is final (no setting,
/// no retry, no fallback to a direct call); with it off, only models the
/// dispatcher can resolve are gated, so arbitrary local servers keep working.
enum DispatcherGate {
    /// Same key `RouterControlSettings` persists, read without the main actor.
    static let enabledKey = "CowcatAIDispatcherControlsRouting"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// True when a turn must ask the dispatcher for a lease even with the
    /// routing toggle off: LM Studio local chat against this Mac. LM Studio
    /// Cloud (`cloud:` ids) and non-loopback servers keep the old toggle-only
    /// behaviour, so a workspace with routing off never starts failing paid or
    /// remote calls it used to allow.
    static func requiresLeaseAlways(for model: String, baseURL: URL?) -> Bool {
        guard !model.hasPrefix("cloud:") else { return false }
        return SensitiveModePolicy.isLoopback(baseURL)
    }

    /// Ask for a lease before a session-managed turn. Throws `ClientError` with
    /// the dispatcher's reason when a bound or quota is met.
    ///
    /// Returns `true` when a lease was granted: `authorize` has already booked
    /// the request slot, so the post-turn token log must be tokens-only to
    /// avoid counting the request twice. Returns `false` when no lease was
    /// requested or the unknown-model bypass applied — then the token log
    /// must book the request itself, or the ledger shows tokens with zero
    /// requests.
    ///
    /// `force` is the always-on local requirement above. Forced gating must not
    /// invent a refusal for a model the dispatcher has never seen — that is an
    /// unmanaged local server, not a bypass — so only an explicit routing
    /// toggle may fail closed on `unknown_model`.
    @discardableResult
    static func requireLease(model: String, estimatedTokens: Int = 0,
                             force: Bool = false,
                             family: String = "lmstudio-local") async throws -> Bool {
        let enabled = isEnabled
        guard enabled || force else { return false }
        guard let router = RouterClient() else {
            if enabled {
                throw LLMClient.ClientError.provider(
                    "Dispatch is on but the dispatcher script was not found, so this "
                    + "call is blocked. Restore the dispatcher to continue.")
            }
            return false
        }
        do {
            let payload = try await router.authorize(family: family,
                                                     model: model,
                                                     tokens: estimatedTokens)
            guard let lease = payload["lease"] as? String, !lease.isEmpty else {
                if enabled {
                    throw LLMClient.ClientError.provider(
                        "The dispatcher granted no lease; call blocked.")
                }
                return false
            }
            return true
        } catch let failure as RouterClient.Failure {
            if !enabled, failure.kind == "unknown_model" { return false }
            throw LLMClient.ClientError.provider("Dispatcher refused this call: \(failure.detail)")
        }
    }
}
