# macOS Native GUI Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace cowcat.ai' custom dark chrome with a fully macOS-compliant interface — system window chrome, a real toolbar, sidebar, inspector, Settings window, menu-bar command coverage, semantic colors/type, standard controls, and accessible content — without changing chat, tool, dispatcher, or workspace behavior.

**Architecture:** Keep one SwiftUI app target and the existing models. Introduce four pure, testable registries (palette/metrics, command catalog, sidebar model, settings panes) as the single sources of truth for chrome. Rebuild the shell as `NavigationSplitView` + `.toolbar` + `.inspector`; move long-lived tools from sheets to `Window`/`WindowGroup` scenes; keep short tasks as sheets. Add a static lint ratchet and a `--ui-compliance-test` selftest so compliance regressions fail CI. Evaluate the Metal transcript against TextKit 2 before choosing the content implementation.

**Tech Stack:** Swift 5.10 / Swift 6.4 toolchain, SwiftUI, AppKit (`NSSplitView`, `NSToolbar` integration, `NSTextView`), macOS 14 deployment target built with the macOS 27 SDK, XCTest-free selftests (`SelfTest` style), shell checks. No SwiftPM dependencies; no dispatcher/mobile changes.

**Spec:** [docs/MACOS-UI-COMPLIANCE.md](../../MACOS-UI-COMPLIANCE.md)

## Global Constraints

- **Deployment floor stays macOS 14.0.** Build with the macOS 27 SDK; every API newer than 14 is guarded with `#available(macOS 26.0, *)` (or the correct version) and has a pre-26 fallback. Do not raise `platforms` or `LSMinimumSystemVersion` in this plan.
- **System appearance only.** No `preferredColorScheme`; no app-level Light/Dark switch. Palette tokens are dynamic `NSColor`/`Color` values from `AppPalette`.
- **No new dependencies, no dispatcher/mobile functional changes, no push/tag/publish/Drive upload.**
- **Preserve durable UI rules:** raw technical numbers via `TechnicalFormat` and `Text(verbatim:)`; tool approval has no Return-key approval; icon-only actions keep tooltips and accessibility labels; controls never overlay transcript text.
- **One source of truth per domain:** `AppPalette`/`AppMetrics` for color and metrics, `CommandCatalog` for commands and shortcuts, `SidebarModel` for sidebar filtering/selection, `SettingsPane` for settings, `TranscriptTheme` for content colors. No duplicate shortcut lists, no second palette.
- **Every tool keeps a path:** removing a sheet must leave the tool reachable from the menu bar (and toolbar where it is a primary action), and existing keyboard shortcuts keep working.
- **Selftest naming/registration:** new flags end in `-test` (`--ui-compliance-test`) and are registered in `CowcatAIApp.swift`, run by `.github/workflows/ci.yml`, and therefore covered by `scripts/release_check.sh`. `--transcript-bench` is a benchmark and is not a selftest.
- **Lint ratchet:** `scripts/ui_check.sh` may never report more violations than `scripts/ui_lint_baseline.txt`; the baseline may only shrink. Task 19 leaves only the documented allowed counts (two sheets, no hardcoded chrome colors, no custom chrome fonts).
- **Docs before completion:** `GUIDE.md`, `README.md`, `docs/ROADMAP.md`, and `CHANGELOG.md` (Unreleased) are updated in Task 19. Do not bump `VERSION` or publish.
- **Evidence over assertions:** each UI task ends with a build and, where stated, a screenshot/Accessibility Inspector check recorded in the task notes. A task is not done because it compiles.
- **Execution order:** Tasks 1–2, then **Task 15's transcript spike**, then Tasks 3–14 and 16–19. Task 15 is documented in Phase 4 for grouping, but its decision gates Task 5 (content layout) and Task 16 (content behavior); do not build the composer/inspector around an unverified renderer.

### 2026-12-25 review integration (technical/UI only)

The roadmap review added three implementation gates to this existing plan. They
do not change provider, dispatcher, memory, or mobile behavior.

- **Decomposition gate (U1/U4):** before replacing the shell, record the current
  responsibility boundaries in `ContentView`, `ChatModel`, composer, inspector,
  tool-approval, and transcript views. Extract each boundary into a testable
  state/view-model type only when it can be verified independently. Do not split
  files solely to reduce line count.
- **Concurrency inventory gate (U0/U4):** inventory every global cache and
  `NSLock`/`@unchecked Sendable` mutable state touched by the migration. For each
  entry record the owning actor/queue, lifecycle, and reason a lock is still
  required. New shared mutable state must not be `@unchecked Sendable` without a
  documented owner and invariant.
- **Onboarding/status-clarity gate (U2/U3/U5):** improve the visible state of
  workspace, model, active dispatch, approval, empty/loading/error conditions,
  and help/shortcuts without changing dispatcher semantics. Generate Help and
  Keyboard Shortcuts from the same `CommandCatalog` used by the menu bar.

These gates are acceptance criteria for the existing U0–U5 tasks, not separate
milestones. The existing execution order and hard transcript gate remain
unchanged.

## Review Focus

The five input classes/failure modes most likely to bite a person using this app; each is pinned by a test in the named task.

1. **Narrow window with split panes and inspector open.** At 980×640 the toolbar, sidebar, two transcripts, and composer must all remain usable, with no clipped controls or hidden send button. Pinned by `AppMetrics` assertions (Task 2) and the resize matrix (Task 19); the toolbar uses system overflow instead of overlap.
2. **Light appearance, Increase Contrast, Reduce Transparency.** No hardcoded near-black surface or white-opacity label may survive; secondary text stays ≥4.5:1; the transcript (System theme) is readable on a white background. Pinned by `AppPalette` contrast checks (Task 2), `TranscriptTheme` checks (Task 16), and the appearance matrix (Task 19).
3. **Keyboard-only use.** Every toolbar action exists in a menu with a standard shortcut; no duplicate shortcuts; Esc cancels modal work; Return never approves a tool; Full Keyboard Access reaches sidebar, toolbar, inspector, and composer. Pinned by `CommandCatalog` uniqueness/standard-shortcut checks (Task 7), approval presentation rules (Task 14), and the keyboard pass (Task 19).
4. **Multiple windows and tabs, focus.** A command acts on the focused chat window, not a stale window; a single-instance tool window names the workspace it was last opened for and updates instead of duplicating; closing/reopening restores state. Pinned by `WorkspaceTarget` round-trip/codable checks (Task 9), focused-value wiring (Task 7), and the multi-window pass (Task 19).
5. **Modality and data loss.** One sheet at a time; closing a sheet never opens another; Skill edits are saved/reverted deliberately and closing with unsaved edits asks first; deleting a chat requires confirmation; stopping/closing during streaming does not lose the session. Pinned by `SkillEditor` dirty/revert/save tests (Task 12), delete/approval rules (Task 14), and existing `--stream-tail-test`/`--ui-test` regressions.

---

## Phase 0 — Foundations

### Task 1: UI lint ratchet and CI gate

**Files:**
- Create: `scripts/ui_check.sh`
- Create: `scripts/ui_lint_baseline.txt`
- Create: `scripts/ui_lint_fixtures/Sample.swift` (self-test fixture)
- Modify: `.github/workflows/ci.yml` (add a step after the debug build)

**Interfaces:**
- `scripts/ui_check.sh [--scan-dir DIR] [--self-test] [--update-baseline]`
- Baseline format: one `rule<TAB>count` line per rule, rules in a fixed order.
- Strip `//` and `///` comment lines before matching; string literals that contain a banned token get a per-line allowlist entry, not a rule exemption.
- Rules (regex, applied to `*.swift` in the scan dir):
  - `hardcoded-color`: `Color\(red:|NSColor\(calibratedRed:|MTLClearColor\(red:|\.white\.opacity|Color\.black`
  - `forced-dark`: `preferredColorScheme`
  - `custom-chrome-font`: `design: \.monospaced`
  - `plain-icon-button`: `\.buttonStyle\(\.plain\)`
  - `sheet`: `\.sheet\(`
- Allowed-by-design files are excluded per rule: `Palette.swift`, `TranscriptTheme.swift`, `IconExport.swift` for `hardcoded-color`; `Renderer.swift`, `Markdown.swift`, `TranscriptTheme.swift` for `custom-chrome-font`. Artwork and transcript themes may name colors; chrome may not.

- [ ] **Step 1: Write the fixture and expected counts**

`scripts/ui_lint_fixtures/Sample.swift` contains exactly one occurrence of each of the five `hardcoded-color` alternatives, one `preferredColorScheme`, one `design: .monospaced`, one `.buttonStyle(.plain)`, and one `.sheet(`. `--self-test` must report `hardcoded-color 5`, `forced-dark 1`, `custom-chrome-font 1`, `plain-icon-button 1`, `sheet 1` and exit 1 when a count is wrong.

- [ ] **Step 2: Write `ui_check.sh`**

Use `grep -E` per rule over the scan dir, skip lines whose first non-space characters are `//` or `///`, sum matches, read the baseline, and fail when `current > baseline`. `--update-baseline` rewrites the file only when passed explicitly. Ignore `.build/`, `cowcat.ai.app/`, and the fixture directory unless it is the scan dir. Swift's own availability checking (deployment target 14.0) is the gate for unguarded newer APIs; no separate availability lint is needed.

- [ ] **Step 3: Run the self-test**

