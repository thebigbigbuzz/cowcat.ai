# First-Run Without LM Studio: Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** cowcat.ai starts and is usable without LM Studio installed: no blocking modal, LAN model discovery on standard OpenAI-compatible ports, LM Link peers when `lms`/llmster is present, one-click workspace creation from Settings.

**Architecture:** Extract the existing research LAN scanner into a shared `ModelEndpointDiscovery` engine (localhost-first, standard ports, dedupe), gate startup only on bundle integrity, surface results in a Settings section backed by a small `DiscoveryStore`, and keep Deep Research on its current port-1234 behavior.

**Tech Stack:** SwiftUI/AppKit, Foundation `URLSession`, existing self-test harness (`--flag` + JSON + exit code).

**Spec:** `docs/superpowers/specs/2026-12-16-first-run-discovery-design.md`

## Global Constraints

- No new SwiftPM dependencies, binaries, or bundled third-party software; llmster/LM Studio are detected, never bundled or executed by the installer.
- Outbound probes only, to `127.0.0.1` and RFC1918 IPv4 ranges; no listeners.
- `COWCAT_AI_DISABLE_LAN_SCAN=1` (and legacy `BIONIC_METAL_DISABLE_LAN_SCAN`) disables scanning; nothing else changes.
- No new first-run sheet or modal; discovery lives in Settings → Workspaces.
- Any new test flag must be registered in `CowcatAIApp.swift` **and** run by `.github/workflows/ci.yml`; `scripts/release_check.sh` fails otherwise.
- Release notes copy rule: CHANGELOG headings use an em dash (`## v0.47.0 — 2026-12-16`).
- GitHub release publication happens only on a direct order; not part of this plan's automatic steps.

## Review Focus

1. A host that is silent or slow on every probed port — the scan must finish in bounded time and never hang the Settings sheet (chunked tasks, 0.8 s timeouts, cancellation honored).
2. A server returning malformed JSON, an empty model list, or hundreds of models — no crash, no empty-endpoint rows, no duplicate rows.
3. Airplane mode or no private interfaces — scan completes quickly with an empty list and a clear "nothing found" line.
4. Closing the Settings sheet (or clicking Scan twice) while a scan is running — no crash, no stale results crossing scans.
5. An endpoint already configured as a workspace — it must not appear as a new discovery row ("in use"), and `Use` must not create a duplicate workspace.

---

### Task 1: Shared discovery engine

**Files:**
- Create: `Sources/CowcatAI/ModelEndpointDiscovery.swift`
- Modify: `Sources/CowcatAI/ResearchModelDiscovery.swift` (delete the `LANEndpoint`/`ResearchLANScanner` block at the top; change one call site)
- Modify: `Sources/CowcatAI/CowcatAIApp.swift` (register `--discovery-test`)
- Modify: `Sources/CowcatAI/SelfTest.swift` (add `discoveryTest()`)
- Modify: `.github/workflows/ci.yml` (run the new flag)

**Interfaces:**
- Consumes: `EndpointSchemeResolver.bionicSecure()` (existing).
- Produces:
  - `struct LANEndpoint: Sendable, Equatable, Identifiable { let baseURL: String; let host: String; let port: Int; let modelIDs: [String]; var id: String { ModelEndpointDiscovery.normalizedKey(baseURL) } }`
  - `enum ModelEndpointDiscovery`
    - `static let standardPorts: [Int]` — `[1234, 11434, 8080, 8000, 5000, 5001, 1337]`
    - `static func scan(ports: [Int] = standardPorts, includeLocalhost: Bool = true) async -> [LANEndpoint]`
    - `static func scanHosts() -> [String]`
    - `static func isScanEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool`
    - `static func normalizedKey(_ baseURL: String) -> String`
    - `static func dedupe(_ endpoints: [LANEndpoint]) -> [LANEndpoint]`
    - `static func kindLabel(port: Int) -> String`
  - `SelfTest.discoveryTest() -> Never`

- [ ] **Step 1: Write the failing test**

Add to `SelfTest`:

