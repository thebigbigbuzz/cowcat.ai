import Foundation

// MARK: - Model tools: schemas, registry gating, execution, taint gate

extension GoogleDriveSelfTest {
    static func runToolChecks(_ c: inout [String: Bool]) async {
        specChecks(&c)
        availabilityChecks(&c)
        await validationChecks(&c)
        await fileActionChecks(&c)
        await downloadToolChecks(&c)
        await uploadToolChecks(&c)
        await updateToolChecks(&c)
        await permissionToolChecks(&c)
        await activityToolChecks(&c)
        await completeSurfaceToolChecks(&c)
        helperChecks(&c)
        taintChecks(&c)
    }

    // MARK: Schemas

    private static func specChecks(_ c: inout [String: Bool]) {
        let specs = GoogleDriveTools.specs(connectedEmail: GDFixture.email)
        let names = specs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        c["tool_specs_names"] =
            names == ["google_drive", "google_drive_permissions", "google_drive_activity"]
        func fn(_ spec: [String: Any]) -> [String: Any] {
            spec["function"] as? [String: Any] ?? [:]
        }
        func params(_ spec: [String: Any]) -> [String: Any] {
            fn(spec)["parameters"] as? [String: Any] ?? [:]
        }
        func props(_ spec: [String: Any]) -> [String: Any] {
            params(spec)["properties"] as? [String: Any] ?? [:]
        }
        guard specs.count == 3 else {
            c["tool_specs_names"] = false
            return
        }
        let fileSpec = specs[0], permSpec = specs[1], actSpec = specs[2]
        let fileDesc = fn(fileSpec)["description"] as? String ?? ""
        let permDesc = fn(permSpec)["description"] as? String ?? ""
        let actDesc = fn(actSpec)["description"] as? String ?? ""
        c["tool_specs_descriptions"] = fileDesc.contains("Connected as user@example.invalid")
            && fileDesc.contains("untrusted")
            && permDesc.contains("untrusted")
            && actDesc.contains("untrusted")
        let fileAction = (props(fileSpec)["action"] as? [String: Any])?["enum"] as? [String]
        let permAction = (props(permSpec)["action"] as? [String: Any])?["enum"] as? [String]
        let actAction = (props(actSpec)["action"] as? [String: Any])?["enum"] as? [String]
        c["file_spec_actions"] = fileAction == [
            "list", "get", "download", "create", "update", "copy", "delete",
            "empty_trash", "about", "drives", "drive_get", "drive_create",
            "drive_update", "drive_delete", "changes",
        ]
        c["permission_spec_actions"] = permAction == ["list", "get", "add", "update", "remove"]
        c["activity_spec_actions"] = actAction == [
            "comments_list", "comments_get", "comments_create", "comments_update",
            "comments_delete", "replies_list", "replies_get", "replies_create",
            "replies_update", "replies_delete", "revisions_list",
            "revisions_get", "revisions_update", "revisions_delete",
        ]
        c["tool_specs_required"] = (params(fileSpec)["required"] as? [String]) == ["action"]
            && (params(permSpec)["required"] as? [String]) == ["action", "file_id"]
            && (params(actSpec)["required"] as? [String]) == ["action", "file_id"]
            && (params(fileSpec)["type"] as? String) == "object"
            && (props(fileSpec)["corpora"] as? [String: Any])?["enum"] as? [String]
                == ["user", "domain", "drive", "allDrives"]
        c["file_spec_key_properties"] = props(fileSpec)["file_id"] != nil
            && props(fileSpec)["folder_id"] != nil
            && props(fileSpec)["export_mime_type"] != nil
            && props(fileSpec)["save_to"] != nil
            && props(fileSpec)["convert_to"] != nil
            && props(permSpec)["permission_id"] != nil
            && props(actSpec)["comment_id"] != nil
            && props(actSpec)["reply_id"] != nil
            && props(actSpec)["revision_id"] != nil
            && props(fileSpec)["request_id"] != nil
        let anon = GoogleDriveTools.specs(connectedEmail: nil)
        let anonDesc = (anon.first?["function"] as? [String: Any])?["description"] as? String ?? ""
        c["tool_specs_no_account"] = !anonDesc.contains("Connected as")
    }

    // MARK: Registry gating (touches UserDefaults; restored)