Run: `./scripts/ui_check.sh --self-test`
Expected: `ui-check: self-test OK`.

- [ ] **Step 4: Generate the initial baseline from the current tree**

Run: `./scripts/ui_check.sh --update-baseline`
Record the counts in the commit message; they are the starting point that later tasks reduce.

- [ ] **Step 5: Run the real check**

Run: `./scripts/ui_check.sh`
Expected: PASS and a printed table of current vs. baseline.

- [ ] **Step 6: Add the CI step**

In `.github/workflows/ci.yml`, after `Build (debug)`:

```yaml
      - name: Verify UI compliance ratchet
        run: ./scripts/ui_check.sh
```

- [ ] **Step 7: Commit**

```bash
git add scripts/ui_check.sh scripts/ui_lint_baseline.txt scripts/ui_lint_fixtures/Sample.swift .github/workflows/ci.yml
git commit -m "build: add UI compliance lint ratchet"
```

---

### Task 2: Palette, metrics, and `--ui-compliance-test`

**Files:**
- Create: `Sources/CowcatAI/Palette.swift`
- Create: `Sources/CowcatAI/UIComplianceSelfTest.swift`
- Modify: `Sources/CowcatAI/SheetChrome.swift` (palette removed; keep `AppTheme.Text` only until Task 17)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (`--ui-compliance-test` flag)
- Modify: `Sources/CowcatAI/ContentView.swift` (shell surfaces), `ShortcutsView.swift`, `RouterDashboardView.swift`, `RouterApprovalSheet.swift`, `ModelServerView.swift`, `ResearchView.swift` (remove forced dark; adopt palette)
- Modify: `scripts/ui_lint_baseline.txt` (lower counts)

**Interfaces:**
```swift
enum AppPalette {
    static var windowBackground: Color { get }      // NSColor.windowBackgroundColor
    static var contentBackground: Color { get }     // NSColor.textBackgroundColor
    static var controlBackground: Color { get }     // NSColor.controlBackgroundColor
    static var textPrimary: Color { get }           // NSColor.labelColor
    static var textSecondary: Color { get }         // NSColor.secondaryLabelColor
    static var textTertiary: Color { get }          // NSColor.tertiaryLabelColor
    static var separator: Color { get }             // NSColor.separatorColor
    static var accent: Color { get }                // Asset "AccentColor", fallback #FFB000 until Task 18
    static var success: Color { get }               // NSColor.systemGreen
    static var warning: Color { get }               // NSColor.systemOrange
    static var danger: Color { get }                // NSColor.systemRed
    static var selection: Color { get }             // NSColor.selectedContentBackgroundColor
    static func resolved(_ color: Color, appearance: NSAppearance.Name) -> NSColor
    static func contrastRatio(_ a: NSColor, _ b: NSColor) -> Double   // WCAG 2.x
}

enum AppMetrics {
    static let hitTarget: CGFloat = 28
    static let windowMin = CGSize(width: 980, height: 640)
    static let windowDefault = CGSize(width: 1280, height: 800)
    static let sidebarWidth: ClosedRange<CGFloat> = 220...340
    static let inspectorWidth: ClosedRange<CGFloat> = 260...520
}
```
`@MainActor enum UIComplianceSelfTest { static func run() -> Never }` prints JSON `{"ok": Bool, "checks": [String: Bool]}` and exits 0/1, matching `SelfTest`. AppKit appearance resolution and metrics run on the main thread.

- [ ] **Step 1: Write the failing test**

`UIComplianceSelfTest` checks:
```swift
checks["contrast.primary.light"]  = AppPalette.contrastRatio(textPrimary, windowBackground) >= 4.5
checks["contrast.primary.dark"]   = ... using .darkAqua ... >= 4.5
checks["contrast.secondary.light"] = ... >= 4.5
checks["contrast.secondary.dark"]  = ... >= 4.5
checks["contrast.tertiary.light"]  = ... >= 3.0
checks["contrast.tertiary.dark"]   = ... >= 3.0
checks["palette.dynamic"] = resolved(textPrimary, .aqua) != resolved(textPrimary, .darkAqua)
checks["metrics.hitTarget"] = AppMetrics.hitTarget >= 28
checks["metrics.windowMin"] = AppMetrics.windowMin.width >= 980 && AppMetrics.windowMin.height >= 640
checks["metrics.sidebarRange"] = AppMetrics.sidebarWidth.lowerBound >= 220
checks["metrics.inspectorRange"] = AppMetrics.inspectorWidth.lowerBound >= 260
```
Resolve colors inside `NSAppearance(named:)!.performAsCurrentDrawingAppearance { ... }`.

- [ ] **Step 2: Run to see it fail**

Run: `swift build`
Expected: compile errors — `AppPalette`/`AppMetrics`/`UIComplianceSelfTest` undefined.

- [ ] **Step 3: Implement `Palette.swift`**

Use `Color(nsColor: .windowBackgroundColor)` etc. so the values are dynamic. `resolved` uses `usingColorSpace(.sRGB)` after performing the appearance; `contrastRatio` implements relative luminance `(L1 + 0.05) / (L2 + 0.05)`.

- [ ] **Step 4: Add the flag and register the test**

In `CowcatAIApp.init()`: `if args.contains("--ui-compliance-test") { UIComplianceSelfTest.run() }`. Add to CI after `--ui-test`, and lower `ui_lint_baseline.txt` for the files changed here.

- [ ] **Step 5: Migrate the forced-dark screens and shell surfaces**

Replace `AppTheme.surface/canvas/elevated/accent/textPrimary/textSecondary/textTertiary/separator/selection` with the `AppPalette` equivalents; delete those members from `SheetChrome.swift`. Remove all five `preferredColorScheme(.dark)` calls. Do not change layout in this task.

- [ ] **Step 6: Run the tests**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: `"ok": true` and all checks true.

Run: `./scripts/ui_check.sh`
Expected: PASS with a lower `forced-dark` count (0) and unchanged-or-lower others.

- [ ] **Step 7: Commit**

```bash
git add Sources/CowcatAI/Palette.swift Sources/CowcatAI/UIComplianceSelfTest.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/SheetChrome.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/ShortcutsView.swift Sources/CowcatAI/RouterDashboardView.swift Sources/CowcatAI/RouterApprovalSheet.swift Sources/CowcatAI/ModelServerView.swift Sources/CowcatAI/ResearchView.swift scripts/ui_lint_baseline.txt .github/workflows/ci.yml
git commit -m "feat(ui): semantic palette, metrics, and compliance selftest"
```

---

## Phase 1 — Native window shell

### Task 3: Main window shell, toolbar, title

**Files:**
- Create: `Sources/CowcatAI/WindowState.swift`
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (scene, default size, toolbar style)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove app bar/status strip; install toolbar; slim `ContentView`)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift` (window metrics checks)

**Interfaces:**
```swift
@MainActor final class WindowUIState: ObservableObject {
    @Published var columns: NavigationSplitViewVisibility = .all
    @Published var showInspector = false
    @Published var inspectorTab: InspectorTab = .dispatcher
    @Published var showBionicImport = false
}
enum InspectorTab: String, CaseIterable, Identifiable { case dispatcher, activity; var title: String; var symbol: String }
enum WindowTitle {
    static func text(chat: String?, workspace: String) -> String   // chat title; never the app name
}
```
Scene:
```swift
WindowGroup("cowcat.ai", id: "main") { ContentView() }
    .defaultSize(width: AppMetrics.windowDefault.width, height: AppMetrics.windowDefault.height)
    .windowToolbarStyle(.unified)
    // Keep the existing inline .commands until Task 7 replaces them.
