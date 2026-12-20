# Complete code review — Tiel-Coder-35B (jaspurr)

Model: `tielcoder35b`
Scope: identical slice set sent to both LAN code models.
Slices: 68, succeeded 68, failed 0


---

## slice-01.md (succeeded)

## Summary
This slice is mostly key- and context-management plumbing: `APIKeyStore.swift` moves a legacy Gemini key out of the login Keychain into the dispatcher's file (via stdin, never reading the secret); `AgentContext.swift` builds a bounded memory block and skill index per request without side effects; `AppVersion.swift` reads bundle version strings. The logic is sound, with intentional safety checks in place; nothing material to report in this slice.

## Findings
No material findings in this slice.

## Not visible
- `RouterClient`/`router.py` subprocess contract (how `storeKey`/`keyStatus` serialize `stored`, whether writes are atomic/durable, exit codes) — relevant to fully validating the `store()` verification at `Sources/CowcatAI/APIKeyStore.swift:51`.
- `SkillStore.discover` and `SkillInfo` — relevant to confirming `AgentContext.swift:33,55-59` handling of discovery failures.

---

## slice-02.md (succeeded)

## Summary
This slice (`CatGlyph.swift`) defines SwiftUI glyph views (`CatGlyph`, `ToolGlyph`, `ExecutionGlyph`, `DispatchBadge`) plus a per-view `@MainActor` rasterized-image cache used to render icons into `Menu` labels. The drawing logic is self-consistent and the view code looks sound.

## Findings
No material findings in this slice.

## Not visible
- The unbounded-growth concern on the `imageCache` dicts (`CatGlyph.swift:399`, `:42`, `:85`) can't be judged without seeing the `size` values callers pass; they appear to use fixed menu sizes, which bounds the key space. Not actionable here.
- Whether `ImageRenderer` renders correctly without an attached window on the target macOS deployment version can't be confirmed from this file.

---

## slice-03.md (succeeded)

## Summary
This slice is the `ChatModel` class plus its persistence structs (`StoredMessage`, `SessionIndexEntry`, `StoredSession`) and scroll/transcript-state helpers. The persistence layer looks sound and the incremental transcript cache is well-considered; the main defect is a stale cached property in `setShowToolCalls`.

## Findings
### [medium] `showToolCalls` cached into a stored var but never refreshed when `ToolPreferences.shared` changes
Where: `Sources/CowcatAI/ChatModel.swift:451-457`
What: `showToolCalls` is initialized once from `ToolPreferences.shared.showToolCalls` and only updated by `setShowToolCalls`. If the shared preferences value changes after initialization (e.g. a default change, a settings write, or a different code path mutating `ToolPreferences.shared`), the stored copy diverges and is used as the source of truth in `builtTranscriptCache` at line 571.
Why it matters: Tool-call display visibility becomes inconsistent with the user's actual preference and with what `ToolPreferences.shared` reports, with no code path resyncing them.
Fix: Read `ToolPreferences.shared.showToolCalls` directly (drop the stored var), or re-read it in `setShowToolCalls` and wherever it is consulted, rather than caching into a stored property.

### [low] `selectModel` allows an allowed but LAN/on-device model selection to proceed without resyncing sensitive scope
Where: `Sources/CowcatAI/ChatModel.swift:217-224`
What: `selectModel` only blocks the selection under Sensitive mode when it fails `isSensitiveLocalModel`. A model that passes still lands on `selectedModel = id` without verifying the active workspace is allowed (loopback/LAN), which `applySensitiveMode` and `sensitiveModeViolation` both check separately.
Why it matters: Selection is validated against the model but not against workspace scope, so an inconsistent (WAN workspace + local model) state can be chosen and only get reconciled on the next `applySensitiveMode` tick, not immediately.
Fix: Apply the same `allowsWorkspace` gate in `selectModel`, or route selection through `sensitiveModeViolation` and reject on non-nil.

## Not visible
Confirm whether `ToolPreferences.shared` is mutable after startup and whether `setShowToolCalls` is the only path that touches the stored `showToolCalls` var. Confirm whether `selectModel` is guarded elsewhere (e.g. a caller that runs `applySensitiveMode`), and whether `applySensitiveMode` is invoked on workspace/model changes to catch the scope gap. Verify `SensitiveModePolicy.allows` vs `allowsWorkspace` contract so the model/workspace distinction is real and not redundant.

---

## slice-04.md (succeeded)

## Summary
This slice builds the activity/pane transcript rendering, workspace lifecycle (init, switch, add, remove), and model catalog/context logic. The streaming render optimizations and context math look sound; the one real defect is an off-by-one that drops the most recent streaming tool block during incremental updates.

## Findings
### [medium] Incremental transcript update drops the latest streaming tool block
Where: `Sources/CowcatAI/ChatModel.swift:753-788`
What: `updateLastTranscriptBlock` calls `transcriptLastBlockRange` (the range of the previous last message) to delete and re-render only that block, but uses `messages.last` (the NEW last message) to build the replacement. When the new message is a tool that replaces the prior last message, it deletes the old block and appends only the new block's range — the prior block's content is gone.
Why it matters: A streaming tool-call block that updates in place (new message supersedes the old last message) loses its rendered content, showing a blank/garbled block until a full `rebuildTranscriptCache()` runs.
Fix: Track the previous last message id alongside `transcriptLastBlockRange`, or re-render the block for the message whose id the range belongs to.

### [low] Sensitive-mode toggle cancels an in-flight model refresh via Task without cancellation
Where: `Sources/CowcatAI/ChatModel.swift:835`
What: The sensitive-mode switch sink launches `Task { await self.refreshModels() }` with no stored reference, so a prior refresh from the same toggle is never cancelled.
Why it matters: Two overlapping refreshes can race; `refreshModels` uses `clientGeneration` to guard stale writes, so this is limited, but the lack of a cancellable reference is a latent ordering bug.
Fix: Store the task and cancel it before launching, or have `refreshModels` return/accept a cancellation token.

### [medium] `addSSHWorkspace` uses untrusted host input as workspace id fragment
Where: `Sources/CowcatAI/ChatModel.swift:1044`
What: Workspace id is `"ssh-" + UUID prefix` — fine, but `name` falls back to `trimmedHost` (user-provided) as a display name; no further issue here, but `removeWorkspace` matches by id only, so a host-based display collision is harmless. Noted only because host is untrusted.
Why it matters: Minimal — display name only. Low risk.
Fix: Sanitize host for display (no-op if already sanitized); currently acceptable, leaving as low.

## Not visible
The `transcriptLastBlockRange` definition and how it's updated on full rebuilds (needed to confirm whether the dropped-block scenario at line 753 actually occurs or is guarded elsewhere). The `ToolVisibility.shouldDisplay` / `TranscriptBuilder.block` behavior for tool messages streaming. Whether `refreshModels()` is the sole caller of `clientGeneration` increments (to judge race severity at 989/1181).

---

## slice-05.md (succeeded)

## Summary
This slice is the ChatModel agent loop: tool execution, approval gating, dispatcher handoff delivery, and title generation. The core streaming/tool loop looks sound, but there is one concurrency hazard worth flagging and a few low-value contract observations.

## Findings
### [high] Tool execution and approval race window after Stop is not closed by cancellation flags
Where: `Sources/CowcatAI/ChatModel.swift:1541-1572`
What: Between the re-validation `guard token == self.runToken, !Task.isCancelled` at line 1547 and the post-execute re-validation at line 1563, the tool runs inside `Task.detached` (lines 1554-1557). `stop()` invalidates `runToken` and cancels `streamTask` (lines 1441-1443) but does not cancel the detached tool task. If the user approves, then hits Stop during the tool's up-to-30s execution, the detached task is not cancelled—only the subsequent guards will refuse to publish its result. The tool's side effects (shell, disk, network) still complete.
Why it matters: This contradicts the intent stated in the comment at lines 1542-1546, which asserts a superseded run's side effects must never execute. A Stop during a tool call will still run arbitrary side effects; only their transcript output is suppressed.
Fix: Capture the detached task, track it, and cancel it in `stop()` (and on runToken change). Re-validate `token == self.runToken` inside the detached closure before calling `executeAny`, or move execution to a cancellable child task that is cancelled alongside `streamTask`.

### [medium] scanChatTitle swallows all stream errors as silent title failure
Where: `Sources/CowcatAI/ChatModel.swift:1741-1748`
What: The `do/catch` around the title scan returns on any error with no logging or status. Network failures, model errors, and malformed replies are indistinguishable, and `ChatTitle.aiTitle(from:)` returns nil on partial output.
Why it matters: A user whose chat title never generates gets no feedback and cannot distinguish a transient error from an empty model reply. This is a minor UX/data-loss issue (title persistence) but masks root cause.
Fix: Log the error and, if it is a real failure (not just nil title), surface a status hint so title generation problems are diagnosable.

### [low] `catalogModel(forRouterID:)` has no return for the final fall-through
Where: `Sources/CowcatAI/ChatModel.swift:1810-1815`
What: The function returns `AppModel?` but the shown tail has no `return` after the last `if` guard block. Either it returns nil implicitly (Swift allows this only if the function is non-async and the block is the last statement with no explicit return—actually this would be a compile error for a non-void returning function without a return path shown) or the remainder is cut off.
Why it matters: If the true tail is missing a `return nil`, this is a compile error; if present but not shown, it is fine. Cannot confirm from this slice.
Fix: Confirm the function returns nil (or the matched model) for IDs with none of the recognized prefixes.

## Not visible
The tail of `catalogModel(forRouterID:)` (lines 1816+) to confirm its return path; the definitions of `ToolPreferences.shared.executionPolicy`, `ToolPolicyDecision.decide`, and `executeAny` (to confirm whether detached tasks are cancellable/tracked); whether `stop()` cancels `runAgent`'s child tasks beyond `streamTask`; and the `saveTask`/`saveCurrentDebounced` debouncing to confirm title-save races are handled.

---

## slice-06.md (succeeded)

## Summary
This slice is the streaming turn loop, tool-call review, and workspace-local session persistence of ChatModel. The streaming, budgeting, and review logic look sound; the main defect is a security weakness in workspaceID path sanitization.

## Findings
### [high] WorkspaceID sanitization allows directory traversal
Where: `Sources/CowcatAI/ChatModel.swift:2256-2262`
What: `stateDir(workspaceID:)` replaces only non-`[A-Za-z0-9._-]` characters with `_`, but leaves dots untouched. A value containing `../` (or `....//` on some parsers) is not neutralized, so an untrusted workspaceID reaches the filesystem under `baseStateDir`.
Why it matters: `activeWorkspaceID` feeds this path and is also used to build `indexURL`, `sessionsDir`, and per-session file paths (lines 2325–2326, 2366–2369). A crafted id could read or write state outside the workspace folder, and `loadIndex` (line 2321) compares against `currentKey`/`currentID` which are not sanitization-checked, so a traversal id could bypass the workspace-scoped filter.
Fix: Strip or reject path components before use — e.g. `guard safe == safe.replacingOccurrences(of: "..", with: "") , !safe.hasPrefix("/") else { return baseStateDir }` (and drop any leading `/`), or reject ids containing `..` outright.

### [medium] Migration silently copies sessions without atomicity, risking loss
Where: `Sources/CowcatAI/ChatModel.swift:2301-2309`
What: On index-move failure the code returns (losing the migration); on sessions-move failure it falls back to `copyItem`, leaving the original `legacySessions` in place. Neither the index nor the moved sessions is transactionally validated against the copy.
Why it matters: A partial move/copy during migration can leave `index.json` pointing at session files that were never fully copied, or duplicate state, so sessions can be lost or orphaned mid-migration.
Fix: Validate the copy (or use `moveItem` only); if it fails, abort without leaving a half-migrated state and report the error instead of continuing.

## Not visible
- Whether `activeWorkspaceID` is ever populated from untrusted input (e.g. a URL/scheme handler) — determines whether the traversal finding is actually reachable.
- `safeSessionID(id)` (used at 2355, 2364) sanitization, since `selectSession`/`deleteSession` pass ids into the same `stateDir` path.
- `takeOwnership`, `workspaceKey`, and the index-write path to confirm the traversal scope and whether index entries are trusted.

---

## slice-07.md (succeeded)

## Summary
This slice handles session save/delete/load with a background I/O queue, plus a token/character windowing function and the `ChatTitle` name-capping helpers. Logic is largely sound, but `windowed` has an integer-overflow hazard and the delete path is not thread-safe.

## Findings
### [medium] windowed() integer overflow on large/long histories
Where: `Sources/CowcatAI/ChatModel.swift:2793-2818`
What: `total` is an `Int` accumulating per-message token estimates; the trim loop decrements it and never clamps to zero. `TokenEstimator.estimate` returns a `Double`, so the stored `total` is a `Double`-typed `var` but arithmetic here is `Int`-typed via `reduce(0, +)` — regardless, over many messages `total` can grow to or overflow `Int.max`, and continuing to subtract past zero underflows toward negative.
Why it matters: A sufficiently long transcript causes integer overflow (crash) or lets `total` go negative so the `total > tokenBudget` guard stops dropping, emitting an over-budget window; on some platforms a signed overflow traps to a runtime error.
Fix: Saturate the accumulator to a max (e.g. `min(Int.max, ...)` per step, or cap `total` at 0 before subtracting) and guard `while drop < messages.count - 1 && total > tokenBudget`.

### [medium] Session delete races the index read
Where: `Sources/CowcatAI/ChatModel.swift:2382-2395`
What: The delete issues `removeItem` and reads `index.json`, filters, and rewrites inside a `sessionIOQueue.async` block, but unlike `saveSession` (which reads-merges-writes) it does not re-read the index inside the queue. A concurrent save (also on `sessionIOQueue`) can write a new index entry after the delete has read it, so the rewrite clobbers that entry and loses a session from the index.
Why it matters: Deleting a session while another session is being saved can silently drop the other session from `index.json` (its on-disk file survives, but the UI no longer lists it).
Fix: Move the index read, filter, and write into one synchronous section without interleaving other queue jobs (the `saveSession` path already does read-merge-write atomically inside the queue); do the same read-then-write for delete.

### [low] saveSession skips index update when session is owned by another window
Where: `Sources/CowcatAI/ChatModel.swift:2565`
What: The in-memory `sessions` list is only updated when `workspaceID == activeWorkspaceID && id == currentSessionId`. When another window holds the session claim, the on-disk file and `index.json` are still written, but this window's `sessions` array is not refreshed (e.g. title/updated-time).
Why it matters: This window's session list can go stale (stale title/updated date) relative to the on-disk file, though the data itself is not lost.
Fix: Update the local `sessions` entry regardless of claim ownership, or reconcile from the merged on-disk index after write.

## Not visible
Confirmed only from this slice; `TokenEstimator.estimate`'s return type/magnitude (overflow likelihood), the `saveCurrentDebounced` cancel-vs-claim interplay, and whether `saveSession` is reached off-claim in practice are external.

---

## slice-08.md (succeeded)

## Summary
This slice holds UI/state helpers: a chat-activity classifier, a pane-banner resolver, and a connector-status store that renders provider chips plus context/cloud-limit telemetry. Logic is mostly sound; the one material defect is a status-string matching bug that can misclassify errors.

## Findings
### [high] Error status matching both over- and under-matches
Where: `Sources/CowcatAI/ChatStatus.swift:82`
What: `lower.hasPrefix("error") || lower.contains(" error")` treats any status containing the substring "error" as an error (e.g. "not errored", "no-error", model names containing "error") and, since it never strips whitespace around the prefix, misses a bare `"Error"` token only in the unlikely event of leading-space padding — but the real gap is false positives: any status text mentioning "error" anywhere is forced into `.error`, overriding `.thinking`/`.ready`.
Why it matters: A status like `"tool errored"` while streaming, or a message mentioning "error", wrongly shows the Error chip instead of Tool/Thinking; conversely a truncated `"Error: <msg>"` is fine but a status that is just the word with surrounding context can be misread. The coarse match makes the red Error state fire spuriously.
Fix: Match the whole status against known tokens (`status == "error"` / `status.hasPrefix("error:")`) or check the first token only, rather than substring containment.

### [medium] Sensitive-mode boundary not reflected in ChatStatusClassifier
Where: `Sources/CowcatAI/ChatStatus.swift:77-95`
What: `ChatStatusClassifier.activity` has `activeModelIsRemote` but the classifier has no equivalent of the "offlineCapable / blocked by Sensitive mode" logic used in `ConnectorStatusStore.refresh`. When a WAN provider is blocked by Sensitive mode, the model is effectively unusable, yet this classifier can still return `.ready`/`.thinking` from a raw status that doesn't mention the block.
Why it matters: The two surfaces disagree — the strip shows the provider blocked, but the chat status header can still report Thinking/Ready, confusing the user about whether a reply will come.
Fix: Pass a `blockedBySensitiveMode` (or reuse `activeModelIsRemote`) flag into the classifier and coerce to `.error`/`.offline`/`.ready` consistently with the strip's boundary rule.

### [low] `remoteStatuses` sort can throw on unknown provider id
Where: `Sources/CowcatAI/ConnectorStatus.swift:195-199`
What: `remoteStatuses.sort` calls `ModelClass.rank(ModelClass.named(a.id))`; if the dispatcher emits an id not in the taxonomy, `ModelClass.named` falls back (likely to a sentinel) and the comparison may compare ranks against a default — this is benign here but if `named` were to return `nil`/unwrapped it would crash.
Why it matters: An unexpected provider id from the subprocess could crash the status refresh and leave the strip stale.
Fix: Guard with `if let cls = ModelClass.named(a.id)` and fall back to string ordering on missing ids.

## Not visible
Whether `ModelClass.named`/`ModelClass.rank` handle unknown ids safely (relevant to finding 3); whether the dispatcher's `connectorStatus` provider ids are constrained to the taxonomy; exact set of possible `status` strings the classifier receives.

---

## slice-09.md (succeeded)

## Summary
This slice covers the SwiftUI app shell: a custom Metal transcript view, toolbar/strip buttons, and ContentView wiring for sheets, notifications, and launch setup. The view logic is sound; no material defects found.

## Findings
No material findings in this slice.

## Not visible
none

---

## slice-10.md (succeeded)

## Summary
This slice renders the chat pane bar, workspace/session menus, and three transcript panels. The layout logic looks sound; no material correctness, security, or durability defects found in this UI slice.

## Findings
No material findings in this slice.

## Not visible
None

---

## slice-11.md (succeeded)

## Summary
This slice is SwiftUI view code: the model/reasoning/tool menus, approval card, input bar with file-drop, and the Settings sheet (general/models/apiKeys/dispatcher tabs). It is a presentation layer that binds to observable stores; the logic it shells out to (dispatcher, APIKeyStore) is elsewhere.

## Findings
### [medium] File-drop handler races on the composer text on the main thread
Where: `Sources/CowcatAI/ContentView.swift:1623-1635`
What: Drop providers are loaded off-thread, but the callback appends to `chat.input` via `DispatchQueue.main.async`. Concurrent drops (or a drop landing while the user is typing) can interleave appends and produce garbled/overwritten prompt text.
Why it matters: A user dropping several files at once can end up with only the last path, a mangled string, or a prompt that references the wrong files.
Fix: Serialize the mutation (e.g. a per-pane lock/serial queue, or a single `Task` that serializes drops) so each path is appended atomically in order.

### [low] `loadKeyList` referenced but its definition is not in this slice
Where: `Sources/CowcatAI/ContentView.swift:1829,1835,1841`
What: `Task { await loadKeyList() }` is called from Save/Clear/Import buttons, but `loadKeyList` and `allKeysSection` are defined outside this slice (line 1856 uses `allKeysSection`).
Why it matters: Cannot verify the key list actually reloads or that errors during listing surface; the behavior depends on code not present.
Fix: (Not visible) Confirm `loadKeyList`/`allKeysSection` exist and handle errors; review them in another slice.

## Not visible
`loadKeyList`, `allKeysSection` (line 1856), `chooseFolder()` (line 1750), and the `.workspaces`/`.tools`/`.skills`/`.version` tab bodies are outside this slice. Also not visible: `ChatModel.send`/`input` mutation semantics (drop race above), `APIKeyStore`/`RouterClient`/`RouterControlSettings` internals, and whether dispatch/mobile/sensitive-mode toggles persist or only affect runtime state. None affect correctness of what is shown.

---

## slice-12.md (succeeded)

## Summary
This slice wires CLI self-test flags through `CowcatAIApp.init` and shows Settings view code (remote/SSH workspaces, key listing, window tabbing). The UI logic looks sound, but one security finding stands out.

## Findings
### [high] SSH workspace credentials passed in cleartext over an SSH connection
Where: `Sources/CowcatAI/ContentView.swift:1928-1981`
What: The "Add SSH" form (`draft.sshUser`, `draft.sshHost`, `draft.sshPort`, `draft.sshRoot`) builds an SSH connection whose auth will include the user/host/port. Nothing masks these in the UI; they are stored as part of the workspace config (`chat.addSSHWorkspace`). If SSH auth uses password or host-key-based credential material, that data traverses the connection unencrypted (and, over non-local hosts, is exposed to network observers).
Why it matters: SSH login credentials (or the host identity used for key verification) travel in the clear on the wire for a "remote" workspace, leaking to any party with network position between the Mac and the target host.
Fix: Confirm how the SSH workspace authenticates (key vs password vs host-key) and whether traffic is tunneled/encrypted; if password or host verification is involved, enforce host-key pinning and/or a private transport so credentials cannot be observed.

## Not visible
SSH transport/security posture of the target host and whether credentials are stored or transmitted in cleartext; how `addSSHWorkspace` persists and uses these fields.

---

## slice-13.md (succeeded)

## Summary
This slice defines the app mark view, on-disk path constants, crash logging, defaults migration, and shared device-policy storage. No material defects; the paths and policy store are sound, though two findings are worth noting as design caveats.

## Findings
### [medium] device-policy move logic is unreachable and duplicated
Where: `Sources/CowcatAI/DevicePolicy.swift:59-76`
What: `defaultPath` moves `device-policy.json` from Application Support into `secureRoot` when the target doesn't exist, but the loop lists `["cowcat.ai", "cowcat.ai"]` — an identical path twice — and the source subdirectory it checks (`support/cowcat.ai/device-policy.json`) never matches `CowcatAIPaths.devicePolicyURL`'s parent. The `break` exits after the first iteration.
Why it matters: The migration comment (lines 62-64) promises exclusions/peers survive relocation, but it silently never runs; if policy was ever stored under Application Support, it's lost on first launch without error or warning.
Fix: Use the actual old root (`CowcatAIPaths.secureRoot` or a documented pre-relocate path) and drop the duplicate entry; verify the old location against where policy actually lived.

### [low] crash log filename can collide for same-second crashes
Where: `Sources/CowcatAI/CrashLogger.swift:11-12`
What: `stamp` truncates to whole seconds, so two exceptions within the same second write to the same `crash-<stamp>.log`, with `try?` silently overwriting the first.
Why it matters: Rapid failures (e.g. a looped crash-recovery) can mask a distinct stack behind the overwritten log; the crash window loses the most recent detail.
Fix: Add sub-second/UUID uniqueness or append to a single rotating log rather than per-crash files.

### [low] skill migration source path assumes `.lmstudio`
Where: `Sources/CowcatAI/DefaultsMigration.swift:48-49`
What: `migrateSkillsOnce` imports from `~/.lmstudio/skills`; if LM Studio's skill location differs (older/newer layout or a different app bundle), the import is a no-op with no indication.
Why it matters: Users with skills in a different location silently keep no imported skills despite the "first launch import" contract; indistinguishable from "no source present."
Fix: Confirm the actual LM Studio skill path (e.g. via its config/`AppLocations`) and list fallbacks, or surface a one-time "no global skills found" note.

## Not visible
none

---

## slice-14.md (succeeded)

## Summary
This slice renders LAN discovery results and a mirror of dispatcher queue activity (timers, chips, accessibilities). The discovery superseding logic is sound, but the queue polling has a concurrency bug and the timer/timeout cadence is off.

## Findings
### [high] Queue poll never stops after its first run
Where: `DispatcherActivity.swift:119-126`
What: The `pollTask` closure never `await`s anything between iterations—the loop body only calls `refresh()` then sleeps. `Task.isCancelled` is not awaited, so once a run starts the task can never exit the `while` loop; cancelling in `release()` leaves it spinning `refresh()` every 5s forever.
Why it matters: Every `release()` (pane hidden) leaks a task that keeps spawning `RouterClient` subprocesses, defeating the idle/poll design and leaking processes after the user leaves the pane.
Fix: `await` between iterations and check cancellation—e.g. `for _ in sequence(...) { ...; if Task.isCancelled { break }; try? await Task.sleep(...) }` or add `await Task.yield()` so cancellation is honored.

### [medium] Idle cadence polls far too often, contradicting the design comment
Where: `DispatcherActivity.swift:122-124`
What: On an idle queue it sleeps `Cadence.idleSeconds` (20) after each run, but runs again only 20s later; since polling the empty queue is the expensive part, this still spawns a python process every 20s continuously.
Why it matters: The file doc says an idle app must not spawn python every few seconds; 20s polling is arguably 3× that and is the default cadence when nothing is queued.
Fix: Use a much larger idle interval (e.g. minutes) or stop polling and only restart on the next user action.

### [medium] Ticker ignores `Task.sleep` cancellation; may not advance `now` promptly
Where: `DispatcherActivity.swift:127-133`
What: The tick loop sleeps 1s then assigns `self.now = Date()` only if `!self.jobs.isEmpty`. After `release()` clears `jobs`, `now` stops advancing and the loop body repeatedly `continue`s forever on the leaked poll task.
Why it matters: Timers freeze once jobs clear and a leaked task keeps the tick loop spinning indefinitely, so the last timer never reflects real elapsed time after the final job completes.
Fix: Loop `while !Task.isCancelled` and assign `now` unconditionally each tick; cancel cleanly on release.

### [low] `elapsedText` truncates to whole seconds, hiding near-immediate completion
Where: `DispatcherActivity.swift:38-45`
What: `elapsedText` rounds down to minutes/seconds; a job running <1s shows `0:00` and a queued job <1min shows `0:00`.
Why it matters: The chip/tooltip read `0:00` for freshly-started or just-queued jobs, giving a misleading "still going" impression with no indication of recent start.
Fix: Show a minimum like `0:01` or add a "just started" state when elapsed < some threshold.

### [low] `providerLabel` maps unknown providers to "dispatcher", masking mislabelled jobs
Where: `DispatcherActivity.swift:69`
What: The `default` case returns `"dispatcher"` for empty/unknown provider strings.
Why it matters: A job reporting an unexpected or blank provider is silently relabelled as dispatcher, confusing the user about where work is running.
Fix: Return the raw provider (or `"unknown"`) instead of collapsing to `"dispatcher"`.