```swift
static func discoveryTest() -> Never {
    var checks: [String: Bool] = [:]
    checks["ports_standard"] = ModelEndpointDiscovery.standardPorts
        == [1234, 11434, 8080, 8000, 5000, 5001, 1337]
    checks["kind_lmstudio"] = ModelEndpointDiscovery.kindLabel(port: 1234) == "LM Studio"
    checks["kind_ollama"] = ModelEndpointDiscovery.kindLabel(port: 11434) == "Ollama"
    checks["kind_llamacpp"] = ModelEndpointDiscovery.kindLabel(port: 8080) == "llama.cpp"
    checks["kind_vllm"] = ModelEndpointDiscovery.kindLabel(port: 8000) == "vLLM"
    checks["kind_other"] = ModelEndpointDiscovery.kindLabel(port: 9999) == "OpenAI-compatible"
    checks["key_lowercases_host"] = ModelEndpointDiscovery.normalizedKey("HTTP://Host.Local:1234/v1/")
        == "http://host.local:1234/v1"
    checks["key_keeps_path"] = ModelEndpointDiscovery.normalizedKey("http://192.168.1.5:11434/v1")
        == "http://192.168.1.5:11434/v1"
    let a = LANEndpoint(baseURL: "http://10.0.0.2:1234/v1", host: "10.0.0.2", port: 1234, modelIDs: ["m"])
    let b = LANEndpoint(baseURL: "http://10.0.0.2:1234/v1/", host: "10.0.0.2", port: 1234, modelIDs: ["m"])
    let c = LANEndpoint(baseURL: "http://10.0.0.3:11434/v1", host: "10.0.0.3", port: 11434, modelIDs: ["n"])
    checks["dedupe_collapses"] = ModelEndpointDiscovery.dedupe([a, b, c]).count == 2
    checks["scan_default_enabled"] = ModelEndpointDiscovery.isScanEnabled(environment: [:])
    checks["scan_disabled_env"] = !ModelEndpointDiscovery.isScanEnabled(
        environment: ["COWCAT_AI_DISABLE_LAN_SCAN": "1"])
    checks["scan_disabled_legacy"] = !ModelEndpointDiscovery.isScanEnabled(
        environment: ["BIONIC_METAL_DISABLE_LAN_SCAN": "1"])
    SelfTest.report("discovery", checks: checks)
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift build 2>&1 | tail -5`
Expected: compile error — `ModelEndpointDiscovery` / `discoveryTest` not found.

- [ ] **Step 3: Implement the engine**

Move `LANEndpoint`, the subnet enumeration, and `probe` from `ResearchModelDiscovery.swift` into `ModelEndpointDiscovery.swift`. `probe` gains a `port` parameter and stores it on the returned endpoint, and keeps the strict guard: HTTP 200, JSON object, non-empty `data` array, at least one non-empty `id`. Behavior changes only these ways: hosts list is `(includeLocalhost ? ["127.0.0.1"] : []) + scanHosts()`; probe every requested port per host (flatten the `[host × port]` pairs, chunk 48, same 0.8 s session); `normalizedKey` lowercases scheme+host, trims trailing `/`, and preserves the path after `chatBase`-style normalization (do not append `/v1` — probe results already carry it); `dedupe` keeps first occurrence by `normalizedKey`; `kindLabel` maps the seven standard ports, else "OpenAI-compatible". `isScanEnabled` checks both env names. `scan` returns `dedupe(results)` sorted by `baseURL`.

- [ ] **Step 4: Update the research call site and register the flag**

In `ResearchModelDiscovery.refresh`, replace `await ResearchLANScanner.scan()` with:

```swift
await ModelEndpointDiscovery.scan(ports: [1234], includeLocalhost: false)
```

In `CowcatAIApp.init()` add:

```swift
if args.contains("--discovery-test") {
    SelfTest.discoveryTest()
}
```

In `.github/workflows/ci.yml`, after the dispatcher-log step add:

```yaml
      - name: Verify network model discovery logic
        run: .build/debug/CowcatAI --discovery-test
```

- [ ] **Step 5: Run to verify it passes**