```

- [ ] **Step 1: Extend the failing checks**

Add `checks["toolbar.windowMin"] = AppMetrics.windowMin.width >= 980`, and a pure `WindowTitle.text(chat:workspace:)` helper (returns the chat title, never "cowcat.ai") with checks for non-empty and not equal to the app name.

- [ ] **Step 2: Run to see it fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `WindowTitle` missing.

- [ ] **Step 3: Implement `WindowState.swift`**

Move the `UIState` booleans that survive (`showInspector`, `showBionicImport`) and add `columns`/`inspectorTab`. Tool booleans are removed here and replaced by window openers in Phase 3; keep temporary no-op properties only if a later task needs them (do not add new state).

- [ ] **Step 4: Replace the VStack shell with `NavigationSplitView`**

```swift
NavigationSplitView(columnVisibility: $ui.columns) {
    SidebarView(...)                       // Task 4; temporary placeholder Text until then
} detail: {
    ChatWorkspaceView(...)                 // Task 5/6; existing ChatPaneView until then
}
.inspector(isPresented: $ui.showInspector) { … }   // Task 5 placeholder
.navigationTitle(WindowTitle.text(...))
.navigationSubtitle(workspace.name)
.toolbar { mainToolbar }
```
Delete `appBar` and `statusStrip`. The transcript/panes keep their current layout inside the detail until Task 5.

- [ ] **Step 5: Build the toolbar groups**

- `.navigation` (leading): sidebar toggle button (`Image(systemName: "sidebar.leading")`, action flips `columns`), workspace `Menu`, chat history `Menu`.
- `.principal`: chat title `Menu` (Delete Chat…, Copy Transcript) with a chevron; text uses `.headline`.
- `.primaryAction` (trailing): model `Menu`, reasoning `Menu`, dispatcher `Picker` (menu style, not segmented, to save width), inspector toggle. The More `Menu` (Import, tools, shortcuts) arrives with Task 7 once the commands exist.
- Streaming indicator: `ProgressView().controlSize(.small)` in the title item, with `.accessibilityLabel("Model is thinking")`; no "thinking" capsule.
- Add `.toolbar(removing: .sidebarToggle)` so the custom toggle is the only one.

- [ ] **Step 6: Window configuration**

Keep native tabbing (`NSWindow.allowsAutomaticWindowTabbing = true`); keep `tabbingIdentifier`; enforce `AppMetrics.windowMin` and repair offscreen/small frames. Remove `setActivationPolicy(.regular)` and `activate(ignoringOtherApps:)` from `ContentView.onAppear`. Remove the global `.font(.custom(...))` from the root; the transcript keeps its renderer font.

- [ ] **Step 7: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: PASS.

Launch, then check: title shows the chat, app name absent; toolbar has ≤3 groups; resizing to 980×640 keeps controls visible; full screen and tabs work.

- [ ] **Step 8: Commit**

```bash
git add Sources/CowcatAI/WindowState.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): native window shell with unified toolbar and title"
```

---

### Task 4: Sidebar navigation

**Files:**
- Create: `Sources/CowcatAI/SidebarModel.swift`
- Create: `Sources/CowcatAI/SidebarView.swift`
- Modify: `Sources/CowcatAI/ContentView.swift` (replace placeholder)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
enum SidebarSelection: Hashable { case chat(String); case workspace(String) }
enum SidebarModel {
    static func filteredChats(_ chats: [SessionIndexEntry], query: String) -> [SessionIndexEntry]
    static func filteredWorkspaces(_ workspaces: [Workspace], query: String) -> [Workspace]
    static func workspaceGroup(_ ws: Workspace) -> String        // "This Mac", "LM Link", "Remote"
    static func selectionAfterDelete(_ selection: SidebarSelection?,
                                     remaining: [SessionIndexEntry],
                                     fallbackChatID: String?) -> SidebarSelection?
}
```
`SidebarView` observes `PaneStore` and the active `ChatModel`.

- [ ] **Step 1: Write failing checks**

- Query filters chats case- and diacritic-insensitively; empty query returns all.
- Workspace groups map `.local` → "This Mac", `.linkDevice` → "LM Link", `.remoteHTTP`/`.ssh` → "Remote".
- Deleting the selected chat selects `fallbackChatID`, or the first remaining chat, or returns nil when none exist.
- `SidebarSelection` round-trips through `Hashable`.

Add these checks to `--ui-compliance-test`.

- [ ] **Step 2: Run to see them fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `SidebarModel` undefined.

- [ ] **Step 3: Implement `SidebarModel` and `SidebarView`**

`List(selection: $selection)` with `@State private var selection: SidebarSelection?` and two sections:
- **Chats**: a `Button("New Chat", systemImage: "square.and.pencil")` row first, then session rows (title + relative date via `.caption`/`.secondary`), tags `.chat(id)`.
- **Workspaces**: rows grouped under "This Mac", "LM Link", "Remote" headers, icon from `WorkspaceKind`, name + `.menuDetail`, checkmark for the active workspace, tags `.workspace(id)`.

Add `.searchable(text: $query, placement: .sidebar)`, `.listStyle(.sidebar)`, frame `minWidth: 220, idealWidth: 260, maxWidth: 340`. Context menus: Delete Chat… (chat, `.alert` with destructive Delete + Cancel), Use / Reveal in Finder / Edit in Settings… / Remove (workspace; Remove only for remote kinds). No bottom bar; New Chat is at the top and in the menu.

- [ ] **Step 4: Wire selection to models**

`.chat(id)` → `chat.selectSession(id)` on the active pane; `.workspace(id)` → `panes.switchWorkspace(id)` and reset selection to `.chat(chat.currentSessionId)`. Keep the sidebar selection in sync when the chat changes elsewhere (`.onChange`).

- [ ] **Step 5: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: PASS.

Launch: switching chats/workspaces updates the detail; search narrows both sections; the sidebar hides/shows from the toolbar and the View menu (menu arrives in Task 7); width persists across relaunch.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/SidebarModel.swift Sources/CowcatAI/SidebarView.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): native sidebar for chats and workspaces"
```

---

### Task 5: Inspector and standard split panes

**Files:**
- Create: `Sources/CowcatAI/ActivityInspector.swift`
- Create: `Sources/CowcatAI/SystemSplitView.swift`
- Modify: `Sources/CowcatAI/ContentView.swift` (replace the 3-column HStack and custom handles)
- Modify: `Sources/CowcatAI/Panes.swift` (remove drag-handle math, keep fraction persistence)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
struct SystemSplitView<Primary: View, Secondary: View>: NSViewRepresentable {
    @Binding var fraction: Double          // 0.2...0.8, persisted by PaneStore
    let primary: Primary
    let secondary: Secondary
}
extension PaneStore { func setSplitFraction(_ value: Double) }   // clamps via SplitGeometry, persists
struct ActivityInspector: View {
    @ObservedObject var chat: ChatModel
    @Binding var tab: InspectorTab
}
```

- [ ] **Step 1: Write failing checks**

- `SystemSplitView` clamps `fraction` through `SplitGeometry` on construction (reuse existing `--ui-test` split checks; do not duplicate the math).
- `InspectorTab.allCases` titles are non-empty and unique.
- `PaneStore` still restores `isSplit` and fraction after a simulated toggle/reset (existing behavior).

- [ ] **Step 2: Run to see it fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `SystemSplitView`/`ActivityInspector` undefined.

- [ ] **Step 3: Implement `SystemSplitView`**

Wrap `NSSplitView` (`isVertical = true`, `dividerStyle = .thin`, `autosaveName = "cowcat.ai.ChatSplit"`), host both SwiftUI views with `NSHostingView`, set `contentHuggingPriority(.defaultLow)` and `contentCompressionResistancePriority(.defaultLow)` on both hosting views, and implement `splitView(_:constrainMinCoordinate:ofSubviewAt:)` / `splitView(_:constrainMaxCoordinate:ofSubviewAt:)` so neither pane collapses below 360 pt. Clamp to `SplitGeometry` bounds and update the binding from the delegate. Bind with `Binding(get: { panes.splitFraction }, set: { panes.setSplitFraction($0) })`; the setter clamps and persists. Keep the fraction in `PaneStore` for testability. Do not draw a custom divider.

- [ ] **Step 4: Implement the inspector**

Segmented `Picker` (Dispatcher / Activity) in the inspector header. Dispatcher shows `MetalView(chat.dispatcherTranscript)`; Activity shows `MetalView(chat.activityTranscript)` (thinking + full tool output), exactly the two panes the right column shows today. Use `.frame(minHeight: 160)`; padding 8. Footer: `LabeledContent("Context", value: Text(verbatim: TechnicalFormat.count(...)))` and the selected model's label. No version/memory.

- [ ] **Step 5: Replace the detail layout**

When `panes.isSplit`: `SystemSplitView(fraction: $panes.splitFraction) { ChatPaneView(primary) ; ChatPaneView(secondary) }`. Otherwise a single `ChatPaneView`. Delete `SplitHandleView` and the activity-width state. Add `.inspectorColumnWidth(min: 260, ideal: 360, max: 520)`.

- [ ] **Step 6: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test && .build/debug/CowcatAI --ui-test`
Expected: PASS (including existing split geometry checks).

Launch: drag the 1 pt divider; toggle split and inspector from the More menu (temporary) / View menu (Task 7); both panes remain usable at 980×640.

- [ ] **Step 7: Commit**

```bash
git add Sources/CowcatAI/ActivityInspector.swift Sources/CowcatAI/SystemSplitView.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/Panes.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): standard split view and trailing inspector"
```

---

### Task 6: Composer and content chrome

**Files:**
- Create: `Sources/CowcatAI/ComposerView.swift`
- Modify: `Sources/CowcatAI/ContentView.swift` (remove `inputBar`, `paneBar`, `statusBadge` custom capsules)
- Modify: `Sources/CowcatAI/ChatModel.swift` (only if a send/newline helper is needed; no behavior change)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
struct ComposerView: View {
    @ObservedObject var chat: ChatModel
    var onSend: () -> Void
    var onStop: () -> Void
}
enum ComposerPolicy {
    static func canSend(text: String, isStreaming: Bool) -> Bool
    static func handleReturn(shift: Bool, text: String) -> ComposerReturn   // .send / .newline
}
enum ComposerReturn { case send, newline }
```

- [ ] **Step 1: Write failing checks**

- `canSend` trims whitespace, rejects empty and streaming.
- Return sends when the field is non-empty and Shift is not pressed; Shift+Return is a newline; empty Return is a newline.
- Placeholder text contains no ellipsis.
- Context estimate uses `TechnicalFormat.count` (raw, no grouping) — assert `"ctx 12481"` for 12481.

- [ ] **Step 2: Run to see them fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `ComposerPolicy` undefined.

- [ ] **Step 3: Implement `ComposerView`**

