# Concurrency inventory (U0 stub)

> **Pre-release alpha.** Required by the 2026-12-25 code review ("each shared
> mutable state object names its owner, actor/queue, and lock rationale").
> U0 lands the census; U1/U4 assign owners during the shell decomposition.
> Every row marked PENDING must be resolved before U4 exits.

## Method

Grep-verified census of `Sources/CowcatAI/*.swift` for the three shared-state
patterns the review named: `@unchecked Sendable`, `NSLock`, and
`nonisolated(unsafe)` statics. Test-only files (SelfTest, *SelfTest) are
excluded from ownership planning but listed for completeness.

## Findings

| # | Object | File | Pattern | Current owner | U1/U4 owner (PENDING) |
| --- | --- | --- | --- | --- | --- |
| 1 | `ContentView.Coordinator` | ContentView.swift (WindowTabbingAccessor coordinator) | `@unchecked Sendable` | NSViewRepresentable coordinator, main-actor only | **ASSIGNED (U1):** main-actor-only; shell column/inspector state moved to `ShellState` (`Sources/CowcatAI/ShellState.swift`), `--shell-state-test` guards it. Coordinator stays main-actor; no lock needed. |
| 2 | `DispatcherClient.ProcessCancellation` | DispatcherClient.swift:1096 | `@unchecked Sendable` + NSLock | dispatcher stream lifecycle | PENDING — keep with dispatcher client |
| 3 | `DispatcherClient.StreamState` | DispatcherClient.swift:1344 | `@unchecked Sendable` + NSLock | SSE stream parsing | PENDING — actor or MainActor-isolated |
| 4 | `DispatcherClient.StderrBox` | DispatcherClient.swift:1361 | `@unchecked Sendable` | child-process stderr capture | PENDING — keep with #2 |
| 5 | `DispatcherClient.identifier/identity/workspaceID` | DispatcherClient.swift:19,27,113 | `nonisolated(unsafe)` statics | process-global identity | PENDING — move to an identity actor/config |
| 6 | `CopilotAuth` token cache | CopilotAuth.swift:68-69 | NSLock + `nonisolated(unsafe)` static | auth token cache | PENDING — actor-isolated cache |
| 7 | `CopilotAuto` cache | CopilotAuto.swift:34-35 | NSLock + `nonisolated(unsafe)` static | auto-selection cache | PENDING — actor-isolated cache |
| 8 | `InMemoryGoogleDriveTokenStore` | GoogleDriveAuth.swift:210 | `@unchecked Sendable` | token store | PENDING — keep; document rationale |
| 9 | `GoogleOAuthLoopbackServer` (+ConnectionHandler, StartState) | GoogleDriveAuth.swift:306-339 | `@unchecked Sendable` ×3 | OAuth loopback server | PENDING — keep; document rationale |
| 10 | `MetalRenderer` internals | Renderer.swift | scroll/layout state, coalesced rebuilds | main thread via MTKViewDelegate | **ASSIGNED (U1):** single-thread owner is the main actor via MTKViewDelegate; the offscreen benchmark path (`--transcript-bench`) constructs its own instance per run. No cross-thread sharing; documented in Renderer header. |
| 11 | `ChatModel` transcript/scroll state | ChatModel.swift | `@MainActor` class w/ mutable transcript | main actor | **ASSIGNED (U1):** stays main-actor; view split (Task 3d) moved presentation out of ContentView.swift into ChatPane.swift/SettingsPane.swift so ChatModel is reached only through its @Published surface. Further state extraction deferred to U4 with the transcript work. |
| 12 | Test-only latches/boxes | SelfTest.swift, GoogleDriveSelfTest.swift | `@unchecked Sendable` ×~10 | test harness | No action; excluded from ownership plan |

## Rules for U1/U4 resolution

1. Every `@unchecked Sendable` must name its synchronization domain in a
   doc comment (main-actor-only, lock-protected, or send-by-value).
2. `nonisolated(unsafe)` statics are capped: any new one requires a comment
   justifying why an actor cannot own it.
3. NSLock usage is discouraged in favor of actor isolation; existing locks
   (#2–#7) get a rationale comment or migration plan at U1.
4. The lint ratchet (`scripts/ui_lint.py`) gains a rule at U4 if this count
   grows beyond the U0 baseline (11 production rows).

## Status

- Census: **complete** (grep-verified, 2026-12-28).
- Rows #1/#10/#11: **assigned at U1** (2026-12-28).
- Rows #2–#9: PENDING — U2/U4 (dispatcher client and auth caches).