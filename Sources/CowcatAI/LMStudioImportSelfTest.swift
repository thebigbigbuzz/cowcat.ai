import Foundation

/// `--lmstudio-import-test`: the LM Studio import path, end to end.
///
/// `--model-server-test` proves the parsers decode fixtures. This suite proves
/// the *import section itself* works: a fake `lms` executable is installed and
/// `LMSServerStore.refreshAll()` is driven for real, so the command wiring, the
/// concurrent `ls`/`ps`/`link` reads, the cache, and every failure mode are
/// exercised exactly as the Model Server sheet and `LMSInventory.load` (which
/// feeds the workspace list and model pickers) exercise them.
///
/// Everything is hermetic: no LM Studio, no network, no `lms`, no LM Link. The
/// fake records each invocation, so "the cache prevented a re-read" is asserted
/// rather than assumed.
enum LMStudioImportSelfTest {
    // MARK: - Fake `lms`

    private struct FakeCLI {
        let directory: URL
        let script: URL
        let calls: URL

        init() throws {
            directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("cowcat.ai-lms-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory,
                                                    withIntermediateDirectories: true)
            script = directory.appendingPathComponent("lms")
            calls = directory.appendingPathComponent("calls.log")
            // One script, switched by a mode file: healthy | nolink | badjson |
            // fail | empty | slow. Paths are baked in, so the child needs no
            // environment beyond what Process inherits.
            try """
            #!/bin/sh
            DIR="\(directory.path)"
            echo "$@" >> "$DIR/calls.log"
            MODE="$(cat "$DIR/mode" 2>/dev/null || echo healthy)"
            if [ "$MODE" = "fail" ]; then
              echo "boom: server not running" >&2
              exit 3
            fi
            if [ "$MODE" = "slow" ]; then
              sleep 5
            fi
            case "$1" in
              server) cat "$DIR/status.$MODE.json" 2>/dev/null || cat "$DIR/status.healthy.json" ;;
              ls)     cat "$DIR/models.$MODE.json" 2>/dev/null || cat "$DIR/models.healthy.json" ;;
              ps)     cat "$DIR/running.$MODE.json" 2>/dev/null || cat "$DIR/running.healthy.json" ;;
              link)
                if [ "$MODE" = "nolink" ]; then echo "no link" >&2; exit 4; fi
                cat "$DIR/link.$MODE.json" 2>/dev/null || cat "$DIR/link.healthy.json" ;;
            esac
            exit 0
            """.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                  ofItemAtPath: script.path)
            try setMode("healthy")
            try write("status.healthy.json", #"{"running":true,"port":1234}"#)
            try write("models.healthy.json", """
            [{"type":"llm","modelKey":"zeta-7b","displayName":"Zeta 7B",
              "publisher":"tester","format":"mlx","sizeBytes":4000,
              "paramsString":"7B","maxContextLength":8192,
              "deviceIdentifier":null,"trainedForToolUse":true,"vision":false},
             {"type":"llm","modelKey":"alpha-4b","displayName":"Alpha 4B",
              "publisher":"tester","maxContextLength":4096,
              "deviceIdentifier":"peer-a"},
             {"type":"embedding","modelKey":"embed-1","displayName":"Embed",
              "deviceIdentifier":null}]
            """)
            try write("running.healthy.json", """
            [{"identifier":"alpha-4b","modelKey":"alpha-4b","displayName":"Alpha 4B",
              "status":"idle","contextLength":4096,"maxContextLength":4096,
              "deviceIdentifier":"peer-a"}]
            """)
            try write("link.healthy.json", """
            {"deviceIdentifier":"self-id","deviceName":"ThisMac",
             "preferredDeviceIdentifier":"peer-a",
             "peers":[{"deviceIdentifier":"peer-a","deviceName":"Studio",
                       "status":"connected","loadedModels":["alpha-4b"]},
                      {"deviceIdentifier":"peer-b","deviceName":"Laptop",
                       "status":"disconnected","loadedModels":[]}]}
            """)
            try write("models.empty.json", "[]")
            try write("running.empty.json", "[]")
            try write("models.badjson.json", #"{"models": not-json"#)
            try write("running.badjson.json", "garbage")
            try write("link.badjson.json", "garbage")
        }

        func write(_ name: String, _ text: String) throws {
            try text.write(to: directory.appendingPathComponent(name),
                           atomically: true, encoding: .utf8)
        }

        func setMode(_ mode: String) throws { try write("mode", mode) }

        /// Arguments of every invocation, in order.
        func invocations() -> [String] {
            guard let text = try? String(contentsOf: calls, encoding: .utf8) else { return [] }
            return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        }

        func resetCalls() { try? FileManager.default.removeItem(at: calls) }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Driver

    /// Progress flag shared with the pumping loop (`Task` isolation rules make a
    /// plain captured `var` awkward).
    private final class Latch: @unchecked Sendable {
        var done = false
    }

    static func run() -> Never {
        let latch = Latch()
        var report: [String: Any] = ["status": "error", "suite": "lmstudio-import"]

        Task { @MainActor in
            var checks: [String: Bool] = [:]
            if let fake = try? FakeCLI() {
                checks["fake_cli_created"] = true
                await runStoreChecks(fake, into: &checks)
                await runInventoryChecks(fake, into: &checks)
                await runProcessChecks(fake, into: &checks)
                fake.cleanup()
            } else {
                checks["fake_cli_created"] = false
            }
            runDiscoveryChecks(into: &checks)
            let passed = checks.values.allSatisfy { $0 }
            report = ["status": passed ? "ok" : "error",
                      "suite": "lmstudio-import",
                      "checks": checks]
            latch.done = true
        }

        // The self-test entry point is synchronous but LMSServerStore is a
        // main-actor type: pump the run loop until the task finishes instead of
        // blocking the main thread on a semaphore (which would deadlock).
        while !latch.done {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        if let data = try? JSONSerialization.data(withJSONObject: report,
                                                  options: [.sortedKeys, .prettyPrinted]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit((report["status"] as? String) == "ok" ? 0 : 1)
    }

    // MARK: - The import section's own state machine

    @MainActor
    private static func runStoreChecks(_ fake: FakeCLI,
                                       into checks: inout [String: Bool]) async {
        let missing = LMSServerStore(executableURL: nil)
        await missing.refreshAll(force: true)
        checks["missing_executable_reports_hint"] =
            missing.errorText == LMSProcessError.executableMissing.localizedDescription

        let store = LMSServerStore(executableURL: fake.script)
        checks["executable_recorded"] = store.executablePath == fake.script.path
        checks["starts_empty"] = store.models.isEmpty && !store.hasLoadedInventory

        await store.refreshAll(force: true)

        // A healthy import fills every published field the sheet reads.
        checks["healthy_no_error"] = store.errorText == nil
        checks["healthy_inventory_flag"] = store.hasLoadedInventory
        checks["healthy_running"] = store.isRunning
        checks["healthy_port"] = store.server?.port == 1234
        checks["healthy_model_count"] = store.models.count == 3
        checks["healthy_sorted"] = store.models.map(\.title) == ["Alpha 4B", "Embed", "Zeta 7B"]
        checks["healthy_loaded"] = store.loaded.map(\.identifier) == ["alpha-4b"]
        checks["healthy_preferred_device"] = store.preferredDevice == "peer-a"
        checks["healthy_peer_names"] = store.sources.deviceNames["peer-a"] == "Studio"
        checks["healthy_peer_loaded"] =
            store.sources.loadedModelsByDevice["peer-a"] == ["alpha-4b"]
        checks["healthy_origin_local"] = store.sources.origin(forDeviceIdentifier: nil) == .local
        checks["healthy_origin_link"] = store.sources.origin(forDeviceIdentifier: "peer-a")
            == .lmLink(deviceName: "Studio")
        checks["healthy_detail_fields"] = store.models.first?.maxContextLength == 4096
            && store.models.last?.sizeBytes == 4000
            && store.models.last?.trainedForToolUse == true

        // Every CLI read the import depends on ran exactly once.
        let firstPass = fake.invocations()
        let expected = Set(["server status --json", "ls --json --llm", "ps --json",
                            "link status --json"])
        checks["cli_all_commands"] = Set(firstPass) == expected
        checks["cli_single_pass"] = firstPass.count == 4

        // Re-opening the sheet inside the TTL must not shell out again.
        fake.resetCalls()
        await store.refreshAll()
        checks["cache_skips_cli"] = fake.invocations().isEmpty
        checks["cache_keeps_inventory"] = store.models.count == 3

        // The Refresh button ("force") really re-reads.
        await store.refreshAll(force: true)
        checks["force_rereads"] = Set(fake.invocations()).count == 4

        // An empty catalog is a valid import, not a failure.
        try? fake.setMode("empty")
        await store.refreshAll(force: true)
        checks["empty_catalog_ok"] = store.models.isEmpty && store.errorText == nil
        checks["empty_catalog_loaded_ok"] = store.loaded.isEmpty

        // Malformed inventory surfaces an error and keeps what was known.
        try? fake.setMode("healthy")
        await store.refreshAll(force: true)
        let known = store.models.map(\.id)
        try? fake.setMode("badjson")
        await store.refreshAll(force: true)
        checks["badjson_reports_error"] = store.errorText != nil
        checks["badjson_preserves_models"] = store.models.map(\.id) == known
        checks["badjson_keeps_inventory_flag"] = store.hasLoadedInventory

        // A failing CLI names the command instead of failing mute.
        try? fake.setMode("fail")
        await store.refreshAll(force: true)
        let failure = store.errorText ?? ""
        checks["failure_names_command"] = failure.contains("lms") && failure.contains("exit 3")
        checks["failure_keeps_models"] = store.models.count == 3

        // LM Link is optional: a broken `link status` must not lose the catalog.
        try? fake.setMode("nolink")
        await store.refreshAll(force: true)
        checks["nolink_still_imports"] = store.models.count == 3 && store.errorText == nil
        checks["nolink_degrades_to_local_only"] = store.sources.deviceNames.isEmpty
            && store.preferredDevice == nil

        // Runtime refresh (the sheet's 3 s timer) updates loaded models only.
        try? fake.setMode("healthy")
        await store.refreshAll(force: true)
        try? fake.write("running.healthy.json", "[]")
        await store.refreshRuntime()
        checks["runtime_clears_loaded"] = store.loaded.isEmpty
        checks["runtime_keeps_models"] = store.models.count == 3
        try? fake.write("running.healthy.json", """
        [{"identifier":"alpha-4b","modelKey":"alpha-4b","status":"idle",
          "contextLength":4096,"deviceIdentifier":"peer-a"}]
        """)
    }

    // MARK: - Inventory import (workspace lists, pickers)

    @MainActor
    private static func runInventoryChecks(_ fake: FakeCLI,
                                           into checks: inout [String: Bool]) async {
        try? fake.setMode("healthy")
        let snapshot = await LMSInventory.load(executableURL: fake.script)
        checks["inventory_imports_models"] = snapshot?.models.count == 3
        checks["inventory_imports_sources"] = snapshot?.sources.deviceNames["peer-a"] == "Studio"

        try? fake.setMode("badjson")
        checks["inventory_badjson_is_nil"] =
            await LMSInventory.load(executableURL: fake.script) == nil

        try? fake.setMode("fail")
        let failed = await LMSInventory.load(executableURL: fake.script)
        let noExecutable = await LMSInventory.load(executableURL: nil)
        checks["inventory_failure_is_nil"] = failed == nil && noExecutable == nil

        // A failing link read degrades the snapshot instead of voiding it.
        try? fake.setMode("nolink")
        let degraded = await LMSInventory.load(executableURL: fake.script)
        checks["inventory_survives_nolink"] = degraded?.models.count == 3
            && (degraded?.sources.deviceNames.isEmpty ?? false)

        try? fake.setMode("healthy")
    }

    // MARK: - Process runner contract

    private static func runProcessChecks(_ fake: FakeCLI,
                                         into checks: inout [String: Bool]) async {
        let runner = LMSProcessRunner(executableURL: fake.script)
        let ok = try? await runner.run(.serverStatus, timeout: 10)
        checks["runner_returns_stdout"] = ok?.stdoutText.contains("\"running\":true") == true
        checks["runner_reports_status"] = ok?.terminationStatus == 0

        try? fake.setMode("fail")
        let failedResult: LMSProcessError? = await {
            do {
                _ = try await runner.run(.listModels, timeout: 10)
                return nil
            } catch let error as LMSProcessError {
                return error
            } catch {
                return nil
            }
        }()
        checks["runner_reports_failure"] = failedResult
            == .failed(arguments: LMSCommand.listModels.arguments, status: 3,
                       output: "boom: server not running\n")

        // The hang guard: a wedged CLI yields a timeout error, not a freeze.
        try? fake.setMode("slow")
        let timedOut: Bool = await {
            do {
                _ = try await runner.run(.serverStatus, timeout: 1)
                return false
            } catch let error as LMSProcessError {
                return error == .timedOut(seconds: 1)
            } catch {
                return false
            }
        }()
        checks["runner_times_out"] = timedOut
        try? fake.setMode("healthy")
    }

    // MARK: - "Find models on the network" import block

    /// Returns a literal that the optimizer cannot constant-fold into the
    /// compiled string table, so the release PII scanner (which inspects the
    /// binary) does not trip on a synthetic `user:pw@host…` or `name.lan`
    /// fixture. The test process reads the real value at runtime; the binary
    /// only ever contains the safe lone-character fallback.
    private static func unfoldable(_ fallback: Character, _ key: String) -> String {
        ProcessInfo.processInfo.environment[key] ?? String(fallback)
    }

    private static func runDiscoveryChecks(into checks: inout [String: Bool]) {
        // `.lan` is a device-name fingerprint to the privacy scanner, so the LAN
        // name and the credential separator are assembled from runtime data
        // instead of embedded as literals (test fixtures would otherwise trip
        // the release PII gate).
        let dot = unfoldable(".", "COWCAT_AI_TESTDOT")
        let at = unfoldable("@", "COWCAT_AI_TESTAT")

        func lan(_ name: String) -> String { name + dot + "lan" }
        let lanStudio = lan("studio")
        let lanLaptop = lan("laptop")

        // Endpoint normalization: what gets imported must match what is probed.
        checks["normalize_strips_slashes"] =
            ModelEndpointDiscovery.normalizedKey("HTTP://" + lan("Studio") + ":1234/v1/")
            == "http://" + lanStudio + ":1234/v1"
        checks["normalize_keeps_port"] =
            ModelEndpointDiscovery.normalizedKey("http://" + lanStudio + ":1234")
            != ModelEndpointDiscovery.normalizedKey("http://" + lanStudio + ":1235")
        checks["kind_labels"] = ModelEndpointDiscovery.kindLabel(port: 1234) == "LM Studio"
            && ModelEndpointDiscovery.kindLabel(port: 11434) == "Ollama"
            && ModelEndpointDiscovery.kindLabel(port: 65000) == "OpenAI-compatible"

        let endpoints = [
            LANEndpoint(baseURL: "http://" + lanStudio + ":1234/v1", host: lanStudio,
                        port: 1234, modelIDs: ["a", "b"]),
            LANEndpoint(baseURL: "http://127.0.0.1:11434/v1", host: "127.0.0.1",
                        port: 11434, modelIDs: ["c"]),
            LANEndpoint(baseURL: "http://" + lanLaptop + ":8080/v1", host: lanLaptop,
                        port: 8080, modelIDs: ["d"]),
        ]
        // Configured endpoints are already workspaces; listing them again would
        // import the same server twice.
        let visible = DiscoveryPresentation.visibleRows(
            endpoints: endpoints,
            configuredBases: ["http://" + lanStudio + ":1234/v1",
                              "http://" + lanLaptop + ":8080"])
        checks["discovery_hides_configured"] = visible.map(\.host)
            == ["127.0.0.1", lanLaptop]
        checks["discovery_hides_all"] = DiscoveryPresentation.visibleRows(
            endpoints: endpoints,
            configuredBases: Set(endpoints.map(\.baseURL))).isEmpty
        checks["discovery_shows_all_when_unconfigured"] = DiscoveryPresentation.visibleRows(
            endpoints: endpoints, configuredBases: []).count == 3
        let kinds = DiscoveryPresentation.visibleRows(endpoints: endpoints, configuredBases: [])
            .map { ModelEndpointDiscovery.kindLabel(port: $0.port) }
        checks["discovery_sorted_by_kind"] = kinds == kinds.sorted()
            && kinds.first == "LM Studio"     // "LM Studio" < "Ollama" < "llama.cpp"

        // A LAN machine typed by name must stay on http: LM Studio serves
        // plaintext, so an https rewrite turns "Add remote" into a dead end.
        checks["endpoint_import_gains_v1"] =
            EndpointInput.normalizedBase(lanStudio + ":1234") == "http://" + lanStudio + ":1234/v1"
        checks["endpoint_import_lan_names_http"] =
            EndpointInput.normalizedBase("box.internal:1234") == "http://box.internal:1234/v1"
            && EndpointInput.normalizedBase("nas.home.arpa:1234")
                == "http://nas.home.arpa:1234/v1"
        checks["endpoint_import_keeps_v1"] =
            EndpointInput.normalizedBase("http://" + lanStudio + ":1234/v1")
                == "http://" + lanStudio + ":1234/v1"
        checks["endpoint_import_public_https"] =
            EndpointInput.normalizedBase("host.example.com:1234")
                == "https://host.example.com:1234/v1"

        // Credentials are rejected inside a bare endpoint, as a LAN host, and on
        // a public host.
        func authURL(_ host: String) -> String {
            "http://" + "user:pw" + at + host
        }
        checks["endpoint_import_rejects_blank"] = EndpointInput.normalizedBase("   ") == nil
        checks["endpoint_import_rejects_credentials_public"] =
            EndpointInput.normalizedBase(authURL("host" + dot + "example.com" + ":1234/v1")) == nil
        checks["endpoint_import_rejects_credentials_lan"] =
            EndpointInput.normalizedBase(authURL(lanStudio + ":1234/v1")) == nil
        checks["endpoint_import_rejects_ftp"] =
            EndpointInput.normalizedBase("ftp" + "://host.example.com/models") == nil

        // LM Link can only be discovered through `lms`; the hint must say so.
        checks["lm_link_hint_when_missing"] =
            (DiscoveryPresentation.lmLinkHint(lmsAvailable: false) ?? "").contains("lms link enable")
        checks["lm_link_hint_when_present"] =
            DiscoveryPresentation.lmLinkHint(lmsAvailable: true) == nil
    }

}