`TextField("Message", text: $chat.composer.text, axis: .vertical)` with `.lineLimit(1...8)`, `.font(.body)`, `.textFieldStyle(.plain)`, inside a rounded container filled with `AppPalette.controlBackground`, 1 pt `separator` border, and an accent focus ring driven by `@FocusState`. Buttons: `Send` `.borderedProminent`, `Stop` `.bordered` with `Label("Stop", systemImage: "stop.fill")`; `⌘↩` on Send. Context estimate: `.caption`, `.secondary`, `.monospacedDigit()`, `Text(verbatim:)`. Keep the file-drop target with an accent stroke when targeted.

- [ ] **Step 4: Remove pane-bar and status-badge chrome**

Chat title/model/reasoning/dispatch move to the toolbar (Task 3); only the split-pane header remains, with standard text and a `Menu` for that pane's model. Remove the custom capsule status badge; use a `Label` with the activity icon + text and a plain tint (symbol carries meaning), or a `ProgressView` while streaming.

- [ ] **Step 5: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: PASS.

Launch: type, Shift+Return for a newline, Return/Cmd+Return to send; drop a file; stop a stream; confirm the composer never covers transcript text (layout space, not overlay).

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/ComposerView.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/ChatModel.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): standard composer and content chrome"
```

---

## Phase 2 — Commands and settings

### Task 7: Command catalog, menu bar, shortcuts window

**Files:**
- Create: `Sources/CowcatAI/AppCommand.swift`
- Create: `Sources/CowcatAI/CowcatAICommands.swift`
- Create: `Sources/CowcatAI/ShortcutsWindow.swift`
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (replace inline `.commands`)
- Modify: `Sources/CowcatAI/ContentView.swift` (publish focused context; More menu uses catalog)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
enum CommandID: String, CaseIterable { case about, settings, newChat, newWindow, newTab, openWorkspace, importBionic, closeTab, closeWindow, find, copyTranscript, toggleSidebar, toggleInspector, toggleToolbar, splitPane, largerText, smallerText, send, stop, regenerate, deleteChat, chooseModel, reasoning, useDispatcher, showMarkdown, showSkills, showModelServer, showMobile, showResearch, showDispatcher, showRemoteFiles, showShortcuts, showHelp, showReleaseNotes, reportIssue }

struct ShortcutSpec: Equatable {
    var key: String; var modifiers: EventModifiers
    var display: String { get }                 // "⇧⌘M"
    var keyboardShortcut: KeyboardShortcut { get }
}
enum MenuGroup: String, CaseIterable { case app, file, edit, view, chat, model, tools, window, help }
struct CommandSpec: Identifiable {
    let id: CommandID; let title: String; let alternateTitle: String?   // "Hide Sidebar" when on
    let group: MenuGroup; let shortcut: ShortcutSpec?; let symbol: String?
}
enum CommandCatalog { static let all: [CommandSpec]; static func spec(_ id: CommandID) -> CommandSpec }

@MainActor final class ChatCommandContext: ObservableObject {
    weak var chat: ChatModel?
    weak var panes: PaneStore?
    weak var ui: WindowUIState?
    var title: String { get }
    var isStreaming: Bool { get }
    var canSend: Bool { get }
    var models: [(id: String, label: String)] { get }
    var selectedModel: String { get }
    var reasoning: String { get }
    var dispatcherEnabled: Bool { get }
    func send(); func stop(); func regenerate()
    func newChat(); func deleteChat(); func copyTranscript()
    func selectModel(_ id: String); func setReasoning(_ level: String); func setDispatcher(_ on: Bool)
    func toggleSplit()
}
```

- [ ] **Step 1: Write failing catalog checks**

Add `checks["command.context.reference"] = ChatCommandContext.self is AnyObject.Type` as a guard against regressing to a closure struct.

- Every `CommandID` has exactly one `CommandSpec`; titles non-empty; groups cover all `MenuGroup` cases that have commands.
- Shortcuts are unique across the catalog (compare key + modifiers).
- Standard shortcuts match the spec: Settings `⌘,`, New Chat `⌘N`, New Window `⇧⌘N`, Close Tab `⌘W`, Close Window `⇧⌘W`, Find `⌘F`, Copy Transcript `⇧⌘C`, Show/Hide Sidebar `⌃⌘S`, Inspector `⇧⌘I`, Toolbar `⌥⌘T`, Split `⌥⌘S`, Larger/Smaller `⌘+`/`⌘−`, Send `⌘↩`, Stop `⌘.`, Regenerate `⌘R`, Shortcuts `⌘?`.
- No shortcut uses Control alone as its only modifier except the system-standard `⌃⌘S`; no shortcut collides with `⌘M`, `⌘H`, `⌘Q`, `⌘Z/X/C/V/A`.
- `ShortcutSpec("m", [.shift, .command]).display == "⇧⌘M"`.
- Toggle commands (`toggleSidebar`, `toggleInspector`, `toggleToolbar`) have a non-nil `alternateTitle`; their title flips with state. Dispatcher is a menu `Toggle` (checkmark), not a title-flipping button.

- [ ] **Step 2: Run to see them fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `CommandCatalog` undefined.

- [ ] **Step 3: Implement `AppCommand.swift`**

`CommandCatalog.all` contains the specs from the spec's command table, with SF Symbols for common actions. `ShortcutSpec.display` orders modifiers Control, Option, Shift, Command and maps Return/Escape/Plus/Minus to `↩`, `⎋`, `+`, `−`. `keyboardShortcut` returns `.defaultAction`-free `KeyboardShortcut(key, modifiers:)`.

- [ ] **Step 4: Implement `CowcatAICommands` with focused values**

```swift
struct ChatCommandKey: FocusedValueKey { typealias Value = ChatCommandContext }
extension FocusedValues { var chatCommands: ChatCommandContext? { get set } }

struct CowcatAICommands: Commands {
    @FocusedValue(\.chatCommands) private var chat
    var body: some Commands {
        CommandGroup(replacing: .appInfo) { CommandButton(.about) }
        CommandGroup(replacing: .newItem) { CommandButton(.newChat); CommandButton(.newWindow); CommandButton(.newTab); CommandButton(.openWorkspace) }
        CommandGroup(after: .newItem) { CommandButton(.importBionic); CommandButton(.closeWindow) }
        CommandGroup(replacing: .saveItem) { }              // no document save
        CommandGroup(after: .pasteboard) { CommandButton(.find); CommandButton(.copyTranscript) }
        CommandGroup(after: .toolbar) { CommandButton(.toggleSidebar); CommandButton(.toggleInspector); CommandButton(.toggleToolbar) }
        CommandGroup(after: .sidebar) { CommandButton(.splitPane); CommandButton(.largerText); CommandButton(.smallerText) }
        CommandMenu("Chat") { CommandButton(.send); CommandButton(.stop); CommandButton(.regenerate); Divider(); CommandButton(.deleteChat) }
        CommandMenu("Model") { … model buttons from chat.models …; CommandButton(.useDispatcher) }
        CommandMenu("Tools") { CommandButton(.showMarkdown); … ; CommandButton(.showRemoteFiles) }
        CommandGroup(replacing: .help) { CommandButton(.showHelp); CommandButton(.showShortcuts); CommandButton(.showReleaseNotes); CommandButton(.reportIssue) }
    }
}
```
`CommandButton(id:isOn:action:)` reads `CommandCatalog.spec(id)`, uses `alternateTitle` when `isOn == true` (Show/Hide), applies `.keyboardShortcut` when present, disables when the focused context is absent (or per-action predicate), and calls the matching method on the context. Do not duplicate the system-provided Close (⌘W), Minimize, Zoom, Enter Full Screen, Services, Hide, or Quit items; verify them in the File/Window/App menus and add only what SwiftUI does not supply (for example Close Window ⇧⌘W in a tabbed window). Publish `.focusedSceneValue(\.chatCommands, ChatCommandContext())` in `ContentView` (one context per window, holding weak references to that window's `ChatModel`, `PaneStore`, and `WindowUIState`). A reference type keeps menu enablement stable while focus moves into the composer or a table; do not store per-action closures in the focused value. Until Task 18 adds `AboutPanel`, the About button calls `NSApplication.orderFrontStandardAboutPanel(nil)`. Do **not** mount a Settings item here: Task 8 adds the settings scene and replaces `.appSettings` with a `SettingsLink` driven by the same catalog entry.

- [ ] **Step 5: Tool-window commands and shortcuts window**

Tools open windows via `@Environment(\.openWindow)` (Phase 3 adds the scenes; until then, commands are disabled/no-op). Reuse `CommandSpec.alternateTitle` and the same catalog in the More menu and the Keyboard Shortcuts window. Replace `ShortcutsView` sheet with `ShortcutsWindow` (a `Window` scene in Phase 3) that renders `CommandCatalog.all` grouped by `MenuGroup` in a `Table` (Command, Shortcut). Delete the hand-written shortcut list.

- [ ] **Step 6: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: PASS.

Walk the menu bar: App/File/Edit/View/Chat/Model/Tools/Window/Help present; Settings in App; every toolbar item has a menu equivalent; unavailable commands disabled, not hidden; shortcuts appear in menus.

- [ ] **Step 7: Commit**

```bash
git add Sources/CowcatAI/AppCommand.swift Sources/CowcatAI/CowcatAICommands.swift Sources/CowcatAI/ShortcutsWindow.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): menu-bar command catalog and shortcuts window"
```

---

### Task 8: Settings window

**Files:**
- Create: `Sources/CowcatAI/SettingsView.swift` (moved from `ContentView.swift`)
- Create: `Sources/CowcatAI/SettingsPanes.swift` (General, Appearance, Models, Workspaces, Tools, Advanced)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove `SettingsView`, `SettingsDraft`, settings sheet, `SettingsTool`)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (`Settings` scene; remove settings notification/command)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, appearance, models, workspaces, tools, advanced
    var title: String; var symbol: String
}
enum SettingsState {
    static let lastPaneKey = "cowcat.ai.SettingsPane"
    static func restored(from raw: String?) -> SettingsPane   // default .general
}
enum GeneralInfo {
    static func versionLine(app: String, dispatcher: String) -> String   // "cowcat.ai 0.62.2 · dispatcher 0.8.1"
}
```

- [ ] **Step 1: Write failing checks**

- `SettingsPane.allCases` has six unique non-empty titles/symbols.
- `SettingsState.restored(from: "workspaces") == .workspaces`; unknown/nil → `.general`.
- The General pane's version text includes both app and dispatcher versions (pure `GeneralInfo.versionLine(app:dispatcher:)` helper).

- [ ] **Step 2: Run to see it fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `SettingsPane` undefined.

- [ ] **Step 3: Add the `Settings` scene and mount its menu item once**

```swift
Settings { SettingsView() }
```
In `CowcatAICommands`, add exactly one settings item so it is not duplicated by the scene:
```swift
CommandGroup(replacing: .appSettings) {
    SettingsLink { Text(CommandCatalog.spec(.settings).title) }
        .keyboardShortcut(CommandCatalog.spec(.settings).shortcut!.keyboardShortcut)
}
```
Remove `.showSettingsSheet` notification, the old `Settings...` button, and `UIState.showSettings`. The scene supplies the window; the catalog supplies the title and `⌘,`.

`SettingsLink` with an explicit shortcut compiles against a macOS 14 target, but verify at runtime that the App menu shows **one** Settings item with `⌘,` (no duplicate key equivalent). If a duplicate appears, remove the explicit `.keyboardShortcut` and let the scene supply the standard item.

- [ ] **Step 4: Move and rebuild the settings UI**

`TabView(selection:)` with `.tabItem { Label(pane.title, systemImage: pane.symbol) }`; each pane is `Form { Section { … } }.formStyle(.grouped)`. Use `LabeledContent` for rows, `Picker`/`Toggle`/`TextField` standard styles, and `ContentUnavailableView` for empty lists. General contains version, dispatcher version, memory (moved from the deleted status strip), workspace folder with Choose/Reveal, and Help links. Appearance contains transcript theme (Task 16 adds the actual control; until then text size + show tool calls). Persist the last pane with `@AppStorage(SettingsState.lastPaneKey)`.

- [ ] **Step 5: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: PASS.

Launch: `⌘,` opens the settings window; each tab shows; close/reopen restores the last pane; the window title reflects the pane; minimize/zoom behavior is system-standard.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/SettingsView.swift Sources/CowcatAI/SettingsPanes.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): move settings to a native settings window"
```