Run: `swift build && .build/debug/CowcatAI --discovery-test && ./scripts/release_check.sh`
Expected: JSON checks all `true`; release-check OK.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/ModelEndpointDiscovery.swift Sources/CowcatAI/ResearchModelDiscovery.swift \
        Sources/CowcatAI/CowcatAIApp.swift Sources/CowcatAI/SelfTest.swift .github/workflows/ci.yml
git commit -m "feat: shared model-endpoint discovery on standard OpenAI-compatible ports"
```

---

### Task 2: Startup no longer requires LM Studio

**Files:**
- Modify: `Sources/CowcatAI/ContentView.swift:262-297` (`checkSetup`, `setupOverlay`)
- Modify: `Sources/CowcatAI/ContentView.swift` workspace menu (Bionic projects menu, around line 305)
- Modify: `Sources/CowcatAI/ChatModel.swift:661-708` (`refreshModels` status)
- Modify: `Sources/CowcatAI/SelfTest.swift` (`discoveryTest` additions)

**Interfaces:**
- Consumes: `LMSExecutable.locate()`, `RouterClient.locateScript()` (existing).
- Produces:
  - `enum SetupCheck { static func issues(lmsAvailable: Bool, routerAvailable: Bool) -> [String] }`
  - `extension ChatModel { nonisolated static func offlineStatus(workspaceKind: WorkspaceKind, routerAvailable: Bool) -> String }`

- [ ] **Step 1: Write the failing tests**

Append to `discoveryTest`:

```swift
checks["setup_ok_without_lms"] = SetupCheck.issues(lmsAvailable: false, routerAvailable: true).isEmpty
checks["setup_blocks_missing_router"] = SetupCheck.issues(lmsAvailable: true, routerAvailable: false).count == 1
checks["offline_remote_wording"] = ChatModel.offlineStatus(workspaceKind: .remoteHTTP, routerAvailable: false)
    == "endpoint unreachable - check the address in Settings"
checks["offline_local_wording"] = ChatModel.offlineStatus(workspaceKind: .local, routerAvailable: false)
    == "no model server - find one in Settings"
checks["offline_local_router"] = ChatModel.offlineStatus(workspaceKind: .local, routerAvailable: true)
    == "LM Studio offline - Gemini via router"
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift build 2>&1 | tail -5`
Expected: compile error — `SetupCheck` / `offlineStatus` not found.

- [ ] **Step 3: Implement the pure helpers and use them**

- `SetupCheck.issues` returns `[]` unless the router is missing; only then one line naming reinstall.
- `checkSetup()` becomes `setupIssues = SetupCheck.issues(lmsAvailable: LMSExecutable.locate() != nil, routerAvailable: RouterClient.locateScript() != nil)`; the overlay stays for the router case only, and its copy says the app install is incomplete.
- In `refreshModels`, replace the inline ternary with `ChatModel.offlineStatus(workspaceKind: workspace.kind, routerAvailable: RouterClient.isAvailable)` when `live == nil`.
- In the workspace menu (`Bionic projects` menu section), directly above "Choose another folder...", add:

```swift
Button("Find models on the network...") { ui.showSettings = true }
```

- [ ] **Step 4: Run to verify it passes**

Run: `swift build && .build/debug/CowcatAI --discovery-test && .build/debug/CowcatAI --ui-test`
Expected: all checks true; existing UI tests unchanged.

- [ ] **Step 5: Manual check**

The unit checks cover the gate itself. For a live look, temporarily rename `~/.lmstudio/bin/lms` (restore immediately afterward), launch a debug build: no modal appears; the status strip reads "no model server - find one in Settings"; the workspace menu shows the new item. Note `LMS_BIN` cannot simulate absence — it is a first candidate that falls through.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/ContentView.swift Sources/CowcatAI/ChatModel.swift Sources/CowcatAI/SelfTest.swift
git commit -m "feat: start without LM Studio; source-neutral offline wording"
```

---

### Task 3: Settings discovery section

**Files:**
- Create: `Sources/CowcatAI/DiscoveryView.swift`
- Modify: `Sources/CowcatAI/ContentView.swift` (`SettingsView`, Workspaces section around line 1023)
- Modify: `Sources/CowcatAI/SelfTest.swift`

