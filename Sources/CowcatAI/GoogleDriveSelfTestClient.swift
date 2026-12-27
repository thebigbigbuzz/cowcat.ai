import Foundation

// MARK: - Drive API v3 client: request shapes, retries, uploads, downloads

extension GoogleDriveSelfTest {
    static func runClientChecks(_ c: inout [String: Bool]) async {
        await aboutAndListChecks(&c)
        await retryAndAuthChecks(&c)
        await uploadChecks(&c)
        await downloadChecks(&c)
        await metadataMutationChecks(&c)
        await sharingAndActivityClientChecks(&c)
        await completeSurfaceClientChecks(&c)
        staticHelperChecks(&c)
    }

    // MARK: about / files.list

    private static func aboutAndListChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json([
                    "user": ["displayName": "Test User", "emailAddress": "user@example.invalid"],
                    "storageQuota": ["usage": "10", "limit": "100"],
                ])
            }
            let result = try? await f.client.about()
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let user = result?["user"] as? [String: Any]
            c["about_request"] = req?.httpMethod == "GET"
                && req?.url?.host == "www.googleapis.com"
                && req?.url?.path == "/drive/v3/about"
                && (q["fields"] ?? "").contains("user(displayName,emailAddress)")
                && (q["fields"] ?? "").contains("storageQuota(")
                && req?.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-access"
                && req?.value(forHTTPHeaderField: "Accept") == "application/json"
                && (req?.value(forHTTPHeaderField: "User-Agent") ?? "").hasPrefix("cowcat.ai/")
            c["about_result"] = user?["emailAddress"] as? String == "user@example.invalid"
                && f.transport.count == 1
        }

        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["files": [], "nextPageToken": "next"]) }
            _ = try? await f.client.listFiles(
                query: "name contains 'cowcat'", folderID: "folder-123", pageSize: nil,
                pageToken: nil, orderBy: nil, corpora: nil, driveID: nil,
                includeTrashed: false, fields: nil)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["list_request"] = req?.httpMethod == "GET"
                && req?.url?.host == "www.googleapis.com"
                && req?.url?.path == "/drive/v3/files"
                && req?.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-access"
            c["list_defaults"] = q["pageSize"] == "50"
                && q["supportsAllDrives"] == "true"
                && q["includeItemsFromAllDrives"] == "true"
                && q["spaces"] == "drive"
                && (q["fields"] ?? "").hasPrefix("nextPageToken,incompleteSearch,files(")
                && q["pageToken"] == nil && q["orderBy"] == nil
                && q["corpora"] == nil && q["driveId"] == nil
            c["list_folder_and_trashed_query"] =
                q["q"] == "((name contains 'cowcat') and 'folder-123' in parents) and trashed = false"
        }

        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["files": []]) }
            _ = try? await f.client.listFiles(
                query: "", folderID: nil, pageSize: 5000, pageToken: "tok",
                orderBy: "modifiedTime desc", corpora: "drive", driveID: "sd-1",
                includeTrashed: false, fields: "files(id)")
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["list_empty_query_trashed_false"] = q["q"] == "trashed = false"
            c["list_page_size_clamped_high"] = q["pageSize"] == "1000"
            c["list_optional_params"] = q["pageToken"] == "tok"
                && q["orderBy"] == "modifiedTime desc"
                && q["corpora"] == "drive"
                && q["driveId"] == "sd-1"
                && q["fields"] == "files(id)"
        }

        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["files": []]) }
            _ = try? await f.client.listFiles(
                query: "trashed = true", folderID: nil, pageSize: 0, pageToken: nil,
                orderBy: nil, corpora: nil, driveID: nil, includeTrashed: false, fields: nil)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["list_existing_trashed_clause_kept"] = q["q"] == "trashed = true"
            c["list_page_size_clamped_low"] = q["pageSize"] == "1"
        }

        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["files": []]) }
            _ = try? await f.client.listFiles(
                query: "", folderID: nil, pageSize: nil, pageToken: nil,
                orderBy: nil, corpora: nil, driveID: nil, includeTrashed: true, fields: nil)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["list_include_trashed_no_clause"] = q["q"] == nil
        }

        do {
            // "trashed" inside a quoted string literal is data, not a filter:
            // the default live-files clause must still be appended.
            let f = GDFixture.drive { _, _ in GDFixture.json(["files": []]) }
            _ = try? await f.client.listFiles(
                query: "name contains 'trashed'", folderID: nil, pageSize: nil,
                pageToken: nil, orderBy: nil, corpora: nil, driveID: nil,
                includeTrashed: false, fields: nil)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["list_trashed_word_in_literal_still_filters"] =
                q["q"] == "(name contains 'trashed') and trashed = false"
        }
        c["query_trashed_clause_detection"] =
            GoogleDriveClient.queryConstrainsTrashed("trashed = true")
            && GoogleDriveClient.queryConstrainsTrashed("trashed=false")
            && GoogleDriveClient.queryConstrainsTrashed("name = 'a' and TRASHED = true")
            && !GoogleDriveClient.queryConstrainsTrashed("name contains 'trashed'")
            && !GoogleDriveClient.queryConstrainsTrashed("fullText contains 'x trashed = true'")
            && !GoogleDriveClient.queryConstrainsTrashed("name contains 'it\\'s trashed = true'")
            && !GoogleDriveClient.queryConstrainsTrashed("")

        c["query_escape_value"] =
            GoogleDriveClient.escapeQueryValue("Bob's \\ file") == "Bob\\'s \\\\ file"

        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "meta1", "name": "Meta"]) }
            let file = try? await f.client.getFile(id: "meta1")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["get_file_request"] = file?["id"] as? String == "meta1"
                && req?.url?.path == "/drive/v3/files/meta1"
                && q["supportsAllDrives"] == "true"
                && (q["fields"] ?? "").contains("capabilities(canEdit,canComment,canShare,canDelete,canTrash,canDownload)")
            _ = try? await f.client.getFile(id: "meta1", fields: "id,name")
            c["get_file_custom_fields"] =
                f.transport.requests.last.map(GDReq.query)?["fields"] == "id,name"
        }
    }

    // MARK: Retries, API errors, 401 refresh

    private static func retryAndAuthChecks(_ c: inout [String: Bool]) async {
        // 429 (Retry-After: 0) -> rate-limit 403 -> 200.
        do {
            let delays = GDTestBox<[TimeInterval]>([])
            let f = GDFixture.drive({ _, index in
                switch index {
                case 0:
                    return GDFixture.json(
                        ["error": ["code": 429, "message": "Rate Limit Exceeded"]],
                        status: 429, headers: ["Retry-After": "0"])
                case 1:
                    return GDFixture.json(
                        ["error": ["code": 403, "message": "Rate limit",
                                   "errors": [["reason": "userRateLimitExceeded",
                                               "message": "Rate limit"]]]],
                        status: 403)
                default:
                    return GDFixture.json(["files": []])
                }
            }, sleeper: { seconds in delays.mutate { $0.append(seconds) } })
            let result = try? await f.client.about()
            let recorded = delays.get()
            c["retry_429_then_403_then_200"] = result != nil && f.transport.count == 3
            c["retry_retry_after_zero"] = recorded.count == 2 && recorded.first == 0.0
            c["retry_exponential_step_two"] = recorded.count == 2
                && recorded[1] >= 2.0 && recorded[1] <= 2.5
        }

        // Non-retryable 403 fails after one attempt with the parsed envelope.
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(
                    ["error": [
                        "code": 403,
                        "message": "The user does not have sufficient permissions for this file.",
                        "errors": [["reason": "insufficientFilePermissions", "message": "no"]],
                    ]],
                    status: 403)
            }
            var caught: GoogleDriveAPIError?
            do { _ = try await f.client.getFile(id: "f1") }
            catch let error as GoogleDriveAPIError { caught = error }
            catch {}
            c["non_retryable_403_single_attempt"] = f.transport.count == 1
            c["api_error_fields"] = caught?.status == 403
                && caught?.reason == "insufficientFilePermissions"
                && caught?.message == "The user does not have sufficient permissions for this file."
            c["api_error_description"] = caught?.errorDescription
                == "Google Drive API error 403 (insufficientFilePermissions): The user does not have sufficient permissions for this file."
        }

        // Retryable matrix.
        func api(_ status: Int, _ reason: String? = nil) -> GoogleDriveAPIError {
            GoogleDriveAPIError(status: status, message: "", reason: reason)
        }
        c["retryable_matrix"] = GoogleDriveClient.isRetryable(api(429))
            && GoogleDriveClient.isRetryable(api(500))
            && GoogleDriveClient.isRetryable(api(503))
            && GoogleDriveClient.isRetryable(api(408))
            && GoogleDriveClient.isRetryable(api(403, "userRateLimitExceeded"))
            && GoogleDriveClient.isRetryable(api(403, "rateLimitExceeded"))
            && GoogleDriveClient.isRetryable(api(403, "dailyLimitExceeded"))
            && GoogleDriveClient.isRetryable(api(403, "sharingRateLimitExceeded"))
            && !GoogleDriveClient.isRetryable(api(403, "insufficientFilePermissions"))
            && !GoogleDriveClient.isRetryable(api(403, "forbidden"))
            && !GoogleDriveClient.isRetryable(api(400))
            && !GoogleDriveClient.isRetryable(api(401))
            && !GoogleDriveClient.isRetryable(api(404))

        let statusFallback = GoogleDriveClient.apiError(
            status: 400,
            data: Data("{\"error\":{\"code\":400,\"message\":\"Bad\",\"status\":\"INVALID_ARGUMENT\"}}".utf8))
        c["api_error_status_fallback"] = statusFallback.reason == "INVALID_ARGUMENT"
            && statusFallback.message == "Bad"
        let plain = GoogleDriveClient.apiError(status: 502, data: Data("<html>bad gateway</html>".utf8))
        c["api_error_plain_body"] = plain.message.contains("bad gateway") && plain.reason == nil
        let blank = GoogleDriveClient.apiError(status: 500, data: Data())
        c["api_error_empty_body"] = blank.message == "" && blank.reason == nil

        // 401 -> refresh -> replay the same request with the new bearer.
        do {
            let f = GDFixture.drive({ request, _ in
                if request.url?.host == "oauth2.googleapis.com" {
                    return GDFixture.json(["access_token": "ya29.replayed", "expires_in": 3600])
                }
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-access" {
                    return GDFixture.json(
                        ["error": ["code": 401, "message": "Invalid Credentials",
                                   "errors": [["reason": "authError",
                                               "message": "Invalid Credentials"]]]],
                        status: 401)
                }
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.replayed" {
                    return GDFixture.json(["user": ["emailAddress": "user@example.invalid"]])
                }
                return GDFixture.unexpected
            })
            let result = try? await f.client.about()
            let requests = f.transport.requests
            let saved = try? f.store.load()
            c["refreshed_on_401_and_replayed"] = result?["user"] != nil
                && requests.count == 3
                && requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-access"
                && requests[1].url?.host == "oauth2.googleapis.com"
                && requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer ya29.replayed"
                && requests[2].url?.path == "/drive/v3/about"
            c["refresh_after_401_updates_tokens"] = saved?.accessToken == "ya29.replayed"
                && saved?.refreshToken == "1//test-refresh"
                && saved?.email == GDFixture.email
        }
    }

    // MARK: Uploads (multipart/related and resumable)

    private static func uploadChecks(_ c: inout [String: Bool]) async {
        // Small create: multipart/related.
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["id": "new-1", "name": "hello.txt", "mimeType": "text/plain"])
            }
            let created = try? await f.client.createFile(
                metadata: ["name": "hello.txt"],
                data: Data("hello world".utf8), mediaMimeType: "text/plain")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let contentType = req?.value(forHTTPHeaderField: "Content-Type") ?? ""
            let bodyText = String(decoding: req?.httpBody ?? Data(), as: UTF8.self)
            let boundary = contentType.components(separatedBy: "boundary=").last ?? ""
            c["multipart_create_request"] = created?["id"] as? String == "new-1"
                && req?.httpMethod == "POST"
                && req?.url?.host == "www.googleapis.com"
                && req?.url?.path == "/upload/drive/v3/files"
                && q["uploadType"] == "multipart"
                && q["supportsAllDrives"] == "true"
                && (q["fields"] ?? "").contains("id,name,mimeType")
                && contentType.hasPrefix("multipart/related; boundary=cowcat_")
                && req?.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-access"
            c["multipart_body_parts"] = !boundary.isEmpty
                && bodyText.hasPrefix("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n")
                && bodyText.contains("\"name\":\"hello.txt\"")
                && bodyText.contains("\r\n--\(boundary)\r\nContent-Type: text/plain\r\n\r\nhello world\r\n--\(boundary)--")
                && bodyText.hasSuffix("--\(boundary)--")
        }

        // Metadata-only create (folder).
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["id": "folder-1", "name": "Projects",
                                "mimeType": "application/vnd.google-apps.folder"])
            }
            let created = try? await f.client.createFile(
                metadata: ["name": "Projects", "mimeType": "application/vnd.google-apps.folder"],
                data: nil, mediaMimeType: "application/octet-stream")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["create_folder_metadata_only"] = created?["id"] as? String == "folder-1"
                && req?.httpMethod == "POST"
                && req?.url?.host == "www.googleapis.com"
                && req?.url?.path == "/drive/v3/files"
                && q["supportsAllDrives"] == "true"
                && (q["fields"] ?? "").contains("id,name,mimeType")
                && req?.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8"
                && body["name"] as? String == "Projects"
                && body["mimeType"] as? String == "application/vnd.google-apps.folder"
            let f2 = GDFixture.drive { _, _ in GDFixture.json(["id": "folder-2"]) }
            _ = try? await f2.client.createFile(metadata: ["name": "Empty"],
                                                data: Data(), mediaMimeType: "text/plain")
            c["create_empty_data_is_metadata_only"] =
                f2.transport.requests.first?.url?.path == "/drive/v3/files"
        }

        // Above 5 MiB: resumable session with 8 MiB chunks.
        do {
            let total = 9 * 1024 * 1024
            let data = Data(repeating: 0x61, count: total)
            let session = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&upload_id=session-1"
            let f = GDFixture.drive { _, index in
                switch index {
                case 0: return GDFixture.empty(status: 200, headers: ["Location": session])
                case 1: return GDFixture.empty(status: 308, headers: ["Range": "bytes=0-8388607"])
                default: return GDFixture.json(["id": "big-1", "name": "big.bin"])
                }
            }
            let created = try? await f.client.createFile(
                metadata: ["name": "big.bin"], data: data,
                mediaMimeType: "application/octet-stream")
            let requests = f.transport.requests
            let initReq = requests.first
            let initQ = initReq.map(GDReq.query) ?? [:]
            let put1 = requests.count > 1 ? requests[1] : nil
            let put2 = requests.count > 2 ? requests[2] : nil
            c["resumable_init_session"] = created?["id"] as? String == "big-1"
                && requests.count == 3
                && initReq?.httpMethod == "POST"
                && initReq?.url?.path == "/upload/drive/v3/files"
                && initQ["uploadType"] == "resumable"
                && initQ["supportsAllDrives"] == "true"
                && initReq?.value(forHTTPHeaderField: "X-Upload-Content-Type") == "application/octet-stream"
                && initReq?.value(forHTTPHeaderField: "X-Upload-Content-Length") == String(total)
                && initReq?.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-access"
                && initReq?.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8"
                && (initReq.map(GDReq.jsonBody)?["name"] as? String) == "big.bin"
            c["resumable_chunk_one"] = put1?.httpMethod == "PUT"
                && put1?.url?.absoluteString == session
                && put1?.value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/\(total)"
                && put1?.value(forHTTPHeaderField: "Content-Length") == "8388608"
                && put1?.httpBody?.count == 8388608
                && put1?.value(forHTTPHeaderField: "Authorization") == nil
            c["resumable_final_chunk"] = put2?.httpMethod == "PUT"
                && put2?.url?.absoluteString == session
                && put2?.value(forHTTPHeaderField: "Content-Range")
                    == "bytes 8388608-\(total - 1)/\(total)"
                && put2?.value(forHTTPHeaderField: "Content-Length") == "1048576"
                && put2?.httpBody?.count == 1048576
                && put2?.value(forHTTPHeaderField: "Authorization") == nil
        }

        // The next chunk starts where the service reports it is (Range).
        do {
            let total = 9 * 1024 * 1024
            let data = Data(repeating: 0x62, count: total)
            let session = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&upload_id=session-2"
            let f = GDFixture.drive { _, index in
                switch index {
                case 0: return GDFixture.empty(status: 200, headers: ["Location": session])
                case 1: return GDFixture.empty(status: 308, headers: ["Range": "bytes=0-4194303"])
                default: return GDFixture.json(["id": "partial-1"])
                }
            }
            let created = try? await f.client.createFile(
                metadata: ["name": "p.bin"], data: data,
                mediaMimeType: "application/octet-stream")
            let put2 = f.transport.requests.count > 2 ? f.transport.requests[2] : nil
            c["resumable_resumes_from_server_range"] = created?["id"] as? String == "partial-1"
                && f.transport.count == 3
                && put2?.value(forHTTPHeaderField: "Content-Range")
                    == "bytes 4194304-\(total - 1)/\(total)"
                && put2?.httpBody?.count == total - 4194304
        }

        // A failed chunk is recovered by asking the session for its offset.
        do {
            let total = 9 * 1024 * 1024
            let data = Data(repeating: 0x63, count: total)
            let session = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&upload_id=session-3"
            let f = GDFixture.drive({ _, index in
                switch index {
                case 0: return GDFixture.empty(status: 200, headers: ["Location": session])
                case 1: return GDFixture.json(["error": ["code": 500, "message": "Backend Error"]],
                                              status: 500)
                case 2: return GDFixture.empty(status: 308, headers: ["Range": "bytes=0-8388607"])
                default: return GDFixture.json(["id": "recovered-1"])
                }
            }, maxAttempts: 1)
            let created = try? await f.client.createFile(
                metadata: ["name": "r.bin"], data: data,
                mediaMimeType: "application/octet-stream")
            let requests = f.transport.requests
            let statusReq = requests.count > 2 ? requests[2] : nil
            let finalReq = requests.count > 3 ? requests[3] : nil
            c["resumable_recovers_via_status_query"] = created?["id"] as? String == "recovered-1"
                && requests.count == 4
                && statusReq?.httpMethod == "PUT"
                && statusReq?.value(forHTTPHeaderField: "Content-Range") == "bytes */\(total)"
                && (statusReq?.httpBody ?? Data()).isEmpty
                && finalReq?.value(forHTTPHeaderField: "Content-Range")
                    == "bytes 8388608-\(total - 1)/\(total)"
        }

        // Session URIs outside googleapis.com (or not HTTPS) are refused.
        do {
            let data = Data(repeating: 0x64, count: 6 * 1024 * 1024)
            let cases: [(String, String)] = [
                ("foreign", "https://evil.example.com/upload?upload_id=x"),
                ("suffix_spoof", "https://googleapis.com.evil.example/upload"),
                ("insecure", "http://www.googleapis.com/upload?upload_id=x"),
            ]
            for (name, location) in cases {
                let f = GDFixture.drive { _, _ in
                    GDFixture.empty(status: 200, headers: ["Location": location])
                }
                var failed = false
                do {
                    _ = try await f.client.createFile(metadata: ["name": "x"], data: data,
                                                      mediaMimeType: "application/octet-stream")
                } catch GoogleDriveError.transport { failed = true } catch {}
                c["resumable_rejects_\(name)_location"] = failed && f.transport.count == 1
            }
        }
    }

    // MARK: Downloads and exports

    private static func downloadChecks(_ c: inout [String: Bool]) async {
        // Stored file via alt=media.
        do {
            let meta: [String: Any] = ["id": "f1", "name": "note.txt",
                                       "mimeType": "text/plain", "size": "5"]
            let f = GDFixture.drive { _, _ in GDFixture.text("hello") }
            let d = try? await f.client.download(fileID: "f1", exportMimeType: nil,
                                                 maxBytes: 1000, acknowledgeAbuse: false,
                                                 metadata: meta)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["download_media_request"] = req?.httpMethod == "GET"
                && req?.url?.path == "/drive/v3/files/f1"
                && q["alt"] == "media"
                && q["supportsAllDrives"] == "true"
                && q["acknowledgeAbuse"] == nil
                && req?.value(forHTTPHeaderField: "Range") == nil
                && req?.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-access"
            c["download_media_result"] = d?.data == Data("hello".utf8)
                && d?.mimeType == "text/plain" && d?.name == "note.txt" && d?.fileID == "f1"
                && d?.exported == false && d?.truncated == false && d?.totalSize == 5
        }

        // Byte cap larger files via a Range request.
        do {
            let meta: [String: Any] = ["id": "big", "name": "big.txt",
                                       "mimeType": "text/plain", "size": "5000"]
            let slice = Data(repeating: 0x61, count: 100)
            let f = GDFixture.drive { _, _ in GDFixture.bytes(slice, status: 206) }
            let d = try? await f.client.download(fileID: "big", exportMimeType: nil,
                                                 maxBytes: 100, acknowledgeAbuse: true,
                                                 metadata: meta)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["download_partial_range_request"] =
                req?.value(forHTTPHeaderField: "Range") == "bytes=0-99"
                && q["acknowledgeAbuse"] == "true"
                && q["alt"] == "media"
            c["download_partial_range_result"] = d?.truncated == true
                && d?.data.count == 100 && d?.totalSize == 5000
        }

        // Google Docs export to text/markdown by default, honoring maxBytes.
        do {
            let meta: [String: Any] = ["id": "doc1", "name": "Plan",
                                       "mimeType": "application/vnd.google-apps.document"]
            let f = GDFixture.drive { _, _ in GDFixture.text("# Plan\n") }
            let d = try? await f.client.download(fileID: "doc1", exportMimeType: nil,
                                                 maxBytes: 4, acknowledgeAbuse: false,
                                                 metadata: meta)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["download_doc_export_default"] = req?.url?.path == "/drive/v3/files/doc1/export"
                && q["mimeType"] == "text/markdown" && q["alt"] == nil
                && d?.exported == true && d?.mimeType == "text/markdown"
                && d?.data == Data("# Pl".utf8) && d?.truncated == true && d?.totalSize == 7
        }

        // Sheets default to CSV; an explicit export MIME type overrides.
        do {
            let meta: [String: Any] = ["id": "sheet1", "name": "Budget",
                                       "mimeType": "application/vnd.google-apps.spreadsheet"]
            let f = GDFixture.drive { _, _ in GDFixture.text("a,b\n") }
            _ = try? await f.client.download(fileID: "sheet1", exportMimeType: nil,
                                             maxBytes: nil, acknowledgeAbuse: false,
                                             metadata: meta)
            c["download_sheet_export_default_csv"] =
                f.transport.requests.first.map(GDReq.query)?["mimeType"] == "text/csv"

            let docMeta: [String: Any] = ["id": "doc1", "name": "Plan",
                                          "mimeType": "application/vnd.google-apps.document"]
            let f2 = GDFixture.drive { _, _ in GDFixture.bytes(Data("%PDF".utf8)) }
            let d2 = try? await f2.client.download(fileID: "doc1",
                                                   exportMimeType: "application/pdf",
                                                   maxBytes: nil, acknowledgeAbuse: false,
                                                   metadata: docMeta)
            c["download_export_mime_override"] =
                f2.transport.requests.first.map(GDReq.query)?["mimeType"] == "application/pdf"
                && d2?.mimeType == "application/pdf" && d2?.data == Data("%PDF".utf8)
        }

        // Slides and Drawings default formats, and unexportable Workspace types.
        do {
            let slides: [String: Any] = ["id": "s1", "name": "Deck",
                                         "mimeType": "application/vnd.google-apps.presentation"]
            let f = GDFixture.drive { _, _ in GDFixture.text("slide") }
            _ = try? await f.client.download(fileID: "s1", exportMimeType: nil, maxBytes: nil,
                                             acknowledgeAbuse: false, metadata: slides)
            c["download_slides_export_default_text"] =
                f.transport.requests.first.map(GDReq.query)?["mimeType"] == "text/plain"

            let drawing: [String: Any] = ["id": "dr1", "name": "Sketch",
                                          "mimeType": "application/vnd.google-apps.drawing"]
            let f2 = GDFixture.drive { _, _ in GDFixture.bytes(Data("%PDF".utf8)) }
            _ = try? await f2.client.download(fileID: "dr1", exportMimeType: nil, maxBytes: nil,
                                              acknowledgeAbuse: false, metadata: drawing)
            c["download_drawing_export_default_pdf"] =
                f2.transport.requests.first.map(GDReq.query)?["mimeType"] == "application/pdf"

            let form: [String: Any] = ["id": "fm1", "name": "Quiz",
                                       "mimeType": "application/vnd.google-apps.form",
                                       "webViewLink": "https://docs.google.com/forms/d/1"]
            let f3 = GDFixture.drive { _, _ in GDFixture.unexpected }
            var status: Int?
            var reason: String?
            do {
                _ = try await f3.client.download(fileID: "fm1", exportMimeType: nil, maxBytes: nil,
                                                 acknowledgeAbuse: false, metadata: form)
            } catch GoogleDriveError.api(let api) {
                status = api.status
                reason = api.reason
            } catch {}
            c["download_unexportable_form_errors"] = status == 400
                && reason == "fileNotExportable" && f3.transport.count == 0
        }

        // Files above the transfer cap are refused before any request.
        do {
            let meta: [String: Any] = ["id": "huge", "name": "huge.bin",
                                       "mimeType": "application/octet-stream",
                                       "size": "104857601"]
            let f = GDFixture.drive { _, _ in GDFixture.unexpected }
            var status: Int?
            do {
                _ = try await f.client.download(fileID: "huge", exportMimeType: nil, maxBytes: nil,
                                                acknowledgeAbuse: false, metadata: meta)
            } catch GoogleDriveError.api(let api) { status = api.status } catch {}
            c["download_above_transfer_cap_rejected"] = status == 413
                && f.transport.count == 0
        }

        // Metadata is fetched first when the caller does not already have it.
        do {
            let f = GDFixture.drive { request, index in
                if index == 0 {
                    return GDFixture.json(["id": "f9", "name": "fetched.txt",
                                           "mimeType": "text/plain", "size": "2"])
                }
                if GDReq.query(request)["alt"] == "media" { return GDFixture.text("ok") }
                return GDFixture.unexpected
            }
            let d = try? await f.client.download(fileID: "f9", exportMimeType: nil,
                                                 maxBytes: nil, acknowledgeAbuse: false,
                                                 metadata: nil)
            c["download_fetches_metadata_first"] = d?.data == Data("ok".utf8)
                && d?.name == "fetched.txt"
                && f.transport.count == 2
                && f.transport.requests.first?.url?.path == "/drive/v3/files/f9"
                && f.transport.requests.first.map(GDReq.query)?["alt"] == nil
        }
    }

    // MARK: update / copy / trash / delete

    private static func metadataMutationChecks(_ c: inout [String: Bool]) async {
        // Metadata + move.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "f1", "name": "renamed"]) }
            _ = try? await f.client.updateFile(id: "f1", metadata: ["name": "renamed"],
                                               data: nil, mediaMimeType: nil,
                                               addParent: "p2", removeParent: "p1")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["update_file_metadata_and_move"] = req?.httpMethod == "PATCH"
                && req?.url?.path == "/drive/v3/files/f1"
                && q["supportsAllDrives"] == "true"
                && q["addParents"] == "p2" && q["removeParents"] == "p1"
                && body["name"] as? String == "renamed"
                && req?.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8"
        }

        // Trash is a metadata PATCH.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "f1", "trashed": true]) }
            _ = try? await f.client.trashFile(id: "f1", trashed: true)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["trash_file_patch"] = req?.httpMethod == "PATCH"
                && req?.url?.path == "/drive/v3/files/f1"
                && (req.map(GDReq.jsonBody)?["trashed"] as? Bool) == true
                && q["addParents"] == nil && q["removeParents"] == nil
        }

        // Media update: multipart PATCH with routing parameters.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "f1", "name": "updated"]) }
            _ = try? await f.client.updateFile(id: "f1", metadata: ["name": "updated"],
                                               data: Data("new".utf8), mediaMimeType: "text/plain",
                                               addParent: "p2", removeParent: "p1")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let contentType = req?.value(forHTTPHeaderField: "Content-Type") ?? ""
            let text = String(decoding: req?.httpBody ?? Data(), as: UTF8.self)
            c["update_file_multipart"] = req?.httpMethod == "PATCH"
                && req?.url?.path == "/upload/drive/v3/files/f1"
                && q["uploadType"] == "multipart"
                && q["supportsAllDrives"] == "true"
                && q["addParents"] == "p2" && q["removeParents"] == "p1"
                && contentType.hasPrefix("multipart/related; boundary=cowcat_")
                && text.contains("\"name\":\"updated\"")
                && text.contains("Content-Type: text/plain\r\n\r\nnew")
        }

        // Copy.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "copy-1", "name": "Copy"]) }
            _ = try? await f.client.copyFile(id: "f1",
                                             metadata: ["name": "Copy", "parents": ["p1"]])
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["copy_file_request"] = req?.httpMethod == "POST"
                && req?.url?.path == "/drive/v3/files/f1/copy"
                && q["supportsAllDrives"] == "true"
                && body["name"] as? String == "Copy"
                && (body["parents"] as? [String]) == ["p1"]
        }

        // Delete.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            _ = try? await f.client.deleteFile(id: "f1")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["delete_file_request"] = req?.httpMethod == "DELETE"
                && req?.url?.path == "/drive/v3/files/f1"
                && q["supportsAllDrives"] == "true"
                && f.transport.count == 1
        }
    }

    // MARK: permissions / comments / replies / revisions / changes / drives

    private static func sharingAndActivityClientChecks(_ c: inout [String: Bool]) async {
        // Permissions CRUD.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["permissions": []]) }
            _ = try? await f.client.listPermissions(fileID: "f1", pageSize: 500, pageToken: "pt")
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["permissions_list_request"] =
                f.transport.requests.first?.url?.path == "/drive/v3/files/f1/permissions"
                && q["supportsAllDrives"] == "true"
                && q["pageSize"] == "100" && q["pageToken"] == "pt"
                && (q["fields"] ?? "").contains("permissions(id,type,role,emailAddress")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "perm-1"]) }
            _ = try? await f.client.createPermission(
                fileID: "f1",
                body: ["role": "reader", "type": "user", "emailAddress": "user@example.invalid"],
                sendNotificationEmail: false, emailMessage: "hello there",
                transferOwnership: true)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["permission_create_request"] = req?.httpMethod == "POST"
                && req?.url?.path == "/drive/v3/files/f1/permissions"
                && q["supportsAllDrives"] == "true"
                && q["sendNotificationEmail"] == "false"
                && q["emailMessage"] == "hello there"
                && q["transferOwnership"] == "true"
                && body["role"] as? String == "reader"
                && body["type"] as? String == "user"
                && body["emailAddress"] as? String == "user@example.invalid"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "perm-1", "role": "writer"]) }
            _ = try? await f.client.updatePermission(
                fileID: "f1", permissionID: "perm-1", body: ["role": "writer"],
                transferOwnership: true, removeExpiration: true)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["permission_update_request"] = req?.httpMethod == "PATCH"
                && req?.url?.path == "/drive/v3/files/f1/permissions/perm-1"
                && q["supportsAllDrives"] == "true"
                && q["transferOwnership"] == "true"
                && q["removeExpiration"] == "true"
                && body["role"] as? String == "writer"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            _ = try? await f.client.deletePermission(fileID: "f1", permissionID: "perm-1")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["permission_delete_request"] = req?.httpMethod == "DELETE"
                && req?.url?.path == "/drive/v3/files/f1/permissions/perm-1"
                && q["supportsAllDrives"] == "true"
        }

        // Comments and replies.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "c1"]) }
            _ = try? await f.client.createComment(fileID: "f1", content: "Looks good")
            let req = f.transport.requests.first
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["comment_create_request"] = req?.httpMethod == "POST"
                && req?.url?.path == "/drive/v3/files/f1/comments"
                && body["content"] as? String == "Looks good"
                && (req.map { GDReq.hasQueryItem($0, "fields") } ?? false)
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "c1", "resolved": true]) }
            _ = try? await f.client.updateComment(fileID: "f1", commentID: "c1",
                                                  content: nil, resolved: true)
            let req = f.transport.requests.first
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["comment_update_resolved_only"] = req?.httpMethod == "PATCH"
                && req?.url?.path == "/drive/v3/files/f1/comments/c1"
                && body["resolved"] as? Bool == true
                && body["content"] == nil
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["comments": []]) }
            _ = try? await f.client.listComments(
                fileID: "f1", pageSize: 25, pageToken: "pt",
                includeDeleted: true, startModifiedTime: "2026-01-01T00:00:00Z")
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["comments_list_params"] =
                f.transport.requests.first?.url?.path == "/drive/v3/files/f1/comments"
                && q["pageSize"] == "25" && q["pageToken"] == "pt"
                && q["includeDeleted"] == "true"
                && q["startModifiedTime"] == "2026-01-01T00:00:00Z"
                && (q["fields"] ?? "").contains("replies(id,content")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            _ = try? await f.client.deleteComment(fileID: "f1", commentID: "c1")
            c["comment_delete_request"] = f.transport.requests.first?.httpMethod == "DELETE"
                && f.transport.requests.first?.url?.path == "/drive/v3/files/f1/comments/c1"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "r1"]) }
            _ = try? await f.client.createReply(fileID: "f1", commentID: "c1",
                                                content: "Done", action: "resolve")
            let req = f.transport.requests.first
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["reply_create_request"] = req?.httpMethod == "POST"
                && req?.url?.path == "/drive/v3/files/f1/comments/c1/replies"
                && body["content"] as? String == "Done"
                && body["action"] as? String == "resolve"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["replies": []]) }
            _ = try? await f.client.listReplies(fileID: "f1", commentID: "c1", pageSize: 10,
                                                pageToken: nil, includeDeleted: true)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["replies_list_params"] =
                f.transport.requests.first?.url?.path == "/drive/v3/files/f1/comments/c1/replies"
                && q["pageSize"] == "10" && q["includeDeleted"] == "true"
        }

        // Revisions.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["revisions": []]) }
            _ = try? await f.client.listRevisions(fileID: "f1", pageSize: 5000, pageToken: "pt")
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["revisions_list_params"] =
                f.transport.requests.first?.url?.path == "/drive/v3/files/f1/revisions"
                && q["pageSize"] == "1000" && q["pageToken"] == "pt"
                && (q["fields"] ?? "").contains("revisions(id,mimeType")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "r1", "keepForever": true]) }
            _ = try? await f.client.getRevision(fileID: "f1", revisionID: "r1")
            c["revision_get_request"] =
                f.transport.requests.first?.url?.path == "/drive/v3/files/f1/revisions/r1"
            let f2 = GDFixture.drive { _, _ in
                GDFixture.json(["id": "r1", "keepForever": true])
            }
            _ = try? await f2.client.updateRevision(fileID: "f1", revisionID: "r1",
                                                    body: ["keepForever": true])
            let req = f2.transport.requests.first
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["revision_update_request"] = req?.httpMethod == "PATCH"
                && req?.url?.path == "/drive/v3/files/f1/revisions/r1"
                && body["keepForever"] as? Bool == true
        }

        // Changes.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["startPageToken": "tok-1"]) }
            _ = try? await f.client.startChangeToken(driveID: "sd1")
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["changes_start_token_request"] =
                f.transport.requests.first?.url?.path == "/drive/v3/changes/startPageToken"
                && q["supportsAllDrives"] == "true" && q["driveId"] == "sd1"
        }
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["changes": [], "newStartPageToken": "tok-2"])
            }
            _ = try? await f.client.listChanges(pageToken: "tok-1", pageSize: 10, driveID: "sd1",
                                                includeRemoved: true,
                                                includeItemsFromAllDrives: true)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["changes_list_request"] = f.transport.requests.first?.url?.path == "/drive/v3/changes"
                && q["pageToken"] == "tok-1"
                && q["supportsAllDrives"] == "true"
                && q["spaces"] == "drive"
                && q["pageSize"] == "10"
                && q["driveId"] == "sd1"
                && q["includeRemoved"] == "true"
                && q["includeItemsFromAllDrives"] == "true"
                && (q["fields"] ?? "").contains("newStartPageToken")

            let f2 = GDFixture.drive { _, _ in GDFixture.json(["changes": []]) }
            _ = try? await f2.client.listChanges(pageToken: "tok-1", pageSize: nil, driveID: nil,
                                                 includeRemoved: nil,
                                                 includeItemsFromAllDrives: nil)
            let q2 = f2.transport.requests.first.map(GDReq.query) ?? [:]
            c["changes_include_all_drives_default"] = q2["includeItemsFromAllDrives"] == "true"
                && q2["includeRemoved"] == nil && q2["pageSize"] == nil
        }

        // Shared drives.
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["drives": []]) }
            _ = try? await f.client.listDrives(query: "name contains 'Team'",
                                               pageSize: 500, pageToken: "pt")
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["drives_list_request"] = f.transport.requests.first?.url?.path == "/drive/v3/drives"
                && q["q"] == "name contains 'Team'"
                && q["pageSize"] == "100" && q["pageToken"] == "pt"
                && (q["fields"] ?? "").contains("drives(id,name")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "sd1", "name": "Team"]) }
            let drive = try? await f.client.getDrive(id: "sd1")
            c["drive_get_request"] = drive?["id"] as? String == "sd1"
                && f.transport.requests.first?.url?.path == "/drive/v3/drives/sd1"
        }
    }

    // MARK: Remaining Drive API methods (drives CRUD, empty trash, gets, deletes)

    private static func completeSurfaceClientChecks(_ c: inout [String: Bool]) async {
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            _ = try? await f.client.emptyTrash(driveID: nil)
            let q = f.transport.requests.first.map(GDReq.query) ?? [:]
            c["empty_trash_my_drive"] = f.transport.requests.first?.httpMethod == "DELETE"
                && f.transport.requests.first?.url?.path == "/drive/v3/files/trash"
                && q["driveId"] == nil
            let f2 = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            _ = try? await f2.client.emptyTrash(driveID: "sd1")
            c["empty_trash_shared_drive"] =
                f2.transport.requests.first.map(GDReq.query)?["driveId"] == "sd1"
                && f2.transport.requests.first?.url?.path == "/drive/v3/files/trash"
        }
        do {
            let f = GDFixture.drive { _, _ in
                GDFixture.json(["id": "sd-new", "name": "Team"])
            }
            let drive = try? await f.client.createDrive(name: "Team", requestID: "req-123")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["drive_create_request"] = drive?["id"] as? String == "sd-new"
                && req?.httpMethod == "POST"
                && req?.url?.path == "/drive/v3/drives"
                && q["requestId"] == "req-123"
                && (q["fields"] ?? "").contains("canAddChildren")
                && body["name"] as? String == "Team"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "sd1", "name": "Renamed"]) }
            _ = try? await f.client.updateDrive(id: "sd1", body: ["name": "Renamed"])
            let req = f.transport.requests.first
            let body = req.map(GDReq.jsonBody) ?? [:]
            c["drive_update_request"] = req?.httpMethod == "PATCH"
                && req?.url?.path == "/drive/v3/drives/sd1"
                && body["name"] as? String == "Renamed"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            _ = try? await f.client.deleteDrive(id: "sd1")
            c["drive_delete_request"] = f.transport.requests.first?.httpMethod == "DELETE"
                && f.transport.requests.first?.url?.path == "/drive/v3/drives/sd1"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "p1", "role": "reader"]) }
            let permission = try? await f.client.getPermission(fileID: "f1", permissionID: "p1")
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["permission_get_request"] = permission?["id"] as? String == "p1"
                && req?.httpMethod == "GET"
                && req?.url?.path == "/drive/v3/files/f1/permissions/p1"
                && q["supportsAllDrives"] == "true"
                && (q["fields"] ?? "").contains("emailAddress")
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.json(["id": "c1", "content": "Hi"]) }
            _ = try? await f.client.getComment(fileID: "f1", commentID: "c1", includeDeleted: true)
            let req = f.transport.requests.first
            let q = req.map(GDReq.query) ?? [:]
            c["comment_get_request"] = req?.httpMethod == "GET"
                && req?.url?.path == "/drive/v3/files/f1/comments/c1"
                && q["includeDeleted"] == "true"
                && (q["fields"] ?? "").contains("quotedFileContent")
        }
        do {
            let f = GDFixture.drive { _, index in
                switch index {
                case 0: return GDFixture.json(["id": "r1", "content": "Hi"])
                case 1: return GDFixture.json(["id": "r1", "content": "Edited"])
                default: return GDFixture.empty(status: 204)
                }
            }
            _ = try? await f.client.getReply(fileID: "f1", commentID: "c1", replyID: "r1",
                                             includeDeleted: true)
            _ = try? await f.client.updateReply(fileID: "f1", commentID: "c1", replyID: "r1",
                                                content: "Edited")
            _ = try? await f.client.deleteReply(fileID: "f1", commentID: "c1", replyID: "r1")
            let requests = f.transport.requests
            c["reply_get_update_delete_requests"] = requests.count == 3
                && requests[0].httpMethod == "GET"
                && requests[0].url?.path == "/drive/v3/files/f1/comments/c1/replies/r1"
                && GDReq.query(requests[0])["includeDeleted"] == "true"
                && requests[1].httpMethod == "PATCH"
                && requests[1].url?.path == "/drive/v3/files/f1/comments/c1/replies/r1"
                && (GDReq.jsonBody(requests[1])["content"] as? String) == "Edited"
                && requests[2].httpMethod == "DELETE"
                && requests[2].url?.path == "/drive/v3/files/f1/comments/c1/replies/r1"
        }
        do {
            let f = GDFixture.drive { _, _ in GDFixture.empty(status: 204) }
            _ = try? await f.client.deleteRevision(fileID: "f1", revisionID: "r1")
            c["revision_delete_request"] = f.transport.requests.first?.httpMethod == "DELETE"
                && f.transport.requests.first?.url?.path == "/drive/v3/files/f1/revisions/r1"
        }
    }

    // MARK: Pure static helpers

    private static func staticHelperChecks(_ c: inout [String: Bool]) {
        c["path_id_encodes_unsafe"] = GoogleDriveClient.pathID("safe-id_1") == "safe-id_1"
            && GoogleDriveClient.pathID("a/b c") == "a%2Fb%20c"
        c["workspace_document_detection"] =
            GoogleDriveClient.isGoogleWorkspaceDocument("application/vnd.google-apps.document")
            && GoogleDriveClient.isGoogleWorkspaceDocument("application/vnd.google-apps.spreadsheet")
            && !GoogleDriveClient.isGoogleWorkspaceDocument("application/vnd.google-apps.folder")
            && !GoogleDriveClient.isGoogleWorkspaceDocument("application/vnd.google-apps.shortcut")
            && !GoogleDriveClient.isGoogleWorkspaceDocument("text/plain")
        c["export_defaults"] =
            GoogleDriveClient.defaultExportMimeType(for: "application/vnd.google-apps.document") == "text/markdown"
            && GoogleDriveClient.defaultExportMimeType(for: "application/vnd.google-apps.spreadsheet") == "text/csv"
            && GoogleDriveClient.defaultExportMimeType(for: "application/vnd.google-apps.presentation") == "text/plain"
            && GoogleDriveClient.defaultExportMimeType(for: "application/vnd.google-apps.drawing") == "application/pdf"
            && GoogleDriveClient.defaultExportMimeType(for: "application/vnd.google-apps.form") == nil
        if let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable"),
           let withRange = HTTPURLResponse(url: url, statusCode: 308, httpVersion: "HTTP/1.1",
                                           headerFields: ["Range": "bytes=0-524287"]),
           let noRange = HTTPURLResponse(url: url, statusCode: 308, httpVersion: "HTTP/1.1",
                                         headerFields: [:]) {
            c["next_offset_from_range"] = GoogleDriveClient.nextOffset(from: withRange, fallback: 1) == 524288
            c["next_offset_fallback"] = GoogleDriveClient.nextOffset(from: noRange, fallback: 777) == 777
        } else {
            c["next_offset_from_range"] = false
            c["next_offset_fallback"] = false
        }
    }
}