---

## Phase 3 — Tool windows

### Task 9: Tool-window infrastructure and Local Model Server

**Files:**
- Create: `Sources/CowcatAI/ToolWindows.swift` (`ToolWindowID`, `WorkspaceTarget`, `MobileTarget`)
- Create: `Sources/CowcatAI/ModelServerWindow.swift` (rewrite of `ModelServerView` chrome)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (window scenes)
- Modify: `Sources/CowcatAI/LMSServer.swift` (`static let shared`)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove model-server sheet/state)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
enum ToolWindowID: String, CaseIterable {
    case modelServer = "model-server", research = "research", dispatcher = "dispatcher"
    case skills = "skills", markdown = "markdown", mobile = "mobile"
    case shortcuts = "shortcuts", remoteFiles = "remote-files"
}
struct WorkspaceTarget: Codable, Hashable {
    var path: String; var ssh: SSHConfig?
    init(workspace: Workspace)
    var backend: WorkspaceBackend { get }        // SSHBackend or LocalBackend
}
struct MobileTarget: Codable, Hashable { var path: String; var isLocal: Bool }
@MainActor final class ToolContext: ObservableObject {
    static let shared = ToolContext()
    @Published var workspace: WorkspaceTarget?
    @Published var markdownURL: URL?
    @Published var ssh: SSHConfig?
    @Published var mobile: MobileTarget?
}
```
`ToolContext` is the single source of target state for single-instance tool windows. A command sets the relevant field, then calls `openWindow(id:)`; the window observes the shared context and updates in place. Tool windows are `Window` scenes (one instance), not `WindowGroup(for:)`, so changing a workspace never spawns a duplicate. Markdown is also a single viewer window that replaces its file.

`ModelServerWindow` takes only `LMSServerStore.shared`; it no longer needs a `ChatModel`. Remote endpoints come from `WorkspaceStore.customWorkspaces()`. After load/unload it posts `Notification.Name.cowcatAIModelsChanged`; `ChatModel.init` observes that notification and calls `refreshModels()` (one line, no new state). Post from the main actor (`Task { @MainActor in ... }`).
Scenes added in this task (the remaining tool scenes are added by their own tasks, once their views exist):
```swift
Window("Local Model Server", id: ToolWindowID.modelServer.rawValue) { ModelServerWindow(store: .shared) }
Window("Keyboard Shortcuts", id: ToolWindowID.shortcuts.rawValue) { ShortcutsWindow() }
```
Each later task adds one `Window` scene, for example `Window("Data Mining", id: ToolWindowID.research.rawValue) { ResearchWindow(context: .shared) }`. Do not add a scene before its view type exists.

- [ ] **Step 1: Write failing checks**

- `ToolWindowID.allCases` raw values are unique and non-empty.
- `WorkspaceTarget(workspace:)` round-trips through JSON for local, SSH, and HTTP workspaces; `.backend` returns `SSHBackend` for SSH and `LocalBackend` otherwise.
- `MobileTarget` round-trips and preserves `isLocal`.
- `ToolContext.shared` is a single instance; setting `workspace`/`ssh`/`mobile` publishes one change and clears nothing else.

- [ ] **Step 2: Run to see them fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `ToolWindowID` undefined.

- [ ] **Step 3: Implement the infrastructure**

Add `LMSServerStore.shared = LMSServerStore()` (keep `init(executableURL:)` for tests). Replace `ContentView`'s `@StateObject modelServer` with `@ObservedObject ... = .shared`. Add the `.cowcatAIModelsChanged` notification (posted on the main actor) and the `ChatModel` observer. Tool commands from Task 7 set `ToolContext.shared` and call `openWindow(id:)`; remove `showModelServer` state and the sheet.

- [ ] **Step 4: Rewrite the Model Server window**

`NavigationSplitView`: sidebar lists This Mac, LM Link devices, remote endpoints (`WorkspaceStore.customWorkspaces()`); detail has a `GroupBox`/`Form` server card (status, Start/Stop prominent, executable path), a load-options `DisclosureGroup`, and a models `Table` (Model, Publisher, Size, State) with `.searchable`. Toolbar: Refresh, Start/Stop, Load/Unload. Use `ContentUnavailableView` when `lms` is missing or no models are found. Error text inline, no alert. Loading/unloading posts `.cowcatAIModelsChanged`.

- [ ] **Step 5: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test && .build/debug/CowcatAI --model-server-test`
Expected: PASS.

Launch: Tools > Local Model Server opens a separate window; start/stop/load still work; closing the window does not stop the server; reopening shows current state.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/ToolWindows.swift Sources/CowcatAI/ModelServerWindow.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/LMSServer.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): tool window infrastructure and model server window"
```

---

### Task 10: Data Mining (research) window

**Files:**
- Create: `Sources/CowcatAI/ResearchWindow.swift`
- Modify: `Sources/CowcatAI/ResearchView.swift` (remove sheet chrome, forced dark, custom header)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (add the Data Mining `Window` scene)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove research sheet/state)

**Interfaces:**
```swift
struct ResearchWindow: View {
    @ObservedObject var context: ToolContext
}
```
Step 2 adds the `Window` scene. `ResearchWindow` requires `context.workspace`; when it is nil, show `ContentUnavailableView("No workspace", ...)` with a button that opens Settings. On workspace change, swap the `ResearchStore` from `ResearchStoreRegistry` and clear the transient draft; do not keep the previous workspace's tasks on screen. Build the store with `ResearchStoreRegistry.shared.store(workspaceURL: URL(fileURLWithPath: workspace.path), backend: workspace.backend)`. Use `AppSettings.serverURLString()` and the `WorkspaceStore` catalog (`customWorkspaces()` + `cachedLinkWorkspaces()`) for `ResearchModelDiscovery`; no `ChatModel` is captured. Put `.defaultSize(width: 1060, height: 720)` on that scene.

- [ ] **Step 1: Adapt the view**

Remove `@Environment(\.dismiss)`, the header `SheetTitle`, the Close button, `.preferredColorScheme(.dark)`, `.background(AppTheme.surface)`, and all `AppTheme` uses. Replace the task sidebar with a `List(selection:)` + `.searchable`; keep the detail form but use `Form` sections and `LabeledContent` for parameters. Toolbar: Run (`.borderedProminent`), Cancel, Refresh. Status/errors inline.

- [ ] **Step 2: Add the scene and menu wiring**

Set `ToolContext.shared.workspace = WorkspaceTarget(workspace: chat.activeWorkspace)`, then `openWindow(id: ToolWindowID.research.rawValue)`. Keep the existing `⇧⌘R` shortcut from the command catalog.

- [ ] **Step 3: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test && .build/debug/CowcatAI --research-test`
Expected: PASS.