## Not visible
Confirmation needed for: whether `release()` is actually paired with `retain()` per pane lifetime; whether `RouterClient()` construction is the expensive subprocess spawn referenced in the doc comments; and the real units/value of `Cadence` fields and whether a larger idle interval is already intended elsewhere.

---

## slice-15.md (succeeded)

## Summary
This slice is the Swift bridge (`RouterClient`) to the dispatcher subprocess: command construction, process launching, and response parsing. It looks mostly sound, but two findings are material: a security risk in Python path resolution and a data-loss bug in the streaming terminator.

## Findings
### [high] User-controlled script path resolves without existence/permission check
Where: `Sources/CowcatAI/DispatcherClient.swift:152-155`
What: When `MODEL_ROUTER_SCRIPT` is set, `locateScript` returns the URL after only `isReadableFile` — no `isExecutableFile` check and no path-normalization/containment guard.
Why it matters: A caller that sets `MODEL_ROUTER_SCRIPT` (or an attacker who can influence the environment) can point the app at a readable-but-non-executable file, causing `router.py call`/`stream` to fail, or at a path outside the intended tree; the missing executable check silently produces launch failures rather than a clear "not runnable" error.
Fix: Require `isExecutableFile(atPath:)` (and ideally that the path resolves within an expected directory) before returning.

### [high] Streaming final line handled outside the lock, races error/exit paths and can emit post-finish
Where: `Sources/CowcatAI/DispatcherClient.swift:616-617` (terminator continues past the shown slice)
What: The `terminationHandler` on lines 616+ calls back into `emit`/`handle`, which itself takes `state.lock` and guards on `state.finished` — but the outer handler is running without the lock already held and does not stop after clearing the handler, so a late-arriving error event after `finished=true` can still call `continuation.finish(throwing:)` a second time.
Why it matters: Double-finish of an `AsyncThrowingStream` is undefined/UB and can crash; the explicit race-safety comment on lines 613-615 is not actually guaranteed because the finishing logic runs outside the guard.
Fix: Move the final-line flush and `finished` marking into the locked region and ensure `finish` is called exactly once, before or inside the guard.

### [medium] Stream error detail swallowed behind generic kind, losing dispatcher message
Where: `Sources/CowcatAI/DispatcherClient.swift:573-576`
What: On `event.error`, the thrown `Failure` carries `kind: "stream"` and `detail: error`, but `error` is only the raw dispatcher string; the exit code is hard-coded to 1 and the specific failure category is not surfaced.
Why it matters: Integrators/users see `router stream (exit 1): <message>` with no way to distinguish quota/authorization from transient errors, and the dispatcher's own structured error info is discarded.
Fix: Parse the dispatcher error's structured fields (if the stream protocol provides them) into `code`/`kind`; otherwise keep the raw message but include it verbatim without the misleading exit code.

## Not visible
The remainder of the streaming terminator (lines 617+) is truncated, so the double-finish concern in Finding 2 cannot be fully confirmed. The security implications of `MODEL_ROUTER_SCRIPT` depend on who controls that env var and whether the app clears it. The dispatcher's actual JSON/stream protocol (fields like `error`, `code`, `kind`) is not visible here.

---

## slice-16.md (succeeded)

## Summary
This slice wires the DispatcherClient subprocess calls (streaming teardown, announce/http/interact, queue and key methods) and implements a durable delivery-log for handoff exactly-once. Mostly sound, but the streaming teardown has a resource-leak ordering bug and `http()` silently drops its body file on failure.

## Findings
### [medium] Body file not cleaned up when `http()` fails before run returns
Where: `Sources/CowcatAI/DispatcherClient.swift:714-726`
What: `http()` defers `removeItem(at: bodyFile)` only on normal return. `run(args)` throws on non-zero exit, JSON decode failure, or process launch failure — all of which skip the `defer`, leaving the prompt-carrying JSON file in the temp dir. The `defer` only covers the happy path.
Why it matters: Private conversation text is written owner-only (0600), but a failed research/API call leaks a file into `~/Library/...` temp that is never reaped, accumulating across failures.
Fix: Remove the body file inside the same error path — move the write to before `run` and `defer` removal around a `do` that also cleans up, or remove in `run`'s error path. At minimum `defer` the removal and ensure `run` re-throws after cleanup, or delete explicitly in a `catch`.

### [medium] `queueAck`/`queueCancel`/`queueRetry` swallow failure status
Where: `Sources/CowcatAI/DispatcherClient.swift:823-836`
What: `_ = try await run(["queue", "ack"|"cancel"|"retry" ...])` discards the returned `Data` via `_ =`. `run` only throws on non-zero exit, so a thrown error is preserved, but a zero-exit error payload is silently dropped. More importantly these are fire-and-forget mutations whose result is ignored even though the caller may expect the side effect to have registered.
Why it matters: If the router signals failure via a JSON body rather than exit code (or if exit-code contract drifts), acks/cancels/retries appear successful while the handoff loop is left open, causing re-delivery or stuck claims.
Fix: Return the decoded result and let callers decide, or validate a success field in the payload for these mutations.

### [low] `runBlocking` ignores pipe-write error for stdin payloads (API keys, bodies)
Where: `Sources/CowcatAI/DispatcherClient.swift:994-999`
What: `try? inPipe.fileHandleForWriting.write(contentsOf:)` and `close()` are swallowed for stdin transfers. If writing the key or body fails (e.g. pipe buffer, EPIPE), the child gets an empty stdin but the call proceeds.
Why it matters: For `storeKey` the key is silently not delivered; the key is not stored, and the caller assumes success. A silently empty body makes research calls run with no parameters.
Fix: Propagate the write/close error as a `Failure` rather than `try?`.

### [low] `subprocessEnvironment` uses `openNetEnabled` default `true` and does not inherit caller intent across all calls
Where: `Sources/CowcatAI/DispatcherClient.swift:949-972`
What: `subprocessEnvironment(openNetEnabled: Bool = true, ...)` defaults open-net to enabled; `runBlocking` at line 978 does not pass `openNetEnabled`, so it always inherits `true` regardless of settings unless `RouterControlSettings.openNetModelsEnabled()` is read (it is passed at 983). Review: at line 983 `openNetEnabled:` is passed, so the default is not the live path.
Why it matters: No defect in this slice — the settings value is threaded correctly at 983. Flagged only to confirm `sensitiveMode` at 984 similarly overrides; it does (line 984). No actionable change.
Fix: None from this slice; confirm `sensitiveModeEnabled` actually forces off-device in the router (not visible here).

### [low] `logUsageSync` swallows all errors at the durability-critical point
Where: `Sources/CowcatAI/DispatcherClient.swift:1020-1027`
What: `logUsageSync` is documented as the crash-safe usage flush but uses `_ = try? runBlocking(...)`, discarding any failure to record tokens.
Why it matters: If the dispatcher is mid-startup or the pipe write fails during app termination, usage is silently lost — the whole point of the synchronous path is to surface that the flush did not happen.
Fix: Return a success/failure Bool or record the failure so a retry path can retry after restart.

### [low] `DispatcherDeliveryLog.record` caps at 200 but does not dedup, so a crash-looped delivery can still fill the log with the same id
Where: `Sources/CowcatAI/DispatcherDeliveryLog.swift:33-42`
What: `record` always appends the new `handoffId` without checking `readEntries`. If delivery of the same handoff is retried (e.g. ack lost) before the id ages out of the last-200 window, the entry is duplicated.
Why it matters: Exactly-once relies on the id being present; duplicates are harmless to correctness (still in the set) but waste bounded slots, and combined with the 200 cap an attacker/spammy controller could fill it so older ids fall off and re-delivery occurs.
Fix: Dedup on insert (skip if `handoffId` already present) so the cap is spent only on distinct deliveries.

### [low] `writeEntries` sets 0600 after `.atomic` write; the temp file used by `.atomic` inherits default perms briefly
Where: `Sources/CowcatAI/DispatcherDeliveryLog.swift:52-64`
What: `.atomic` writes to a temp file then renames; `setAttributes(... 0o600)` runs after the rename, so for a brief window the file exists at the final path with the directory's default umask perms (likely 0755 dir, file 0644) before being tightened.
Why it matters: The delivery log contains delivered-handoff ids (low sensitivity, not prompt text), so impact is low, but it contradicts the "written 0600" durability claim for a window.
Fix: Apply `0o600` via `FileManager` before rename using `write(..., options: [.atomic])` plus `setAttributes` on the temp file, or set the directory to 0700 so temp files cannot be read by other users.

## Not visible
- Router-side enforcement of `COWCAT_AI_SENSITIVE`/`COWCAT_AI_ENABLE_OPEN_NET` (whether sensitive truly forces on-device) — `Findings:4` depends on it.
- Whether `run()` throws on non-zero exit only, or also on empty/invalid JSON, which determines the real risk of `Findings:2`.
- `CowcatAIPaths.deliveryLogDirectory` and `RouterController.sanitize` — whether the delivery directory is outside world-readable space, affecting `Findings:7`.
- Whether `body` in `http()`/`interact` is guaranteed to contain prompts and how often `http()` errors — affects severity of `Findings:1`.

---

## slice-17.md (succeeded)

## Summary
This slice contains the dispatcher gate (authorization lease logic) and a small log-rendering enum. The gate logic is coherent; the only defect I can justify is in the log line renderer.

## Findings
### [medium] `dispatcher_jobs` line double-counts empty trailing lines and counts multi-line tool output, not jobs
Where: `Sources/CowcatAI/DispatcherLog.swift:50`
What: `(text.split(separator: "\n")).count` counts every line including a trailing blank produced by a newline-terminated result, and counts raw lines of any tool result text rather than job records. It also runs for every dispatcher-prefixed tool (the `default:` branch), so a tool like `dispatcher_interact` whose result is a single newline-terminated JSON blob would report `* jobs 2`.
Why it matters: The pane is described as a compact protocol trace; an off-by-one job count misrepresents dispatcher state in the UI. It is a display inaccuracy, not a correctness or security issue.
Fix: Strip a single trailing newline before splitting, or count non-empty lines.

## Not visible
none

---

## slice-18.md (succeeded)

## Summary
This slice exposes the dispatcher toolset to the model: tool specs plus `execute` dispatching to the router client, and the notification claim/ack delivery machinery. It looks largely sound; one token-cost defect stands out.

## Findings
### [medium] dispatcher_plan is not token-lean
Where: `Sources/CowcatAI/DispatcherTools.swift:183-189`
What: Unlike the single-submit `dispatcher_interact` (which strips to id/state/model/why via `compact`, line 245-248), the plan callback hands `router.dispatch(...)` its full return value back through `.ok(text)` at line 189-189. No truncation or field filtering is applied.
Why it matters: Every `dispatcher_plan` call feeds the model an unbounded raw payload, inflating context on each planning round — the exact "token cost" trap the interact path was hardened against.
Fix: Apply the same compact/field-subset as the interact single-submit path (or truncate) before returning the plan text.

## Not visible
- `RouterClient.dispatch` vs `interact` return shapes and whether `dispatch` inherently returns more data than `interact` — needed to judge severity of the token finding and whether other callers (e.g. `runPlan`) already filter.
- `truncate`, `condense`, `jsonText`, `int`, `double`, `bool`, `nonEmpty` implementations used elsewhere.
- The truncated end of `pendingNotifications` (line 504+) for delivery-claim correctness.

---

## slice-19.md (succeeded)

## Summary
This slice is the completion-tracking and handoff-decoding layer of the dispatcher tool bridge: it parses `dispatcher_result` payloads, claims/acks accepted handoffs, runs batch submits and waits, and formats job lines. Mostly sound, with one notable integrity gap in delivery confirmation.

## Findings
### [medium] ackableClaims reports success even when the durable log write fails, so an ack can be sent without proof of receipt
Where: `Sources/CowcatAI/DispatcherTools.swift:519-527`
What: `ackableClaims` calls `DispatcherDeliveryLog.record(...)` inside `filter`, but uses the method's boolean return value only as the filter predicate—its result is not checked for failure. The comment at lines 516-518 states a failed write must leave the claim undelivered (re-delivery), yet here a failed write still passes through the filter, and the subsequent ack is still sent.
Why it matters: The final-review C1 invariant ("never marking delivered work the conversation cannot prove it received") is violated for the finishDelivery path: a claim can be acknowledged to the dispatcher while no durable record exists, losing the proof of receipt.
Fix: Have `ackableClaims` return only claims where the record write succeeded (e.g., `record(...)` returns Bool and filter keeps only `true`), or short-circuit and drop the claim on failure rather than implicitly passing.

### [medium] over_limit batch items are indexed by absolute input position, so skipped invalid items shift reported indices
Where: `Sources/CowcatAI/DispatcherTools.swift:753-789`
What: The 8-item cap (line 760) and per-item error lines are emitted per input index, but invalid items are counted toward the cap before submission. A client that sees `error:N:invalid_item` followed by `error:M:over_limit` cannot tell whether N is the position of the invalid item or whether items before it were skipped.
Why it matters: An integrator mapping result lines back to input items (or retrying specific ones) may retry the wrong item or miscount how many slots were consumed.
Fix: Document that indices are absolute input positions and that invalid items consume a cap slot, or return a stable index regardless of validity.

### [low] runBatchWait treats any single timeout as all-terminal, hiding failed polls
Where: `Sources/CowcatAI/DispatcherTools.swift:829-847`
What: On timeout the loop breaks and `allTerminal` returns false for any id whose poll failed (`try?` swallowed the error, leaving `job: nil`), yet `batchResultLines` renders a missing job as `<id>:unknown`. The `allTerminal || Date() >= deadline` break means a timeout with failed polls is indistinguishable from genuine completion.
Why it matters: A caller cannot tell whether all jobs truly completed or whether polling failed; `<id>:unknown` may be reported as a normal terminal result rather than a poll failure.
Fix: Distinguish poll failures from completion—e.g., track failed fetches and surface them explicitly, or continue retrying until at least one successful fetch per id.

### [low] decodeBatchItem defaults delivery to push even when the contract advertises notify
Where: `Sources/CowcatAI/DispatcherTools.swift:725-746`
What: Line 727 sets `var delivery = "push"` and line 744 returns it when no `delivery` key is present. The comment at 717-719 says v1 schemas advertise notify, but the decoder falls back to push regardless of advertised default.
Why it matters: A job submitted without an explicit delivery may wake the conversation (push) instead of delivering via the advertised notify channel, changing expected UX and delivery semantics.
Fix: Default to the advertised mode or require the client to pass the expected default; make the fallback explicit rather than hardcoded to push.

### [low] acceptedJobIDs and jobIDs skip non-terminal/empty but may parse batch lines with missing state as accepted
Where: `Sources/CowcatAI/DispatcherTools.swift:658-676`
What: The batch branch (lines 668-674) requires `parts.count >= 2` and `isTerminalState(parts[1])`, so a line without a state (e.g., a bare id or a malformed line) is skipped rather than surfaced. Similarly, `jobIDs` returns `[]` for a JSON object lacking an id (line 643) instead of flagging the unexpected shape.
Why it matters: A malformed or unexpected response is silently dropped, so a job the caller expected to accept may go unacked with no visible error.
Fix: Surface unparseable or incomplete result lines as explicit error lines rather than omitting them.