**Interfaces:**
- Consumes: `ModelEndpointDiscovery.scan`, `LANEndpoint`, `chat.addRemoteWorkspace(name:url:) -> String?`, `panes.switchWorkspace(_:)`, `panes.refreshAll()`, `TrustedResearchEndpoints.shared.setTrusted(_:trusted:)`, `LMSExecutable.locate()`.
- Produces:
  - `@MainActor final class DiscoveryStore: ObservableObject { @Published private(set) var endpoints: [LANEndpoint]; @Published private(set) var scanning: Bool; @Published private(set) var lastScan: Date?; func scan() async }`
  - `struct DiscoverySection: View { init(panes: PaneStore) }`
  - `enum DiscoveryPresentation { static func visibleRows(endpoints: [LANEndpoint], configuredBases: Set<String>) -> [LANEndpoint]; static func lmLinkHint(lmsAvailable: Bool) -> String? }`

- [ ] **Step 1: Write the failing tests**

Append to `discoveryTest`:

```swift
let rows = DiscoveryPresentation.visibleRows(
    endpoints: [
        LANEndpoint(baseURL: "http://10.0.0.2:11434/v1", host: "10.0.0.2", port: 11434, modelIDs: ["a"]),
        LANEndpoint(baseURL: "http://10.0.0.3:1234/v1", host: "10.0.0.3", port: 1234, modelIDs: ["b"])
    ],
    configuredBases: ["http://10.0.0.2:11434/v1"])
checks["rows_skip_configured"] = rows.map(\.baseURL) == ["http://10.0.0.3:1234/v1"]
checks["lm_link_hint_absent"] = DiscoveryPresentation.lmLinkHint(lmsAvailable: true) == nil
checks["lm_link_hint_present"] = DiscoveryPresentation.lmLinkHint(lmsAvailable: false)?
    .contains("llmster") == true
MainActor.assumeIsolated {
    let suite = UserDefaults(suiteName: "cowcat_ai.discovery.test")!
    suite.removePersistentDomain(forName: "cowcat_ai.discovery.test")
    let trust = TrustedResearchEndpoints(defaults: suite)
    trust.setTrusted("http://10.0.0.3:1234/v1", trusted: true)
    checks["trust_roundtrip"] = trust.isTrusted("http://10.0.0.3:1234/v1")
    trust.setTrusted("http://10.0.0.3:1234/v1", trusted: false)
    checks["trust_revoke"] = !trust.isTrusted("http://10.0.0.3:1234/v1")
}
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift build 2>&1 | tail -5`
Expected: compile error — `DiscoveryPresentation` / `TrustedResearchEndpoints(defaults:)` issues. If the initializer is missing, add `init(defaults: UserDefaults = .standard)` as part of Step 3.

- [ ] **Step 3: Implement store, presentation helpers, and view**

`DiscoveryStore.scan()` sets `scanning`, awaits `ModelEndpointDiscovery.scan()`, stores results, clears `scanning` (use `defer`; capture a generation counter so a second scan supersedes the first). `DiscoveryPresentation.visibleRows` filters by configured bases (exact string match on `WorkspaceStore.chatBase`-normalized values), sorts by `kindLabel` then host. `lmLinkHint` returns the llmster sentence from the spec when `lmsAvailable == false`, else nil.

`DiscoverySection` renders: header "Find models on the network" with a Scan button; a "Scanning..." line; empty-state "Nothing found. Start a model server on this network, or add its URL under Add remote."; rows of `kindLabel(port) · host:port · N models` with a **Use** button; the LM Link hint in secondary text when `lms` is absent. The Scan button also runs `Task { await panes.refreshAll() }` so LM Link peers (already listed in the Workspaces block above, via the existing `lms link status` parser) refresh with the same click. **Use** runs:

```swift
if let id = panes.primary.addRemoteWorkspace(
        name: "\(ModelEndpointDiscovery.kindLabel(port: endpoint.port)) · \(endpoint.host)",
        url: endpoint.baseURL) {
    TrustedResearchEndpoints.shared.setTrusted(endpoint.baseURL, trusted: true)
    panes.switchWorkspace(id)
    Task { await panes.refreshAll() }
}
```