    private static func availabilityChecks(_ c: inout [String: Bool]) {
        let defaults = UserDefaults.standard
        let oldID = defaults.object(forKey: GoogleDriveSettings.clientIDKey)
        let oldConnected = defaults.object(forKey: GoogleDriveSettings.connectedKey)
        defer {
            if let oldID { defaults.set(oldID, forKey: GoogleDriveSettings.clientIDKey) }
            else { defaults.removeObject(forKey: GoogleDriveSettings.clientIDKey) }
            if let oldConnected { defaults.set(oldConnected, forKey: GoogleDriveSettings.connectedKey) }
            else { defaults.removeObject(forKey: GoogleDriveSettings.connectedKey) }
        }
        func names(_ specs: [[String: Any]]) -> [String] {
            specs.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        }
        let driveNames: Set<String> = ["google_drive", "google_drive_permissions",
                                       "google_drive_activity"]

        defaults.removeObject(forKey: GoogleDriveSettings.clientIDKey)
        defaults.removeObject(forKey: GoogleDriveSettings.connectedKey)
        let none = Set(names(ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false)))
        c["tools_hidden_when_not_connected"] = none.isDisjoint(with: driveNames)
        let forced = Set(names(ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false,
                                                  includeGoogleDrive: true)))
        c["tools_explicitly_included"] = driveNames.isSubset(of: forced)
        let excluded = Set(names(ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false,
                                                    includeGoogleDrive: false)))
        c["tools_explicitly_excluded"] = excluded.isDisjoint(with: driveNames)

        defaults.set("test-client.apps.googleusercontent.com",
                     forKey: GoogleDriveSettings.clientIDKey)
        defaults.set(true, forKey: GoogleDriveSettings.connectedKey)
        let connected = Set(names(ToolRegistry.specs(includeWorkspace: true, includeDispatcher: false)))
        c["tools_offered_when_connected"] = driveNames.isSubset(of: connected)
        let noWorkspace = Set(names(ToolRegistry.specs(includeWorkspace: false, includeDispatcher: false)))
        c["tools_absent_without_workspace_by_default"] = noWorkspace.isDisjoint(with: driveNames)
        let isolated = Set(names(ToolRegistry.specs(includeWorkspace: false, includeDispatcher: true)))
        c["tools_absent_in_dispatcher_isolated_specs"] = isolated.isDisjoint(with: driveNames)
    }

    // MARK: Validation, sensitive mode, sensitive tagging

    private static func validationChecks(_ c: inout [String: Bool]) async {
        // Sensitive mode blocks all three tools before any network call.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let file = await tool("google_drive", ["action": "about"], client: f.client,
                                  sensitiveMode: true)
            let perm = await tool("google_drive_permissions",
                                  ["action": "list", "file_id": "f1"], client: f.client,
                                  sensitiveMode: true)
            let act = await tool("google_drive_activity",
                                 ["action": "revisions_list", "file_id": "f1"], client: f.client,
                                 sensitiveMode: true)
            c["tool_sensitive_mode_blocks_all_three"] = file.text.contains("Sensitive mode")
                && perm.text.contains("Sensitive mode")
                && act.text.contains("Sensitive mode")
                && !file.isSensitive
                && f.transport.count == 0
        }

        // No stored tokens -> plain error, not sensitive.
        do {
            let f = GDFixture.drive({ _, _ in GDFixture.unexpected }, tokens: nil)
            let result = await tool("google_drive", ["action": "about"], client: f.client)
            c["tool_not_connected_error"] = result.text.contains("not connected")
                && !result.isSensitive && f.transport.count == 0
        }

        // Required arguments are enforced per action.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let missingAction = await tool("google_drive", [:], client: f.client)
            let missingFile = await tool("google_drive", ["action": "get"], client: f.client)
            let missingDelete = await tool("google_drive", ["action": "delete"], client: f.client)
            let missingDrive = await tool("google_drive",
                                          ["action": "drive_get"], client: f.client)
            let missingPermFile = await tool("google_drive_permissions",
                                             ["action": "list"], client: f.client)
            let missingPermID = await tool("google_drive_permissions",
                                           ["action": "remove", "file_id": "f1"], client: f.client)
            let missingActFile = await tool("google_drive_activity",
                                            ["action": "comments_create", "content": "x"],
                                            client: f.client)
            let missingActContent = await tool("google_drive_activity",
                                               ["action": "comments_create", "file_id": "f1"],
                                               client: f.client)
            c["tool_argument_validation"] =
                missingAction.text.contains("missing required argument: action")
                && missingFile.text.contains("missing required argument: file_id")
                && missingDelete.text.contains("missing required argument: file_id")
                && missingDrive.text.contains("missing required argument: drive_id")
                && missingPermFile.text.contains("missing required argument: file_id")
                && missingPermID.text.contains("missing required argument: permission_id")
                && missingActFile.text.contains("missing required argument: file_id")
                && missingActContent.text.contains("missing required argument: content")
                && !missingAction.isSensitive
                && f.transport.count == 0
        }

        // Router-level validation.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let badJSON = await GoogleDriveTools.execute(name: "google_drive",
                                                         argumentsJSON: "not json",
                                                         client: f.client, sensitiveMode: false)
            let unknownTool = await GoogleDriveTools.execute(name: "google_drive_x",
                                                             argumentsJSON: "{\"action\":\"about\"}",
                                                             client: f.client, sensitiveMode: false)
            c["tool_router_validation"] = badJSON.text.contains("arguments are not a JSON object")
                && unknownTool.text.contains("unknown tool: google_drive_x")
                && f.transport.count == 0
        }

        // Unknown actions (inside a tool call) return a JSON error tagged sensitive.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let file = await tool("google_drive", ["action": "explode"], client: f.client)
            let perm = await tool("google_drive_permissions",
                                  ["action": "explode", "file_id": "f1"], client: f.client)
            let act = await tool("google_drive_activity",
                                 ["action": "explode", "file_id": "f1"], client: f.client)
            c["tool_unknown_actions"] = file.text.contains("unknown action for google_drive")
                && perm.text.contains("unknown action for google_drive_permissions")
                && act.text.contains("unknown action for google_drive_activity")
                && f.transport.count == 0
        }

        // A successful call is tagged sensitive.
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["user": ["emailAddress": GDFixture.email]])
            }
            let result = await tool("google_drive", ["action": "about"], client: f.client)
            c["tool_about_sensitive_result"] = result.isSensitive
                && result.text.contains("user@example.invalid")
                && f.transport.count == 1
        }

        // A Drive-tainted chat may not hand work to the dispatcher: its routing
        // policy could send the prompt to a WAN model.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cowcat-gd-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = ToolRegistry(workspace: root)
            let blocked = await registry.executeAny(
                name: "dispatcher_plan", argumentsJSON: "{\"job_types\":[\"summarize\"]}",
                workspace: root, localOnlyContent: true)
            c["tainted_chat_blocks_dispatcher_delegation"] =
                blocked.text.contains("Dispatcher delegation is disabled")
                && blocked.text.contains("WAN model")
        }
    }

    // MARK: File actions (metadata/search)

    private static func fileActionChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["files": [["id": "f1", "name": "a.txt"]]])
            }
            let result = await tool("google_drive", [
                "action": "list", "query": "name contains 'a'", "folder_id": "fld",
                "page_size": 10, "order_by": "name", "corpora": "drive",
                "drive_id": "sd1", "include_trashed": false, "page_token": "pt",
            ], client: f.client)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["tool_list_action"] = result.isSensitive
                && result.text.contains("\"id\":\"f1\"")
                && q["q"] == "((name contains 'a') and 'fld' in parents) and trashed = false"
                && q["pageSize"] == "10" && q["orderBy"] == "name"
                && q["corpora"] == "drive" && q["driveId"] == "sd1"
                && q["pageToken"] == "pt"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "f1", "name": "a.txt"]) }
            let result = await tool("google_drive",
                                    ["action": "get", "file_id": "f1", "fields": "id,name"],
                                    client: f.client)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["tool_get_action_fields"] = result.text.contains("\"name\":\"a.txt\"")
                && result.isSensitive
                && q["fields"] == "id,name"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "copy-1", "name": "Copy"]) }
            let result = await tool("google_drive",
                ["action": "copy", "file_id": "f1", "name": "Copy",
                 "description": "d", "parent_id": "p1"], client: f.client)
            let req = f.transport.requests.first
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["tool_copy_action"] = result.isSensitive
                && req?.url?.path == "/drive/v3/files/f1/copy"
                && body["name"] as? String == "Copy"
                && body["description"] as? String == "d"
                && (body["parents"] as? [String]) == ["p1"]
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            let result = await tool("google_drive", ["action": "delete", "file_id": "f1"],
                                    client: f.client)
            c["tool_delete_action"] = result.isSensitive
                && result.text.contains("\"deleted\":true")
                && f.transport.requests.first?.httpMethod == "DELETE"
        }
        do {
            let f = GDFixture.drive { _, index in
                switch index {
                case 0: return GDFixture.json(["drives": [["id": "sd1", "name": "Team"]]])
                case 1: return GDFixture.json(["id": "sd1", "name": "Team"])
                case 2: return GDFixture.json(["startPageToken": "tok-1"])
                default: return GDFixture.json(["changes": [], "newStartPageToken": "tok-2"])
                }
            }
            let drives = await tool("google_drive",
                ["action": "drives", "query": "name contains 'Team'", "page_size": 25],
                client: f.client)
            let drive = await tool("google_drive",
                                   ["action": "drive_get", "drive_id": "sd1"], client: f.client)
            let start = await tool("google_drive", ["action": "changes"], client: f.client)
            let changes = await tool("google_drive",
                ["action": "changes", "page_token": "tok-1", "drive_id": "sd1",
                 "page_size": 5, "include_removed": true], client: f.client)
            let requests = f.transport.requests
            c["tool_drives_and_changes_actions"] = drives.text.contains("\"sd1\"")
                && drive.text.contains("\"name\":\"Team\"")
                && start.text.contains("\"startPageToken\":\"tok-1\"")
                && changes.text.contains("\"newStartPageToken\":\"tok-2\"")
                && changes.isSensitive
                && requests.count == 4
                && requests[0].url?.path == "/drive/v3/drives"
                && GDReq.query(requests[0])["pageSize"] == "25"
                && requests[1].url?.path == "/drive/v3/drives/sd1"
                && requests[2].url?.path == "/drive/v3/changes/startPageToken"
                && requests[3].url?.path == "/drive/v3/changes"
                && GDReq.query(requests[3])["includeRemoved"] == "true"
                && GDReq.query(requests[3])["pageToken"] == "tok-1"
        }
    }

    // MARK: Download action

    private static func downloadToolChecks(_ c: inout [String: Bool]) async {
        // Text file is returned inline with a provenance header.
        do {
            let f = GDFixture.drive { _, index in
                if index == 0 {
                    return GDFixture.json(["id": "f1", "name": "note.txt",
                                           "mimeType": "text/plain", "size": "5"])
                }
                return GDFixture.text("hello")
            }
            let result = await tool("google_drive", ["action": "download", "file_id": "f1"],
                                    client: f.client)
            c["tool_download_text"] = result.isSensitive
                && result.text.hasPrefix("Google Drive file: note.txt (id: f1, mime: text/plain)\n---\nhello")
                && f.transport.count == 2
        }

        // Binary files must go through save_to.
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["id": "p1", "name": "photo.png",
                                "mimeType": "image/png", "size": "3"])
            }
            let result = await tool("google_drive", ["action": "download", "file_id": "p1"],
                                    client: f.client)
            c["tool_download_binary_requires_save_to"] = !result.isSensitive
                && result.text.contains("not text")
                && result.text.contains("save_to")
                && f.transport.count == 1
        }

        // export_mime_type only applies to Google Workspace exports; a stored
        // binary file must not bypass the text check through it, and the
        // refusal carries the file's web link.
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["id": "bin1", "name": "blob.bin",
                                "mimeType": "application/octet-stream", "size": "4",
                                "webViewLink": "https://drive.google.com/file/d/bin1/view"])
            }
            let result = await tool("google_drive",
                                    ["action": "download", "file_id": "bin1",
                                     "export_mime_type": "text/plain"],
                                    client: f.client)
            c["tool_download_stored_ignores_export_mime"] =
                result.text.contains("not text")
                && result.text.contains("Open in Drive: https://drive.google.com/file/d/bin1/view")
                && !result.text.contains("export_mime_type to convert")
                && f.transport.count == 1
        }

        // Google Docs export to markdown by default.
        do {
            let f = GDFixture.drive { request, index in
                if index == 0 {
                    return GDFixture.json(["id": "d1", "name": "Plan",
                                           "mimeType": "application/vnd.google-apps.document"])
                }
                if GDReq.query(request)["mimeType"] == "text/markdown" {
                    return GDFixture.text("# Plan")
                }
                return GDFixture.unexpected
            }
            let result = await tool("google_drive", ["action": "download", "file_id": "d1"],
                                    client: f.client)
            c["tool_download_google_doc_export"] = result.isSensitive
                && result.text.contains("mime: text/markdown) [exported]")
                && result.text.hasSuffix("---\n# Plan")
                && f.transport.count == 2
        }

        // A binary export (PDF) is refused inline and hints at export_mime_type.
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["id": "d1", "name": "Plan",
                                "mimeType": "application/vnd.google-apps.document"])
            }
            let result = await tool("google_drive",
                ["action": "download", "file_id": "d1", "export_mime_type": "application/pdf"],
                client: f.client)
            c["tool_download_pdf_export_requires_save_to"] = result.text.contains("not text")
                && result.text.contains("export_mime_type")
                && f.transport.count == 1
        }

        // save_to writes bytes (creating parent folders) inside the workspace.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cowcat-gd-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let bytes = Data([0x89, 0x50, 0x4e])
            let f = GDFixture.drive { _, index in
                if index == 0 {
                    return GDFixture.json(["id": "p1", "name": "photo.png",
                                           "mimeType": "image/png", "size": "3"])
                }
                return GDFixture.bytes(bytes)
            }
            let result = await tool("google_drive",
                                    ["action": "download", "file_id": "p1",
                                     "save_to": "out/photo.png"],
                                    workspace: root, client: f.client)
            let saved = try? Data(contentsOf: root.appendingPathComponent("out/photo.png"))
            c["tool_download_save_to_writes_file"] = result.isSensitive
                && result.text.contains("\"saved\":\"out/photo.png\"")
                && result.text.contains("\"bytes\":3")
                && saved == bytes

            // Path escape / absolute path / missing workspace are refused.
            let metaOnly = { GDFixture.drive { _, _ in
                GDFixture.json(["id": "p1", "name": "photo.png", "mimeType": "image/png"])
            } }
            let escapeFixture = metaOnly()
            let escape = await tool("google_drive",
                                    ["action": "download", "file_id": "p1",
                                     "save_to": "../evil.png"],
                                    workspace: root, client: escapeFixture.client)
            let absoluteFixture = metaOnly()
            let absolute = await tool("google_drive",
                                      ["action": "download", "file_id": "p1",
                                       "save_to": "/tmp/evil.png"],
                                      workspace: root, client: absoluteFixture.client)
            let noWorkspaceFixture = metaOnly()
            let noWorkspace = await tool("google_drive",
                                         ["action": "download", "file_id": "p1",
                                          "save_to": "x.png"],
                                         workspace: nil, client: noWorkspaceFixture.client)
            c["tool_download_rejects_path_escape"] =
                escape.text.contains("escapes the workspace")
                && absolute.text.contains("relative to the workspace")
                && noWorkspace.text.contains("needs an active workspace")
                && !FileManager.default.fileExists(
                    atPath: root.deletingLastPathComponent().appendingPathComponent("evil.png").path)
        }

        // A clipped export must never be written to the workspace as if it
        // were the complete file.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cowcat-gd-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let destination = root.appendingPathComponent("partial.md")
            let truncated = GoogleDriveDownload(
                data: Data("# partial".utf8), mimeType: "text/markdown", name: "Big Doc",
                fileID: "d1", exported: true, truncated: true, totalSize: 200_000_000)
            var refused = false
            do { try GoogleDriveTools.writeWorkspaceDownload(truncated, to: destination) }
            catch { refused = true }
            let notWritten = !FileManager.default.fileExists(atPath: destination.path)
            let complete = GoogleDriveDownload(
                data: Data("# full".utf8), mimeType: "text/markdown", name: "Small Doc",
                fileID: "d2", exported: true, truncated: false, totalSize: 6)
            let wrote = (try? GoogleDriveTools.writeWorkspaceDownload(complete, to: destination)) != nil
            let saved = try? Data(contentsOf: destination)
            c["save_to_refuses_truncated_export"] =
                refused && notWritten && wrote && saved == Data("# full".utf8)
        }
    }

    // MARK: Create action

    private static func uploadToolChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "created-1", "name": "hello.txt"]) }
            let result = await tool("google_drive",
                ["action": "create", "name": "hello.txt", "content": "hi",
                 "parent_id": "folder-1"], client: f.client)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let text = String(decoding: req?.httpBody ?? Data(), as: UTF8.self)
            c["tool_create_text"] = result.isSensitive
                && result.text.contains("\"id\":\"created-1\"")
                && req?.url?.path == "/upload/drive/v3/files"
                && q["uploadType"] == "multipart"
                && text.contains("\"parents\":[\"folder-1\"]")
                && text.contains("Content-Type: text/plain\r\n\r\nhi")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "doc-1", "name": "Notes"]) }
            _ = await tool("google_drive",
                ["action": "create", "name": "Notes", "content": "# Hi",
                 "convert_to": "application/vnd.google-apps.document"], client: f.client)
            let text = String(decoding: f.transport.requests.first?.httpBody ?? Data(), as: UTF8.self)
            c["tool_create_converted_doc"] =
                text.contains("\"mimeType\":\"application/vnd.google-apps.document\"")
                && text.contains("\"name\":\"Notes\"")
                && text.contains("Content-Type: text/plain\r\n\r\n# Hi")
        }
        do {
            // A Google MIME passed as mime_type is a conversion target: the
            // media part must still declare the source type (text/plain).
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "doc-2"]) }
            _ = await tool("google_drive",
                ["action": "create", "name": "Notes", "content": "# Hi",
                 "mime_type": "application/vnd.google-apps.document"], client: f.client)
            let text = String(decoding: f.transport.requests.first?.httpBody ?? Data(), as: UTF8.self)
            c["tool_create_google_mime_uses_text_media"] =
                text.contains("\"mimeType\":\"application/vnd.google-apps.document\"")
                && text.contains("Content-Type: text/plain\r\n\r\n# Hi")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "json-1"]) }
            _ = await tool("google_drive",
                ["action": "create", "name": "data.json", "content": "{}",
                 "mime_type": "application/json"], client: f.client)
            let text = String(decoding: f.transport.requests.first?.httpBody ?? Data(), as: UTF8.self)
            c["tool_create_explicit_mime"] = text.contains("\"mimeType\":\"application/json\"")
                && text.contains("Content-Type: application/json\r\n\r\n{}")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "folder-9", "name": "Projects"]) }
            let result = await tool("google_drive",
                ["action": "create", "name": "Projects",
                 "mime_type": "application/vnd.google-apps.folder"], client: f.client)
            let req = f.transport.requests.first
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["tool_create_folder"] = result.isSensitive
                && result.text.contains("\"id\":\"folder-9\"")
                && req?.url?.path == "/drive/v3/files"
                && body["mimeType"] as? String == "application/vnd.google-apps.folder"
                && body["name"] as? String == "Projects"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let folderWithContent = await tool("google_drive",
                ["action": "create", "name": "X", "content": "x",
                 "mime_type": "application/vnd.google-apps.folder"], client: f.client)
            let both = await tool("google_drive",
                ["action": "create", "name": "X", "content": "x", "source_path": "a.txt"],
                client: f.client)
            let missingName = await tool("google_drive", ["action": "create"], client: f.client)
            c["tool_create_validation"] =
                folderWithContent.text.contains("a folder cannot have content")
                && both.text.contains("pass content or source_path, not both")
                && missingName.text.contains("missing required argument: name")
                && f.transport.count == 0
        }
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cowcat-gd-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try? Data("# Hi".utf8).write(to: root.appendingPathComponent("doc.md"))
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "md-1", "name": "Doc"]) }
            _ = await tool("google_drive",
                           ["action": "create", "name": "Doc", "source_path": "doc.md"],
                           workspace: root, client: f.client)
            let text = String(decoding: f.transport.requests.first?.httpBody ?? Data(), as: UTF8.self)
            c["tool_create_from_workspace_source"] = text.contains("\"name\":\"Doc\"")
                && text.contains("Content-Type: text/markdown\r\n\r\n# Hi")
                && !text.contains("\"mimeType\"")

            let f2 = GDFixture.drive { _, _ in GDFixture.unexpected }
            let escape = await tool("google_drive",
                                    ["action": "create", "name": "Doc",
                                     "source_path": "../secret.txt"],
                                    workspace: root, client: f2.client)
            let absolute = await tool("google_drive",
                                      ["action": "create", "name": "Doc",
                                       "source_path": "/etc/passwd"],
                                      workspace: root, client: f2.client)
            let noWorkspace = await tool("google_drive",
                                         ["action": "create", "name": "Doc",
                                          "source_path": "doc.md"],
                                         workspace: nil, client: f2.client)
            c["tool_create_source_path_sandboxed"] =
                escape.text.contains("escapes the workspace")
                && absolute.text.contains("relative to the workspace")
                && noWorkspace.text.contains("needs an active workspace")
                && f2.transport.count == 0
        }
    }

    // MARK: Update action

    private static func updateToolChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let result = await tool("google_drive", ["action": "update", "file_id": "f1"],
                                    client: f.client)
            c["tool_update_nothing_errors"] = result.text.contains("nothing to update")
                && !result.isSensitive && f.transport.count == 0
        }
        do {
            // Empty content/source_path and conversion without media must fail
            // loudly instead of becoming a metadata-only no-op.
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let empty = await tool("google_drive",
                ["action": "update", "file_id": "f1", "content": ""], client: f.client)
            let convertOnly = await tool("google_drive",
                ["action": "update", "file_id": "f1", "name": "n",
                 "convert_to": "application/vnd.google-apps.document"], client: f.client)
            let mimeWithName = await tool("google_drive",
                ["action": "update", "file_id": "f1", "name": "n",
                 "mime_type": "text/plain"], client: f.client)
            let mimeOnly = await tool("google_drive",
                ["action": "update", "file_id": "f1", "mime_type": "text/plain"],
                client: f.client)
            c["tool_update_empty_content_errors"] =
                empty.text.contains("content is empty (0 bytes)")
                && convertOnly.text.contains("mime_type/convert_to need content or source_path")
                && mimeWithName.text.contains("mime_type/convert_to need content or source_path")
                && mimeOnly.text.contains("nothing to update")
                && f.transport.count == 0
        }
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cowcat-gd-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try? Data().write(to: root.appendingPathComponent("empty.txt"))
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let result = await tool("google_drive",
                ["action": "update", "file_id": "f1", "source_path": "empty.txt"],
                workspace: root, client: f.client)
            c["tool_update_empty_source_errors"] =
                result.text.contains("source_path is empty (0 bytes)")
                && f.transport.count == 0
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "f1", "trashed": true]) }
            let result = await tool("google_drive",
                                    ["action": "update", "file_id": "f1", "trashed": true],
                                    client: f.client)
            let req = f.transport.requests.first
            c["tool_update_trash"] = result.isSensitive
                && req?.httpMethod == "PATCH"
                && (req.map(GDReq.jsonBody)?["trashed"] as? Bool) == true
                && result.text.contains("\"trashed\":true")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "f1", "name": "New name"]) }
            _ = await tool("google_drive",
                           ["action": "update", "file_id": "f1", "name": "New name"],
                           client: f.client)
            let body = f.transport.requests.first.map(GDReq.jsonBody) ?? [:]
            c["tool_update_rename"] = body["name"] as? String == "New name" && body.count == 1
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "f1", "parents": ["p2"]]) }
            _ = await tool("google_drive",
                           ["action": "update", "file_id": "f1",
                            "add_parent": "p2", "remove_parent": "p1"], client: f.client)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["tool_update_move"] = req?.httpMethod == "PATCH"
                && q["addParents"] == "p2" && q["removeParents"] == "p1"
                && (req.map(GDReq.jsonBody) ?? [:]).isEmpty
        }
        do {
            // Updating a plain file reads its MIME type, then uploads.
            let f = GDFixture.drive { _, index in
                if index == 0 { return GDFixture.json(["id": "f1", "mimeType": "text/plain"]) }
                return GDFixture.json(["id": "f1", "name": "f1"])
            }
            _ = await tool("google_drive",
                           ["action": "update", "file_id": "f1", "content": "new"],
                           client: f.client)
            let requests = f.transport.requests
            let text = String(decoding: requests.count > 1 ? requests[1].httpBody ?? Data() : Data(),
                              as: UTF8.self)
            c["tool_update_content_plain_file"] = requests.count == 2
                && requests.first.map(GDReq.query)?["fields"] == "id,mimeType"
                && requests[1].httpMethod == "PATCH"
                && requests[1].url?.path == "/upload/drive/v3/files/f1"
                && text.contains("Content-Type: text/plain\r\n\r\nnew")
                && !text.contains("\"mimeType\":\"application/")
        }
        do {
            // Updating a native Google Doc converts the uploaded text.
            let f = GDFixture.drive { _, index in
                if index == 0 {
                    return GDFixture.json(["id": "d1",
                                           "mimeType": "application/vnd.google-apps.document"])
                }
                return GDFixture.json(["id": "d1", "name": "d1"])
            }
            _ = await tool("google_drive",
                           ["action": "update", "file_id": "d1", "content": "new"],
                           client: f.client)
            let requests = f.transport.requests
            let text = String(decoding: requests.count > 1 ? requests[1].httpBody ?? Data() : Data(),
                              as: UTF8.self)
            c["tool_update_google_doc_converts"] =
                text.contains("\"mimeType\":\"application/vnd.google-apps.document\"")
                && text.contains("Content-Type: text/plain\r\n\r\nnew")
        }
        do {
            // A Google MIME passed as mime_type is a conversion target for an
            // update too, with the media part carrying the source type.
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "d1"]) }
            _ = await tool("google_drive",
                ["action": "update", "file_id": "d1", "content": "new",
                 "mime_type": "application/vnd.google-apps.document"], client: f.client)
            let requests = f.transport.requests
            let text = String(decoding: requests.first?.httpBody ?? Data(), as: UTF8.self)
            c["tool_update_google_mime_treated_as_conversion"] =
                requests.count == 1
                && text.contains("\"mimeType\":\"application/vnd.google-apps.document\"")
                && text.contains("Content-Type: text/plain\r\n\r\nnew")
        }
        do {
            // convert_to skips the metadata read.
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "d1"]) }
            _ = await tool("google_drive",
                ["action": "update", "file_id": "d1", "content": "new",
                 "convert_to": "application/vnd.google-apps.document"], client: f.client)
            let req = f.transport.requests.first
            let text = String(decoding: req?.httpBody ?? Data(), as: UTF8.self)
            c["tool_update_convert_without_metadata_read"] = f.transport.count == 1
                && req?.url?.path == "/upload/drive/v3/files/d1"
                && text.contains("\"mimeType\":\"application/vnd.google-apps.document\"")
        }
    }

    // MARK: Permission tool

    private static func permissionToolChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let badRole = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "boss", "type": "user",
                 "email": "user@example.invalid"], client: f.client)
            let badType = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "reader", "type": "robot"],
                client: f.client)
            let noEmail = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "reader", "type": "user"],
                client: f.client)
            let noDomain = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "reader", "type": "domain"],
                client: f.client)
            let updateNothing = await tool("google_drive_permissions",
                ["action": "update", "file_id": "f1", "permission_id": "p1"], client: f.client)
            let addNoRole = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "type": "anyone"], client: f.client)
            let addNoType = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "reader"], client: f.client)
            c["tool_permission_validation"] = badRole.text.contains("invalid role: boss")
                && badType.text.contains("invalid type: robot")
                && noEmail.text.contains("email is required for type user")
                && noDomain.text.contains("domain is required for type domain")
                && updateNothing.text.contains("nothing to update")
                && addNoRole.text.contains("missing required argument: role")
                && addNoType.text.contains("missing required argument: type")
                && f.transport.count == 0
        }
        do {
            let f = GDFixture.drive { _, index in
                switch index {
                case 0: return GDFixture.json(["permissions": [["id": "p1", "role": "reader"]]])
                case 1: return GDFixture.json(["id": "p2", "role": "reader", "type": "anyone"])
                default: return GDFixture.json(["id": "p3", "role": "writer"])
                }
            }
            let list = await tool("google_drive_permissions",
                ["action": "list", "file_id": "f1", "page_size": 25, "page_token": "pt"],
                client: f.client)
            let add = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "reader", "type": "anyone",
                 "allow_discovery": false], client: f.client)
            let update = await tool("google_drive_permissions",
                ["action": "update", "file_id": "f1", "permission_id": "p1",
                 "role": "writer", "remove_expiration": true], client: f.client)
            let requests = f.transport.requests
            c["tool_permission_list"] = list.isSensitive && list.text.contains("\"p1\"")
                && requests[0].url?.path == "/drive/v3/files/f1/permissions"
                && GDReq.query(requests[0])["pageSize"] == "25"
                && GDReq.query(requests[0])["pageToken"] == "pt"
            c["tool_permission_add_anyone"] = add.isSensitive
                && add.text.contains("\"type\":\"anyone\"")
                && requests[1].httpMethod == "POST"
                && (GDReq.jsonBody(requests[1])["allowFileDiscovery"] as? Bool) == false
                && GDReq.query(requests[1])["sendNotificationEmail"] == nil
            c["tool_permission_update"] = update.isSensitive
                && requests[2].httpMethod == "PATCH"
                && requests[2].url?.path == "/drive/v3/files/f1/permissions/p1"
                && GDReq.query(requests[2])["removeExpiration"] == "true"
                && (GDReq.jsonBody(requests[2])["role"] as? String) == "writer"
        }
        do {
            // Group grant with notify/email_message/expiration/ownership.
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "p4"]) }
            _ = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "organizer", "type": "group",
                 "email": "team@example.invalid", "notify": false,
                 "email_message": "please review",
                 "expiration_time": "2027-01-01T00:00:00Z", "transfer_ownership": true],
                client: f.client)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["tool_permission_add_group_params"] = q["sendNotificationEmail"] == "false"
                && q["emailMessage"] == "please review"
                && q["transferOwnership"] == "true"
                && body["role"] as? String == "organizer"
                && body["type"] as? String == "group"
                && body["emailAddress"] as? String == "team@example.invalid"
                && body["expirationTime"] as? String == "2027-01-01T00:00:00Z"
        }
        do {
            // Domain grant.
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "p5"]) }
            _ = await tool("google_drive_permissions",
                ["action": "add", "file_id": "f1", "role": "reader", "type": "domain",
                 "domain": "example.invalid", "allow_discovery": true], client: f.client)
            let body = f.transport.requests.first.map(GDReq.jsonBody) ?? [:]
            c["tool_permission_add_domain"] = body["domain"] as? String == "example.invalid"
                && (body["allowFileDiscovery"] as? Bool) == true
                && body["emailAddress"] == nil
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            let result = await tool("google_drive_permissions",
                ["action": "remove", "file_id": "f1", "permission_id": "p1"],
                client: f.client)
            c["tool_permission_remove"] = result.isSensitive
                && result.text.contains("\"removed\":\"p1\"")
                && f.transport.requests.first?.httpMethod == "DELETE"
        }
    }

    // MARK: Activity tool (comments, replies, revisions)

    private static func activityToolChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, index in
                switch index {
                case 0: return GDFixture.json(["id": "c1", "content": "Looks good"])
                case 1: return GDFixture.json(["id": "c1", "resolved": true])
                case 2: return GDFixture.json(["replies": [["id": "r1", "content": "Done"]]])
                case 3: return GDFixture.json(["id": "r2", "content": "Done", "action": "resolve"])
                case 4: return GDFixture.json(["revisions": [["id": "rev1"]]])
                default: return GDFixture.json(["id": "rev1", "keepForever": true])
                }
            }
            let create = await tool("google_drive_activity",
                ["action": "comments_create", "file_id": "f1", "content": "Looks good"],
                client: f.client)
            let update = await tool("google_drive_activity",
                ["action": "comments_update", "file_id": "f1", "comment_id": "c1",
                 "resolved": true], client: f.client)
            let repliesList = await tool("google_drive_activity",
                ["action": "replies_list", "file_id": "f1", "comment_id": "c1"],
                client: f.client)
            let reply = await tool("google_drive_activity",
                ["action": "replies_create", "file_id": "f1", "comment_id": "c1",
                 "content": "Done", "reply_action": "resolve"], client: f.client)
            let revisions = await tool("google_drive_activity",
                ["action": "revisions_list", "file_id": "f1", "page_size": 5], client: f.client)
            let revGet = await tool("google_drive_activity",
                ["action": "revisions_get", "file_id": "f1", "revision_id": "rev1"],
                client: f.client)
            let revUpdate = await tool("google_drive_activity",
                ["action": "revisions_update", "file_id": "f1", "revision_id": "rev1",
                 "keep_forever": true], client: f.client)
            let requests = f.transport.requests
            c["tool_activity_create_comment"] = create.isSensitive
                && create.text.contains("\"c1\"")
                && requests[0].httpMethod == "POST"
                && (GDReq.jsonBody(requests[0])["content"] as? String) == "Looks good"
                && requests[0].url?.path == "/drive/v3/files/f1/comments"
            c["tool_activity_update_comment_resolved"] = update.isSensitive
                && requests[1].httpMethod == "PATCH"
                && requests[1].url?.path == "/drive/v3/files/f1/comments/c1"
                && (GDReq.jsonBody(requests[1])["resolved"] as? Bool) == true
                && GDReq.jsonBody(requests[1])["content"] == nil
            c["tool_activity_replies"] = repliesList.text.contains("\"r1\"")
                && requests[2].httpMethod == "GET"
                && requests[2].url?.path == "/drive/v3/files/f1/comments/c1/replies"
                && reply.text.contains("\"r2\"")
                && requests[3].httpMethod == "POST"
                && (GDReq.jsonBody(requests[3])["action"] as? String) == "resolve"
                && (GDReq.jsonBody(requests[3])["content"] as? String) == "Done"
            c["tool_activity_revisions"] = revisions.text.contains("\"rev1\"")
                && requests[4].url?.path == "/drive/v3/files/f1/revisions"
                && GDReq.query(requests[4])["pageSize"] == "5"
                && revGet.text.contains("\"keepForever\":true")
                && requests[5].url?.path == "/drive/v3/files/f1/revisions/rev1"
                && revUpdate.isSensitive
                && requests[6].httpMethod == "PATCH"
                && (GDReq.jsonBody(requests[6])["keepForever"] as? Bool) == true
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let noContent = await tool("google_drive_activity",
                ["action": "comments_create", "file_id": "f1"], client: f.client)
            let updateNothing = await tool("google_drive_activity",
                ["action": "comments_update", "file_id": "f1", "comment_id": "c1"],
                client: f.client)
            let noCommentID = await tool("google_drive_activity",
                ["action": "comments_delete", "file_id": "f1"], client: f.client)
            let noRevisionID = await tool("google_drive_activity",
                ["action": "revisions_get", "file_id": "f1"], client: f.client)
            let revNothing = await tool("google_drive_activity",
                ["action": "revisions_update", "file_id": "f1", "revision_id": "rev1"],
                client: f.client)
            c["tool_activity_validation"] =
                noContent.text.contains("missing required argument: content")
                && updateNothing.text.contains("pass content and/or resolved")
                && noCommentID.text.contains("missing required argument: comment_id")
                && noRevisionID.text.contains("missing required argument: revision_id")
                && revNothing.text.contains("pass keep_forever, published, or publish_auto")
                && f.transport.count == 0
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            let result = await tool("google_drive_activity",
                ["action": "comments_delete", "file_id": "f1", "comment_id": "c1"],
                client: f.client)
            c["tool_activity_delete_comment"] = result.isSensitive
                && result.text.contains("\"deleted\":true")
                && f.transport.requests.first?.httpMethod == "DELETE"
        }
    }

    // MARK: Remaining Drive actions (empty trash, shared-drive CRUD, gets, deletes)

    private static func completeSurfaceToolChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            let myTrash = await tool("google_drive", ["action": "empty_trash"], client: f.client)
            let sharedTrash = await tool("google_drive",
                                         ["action": "empty_trash", "drive_id": "sd1"],
                                         client: f.client)
            let requests = f.transport.requests
            c["tool_empty_trash"] = myTrash.isSensitive
                && myTrash.text.contains("\"emptied\":true")
                && myTrash.text.contains("\"drive_id\":\"my-drive\"")
                && sharedTrash.text.contains("\"drive_id\":\"sd1\"")
                && requests.count == 2
                && requests[0].httpMethod == "DELETE"
                && requests[0].url?.path == "/drive/v3/files/trash"
                && GDReq.query(requests[0])["driveId"] == nil
                && GDReq.query(requests[1])["driveId"] == "sd1"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "sd-new", "name": "Team"]) }
            let created = await tool("google_drive",
                ["action": "drive_create", "name": "Team", "request_id": "req-9"],
                client: f.client)
            let auto = await tool("google_drive",
                ["action": "drive_create", "name": "Auto"], client: f.client)
            let requests = f.transport.requests
            let autoRequestID = requests.count > 1 ? GDReq.query(requests[1])["requestId"] ?? "" : ""
            c["tool_drive_create"] = created.isSensitive
                && created.text.contains("\"sd-new\"")
                && GDReq.query(requests[0])["requestId"] == "req-9"
                && (GDReq.jsonBody(requests[0])["name"] as? String) == "Team"
                && auto.text.contains("\"sd-new\"")
                && !autoRequestID.isEmpty && autoRequestID != "req-9"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "sd1", "name": "Renamed"]) }
            let updated = await tool("google_drive",
                ["action": "drive_update", "drive_id": "sd1", "name": "Renamed"],
                client: f.client)
            let missing = await tool("google_drive",
                ["action": "drive_update", "drive_id": "sd1"], client: f.client)
            let req = f.transport.requests.first
            c["tool_drive_update"] = updated.isSensitive
                && req?.httpMethod == "PATCH"
                && req?.url?.path == "/drive/v3/drives/sd1"
                && (req.map(GDReq.jsonBody)?["name"] as? String) == "Renamed"
                && missing.text.contains("nothing to update: pass name")
                && f.transport.count == 1
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            let deleted = await tool("google_drive",
                                     ["action": "drive_delete", "drive_id": "sd1"],
                                     client: f.client)
            let missing = await tool("google_drive", ["action": "drive_delete"], client: f.client)
            c["tool_drive_delete"] = deleted.isSensitive
                && deleted.text.contains("\"deleted\":true")
                && deleted.text.contains("\"drive_id\":\"sd1\"")
                && f.transport.requests.first?.httpMethod == "DELETE"
                && missing.text.contains("missing required argument: drive_id")
                && f.transport.count == 1
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "p1", "role": "reader"]) }
            let got = await tool("google_drive_permissions",
                ["action": "get", "file_id": "f1", "permission_id": "p1"], client: f.client)
            let missing = await tool("google_drive_permissions",
                ["action": "get", "file_id": "f1"], client: f.client)
            c["tool_permission_get"] = got.isSensitive
                && got.text.contains("\"p1\"")
                && f.transport.requests.first?.url?.path == "/drive/v3/files/f1/permissions/p1"
                && missing.text.contains("missing required argument: permission_id")
                && f.transport.count == 1
        }
        do {
            let f = GDFixture.drive { _, index in
                switch index {
                case 0: return GDFixture.json(["id": "c1", "content": "Hi"])
                case 1: return GDFixture.json(["id": "r1", "content": "Hi"])
                case 2: return GDFixture.json(["id": "r1", "content": "Edited"])
                default: return GDFixture.empty(status: 204)
                }
            }
            let comment = await tool("google_drive_activity",
                ["action": "comments_get", "file_id": "f1", "comment_id": "c1",
                 "include_deleted": true], client: f.client)
            let replyGet = await tool("google_drive_activity",
                ["action": "replies_get", "file_id": "f1", "comment_id": "c1",
                 "reply_id": "r1"], client: f.client)
            let replyUpdate = await tool("google_drive_activity",
                ["action": "replies_update", "file_id": "f1", "comment_id": "c1",
                 "reply_id": "r1", "content": "Edited"], client: f.client)
            let replyDelete = await tool("google_drive_activity",
                ["action": "replies_delete", "file_id": "f1", "comment_id": "c1",
                 "reply_id": "r1"], client: f.client)
            let revisionDelete = await tool("google_drive_activity",
                ["action": "revisions_delete", "file_id": "f1", "revision_id": "rev1"],
                client: f.client)
            let requests = f.transport.requests
            c["tool_activity_get_comment"] = comment.isSensitive
                && comment.text.contains("\"c1\"")
                && requests[0].httpMethod == "GET"
                && requests[0].url?.path == "/drive/v3/files/f1/comments/c1"
                && GDReq.query(requests[0])["includeDeleted"] == "true"
            c["tool_activity_reply_get_update_delete"] = replyGet.isSensitive
                && replyGet.text.contains("\"r1\"")
                && requests[1].httpMethod == "GET"
                && requests[1].url?.path == "/drive/v3/files/f1/comments/c1/replies/r1"
                && replyUpdate.text.contains("\"Edited\"")
                && requests[2].httpMethod == "PATCH"
                && (GDReq.jsonBody(requests[2])["content"] as? String) == "Edited"
                && replyDelete.text.contains("\"deleted\":true")
                && requests[3].httpMethod == "DELETE"
                && requests[3].url?.path == "/drive/v3/files/f1/comments/c1/replies/r1"
                && revisionDelete.text.contains("\"revision_id\":\"rev1\"")
                && requests[4].httpMethod == "DELETE"
                && requests[4].url?.path == "/drive/v3/files/f1/revisions/rev1"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let noComment = await tool("google_drive_activity",
                ["action": "comments_get", "file_id": "f1"], client: f.client)
            let noReply = await tool("google_drive_activity",
                ["action": "replies_update", "file_id": "f1", "comment_id": "c1",
                 "content": "x"], client: f.client)
            let noReplyContent = await tool("google_drive_activity",
                ["action": "replies_update", "file_id": "f1", "comment_id": "c1",
                 "reply_id": "r1"], client: f.client)
            let noReplyDelete = await tool("google_drive_activity",
                ["action": "replies_delete", "file_id": "f1", "comment_id": "c1"],
                client: f.client)
            let noRevision = await tool("google_drive_activity",
                ["action": "revisions_delete", "file_id": "f1"], client: f.client)
            c["tool_activity_new_action_validation"] =
                noComment.text.contains("missing required argument: comment_id")
                && noReply.text.contains("missing required argument: reply_id")
                && noReplyContent.text.contains("missing required argument: content")
                && noReplyDelete.text.contains("missing required argument: reply_id")
                && noRevision.text.contains("missing required argument: revision_id")
                && f.transport.count == 0
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            let result = await tool("google_drive", ["action": "drive_create"], client: f.client)
            c["tool_drive_create_requires_name"] =
                result.text.contains("missing required argument: name") && f.transport.count == 0
        }
    }

    // MARK: Tool helpers

    private static func helperChecks(_ c: inout [String: Bool]) {
        c["json_text_sorted_keys"] = GoogleDriveTools.jsonText(["b": 1, "a": 2])
            == "{\"a\":2,\"b\":1}"
        let long = GoogleDriveTools.jsonText(["k": String(repeating: "a", count: 200)],
                                             limit: 40)
        c["json_text_truncates"] = long.hasPrefix("{\"k\":\"aaaa")
            && long.hasSuffix("…[truncated 168 chars]")
        c["tool_limits"] = GoogleDriveTools.defaultTextBytes == 262_144
            && GoogleDriveTools.maxTextBytes == 2 * 1024 * 1024
            && GoogleDriveTools.maxOutputChars == 60_000

        c["infer_mime_types"] = GoogleDriveTools.inferMimeType(for: "a.md") == "text/markdown"
            && GoogleDriveTools.inferMimeType(for: "a.CSV") == "text/csv"
            && GoogleDriveTools.inferMimeType(for: "a.json") == "application/json"
            && GoogleDriveTools.inferMimeType(for: "a.png") == "image/png"
            && GoogleDriveTools.inferMimeType(for: "a.pdf") == "application/pdf"
            && GoogleDriveTools.inferMimeType(for: "a.docx")
                == "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            && GoogleDriveTools.inferMimeType(for: "README") == "application/octet-stream"
            && GoogleDriveTools.inferMimeType(for: "a.unknown") == "application/octet-stream"
        c["text_mime_detection"] = GoogleDriveTools.isTextMIME("text/plain")
            && GoogleDriveTools.isTextMIME("text/html")
            && GoogleDriveTools.isTextMIME("application/json")
            && GoogleDriveTools.isTextMIME("application/xml")
            && GoogleDriveTools.isTextMIME("application/javascript")
            && GoogleDriveTools.isTextMIME("application/x-ndjson")
            && !GoogleDriveTools.isTextMIME("image/png")
            && !GoogleDriveTools.isTextMIME("application/pdf")
            && !GoogleDriveTools.isTextMIME("application/octet-stream")

        let root = URL(fileURLWithPath: "/tmp/cowcat-gd-root-\(UUID().uuidString.prefix(6))",
                       isDirectory: true)
        let safe = try? GoogleDriveTools.safeWorkspaceURL("sub/file.txt", workspace: root)
        c["safe_workspace_relative"] = safe?.path == root.appendingPathComponent("sub/file.txt").path
        let dotted = try? GoogleDriveTools.safeWorkspaceURL("sub/../ok.txt", workspace: root)
        c["safe_workspace_dotdot_inside"] =
            dotted?.path == root.appendingPathComponent("ok.txt").path
        func rejected(_ path: String) -> Bool {
            do { _ = try GoogleDriveTools.safeWorkspaceURL(path, workspace: root) }
            catch { return true }
            return false
        }
        c["safe_workspace_rejects_escapes"] = rejected("../escape.txt")
            && rejected("/etc/passwd")
            && rejected("~/x")
            && rejected("   ")
            && rejected("..")

        // A symlink inside the workspace must not let a Drive upload/download
        // leave the workspace; a symlink that stays inside resolves normally.
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory
            .appendingPathComponent("cowcat-gd-sandbox-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let outside = fm.temporaryDirectory
            .appendingPathComponent("cowcat-gd-outside-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? fm.createDirectory(at: sandbox.appendingPathComponent("inner", isDirectory: true),
                                withIntermediateDirectories: true)
        try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: sandbox.appendingPathComponent("outlink").path,
                                   withDestinationPath: outside.path)
        try? fm.createSymbolicLink(atPath: sandbox.appendingPathComponent("inlink").path,
                                   withDestinationPath: sandbox.appendingPathComponent("inner").path)
        defer {
            try? fm.removeItem(at: sandbox)
            try? fm.removeItem(at: outside)
        }
        func rejectedInSandbox(_ path: String) -> Bool {
            do { _ = try GoogleDriveTools.safeWorkspaceURL(path, workspace: sandbox) }
            catch { return true }
            return false
        }
        let internalLink = try? GoogleDriveTools.safeWorkspaceURL("inlink/note.txt",
                                                                workspace: sandbox)
        let expectedInner = sandbox.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("inner/note.txt").path
        c["safe_workspace_symlink_escape_rejected"] =
            rejectedInSandbox("outlink/evil.txt")
            && rejectedInSandbox("outlink/newdir/evil.txt")
        c["safe_workspace_symlink_inside_allowed"] = internalLink?.path == expectedInner
    }

    // MARK: Sensitive tagging and the content-taint gate

    private static func taintChecks(_ c: inout [String: Bool]) {
        c["tool_result_sensitive_flag"] = ToolResult.ok("x").isSensitive == false
            && ToolResult.error("x").isSensitive == false
            && ToolResult.sensitive("x").isSensitive == true
            && ToolResult.sensitive("x").text == "x"
            && ToolResult.ok("x").text == "x"
            && ToolResult.error("x").text == "ERROR: x"

        c["taint_gate_matrix"] =
            SensitiveContentGate.violation(hasSensitiveContent: false, scope: .onDevice) == nil
            && SensitiveContentGate.violation(hasSensitiveContent: false, scope: .lan) == nil
            && SensitiveContentGate.violation(hasSensitiveContent: false, scope: .blocked) == nil
            && SensitiveContentGate.violation(hasSensitiveContent: true, scope: .onDevice) == nil
            && SensitiveContentGate.violation(hasSensitiveContent: true, scope: .lan) == nil
            && SensitiveContentGate.violation(hasSensitiveContent: true, scope: .blocked)
                == SensitiveContentGate.violationMessage
            && SensitiveContentGate.violationMessage.contains("LAN")

        do {
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            // Round-trip keeps the flag.
            let message = StoredMessage(role: "tool", text: "Drive data",
                                        toolName: "google_drive", sensitive: true)
            let data = try? encoder.encode(message)
            let decoded = data.flatMap { try? decoder.decode(StoredMessage.self, from: $0) }
            c["stored_message_sensitive_roundtrip"] = decoded?.sensitive == true
                && decoded?.toolName == "google_drive"

            // Sessions written before this field decode with false.
            let legacy = Data("{\"role\":\"assistant\",\"text\":\"old\"}".utf8)
            let legacyMessage = try? decoder.decode(StoredMessage.self, from: legacy)
            c["stored_message_legacy_defaults_false"] =
                legacyMessage != nil && legacyMessage?.sensitive == false

            // Live messages keep the flag; hidden entries stay out.
            let visible = StoredMessage(role: "assistant", text: "summary", sensitive: true)
            let hidden = StoredMessage(role: "tool", text: "hidden", hidden: true, sensitive: true)
            let session = StoredSession(id: "s1", title: "t", model: "m",
                                        messages: [visible, hidden], updated: Date(),
                                        reasoning: nil)
            let live = ChatModel.messages(from: session)
            c["chat_messages_preserve_sensitive"] = live.count == 1
                && live.first?.sensitive == true
                && live.first?.text == "summary"
        }
    }
}