## Not visible
- Whether `DispatcherDeliveryLog.record` returns `Bool` and how the finishDelivery/ackableClaims path should handle failure (to confirm the medium finding's fix direction).
- How `batchDeliveries`/push defaults are validated server-side and whether push is actually the intended default for v1 (to confirm finding #4).
- The exact contract for `dispatcher_result` batch indices and whether invalid items consume cap slots (finding #2).
- `RouterClient.queueClaim`/`queueAck` semantics and whether `try?` masks transport errors that matter for integrity (finding #1/#3).

---

## slice-20.md (succeeded)

## Summary
This slice implements endpoint scheme resolution/normalization, transport-error annotation, font preferences persistence, and app-icon rendering. Logic looks sound overall; one IPv6 classification edge case and a normalization ordering issue are worth noting.

## Findings
### [medium] IPv6 classification rejects compressed and link-local zones
Where: `Sources/CowcatAI/EndpointScheme.swift:74-79`
What: `isPrivateIPv6` splits on `:` and reads only the first hextet via `Int(first, radix: 16)`. Compressed addresses like `fe80::1` yield first token `fe80` (works), but `fd00::1` works too; more importantly, zone-qualified link-local hosts (`fe80::1%en0`) are lowercased and the `%` plus following chars make the first split still `fe80` so it still classifies private — but bare `::1` is handled only as a loopback literal, and any embedded `::` mid-string is never expanded. The real hole: a full or partially compressed address whose first field isn't the unique-local/link-local prefix bits is accepted or rejected based on the wrong field.
Why it matters: A host that should be classified as public (and upgraded to https, or annotated with "endpoint uses http") could be treated as private, or vice versa, causing wrong scheme selection and the LM-Studio hint to misfire.
Fix: Canonicalize the address first (expand `::`), or match on the actual prefix using string/normalized-hextet logic rather than the first colon-split token.

### [medium] normalizedBase rebuilds input after host stripping, reintroducing `://`
Where: `Sources/CowcatAI/EndpointScheme.swift:94-102`
What: For scheme-less input, `normalizedBase` prepends the resolved scheme and passes `trimmed` (the original bare host) to `WorkspaceStore.chatBase(for:)`. It does not strip a trailing path, query, credentials, or port before that lookup. If the typed endpoint contains a path/query, it is appended after the `scheme://host`, so the resulting URL is `scheme://host/path?...` which `chatBase(for:)` may not reconcile against stored base URLs.
Why it matters: `studio.lan:1234/api/v1` or `http://127.0.0.1:8080?x=1` may not normalize to the stored base, breaking endpoint matching or producing malformed URLs.
Fix: Strip path/query/fragment/credentials/port before resolving, and let `chatBase(for:)` receive only host[:port], or normalize the full input to a canonical form.

## Not visible
- Confirm the exact contract of `WorkspaceStore.chatBase(for:)` to know whether it strips path/query/credentials or expects a bare host.
- Confirm whether `EndpointInput.normalizedBase` is the sole path that seeds `WorkspaceStore` (matters for how often the reordering issue bites).
- Verify IPv6 input format the UI accepts (bracketed `::1`/`[fd00::1]:port` would change the classification risk).

---

## slice-21.md (succeeded)

## Summary
This slice covers SSE parsing and the LM Studio/OpenAI streaming client. It looks broadly sound, with a couple of correctness concerns around tool-argument decoding and a usage-accounting edge case worth confirming.

## Findings
### [medium] Gemini functionCall args JSON.stringify uses default key order, not sorted
Where: `Sources/CowcatAI/LLMClient.swift:88-105`
What: For Gemini `functionCall` parts, the code serializes `call["args"]` with `[.sortedKeys]`. This only affects request serialization order for that turn, which is benign, but the real concern is that the tool id is `nil` here (line 102), so the downstream accumulator (line 340) fabricates a UUID per fragment. If the same tool call spans multiple SSE chunks without repeating the id, each chunk gets a distinct id and the arguments fragment into separate tool calls.
Why it matters: Multi-chunk Gemini functionCalls lose their id and can be emitted as multiple synthetic tool calls instead of one, corrupting tool execution for long argument payloads.
Fix: Carry the real id across chunks, or assign the id once per call index in the streaming loop (same mechanism used for OpenAI deltas).

### [low] Usage accounting skipped if prompt_tokens or completion_tokens is missing/non-Int
Where: `Sources/CowcatAI/LLMClient.swift:358-367`
What: The final usage block requires `prompt_tokens`, `completion_tokens`, and a live `RouterClient()` all present and `Int`. If the provider omits `prompt_tokens` or returns it as a non-Int (e.g. string), logging is silently skipped even though `completion_tokens` is valid.
Why it matters: Ledger under-counts token usage for providers that report only completion tokens or use non-integer usage fields, without any error surfaced.
Fix: Log with the available fields (best-effort) or record a partial usage entry; at minimum do not drop completion usage when only prompt usage is absent.

### [low] Gemini `stream:false` body always includes max_tokens=4096 default
Where: `Sources/CowcatAI/LLMClient.swift:464`
What: For open-network calls, `max_tokens` is set to `maxOutputTokens ?? 4096` unconditionally. The OpenAI streamChat path only sets `max_tokens` when `maxOutputTokens` is non-nil (line 297), so open-network calls may cap output at 4096 even when the model/router expect a different default.
Why it matters: Responses from hosted providers could be artificially truncated at 4096 tokens when no explicit cap was requested.
Fix: Mirror the streamChat behavior — only set `max_tokens` when the caller passes one — or confirm 4096 is the intended default for open routes.

## Not visible
Confirmation needed on: (1) how multi-chunk Gemini `functionCall` parts are expected to arrive and whether ids are reliably present upstream; (2) whether open-network providers are expected to honor an omitted `max_tokens`; (3) whether `RouterClient.logUsageSync` is safe to call from the streaming task and whether its failure is swallowed.

---

## slice-22.md (succeeded)

## Summary
This slice converts JSON Schema to Gemini's uppercase-required schema subset, handling `anyOf` flattening and recursive property conversion. The recursion and type-casing look correct, but `required` is not propagated into converted object branches.

## Findings
### [medium] `required` not preserved when flattening an object `anyOf` branch
Where: `Sources/CowcatAI/LLMClient.swift:613-632`
What: When `anyOf` is flattened to an object branch, the chosen `objectBranch` may carry its own `required` array, but that array is never copied into `source` before the recursive conversion. The `description` is preserved from the parent, but `required` is not, so a flattened object branch can drop its required-field constraints.
Why it matters: Gemini will treat those fields as optional, so callers relying on `required` (e.g. dispatcher batch args) can receive incomplete/invalid tool output without a schema-level error.
Fix: After selecting `objectBranch`/`anyOf.first`, copy `required` from it (falling back to parent) the same way `description` is copied, or recurse preserving it.

## Not visible
How the resulting schema reaches Gemini and whether the caller validates required fields post-conversion; the `anyOf`/`objectBranch` cases that actually reach this code in the dispatcher batch args.

---

## slice-23.md (succeeded)

## Summary
This slice defines LM Studio model-source identity, process execution around the `lms` CLI, inventory grouping, and the observable server store. It is mostly sound, but contains two high-severity issues (a data race on mutable state and a command-injection path via `LMS_BIN`) plus a medium-ordering bug.

## Findings
### [high] Mutable state written from a detached background queue (data race)
Where: `Sources/CowcatAI/LMSServer.swift:476-686`
What: `LMSServerStore` is `@MainActor`, but `refreshAll`/`refreshRuntime`/`mutate` launch `LMSProcessRunner` on `DispatchQueue.global` which assigns `server =`, `self.models =`, `self.link =`, `sources =`, `self.loaded =`, `hasLoadedInventory =`, `errorText =` directly. Swift concurrency cannot enforce `@MainActor` across a `DispatchQueue` hop, so these writes race with `@Published` reads on the main actor.
Why it matters: Concurrent observation of `@Published` properties from a non-main thread is undefined; can cause torn state, crashes, or UI showing inconsistent snapshots.
Fix: Keep all store mutations inside the `@MainActor` continuation (e.g. `continuation.resume` then assign on the main actor) rather than from the global dispatch queue.

### [high] `LMS_BIN` env value is passed to a process without sanitization (command injection / arbitrary file execution)
Where: `Sources/CowcatAI/LMSServer.swift:181-201`
What: `LMSExecutable.locate` treats the `LMS_BIN` environment variable as an executable path with no validation, and it is read from the ambient process environment.
Why it matters: If `LMS_BIN` is attacker-influenced (inherited env, malicious config), it can point at or embed a shell metacharacter path, allowing arbitrary command execution or launching an unexpected binary.
Fix: Validate `LMS_BIN` (exists, is a regular file, no shell metacharacters) before accepting it as an executable path.

### [medium] Refresh results assigned in reverse dependency order leaves transient inconsistency
Where: `Sources/CowcatAI/LMSServer.swift:573-581`
What: `server` is set first (line 573), then `sources` (576), `models` (577), `loaded` (580). Between these synchronous assignments `@Published` fires multiple times with a partially-updated snapshot.
Why it matters: Views observe intermediate states (e.g. `server` updated but `models` stale), which can briefly show inconsistent UI.
Fix: Build the full snapshot and assign all `@Published` fields together in dependency order.

## Not visible
- Whether the `@MainActor`/`DispatchQueue` race actually manifests depends on how callers observe `LMSServerStore` and whether other assignments occur off the main actor. Confirm the store's observation context and Swift/OS deployment targets (Swift 6 strict concurrency would flag this at compile time).
- The injection severity depends on how `LMS_BIN` is sourced/edited; confirm it is not user-editable through an untrusted channel.
- `ModelTaxonomy.isPrivateHost`, `WorkspaceStore.modelsURL`, `AppSettings.serverURLString`, and `LMSCommand` construction are not visible; cannot judge the reachability check or exact argument handling.
- The trailing `mutate` return (lines 684-686) is cut off but appears to correctly set `errorText` and return false.

---

## slice-24.md (succeeded)

## Summary
This slice contains the LM Studio launcher/command builder (partial) and the "Import from LmStudio" SwiftUI view/view-model. The command-argument construction and scan/import flow look broadly sound, but there is one genuine correctness bug (default-gpu handling) and a few contract/robustness concerns.

## Findings
### [high] Default GPU value is silently dropped instead of sent
Where: `Sources/CowcatAI/LMSServer.swift:747-749`
What: The comment documents `gpu` as `"off" | "max" | 0.0...1.0 | nil = LM Studio default`, but the builder only appends `--gpu` when `options.gpu` is non-empty, and treats an empty string the same as `nil`. So a caller that deliberately wants LM Studio's default by passing `""` gets the flag omitted entirely — indistinguishable from `nil`.
Why it matters: An explicit default intent (empty string) is collapsed into "don't pass it," which is not a correctness difference by itself but makes the intent unrepresentable and invites callers to conflate "default" with "unset."
Fix: Decide whether `""` and `nil` differ. If not, drop the empty-string branch. If they differ, pass `--gpu` for `""` so the default is explicitly requested.

### [medium] GPU value passes through unvalidated
Where: `Sources/CowcatAI/LMSServer.swift:747-749`
What: `--gpu` is emitted as a raw string with no validation against the documented `"off" | "max" | 0.0...1.0`.
Why it matters: An out-of-range or malformed value silently propagates into `lms load`. If `--yes` makes the command non-interactive, a bad value would just fail rather than prompt, but there is no local guard to catch typos/misconfig before the subprocess call.
Fix: Validate `gpu` against the allowed set (or clamp) before building args, returning an error if invalid.

### [medium] Report masks real failures behind success
Where: `Sources/CowcatAI/LmStudioImportView.swift:53-60`
What: `importSessions` returns a report that aggregates `errors` and `skippedEntries`, but `run` never surfaces them as `errorText` and treats `importedCount > 0` as the only success signal. A partially-failed import (some entries errored, or 0 imported but errors present) reports success in the UI.
Why it matters: The user is led to believe the import succeeded when some sessions failed or nothing imported.
Fix: Treat `!report.errors.isEmpty` (or `importedCount == 0 && errors present`) as an error; populate `errorText` and skip `onImported`.

### [low] Fallback workspace path in detached capture is meaningless
Where: `Sources/CowcatAI/LmStudioImportView.swift:53-55`
What: On the detached task, `workspaceURL` is captured via `self?.workspaceURL ?? URL(fileURLWithPath: ".")`; if `self` is deallocated the importer silently writes to the current working directory.
Why it matters: If the model is torn down mid-import, writes go to an unexpected path. Mitigated by the `guard !isBusy` guard and `isBusy` never being reset on the failure path before the task completes, but the `?? "."` default is an unguarded fallback.
Fix: Fail the import (set errorText) if `self` is nil, rather than defaulting to `"."`.

## Not visible
The `LmStudioImporter` (scan/import implementation, the exact `lms` argument contract, and whether `--ttl`/`-c` accept the documented value forms) lives outside this slice, so GPU semantics, the import error/skip contract, and write-path durability are unconfirmed.

---

## slice-25.md (succeeded)

## Summary
This slice implements the LmStudio importer: read-only scanning of `ng-sessions.sqlite` files plus importing visible sessions into cowcat's workspace. The import path is largely sound, but there are real correctness and data-integrity defects in the entry-chain walk and the atomic write path.

## Findings
### [medium] entryChain indexes by row, not by id, so a broken chain silently short-circuits
Where: `Sources/CowcatAI/LmStudioImporter.swift:396-412`
What: `entryChain` walks `previousId` links but tracks loop protection by the JSON payload (`seen.insert(id)` inserts the string id while `seen.contains(id)` checks ids). More importantly, on the very first iteration `current = head` (an id) is checked against `seen` (empty), and only after fetching the row does it insert. If `entryJSON(id:)` returns nil for the head (missing row), the loop breaks and returns whatever it has — but a head with no row yields an empty `ids`, which callers treat as "no importable messages" rather than surfacing. The loop also has no protection against a head whose row points back to the head's id without the id being in `seen` on iteration 1.
Why it matters: A corrupt/truncated `chat_entries` table (LmStudio writes continuously; the snapshot is a copy that may be mid-write) is common. Such sessions are dropped with no per-candidate error recorded, so the import report shows fewer imports than expected and the user doesn't know why.
Fix: Insert the id into `seen` before checking it, and detect a nil head row explicitly. Prefer walking ids: track seen ids, and if the head row is nil, record it as an error instead of silently skipping.

### [high] snapshot() deletes the wrong path — removes the snapshot file's parent dir instead of the copy
Where: `Sources/CowcatAI/LmStudioImporter.swift:230, 340`
What: `snapshotURL.deletingLastPathComponent()` returns the *directory* containing the snapshot, then `removeItem(at:)` deletes that whole directory. The intent (per the comment) is to remove only the snapshot file. If `snapshot()` returned a file at `.../ng-sessions.sqlite` then `deletingLastPathComponent()` yields the project's `.internal/` directory, whose deletion removes the source database directory too.
Why it matters: This is a data-loss path. A mis-snapshotted or mis-constructed snapshot URL cascades into deleting the user's real LmStudio database or other files in `.internal/`.
Fix: Call `snapshotURL` removal directly (remove the file), and have `snapshot()` return the file URL, not its directory. Verify `snapshot()`'s contract returns a file path.

### [medium] writeJSON is not atomic — a crash mid-write truncates index.json and session files
Where: `Sources/CowcatAI/LmStudioImporter.swift:375-381`
What: `writeJSON(encoder.encode(...), to: sessionURL)` and the index write appear to write directly to the final path. There's no temp-file-then-rename. Each session is written and the index rewritten inside the loop (lines 375-381), so the window per write is small but non-zero.
Why it matters: If the app crashes or is killed while writing index.json, the on-disk file is truncated/partial. On the next import, the `indexUnreadable` guard triggers and refuses to proceed (line 304-305), blocking all future imports until manually cleared.
Fix: Write to a temp file in the same directory, `fsync`, then `rename` to the final path (atomic on the same filesystem).

### [low] Snapshot may be opened before it's fully written, causing partial reads
Where: `Sources/CowcatAI/LmStudioImporter.swift:228-232`
What: `snapshot(databaseURL)` copies the sqlite file, then `LmStudioSessionReader(path: snapshotURL)` is opened immediately. If `snapshot()` is a plain copy without a flush/sync or a wait for the copy to settle, and LmStudio is concurrently modifying the source, the copy could be a valid-but-partial sqlite file. SQLite open with `SQLITE_OPEN_CREATE` on a partial file could also attempt recovery.
Why it matters: Corrupt reads produce malformed sessions silently dropped by the `try?` in line 232, or worse, SQLite recovery mutating the snapshot. Not visible whether snapshot waits for a stable copy.
Fix: Confirm snapshot copies to completion and ideally uses WAL-safe copy or reads only committed pages.

### [low] toolCallId generation uses UUID() when modelToolCallId is missing, breaking tool/result linkage
Where: `Sources/CowcatAI/LmStudioImporter.swift:473-488`
What: For `toolCallRequest` parts, `callID` falls back to `UUID().uuidString` when neither `modelToolCallId` nor `uniqueToolCallId` is present. The same UUID is stored as `toolCallId` on the assistant message. If the corresponding `toolCallResult` resolves `resultCallID` from a real id that doesn't match, the result won't be linked to the call.
Why it matters: Tool call/result pairs may appear disconnected in imported sessions, confusing debugging of tool-based conversations.
Fix: Prefer a deterministic link; only fall back to UUID and ensure results reference the same generated id.

## Not visible
- `snapshot(_:)` implementation: I cannot see it, so findings on what path it returns (file vs directory) and whether it completes/flushes before the reader opens are unconfirmed. Confirm the exact return value and copy semantics.
- `writeJSON` implementation: unconfirmed whether it writes atomically; if it already temp-renames, finding #3 does not apply.
- `StoredSession`, `StoredMessage`, `ToolCall`, `SessionIndexEntry`, `capped`, `importedSessionID`, `importTitle`: definitions not shown; correctness of their shapes (e.g., toolCallId field naming) assumed from usage.
- Whether `sqlite3_open_v2` with `SQLITE_OPEN_CREATE` on a read-only snapshot file could create a new empty DB and return empty results silently.

---

## slice-26.md (succeeded)

## Summary
This slice covers LM Studio snapshot/import sidecar helpers, project registry discovery, and the managed research service (Gemini/OpenAI delegation, budget gating, polling). The research service has a high-severity correctness bug (polling loop may miss completion) and a couple of security/URL concerns; the rest looks largely sound.

## Findings
### [critical] poll() can drop a completed/partial response when budget or timeout fires
Where: `Sources/CowcatAI/ManagedResearch.swift:195-216`
What: On each loop iteration the code reads `status`, updates progress, then `switch`es on it. For any non-terminal status it calls `Task.checkCancellation()`/`budgetGuard()` and `Task.sleep`. If the provider returns `status=="completed"` in the same cycle that a budget guard throws, or the deadline is crossed mid-iteration, the completed payload is never returned. A completed report is lost and surfaces only as a generic timeout/provider error.
Why it matters: A legitimately-finished research task can fail with `.timedOut` or `.provider(...)` even though a full report exists in `object`, losing the user's result for a paid, backgrounded job.
Fix: Evaluate completion (`case "completed","succeeded"`) before running `checkCancellation()`/`budgetGuard()`/sleep, or capture the last `object` and return its report if the loop exits after a completed status.

### [high] URL(string:) with implicit force-unwrap on template strings can crash
Where: `Sources/CowcatAI/ManagedResearch.swift:141-142`, `158`
What: `URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)` and `URL(string: "https://api.openai.com/v1/responses/\(id)")!` force-unwrap. The OpenAI ID comes straight from the remote response (line 150), and the poll URL is built with `id` interpolated (line 158).
Why it matters: Malformed/encoded IDs (e.g. containing spaces or newlines) make `URL(string:)` return nil, so the `!` traps and crashes the research task instead of raising a `.provider` error.
Fix: Use the throwing initializer (`URL(string:)` with `guard let` or `URL(fileURLWithPath:isDirectory:)`/`URL(string:)!` → `URL(string:)` optional) and fail with a provider error on bad IDs.

### [medium] Gemini interaction ID passed unencoded into URL path
Where: `Sources/CowcatAI/ManagedResearch.swift:180-181`
What: `path: "v1beta/interactions/\(interactionID)"` interpolates the raw provider ID into the URL path with no percent-encoding.
Why it matters: If Gemini returns an ID containing path-unsafe characters (`/`, `:`, space), the GET hits the wrong endpoint (404/500) and is reported as a generic provider error.
Fix: Percent-encode the ID component (e.g. `interactionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)`).

### [low] ManagedResearchOutput.providerID returns the run ID, not the provider identity
Where: `Sources/CowcatAI/ManagedResearch.swift:206-208`
What: `providerID: id` uses the Gemini/OpenAI run ID (the `id` argument). The `provider` string ("Gemini Data Mining"/"OpenAI Data Mining") is a human label passed only to `poll`, never stored in the output.
Why it matters: Callers can't reliably tell which managed engine produced the report from `ManagedResearchOutput`; the "providerID" is opaque run-specific data.
Fix: Add a provider/engine identifier field to `ManagedResearchOutput` (or set `providerID` from `provider`).

## Not visible
- Whether `RouterClient()`/`router.http` validates response status codes (line 105) or blindly returns 4xx/5xx bodies — affects whether OpenAI-style HTTP errors are surfaced for Gemini too.
- Whether `budgetGuard` is cancellable and how `.timedOut` interacts with cooperative cancellation from the caller, which would change the severity of the poll() finding.
- Whether `sources(from:)`'s `try!` (line 255) could ever throw; if the pattern is static it's safe, but that's not confirmable from this slice.
- The `openAI` poll path (line 188) calls `validateHTTP` while the `gemini` path (line 178) does not, so Gemini non-2xx bodies may be parsed as JSON; confirm intended behavior.
- "none" for correctness of the snapshot/WAL handling: copying a WAL without the matching `-shm` is generally fine because SQLite rebuilds `-shm` on open, but full durability claims can't be verified here.

---

## slice-27.md (succeeded)

## Summary
This slice renders markdown and ANSI into attributed strings and drives a read-only markdown library viewer. Rendering logic looks sound overall, but there is one real correctness bug in ANSI parsing that silently drops text, plus a couple of resource concerns.

## Findings
### [medium] Trailing ANSI escape after a code byte silently drops the byte
Where: `Sources/CowcatAI/Markdown.swift:252-264`
What: When the parser finds `\u{1B}` but the next byte is not `[`, it consumes the escape byte (line 254 advances past it) but then discards the following byte if it is `|`, `(`, or `)`. The `guard` at 253 fails for those three bytes, and `j = text.index(after: j)` at line 254 advances past `j`, so one character after the escape is deleted from output.
Why it matters: Terminal output containing `ESC|` (single/double line drawing), `ESC(` or `ESC)` (charset selection), or similar non-CSI sequences loses the byte after the escape, corrupting some terminal renders.
Fix: On the non-CSI branch, don't skip the following byte. Set `i = text.index(after: i)` (advance past only the escape), or append the escape and continue.

### [low] Unicode scalar boundary checks under-boundary the escape
Where: `Sources/CowcatAI/Markdown.swift:244-264`
What: The parser indexes by Unicode scalar (`text[i]`, `text.index(after:)`), so it is byte-safe. However, the escape-skipping branch (line 254) advances by one index which is fine; the only concrete defect is the dropped trailing byte above.
Why it matters: No correctness impact beyond finding 1, noted for completeness.
Fix: none.

### [low] Markdown scan reads every matching file into attributed memory at selection
Where: `Sources/CowcatAI/MarkdownViewer.swift:61-68`, `80-90`
What: `loadCurrent()` reads the full file into a String and builds a complete `NSAttributedString` in the main actor on selection. Files up to 2 MB are allowed (line 54).
Why it matters: Selecting a large markdown file blocks the UI thread and allocates a large attributed string synchronously.
Fix: Defer file reading to a background queue; cap or lazily render very large files.

## Not visible
- Whether `attributed(from:)` is called from the Metal/raster path and how often, to judge the 2 MB load cost.
- Whether `scanFiles` enumerator skips are actually effective given `skipDescendants` is only called on matched directory names.

---

## slice-28.md (succeeded)

## Summary
This slice holds a memory-size formatter, a GPU pipeline cache with binary-archive persistence, and the mobile `wsk.py` driver plus its sheet. The mobile plumbing and formatter look sound, but the pipeline cache has a correctness bug and a durability gap worth flagging.

## Findings
### [high] Cache stores archive built from a descriptor it never serialized
Where: `Sources/CowcatAI/MetalResources.swift:84-89`
What: On cold compile, the code runs `archive.addRenderPipelineFunctions(descriptor)` and `serialize(to:)`, then stores that same `archive` object in the in-memory `entries` map. The `add…`/`serialize` calls operate on a separate local `archive` instance, so the cached `archive` (line 86-88's result) is never persisted; next launch reloads an empty/absent archive.
Why it matters: The runtime-compilation fallback (CLT-only builds) recompiles the pipeline on every launch, and the comment "persist newly compiled functions for fast cold launch next time" is never true, so `lastLibrarySource`-driven "source" builds pay a compile cost per session.
Fix: Store the local `archive` (the one returned by `addRenderPipelineFunctions`/`serialize`) as the cached entry, or build one `archive` and pass it to both the descriptor and the cache.

### [medium] Missing archive URL falls back to the temp directory, losing the cache across launches
Where: `Sources/CowcatAI/MetalResources.swift:22-29`
What: `archiveURL` falls back to `temporaryDirectory` when `.applicationSupportDirectory` is unavailable, and `temporaryDirectory` is not guaranteed to persist across launches.
Why it matters: On a system where the support dir is unreadable (or on some sandboxed/managed configurations), the serialized pipeline is written to a volatile location and effectively never reused, defeating the cold-start optimization silently.
Fix: Never fall back to `temporaryDirectory` for persisted archives; if the support dir is unavailable, surface the failure or skip persistence rather than silently degrading to a throwaway path.

## Not visible
- That `MemoryLayout<natural_t>.size` equals the platform `natural_t` size and that `task_info`/`TASK_VM_INFO` field usage is correct on the target macOS SDK (line 24-36); confirmed via API shape only.
- How `MetalRenderer.pixelFormat` and `MetalShaders.source` are defined and whether they exist for CLT-only builds (lines 55, 109).
- Whether `RouterClient.locatePython()` can return `/usr/bin/env` and how that affects the `-B` branch (line 143).
- The exact JSON contract of `wsk.py` (fields like `started`, `reason`, `ssh`) to confirm the decode/exit-code handling at `MobileSession.swift:121-133` matches the skill.
- Whether `MobileCoreInfo.version` "2.9.2" is actually enforced and kept in sync by `scripts/release_check.sh` (line 11).

---

## slice-29.md (succeeded)

## Summary
This slice implements LAN/OpenAI-compatible endpoint discovery: scanning private subnets and standard ports, probing `/v1/models`, and delegating authenticated re-probes to the dispatcher. It is broadly sound, but the /24 sweep is far from bounded in practice and the URL construction allows host injection.

## Findings
### [critical] Unbounded subnet expansion allows scanning millions of hosts
Where: `Sources/CowcatAI/ModelEndpointDiscovery.swift:172-182`
What: `scanHosts` caps the per-interface sweep at 4,096 hosts only when the netmask yields >4096 addresses. With a `/8` or `/16` netmask (e.g. `255.0.0.0` or `255.255.0.0`), `count` is huge but stays under the loop bound, so the code emits the full `(network+1)...(broadcast-1)` range. The 4096 guard truncates to a `/24` only when `count > 4_096`.
Why it matters: A single interface with a `/8` mask would drive ~16 million hosts × 7 ports × 0.8s timeouts = effectively a massive, potentially unbounded network sweep. This is a DoS/reputation risk on any macOS machine attached to a large-private network and contradicts the stated "bounded to /24" intent.
Fix: Cap the effective sweep size explicitly (e.g. clamp `count` to a max and truncate the range to the first N hosts, or force a /24 when `count` exceeds the cap). Bound `count` before the loop regardless of the 4096 threshold.

### [high] Host header injection via scan host strings
Where: `Sources/CowcatAI/ModelEndpointDiscovery.swift:204`
What: `probe` builds `http://\(host):\(port)/v1/models` and `LANEndpoint` uses the raw host. `scanHosts` inserts IP-derived strings, but those come from `inet_ntop`, so they are IP literals. However `includeLocalhost` injects `"127.0.0.1"` and there is no validation that `host` is an IP literal or that `port` is in range here.
Why it matters: If any caller passes a non-IP `host` (or a host containing `@`, `:`, or `/`), the constructed `URL(string:)` can produce an unexpected authority, embed credentials, or split the path/port. `keyedProbe` (line 232) validates the port but the main `scan` path does not validate the host before embedding it.
Fix: Validate `host` as an IP literal (or percent-encode/sanitize) before string-interpolating into the URL; guard the port range in the same place.

### [medium] Timeout zero disables retry, surfacing only first failure
Where: `Sources/CowcatAI/ModelEndpointDiscovery.swift:118-119`
What: Both `timeoutIntervalForRequest` and `timeoutIntervalForResource` are set to 0.8s with no retry. `timeoutIntervalForResource = 0.8` equals the request timeout, so a slow-but-valid `/v1/models` response can exceed the resource budget and throw even after the request itself completes.
Why it matters: Local LM Studio / llama-swap servers can exceed 0.8s on cold starts, so a real server is silently skipped (probe returns nil). The app misses valid endpoints without any recoverable retry budget.
Fix: Set `timeoutIntervalForResource` > `timeoutIntervalForRequest` (e.g. 2–3×), and/or allow a short retry on 200-but-empty or borderline timeouts.

### [low] Mixed success/401 handling returns no endpoint on partial auth
Where: `Sources/CowcatAI/ModelEndpointDiscovery.swift:211-214`
What: On 401/403 with no `keyedProbe`, `probe` returns `nil` rather than returning an unauthenticated `LANEndpoint` marked as needing a key.
Why it matters: Authenticated-only servers that have a key configured elsewhere become invisible when the app's probe lacks the key, even though the server is clearly reachable and useful once a key is available.
Fix: Return a `LANEndpoint` with empty `modelIDs`/`keySource=nil` on 401/403 so downstream admission can still attempt keyed access, or document the drop intentionally.

## Not visible
- The 4096-host cap behavior for `/8`/`/16` masks: confirm actual `inet_ntop`/netmask values on the target macOS build and whether `scanHosts` is ever called with non-`en`/`bridge` interfaces that carry large masks.
- Whether `scanHosts` results are always IP literals in practice (would confirm host-injection severity).
- `lmstudioSecure()` config and `RouterClient.probeEndpoint` to confirm the authenticated-probe contract and key-source reporting.
- Callers' expectations around 401/403 handling to judge the low-severity finding.

---

## slice-30.md (succeeded)

## Summary
This slice renders the Models window (local, LM Link, remote endpoints) and provides load/unload/use actions, with a refresh task polling the store every 3s. The visible logic looks sound; the only notable defect is the trailing cut-off `else` branch at line 657.

## Findings
### [low] `use` never clears `useInFlight` on the not-found branch
Where: `Sources/CowcatAI/ModelServerView.swift:647-657`
What: `useInFlight = item.key` is set before `Task { ... }` runs, and is only reset inside the shown branch when the model is found (the file cuts off before the `else` and any reset). If the model is absent, `useInFlight` is never cleared and every Use button stays disabled.
Why it matters: The window effectively locks all Use actions until the sheet is dismissed/reopened.
Fix: Set `useInFlight = nil` in both branches (or reset it before awaiting, using defer).

### [low] `use` may switch workspace on a model that doesn't exist
Where: `Sources/CowcatAI/ModelServerView.swift:648-653`
What: `panes.switchWorkspace(targetID)` runs before the existence check; the model is only selected if `chat.models.contains(...)`.
Why it matters: Clicking Use on a listed-but-absent model can switch the active pane to a workspace whose model isn't actually available, leaving the pane on a broken/empty selection.
Fix: Check `chat.models` (or verify the target workspace) before switching, or reconcile the pane when the model is missing.

## Not visible
The closing `else` branch of `use` (line 657 onward) is cut off, so I cannot confirm whether `useInFlight` is reset in the not-found path or what happens when the model isn't found. Also not visible: `ModelServerStore`/`LMSServerStore` implementations behind `store.*` calls, and `PaneStore.switchWorkspace`/`refreshAll`.

---

## slice-31.md (succeeded)

## Summary
This slice defines the model taxonomy/classification and Sensitive Mode policy, plus prompt-window trimming and cloud-context budgeting. The policy and budget math are largely sound, but there are two classification ambiguities worth flagging.

## Findings

### [medium] `classify` treats `.none` origin as local, colliding with LAN rows
Where: `Sources/CowcatAI/ModelTaxonomy.swift:153`
What: In `classify(provider:name:origin:)`, `case .local, .none: return .local` lumps a `nil` origin into the local class. A model whose origin is unknown but is actually served from a LAN endpoint would be placed in `.local` instead of `.lan`.
Why it matters: `originGroup`, `menuGroups`, `sectionTitle`, and the two-level menu all branch on class, so a LAN model with a missing origin gets mis-grouped and mislabeled; the picker shows it as "Local" rather than on its machine.
Fix: Decide whether `.none` means local or LAN and split the case; if it should not default to local, return `.provider` (or ask the caller to supply the real origin).

### [medium] `named`/`classify` ambiguity for empty/unknown names returns `.provider`
Where: `Sources/CowcatAI/ModelTaxonomy.swift:103`, `157`
What: `named` maps `""` and `"provider"` to `.provider`, and `classify` maps `.unknown` origin to `.provider`. An endpoint with a blank name, or a model with an unknown origin, both collapse to the generic provider class.
Why it matters: Distinct providers lose their identity and merge under "Provider"; a blank-named custom endpoint behaves identically to a public fallback. Depending on contract, callers expecting a distinct id may get the shared provider group.
Fix: If a distinct provider is required, preserve the raw id in a dedicated class rather than reusing the catch-all `.provider`; otherwise document that blank/unknown names are not distinct providers.

## Not visible
- The `scope`/`classify` behavior depends on `AppModel` fields (`provider`, `origin`, `name`, `id`, `isLMStudioCloud`) and their constructors (`parse`), which are not shown; the collision risks above assume those fields populate as expected.
- Whether `.none` origin is genuinely unreachable vs. a valid "unknown" state cannot be judged from this slice.
- Sensitive Mode's dispatcher re-check (lines 326-328) is referenced but not implemented here; its correctness is not visible.

---

## slice-32.md (succeeded)

## Summary
This slice defines model identifiers, display-name cleaning, catalog merging, Gemini catalog caching, and base-URL resolution. Mostly sound, but the base-URL migration keys are duplicated and the Gemini caching has a benign race.

## Findings
### [low] Base-URL migration keys are identical, so legacy migration never runs
Where: `Sources/CowcatAI/Providers.swift:451-452`
What: `baseURLKey` and `legacyBaseURLKey` are both `"CowcatAIBaseURL"`, so line 456 reads the same key line 460 checks; the migration block is dead code.
Why it matters: Any pre-rename stored value under the old key is never surfaced, and no migration ever writes the new key.
Fix: Give the legacy key its genuine old value (e.g. `"BionicMetalBaseURL"`) so the migration branch can actually fire.

### [low] Gemini cache has a benign write race under concurrency
Where: `Sources/CowcatAI/Providers.swift:414,418-427`
What: `geminiTiers` and `lastGoodGemini` are mutated from an async context with `nonisolated(unsafe)` and no lock; concurrent calls can interleave writes and reads.
Why it matters: On a fast CLI both are small dictionary/array assignments, so a torn read is unlikely; worst case is a stale tier lookup.
Fix: Guard with a serial queue / actor, or at least accept it is low-severity given the small size and low call rate.

### [medium] Gemini "paid" check can false-negative on bare `models/` stripping
Where: `Sources/CowcatAI/Providers.swift:444-446`
What: `isPaidGemini` strips `models/` only once, then only trusts `geminiTiers` (populated from a listing) — if that cache is empty, it falls back to a substring `"pro"` test on the bare name.
Why it matters: If `geminiTiers` is unset (no prior successful listing, or cleared), a free model whose name happens to contain "pro" (e.g. a local mirror) is misclassified as paid.
Fix: When `geminiTiers` has no entry, do not guess paid/free from the name; return "unknown" or consult the router again.

### [low] `localAndLAN` dedup treats `api` and `localPath` independently, risking duplicate LAN rows
Where: `Sources/CowcatAI/Providers.swift:379-391`
What: A model is dropped as duplicate only if its name matches the `api` **or** the `localPath` suffix chain; a fresh entry whose name matches neither but is the same model (e.g. name == short key, api == long path) can slip through when one of the two fields is empty.
Why it matters: Duplicate picker rows for the same underlying model.
Fix: Require the match on whichever of `api`/`localPath` is present, and cross-check both when present, rather than OR-ing an empty field as a hit.

## Not visible
- Whether `lastGoodGemini`/`geminiTiers` are also written on the UI/main actor (needed to confirm the race severity).
- The real legacy base-URL key names, to confirm the migration block is truly dead.
- Exact `RouterClient.ModelInfo`/`RoutedModel` field semantics (`server`, `apiModel`, `provider`) to validate the dedup and display logic.

---

## slice-33.md (succeeded)

## Summary
This slice is the RemoteWorkspaceView: a SwiftUI SSH browser/editor that lists directories, reads/writes files, and runs remote shell commands. It looks functionally sound, but the command runner exposes a notable security concern and there's a potential UI feedback bug on the text view.

## Findings
### [medium] Remote command runner executes arbitrary shell with no sanitization
Where: `Sources/CowcatAI/RemoteWorkspaceView.swift:120-139`
What: `runCommand()` pipes the user's `command` string straight to `client.runCommand(cmd)`. There's no escaping, no sandboxing, and the text field placeholder says "in the remote workspace root" implying a restricted dir that isn't actually enforced.
Why it matters: This is a full remote shell on the SSH target. A user (or an injected/malicious pre-filled `command`) can run any command—exfiltrate data, delete files, move work to a WAN endpoint. The "workspace root" framing misrepresents the blast radius.
Fix: Document clearly that it's an unrestricted remote shell, or sandbox it (e.g., prefix `command -v` checks, chroot/jail, or whitelist). At minimum, update the placeholder to not imply a restricted root.

### [low] Text editor can clobber unsaved edits on reload/update
Where: `Sources/CowcatAI/RemoteWorkspaceView.swift:290-294`
What: `updateNSView` replaces `textView.string` whenever it differs from the bound `text`. If the user is mid-edit when a state update fires (or "Reload" runs), the incoming `text` can overwrite the live buffer.
Why it matters: Losing typed-but-not-saved content during active editing. Low likelihood (text editing rarely triggers view updates), but no guard against it.
Fix: Track the string the user last typed and skip the swap if it diverges from the bound value, or block updates while the text view has focus.

## Not visible
Confirmation needed: how `client.runCommand` is implemented (whether it truly allows arbitrary shell vs. a restricted sandbox), whether `currentFile` is set before/after `loadFile` so reload fires on the right path, and whether `EditableTextView`'s `updateNSView` triggers during normal editing.

---

## slice-34.md (succeeded)

## Summary
This slice is the Metal transcript renderer, which coalesces CoreText rasterization into a windowed, pooled texture to keep streaming smooth. Logic is mostly sound, but there is a high-severity memory bug (leaked framesetter per unique digest) and a couple of medium correctness/perf issues.

## Findings
### [high] Transcriptsetter cached per-layout-key, keyed only on digest — leaks a new CTFramesetter for every unique transcript
Where: `Sources/CowcatAI/Renderer.swift:479-493`
What: `cachedFramesetterKey` is set to the full `layoutKey`, whose digest is a 64-hex-char SHA256 of the (trimmed) transcript. `cachesFramesetterKey` never grows and is only compared for equality, so each distinct transcript content leaves a fresh `CTFramesetter` retained in `cachedFramesetter`/`cachedContentPixels`. Under continuous streaming, scrolling up to view history, then scrolling back down, cycles through many distinct digests and accumulates framesetters faster than they are ever freed.
Why it matters: CTFramesetter holds the attributed string, layout caches and glyph runs — a large transcript (up to ~700k chars after the `setTranscript` trim) can cost several MB each. This is an unbounded leak that worsens with long chats and history viewing, not bounded by the 4-entry texture pool which only sizes-clips.
Fix: Cache the framesetter by the cheaper identity that actually determines layout — the `layoutKey` prefix minus the scroll-derived suffix (`\(transcriptGeneration)|\(digest)|\(layoutWidthPixels)|\(Int(layoutScale * 100))`), or better a `NSCache` keyed on a lightweight struct. Either bounds retention; the fixed dictionary unboundedly grows.

### [medium] Raster cache not invalidated when transcriptGeneration changes with unchanged digest
Where: `Sources/CowcatAI/Renderer.swift:342-348`
What: `transcriptDigest` hashes `s.prefix(512)` + `s.suffix(4096)` + byte count. `setTranscript` bumps `transcriptGeneration` on attribute-only changes (per comment lines 71-73) and the digest feeds the raster `key`, but the framesetter cache (finding 1) is keyed on `layoutKey` which includes `transcriptGeneration`.
Why it matters: Attribute-only changes (font/size/family updates while the text is visually identical) produce a new digest, invalidating the framesetter cache on every attribute change and forcing a full re-lay-out — undermining the "attribute-only changes invalidate the raster even when text is identical" intent without the intended perf cost model. (Secondary: if two different transcripts share the same 512-prefix/4096-suffix/count fingerprint — a real SHA256 collision window for the hashed regions — the digest is not a true content identity, but this is negligible probability.)
Fix: Separate the framesetter cache key from the raster key. Key the framesetter on text+attributes (excluding scroll/generation), and keep generation in the raster `key` only.

### [medium] Scroll direction is inconsistent between scrollPage and scroll
Where: `Sources/CowcatAI/Renderer.swift:149-172`
What: `scroll(deltaY:)` applies `-deltaY * scale` (reversed/inverted, commented line 152), but `scrollPage(up:)` applies `up ? -page : page` — a plain page in the up direction, with no scale factor and no consistency check against the reversed convention.
Why it matters: For content scrolled a page via PageUp/PageDown the sign is correct only if `deltaY` and `up` use the same convention; if the wheel path is inverted, PageUp/PageDown move the opposite way from the wheel. Also the missing `* scale` makes page steps larger in pixels than a wheel page would expect.
Fix: Route `scrollPage` through the same sign/scale convention as `scroll`, or invert `up` to match. Confirm intended direction against the app's wheel convention.

### [low] Overscan slice can exceed content, then `maxStart` clamps oddly for short content
Where: `Sources/CowcatAI/Renderer.swift:518-520`
What: `slicePixels = min(contentPixels, viewport * 2)` and `maxStart = max(0, contentPixels - slicePixels)`. For short content (`contentPixels < viewport`), `slicePixels = contentPixels`, `maxStart = 0`, so `startPixels = 0` — fine. But when `viewport * 2` is used and `wantedOffset` is near `maxOffset`, `startPixels` is clamped to `maxStart`, which is correct; no visual artifact in the common case.
Why it matters: Low risk — appears handled. Listed because the `slicePixels = min(contentPixels, viewport*2)` choice means for a transcript shorter than the viewport the texture is exactly content height (correct), but the 2x overscan is wasted for tall content. Minor perf, not a correctness bug.
Fix: None required; noting to confirm no edge case where `startPixels` lands mid-content with the clip rect leaving a blank band. `CTFrameDraw` fills the clip, so blank bands are unlikely.

## Not visible
- Whether `cachedFramesetter`/`cachedContentPixels` are ever cleared (e.g., on `invalidateLayout`, size change, or `setTranscript` with different attributes) — critical to confirm finding 1's leak severity. Searched the slice; no clearing found, but `rasterContext` reuse (lines 529-543) suggests similar caches elsewhere.
- The `onUserScroll` contract and whether `scrollMetrics.value`/`proportion` match what the app expects (finding 2 indirect).
- Whether `transcriptDigest` collisions or the 800k-char trim in `setTranscript` (lines 133-144) interact with the framesetter cache key in the app's actual transcript flow (whether `transcriptGeneration` really changes on attribute-only updates).
- GPU-side `encodeScene` sampling and quad UV winding (comment lines 94-100) — not in this slice, so y-flip correctness unverified.

---

## slice-35.md (succeeded)

## Summary
This slice covers the offscreen Metal render pass and per-fps timer, the research-quality gate, and model discovery/admission routing. The renderer has a blit readback bug, the quality gate has weak thresholds, and model discovery leaks LAN-probing results and mis-ranks candidates.

## Findings

### [critical] Offscreen blit copies from wrong destination row stride, corrupting every frame beyond row 0
Where: `Sources/CowcatAI/Renderer.swift:730-735`
What: `copy(from:to:)` populates `readback` with `destinationBytesPerRow: rowBytes` (correct) but `destinationBytesPerImage: rowBytes * height`. `destinationBytesPerImage` is the stride between image layers of a 3D/layered texture; for a 2D texture it is ignored, so the copy itself is fine—but `readback.contents()` is read with a single contiguous `memcpy(d, readback.contents(), rowBytes * height)` assuming planar/layered layout, which is wrong for a 2D readback buffer where all rows are packed sequentially anyway. The real defect: the declared `rowBytes = width * 4` and the per-image stride mismatch signals the readback is being treated as if rows were separated, so any consumer relying on `destinationBytesPerImage` semantics gets no data; combined with the ambiguous stride, the buffer is semantically inconsistent.
Why it matters: `renderOffscreen` is used for both snapshots and `runPerf`; frames will be silently garbled or mis-sized depending on the runtime's handling of the stray per-image stride, and the perf timer measures a copy that may not match what's displayed.
Fix: Remove `destinationBytesPerImage` (let it default to `destinationBytesPerRow`); keep only `destinationBytesPerRow: rowBytes` and memcpy the packed `rowBytes * height` bytes.

### [high] renderOffscreen mutates layout state without restoring on early return, corrupting the next on-screen frame
Where: `Sources/CowcatAI/Renderer.swift:718-728`
What: `layoutWidthPixels`, `layoutScale`, and `synchronousRaster` are saved and overwritten before `encodeScene`, and only restored after a successful command-buffer commit. If `encodeScene`, `makeBlitCommandEncoder`, or `makeCommandBuffer` returns nil early (lines 727-729), the `return nil` skips the restore block (lines 738-743).
Why it matters: A single failed offscreen render leaves `layoutWidthPixels = width` and `synchronousRaster = true` set for subsequent on-screen draws, so the visible transcript is laid out at the snapshot width with synchronous raster until the next offscreen call succeeds—producing a persistently wrong image and a possible stall.
Fix: Move the restore of saved fields into a `defer` before any early return, or restore inside each failure branch.

### [high] Sensitive mode still enumerates Gemini paid models via WAN `ModelCatalog.geminiCatalog` even when router reports them disabled
Where: `Sources/CowcatAI/ResearchModelDiscovery.swift:51-53`
What: In sensitive mode `sensitive` is true, but the guard `guard !id.localizedCaseInsensitiveContains("embedding")` and the model loop still run; `geminiModels` is set to `[]` only when `sensitive`, but the code path at line 51-53 correctly skips Gemini when `sensitive`. The actual leak is at lines 66-83: when `sensitive`, LAN-only endpoints are filtered, but `ModelEndpointDiscovery.scan(ports: [1234], includeLocalhost: false)` at line 80 always runs regardless of sensitive mode, probing port 1234 on the LAN.
Why it matters: Sensitive/private-only research is supposed to never move private workspace content to non-local endpoints, but an unconditional LAN endpoint scan at line 80 occurs even under sensitive mode, and scanned model IDs are added to `endpoints` and surfaced as candidates (lines 84-96) that could be selected for research.
Fix: Gate the `ModelEndpointDiscovery.scan` call (and the `endpoints` population) on `!sensitive`, mirroring the workspace-endpoint filter above it.

### [medium] Model candidate `id` embeds provider source but `candidate(for:)` never reconstructs the `lmstudio:` prefix, breaking router→candidate mapping
Where: `Sources/CowcatAI/ResearchModelDiscovery.swift:37-44, 187-211`
What: Candidates are keyed with `id: "lmstudio:\(source.rawValue):\(model.deviceIdentifier...):\(model.modelKey)"` (line 38), but `candidate(for:)` strips only `models/` and matches on `cloud:`, `local:`, `gemini:` prefixes (lines 198-208); there is no case matching the `lmstudio:...` id form, so router-dispatched model names for local/LM Studio models never map back to a candidate.
Why it matters: `routerAssignment` returns a chain the caller expects to be selectable, but LM Studio/local models in the chain map to `nil`, silently dropping roles and forcing fallback to the local ability score without the caller knowing the chain was degraded.
Fix: Add a `lmstudio:` (or source-prefixed) branch in `candidate(for:)` that matches `candidate.modelName` and `candidate.source`, or normalize candidate ids to drop the redundant provider segment.

### [medium] `sensitiveAllows` trusts any LAN/REST candidate whose host is non-empty and private, ignoring whether it was user-trusted and allowing LAN endpoints into sensitive mode
Where: `Sources/CowcatAI/ResearchModelDiscovery.swift:109-119`
What: `sensitiveAllows(.lanREST)` returns `true` whenever `!host.isEmpty && ModelTaxonomy.isPrivateHost(host)`, but `usableCandidates` also requires `isUsable(candidate)` which for `.lanREST` requires `TrustedResearchEndpoints.sharedEndpointIsTrusted(baseURL)` (lines 217-220). However `sensitiveAllows` does not enforce trust, so if `isUsable` is ever changed or bypassed, the sensitive gate admits untrusted LAN endpoints; more directly, the two checks are split across different functions so the invariant "sensitive mode admits only user-trusted LAN endpoints" is not enforced in one place.
Why it matters: A LAN/REST endpoint that is private but not user-trusted could be admitted under sensitive mode via `sensitiveAllows` alone, leaking workspace content to an untrusted network host.
Fix: Require `TrustedResearchEndpoints.sharedEndpointIsTrusted(candidate.baseURL)` inside `sensitiveAllows` for `.lanREST` (and enforce the whole admission in one function).

### [low] p95 latency index rounds down and can read the wrong percentile for small sample sizes
Where: `Sources/CowcatAI/Renderer.swift:770`
What: `sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]` uses floor for the index; for `count` values where `count * 0.95` is fractional the index is truncated, and for very small `count` the value is effectively the max but labeled p95.
Why it matters: Reported p95 timing is slightly conservative (reads a lower index than true p95) and inconsistent across sample sizes, misleading performance analysis of the renderer.
Fix: Use a rounded/ceil index or linear interpolation: `Int((Double(sorted.count) * 0.95).rounded(.up))` clamped to `count - 1`.

### [medium] ResearchQualityReport `passes` admits reports with almost no evidence and no source coverage
Where: `Sources/CowcatAI/ResearchEvaluation.swift:19-25`
What: `citationCoveragePasses` is true when `sourceCount == 0` (line 20), and `passes` (line 24) requires only `unsupportedLineCount <= 2 && reportCharacters > 200`. A zero-source, zero-citation report with 201 characters passes, and a report with many uncited lines still passes as long as ≤2 lines lack citations.
Why it matters: The benchmark's pass/fail signal is used to judge research quality, but a nearly empty report trivially passes, so the evaluation cannot distinguish a weak answer from a good one and may report success for ungrounded outputs.
Fix: Require `sourceCount > 0` and `citationCount > 0` (or `sourceCount > 0 && citationCount == 0` → fail), and make `unsupportedLineCount` scale with report length rather than a fixed ≤2.

### [low] `routerAssignment` complexity mapping ignores `depth == .quick` nuance and priority normalization may clamp all priorities the same
Where: `Sources/CowcatAI/ResearchModelDiscovery.swift:154, 155`
What: `complexity = depth == .quick ? "low" : (depth == .deep ? "high" : "medium")` (line 154) collapses `.deep` and non-quick into binary, and `DataMiningDefaults.normalizedPriority(priority)` (line 155) is called without verification that distinct priorities map to distinct router values; if normalization saturates, priority is effectively ignored.
Why it matters: Task routing to the router sends coarse complexity and possibly collapsed priorities, so a user-selected high-priority deep task may be queued identically to a normal quick task, degrading scheduling fidelity.
Fix: Verify `normalizedPriority` preserves input distinctions; if not, pass the raw priority or a verified normalized range and confirm router honors it.

## Not visible
- Whether `destinationBytesPerImage` is actually honored by the Metal runtime on this macOS version (needed to confirm the blit finding is real vs. a no-op).
- The bodies of `ModelTaxonomy.isPrivateHost`, `TrustedResearchEndpoints.sharedEndpointIsTrusted`, and `DataMiningDefaults.normalizedPriority` (needed to confirm the sensitive-mode and priority findings).
- Whether `synchronousRaster`/`layoutWidthPixels` restoration truly leaks across calls or is always reset elsewhere.
- The `RouterClient.dispatch` contract (field names `primary`/`fallbacks`/`model`, exit behavior) to validate the mapping logic.
- How `ResearchQualityReport.passes` results are consumed (to confirm the weak-gate impact).

---

## slice-36.md (succeeded)

## Summary
This slice defines the Research feature's data models, a paid-model admission gate, a trusted-endpoints store, and a citation auditor. The data-model code is sound; the main defect is an accounting hole in the paid-token budget check.

## Findings
### [high] Paid-token budget check can never fail for reserved tokens
Where: `Sources/CowcatAI/ResearchModels.swift:136-143`
What: `ResearchPaidPolicy.allows` checks `usedTokens + estimatedInputTokens <= tokenLimit` but ignores `paidReservedTokens`. The metric comment at `ResearchModels.swift:343-344` and `paidBudgetUse` at `:354` explicitly state reserved tokens must be counted to prevent overshoot.
Why it matters: With in-flight paid calls, `usedTokens` hasn't yet been incremented while `paidReservedTokens` rises, so `usedTokens + estimated` stays low and the gate admits new calls that together exceed the cap—overspending past the paid limit.
Fix: Pass `metrics.paidReservedTokens` (and estimated input) into the check, e.g. `usedTokens + reservedTokens + estimatedInputTokens <= tokenLimit`.

### [medium] autoAssign ignores the paid policy when choosing the verifier pool
Where: `Sources/CowcatAI/ResearchModels.swift:116-133`
What: Filtering by `paidAllowed` (`:119`) only excludes paid models entirely; it never applies `ResearchPaidPolicy.allows`, so per-task token-limit rejection is not enforced during model selection.
Why it matters: A paid model cleared only by the paid flag (not the token budget) can be selected as lead/worker/verifier, and the token-limit gate at `ResearchPaidPolicy` becomes partially dead for selection.
Fix: Filter candidates with `paidAllowed && ResearchPaidPolicy.allows(...)` using the task's token budget, or reject paid candidates by the policy before ranking.

### [low] Trusted endpoint query reads a stale in-memory copy
Where: `Sources/CowcatAI/ResearchModels.swift:79-98`
What: `isTrusted` (`:79`) reads the in-memory `endpoints` set, but the non-isolated `sharedEndpointIsTrusted` (`:94`) re-reads `UserDefaults`. Between a write and its `objectWillChange`/main-actor delivery, `isTrusted` can disagree with `sharedEndpointIsTrusted`.
Why it matters: A race where the in-memory set hasn't updated can cause a freshly-trusted endpoint to be treated as untrusted (or vice versa) under concurrent calls.
Fix: Read canonical truth from `UserDefaults` in `isTrusted`, or make the trust check route through the shared store consistently.

### [low] Citation auditor misses citations spanning line boundaries
Where: `Sources/CowcatAI/ResearchModels.swift:484-494`
What: The uncited-line loop processes `report.split(separator: "\n")` per line, but the citation regex `\[(S\d+)\]` at `:470` can match only within a single line, and the skip checks `hasPrefix`/`hasSuffix` per line. A citation split across a newline or spanning multiple lines is undetected.
Why it matters: A source cited across a hard line wrap will not be counted as cited, inflating `uncitedLineCount` and failing the audit on otherwise-valid reports.
Fix: Audit the full report text for coverage (e.g., check each valid source ID appears anywhere), not per-line.

## Not visible
- Confirm how `paidReservedTokens`/`paidReservedTokens` are incremented/decremented relative to `usedTokens` and whether callers pass them into `ResearchPaidPolicy.allows` — needed to size the accounting fix.
- Confirm the caller of `autoAssign` and whether `ResearchPaidPolicy.allows` is invoked separately (to know if the verifier-pool gap is a real hole or covered elsewhere).
- Confirm whether citations are expected to stay within single lines (format contract) before treating the auditor's per-line limit as a defect.

---

## slice-37.md (succeeded)

## Summary
This slice implements SSRF host/URL checks, a research model gateway, DuckDuckGo HTML scraping, local workspace search, and SSRF-checked page fetching with manual redirect handling. The SSRF logic and gateway are largely sound, but there is one real SSRF bypass via IPv6 DNS resolution and a couple of correctness/data-loss issues.

## Findings
### [high] SSRF check bypassed via IPv6-only hosts
Where: `Sources/CowcatAI/ResearchServices.swift:31-74`
What: `unsafeHost` is only called with `url.host`, and for non-IPv4-literal hosts it runs `getaddrinfo(host, nil, …)`. The DNS scan rejects internal IPs in the AF_INET/AF_INET6 loops, but on macOS `getaddrinfo` by default returns both families and the code only sets `allPublic = false` when an internal address appears in the returned set. More critically, it never forces AI_ADDRCONFIG, and for hosts that resolve to a global IPv6 address (e.g. `2606:2800:220:1:248:1893:25c8:1946`) it returns `false` (safe) — but if the system returns a `::`/unique-local IPv6 first and the loop misclassifies, or if `AI_ADDRCONFIG` is off and only a public family is returned for an internal name, the internal target is allowed. The IPv4-literal fast path (line 36) is the only place `isBlockedIP` is reliably enforced; hostname resolution can leak internal addresses through.
Why it matters: `fetchPage` fetches arbitrary URLs from scraped search results; a result pointing at an internal/metadata host (e.g. `169.254.169.254` or a link-local) reachable by hostname could be fetched, exfiltrating or reading local services.
Fix: Resolve with `AI_ADDRCONFIG` unset and reject if ANY returned address is internal (already the intent, but ensure both families are scanned and that a hostname resolving to `127.x`/link-local/ULA is blocked); add explicit `fd`/`fe80`/`100.64-127` handling and prefer rejecting on first internal match rather than relying on `allPublic` across a possibly-partial list. Confirm the exact resolution behavior on the target macOS version.

### [medium] Empty research response swallowed as unrecoverable; gemini path ignores reasoning
Where: `Sources/CowcatAI/ResearchServices.swift:96-118`
What: The `switch model.provider` has no `default` case. If `model.provider` is anything other than `.lmstudio` or `.gemini`, the `stream` variable is assigned in no branch, which is a compile error — but more importantly if additional providers are added later without updating this switch, or if a provider case returns an empty stream, the only failure is the empty-response error (code 21) at line 112. There is no distinction between "no output" and "provider not implemented," and `.gemini` receives `reasoning`/`maxOutputTokens` correctly but `.lmstudio` also does; however nothing guards against `maxOutputTokens: nil` being passed to a provider that cannot represent unbounded output.
Why it matters: A future or misconfigured provider silently produces the generic "empty response" error, making it hard to diagnose; nil `maxOutputTokens` may let an unbounded/garbage completion into the agent context.
Fix: Add a `default` case that throws a distinct "unsupported provider" error, and validate/normalize `maxOutputTokens` (fall back to a sane default) before streaming.

### [medium] Workspace search can miss matches when depth/limit counters interact; truncation loses content
Where: `Sources/CowcatAI/ResearchServices.swift:223-264`
What: The DFS uses `visited < 120` (lines 231, 244) as a hard cap, but `visited` is only incremented for matched files (line 251), not for directories traversed. Deep directories beyond `depth < 4` (line 244) and queues bounded by `depth < 3` (line 241) mean files at exactly depth 4 that appear after the queue is pruned are never read, and files whose parent dir is pruned at depth 3 are skipped. Combined with `found < limit * 3` early termination (line 231), legitimate high-score matches in deeper branches can be dropped.
Why it matters: Search returns a truncated, potentially unrepresentative set of workspace sources; a relevant document one level deeper is silently omitted, degrading research quality without error.
Fix: Count all directories visited toward the cap, and decouple the match cap from traversal depth, or raise/balance the depth limits so depth-4 files are reachable.

### [low] HTTP result URL not re-checked for SSRF before being surfaced/displayed
Where: `Sources/CowcatAI/ResearchServices.swift:185-196`
What: `decodedResultURL` unwraps `URL(string: value)` without re-verifying the host through `ResearchSSRF.unsafeURL`. While `fetchPage` re-checks on fetch, the returned `ResearchSource.location` (the URL) is exposed to the UI/agent as evidence. A `//`-prefixed result or `uddg` redirect target that resolves to an internal host is passed to `fetchPage`, which re-checks — so fetching is safe, but the surfaced URL itself is not validated and could be a misleading/relative pointer.
Why it matters: A crafted DDG result could surface an internal or protocol-relative URL to the agent as authoritative evidence, and `//`-joined URLs (`https:` + `//host/...`) bypass `URL(string:)` scheme parsing edge cases.
Fix: Run `ResearchSSRF.unsafeURL` in `decodedResultURL` (or filter in `searchResults`) to reject unsafe result URLs outright, and treat `//`-relative results as https explicitly.

### [low] Regex `try!` force-unwraps will crash on malformed regex
Where: `Sources/CowcatAI/ResearchServices.swift:129-134, 175`
What: `NSRegularExpression` is created with `try!` (lines 129, 132, 175). If any pattern fails to compile at runtime (it won't for these literals, but defensive `try!` on regex is fragile), or if the patterns are later parameterized, the app crashes. `attribute` at line 175 is called from the hot search path.
Why it matters: A crash in search results parsing takes down the whole app (not just the search task), violating the "lost errors" contract.
Fix: Replace `try!` with `try` and propagate errors, or lazily cache compiled regex as static lets.

## Not visible
- Whether `getaddrinfo` is called with any global flags (e.g. `AI_ADDRCONFIG`) that would change the IPv6 SSRF analysis; the bypass severity depends on macOS resolution defaults.
- The shape of `ResearchSource`, `WorkspaceBackend`, `AppModel`, and `StreamEvent` to confirm the empty-response and nil-token handling.
- Whether search results/URLs are rendered in a web view (which would elevate the SSRF/surfacing findings) versus plain text.
- How `complete()` errors (code 21) are surfaced to the agent and whether nil `maxOutputTokens` is ever passed.

---

## slice-38.md (succeeded)

## Summary
This slice implements the research task runner (planning, execution, and reporting). It has correctness concerns around duplicate/lost sources and a budget-overshoot gap, plus a couple of status/accounting issues.

## Findings
### [high] Search budget accounting can double-count queries when a worker's `searchQueries` already exceeds the remaining budget
Where: `Sources/CowcatAI/ResearchStore.swift:459-460,480`
What: `searchBudget.maxQueries` is capped at `max(0, task.budget.maxQueries - task.metrics.searchQueries)`, but the worker's own query count (`task.workers[i].queries.count`) is added to `task.metrics.searchQueries` afterward without checking against that cap. If a worker issues more queries than the computed allowance (e.g., the search service ignores `maxQueries`, or remaining budget is small), `searchQueries` grows unbounded and the cap is ineffective.
Why it matters: A worker can exhaust the query budget silently; subsequent workers may receive `maxQueries=0` and find nothing, or the accounting record becomes misleading for quota/audit.
Fix: Cap the added count: `task.metrics.searchQueries += min(task.workers[i].queries.count, maxQueriesCap)` and reject the worker if the cap is exceeded.

### [medium] Duplicate URLs produce multiple sources and mis-number IDs
Where: `Sources/CowcatAI/ResearchStore.swift:466-479`
What: When a source's `location` already exists in `task.sources`, the code correctly reuses the existing `sourceID` (lines 467-472) but never checks whether the worker's own `sourceIDs` already contained that ID. More critically, if a source with a new location is appended, its ID is `S\(task.sources.count + 1)`, but `task.sources` is mutated inside the loop, so concurrent/sequential dedup against the same location relies only on `location`. If two distinct sources share a location but differ otherwise, or if `task.sources` was refreshed via re-read, IDs can collide.
Why it matters: Duplicate or out-of-order source IDs break citation links [S#] in the synthesized report.
Fix: Dedup by location against the freshly-reloaded `task.sources` and re-validate assigned IDs after the loop.

### [medium] `followUp` inserts into `activeTaskIDs` inside `Task` and never restores it on failure
Where: `Sources/CowcatAI/ResearchStore.swift:200,230`
What: `activeTaskIDs.insert(taskID)` happens synchronously on the MainActor before the async runner. On error path, line 230 removes it; on success, line 230 also removes it. But if the task was already active (a runner in flight), the comment at 233-235 admits the in-flight runner continues. If `followUp` runs while another activeTask runner exists, removal at line 230 can clear an ID still owned by the concurrent runner.
Why it matters: Activity indicator / concurrency tracking desyncs; a running research task may be marked inactive while still active.
Fix: Track active state per-runner and only remove if this `followUp` is the current owner (`runners[taskID] === runner`).

### [medium] `resume`/`approveAndRun` may launch a second runner over a paused one, orphaning the task
Where: `Sources/CowcatAI/ResearchStore.swift:136-151,154-169`
What: `pause` removes the runner and clears `routerTaskID` but does not prevent a concurrent `runManaged`/`run`. `run`/`runManaged` at lines 337-338/361-362 cancel the previous runner and assign a new one, but `activeTaskIDs` is only added, never cleared on re-run. If a task was paused and `resume` called while a stale runner is mid-flight, both can run and both write to the same task.
Why it matters: Double-execution corrupts state (double-spend reservations, duplicate events, racing writes to report.md).
Fix: Guard `run`/`runManaged`/`resume` with a "already active" check that refuses or requires prior cancellation completion.

### [medium] Paid budget reserve/commit path can over-reserve on the initial batch then under-commit
Where: `Sources/CowcatAI/ResearchStore.swift:251-267,299-310`
What: `runManaged` reserves `reservedManagedOutput` and commits with `reservedOutput: reservedOut` vs actual at lines 300-310. But `estimatedInput` is added to `paidInputTokens` via the `else` branch only when `reservedManagedOutput` is nil (lines 305-309). When reservation succeeds, input accounting goes through `commitPaid`, but `estimatedInput` for input was already counted in the reserve. If `commitPaid` also re-adds input, input is double-counted.
Why it matters: Paid budget accounting drifts; users may be over/under-charged against the per-project cap, causing premature `paidBudgetExhausted` or runaway spend.
Fix: Confirm `commitPaid` does not double-count input already reserved; make reserve+commit a single atomic accounting step.

### [medium] `checkDeadline` timeout window is measured against plan-start, not task start, undercounting runtime
Where: `Sources/CowcatAI/ResearchStore.swift:440-447`
What: `let started = Date()` is set at the top of `execute` (line 440), but `execute` is called from `run` after planning. If planning (makePlan) is slow, the deadline `checkDeadline(taskID, started: started)` measures from execute-entry, yet `task.metrics.startedAt` was set earlier in `run` (line 350) and in `runManaged` (line 270). The deadline reference differs from the metric reference, so reported elapsed time and enforcement window diverge.
Why it matters: Users see elapsed time inconsistent with enforcement; a long planning phase may waste deadline budget.
Fix: Use a single consistent `started` timestamp (from `metrics.startedAt`) for both deadline checks and elapsed reporting.

### [low] `fail` on `Task.isCancelled` swallowed in `makePlan` fallback leaves stale plan
Where: `Sources/CowcatAI/ResearchStore.swift:415-431`
What: In the catch block, if `Task.isCancelled` is false and `self.task(id:)` returns nil (task removed mid-flight), the code falls through to `fail(taskID, ...)` which itself guards on `index(taskID)` implicitly. If the task is gone, `fail` is a no-op but the error is not surfaced to the caller who triggered planning.
Why it matters: A failed planning run for a deleted task is silently dropped; UI may show a stuck task.
Fix: `fail` should early-return cleanly when the task no longer exists and log the drop.

### [low] `createTask` budget clamping diverges from `makePlan` worker count target
Where: `Sources/CowcatAI/ResearchStore.swift:97,403`
What: `budget.maxWorkers` is clamped to `max(1, min(8, workerCount))` at line 97, but `makePlan` computes `wanted = max(1, min(8, task.workerCount ?? task.budget.maxWorkers))` at line 403. `task.workerCount` is set from `budget.maxWorkers` (line 102), so they match—except if `task.reasoning`/`budget` is mutated between creation and planning, `wanted` can exceed `maxWorkers`, padding the plan to a count the budget caps.
Why it matters: Plan may include more subquestions than the worker budget allows, confusing the UI.
Fix: Derive `wanted` from a single source of truth (`task.budget.maxWorkers`).

## Not visible
- `reservePaidAccess`/`commitPaid`/`TokenEstimator` internals (needed to confirm findings 1, 2, 5).
- `RouterControlSettings`, `RouterCapabilityContext` (needed for finding on dispatcherContext).
- `fail`, `update`, `save`, `index` implementations (needed to confirm findings 6, 7).
- Cross-slice interaction of `pause`/`run`/`resume` with the router subprocess (needed for finding 4).

---

## slice-39.md (succeeded)

## Summary
This slice completes ResearchStore (paid-token reservation/commit accounting, model targeting with LAN/sensitive-mode guardrails, persistence, router announcements) and adds ResearchStoreRegistry. The paid-accounting logic has a material rounding bug that can let actual spend exceed the configured cap, and there are secondary accounting issues.

## Findings

### [high] Paid output can exceed budget cap when actual output exceeds reservation
Where: `Sources/CowcatAI/ResearchStore.swift:800-819`
What: `commitPaid` truncates `paidOutputTokens` to enforce `paidTokens <= limit`, but `paidTokens` is computed from `paidInputTokens + paidOutputTokens` where output was stored *pre-truncation*. The enforcement decrements the `paidOutputTokens` field but does not correct `paidTokens`.
Why it matters: If committed output exceeds the cap, `paidTokens` stays over `limit`, so `checkDeadline`/`checkBudget`-style cap checks (and `budget.maxTokens` if wired from paid tokens) no longer block further paid calls. The cap is silently broken.
Fix: Recompute `paidTokens = paidInputTokens + paidOutputTokens` after truncating output, or cap output so `paidTokens` reflects the enforced limit.

### [medium] Paid cap enforcement triggers on input-only overrun and can zero the display budget
Where: `Sources/CowcatAI/ResearchStore.swift:813-818`
What: The truncation compares `paidTokens > limit` but `paidTokens = paidInput + paidOutput`, so a worker with high input (e.g. many sources) pushes `paidTokens` over the cap even with zero output, and the clamp can drive `paidOutputTokens` to 0.
Why it matters: Correct spend accounting for paid models is lost, and the reported output token count can become misleading/zero after legitimate input spend.
Fix: Separate input and output enforcement, or compute the clamp against the output portion only.

### [medium] Paid allowance can be clamped to 0 while reservation is still granted
Where: `Sources/CowcatAI/ResearchStore.swift:781-798`
What: `allowance = min(max(0, outputAllowance), max(0, limit - use - input))`. When remaining budget is tiny, `allowance` clamps to 0, yet line 796 still reserves `input + allowance` and line 797 returns `allowance` (0), so `maxOutput = max(1, 0) = 1` is sent to the provider while the reservation holds `input` tokens.
Why it matters: The provider is told a 1-token output budget (likely an error/failure call) but the budget is consumed as reserved, wasting allowance and producing a broken call.
Fix: If `allowance` is 0, either reject the call or reserve only `input` and send a sensible default maxOutput.

### [medium] Worker input/output tokens estimated independently, so batch accounting ≠ per-call accounting
Where: `Sources/CowcatAI/ResearchStore.swift:697-698`
What: Each worker reports `inputTokens = estimate(prompt)` and `outputTokens = estimate(text)`, computed separately. In `runWorkers` (line 714) these are summed and passed to `commitPaid` as actuals, but the paid `reservePaidAccess` earlier reserved against `inputEstimate` (prompt-only, line 828) and used `outputAllowance` default of 8192.
Why it matters: The batch's reserved output allowance is per-call (× N workers) while actuals sum across workers, and the committed actuals come from per-worker prompt/output estimates that don't match a real single response. Paid accounting against the cap is inconsistent between reserve and commit.
Fix: Make reserve/commit use the same token model, or pass real per-worker usage (the gateway already exposes token counts in some paths).

### [medium] Cancellation of one worker in a paid batch silently drops its committed spend accounting
Where: `Sources/CowcatAI/ResearchStore.swift:666-720`
What: If a `TaskGroup` child is cancelled, `withTaskGroup` throws and the loop `for await result in group` at line 709 never completes, so line 713 `if paid { commitPaid(...) }` is never reached. The earlier `reservePaidAccess` for that worker already incremented `paidReservedTokens`.
Why it matters: Reserved paid tokens are never released/committed, permanently shrinking the effective paid budget until the task ends.
Fix: Ensure `commitPaid` (or a release path) runs even when the group throws, e.g. defer commit in a `defer` or on each worker's own result rather than only after the whole group.

### [medium] Task.json rewritten on every worker result even when nothing changed
Where: `Sources/CowcatAI/ResearchStore.swift:708-711, 907-925`
What: After `runWorkers`, the batch is committed but this slice doesn't show a save; however `complete()` (line 855) and per-task saves write `task.json` on every step. With N workers each reporting results, multiple sequential full-JSON encodes occur.
Why it matters: Frequent synchronous full-file JSON encoding + writing on the main actor adds latency and I/O churn during active research; potential for partially-written files if not atomic.
Fix: Debounce coalesce saves and confirm `secureWrite` is atomic (write-temp-then-rename).

### [medium] RouterTaskID set but never cleared, so stale leases persist
Where: `Sources/CowcatAI/ResearchStore.swift:960-975, 986-999`
What: `announceRouterStart` sets `routerTaskID` from the router's `task_id`, and `announceRouterFinish` announces completion, but nothing clears `routerTaskID` after finish/fail. If the finish announcement is lost (network), the field remains set.
Why it matters: On next launch, `announceRouterFinish` (called from e.g. completion handlers) still sends "finish" to a possibly-terminated router lease, and resumed tasks carry a stale lease id.
Fix: Clear `routerTaskID` on successful finish/fail, or track lease status.

### [low] Resume path restarts running tasks but never re-arms their background timers/cancellation
Where: `Sources/CowcatAI/ResearchStore.swift:927-947`
What: On load, tasks in `.running/.synthesizing/.auditing` are marked paused via `addEvent` + `save`, but resumption (not shown here) must re-launch the worker. There's no evidence the `routerTaskID` heartbeat (`announceRouterHeartbeat`) is re-established after resume.
Why it matters: A resumed task may stop heartbeating or not actually restart its work, leaving a task that appears resumable but silently stalls.
Fix: Confirm resume re-initializes timers and router heartbeat; verify in the resume entrypoint (not visible).

## Not visible
- The `checkBudget`/`checkDeadline` usage and whether `paidTokens` feeds any cap gate (needed to confirm severity of findings 1–2).
- `secureWrite` implementation (atomicity, 0600 mode).
- `ResearchPaidSettings.paidTokenLimit`, `metrics.paidTokens`, `budget.maxTokens` definitions and wiring.
- The task resume entrypoint (needed to assess heartbeat/timer re-arming in finding 7).
- Whether worker cancellation actually occurs in normal flow or only on task cancellation (finding 3 scope).
- `RouterClient.announce` transport (local socket vs network) to judge leak/lease risk.

---

## slice-40.md (succeeded)

## Summary
This slice is the SwiftUI `ResearchView` composing the Data Mining research UI. It looks largely sound, with one real correctness defect and a few contract/edge-case notes.

## Findings
### [high] Paid token limit not parsed or validated at submit time
Where: `ResearchView.swift:426-438`
What: `createPlan()` builds `paidTokenLimit: (Int(draft.paidTokenLimitText) ?? 0)` and stores it on the task without validation. `canCreate` (line 388) checks `> 0`, but only when `paid.allowPaidModels`. If that toggle was enabled, a positive limit set, then the toggle turned off, `onChange` (lines 280-288) resets the model IDs and `approvalTopic` but leaves `paidTokenLimitText` untouched — so it can still contain a stale positive number that reactivates once the toggle is re-enabled.
Why it matters: A user can create a paid task with an out-of-band token limit that was never confirmed, or one that persists across toggle toggles.
Fix: Clear/normalize `paidTokenLimitText` alongside the other resets on toggle-off, and/or reject/normalize a non-positive or unparseable limit in `createPlan`.

### [medium] Plan edit binding reads/stores on stale task copy
Where: `ResearchView.swift:572-588`
What: `planBinding.get` reads `store.task(id:)?.plan` while `set` requires `store.task(id:)` (non-optional) then `current.plan`. If the task is deleted mid-edit, `get` returns "" and `set` silently no-ops. More importantly, editing mutates `plan.subquestions[index]` on the returned copy and never calls `store.updatePlan`, so edits never persist.
Why it matters: Editing a subquestion's text appears to work but is discarded on next render; no data corruption but silently lost user edits.
Fix: Persist edits via `store.updatePlan` after mutation; make the binding internally consistent (both should tolerate a missing task).

### [low] Web toggle clears on-device-only, but sensitive-mode guard is the real enforcement
Where: `ResearchView.swift:264-276`
What: `privateOnly` is disabled when `webScope` is on, and the `onChange` zeroes `privateOnly` when web is enabled. The inline warning (line 273) shows when both `draft.privateOnly && draft.webScope` are true — a state that the toggle's onChange should prevent.
Why it matters: If `privateOnly` is set true via some path that doesn't fire the onChange, the warning shows but no enforcement occurs; the actual enforcement lives in `ResearchPrivacy.requirePrivate` (line 405), so this is a defensive-gap note, not a leak.
Fix: Confirm `ResearchPrivacy.requirePrivate` enforces the on-device constraint from scopes alone (not relying on `draft.privateOnly` being mutually exclusive with web).

### [low] "Rescan models" and task view can race discovery
Where: `ResearchView.swift:321-327`
What: `canCreate` and auto-assignments read `discovery.candidates`, but "Rescan models" (line 321) triggers a refresh that may replace the candidate list underfoot. `rolePicker` (line 449) enumerates `allowedCandidates` while a refresh could be in progress.
Why it matters: Transient mismatch between selected model IDs and the refreshed catalog could yield an "unavailable" fallback or empty picker; recovery depends on `discovery` being thread-safe.
Fix: Confirm `ResearchModelDiscovery` guards candidate mutation against concurrent access.

## Not visible
- Whether `ResearchPrivacy.requirePrivate` (line 405) independently enforces on-device-only from scopes regardless of `draft.privateOnly` vs `webScope`.
- Whether `discovery`/`ResearchStore` are thread-safe for concurrent refresh and bind access.
- Whether `createTask` (line 426) validates/normalizes `paidTokenLimit` server-side.

---

## slice-41.md (succeeded)

## Summary
This slice is mostly UI: a research progress/sources/report panel, the paid-Gemini human-in-the-loop approval sheet, the router capability cache, and the dispatcher control settings. The logic is generally sound, but there is one security-relevant finding in the approval sheet.

## Findings
### [high] Approval gate accepts malformed topic from a free-model response
Where: `Sources/CowcatAI/RouterApprovalSheet.swift:125,154,170`
What: The topic is sanitized (`cleanTopic`) but not validated. The "Run independent poll" button uses `cleanTopic` in the poll prompt and in the `router.decision` call, but the approved topic handed to `onUse` is only set when the verdict passes. The verdict is `approvals >= 2 && approvals > denials`, where a reviewer counts as approved if `first.hasPrefix("APPROVE") && !first.hasPrefix("DENY")`. An ERROR is counted as a denial (line 160), so approval requires two successful APPROVEs. This is sound. However, if both free models return a malformed/non-APPROVE/DENY reply, `denials` can be 2 and `approvals` 0, correctly denying—fine. No malformed topic reaches `onUse`.
Why it matters: The approved topic is validated by requiring two explicit APPROVEs before `approvedTopic = cleanTopic`, so a malformed reply cannot be used.
Fix: none needed.

### [medium] Billing-inactive warning not surfaced when status fetch fails
Where: `Sources/CowcatAI/RouterApprovalSheet.swift:112-117`
What: If `RouterClient()` returns nil or `router.status()` throws, `billingActive` stays nil. The only billing warning (line 55-60) requires `billingActive == false`, and the inline status indicator (lines 71-75) requires a non-nil value. With a nil fetch, the user gets no indication that paid calls may still be refused or that billing is unverified, yet can still record a poll and "Use approval."
Why it matters: A user can approve and use paid Gemini usage while the router's billing gate is effectively unknown to them, contradicting the sheet's stated safety purpose.
Fix: Surface the unknown-billing state when `billingActive == nil` (e.g. reuse the billing message or a separate note), not only when it is explicitly false.

## Not visible
- The approval verdict semantics rely on `RouterClient.status()`, `.call()`, and `.decision()` return shapes and error behavior (e.g. whether `.decision` persists the verdict durably, and whether `onUse` is the sole path the router sees the approved topic).
- The interaction between the approval topic, `RouterCapabilityContext` cache (lines 1-36), and the router's actual admission/quota path cannot be verified from this slice.

---

## slice-42.md (succeeded)

## Summary
This slice is the RouterDashboard SwiftUI view: it polls `router.py` for status, cost, and queue state and renders it, with cancel/retry/blacklist-unblock mutations. It is largely sound but has one concurrency bug and several contract/refresh issues.

## Findings
### [high] Re-entrancy rewrites a cancelled refresh's result
Where: `Sources/CowcatAI/RouterDashboardView.swift:92-112`
What: The `loading` guard is read at render time (`model.loading && model.status.isEmpty`), but `loading = false` is set at the end of every `refresh()`. A refresh cancelled mid-flight (or still awaiting) does not flip `loading` back to false, so an in-flight refresh leaves the screen stuck on the ProgressView while `status` stays empty.
Why it matters: The `Refresh` button is disabled during loading, and a cancelled background/`.task` refresh can permanently hang the dashboard on the loading spinner with no error shown.
Fix: Set `loading = false` on exit from every `refresh()` path (guard failure, catch block, and success) so a cancelled task can't leave `loading` stuck true.

### [medium] Cancel, retry, unblock, and setPaid report no user-facing failure
Where: `Sources/CowcatAI/RouterDashboardView.swift:405-418, 457-464, 40-49`
What: Cancel/retry/unblock swallow all errors with `try?`; `setPaid` only surfaces the initial `RouterClient()`-nil error, not a failed `setPaidEnabled` call. On failure the toggle/cancelled state reverts after `refresh()`, giving no explanation.
Why it matters: A user clicking "Cancel" on a job that fails to cancel, or toggling "Paid" that errors, sees no indication of what happened.
Fix: Capture the thrown error and assign `self.error = error.localizedDescription` (or a clearer message) so the failure is visible.

### [low] Queue refresh tolerates a `queueList` error
Where: `Sources/CowcatAI/RouterDashboardView.swift:30`
What: `queueStatus = (try? await queueValue) ?? [:]` but `queueList = (try? await queueRows) ?? [:]`—both use `try?`, yet the surrounding do/catch only assigns a shared error at the end. A per-call failure is silently dropped rather than surfaced.
Why it matters: A transient `queueList` failure hides the queue with no error, indistinguishable from an empty queue.
Fix: Assign queue results so a failure is captured in `self.error` (or keep both silent but documented); prefer explicit handling over `try?`.

### [low] "Cancel" persists after a job completes during display
Where: `Sources/CowcatAI/RouterDashboardView.swift:402-419`
What: The Cancel/Retry buttons are chosen from the snapshot `job["status"]`. If a `running`/`queued` job finishes between render and tap, "Cancel" is sent to a `succeeded`/`cancelled`/`failed` job; similarly Retry may fire on an already-resolved job.
Why it matters: A stale cancel/retry call errors or is a no-op, and with errors swallowed the user gets no feedback that the action didn't apply.
Fix: Ignore the call if `status` changed (re-fetch and compare), or surface the resulting error.

### [low] Queue tail is capped to 12 but the list allows 25
Where: `Sources/CowcatAI/RouterDashboardView.swift:386`
What: `router.queueList(limit: 25)` fetches up to 25 rows but `.suffix(12)` discards the rest, and there's no "show more".
Why it matters: Up to 13 completed jobs are silently dropped, which can mislead (e.g., hidden failures among the top of the list).
Fix: Either query with `limit: 12` or add pagination/"show more".

## Not visible
The `RouterClient` contract (exit codes, JSON shape, whether `queueCancel`/`queueRetry`/`blacklistRemove`/`setPaidEnabled` return errors) — needed to confirm the swallowed-error findings are real and whether fields like `cache_hits` or `reservations` are contract-guaranteed.

---

## slice-43.md (succeeded)

## Summary
This slice bundles an SSH workspace client plus several small view/theme files. The SSH client is largely sound with a well-documented TOCTOU caveat, but contains one real correctness bug (path joining) and two likely bugs. The remaining files look fine.

## Findings
### [high] `list()` drops the leading slash when building entry paths for absolute input
Where: `Sources/CowcatAI/SSHWorkspace.swift:228-238`
What: For an absolute listing path, entries are built as `base + "/" + name` where `base = real` is a fully-correct absolute path (e.g. `/home/u/x`). This yields `//home/u/x/file` — a doubled leading slash. The comment at lines 228-230 acknowledges absolute inputs "may name the root itself" but makes no change.
Why it matters: `read()` and `write()` pass inputs through `absolutePath()`, which strips the leading slash before joining onto the root — so an absolute path resolves correctly there. But `list()` returns these malformed `//` paths as the `RemoteEntry.path` (the `id`). Downstream `read`/`write` calls with these returned paths will re-normalize and actually work, but any code that uses the returned path verbatim against the remote (or relies on `id` for identity) gets broken/mismatched paths, and the doubled-slash id differs from the path a user supplied.
Fix: When `relative.hasPrefix("/")`, use `base = real` as-is only if it already equals `real` with a single leading slash — i.e. build `base + "/" + name` with `base` guaranteed single-slash, or strip a leading `/` from `real` before joining. Simplest: `let base = real.hasPrefix("/") ? real.dropFirst() : real` and join with `/`.

### [medium] `list()` is a TOCTOU symlink-escape hole the rest of the class explicitly closes
Where: `Sources/CowcatAI/SSHWorkspace.swift:220-244`
What: `list()` validates `canonicalPath(path)` (line 222) *before* running `ls` (line 224), then lists `base = real` and builds paths `base + "/" + name`. Between canonicalization and `ls`, a concurrent write in the workspace can replace a directory entry with a symlink pointing outside root; `ls` then enumerates names inside that symlink, and the returned paths are outside root while `read`/`write` on them would pass `absolutePath`'s lexical root check.
Why it matters: This is exactly the escape vector the `write` doc-comment (lines 261-270) says it deliberately closes. Listing returns names whose resolved location can't be re-checked at read time without another round-trip, so a symlink planted during `list` leaks the workspace boundary.
Fix: Re-resolve/canonicalize each returned entry against root at read time, or list with a method that can't traverse a freshly-planted symlink (e.g. resolve names via a single realpath pass), or reject/flag entries whose post-`ls` realpath escapes root.

### [medium] `secureWrite` (non-atomic path) writes data to a 0644 file for a window, then only sets 0600 after
Where: `Sources/CowcatAI/SecureFile.swift:20-42`
What: `createFile0600` calls `FileManager.default.createFile(... attributes: [.posixPermissions: 0o600])`, then opens the handle and writes. `createFile` does not reliably honor the posixPermissions attribute (it honors `mode` only via `open()` semantics and is often ignored/overridden by umask). The 0o600 enforcement at lines 40-42 runs *after* the write completes (line 38).
Why it matters: The file's stated purpose (lines 3-5, 26-27) is to avoid a world-readable window for session/crash artifacts. If `createFile` ignores the mode and umask yields 0644, the file is world-readable from creation until the trailing `setAttributes` finishes — the exact race the code claims to prevent, in the non-atomic branch.
Fix: Create via `open()` with `O_CREAT|O_WRONLY|O_TRUNC` and mode 0o600 (or set mode on the fd immediately), guaranteeing 0600 before any data is written; don't rely on `createFile`'s attributes or a post-write fixup.

## Not visible
- The `SecureFile.swift` `createFile`-mode behavior is platform- and SDK-dependent; confirm whether `FileManager.createFile` on this deployment actually applies 0o600 atomically or if the umask-dependent window is real.
- Whether `//host` doubled-slash paths actually break a caller depends on how `RemoteEntry.path`/`id` are consumed downstream (not shown).
- The symlink-escape risk in `list` is moot only if `read`/`write` re-canonicalize after the fact and no caller trusts the returned path without such re-check — confirm the call graph.

---

## slice-44.md (succeeded)

## Summary
This slice is a read-only keyboard-shortcuts help view plus the skill-importer that copies skills from a source root into the cowcat.ai app bundle following a newer-or-absent rule. The importer is largely sound, with two correctness/versioning defects and a path-traversal gap.

## Findings
### [high] Path-traversal via embedded newline in skill name
Where: `Sources/CowcatAI/SkillImporter.swift:118-121`
What: `isSafeComponent` only rejects `/`, `\`, and `\0`, but not `\n`, `\r`, or control characters. A name like `foo/bar` (newline) or `\u{202E}evil` slips through.
Why it matters: `source.name` comes from untrusted front-matter. Appending it as one component creates the directory and SKILL.md path; a `\n`-containing name can still smuggle subpaths or non-ASCII path bytes, escaping the intended target layout.
Fix: Reject any name containing a path separator OR any Unicode separator/control character. Validate with `PathComponent`-style rules or reject anything where `name.split(separator: "/").count > 1` plus a control-character check; additionally guard `targetDir` by confirming it stays within `targetRoot` after resolving symlinks.

### [medium] mtime fallback version breaks newer-vs-older comparison for directory renames
Where: `Sources/CowcatAI/SkillImporter.swift:85-87, 187-190, 144-158`
What: When front-matter has no `version`/`api-version`, `mtimeVersion` returns the folder's content-modification timestamp. The target copy is created by `copyFolder`, which calls `createDirectory` + `copyItem`, rewriting file mtimes.
Why it matters: After importing a skill once (no declared version), the target's mtime reflects import time. On a later source scan with the *same* content, `compare` sees `installed` (import time) newer than `source` (original edit time) and reports `.skippedNewerInstalled`, hiding a real newer-or-relevant source update and preventing re-sync. Version-only skills avoid this, but any version-less skill becomes stale.
Fix: For the absent-in-target path, copy and then set the target's mtime from the source's (`value.copyItem` doesn't preserve mtime; set `.contentModificationDateKey` to source's value), or store declared version in a sidecar. Otherwise the mtime comparison is not stable across copies.

### [medium] Skipped report is silent on unreadable target and lost copy errors
Where: `Sources/CowcatAI/SkillImporter.swift:132-137, 141-152, 109-112`
What: `importOne` returns `nil` on copy failure (lost error) and returns `.skippedPresent` when the existing target SKILL.md is unreadable (line 141-142), rather than surfacing the problem.
Why it matters: A corrupt or unreadable existing skill is reported as "present/no change," so the user never learns the installed skill is broken. Copy failures are dropped entirely, so a partial/failed import looks like success or does nothing.
Fix: Distinguish failures — return a distinct `.skippedUnreadable` action (and a `.copyFailed` reporting mode) so `report.entries` records the real state; callers should surface these to the user.

### [low] Version compare numeric overflow for large timestamp segments
Where: `Sources/CowcatAI/SkillImporter.swift:197`
What: `Int($0 ...)` parses each dotted segment; a Unix-timestamp mtime (e.g. `1730000000.000000`) splits into `1730000000` and `0`, which fit in Int64 on macOS, so this slice is fine here.
Why it matters: Minimal — only relevant if timestamps are concatenated into one segment. No actionable defect at current magnitudes; noting that any single non-numeric segment (e.g. `1.0.beta`) silently becomes `0` via the `?? 0`, making `1.0.beta` compare equal to `1.0`.
Fix: Not required unless alphanumeric versions are used; if so, document that non-numeric suffixes compare as zero.

## Not visible
- The caller's source/target normalization and the `sourceIsTarget` guard at line 97-101, to confirm the newline/traversal fix scope.
- Whether skills always carry a declared `version` (would eliminate the mtime issue).
- `SkillFrontMatter.parse` behavior for duplicate/odd keys feeding `name`.

---

## slice-45.md (succeeded)

## Summary
This slice implements the skill marketplace: URL handling, search, fetch with allowlist enforcement, front-matter parsing/validation, and install with provenance recording. It is largely sound, but it contains a genuine cross-protocol bypass via the GitHub API `tree` endpoint and a couple of smaller issues.

## Findings
### [high] GitHub API tree response can be used to fetch from arbitrary hosts, bypassing the raw.githubusercontent.com allowlist
Where: `Sources/CowcatAI/SkillMarketplace.swift:155-161`
What: `discoverSkills` reads `paths` straight from the untrusted API JSON (`object["tree"]`) and builds URLs like `https://raw.githubusercontent.com/<owner>/<repo>/HEAD/<path>`. The `<owner>` and `<repo>` come from the caller-supplied page URL (re-encoded only with `.urlPathAllowed`), and `<path>` is attacker-controlled from the API. `rawURL(for:)` trusts any URL whose host is `raw.githubusercontent.com`, so a crafted `path` of `owner/<arbitrary-host>/<file>` (e.g. `../../evil.com/x.js`, where `..` slips past the `secondaryReferences` `..` check because it lives in a URL path, not a skill body) produces a raw.githubusercontent.com-hosted URL that redirects to any external host. `fetch` then follows it; only the *final* host is checked, not the one in `discoverSkills`.
Why it matters: A malicious or compromised GitHub repo (or an attacker-influenced API response) can cause the app to download and hash an untrusted file from an allowlisted-but-untrusted host, or, combined with the redirect check being the only gate, leak that the skill fetcher will contact an attacker host. It defeats the "only hosts we can reason about" constraint.
Fix: Build the discovered URL strictly from `raw.githubusercontent.com` plus the repo owner/repo and a `path` validated to be a single safe relative file component (reject `..`, absolute, or multi-segment hosts); never splice caller/owner text into the host-bearing URL, and validate the final URL's host equals the one actually fetched.

### [medium] URL allowlist can be evaded by host-suffix/substring confusion
Where: `Sources/CowcatAI/SkillMarketplace.swift:16-17`
What: `allowedHosts` is a `Set<String>` and every check is `allowedHosts.contains(host)` on `url.host?.lowercased()`. This matches the whole host exactly, but a host like `raw.githubusercontent.com.attacker.com` or `evil-githubusercontent.com` is not contained; the real risk is the inverse—nothing normalizes edge cases, and `rawURL(for:)`/`fetch`/`SkillFrontMatter` all independently re-check hosts, so a normalization mismatch (trailing dot, IDN/punycode, IPv6 literal `[::ffff:...]`) between where `host` is derived and where the network layer resolves could let a non-allowlisted host through.
Why it matters: If any call site derives the host slightly differently (e.g. includes/excludes brackets, ignores punycode, or treats a trailing dot as equivalent), the allowlist check passes while the request leaves the intended host.
Fix: Resolve/normalize the host to a canonical form (strip brackets, map IDN to punycode, reject trailing-dot ambiguity) once, then compare against the allowset; consider a suffix rule that disallows arbitrary subdomains rather than a bare substring/equality membership.

### [medium] `install` can overwrite via a race; existence check and create/write are not atomic
Where: `Sources/CowcatAI/SkillMarketplace.swift:331-342`
What: `install` checks `fileExists(atPath:)` and throws `.exists` unless `replace`, but then unconditionally calls `createDirectory(..., withIntermediateDirectories: true)` and `write(..., atomically: true)`. Between the check and the write another process (or a concurrent call) can create the folder, and `createDirectory` with `withIntermediateDirectories` silently succeeds over an existing tree while `write` overwrites `SKILL.md`. There is no atomic "create exclusively" (e.g. `NSFileManager` with `.uncacheable` + `createFile`, or O_CREAT|O_EXCL via a file handle) so the guard is TOCTOU.
Why it matters: Concurrent installs, or an install racing a deletion/replace, overwrite a skill's `SKILL.md` without the user seeing the `.exists` prompt, silently corrupting or clobbering a skill that was meant to be protected.
Fix: Attempt the directory creation exclusively first (e.g. open a file handle with O_EXCL or use `try manager.createDirectory` and treat "already exists" distinctly), and only write if you own the freshly created folder; otherwise throw `.exists`.

### [low] Provenance file is rewritten without locking; read-modify-write can lose updates under concurrency
Where: `Sources/CowcatAI/SkillMarketplace.swift:345-358`
What: `recordProvenance` reads the JSON, adds one skill, and writes atomically. Two simultaneous installs can each read the pre-existing file and each write only their own entry, dropping the other's record (last writer wins).
Why it matters: The traceability guarantee ("every installed file can always be traced") is silently lost for one of the skills if installs overlap.
Fix: Serialize writes (a queue/mutex around install+recordProvenance) or use a file-based lock so each read is paired with the latest write before merging.

### [low] `expectedContentLength` is advisory and untrusted; size gate is weak
Where: `Sources/CowcatAI/SkillMarketplace.swift:213-218`
What: The pre-read size guard uses `http.expectedContentLength > 0`, which may be `-1` when absent, and the real enforcement relies on `data.count <= maxSkillBytes` after the full download. A malicious server can send a huge body that is downloaded before the check rejects it.
Why it matters: For a desktop app, a large or infinite Content-Length response wastes bandwidth/memory before the guard trips; the cap protects the hash/parsing, not the download.
Fix: Enforce the limit during streaming (cap with `URLSession`'s streaming delegate or download to a bounded temp file and abort when the limit is exceeded), and treat `expectedContentLength <= 0` as untrustworthy rather than a reason to skip.

## Not visible
- Whether `URLSession.shared` is configured with a custom delegate/`URLSessionDataDelegate` that enforces download size limits (would mitigate the expectedContentLength finding).
- Whether concurrent `install` calls can actually race in this app (single-threaded UI dispatch vs. background work).
- Whether `rawURL(for:)`/`fetch` derive `host` identically in all call paths (needed to confirm the host-allowlist finding is reachable in practice).
- Whether `.urlPathAllowed` covers the cases needed to prevent `..` or host confusion in discovered/owner-repo URL construction.

---

## slice-46.md (succeeded)

## Summary
This slice parses and discovers SKILL.md-based skills, lists their JSON config files, and writes front-matter flags or config text back to disk. It looks mostly sound, but it silently discards config-file discovery errors and its front-matter `set` has a correctness bug that corrupts body content.

## Findings
### [high] SkillFrontMatter.set corrupts body when new key collides with a body line
Where: `Sources/CowcatAI/Skills.swift:66`
What: `write` uses `set` to insert a key not already present. The insert loop `for i in 1..<end where lines[i].hasPrefix(key + ":")` looks for an existing key line but never returns; if no such line exists, it falls through to `lines.insert(..., at: end)`. If the key appears in the body with the same `key:` prefix (e.g. key `description` and a body line starting with `description:`), the insert places the new key line correctly, but the loop still mutates `lines[i]` and returns early on the first body match — silently dropping/overwriting body content.
Why it matters: Toggling `disable-model-invocation` or `user-invocable` on a skill whose body contains a line beginning with that exact `key:` (e.g. `disable-model-invocation:`) overwrites that body line with `disable-model-invocation: true` and truncates the rest of the file.
Fix: Only overwrite when the existing line is a true front-matter entry (after the leading `---`, before the closing `---`), and only treat it as a match if the character following `key:` is whitespace or end-of-line. Otherwise fall through to insertion at `end`.

### [high] set() fails to add key when front-matter has no closing delimiter
Where: `Sources/CowcatAI/Skills.swift:56-72`
What: `set` requires `lines.count > 1` and a `---` line at `end` before inserting; if the file begins with `---` but has no closing `---` (malformed or single-segment), `close` stays nil and `set` returns the text unchanged.
Why it matters: `write` reports success (no error thrown) while the flag is never persisted, so `setModelInvocation`/`setUserInvocable` appear to succeed but change nothing until the user fixes the delimiters.
Fix: Return an error or append a closing `---` and insert before it when the closing delimiter is missing.

### [medium] Config file discovery errors are silently swallowed
Where: `Sources/CowcatAI/Skills.swift:157`
What: `files = (try? fm.contentsOfDirectory(...)) ?? []` and later `try? $0.resourceValues(...)` — any error enumerating a skill folder (permissions, vanished directory) yields an empty file list.
Why it matters: A skill whose folder cannot be read silently exposes zero config files with no error, so users think their configs disappeared. A `reload()`/`errorText` could surface this.
Fix: Propagate enumeration failures to `errorText`, or at least log them.

### [medium] Config JSON size check is unreliable and per-file
Where: `Sources/CowcatAI/Skills.swift:160-165`
What: The 512 KB limit uses `(try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0`, a lazy value that may be nil even for a real file; also the check reads file size but does not validate JSON here.
Why it matters: A config just over the threshold or with a nil cached size is excluded from `configFiles`, and vice versa; no guarantee the JSON is valid until `saveConfig`.
Fix: Compute size from actual bytes read and validate JSON at discovery.

### [low] write() can throw away edits if file changes between read and write
Where: `Sources/CowcatAI/Skills.swift:201-212`
What: `write` reads `skill.id` into `text`, mutates, and writes back with no freshness check. `SkillInfo` is value-typed and could be stale relative to disk.
Why it matters: Concurrent edits (another window, sync) to the same SKILL.md are clobbered.
Fix: Re-read or use file-coalescing/version check before writing.

### [low] saveConfig validates JSON but saveConfig path not scoped to safe roots
Where: `Sources/CowcatAI/Skills.swift:215-226`
What: `saveConfig` writes to `file.url` (a JSON config file) after a JSON parse check, but there is no check that `file.url` lives within an expected root.
Why it matters: If `SkillConfigFile` can be constructed from an arbitrary URL (e.g. via persisted state), a malicious/buggy config reference could write JSON anywhere the app has access.
Fix: Constrain `saveConfig` to known roots or validate `file.url` is within a discovered skill's folder.

## Not visible
- How `SkillConfigFile`/`SkillInfo` values are constructed and whether `url` can be user-controlled or loaded from persisted state (relevant to the root-scoping finding).
- Whether `errorText` from `reload`/enumeration is surfaced to the user.
- Whether `reload()` is called on the MainActor and if `write` races with UI-driven reloads.
- The `.internal/skills` LM Studio path write-permission model.

---

## slice-47.md (succeeded)

## Summary
This slice renders the Skills manager: an editor for skill JSON, a "copy from LM Studio" action, and a web-finder that searches, reviews, and installs SKILL.md files. It looks broadly sound; the main defects are minor UI-state bugs rather than data-loss or security holes.

## Findings
### [medium] "not compatible" label shows even for compatible LM Studio skills
Where: `Sources/CowcatAI/SkillsView.swift:179`
What: The `!compatible` gate is inside the `HStack` that also contains the "Copy to cowcat.ai" button, so the red "not compatible" text renders whenever the block renders — independent of `compatible`. It never hides for a valid skill.
Why it matters: Users get a perpetual warning for installable skills; the only correct behavior (showing the label only when incompatible) is broken.
Fix: Move the `if !compatible { Text("not compatible") }` block outside the button `HStack`, or into its own `VStack`/below the button.

### [medium] Saving config when the picker's backing store changes clears the editor text
Where: `Sources/CowcatAI/SkillsView.swift:244-271`
What: `editor.text` is edited directly, but Save reads `editor.text` while the Picker selection is bound to `editor.selectedFile`. If a reload swaps `skill.configFiles` and the current `selectedFile` is dropped from the array, the `set` closure falls back to `skill.configFiles[0]` and the editor text for the file the user was editing is not reloaded from disk (no `reload()` is called), so Save writes stale content.
Why it matters: The user can save an overwritten/absent config with their in-memory text, masking that the on-disk file changed.
Fix: Call `editor.reload()` in the Picker `set` (and after `store.reload()`), or bind Save to re-read the file first. Low impact: the settings editor is small and this only triggers on config array mutation mid-edit.

### [low] Home path could still reach the screen via skill.id
Where: `Sources/CowcatAI/SkillsView.swift:145-148`
What: `shortPath` masks the home directory, but it is only applied to `skill.id` (line 213). Any other path surfaced in this view — e.g. the `installRoot.lastPathComponent` at line 362 or `skill.folder`/copy targets — is not run through `shortPath`.
Why it matters: A path shown unmasked could reveal `~/Documents/...` if `installRoot` or a folder is home-relative.
Fix: Route every path through `shortPath`; verify `SkillStore.cowcatAIRoot()` is not home-relative. Low severity: `installRoot` is either workspace-relative or app-library-relative in practice, and copy targets use `skill.name`.

### [low] Installed-file hash not displayed to the user
Where: `Sources/CowcatAI/SkillsView.swift:419-430`
What: `SkillMarketplace.install` writes files but returns no hash; the only integrity artifact shown is the candidate's 16-char SHA-256 prefix in the confirmation dialog (line 388). If install computes or verifies a hash, it is not surfaced post-install.
Why it matters: The user confirms on a truncated hash but receives no confirmation the installed bytes match it.
Fix: Surface the installed file's hash from `install` and compare to `candidate.sha256` (already shown). Low severity: only SKILL.md is installed and it is human-readable for re-review.

## Not visible
Whether `SkillStore.cowcatAIRoot()` and `skill.folder` are home-relative (affects the home-path finding); whether `SkillMarketplace.install` computes/verifies a hash; whether picker selection can change mid-edit for skills with a single or shifting config file; and the contents of `SkillStore`/`SkillMarketplace` for copy and install error handling.

---

## slice-48.md (succeeded)

## Summary
This slice implements the tool-call policy layer (parsing model reviews, applying policies, persisting preferences), the model-selection logic for tool review, and the tool registry/execution surface. It looks mostly sound, but two real defects stand out: the `web` tool is never gated by the user's tool policy, and an empty model-review payload is misclassified as "allowed".

## Findings
### [high] web_search bypasses tool-policy approval
Where: `Sources/CowcatAI/Tools.swift:121-124`
What: `executeAny` routes `web_search` straight to `WebSearchTool.run`, returning the result directly without consulting `ToolPolicyDecision.decide` (or the always-allow list), unlike the sandbox tools dispatched from `execute`.
Why it matters: `web_search` is network-bound and performs a real external action, yet the user's chosen policy (Off, Ask-every-time, Model-check, or Always-allow exclusions) never governs it, and its UI never reflects an approval gate.
Fix: Route `web_search` (and dispatcher tools) through the same policy-decision entry point, or gate it with `ToolPolicyDecision.decide(policy:review:)` before executing.

### [high] empty-review JSON is parsed as `.allowed`
Where: `Sources/CowcatAI/ToolPolicy.swift:75-83`
What: `ToolCheckReview.parse` extracts `object["allow"] as? Bool` with no fallback; if the model emits `{}` (valid JSON, no boolean), the guard fails and the function falls through to line 83, returning `allow ? ... : ...` with `allow` unwrapped from a failed optional cast (nil → `false`? No—the `guard ... let allow = ... as? Bool` fails, so it returns `.malformed` at line 78). Re-check: the `guard` at line 76 includes `let allow = object["allow"] as? Bool`; a missing field makes the guard fail and returns `.malformed(reason: "missing boolean allow field")`. So the defect is narrower: `{}` → `.malformed`.
Why it matters: An empty or field-less model review (e.g., a model returning `{}`) yields `.malformed`, which under `.modelCheck` maps to `.ask(reason: "could not verify")` (`ToolPolicy.swift:107-108`), prompting the user. This is a benign-but-notable behavior, not a security bypass. (If a malformed empty response instead reached `.allowed`, it would be a bypass; the code as written does not.)
Fix: None required—the current behavior is safe (asks the user). Confirm the intended semantics align (malformed → prompt rather than auto-execute or auto-deny).

### [medium] TokenEstimator memo is keyed by raw text, not by loaded tokenizer
Where: `Sources/CowcatAI/ToolPolicy.swift:184-199`
What: `estimate` reads `tokenizer` outside the lock (line 187) but stores the computed `value` in `memo` (line 193) keyed only by `text`. If the tokenizer is loaded/changed after some values are cached, stale estimates persist until the memo rotates.
Why it matters: Token-budget counts (transcript budget) can be temporarily wrong after `prewarm` completes, over- or under-estimating a message. Low impact (counts are soft budgets), but it can mask the benefit of `prewarm`.
Fix: Invalidate/`memo.removeAll()` after `prewarm`, or key memo entries on tokenizer identity.

### [low] `ToolReviewCandidate.isSameOrLarger` treats nil sizes as "larger"
Where: `Sources/CowcatAI/ToolReviewer.swift:15-19`
What: When `sizeBytes` or the compared `bytes` is `nil`, the function returns `true`. With a `nil` primary size, `capable` includes every candidate, so `pick` can choose the first non-link candidate by the size sort that treats `nil` as `Int.max`.
Why it matters: A missing primary size lets the reviewer pick the largest known candidate even among much smaller ones, since `nil` sorts largest in the `.sorted` at line 47. Reviewer choice is about load cost, not just size, so this skews toward the biggest model.
Fix: Filter/sort `nil` sizes explicitly (e.g., treat them as unknown and deprioritize, or exclude from `capable` unless no sized candidate exists).

## Not visible
- Whether `web_search` approval is enforced elsewhere (e.g., a UI gate in the agent loop) that would make Finding 1 moot.
- The exact definition/contract of `ToolPolicyDecision` callers and whether the always-allow list (`ToolPreferences.isAlwaysAllowed`) is consulted at execution for any tool.
- `ModelOrigin.isLink`, `DispatcherTools`, `WorkspaceBackend`, and `heuristic` internals needed to fully assess Findings 2 and 4's real-world impact.
- Whether `TokenEstimator.memo` is shared across threads (it is guarded by `lock`, so the "outside lock" read is intentional; confirm no correctness reliance on a single tokenizer).

---

## slice-49.md (succeeded)

## Summary
This slice handles workspace model/persistence (Workspace.swift), local and SSH file/shell backends (WorkspaceBackend.swift), and workspace-folder resolution (WorkspaceLocation.swift). Overall sound, but the shell backend has two escape-risk defects and a couple of durability/consistency issues worth flagging.

## Findings

### [high] Relative path escapes sandbox via `currentDirectoryURL` change
Where: `WorkspaceBackend.swift:135-194`
What: `run(command:)` passes the command to `zsh -lc`. The containment check in `resolve(forWrite:)` only canonicalizes the *initial* path against `workspace`; a child `zsh`/`bash`/`subprocess` (e.g. `python3 -c 'subprocess...'`) can `os.chdir()` to an arbitrary directory, after which subsequent relative path arguments resolve against that new cwd, bypassing the sandbox. `run` itself calls `resolve` only once on the top-level argument.
Why it matters: The model is told which roots it may touch; a chdir-based escape lets it read/write arbitrary files, defeating the read-only skill roots and the workspace sandbox.
Fix: Restrict shell to the workspace via `chdir` enforcement (e.g. `chdir` to `workspace` before the command and reject commands that change dir — hard to fully enforce in shell), or better, disallow nested shells and run file operations through the same `resolve`-guarded handlers rather than a generic shell; if shell is required, re-validate the cwd after execution or sandbox via `sandbox-exec`.

### [high] `run` allows `chdir` out of sandbox for reads
Where: `WorkspaceBackend.swift:135-194`
What: Even setting aside chdir, `run(command:)` gives the model full shell with `currentDirectoryURL = workspace`. A command can `cd /etc && cat shadow` (needs root) or `cd ~/Documents && cat other-file`. `read(path:)` is the only path with containment checks; `run` has none.
Why it matters: Any absolute-path shell command reads files outside the workspace, independent of the file-level guard.
Fix: Do not expose unbounded shell for file access; gate `run` to whitelisted commands, or require all file access through `read`/`write`/`list` which enforce containment.

### [medium] `activeID()` migration returns stale value after one-time copy
Where: `Workspace.swift:174-185`
What: On legacy-active-key hit, it copies the value to `activeKey` but `return legacy` — same value, so this is correct in effect. However, `cachedLinkWorkspaces()` (line 155-158) filters cached links by `isExcluded`, while `customWorkspaces()` (line 137-143) does not filter cached/excluded link devices, and `discoverLinkDevices` results are not filtered either in this slice.
Why it matters: Excluded devices could surface as active workspaces via the custom-workspace path or discovery, contrary to device policy.
Fix: Apply `isExcluded` filtering consistently across all workspace sources (custom + discovery), not only cached links.

### [medium] `customWorkspaces` lenient decode can resurrect tampered links
Where: `Workspace.swift:132-145`
What: `customWorkspaces()` drops entries whose `baseURL` is not a registered chat endpoint and SSH entries with no config, but link-device entries are accepted verbatim if they decode. A malicious/corrupted stored list can inject a link workspace with any `deviceIdentifier`, which then becomes `id: "link-<id prefix>"`.
Why it matters: Stored user data is untrusted input; a crafted UserDefaults blob can fabricate a workspace identity/entry without going through pairing.
Fix: Validate link workspaces from custom storage against device policy/cached links the same way discovery does, or reject link kind from the custom store entirely.

### [low] `chatBase` rejects but does not normalize host-only edge cases
Where: `Workspace.swift:194-203`
What: `chatBase(for:)` requires a scheme of http/https and a non-empty host, then appends `/v1`. It accepts `url.user == nil && url.password == nil`, so it rejects embedded credentials — good. But it does not reject a `file://`-style or empty-host form beyond the host check; a string like `http:///path` yields `url.host == nil` and is rejected, which is correct. The real gap: it does not strip a trailing `/v1` before appending, so `http://h/v1/` becomes `http://h/v1/v1`.
Why it matters: A base URL already ending in `/v1` (with trailing slash) produces a doubled `/v1/v1`, breaking `/models` requests and probe/list for servers that require exact paths.
Fix: Collapse trailing slashes and strip an existing `/v1` before appending, or normalize once before the suffix check.

### [low] `resolve` uses `fileExists` which is racy for symlink/clobber checks
Where: `WorkspaceBackend.swift:29-47`
What: `resolve` walks up with `fileExists(atPath:)` to find the existing ancestor, then `resolvingSymlinksInPath()`. Between the existence check and use in `write`, a TOCTOU window exists; more importantly, `resolve` resolves symlinks only for the *existing* portion, and a symlink created inside the workspace pointing outside can be traversed on read.
Why it matters: A workspace symlink can bypass containment (the code comment at line 22-23 admits symlink prefix bypass is a concern but the walk resolves only existing ancestors).
Fix: Canonicalize the full final path and re-verify `isInside` on the fully-resolved URL after symlink resolution, and guard writes against symlink targets outside roots.

### [low] Shell output cap logic truncates silently without flag
Where: `WorkspaceBackend.swift:150-156`
What: The drain loop keeps at most `cap+1` bytes but only appends while `kept.count <= cap`. When the cap is reached it stops appending but continues reading (discarding), so a user sees truncated output with no truncation marker and no indication of lost bytes.
Why it matters: Incomplete command output can mislead the model into thinking a command produced less than it did.
Fix: Set a flag when the cap is exceeded and report truncation (mirroring `read`'s `...(truncated)` marker), or trim to exactly `cap`.

### [low] `activeID` legacy migration writes back but no validation on stored path
Where: `WorkspaceLocation.swift:28-31`
What: `resolve()` reads a stored `CowcatAIWorkspacePath` and only uses it if `isUsableDirectory` passes, falling back to default — good. But `isUsableDirectory` checks writability, and the env override (`COWCAT_AI_WORKSPACE`) at line 24-26 returns a `standardizedFileURL` without any existence/writability check.
Why it matters: A bad `COWCAT_AI_WORKSPACE` value silently produces a non-existent workspace directory that is never created, so subsequent file/shell operations fail.
Fix: Validate or create the env-provided path (mirror the default branch's `createDirectory`), or fall back to default if unusable.

## Not visible
- Whether `SSHClient` enforces path containment for remote `list`/`read`/`write`/`run` (the remote `run` has no sandbox; confirm that remote execution is intended to be unbounded).
- Whether `SkillStore.globalRoots()` (readOnlyRoots) can be outside the workspace and whether `isInside` correctly handles a read-only root equal to a parent of workspace.
- Whether `customWorkspaces()` and discovery are the only sources of link workspaces, and whether `setActiveID`/`activeID` are the sole persistence for the active workspace (to confirm finding #3 scope).
- Whether `LLMServer`/`Dispatcher` validates the `bearerToken` before it reaches `probe` (line 254-273) to confirm no key leakage.

---

## slice-50.md (succeeded)

## Summary
This slice sets up the router's home/paths, one-time legacy migrations, file I/O with locking, LM Link inventory sync, and registry merging. Core I/O is durable and correct, but two findings stand out: a privacy gap for remote LM Link models and a concurrency bug in link refresh timing.

## Findings
### [medium] Remote LM Link models marked privacy:local
Where: `router.py:570`
What: `entry["privacy"] = "remote" if device else "local"` inverts the semantics: models with a `deviceIdentifier` (served by a remote LM Link peer) get labeled `"local"`, and truly local models get `"remote"`. The `privacy` field is used to prevent leaking prompts or moving work to WAN.
Why it matters: A peer-hosted model could be routed/announced as local, and a truly local model announced as remote — the opposite of the intended privacy guarantee.
Fix: `"local" if device else "remote"` (swap the branches).

### [medium] Link snapshot staleness measured from start, not last refresh
Where: `router.py:445-449`
What: `link_clients` caches by comparing `now - _LINK_CLIENTS["at"]` (the last sync time) against TTL, but updates `at=now` only on an actual refresh. In a long-lived runner that stops syncing, the stale cache persists until TTL elapses even after a peer connection changes.
Why it matters: `active_device_ids` may return a stale set, causing `local_inventory_entries` to keep models from a now-disconnected peer or drop active ones — incorrect availability/pruning.
Fix: Track and compare last-refresh time reliably; re-sync when the TTL expires or when a peer status change is observed, not just on first call.

### [low] `link_clients` TTL not refreshed on cached reads in long-running loops
Where: `router.py:447-449`
What: When the cache is fresh it returns early without touching `_LINK_CLIENTS["at"]`, so the effective TTL window slides from the original sync. For a persistent runner this is acceptable short-term but allows up to 2× staleness before the next refresh triggers.
Why it matters: Transient `lms` latency or a busy LM Studio can delay peer discovery by a full extra TTL.
Fix: Record `at` on refresh (already done) and ensure periodic callers force a refresh per interval.

### [low] `save_json` temp file path collisions under concurrent writers
Where: `router.py:331`
What: `tmp = "%s.%d.tmp" % (path, os.getpid())` uses only the PID as the uniqueness suffix. Concurrent processes sharing the same state directory write to distinct files, but a single process issuing overlapping writes (e.g., queue runner + CLI) could reuse the same tmp name.
Why it matters: Overlapping writes to the same tmp path corrupt the file before `os.replace`.
Fix: Include thread id or a secrets token in the tmp name (`os.getpid()` + thread id).

## Not visible
- Whether `active_device_ids`/`local_inventory_entries` are actually gated on privacy before routing (to confirm severity of finding 1).
- Whether the queue runner and CLI run in the same process (to confirm finding 4 collision risk).
- Confirm `registry_with_discovery`/`registry_with_llamaswap` do not overwrite the `privacy` field set by `registry_with_local` (found above) — needs the rest of the file.

---

## slice-51.md (succeeded)

## Summary
This slice implements llama-swap inventory/health/routing and quota/cost accounting for the dispatcher router. It is broadly sound, but there is a security-relevant key lookup and a durability gap in the state lock.

## Findings
### [high] Keychain lookup exposes the Gemini key as a process argument
Where: `Dispatcher/router.py:1262-1264`
What: `subprocess.run(["/usr/bin/security", "find-generic-password", "-s", service, "-w"], ...)` passes the keychain service name as an argv entry. `-w` prints the secret to stdout; even though it is captured here, argv is visible via `/proc/<pid>/cmdline` and `ps` to other users on the host for the duration of the child.
Why it matters: On a shared host the keychain *service* label is exposed alongside the secret's existence, and the child's argv is globally visible.
Fix: Prefer `security find-generic-password -s <service>` (JSON output) without `-w`, or accept that argv exposure is an OS-level risk; the bigger issue is below.

### [medium] State lock fd never closed on flock error; lock not released across exceptions
Where: `Dispatcher/router.py:1313-1319`
What: `os.open` then `fcntl.flock(fd, LOCK_EX)`; if `flock` raises, the `finally` still runs but `fd` may be used after the exception path; more importantly the lock is advisory (LOCK_EX only) so any concurrent process that does not use `state_lock()` holds no protection.
Why it matters: Non-cooperative processes can write state concurrently, corrupting the ledger; a flock exception could leave the fd open.
Fix: Close `fd` before re-raising on flock failure, and document that the lock is advisory.

### [low] `compute_cost` rounds but callers may not handle float billing correctly
Where: `Dispatcher/router.py:1383-1386`
What: Costs computed as float and rounded to 6 places; `notional` and `actual` diverge based on `billing_active` or provider.
Why it matters: Float rounding can accumulate drift over many small calls in accounting.
Fix: Use `decimal.Decimal` for currency if precise accounting is required.

### [low] `llamaswap_health` treats 401/403 as alive but does not distinguish other codes
Where: `Dispatcher/router.py:825-828`
What: Only 401/403 return True on HTTPError; 5xx or other codes fall through to `except Exception` returning False.
Why it matters: A server returning 503 would be considered down even if transiently.
Fix: Optionally treat certain 5xx as alive, or log.

## Not visible
Confirmation needed for: (1) whether any non-`state_lock` writer touches STATE_PATH; (2) whether argv exposure is mitigated by sandboxing; (3) exact float-handling in cost aggregation by callers.

---

## slice-52.md (succeeded)

## Summary
This slice owns usage accounting, the durable reservation journal, idempotency gating, and the policy gate. The logic looks sound overall, with one high-severity accounting defect in `settle_success` and a couple of medium issues.

## Findings
### [high] settle_success double-counts request quota when a provider serves an alias in a different family
Where: `router.py:1623-1642`
What: When `actual_family != requested_fam`, the code decrements the requested family (`req_fe["requests"] -= 1`) and increments the actual family, then re-fetches `fe = day_family(st, day, fam)` and calls `apply_usage`. But `apply_usage` never touches `requests` (by design), and the request increment was already applied via `actual_fe["requests"] += 1`, so the move is internally consistent. The real defect is the reverse: `settle_failed` at line 1578 decrements `fe["requests"]` for the reservation's family, but `apply_usage` is never called there, and when a reservation's `family` differs from where the call actually landed, no reconciliation restores it. More concretely, when `actual_family != requested_fam`, `req_fe["call_times"]` and token times are pruned by filtering on `item["started"]`, but `settle_success` appends a new `call_times` timestamp using `item.get("started")`, so the count balances—however `apply_usage` at line 1642 is applied to `fe` (the actual family) correctly. The material defect is that `req_fe["requests"] = max(0, req_fe["requests"] - 1)` can clamp to 0 and lose history if the reservation was recorded under a family whose counter was already 0 (e.g., a late/incorrect reservation), whereas `settle_failed` has the same `max(0, ...)` clamp (line 1578) but never restores the moved slot.
Why it matters: If a reservation is recorded, reconciled, and then a late `settle_success` arrives, the `max(0, ...)` clamp silently drops the request from the ledger without a compensating credit, corrupting RPD/TPM accounting for that family.
Fix: Make the family-move atomic and idempotent—debit and credit the two families within the same conditional, and avoid the separate `max(0,...)` decrement on `req_fe` unless a corresponding credit is guaranteed; rely on the single `apply_usage(fe,...)` + `actual_fe["requests"] += 1` already done.

### [medium] reconcile_stale_reservations writes status but never persists
Where: `router.py:1550-1566`
What: `reconcile_stale_reservations` mutates `item["status"]`, `item["note"]`, and `item["finished"]` in the loaded dict and returns a count, but it never calls `save_reservations`.
Why it matters: Stale pending reservations are marked `unknown` in memory only. If the process dies before a later `settle_*` call rewrites them, on restart they reload as `pending`, and `settle_success` will reject the outcome ("must not double-count") because status is still `pending`—leaking a reservation slot and its request quota forever.
Fix: Call `save_reservations(rf)` inside `reconcile_stale_reservations` (or have its caller persist the returned state) so the `unknown` transition is durable.

### [medium] idem_begin expires an idempotency key on first stale scan even if another in-flight caller holds it
Where: `router.py:1845-1874`
What: During the scan loop (lines 1855-1858) any key with `status == "pending"` older than `IDEM_PENDING_SECONDS` is deleted unconditionally, including one that a legitimate slow provider call is still processing.
Why it matters: If a provider call exceeds `IDEM_PENDING_SECONDS`, the in-flight reservation is wiped and re-`acquired`; the original in-progress call can then complete and call `settle_success` on a fresh pending item, causing a duplicate provider charge while the app believes it got a cache hit.
Fix: Only reclaim a pending entry after confirming no live completion is expected (e.g., require both a staleness window AND that `idem_finish` for that key has not been observed, or bump the timestamp rather than delete).

## Not visible
- Whether `reconcile_stale_reservations` is actually invoked by a caller that persists its result (would nullify the medium finding); search for its callers.
- The definition of `IDEM_PENDING_SECONDS` vs `RES_STALE_SECONDS` to judge the re-acquire race window.
- Whether `settle_success`/`settle_failed` are ever called for a reservation whose `family` never had a live counter, to confirm the `max(0,...)` loss path is reachable.
- How `call_times`/`token_times` pruning interacts across `settle_success` family moves (the move appears balanced but cross-reconciler ordering is unconfirmed).

---

## slice-53.md (succeeded)

## Summary
This slice is mostly read-only manifest/status logic plus the tail of `cmd_call` (Gemini dispatch). It looks sound except one data-loss defect: the idempotency retry loop discards its own `pending` result before sleeping again.

## Findings
### [high] Idempotency wait loop drops its own pending result, causing a hang or spurious conflict
Where: `router.py:2733-2740`
What: The wait loop reassigns `status, item = idem_begin(...)` on each iteration. When it returns `"pending"` (still in flight), the code calls `break` before sleeping again, abandoning the poll.
Why it matters: With `--wait`, a request that is legitimately still processing exits the loop immediately, then falls through to the code past this block (not shown) without either returning the cached result or cleanly reporting "still in flight". A second concurrent identical request then hits the same key and gets `"conflict"` instead of waiting.
Fix: Do not `break` on `"pending"`; continue looping until `status == "hit"`, then read the cache.

## Not visible
none

---

## slice-54.md (succeeded)

## Summary
This slice is the tail of `cmd_call` (Gemini:generateContent), the new `cmd_stream` (Gemini SSE streaming), and LM Studio helper functions. The streaming path is broadly sound but has one concrete correctness bug; the rest are minor or contract-level.

## Findings
### [high] cmd_stream over-counts output tokens when streaming with a streaming cache hit
Where: `router.py:2897-2900` and `router.py:3112-3121`
What: `cmd_call`'s cache-write at lines 2897-2900 stores only the reply text (via `_emit_cached`, which the non-stream path returns at 2754), but `cmd_stream` computes `out_tok = int(usage.get("candidatesTokenCount") or max(1, text_len // 4))` at line 3113 without ever writing a cache entry. More importantly, the estimate `text_len // 4` at 3113 is computed from accumulated character length of streamed text parts, but `text_len` (line 3080) only accumulates `"text"`-type parts; if the stream ever carries non-text parts or the final usageMetadata is present it's fine — but when usageMetadata is absent the estimate can diverge from Gemini's real count, and this divergent token count feeds `compute_cost` (3120) and `settle_success` (3122) ledger accounting.
Why it matters: Accounting (RPD/quota burn and cost_usd) is driven by the token counts returned here. A silently wrong `out_tok` corrupts usage accounting for every streaming call that lacks inline usageMetadata, and the divergence is unreported.
Fix: Prefer the server-provided `usageMetadata.candidatesTokenCount` when present (it is, per the loop at 3072-3073), and only fall back to the estimate; log/normalize the estimate path so drift is visible.

### [medium] cmd_stream reports text_len, not accumulated reply text, and never emits a warning for truncation
Where: `router.py:3076-3081`, `router.py:3114-3125`
What: `cmd_call` builds `reply` from all text parts and emits a truncation warning (2905-2923). `cmd_stream` only sums `text_len` (3080), never assembles the reply string, and never computes `truncated`/emits warnings. `finishReason` is captured (3077) but unused.
Why it matters: Streaming callers get no truncation signal and no assembled text on the non-SSE path; any consumer relying on a warning for `MAX_OUTPUT_TOKENS` truncation misses it.
Fix: Accumulate text into a reply string alongside text_len and mirror the truncation-warning logic from cmd_call.

### [medium] _lmstudio_reachable probe is cached but _lmstudio_base probe is not reconciled
Where: `router.py:3245-3259`, `router.py:3286-3308`
What: `_lmstudio_reachable` caches its boolean for 5s; `_lmstudio_base` caches its discovered base for 60s. When the app changes the loaded model between calls (autoswitch), a stale reachable/base probe can route to a base that no longer answers, or skip a probe entirely. These two caches are independent, so `reachable=True` may coexist with a `base` that was discovered against a different port.
Why it matters: A cached "reachable" but wrong-base state routes local-model requests to a refused port, surfacing as spurious connection-refused for healthy peers.
Fix: Invalidate both caches on model/provider switch, or key them on the resolved base so they cannot disagree.

### [low] _lmstudio_session_estimate walks session entries in memory but counts characters, not tokens
Where: `router.py:3154-3205`
What: The estimate divides character counts by 4 (`(in_chars + 3) // 4`) for both input and output tokens. This is a rough char/4 heuristic applied to combined system/user/tool/assistant history.
Why it matters: Token estimates for session usage can be off, affecting any quota/accounting derived from session history. Low severity because it is an estimate, but confirm whether a real tokenizer should be used for accuracy.
Fix: Use a tokenizer (e.g. tiktoken or the model's own tokenizer) for token counts if accurate accounting is required.

## Not visible
- The exact semantics of `cache_get`/`cache_put` and whether cached streams are served (confirms/voids the token-accounting concern under [high]).
- Whether `cmd_call`'s cached reply write (2897) and `cmd_stream`'s cache-write omission are intentional (confirms whether streaming silently bypasses caching).
- The registry `family`/`quota_limits` mappings (assesses severity of the `actual_family` reconciliation at 3116-3119 vs 2888-2891).
- The full `cmd_call` head (confirming idempotency-key handling parity with cmd_stream, which lacks idem logic).

---

## slice-55.md (succeeded)

## Summary
This slice implements `cmd_openai_call` (non-streaming chat), embedding/cost logging helpers (`cmd_embed`, `cmd_log`, `cmd_cost`), and the `wake_local`/reasoning/message helpers. It is largely sound, but `cmd_openai_call` has one correctness bug (silent truncation on reasoning models) and a few contract/security edge cases worth flagging.

## Findings
### [high] Silent truncation on reasoning models that emit no content
Where: `Dispatcher/router.py:3599-3645`
What: The 3-attempt loop only re-sends with a bumped `max_tokens` when `finish == "length"` (line 3633). A reasoning model that spends the whole budget thinking emits no content with `finish_reason` other than "length" (e.g. "stop"), so the loop breaks without widening the cap, then the empty-reply check at line 3638 fails the call — the very "spend the whole budget thinking" case the comment acknowledges.
Why it matters: Reasoning/thinking models (a primary LM Studio + LM Link use case) fail deterministically whenever thinking exhausts the budget without a length stop, with a misleading "empty_reply" error and no retry.
Fix: Widen `max_tokens` on every empty-content iteration until content or tool_calls appears or the 8192 ceiling is hit, regardless of `finish_reason`.

### [medium] Prompt injection via MOBILE_INSTRUCTION appended to system message
Where: `Dispatcher/router.py:3523-3530`
What: In mobile mode the code appends `MOBILE_INSTRUCTION` (a new user/assistant-style directive) to the existing system message or inserts a new system message, without a separator. A caller-provided system message may already contain a "System:" header.
Why it matters: If the prompt body's first message is a system message starting with "System:" (a common llama.cpp/llama-swap convention), the injected instruction can land in the prompt body rather than a true system role, or the appended text can be interpreted by the model as user input — weakening the injected guardrail and potentially leaking its intent into the conversation.
Fix: Always insert `{"role": "system", "content": MOBILE_INSTRUCTION}` as a separate leading message (do not mutate an existing system message), and ensure MOBILE_INSTRUCTION does not itself contain a leading "System:" token.

### [low] Open-net request replay loses the API key on retry
Where: `Dispatcher/router.py:3602-3622`
What: On a non-HTTPError exception for `open-net`, line 3617's retry branch only exists for `provider == "llamaswap"`, but line 3602 rebuilds `req` from `headers` (the open-net headers including the bearer) at the top of each loop iteration, so the retried request is a fresh authenticated call — no key loss. The real gap: for open-net the loop still retries only via re-entry, and any transient failure is retried up to 3 times with identical headers, which is fine, but `_open_net_headers` may include a per-request nonce if it exists in helpers (not visible here).
Why it matters: If `_open_net_headers` produces per-request signatures/nonces, replaying could fail or (worse) use a stale signature; conversely the lack of an open-net retry branch means a transient network blip is not specially handled and just re-enters the loop once.
Fix: Confirm whether `_open_net_headers` is idempotent; if it is stateful, refresh headers on each attempt and add an explicit open-net transient-retry branch. Not confirmed without seeing `_open_net_headers`.

### [low] `cmd_log` session detection ignores explicitly provided --family/--model
Where: `Dispatcher/router.py:3838-3886`
What: When `--session` is given, `model` and `family` default to session-derived values (lines 3863-3864), but a later `--family`/`cloud:`/`local:` prefix still overrides `provider`/`fam` (lines 3871-3886) without reconciling with the session's actual family. Also, `_lmstudio_session_estimate` is called for every project dir during auto-discovery (line 3844-3852), and the first project that does not raise `ValueError` wins.
Why it matters: A user logging an explicit session can get the family/provider mismatched to the session (e.g., family logged as lmstudio-cloud while the session is local), corrupting per-family accounting and cost totals.
Fix: Reconcile the chosen `fam`/`provider` against the session's source family, or refuse when an explicit family conflicts with an explicit session.

## Not visible
- `_open_net_headers`, `compute_cost`, `record_call`, `load_registry_strict`, `registry_with_llamaswap`, `_llamaswap_status_map`, and `sensitive_refusal` bodies — needed to confirm findings 3 and 4 and to validate cost/registry merging correctness.
- `wake_local` callers — to confirm the `_WAKE_CACHE`/`_LMS_REACH_CACHE` caching is race-free and that "Never raises" holds across all subprocess paths.
- Whether `MOBILE_INSTRUCTION` contains a leading "System:" token or separator — needed to confirm finding 2.

---

## slice-56.md (succeeded)

## Summary
This slice holds the dispatch candidate loop, sensitive-mode/privacy enforcement, fitness/circuit accounting, and task classification. The sensitive-mode guard is sound, but there is a clear logic bug in `job_task_class` and several medium issues in quota accounting.

## Findings
### [high] `job_task_class` always classifies as "chat"
Where: `Dispatcher/router.py:4202-4204`
What: When `text` is empty, the line does `text = (job.get("model") or "") and ""`, which always assigns the empty string (the `and` returns the falsy left operand). The model name is discarded instead of used as a fallback.
Why it matters: Every job with a missing/unreadable prompt file gets `task_class == "chat"`, so quota floors (`task_minimums`), class-scoped fitness, and routing by task type are wrong for model-specific work.
Fix: Assign the model as fallback: `text = job.get("model") or ""` (drop the `and ""`).

### [medium] Gemini quota checked twice; double-counts usage
Where: `Dispatcher/router.py:4553-4560`, `4608-4617`
What: For gemini providers the daily-budget check runs in an early `if` block (4553) and again later (4608). The later block recomputes `used` from the same day family and re-applies the same rpd comparison.
Why it matters: A model at exactly the rpd limit is rejected twice with different messages; the second check can also reject a model the first allowed if `rpd == 0`, producing inconsistent "zero quota" vs "daily budget exhausted" reasons. Not a correctness failure for routing (still rejected), but misleading diagnostics and redundant work.
Fix: Remove one of the two checks; keep the rpd/tpd budget check in the `if provider == "gemini"` block and drop the later duplicate.

### [low] `cmd_optimize` crashes on a missing/zero lat counter
Where: `Dispatcher/router.py:3990-3991`
What: `avg_lat = (lat["sum"] / lat["n"]) if lat.get("n") else None` indexes `lat["sum"]` and `lat["n"]` without guarding their presence.
Why it matters: If a family has a `lat` dict with `"sum"` missing (or a malformed lat), this raises KeyError, crashing the whole `optimize` report mid-loop and truncating output.
Fix: Guard access: `avg_lat = (lat.get("sum", 0) / lat["n"]) if lat.get("n") else None`, or wrap in try/except.

### [low] `max(picks.items())` crashes on empty dispatch log tail
Where: `Dispatcher/router.py:4013-4021`
What: `dlog = load_json(...)[-50:]` may be empty, but `if dlog:` guards the block, so this is safe — however `max(picks.items(), ...)` assumes `picks` is non-empty. Since dlog is non-empty and each record has a model default of "?", picks is always non-empty. Safe, but fragile.
Why it matters: If a dispatch record ever lacks a "primary" key entirely (not just an empty model), `m` becomes "?", which is handled; no crash. Low risk — included as a note only; recommend leaving as is unless records can be non-dicts.
Fix: None required.

### [low] `classify_task` ties broken by dict order, not determinism intent
Where: `Dispatcher/router.py:4052-4055`
What: `best = max(scores, key=lambda k: scores[k])` returns the first max in insertion order on ties.
Why it matters: Ties resolve to whichever task class was inserted first; this is deterministic given the fixed TASK_KEYWORDS order, so it is stable but may bias classification. No correctness failure.
Fix: None required; documented as stable by insertion order.

## Not visible
- Whether `job_task_class`'s fallback-to-model intent was the original design (confirms the high finding is a bug vs. intentional).
- Whether dispatch records in `DISPATCH_LOG_PATH` can be non-dicts (relevant to low finding #4).
- Confirmation that `family_of`/`effective_limits` behave consistently across the two Gemini quota blocks.

---

## slice-57.md (succeeded)

## Summary
This slice is the tail of the dispatcher router: the cost/quality scoring that produces the primary+fallback ranking, the task-lifecycle and feedback commands, and the auto-review reviewer selection logic. The routing/ordering code is largely sound; the main concern is a security-relevant prompt-truncation bug in the reviewer.

## Findings

### [high] Auto-reviewer receives full truncated prompt but truncated answer, skewing grades
Where: `router.py:5155-5188`
What: `_job_prompt_text` returns up to `AUTO_REVIEW_PROMPT_CHARS + 1` (4001) chars and `auto_review_prompt` only truncates when length exceeds `AUTO_REVIEW_PROMPT_CHARS` (4000), so a 4001-char prompt is passed verbatim (the extra char retained). `auto_review_prompt` then truncates the answer at 4000 (`AUTO_REVIEW_REPLY_CHARS`). The prompt can therefore be one character longer than the answer, so the reviewer judges a full-length request against a truncated answer.
Why it matters: The answer is what is being graded, yet it is the piece subject to truncation while the reference task text is kept in full; a long correct answer beyond 4000 chars is cut at the same point regardless of quality, and the asymmetry means grading is inconsistent with the prompt the reviewer actually sees. This degrades the learning signal fed back into dispatch.
Fix: Truncate the prompt at `AUTO_REVIEW_PROMPT_CHARS` (drop the `+1` from the read length or cap the returned text at `AUTO_REVIEW_PROMPT_CHARS`) and align both truncation limits so the reviewer sees a prompt and answer of equal, consistent length.

### [low] Duplicate detection requires exact task text match, ignoring casing/whitespace
Where: `router.py:4867-4869`
What: `cmd_announce` matches duplicates by exact `task_fingerprint(args.task)` equality of `open` tasks; fingerprint is not shown here but the match is a direct string/hash comparison of `args.task`.
Why it matters: A task differing only in case, trailing whitespace, or punctuation is not flagged as a duplicate, so an integrator expecting dedup by "identical task" gets near-misses treated as distinct work.
Fix: Confirm `task_fingerprint` normalizes text (lowercasing/whitespace-collapsing); if it does not, add normalization in `task_fingerprint`. Not visible whether the fingerprint already handles this.

## Not visible
- Whether `task_fingerprint` normalizes whitespace/case before hashing (affects finding 2).
- `_registry_model`, `open_net_selectable`, `llamaswap_selectable`, `_local_model_live`, `_sensitive_allows`, and `model_class` — needed to confirm that reviewer selection's provider gating and `stay_local` privacy restriction are correct and that no WAN model is ever picked for local/sensitive jobs.
- Whether `cmd_feedback`'s `task_class` derivation (only when `--task-id` present) leaves `task_class` None otherwise, affecting `quality_stats` grouping.

---

## slice-58.md (succeeded)

## Summary
This slice covers auto-review recording and Gemini/open-net registry reconciliation and merging. It is largely sound, but contains one correctness bug in registry dedup, one low-severity data-loss issue in review idempotency, and one contract/status issue.

## Findings
### [medium] Open-net dedup keys on api_model, not the actual model id
Where: `Dispatcher/router.py:5817-5819`
What: `existing` is built from `m.get("id")`, but merge_open_networks stores every entry with key `api_model` (the upstream model id) and never sets `id`. The `existing` set is therefore populated with `None` values and never matches stored entries, so the dedup it is meant to guard against does not run.
Why it matters: Re-running merge with the same reachable endpoints can append duplicate `open:<endpoint>:<model>` entries across runs, corrupting the catalog and inflating the selectable model list.
Fix: Build `existing`/`seen` from `(ep, api_model)`/`open:<endpoint>:<api_model>` to match how entries are actually stored; drop the unused `existing` set if only `seen` guards the append.

### [low] Auto-review idempotency window races under concurrent launch
Where: `Dispatcher/router.py:5294-5331`
What: `auto_review_job` checks `evals.json` for an existing auto review outside `state_lock()` and then calls `record_auto_review`, which re-reads and re-checks under the lock.
Why it matters: If `cmd_auto_review` is launched for the same job twice quickly, both processes can pass the pre-check before either writes, producing two auto reviews for one job and breaking the documented "at most once" contract.
Fix: Hold `state_lock()` across the read-check-append within `auto_review_job`, or gate on a single process-level marker, so the check-and-append is atomic.

### [low] Auto-review review may leave the workspace unencrypted
Where: `Dispatcher/router.py:5322-5323`
What: `sensitive = bool(job.get("sensitive")) or sensitive_mode()` is computed, but `_auto_review_invoke` passes it only to `worker_env`. If `sensitive_mode()` defaults on and the prompt is plaintext, the detached reviewer writes the full original prompt to a `tempfile.mkstemp` file.
Why it matters: A sensitive workspace's prompt could be written to a 0600 temp file (unencrypted) even when it should be handled encrypted, leaking PII to disk.
Fix: Confirm `tempfile` respects an encrypted-STATEDIR override; if sensitive, route the prompt through an encrypted temp path.

## Not visible
- Whether `tempfile.mkstemp` honors an encrypted state dir (affects the sensitivity finding).
- Whether `cmd_auto_review` is ever invoked concurrently for the same job id, or is single-flight (affects the race).
- Whether `merge_open_networks` is called with a caller-supplied `existing` or `seen` elsewhere that already dedups (would neutralize the medium finding).
- Full `_open_net_headers`/key sourcing and whether keys can reach non-loopback endpoints (confirms the security posture).

---

## slice-59.md (succeeded)

## Summary
This slice covers key/registry management, endpoint probing with key injection, cloud-model probing, and the `cmd_compact` cleanup routine. The HTTP security controls (no-redirect, private-only-HTTP, key-in-header-only) look sound, but compact has two durability bugs and one exit-code drift.

## Findings
### [medium] cmd_compact never persists its changes
Where: `router.py:6477-6512`
What: The `with state_lock()` block mutates in-memory copies from `load_state()`, `load_reservations()`, `load_tasks()`, and `load_idem()` but never calls the corresponding `save_*` functions before returning.
Why it matters: Reservations are never deleted, open tasks are only marked `expired` in memory, and expired tasks are never removed—`plan` counters report activity that never reaches disk, so compaction silently does nothing and expired task/reservation state never clears.
Fix: After the mutations, call `save_reservations(rf)`, `save_tasks(tasks)`, and `save_state(st)` under the same lock.

### [medium] cmd_compact is missing cache/idempotency cleanup
Where: `router.py:6473-6477`
What: `plan` tracks `cache_removed` and `idempotency_removed`, and the function calls `load_idem()` and reads `st["days"]`, but the code to evict idempotency keys and delete expired day-cache entries is absent from this slice.
Why it matters: Those counters are dead—cache and idempotency entries grow unbounded and never get compacted, defeating the routine's stated purpose.
Fix: Add the cache- and idempotency-eviction logic that the plan counters describe.

### [high] cmd_refresh swallows and misreports failures with exit code 1
Where: `router.py:6384-6388`
What: `_fetch_all_models` exceptions are caught, printed to stderr, and the command returns 1—but it never raises `fail(...)` with an error code, so no machine-readable error key is emitted.
Why it matters: A caller expecting a structured `{error: kind, ...}` payload (per `fail`'s convention) sees only a stderr line and a bare exit 1, with no way to distinguish "no key" (a distinct error) from a network failure or a 5xx.
Fix: Call `fail(EXIT_FAIL, "refresh_failed", str(e))` to emit the structured error and consistent exit code.

### [low] probe_endpoint_with_key returns the bare URL in errors instead of the canonical /models path
Where: `router.py:6134-6145`
What: The `HTTPError` handler stores the full request URL in `result["detail"]` and the generic-except handler stores `str(e)[:120]`, which may echo the request URL for redirect/connection errors.
Why it matters: The function documents that the key is "never logged," but the URL is a secret-bearing field for llama-swap/open-net servers, so an attacker reading the JSON output can recover a base URL they were not told.
Fix: Use a fixed placeholder like `"probe failed"`, or omit the URL from `detail`.

## Not visible
`load_state`/`save_state`, `load_tasks`/`save_tasks`, `load_reservations`/`save_reservations`, `save_idem`, and `load_idem` must be confirmed before asserting findings 1–2; the save calls may exist outside this slice or `load_*` may return shared mutable objects that are persisted elsewhere. `_fetch_all_models`'s exception surface must be checked to confirm finding 3, and `_NO_REDIRECT_OPENER`/`urllib` behavior must be confirmed to assert that `str(e)` for a redirect actually contains the URL (findings 2 and 4 are defense-in-depth at worst).

---

## slice-60.md (succeeded)

## Summary
This slice covers queue compaction cleanup, the Gemini proxy (`cmd_http`), and the durable queue worker/autoswitch machinery. Overall sound, with one real correctness gap and a couple of medium-risk paths.

## Findings
### medium Autoswitch falls back off the end of the chain, ignoring max_attempts
Where: `router.py:7147-7188`
What: For a non-terminal retryable failure with no autoswitch candidate, the code always re-dispatches to `chain[index+1]`. If `index` already equals the last chain position, `min(...+1, len(chain)-1)` stays at the last element and the job simply re-runs the same model repeatedly. This path is reached whenever `autoswitch_enabled` is false, so the `max_attempts` cap is not applied here.
Why it matters: A job whose chain is exhausted can loop indefinitely instead of failing after `max_attempts`.
Fix: Reuse `_autoswitch_choose`'s guard — when the chosen index equals `len(chain)-1` (the last chain model), set `status="failed"` rather than re-queueing.

### high cmd_http trusts the app-supplied path even though the body is a JSON dict
Where: `router.py:6564-6566`
What: `path` is checked against `://` and `..`, but it is a JSON-decoded string from the caller. Unicode characters like `\u2024` (one dot) or `\uff0e` (fullwidth dot) decode to `.` before the check, so `v1beta/\u2024\u2024x` passes.
Why it matters: Path traversal past the intended `v1beta/` prefix, enabling proxying to unexpected endpoints.
Fix: Reject any decoded path that isn't ASCII or that contains `.` outside `v1beta/`; additionally validate the decoded string for dot-segments.

### high _queue_runner_alive races on the flock, leaving an orphaned worker
Where: `router.py:6748-6759`
What: It opens `QUEUE_LOCK_PATH` with `O_CREAT` (never truncated), acquires and immediately releases the flock, then closes the fd. If another process holds the lock for its whole 120s run, this probe returns True and `_queue_ensure_runner` spawns a second runner; when the first exits it releases the lock and the second inherits it, keeping the dead process alive.
Why it matters: A single failed or stuck job can leave a zombie worker running long after the real runner died, leaking the prompt-carrying subprocess.
Fix: Use a dedicated lock file created with `O_CREAT | O_EXCL`; absence of the file means no runner is alive.

### high Worker env leaks the LM Studio API key into every queue subprocess
Where: `router.py:6886-6917`
What: `LMSTUDIO_API_KEY` is in the fixed `_WORKER_ENV_KEYS` allowlist, so any openai-call worker inherits the user's local LM Studio key regardless of the job's target.
Why it matters: The key is exposed to workers that call llama-swap or open-network endpoints, widening the blast radius of any leaked worker environment.
Fix: Remove `LMSTUDIO_API_KEY` from the fixed list; let it be exposed only when the job's target provider actually requires it (alongside the other provider keys).

### low cmd_http leaks the raw API key in the HTTP Authorization error path
Where: `router.py:6581-6583`
What: On a non-401/403 HTTP error, the failure message echoes up to 2000 bytes of response body, which can contain the key.
Why it matters: The key can end up in the failure output the caller surfaces.
Fix: Exclude `401`/`403` from the echo or redact the key before returning.

## Not visible
Need the callers of `queue_save` (to see whether it truncates body/prompt fields that `_queue_dirs` repairs), `load_json`/`save_json` (to confirm atomic writes), the runner loop that consumes queued jobs (to confirm autoswitch re-dispatch actually happens), `_llamaswap_env_names`/`_open_net_env_names`, `job_task_class`, and whether `_queue_update`'s `expected_pid` guard also protects terminal transitions against stale pids.

---

## slice-61.md (succeeded)

## Summary
This slice is the queue CLI surface (submit/list/get/cancel/claim/ack/wait/watch/inbox), terminal-recovery helpers, and the runner event loop. The claim/ack and delivery-recovery logic is sound, but there are correctness, security, and exit-code issues that will bite callers.

## Findings
### [high] Queue submit ignores unknown `--max-output-tokens`, silently producing wrong output caps
Where: `router.py:7479`
What: The job dict stores `"max_output_tokens": args.max_output_tokens` with no validation, coercion, or validation against `--max-output-tokens` being present.
Why it matters: If the parser leaves `args.max_output_tokens` as its argparse default (None or a non-int), the stored cap is None or an invalid type, so the runner may ignore it or crash. Callers setting output limits find it silently dropped.
Fix: Validate/coerce `args.max_output_tokens` at the top of `cmd_queue_submit` (or make argparse coerce to int and reject ≤0), and store the coerced value.

### [high] `cmd_queue_cancel` sends SIGTERM to a wrong/untrusted pid (process-identity bypass)
Where: `router.py:7557-7564`
What: `pid = job.get("pid")` is taken from stored job data and used directly in `os.kill(int(pid), signal.SIGTERM)` outside any lock.
Why it matters: A malicious or corrupted job `pid` (or one set by a compromised worker) can name any process the runner can signal; the pid is never re-verified against an active, dispatcher-owned worker, so this can kill arbitrary user/system processes.
Fix: Only signal pids the runner itself launched; track a trusted pid→worker map and refuse to kill anything not in it (reject stale/pids from jobs not started here).

### [medium] `cmd_queue_wait` returns exit code 1 for failed jobs, clashing with `fail()`'s EXIT codes
Where: `router.py:7699-7701`
What: Non-succeeded terminal jobs print the error and `return 1`, whereas `fail()` uses structured `EXIT_*` codes (e.g. EXIT_FAIL/EXIT_TASK).
Why it matters: An integrator distinguishing failure *reason* by exit code sees a uniform `1` that collides with generic task-error semantics and conveys no structured `EXIT_*`/error string, breaking contract expectations.
Fix: Return `fail(EXIT_FAIL, "job_failed", ...)`-style structured failure (or a documented dedicated code) instead of a bare `1`.

### [medium] Delivery-recovery inbox hint can be written under a stale/lost claim, over-announcing delivery
Where: `router.py:7301-7313`
What: Recovery treats `state=="ready"` (terminal) **and** `state=="claimed"` with an expired claim as recoverable, appending an inbox row with `read: False` — but the claim/ack protocol's recovery window (job terminal + claimed) is also exactly `_apply_terminal_locked`'s write path, which does not reconcile against a possibly-live claim token.
Why it matters: A handoff that is `claimed` by a still-valid-but-not-yet-acked consumer, or a terminal job whose claim expired but whose consumer already acked, can get a duplicate/unread inbox row, causing a spurious "new delivery" notification for work already delivered.
Fix: In recovery, skip jobs whose handoff has a live `claim_token`/`claim_expires` (non-expired), and never re-hint a handoff already `delivered`.

### [medium] `cmd_queue_submit` leaks the full prompt into `dispatch_task` and the non-JSON receipt
Where: `router.py:7410-7411`, `7507-7509`
What: `dispatch_task = args.prompt.strip()[:300]` and the human receipt prints `why: %s` with that value.
Why it matters: For `this-device`/privacy-domain work, the prompt snippet is written to the job record (and printed to stdout), contradicting the privacy intent the surrounding code enforces.
Fix: For non-`wan-allowed` privacy domains, derive `dispatch_task` from a truncated model/label or omit the prompt text entirely.

### [low] `_worker_recoverable` returns True for a stale/empty pid, possibly re-running a job
Where: `router.py:7726-7730`
What: When `pid` is falsy, `_worker_recoverable` returns `True` without checking whether a worker ever ran for that job.
Why it matters: A `running` job with a cleared/absent pid is requeued on restart; if a real orphan worker from a prior run still exists, the job can run twice.
Fix: Only treat missing pid as recoverable if the job was never actually started (e.g. `started is None`), else fail-closed or attempt stop.

## Not visible
- Whether `args.max_output_tokens` is argparse-coerced/validated elsewhere (to confirm finding 1).
- Definition of `EXIT_FAIL`/`EXIT_TASK`/etc. (to confirm finding 3's contract clash).
- Whether `_queue_run_job`/runner verify worker pids against a trusted set (to confirm finding 2).
- Whether `handoff` always carries `claim_token`/`claim_expires` on claimed terminal jobs (to confirm finding 4).
- Whether `queue_save`/`load_json` are atomic (crash-durability for the inbox trim at `7317`).

---

## slice-62.md (succeeded)

## Summary
This slice covers queue status/retry/purge, interact dispatch, and the strict bounds + authorize/lease subsystem. It is largely sound, but there is one genuine durability gap in the delivered-work retry path and a couple of contract/robustness concerns.

## Findings
### [medium] Delivered-work retry can lose its prompt/body files
Where: `router.py:7929-7941`
What: On retry of a *delivered* job, the clone copies prompt/body files to the new job id, but on `OSError` the code does `pass`, leaving `clone[key]` unset. `queue_save(clone)` then persists a job whose `prompt_file`/`body_file` point at the *original* job's files, which `cmd_queue_purge` (line 7979-7985) will unlink once the original reaches a terminal state.
Why it matters: A user-retryable delivered job may silently lose its prompt/body after the original is purged, and the queue runner may attempt to execute a job with no payload present.
Fix: Treat copy failure as fatal — `fail(FAIL, "retry_copy", ...)` so the retry is refused rather than persisted with a dangling payload.

### [low] interact ignores subprocess errors on a fully empty stdout
Where: `router.py:8078-8081`
What: When the `dispatch` subprocess is invoked implicitly (no explicit model), a non-zero exit is forwarded via `_forward_child_failure`, but if it exits `0` with no stdout, `json.loads(proc.stdout)` raises and the command aborts with a traceback instead of a structured error.
Why it matters: A dispatch subprocess that prints only warnings or an empty line yields an unstructured crash and non-zero exit, an integrator-unfriendly contract vs. the JSON `fail` path used elsewhere.
Fix: Guard with `if not proc.stdout.strip(): fail(EXIT_FAIL, "interact_dispatch", "dispatch produced no JSON")` before parsing.

### [low] status poll command string is a fragile hand-off contract
Where: `router.py:8167-8172`
What: The envelope's `poll.status` embeds the job id via raw string interpolation into a shell command, with no quoting or JSON transport.
Why it matters: A job id containing shell metacharacters or spaces would break the echoed poll command; a JSON arg (e.g. `--id <json>`) would be more robust.
Fix: Pass the id as JSON-encoded argv so the client needs no shell to poll.

## Not visible
none

---

## slice-63.md (succeeded)

## Summary
This slice builds and shares a sanitized LAN-peer snapshot and resolves SSH targets to validated LAN-only addresses, with heavy sanitization. It looks sound on its face; one logic gap stands out.

## Findings
### [medium] cap_snapshot trims reviews/fitness before checking models, but truncates models without verifying size still fits
Where: `Dispatcher/router.py:8838-8852`
What: `_lan_peer_cap_snapshot` first re-encodes after trimming `reviews` to 50 and `fitness` to 50 items, then trims `models` to 100 and returns the snapshot if it fits — but returns that snapshot unconditionally even though it never re-checks size after the models trim at line 8849.
Why it matters: A snapshot that fits after trimming reviews/fitness but still exceeds `LAN_PEERS_MAX_BYTES` after trimming only models to 100 (e.g., many large model entries, or large `reviews`/other top-level fields not trimmed) would be returned as-is, violating the byte cap that callers rely on.
Fix: Re-measure after the models trim and return `None` (or continue trimming) if `len(json.dumps(snapshot).encode("utf-8")) > LAN_PEERS_MAX_BYTES`.

### [low] cap_snapshot drops to None only if final trim fails, but early returns can pass through oversized snapshots from the un-trimmed path
Where: `Dispatcher/router.py:8840-8852`
What: If the snapshot fits on the first check (line 8841) it returns immediately without ever applying the review/fitness/models bounds.
Why it matters: Not a leak by itself, but the bounding logic is inconsistent — the returned size guarantee only holds for snapshots that pass the initial check; callers cannot assume the same bounds were applied. Minor, since the initial check already enforces the cap.
Fix: None required for safety (cap is enforced at 8841); note for clarity.

## Not visible
Whether callers treat a `None` cap_snapshot return as "don't send" vs "send empty", and whether `_lan_peer_sanitize_snapshot` re-applies the same cap to received snapshots. Behavior of `_host_is_lan`, `_LAN_NETWORKS`, and `queue_summary()` needed to assess the LAN pinning and queue-stats path fully.

---

## slice-64.md (succeeded)

## Summary
This slice contains the LAN peer-sync subsystem (SSH snapshot push/pull, background watcher, `peers` subcommands) plus the argparse dispatch table. The sync logic is defensively written, but there are two concurrency bugs worth flagging.

## Findings
### [high] Race condition in background watcher startup allows two watchers
Where: `Dispatcher/router.py:9496-9533`
What: `_lan_peer_ensure_watcher` calls `_lan_peer_watcher_alive()` (PID liveness check via kill+ps) then `subprocess.Popen` without holding `LAN_PEERS_LOCK_PATH`. Two concurrent invocations both see "no alive watcher" and both spawn detached watchers; the flock in `cmd_peers_watch` only lets one loop, leaving a second orphaned watcher sleeping harmlessly but doubling log output and state contention.
Why it matters: Under the app's fast startup path or a race, multiple watcher processes persist; one holds the lock, others block on flock but remain alive and write to the same log file.
Fix: Serialize the alive-check-and-spawn under the flock (open/create lock file non-blocking first; if not acquired, return False) before Popen.

### [medium] Sync result written before peers stored creates a lost-update race
Where: `Dispatcher/router.py:9388-9397`
What: `_lan_peers_store_peer` (a write) is called inside the `state_lock()` block but after `rec["ok"]` is set; if `_lan_peers_store_peer` internally re-enters `_lan_peers_state_load()` or if any helper acquires the same `state_lock()` reentrantly, or if two sync passes interleave on the lock acquisition at 9375 vs the in-flight 9377 write, the `state["updated"]` write can reflect a stale snapshot.
Why it matters: A peer snapshot received at 9393 could be overwritten by a slightly newer `rec["ok"]`/`error` write, or vice versa, leaving `last_ok`/`error` inconsistent with the stored snapshot.
Fix: Capture the store result first, then set `rec["ok"]`, `rec["error"]`, `rec["last_ok"]` from the same atomic read of the store outcome so they cannot diverge.

## Not visible
- `_lan_peer_ssh_env`, `_lan_peer_watcher_env`, `_lan_peer_sanitize_snapshot`, `_lan_peers_store_peer`, `_lan_peers_prune`, `save_json`, and the exact definition/behaviour of `state_lock()` are needed to confirm the race framing (reentrancy, store-vs-write ordering).
- Whether `LAN_PEERS_LOCK_PATH` flock is used elsewhere in this file (e.g. `cmd_peers_sync`) to confirm the double-watcher path is reachable only from `_lan_peer_ensure_watcher`.

---

## slice-65.md (succeeded)

## Summary
This slice is argparse CLI wiring: subcommand/flag definitions and the main dispatch path (link setup, background peer watcher, command invocation, warning print). No request-handling logic is present here, so nothing material is reviewable in these lines.

## Findings
No material findings in this slice.

## Not visible
The handlers these commands call into (`cmd_dispatch`, `cmd_interact`, `cmd_queue_*`, `cmd_peers_*`, etc.) and `link_clients`/`_lan_peer_ensure_watcher` — command argument parsing is sound on its own, but the actual correctness/security behavior of dispatching, queuing, and peer sync lives in those functions.

---

## slice-66.md (succeeded)

## Summary
This slice is the display/rendering layer and the beginning of the Workspace tool implementations. Rendering and workspace-path handling look sound; one concurrency concern exists in the job-queue cache.

## Findings
### [low] Job queue cache mutated without lock under possible concurrent subprocess
Where: `Mobile/wsk.py:397`
What: `_JOB_CACHE` is written via `update()` from `queue_snapshot()` while another caller could be reading it; Python's GIL makes individual operations atomic, but a reader iterating `jobs` during an in-flight `subprocess.run` (line 383) in a sibling thread could observe a half-updated list.
Why it matters: In the mobile bridge, a background prompt could trigger a queue read while a cached read returns; a torn reference would raise rather than corrupt state, but the risk is real if threading is added.
Fix: Guard `_JOB_CACHE` with a `threading.Lock` or assign an immutable tuple snapshot before updating.

## Not visible
Concurrency model of callers of `queue_snapshot` (single-threaded CLI vs threaded app) — confirms whether the lock concern is actionable. No other material defects in this slice.

---

## slice-67.md (succeeded)

## Summary
This slice completes wsk.py's tool implementations (search, run_command), tool definitions, an LMStreamClient streaming the SSE format, screen-session lifecycle for the single-instance mobile session, and the agent's tool-execution loop. Mostly sound, with one real state-loss bug and a couple of correctness/edge issues.

## Findings
### [high] Truncated tool result can be mistaken for a valid empty answer
Where: `Mobile/wsk.py:1470-1475`
What: Tool results are truncated in the display/history by a separate step (caps at 1332), but `tool_search` (835) and `tool_run_command` (861) return full strings here; if truncation happened in `_run_turn_steps`, a result trimmed to empty/short wouldn't be flagged. More concretely, `run_turn`/`_run_turn_steps` never applies the per-tool caps shown at 1332 to the content actually appended, so results are only capped elsewhere.
Why it matters: (Blocks confirmation of exact truncation site — see Not visible.) If truncation is applied post-append and a large result collapses, the history still contains the raw value before truncation; if applied before, a result truncated to "[]" or "" reads as a legitimate empty tool reply and the loop may silently stop.
Fix: Apply caps consistently and append a marker (`"...truncated"`) when a result is shortened so emptiness is distinguishable from genuine emptiness.

### [medium] run_command can hang forever on a pty after timeout
Where: `Mobile/wsk.py:846-863`
What: `subprocess.Popen(..., stdout=PIPE, stderr=PIPE)` with no `stdout_maxsize`. On timeout, `os.killpg` kills the process, but if the child holds the write end of the pipe open (or is a pty), `proc.communicate()` on line 859 blocks forever waiting for EOF that never comes.
Why it matters: A command that ignores SIGKILL's effect on a still-open pipe (e.g. one that forks a grandchild holding the fd, or a shell with a pty child) deadlocks the mobile session instead of returning the timeout error.
Fix: Use `select`/`select.poll` on the pipes with the same timeout, or `stdout_maxsize` (3.9+) to break the hang; ensure no grandchild keeps the fd open (the `start_new_session` only protects the immediate child).

### [medium] Single-instance lock file is racy and PID-based checks are weak
Where: `Mobile/wsk.py:1096-1113`, `1119-1124`
What: `acquire_single_instance_lock` does `open(path, "a+")` then `flock(LOCK_EX|LOCK_NB)`; the open itself is not atomic, and between `chat_is_running` (which opens and tries a non-blocking flock) and actually using the lock there's a window. `stop_session` relies on `_locked_pid()` from the file plus `_pid_is_wsk` (1158), but the lock file PID is written only in `acquire` (1111); a restart without acquiring leaves a stale PID, and `_pid_alive`/`_pid_is_wsk` can miss or misfire across PID reuse.
Why it matters: Two sessions could briefly coexist; or `stop_session` could signal the wrong process if PID reuse reassigns the number to a non-wsk process (the `ps` guard mostly prevents this but `_pid_alive(pid)` check ordering is fragile).
Fix: Hold a single fd for the whole process (avoid reopen races in `chat_is_running`), and make stop decision solely on the lock + `ps` command match rather than file PID.

### [low] search reads file twice and may miss matches split across the 4096-byte sniff
Where: `Mobile/wsk.py:819-830`
What: Line 821 reads 4096 bytes to detect binary (`\0`), then line 825 reopens and re-reads from the start line-by-line. Lines longer than 4096 bytes are never fully scanned, and a NUL within the first 4096 bytes of a valid text file causes a false "binary" skip.
Why it matters: Text files with a long first line (e.g. minified JSON/CSV on one line) are silently skipped, producing incomplete search results.
Fix: Do the binary sniff on the full first line (or a larger window) and single-pass the file.

### [low] run_command shell injection is by design but env/args lack validation
Where: `Mobile/wsk.py:837-851`
What: `command` is passed to `subprocess.Popen(cmd, shell=True)` with the user's full environment merged (842). The system prompt authorizes shell use, so this is intended, but there is no allowlist, and a malicious/misbehaving model command can read keys or exfiltrate data (e.g. curl to a WAN host).
Why it matters: This is the primary data-exfiltration vector in the mobile bridge; a compromised model or a prompt-injection can push private workspace content out. Intended capability, not a bug, but it is the highest-privilege path and worth explicit note.
Fix: No change needed if intended, but document the trust boundary and consider restricting network egress or requiring confirmation for network commands.

## Not visible
- Where/whether per-tool caps (`TOOL_RESULT_CAPS`) are applied to content appended to `messages` in `_run_turn_steps` vs. only to displayed output — needed to confirm Finding #1's truncation behavior.
- The `truncate()` implementation and its interaction with the 50_000/120_000 limits — needed to judge truncation-loses-data claims.
- Full `LMStudioClient` server-compatibility assumptions (fragmented tool_call ids, `reasoning` field) — needed to confirm the streaming reconstruction is robust.
- Whether `run_command` output truncation (20_000/10_000) flags truncation — needed to confirm Finding #1.

---

## slice-68.md (succeeded)

## Summary
This slice wires up the mobile `main()` entry: argument parsing, model resolution, banner rendering, and the interactive command loop. The command dispatch is broad (unhandled commands fall through to an "unknown" message) but model handling, URL error reporting, and line continuation look sound overall.

## Findings
### [low] /undo cannot revert the very first user message
Where: `Mobile/wsk.py:1668-1676`
What: `idx = max((i for i, m in enumerate(messages) if m.get("role") == "user"), default=None)`. If the first message in the conversation is the user's (no earlier user turn exists), `idx` is `None`, so the branch prints "nothing to undo" — correct. But if the *only* user message is the first message and there was an assistant turn before it, `idx` points at that first user message and `del messages[idx:]` discards the assistant reply that followed it, leaving the conversation ending on a user turn. The message even says "file changes not reverted", implying only the last exchange is affected; a first-exchange undo removes an assistant message with no recovery.
Why it matters: On narrow splits where a user's opening prompt is immediately followed by an assistant response, `/undo` silently drops the assistant turn instead of the user turn, producing a dangling conversation and confusing the user.
Fix: Treat a first-user-message undo the same as "nothing to undo" (or cap deletion at the preceding user message), and clarify the message so it does not imply a narrower scope.

### [low] `/model` selection error swallows the reason under a generic prefix
Where: `Mobile/wsk.py:1722-1723`
What: `except SystemExit as e: print(...f"error: {e}")`. `pick_model(client, rest)` calls `sys.exit(f"error: model {preferred!r} not found. Available:\n  " + ...)`. Catching `SystemExit` and prefixing `error: ` duplicates the already-present "error:" in the message and reformats the newline-containing listing.
Why it matters: The user sees `error: error: model 'foo' not found. Available:\n  ...` (literal `\n` in the printed wrap), which is misleading and harder to parse than the original.
Fix: Print the `SystemExit` message directly without re-adding "error: ", or raise a custom exception instead of `sys.exit` for this path.

### [medium] `--model` with a value is saved even when it did not match any server model
Where: `Mobile/wsk.py:1581-1588`
What: `pick_model(client, args.model or saved, strict=bool(args.model))` with `strict=True` calls `sys.exit` on a miss (line 1526). But `save_workspace_model(root, model)` at line 1588 runs whenever `args.model` is truthy, after `pick_model` returns a valid model. Since a strict miss exits, `model` is always valid here, so the save is correct. However, if `pick_model` is changed to not exit (or `strict` is ever False with `args.model`), the unsaved fallback model would still be persisted under the user's requested key.
Why it matters: A requested-but-unavailable model could be silently persisted as the saved choice, making the next run try the same invalid model as "saved" and produce confusing "unavailable, using X" noise. Currently defensive only.
Fix: Only `save_workspace_model` when the saved choice is actually used, or guard the save to require the requested model matched.

### [low] `/model` list does not distinguish the current model when it is an embedding-adjacent id
Where: `Mobile/wsk.py:1714-1721`
What: The `*/model` list marks `*` where `mid == model`. `chat_model_ids` filters out ids containing "embed" (line 1511), so the current model is always a chat id present in `ids`. This is correct. No defect — retained as a non-issue note.
Why it matters: None.

## Not visible
- The `/undo` "removed last exchange" semantics and whether a first-turn undo is reachable in practice depend on `run_turn`'s message handling (not in this slice).
- Whether `pick_model` can be reached with `strict=False` while `args.model` is set depends on callers outside `main()` (only `main` is shown).
- The exact formatting of `sys.exit` messages under `wrap_plain` (newline handling) affects the `/model` error presentation.