Launch: Data Mining opens for the active workspace, runs a task, sources render, closing/reopening preserves the selected task via `ResearchStoreRegistry`.

- [ ] **Step 4: Commit**

```bash
git add Sources/CowcatAI/ResearchWindow.swift Sources/CowcatAI/ResearchView.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/ContentView.swift
git commit -m "feat(ui): data mining as a native window"
```

---

### Task 11: Dispatcher dashboard window

**Files:**
- Create: `Sources/CowcatAI/DispatcherWindow.swift`
- Modify: `Sources/CowcatAI/RouterDashboardView.swift` (tabs, tables, no forced dark/custom chrome)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (add the Dispatcher `Window` scene)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove dispatcher sheet/state)

**Interfaces:** `Window("Dispatcher", id: ToolWindowID.dispatcher.rawValue) { DispatcherWindow() }`, `.defaultSize(width: 900, height: 640)`.

- [ ] **Step 1: Rebuild the dashboard**

Add `Window("Dispatcher", id: ToolWindowID.dispatcher.rawValue) { DispatcherWindow() }` to `CowcatAIApp`.

`TabView` with Overview, Queue, Cost, Activity. Overview: `Form`/`LabeledContent` metrics with `.monospacedDigit()`. Queue: `Table` (id, model, state, age). Cost: `Table` (family, requests, tokens, cost) using `TechnicalFormat`. Activity: existing log with `.searchable`. Toolbar: Refresh, Paid toggle (with `.alert` confirmation). `ContentUnavailableView` for router/network errors; no alert at launch.

- [ ] **Step 2: Remove forced dark and custom palette**

Use `AppPalette`; status = `Label` + symbol + text, never color alone. Remove the custom header/Close button.

- [ ] **Step 3: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test && .build/debug/CowcatAI --dispatcher-log-test`
Expected: PASS.

Launch: `⇧⌘D` opens the window; tabs switch; refresh updates; paid toggle confirms; window is readable in Light appearance.

- [ ] **Step 4: Commit**

```bash
git add Sources/CowcatAI/DispatcherWindow.swift Sources/CowcatAI/RouterDashboardView.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/ContentView.swift
git commit -m "feat(ui): dispatcher dashboard as a native window"
```

---

### Task 12: Skills window with save/revert

**Files:**
- Create: `Sources/CowcatAI/SkillsWindow.swift`
- Modify: `Sources/CowcatAI/SkillsView.swift` (split view, toolbar, editor)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (add the Skills `Window` scene)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove skills sheet/state)
- Modify: `Sources/CowcatAI/SelfTest.swift` or `--skills-test` (dirty-state checks)

**Interfaces:**
```swift
struct SkillsWindow: View { @ObservedObject var context: ToolContext }
extension SkillEditor {
    var isDirty: Bool { get }          // text != originalText
    func markSaved()                    // called after SkillStore.saveConfig succeeds
    func revert()                       // reload() + clear dirty
}
```

- [ ] **Step 1: Write failing checks**

`--skills-test` gains: loading a skill sets `isDirty == false`; editing sets true; `revert()` restores the file text and clears dirty; the Save action writes and then `markSaved()` clears dirty; a failed write leaves dirty true and reports the error.

- [ ] **Step 2: Run to see it fail**

Run: `swift build && .build/debug/CowcatAI --skills-test`
Expected: FAIL — `save`/`isDirty` missing.

- [ ] **Step 3: Implement dirty/save/revert**

Store `originalText` on load/select and compare in `isDirty`. The view's Save action calls the existing `SkillStore.saveConfig`; on success it calls `editor.markSaved()`, on failure it keeps dirty and shows the returned message. `revert()` reloads from disk and clears dirty.

- [ ] **Step 4: Rebuild the window**

Add `Window("Skills", id: ToolWindowID.skills.rawValue) { SkillsWindow(context: .shared) }` to `CowcatAIApp`. `SkillsWindow` reads `context.workspace` and shows `ContentUnavailableView` when nil. Reload the skill list when the workspace changes. `NavigationSplitView`: sidebar skill list + `.searchable`; detail shows metadata and a `TextEditor` (`.font(.body.monospaced())` for config files) with file picker. Toolbar: Save (`⌘S`), Revert, Reveal in Finder. Add `⌘S` to the command catalog (Task 7) and enable it only when dirty. Guard window close with an `NSWindowDelegate` that presents a Save/Discard/Cancel alert when dirty.

- [ ] **Step 5: Verify**

Run: `swift build && .build/debug/CowcatAI --skills-test && .build/debug/CowcatAI --ui-compliance-test`
Expected: PASS.

Launch: edit, save, revert; close with unsaved edits → alert; cancel keeps the window open.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/SkillsWindow.swift Sources/CowcatAI/SkillsView.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/SelfTest.swift
git commit -m "feat(ui): skills editor window with explicit save and revert"
```

---

### Task 13: Markdown, Mobile, and Remote Files windows

**Files:**
- Create: `Sources/CowcatAI/MarkdownWindow.swift`
- Create: `Sources/CowcatAI/MarkdownTheme.swift`
- Create: `Sources/CowcatAI/MobileWindow.swift`
- Create: `Sources/CowcatAI/RemoteFilesWindow.swift`
- Modify: `Sources/CowcatAI/MarkdownViewer.swift` (remove custom header/black colors)
- Modify: `Sources/CowcatAI/MobileView.swift`, `Sources/CowcatAI/RemoteWorkspaceView.swift`
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (scenes: URL, `MobileTarget`, `SSHConfig`)
- Modify: `Sources/CowcatAI/ContentView.swift` (remove three sheets/states)

**Interfaces:**
```swift
enum MarkdownTheme {
    static var body: NSColor       // labelColor
    static var dim: NSColor        // secondaryLabelColor
    static var code: NSColor       // labelColor
    static var background: NSColor // textBackgroundColor
    static func apply(to: NSAppearance)
}
struct MarkdownWindow: View { @ObservedObject var context: ToolContext }
struct MobileWindow: View { @ObservedObject var context: ToolContext }
struct RemoteFilesWindow: View { @ObservedObject var context: ToolContext }
```

- [ ] **Step 1: Make the Markdown renderer appearance-aware**

Replace hardcoded `NSColor` values in `Markdown.swift`/`MarkdownViewer.swift` with `MarkdownTheme`; set `NSTextView.backgroundColor = .textBackgroundColor`, `textColor = .labelColor`, `drawsBackground = true`, `usesFindBar = true`. Add contrast checks for body/dim on background in both appearances to `--ui-compliance-test`.

- [ ] **Step 2: Rebuild the three windows**

- Markdown: `NavigationSplitView` sidebar (search) + read-only text view; toolbar Open/Reveal; window title = file name.
- Mobile: small `Form` (status, Start/Stop, attach command with Copy, model picker, error); `.frame(width: 460)`.
- Remote Files: `SystemSplitView` browser + editor/output; toolbar Refresh/Back/Reveal; standard text fields/buttons; no custom header.

- [ ] **Step 3: Scenes and menu wiring**

Add `Window("Markdown", id: ToolWindowID.markdown.rawValue) { MarkdownWindow(context: .shared) }`, plus the Mobile and Remote Files windows, to `CowcatAIApp`. Commands set `ToolContext.shared.markdownURL`, `.mobile`, or `.ssh`, then call `openWindow(id:)`. Remove the corresponding sheets and boolean state from `ContentView`; `Remote Files` is disabled unless the active workspace is SSH. A nil target shows `ContentUnavailableView` with an action, never a blank window.

- [ ] **Step 4: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test && .build/debug/CowcatAI --mobile-test`
Expected: PASS.

Launch: each tool opens its own window for the right workspace; Markdown is readable in Light/Dark; Mobile start/stop still works; Remote Files browses and runs a command.

- [ ] **Step 5: Commit**

```bash
git add Sources/CowcatAI/MarkdownWindow.swift Sources/CowcatAI/MarkdownTheme.swift Sources/CowcatAI/MobileWindow.swift Sources/CowcatAI/RemoteFilesWindow.swift Sources/CowcatAI/MarkdownViewer.swift Sources/CowcatAI/MobileView.swift Sources/CowcatAI/RemoteWorkspaceView.swift Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/ContentView.swift
git commit -m "feat(ui): markdown, mobile, and remote files as native windows"
```

---

## Phase 4 — Modality and content

### Task 14: Approval sheet, alerts, and non-blocking setup

**Files:**
- Create: `Sources/CowcatAI/ApprovalSheet.swift`
- Modify: `Sources/CowcatAI/ContentView.swift` (remove approval overlay, setup overlay, confirmationDialog)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
struct ApprovalSheet: View {
    let toolName: String
    let reason: String?
    let arguments: String
    var onDeny: () -> Void
    var onAlwaysAllow: () -> Void
    var onApprove: () -> Void
}
enum ApprovalPresentation {
    static let approveHasDefaultShortcut = false   // tested
    static func title(tool: String) -> String      // "Approve “shell_command”?"
    static let buttons: [ApprovalButton]           // [.cancel, .alwaysAllow, .approve], used by the view
}
enum ApprovalButton: String { case cancel, alwaysAllow, approve }
```