Embed `DiscoverySection(panes: panes)` at the end of the Workspaces block in `SettingsView`.

- [ ] **Step 4: Run to verify it passes**

Run: `swift build && .build/debug/CowcatAI --discovery-test && ./scripts/release_check.sh`
Expected: all checks true; release-check OK (the new flag is already registered and in CI).

- [ ] **Step 5: Manual check with a real server**

With Ollama running on another Mac on the LAN (or `ollama serve` locally on a non-default port added manually), open Settings, Scan, confirm the row, click Use, and send a message. Confirm the endpoint does not reappear as a row after configuration.

- [ ] **Step 6: Commit**

```bash
git add Sources/CowcatAI/DiscoveryView.swift Sources/CowcatAI/ContentView.swift Sources/CowcatAI/SelfTest.swift
git commit -m "feat: discover LAN model endpoints in Settings; Use creates a trusted workspace"
```

---

### Task 4: Documentation

**Files:**
- Modify: `README.md` (Requirements, Known limitations if needed)
- Modify: `GUIDE.md` (Workspaces section; intro; revision history)
- Modify: `docs/ROADMAP.md` (Working today)
- Modify: `docs/DEVELOPING.md` (CI self-test list)

**Interfaces:** none.

- [ ] **Step 1: README**

Change the requirements bullet to "LM Studio **or** any OpenAI-compatible server on your network (Ollama, llama.cpp, vLLM, text-generation-webui, KoboldCpp, Jan)". Add one line under Workspaces/features: discovery scans standard ports and LM Link needs llmster installed (never bundled).

- [ ] **Step 2: GUIDE**

Add a "Finding models on the network" subsection under Workspaces: Settings → Workspaces → Find models; what Scan probes; Use → trusted workspace; LM Link requires llmster with the install commands; note that LM Studio is optional. Add a revision-history row `16 | 0.47.0 | 2026-12-16 | Runs without LM Studio; LAN model discovery; LM Link requires llmster.` and bump the header row (version and revision).

- [ ] **Step 3: ROADMAP and DEVELOPING**

ROADMAP "Working today": mention first-run discovery and that LM Studio is optional. DEVELOPING self-test list: add `--discovery-test` to the CI block.

- [ ] **Step 4: Commit**

```bash
git add README.md GUIDE.md docs/ROADMAP.md docs/DEVELOPING.md
git commit -m "docs: model discovery and optional LM Studio"
```

---

### Task 5: Release prep (0.47.0)

**Files:**
- Modify: `VERSION`, `CHANGELOG.md`, `GUIDE.md` (header), `Sources/CowcatAI/AppVersion.swift` if it embeds the version.

**Interfaces:** none.

- [ ] **Step 1: Bump and document**

`VERSION` → `0.47.0`; `CHANGELOG.md` gets `## v0.47.0 — 2026-12-16` with Added/Changed bullets matching Tasks 1–4 (em dash heading). Dispatcher unchanged.

- [ ] **Step 2: Gate and build**

Run: `./scripts/release_check.sh && ./scripts/make_app.sh && ./scripts/make_dist.sh`
Expected: gate OK; `dist/cowcat.ai-0.47.0.{pkg,sha256,txt}` produced.

- [ ] **Step 3: Verify the installed bundle**

Run the installed-bundle self-tests (`--selftest`, `--discovery-test`) and the no-LM-Studio manual check from Task 2.

- [ ] **Step 4: Publish to Drive (standing rule)**

Copy the three dist files to the session scratchpad and upload them to the maintainer-selected private release folder for `0.47.0` (create; never overwrite). Verify by listing the folder. Do not record account, drive, or folder identifiers in tracked documentation.

- [ ] **Step 5: Tag on sign-off; no GitHub release**

After the user confirms: `git tag -a v0.47.0 -m "release 0.47.0"` and `git push origin main --tags`. Do **not** create a GitHub release unless directly ordered.