- [ ] **Step 1: Write failing checks**

- `ApprovalPresentation.approveHasDefaultShortcut == false`.
- Title is non-empty and includes the tool name.
- `ApprovalSheet` button order is Cancel, Always Allow, Approve (assert via a pure `ApprovalButtons` array used by the view).

- [ ] **Step 2: Run to see the fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `ApprovalPresentation` undefined.

- [ ] **Step 3: Implement the approval sheet**

Attach the sheet **once at the window level** (`ContentView`), bound to the active pane's `chat.pendingApproval`; a second pane's approval waits until the first is resolved, so there is never more than one sheet. Do not attach a sheet inside `ChatPaneView`.

`.sheet(isPresented: Binding(get: { activeChat.pendingApproval != nil }, set: { if !$0 { activeChat.deny() } }))` with `ApprovalSheet`. Arguments in a `ScrollView` with `.font(.body.monospaced())` + `.textSelection(.enabled)`; `Cancel` with `.cancelAction`; `Always Allow` bordered; `Approve` `.borderedProminent` **without** `.keyboardShortcut(.defaultAction)`; add `.interactiveDismissDisabled()` and treat Escape as deny. Explain why approval is required (reason line).

- [ ] **Step 4: Replace the setup overlay, verify the delete alert**

Delete chat was already converted to a destructive `.alert` in Task 4; verify it still works from the sidebar and the Chat menu.

Setup: remove the full-window overlay; show a dismissible inline banner at the top of the detail (`Label` + message + `Button("Recheck")` + `Button("Settings…")` opening the settings window). Startup never blocks and never alerts.

- [ ] **Step 5: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test && .build/debug/CowcatAI --always-allow-test`
Expected: PASS.

Launch: trigger a tool approval; Return in the composer cannot approve; Esc denies; Always Allow persists per the existing tests; delete a chat → alert; simulate a missing router → inline banner, app still usable.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/ApprovalSheet.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/UIComplianceSelfTest.swift
git commit -m "feat(ui): native approval sheet, alerts, and non-blocking setup"
```

---

### Task 15: Transcript engine evaluation (decision gate)

**Run this immediately after Task 2**, before Tasks 3–6. Its outcome decides how the transcript is hosted in the shell and inspector.

**Files:**
- Create: `Sources/CowcatAI/TranscriptTextView.swift` (prototype only)
- Create: `docs/superpowers/specs/2026-12-18-transcript-engine-eval.md`
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (`--transcript-bench` flag)

**Interfaces:**
```swift
struct TranscriptTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    let isStreaming: Bool
}
enum TranscriptBench {
    static func run() -> Never    // prints JSON timings, exits
}
```

- [ ] **Step 1: Build the prototype**

`NSScrollView` + `NSTextView` (TextKit 2, `isEditable = false`, `isSelectable = true`, `usesFindBar = true`, `isRichText = true`), replacing the text storage contents on each update; disable automatic spelling/quoting; set `textContainerInset` to match the renderer (24 pt). Batch updates on the main actor with `textStorage.beginEditing()` / `endEditing()` and coalesce to the existing 12 Hz publish cadence; unbatched per-token edits are the known TextKit CPU trap. Do not wire it into the app yet.

- [ ] **Step 2: Add the benchmark**

`--transcript-bench` generates 100k and 500k character transcripts, applies 720 updates at 12 Hz (1 second of streaming per 60 updates), and prints JSON with wall time, average update time, p95, and idle CPU estimate. Use `CFAbsoluteTimeGetCurrent`/`mach_absolute_time`; no UI.

- [ ] **Step 3: Run both implementations**

Run: `swift build -c release && .build/release/CowcatAI --transcript-bench`
Repeat with the Metal renderer by rendering the same strings offscreen (reuse `OffscreenFrame`/`MetalRenderer`). Record: idle CPU, streaming CPU, average/p95 update time at both sizes.

- [ ] **Step 4: Write the decision memo**

`docs/superpowers/specs/2026-12-18-transcript-engine-eval.md` records hardware, numbers, selection/find/VoiceOver results, and a decision:

- **Migrate** if TextKit 2 meets idle < 2%, streaming < 15%, p95 update < 16 ms at 100k, and no visible lag at 500k.
- **Optimize, then migrate** if it misses: record the bottleneck and the optimization attempted (chunked storage, viewport-only layout, batched attributes).
- **Keep Metal + schedule selection** only if optimization still misses the floor. Task 16 then ships theme/VoiceOver/copy/find, records R11.4 as unmet, and a follow-up plan implements renderer selection. This plan cannot claim full compliance until that follow-up ships.

- [ ] **Step 5: Commit**

```bash
git add Sources/CowcatAI/TranscriptTextView.swift Sources/CowcatAI/CowcatAIApp.swift docs/superpowers/specs/2026-12-18-transcript-engine-eval.md
git commit -m "perf: evaluate TextKit 2 transcript against the Metal renderer"
```

---

### Task 16: Transcript compliance (theme, accessibility, copy/find)

**Files:**
- Create: `Sources/CowcatAI/TranscriptTheme.swift`
- Modify: `Sources/CowcatAI/Renderer.swift` (theme colors, appearance observation) **or** `Sources/CowcatAI/ContentView.swift` and `ChatModel.swift` (if migrating to `TranscriptTextView`)
- Modify: `Sources/CowcatAI/ContentView.swift` (Copy Transcript command wiring)
- Modify: `Sources/CowcatAI/UIComplianceSelfTest.swift`

**Interfaces:**
```swift
enum TranscriptTheme: String, CaseIterable, Identifiable {
    case system, phosphor, highContrast
    var title: String
    func colors(for appearance: NSAppearance) -> TranscriptColors
}
struct TranscriptColors { let background: NSColor; let body: NSColor; let dim: NSColor; let accent: NSColor }
enum TranscriptAccessibility {
    static func value(for transcript: NSAttributedString) -> String   // plain text for VoiceOver/copy
}
```
If migrating: `TranscriptTextView` gains `.textSelection`, `.find`, links, and an accessibility value. If keeping Metal: `MetalView` gains `accessibilityRole = .staticText`, `accessibilityValue = chat.transcript.string`, a context menu (Copy, Select All, Copy Transcript), and a native find bar overlay that highlights ranges. **Exit criterion:** selection, copy, find, and VoiceOver all work. If the chosen path cannot deliver one of them, stop and write the follow-up plan; do not mark R11.4 satisfied.

- [ ] **Step 1: Write failing checks**

- Every theme resolves distinct colors in `.aqua` and `.darkAqua`; System equals label/textBackground; contrast body/background ≥ 4.5 and dim/background ≥ 4.5 in both appearances; high-contrast dim == body.
- `ChatModel.transcript.string` round-trips to the accessibility value helper (`TranscriptAccessibility.value(for:)`), non-empty for a non-empty transcript.
- Copy Transcript returns the plain string.

- [ ] **Step 2: Run to see them fail**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: FAIL — `TranscriptTheme` undefined.

- [ ] **Step 3: Implement the theme and appearance handling**

Replace the renderer's hardcoded clear color/white/amber with `TranscriptTheme`. On `viewDidChangeEffectiveAppearance`, re-rasterize (call `setNeedsDisplay` + mark dirty) and rebuild the texture. Respect `NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast` by selecting `highContrast`; respect Reduce Transparency by using an opaque background.

- [ ] **Step 4: Implement content behavior**

If the Task 15 memo says migrate: swap `MetalView` for `TranscriptTextView` in the chat/inspector, keep streaming at the existing update cadence, and remove the Metal view path. Keep `Renderer.swift` because `--perf` and the transcript benchmark use it; do not delete the shader build step. If the memo says keep Metal: add the accessibility wrapper, context menu, Copy Transcript, and find highlighting, and record selection as unmet; the plan's completion is gated on the follow-up selection plan.

- [ ] **Step 5: Add the theme picker**

Settings > Appearance: `Picker("Transcript theme", selection:)` with System/Phosphor/High contrast, `@AppStorage("cowcat.ai.TranscriptTheme")`; text-size controls remain. Default `.system`.

- [ ] **Step 6: Verify**

Run: `swift build && .build/debug/CowcatAI --ui-compliance-test && .build/debug/CowcatAI --stream-tail-test && .build/debug/CowcatAI --ui-test`
Expected: PASS.

Launch: switch Light/Dark; switch themes; select/copy text (or use Copy Transcript); find a phrase with `⌘F`; VoiceOver reads the transcript; Increase Contrast switches to the high-contrast theme.

- [ ] **Step 7: Commit**

```bash
git add Sources/CowcatAI/TranscriptTheme.swift Sources/CowcatAI/Renderer.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/ChatModel.swift Sources/CowcatAI/UIComplianceSelfTest.swift Sources/CowcatAI/TranscriptTextView.swift
git commit -m "feat(ui): appearance-aware transcript theme and accessible text"
```

---

### Task 17: Typography and control sweep

**Files:**
- Modify: all view files (`ContentView.swift`, `SidebarView.swift`, `ComposerView.swift`, `ActivityInspector.swift`, `ModelServerWindow.swift`, `ResearchView.swift`, `DispatcherWindow.swift`, `SkillsView.swift`, `MarkdownWindow.swift`, `MobileWindow.swift`, `RemoteFilesWindow.swift`, `SettingsPanes.swift`, `ShortcutsWindow.swift`, `ApprovalSheet.swift`)
- Modify: `Sources/CowcatAI/SheetChrome.swift` (delete `AppTheme` entirely) or delete the file if empty
- Modify: `scripts/ui_lint_baseline.txt` (to the final allowed counts)

**Interfaces:** none new; this task removes the legacy type/palette shims and applies the spec's table.

- [ ] **Step 1: Replace the type scale**

Delete `AppTheme.Text`. Replace:
- section headers → `.headline`
- body/labels → `.body`
- secondary metadata → `.caption`/`.callout`
- micro metadata → `.caption2` (10 pt floor)
- numeric tables/tokens → `.body.monospacedDigit()` with `TechnicalFormat`
- code/transcript/logs → `.monospaced` or the transcript font

Remove all `design: .monospaced` from chrome views (allowed only in `Renderer.swift`, `Markdown.swift`, `TranscriptTheme.swift`).

- [ ] **Step 2: Replace custom controls**

- Capsule chip menus → standard `Menu`/`Picker` in the toolbar/sidebar (no custom background).
- Status pills → `Label` + `.foregroundStyle` + symbol; no color-only state.
- `.buttonStyle(.plain)` icon buttons → `.borderless` (or toolbar items); keep 28 pt hit targets, `.help`, `.accessibilityLabel`.
- Custom capsule badges (version/memory) → remove (version in Settings, memory in Settings/inspector).
- Custom `SheetTitle` headers → window/sheet titles.
- Fixed-width rows → `LabeledContent`/`Grid`/`.frame(minWidth:)`.
- `ProgressView` only; delete custom spinners.

- [ ] **Step 3: Audit fixed widths and dark assumptions**

Run the lint and a grep for `.frame(width: [0-9]`; justify each remaining fixed width (table columns, icon buttons) or replace with min/ideal. Grep for `.white.opacity`, `Color.black`, `NSColor(calibrated`, `AppTheme`; all must be gone outside `Palette.swift`/`TranscriptTheme.swift`.

- [ ] **Step 4: Set the final baseline**

Allowed exceptions: `sheet` = 2 (`ApprovalSheet`, Bionic import). All other rule counts = 0. Update `scripts/ui_lint_baseline.txt` and run the check without `--update-baseline`.

- [ ] **Step 5: Verify**

Run: `./scripts/ui_check.sh && swift build && .build/debug/CowcatAI --ui-compliance-test`
Expected: PASS, with only the two allowed sheets.

Launch both appearances at 980×640 and 1440×900: no clipped labels, no custom chrome fonts, no forced darkness.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI scripts/ui_lint_baseline.txt
git commit -m "refactor(ui): system typography and standard controls"
```

---

## Phase 5 — Identity and completion

### Task 18: App icon, About, Help, and Info.plist

**Files:**
- Modify: `Sources/CowcatAI/IconExport.swift` (variants: default/dark/tinted 1024 PNGs; `--export-icon-set <dir>` writes all, `--export-icon <file>` stays for compatibility)
- Modify: `scripts/make_app.sh` (asset catalog via `actool` when available; keep `.icns` fallback; plist keys)
- Create: `Resources/Assets.xcassets/AppIcon.appiconset/…` (light/dark/tinted 1024 + smaller sizes)
- Create: `Sources/CowcatAI/AboutPanel.swift`
- Modify: `Sources/CowcatAI/CowcatAICommands.swift` (About, Help, Release Notes, Report an Issue)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (bundle GUIDE/CHANGELOG resources)
- Create: `Sources/CowcatAI/HelpWindow.swift` (Markdown-based help/release notes)

**Interfaces:**
```swift
enum IconVariant: String, CaseIterable { case light, dark, tinted }
enum IconExport { static func export(variant: IconVariant, to path: String, size: CGFloat = 1024) -> Bool }
enum AboutPanel { static func show() }   // standard panel + credits
```

- [ ] **Step 1: Export variants and test**

Add `--export-icon-set <dir>` (keep the existing `--export-icon <file>` for compatibility) writing `icon-light.png`, `icon-dark.png`, `icon-tinted.png` (1024, sRGB, no premultiplied alpha artifacts). Add `--icon-test` as a selftest asserting all three files exist, are 1024×1024, and differ; register the flag in `CowcatAIApp.swift` and add the CI step (the existing `release_check.sh` rule then covers it).

- [ ] **Step 2: Build the asset catalog**

Create `AppIcon.appiconset` entries for 16/32/128/256/512/@2x plus the 1024 variants with appearance annotations. In `make_app.sh`, run `actool --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 14.0 --app-icon AppIcon Resources/Assets.xcassets` when available; always keep the `iconutil` `.icns` fallback. Set `CFBundleIconName=AppIcon` and `CFBundleIconFile=AppIcon`.

- [ ] **Step 3: About and Help**

App menu About uses `NSApplication.orderFrontStandardAboutPanel(options: [.credits: credits])` with a short credits string (GPL-2.0, dispatcher/mobile components, links). Help menu: cowcat.ai Help (bundled `GUIDE.md` in a help window), Keyboard Shortcuts (existing window), Release Notes (bundled `CHANGELOG.md`), Report an Issue (`https://github.com/thebigbigbuzz/cowcat.ai/issues`). Bundle `GUIDE.md` and `CHANGELOG.md` into `Contents/Resources`.

- [ ] **Step 4: Info.plist**

Add `NSHumanReadableCopyright`, `LSApplicationCategoryType=public.app-category.developer-tools`, `CFBundleDevelopmentRegion=en`, `CFBundleIconName=AppIcon`. Keep `LSMinimumSystemVersion=14.0`, ad-hoc signing.

- [ ] **Step 5: Verify**

Run: `./scripts/make_app.sh && plutil -lint cowcat.ai.app/Contents/Info.plist && .build/debug/CowcatAI --icon-test && ./scripts/ui_check.sh`
Expected: plist OK, icon test true, `cowcat.ai.app` launches and shows the icon in the Dock (light and dark), About shows version/copyright, Help opens the guide.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/IconExport.swift Sources/CowcatAI/AboutPanel.swift Sources/CowcatAI/HelpWindow.swift Sources/CowcatAI/CowcatAICommands.swift Sources/CowcatAI/CowcatAIApp.swift Resources scripts/make_app.sh
git commit -m "feat(ui): adaptive app icon, About panel, and Help menu"
```

---

### Task 19: Final compliance pass, evidence, and docs

**Files:**
- Modify: `docs/MACOS-UI-COMPLIANCE.md` (evidence section: date, version, results)
- Modify: `GUIDE.md` (new window/settings locations, screenshots, shortcuts)
- Modify: `README.md` (screenshots/feature description)
- Modify: `docs/ROADMAP.md` (mark the UI track; note remaining deviations)
- Modify: `CHANGELOG.md` (Unreleased entry)
- Modify: `docs/images/` (new screenshots: main single/split, inspector, settings panes, tool windows, approval)
- Modify: `scripts/ui_lint_baseline.txt` only if a documented exception is added

- [ ] **Step 1: Run the automated gate**

Run:
```sh
swift build
.build/debug/CowcatAI --ui-compliance-test
.build/debug/CowcatAI --icon-test
.build/debug/CowcatAI --ui-test
.build/debug/CowcatAI --skills-test
.build/debug/CowcatAI --stream-tail-test
./scripts/ui_check.sh
python3 -m unittest discover -s Dispatcher/tests
./scripts/release_check.sh
```
Expected: all PASS; `ui_check.sh` reports only the two allowed sheets and zero hardcoded/forced-dark/custom-font/plain-button violations.

- [ ] **Step 2: Accessibility pass**

With Accessibility Inspector: run Audit on the main window and each tool window; record issues and fix UI-element issues (labels, roles, contrast). With VoiceOver: navigate the sidebar, toolbar, transcript, composer, approval sheet; confirm the transcript is readable. With Full Keyboard Access: reach every control; confirm focus rings and Esc/Return behavior. Record results in the spec's evidence table.

- [ ] **Step 3: Appearance and size matrix**

Capture screenshots in Light and Dark, at 980×640 and 1440×900, with: single pane, split panes, inspector on/off, settings each pane, each tool window, approval sheet, setup banner, empty states. Repeat with Increase Contrast and Reduce Transparency. Fix any clipping or unreadable text.

- [ ] **Step 4: Update documentation**

- `GUIDE.md`: revision + date; describe the toolbar/sidebar/inspector, Settings window, tool windows, new shortcuts, transcript theme.
- `README.md`: replace screenshots and the "what it looks like" description.
- `ROADMAP.md`: add a "Native macOS UI" track marked complete (or list remaining deviations from §8).
- `CHANGELOG.md`: Unreleased entry summarizing the migration.
- `docs/MACOS-UI-COMPLIANCE.md`: fill the evidence table with version/date/results and update the "Decisions" section with the transcript-engine outcome.

- [ ] **Step 5: Final review against the spec**

Walk §2 R1–R12 and §9 row by row. For each: pass, or a documented deviation with the reason. No "looks fine" without a screenshot or Inspector result. Confirm `git status` contains only intended files and no generated build output.

- [ ] **Step 6: Commit**

```bash
git add docs GUIDE.md README.md CHANGELOG.md docs/images
git commit -m "docs: record native macOS UI compliance evidence"
```

Do **not** tag, push, publish, or upload a release in this plan.
