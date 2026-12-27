import Foundation

/// Result of a Drive content read (`files.get?alt=media` or `files.export`).
struct GoogleDriveDownload: Sendable {
    var data: Data
    var mimeType: String
    var name: String
    var fileID: String
    var exported: Bool
    var truncated: Bool
    var totalSize: Int?
}

/// Google Drive API v3 client.
///
/// Implements the REST surface the model uses, following the published
/// specifications:
///   - `https://www.googleapis.com/drive/v3` (metadata) and
///     `https://www.googleapis.com/upload/drive/v3` (media upload)
///   - My Drive + shared drives (`supportsAllDrives=true`,
///     `includeItemsFromAllDrives=true`, `corpora`/`driveId`)
///   - multipart/related uploads at or under 5 MiB and resumable uploads
///     above that (session URI, 256 KiB-aligned chunks, `Content-Range`,
///     308 Resume Incomplete, status query on retry)
///   - `files.export` for Google Workspace documents, `alt=media` for stored
///     files, partial `Range` reads when a byte cap applies
///   - expiry refresh on 401 once, and exponential backoff with jitter on
///     429 / rate-limit 403 / 5xx responses
struct GoogleDriveClient: Sendable {
    let auth: GoogleDriveAuth
    let transport: GoogleHTTPTransport
    let sleeper: @Sendable (TimeInterval) async -> Void
    let maxAttempts: Int

    static let apiBase = "https://www.googleapis.com/drive/v3"
    static let uploadBase = "https://www.googleapis.com/upload/drive/v3"
    /// Below/at 5 MiB: multipart upload. Above: resumable upload.
    static let multipartLimit = 5 * 1024 * 1024
    /// Multiple of 256 KiB (required for every non-final resumable chunk).
    static let resumableChunkSize = 8 * 1024 * 1024
    /// Largest single transfer the tool will pull into memory.
    static let maxTransferBytes = 100 * 1024 * 1024

    static let fileFields = "id,name,mimeType,description,size,createdTime,modifiedTime,parents,webViewLink,trashed,starred,shared,ownedByMe,driveId,fileExtension,md5Checksum,owners(emailAddress),lastModifyingUser(emailAddress),capabilities(canEdit,canComment,canShare,canDelete,canTrash,canDownload)"

    init(auth: GoogleDriveAuth = .shared,
         transport: @escaping GoogleHTTPTransport = GoogleHTTP.live,
         sleeper: @escaping @Sendable (TimeInterval) async -> Void = { await GoogleDriveAuth.sleep($0) },
         maxAttempts: Int = 5) {
        self.auth = auth
        self.transport = transport
        self.sleeper = sleeper
        self.maxAttempts = max(1, maxAttempts)
    }

    // MARK: - URL and query helpers

    /// Drive ids are URL-safe in practice; encode defensively so a hostile or
    /// unusual id can never alter the request path.
    static func pathID(_ id: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    /// Escape a value for the Drive search query language (single-quoted
    /// string literals: backslash then single quote are escaped).
    static func escapeQueryValue(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }

    /// True when a Drive query already contains a `trashed = …` clause
    /// outside quoted string literals. A name such as
    /// `name contains 'trashed'` must not count: the connector's default
    /// live-files filter still applies to it.
    static func queryConstrainsTrashed(_ query: String) -> Bool {
        var outside = ""
        var inQuote = false
        var escaped = false
        for character in query {
            if inQuote {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "'" {
                    inQuote = false
                }
                outside.append(" ")
            } else if character == "'" {
                inQuote = true
                outside.append(" ")
            } else {
                outside.append(character)
            }
        }
        return outside.range(of: #"(?i)(^|[^a-z0-9_])trashed\s*="#,
                             options: .regularExpression) != nil
    }

    /// Google Workspace documents (Docs, Sheets, Slides, Drawings, Scripts,
    /// Vids, …) have no binary content endpoint; they must be exported.
    static func isGoogleWorkspaceDocument(_ mimeType: String) -> Bool {
        guard mimeType.hasPrefix("application/vnd.google-apps.") else { return false }
        return mimeType != "application/vnd.google-apps.folder"
            && mimeType != "application/vnd.google-apps.shortcut"
    }

    /// Export format used when the caller does not name one. Plain-text-ish
    /// formats are chosen so the model can read the document directly.
    static func defaultExportMimeType(for mimeType: String) -> String? {
        switch mimeType {
        case "application/vnd.google-apps.document": return "text/markdown"
        case "application/vnd.google-apps.spreadsheet": return "text/csv"
        case "application/vnd.google-apps.presentation": return "text/plain"
        case "application/vnd.google-apps.drawing": return "application/pdf"
        case "application/vnd.google-apps.script": return "application/vnd.google-apps.script+json"
        default: return nil
        }
    }

    static func isRetryable(_ error: GoogleDriveAPIError) -> Bool {
        if error.status == 429 || error.status == 408 || (500...599).contains(error.status) {
            return true
        }
        if error.status == 403, let reason = error.reason?.lowercased(),
           ["ratelimitexceeded", "userratelimitexceeded", "dailylimitexceeded",
            "sharingratelimitexceeded"].contains(reason) {
            return true
        }
        return false
    }

    static func apiError(status: Int, data: Data) -> GoogleDriveAPIError {
        var message = ""
        var reason: String?
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let error = object["error"] as? [String: Any] {
            message = error["message"] as? String ?? ""
            if let details = error["errors"] as? [[String: Any]], let first = details.first {
                reason = first["reason"] as? String
                if message.isEmpty { message = first["message"] as? String ?? "" }
            }
            if reason == nil { reason = error["status"] as? String }
        } else if let text = String(data: data, encoding: .utf8), !text.isEmpty {
            message = String(text.prefix(300))
        }
        return GoogleDriveAPIError(status: status, message: message, reason: reason)
    }

    private func apiURL(_ path: String, _ query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(string: Self.apiBase + path)!
        components.queryItems = query.isEmpty ? nil : query
        return components.url!
    }

    private func uploadURL(_ path: String, _ query: [URLQueryItem]) -> URL {
        var components = URLComponents(string: Self.uploadBase + path)!
        components.queryItems = query.isEmpty ? nil : query
        return components.url!
    }

    private func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    private func decodeObject(_ data: Data) throws -> [String: Any] {
        if data.isEmpty { return [:] }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw GoogleDriveError.transport("Google Drive returned a non-JSON response")
        }
        return object
    }

    // MARK: - HTTP core

    private func send(method: String, url: URL, body: Data? = nil,
                      contentType: String? = nil, headers: [String: String] = [:],
                      authenticated: Bool = true,
                      allowRefresh: Bool = true) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 180)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("cowcat.ai/\(AppVersionInfo.version)", forHTTPHeaderField: "User-Agent")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = body
        if authenticated {
            let token = try await auth.validAccessToken()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            return try await execute(request)
        } catch let error as GoogleDriveAPIError
                where authenticated && allowRefresh && error.status == 401 {
            // Access tokens can be revoked or expire mid-flight; refresh once
            // and replay the same request (Google's recommended behavior).
            _ = try await auth.refreshAccessToken()
            let token = try await auth.validAccessToken()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return try await execute(request)
        }
    }

    private func execute(_ request: URLRequest,
                         acceptStatus: Set<Int> = []) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await transport(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt < maxAttempts {
                    try await backoff(attempt: attempt, retryAfter: nil)
                    continue
                }
                throw GoogleDriveError.transport(error.localizedDescription)
            }
            guard let http = response as? HTTPURLResponse else {
                throw GoogleDriveError.transport("no HTTP response from Google")
            }
            if (200..<300).contains(http.statusCode) || acceptStatus.contains(http.statusCode) {
                return (data, http)
            }
            let error = Self.apiError(status: http.statusCode, data: data)
            if attempt < maxAttempts, Self.isRetryable(error) {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                try await backoff(attempt: attempt, retryAfter: retryAfter)
                continue
            }
            throw error
        }
    }

    private func backoff(attempt: Int, retryAfter: Double?) async throws {
        let exponential = min(32.0, pow(2.0, Double(attempt - 1)))
        var delay = min(60.0, retryAfter ?? exponential)
        if retryAfter == nil {
            // Full jitter upward: never shorter than the exponential step, so
            // a burst of callers still spreads out.
            delay += Double.random(in: 0...(0.25 * exponential))
        }
        await sleeper(delay)
    }

    /// A request to a resumable session URI: `PUT`, no bearer header (the
    /// session URI is the capability), 308 accepted as "more chunks needed".
    private func sendSession(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue("cowcat.ai/\(AppVersionInfo.version)", forHTTPHeaderField: "User-Agent")
        }
        return try await execute(request, acceptStatus: [308])
    }

    // MARK: - About and shared drives

    func about() async throws -> [String: Any] {
        let query = [URLQueryItem(name: "fields",
            value: "user(displayName,emailAddress),storageQuota(limit,usage,usageInDrive,usageInDriveTrash)")]
        let (data, _) = try await send(method: "GET", url: apiURL("/about", query))
        return try decodeObject(data)
    }

    func listDrives(query: String?, pageSize: Int?, pageToken: String?) async throws -> [String: Any] {
        var items = [
            URLQueryItem(name: "fields",
                         value: "nextPageToken,drives(id,name,createdTime,hidden,capabilities(canAddChildren,canShare))"),
        ]
        if let query, !query.isEmpty { items.append(.init(name: "q", value: query)) }
        if let pageSize { items.append(.init(name: "pageSize", value: String(min(max(pageSize, 1), 100)))) }
        if let pageToken, !pageToken.isEmpty { items.append(.init(name: "pageToken", value: pageToken)) }
        let (data, _) = try await send(method: "GET", url: apiURL("/drives", items))
        return try decodeObject(data)
    }

    func getDrive(id: String) async throws -> [String: Any] {
        let (data, _) = try await send(method: "GET", url: apiURL("/drives/\(Self.pathID(id))"))
        return try decodeObject(data)
    }

    static let driveFields = "id,name,createdTime,hidden,capabilities(canAddChildren,canShare)"

    /// `drives.create`: `requestId` is required by Google (idempotency key).
    func createDrive(name: String, requestID: String) async throws -> [String: Any] {
        let items = [
            URLQueryItem(name: "requestId", value: requestID),
            URLQueryItem(name: "fields", value: Self.driveFields),
        ]
        let (data, _) = try await send(method: "POST", url: apiURL("/drives", items),
                                       body: try jsonData(["name": name]),
                                       contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    func updateDrive(id: String, body: [String: Any]) async throws -> [String: Any] {
        let items = [URLQueryItem(name: "fields", value: Self.driveFields)]
        let (data, _) = try await send(method: "PATCH",
                                       url: apiURL("/drives/\(Self.pathID(id))", items),
                                       body: try jsonData(body),
                                       contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    func deleteDrive(id: String) async throws {
        _ = try await send(method: "DELETE", url: apiURL("/drives/\(Self.pathID(id))"))
    }

    // MARK: - Files: metadata and search

    func listFiles(query: String?, folderID: String?, pageSize: Int?, pageToken: String?,
                   orderBy: String?, corpora: String?, driveID: String?,
                   includeTrashed: Bool, fields: String?) async throws -> [String: Any] {
        // Drive's files.list includes trashed files by default; the connector
        // defaults to live files unless the caller asks otherwise.
        var effective = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let folderID, !folderID.isEmpty {
            let clause = "'\(Self.escapeQueryValue(folderID))' in parents"
            effective = effective.isEmpty ? clause : "(\(effective)) and \(clause)"
        }
        if !includeTrashed, !Self.queryConstrainsTrashed(effective) {
            effective = effective.isEmpty ? "trashed = false" : "(\(effective)) and trashed = false"
        }
        let limit = min(max(pageSize ?? 50, 1), 1000)
        var items = [
            URLQueryItem(name: "pageSize", value: String(limit)),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
            URLQueryItem(name: "spaces", value: "drive"),
            URLQueryItem(name: "fields",
                         value: fields ?? "nextPageToken,incompleteSearch,files(\(Self.fileFields))"),
        ]
        if !effective.isEmpty { items.append(.init(name: "q", value: effective)) }
        if let pageToken, !pageToken.isEmpty { items.append(.init(name: "pageToken", value: pageToken)) }
        if let orderBy, !orderBy.isEmpty { items.append(.init(name: "orderBy", value: orderBy)) }
        if let corpora, !corpora.isEmpty { items.append(.init(name: "corpora", value: corpora)) }
        if let driveID, !driveID.isEmpty { items.append(.init(name: "driveId", value: driveID)) }
        let (data, _) = try await send(method: "GET", url: apiURL("/files", items))
        return try decodeObject(data)
    }

    func getFile(id: String, fields: String? = nil) async throws -> [String: Any] {
        let items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: fields ?? Self.fileFields),
        ]
        let (data, _) = try await send(method: "GET", url: apiURL("/files/\(Self.pathID(id))", items))
        return try decodeObject(data)
    }

    // MARK: - Files: content

    func download(fileID: String, exportMimeType: String?, maxBytes: Int?,
                  acknowledgeAbuse: Bool,
                  metadata: [String: Any]? = nil) async throws -> GoogleDriveDownload {
        let meta: [String: Any]
        if let metadata {
            meta = metadata
        } else {
            meta = try await getFile(id: fileID, fields: "id,name,mimeType,size,webViewLink")
        }
        let mime = meta["mimeType"] as? String ?? "application/octet-stream"
        let name = meta["name"] as? String ?? fileID
        let size = (meta["size"] as? String).flatMap(Int.init)
            ?? (meta["size"] as? NSNumber)?.intValue

        if Self.isGoogleWorkspaceDocument(mime) {
            let target = exportMimeType.flatMap { $0.isEmpty ? nil : $0 }
                ?? Self.defaultExportMimeType(for: mime)
            guard let target else {
                throw GoogleDriveError.api(GoogleDriveAPIError(
                    status: 400,
                    message: "\(mime) has no default export format; pass export_mime_type or open \(meta["webViewLink"] as? String ?? "the file") in Drive",
                    reason: "fileNotExportable"))
            }
            // files.export takes only mimeType; it has no supportsAllDrives
            // parameter and works for shared-drive items.
            let url = apiURL("/files/\(Self.pathID(fileID))/export",
                             [URLQueryItem(name: "mimeType", value: target)])
            let (data, _) = try await send(method: "GET", url: url)
            let cap = maxBytes.map { max(1, min($0, Self.maxTransferBytes)) }
            let clipped = cap.map { data.count > $0 } ?? false
            let bytes: Data
            if let cap, data.count > cap { bytes = Data(data.prefix(cap)) } else { bytes = data }
            return GoogleDriveDownload(data: bytes, mimeType: target, name: name,
                                       fileID: fileID, exported: true, truncated: clipped,
                                       totalSize: data.count)
        }

        // Stored file: alt=media. A byte cap becomes a Range read so large
        // files are not pulled over the network just to be truncated.
        if let size, size > Self.maxTransferBytes {
            throw GoogleDriveError.api(GoogleDriveAPIError(
                status: 413,
                message: "\"\(name)\" is \(size) bytes, above the \(Self.maxTransferBytes)-byte transfer cap",
                reason: "fileTooLarge"))
        }
        let cap = max(1, min(maxBytes ?? Self.maxTransferBytes, Self.maxTransferBytes))
        var items = [
            URLQueryItem(name: "alt", value: "media"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
        ]
        if acknowledgeAbuse { items.append(.init(name: "acknowledgeAbuse", value: "true")) }
        var headers: [String: String] = [:]
        if let size, size > cap { headers["Range"] = "bytes=0-\(cap - 1)" }
        let url = apiURL("/files/\(Self.pathID(fileID))", items)
        let (data, response) = try await send(method: "GET", url: url, headers: headers)
        let truncated = response.statusCode == 206 || (size ?? 0) > cap || data.count > cap
        let bytes = data.count > cap ? Data(data.prefix(cap)) : data
        return GoogleDriveDownload(data: bytes, mimeType: mime, name: name,
                                   fileID: fileID, exported: false, truncated: truncated,
                                   totalSize: size ?? data.count)
    }

    // MARK: - Files: create / update / copy / trash / delete

    func createFile(metadata: [String: Any], data: Data?, mediaMimeType: String) async throws -> [String: Any] {
        let fields = "id,name,mimeType,size,parents,webViewLink,createdTime,modifiedTime"
        if let data, !data.isEmpty {
            if data.count <= Self.multipartLimit {
                return try await multipartUpload(method: "POST", id: nil, metadata: metadata,
                                                 data: data, mediaMimeType: mediaMimeType,
                                                 fields: fields)
            }
            return try await resumableUpload(method: "POST", id: nil, metadata: metadata,
                                             data: data, mediaMimeType: mediaMimeType,
                                             fields: fields)
        }
        let items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: fields),
        ]
        let (body, _) = try await send(method: "POST", url: apiURL("/files", items),
                                       body: try jsonData(metadata),
                                       contentType: "application/json; charset=utf-8")
        return try decodeObject(body)
    }

    func updateFile(id: String, metadata: [String: Any], data: Data?,
                    mediaMimeType: String?, addParent: String? = nil,
                    removeParent: String? = nil) async throws -> [String: Any] {
        let fields = "id,name,mimeType,size,parents,webViewLink,trashed,starred,modifiedTime"
        var items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: fields),
        ]
        if let addParent, !addParent.isEmpty { items.append(.init(name: "addParents", value: addParent)) }
        if let removeParent, !removeParent.isEmpty { items.append(.init(name: "removeParents", value: removeParent)) }
        let routing = items.filter { $0.name == "addParents" || $0.name == "removeParents" }
        if let data, !data.isEmpty {
            if data.count <= Self.multipartLimit {
                return try await multipartUpload(method: "PATCH", id: id, metadata: metadata,
                                                 data: data,
                                                 mediaMimeType: mediaMimeType ?? "application/octet-stream",
                                                 fields: fields, extraQuery: routing)
            }
            return try await resumableUpload(method: "PATCH", id: id, metadata: metadata,
                                             data: data,
                                             mediaMimeType: mediaMimeType ?? "application/octet-stream",
                                             fields: fields, extraQuery: routing)
        }
        let (body, _) = try await send(method: "PATCH",
                                       url: apiURL("/files/\(Self.pathID(id))", items),
                                       body: try jsonData(metadata),
                                       contentType: "application/json; charset=utf-8")
        return try decodeObject(body)
    }

    func copyFile(id: String, metadata: [String: Any]) async throws -> [String: Any] {
        let items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields",
                         value: "id,name,mimeType,parents,webViewLink,createdTime,modifiedTime"),
        ]
        let (body, _) = try await send(method: "POST",
                                       url: apiURL("/files/\(Self.pathID(id))/copy", items),
                                       body: try jsonData(metadata),
                                       contentType: "application/json; charset=utf-8")
        return try decodeObject(body)
    }

    func trashFile(id: String, trashed: Bool) async throws -> [String: Any] {
        try await updateFile(id: id, metadata: ["trashed": trashed], data: nil, mediaMimeType: nil)
    }

    func deleteFile(id: String) async throws {
        let items = [URLQueryItem(name: "supportsAllDrives", value: "true")]
        _ = try await send(method: "DELETE", url: apiURL("/files/\(Self.pathID(id))", items))
    }

    /// `files.emptyTrash` permanently deletes trashed files. With a shared
    /// drive id it empties that drive's trash instead of the user's.
    func emptyTrash(driveID: String?) async throws {
        var items: [URLQueryItem] = []
        if let driveID, !driveID.isEmpty {
            items.append(URLQueryItem(name: "driveId", value: driveID))
        }
        _ = try await send(method: "DELETE", url: apiURL("/files/trash", items))
    }

    // MARK: - Uploads (multipart/related <= 5 MiB, resumable > 5 MiB)

    private func multipartUpload(method: String, id: String?, metadata: [String: Any],
                                 data: Data, mediaMimeType: String, fields: String,
                                 extraQuery: [URLQueryItem] = []) async throws -> [String: Any] {
        let boundary = "cowcat_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(try jsonData(metadata))
        body.append(Data("\r\n--\(boundary)\r\n".utf8))
        body.append(Data("Content-Type: \(mediaMimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--".utf8))

        var items = [
            URLQueryItem(name: "uploadType", value: "multipart"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: fields),
        ]
        items += extraQuery
        let path = id.map { "/files/\(Self.pathID($0))" } ?? "/files"
        let (responseBody, _) = try await send(
            method: method, url: uploadURL(path, items), body: body,
            contentType: "multipart/related; boundary=\(boundary)")
        return try decodeObject(responseBody)
    }

    private func resumableUpload(method: String, id: String?, metadata: [String: Any],
                                 data: Data, mediaMimeType: String, fields: String,
                                 extraQuery: [URLQueryItem] = []) async throws -> [String: Any] {
        var items = [
            URLQueryItem(name: "uploadType", value: "resumable"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields", value: fields),
        ]
        items += extraQuery
        let path = id.map { "/files/\(Self.pathID($0))" } ?? "/files"

        // 1. Start the session; the response carries the session URI in
        //    Location and has an empty body. `send` handles the bearer
        //    header and the one-shot refresh on 401.
        let (_, initResponse) = try await send(
            method: method, url: uploadURL(path, items), body: try jsonData(metadata),
            contentType: "application/json; charset=utf-8",
            headers: [
                "X-Upload-Content-Type": mediaMimeType,
                "X-Upload-Content-Length": String(data.count),
            ])
        guard let location = initResponse.value(forHTTPHeaderField: "Location"),
              let sessionURL = URL(string: location), let host = sessionURL.host,
              sessionURL.scheme?.lowercased() == "https",
              host == "googleapis.com" || host.hasSuffix(".googleapis.com") else {
            throw GoogleDriveError.transport("Google did not return a valid resumable upload session URL")
        }

        // 2. Upload 8 MiB chunks until the service returns the file resource.
        let total = data.count
        var offset = 0
        var failures = 0
        while offset < total {
            let end = min(offset + Self.resumableChunkSize, total)
            let chunk = data.subdata(in: offset..<end)
            var request = URLRequest(url: sessionURL)
            request.httpMethod = "PUT"
            request.timeoutInterval = 300
            request.setValue(String(chunk.count), forHTTPHeaderField: "Content-Length")
            request.setValue("bytes \(offset)-\(end - 1)/\(total)",
                             forHTTPHeaderField: "Content-Range")
            request.httpBody = chunk
            let (body, response): (Data, HTTPURLResponse)
            do {
                (body, response) = try await sendSession(request)
            } catch let error as GoogleDriveAPIError
                        where error.status == 429 || (500...599).contains(error.status) {
                // The chunk may or may not have landed. Ask the session how
                // many bytes it has, then continue from there.
                failures += 1
                if failures > maxAttempts { throw error }
                await sleeper(min(32, pow(2, Double(failures - 1))))
                let status = try await resumableStatus(sessionURL: sessionURL, total: total)
                if let final = status.final { return final }
                offset = status.offset
                continue
            }
            if response.statusCode == 308 {
                offset = Self.nextOffset(from: response, fallback: end)
                failures = 0
                continue
            }
            if (200..<300).contains(response.statusCode) {
                return try decodeObject(body)
            }
            throw Self.apiError(status: response.statusCode, data: body)
        }
        // All bytes were acknowledged with 308; query once for completion.
        let status = try await resumableStatus(sessionURL: sessionURL, total: total)
        if let final = status.final { return final }
        if status.offset < total {
            // The service accepted fewer bytes than we sent; upload the rest.
            let remainder = data.subdata(in: status.offset..<total)
            var request = URLRequest(url: sessionURL)
            request.httpMethod = "PUT"
            request.timeoutInterval = 300
            request.setValue(String(remainder.count), forHTTPHeaderField: "Content-Length")
            request.setValue("bytes \(status.offset)-\(total - 1)/\(total)",
                             forHTTPHeaderField: "Content-Range")
            request.httpBody = remainder
            let (body, response) = try await sendSession(request)
            if (200..<300).contains(response.statusCode) { return try decodeObject(body) }
            throw Self.apiError(status: response.statusCode, data: body)
        }
        throw GoogleDriveError.transport("resumable upload ended without a file resource")
    }

    /// `Range: bytes=0-1048575` -> next byte offset 1048576.
    static func nextOffset(from response: HTTPURLResponse, fallback: Int) -> Int {
        guard let range = response.value(forHTTPHeaderField: "Range"),
              let dash = range.lastIndex(of: "-"),
              let last = Int(range[range.index(after: dash)...]) else { return fallback }
        return last + 1
    }

    private func resumableStatus(sessionURL: URL, total: Int) async throws
        -> (offset: Int, final: [String: Any]?) {
        var request = URLRequest(url: sessionURL)
        request.httpMethod = "PUT"
        request.timeoutInterval = 120
        request.setValue("bytes */\(total)", forHTTPHeaderField: "Content-Range")
        let (data, response) = try await sendSession(request)
        if (200..<300).contains(response.statusCode) {
            return (total, try decodeObject(data))
        }
        if response.statusCode == 308 {
            return (Self.nextOffset(from: response, fallback: 0), nil)
        }
        if response.statusCode == 404 || response.statusCode == 410 {
            throw GoogleDriveError.transport("the resumable upload session expired")
        }
        throw Self.apiError(status: response.statusCode, data: data)
    }

    // MARK: - Permissions

    func listPermissions(fileID: String, pageSize: Int?, pageToken: String?) async throws -> [String: Any] {
        var items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields",
                         value: "nextPageToken,permissions(id,type,role,emailAddress,domain,displayName,deleted,allowFileDiscovery,expirationTime,permissionDetails(role,inherited))"),
        ]
        if let pageSize { items.append(.init(name: "pageSize", value: String(min(max(pageSize, 1), 100)))) }
        if let pageToken, !pageToken.isEmpty { items.append(.init(name: "pageToken", value: pageToken)) }
        let (data, _) = try await send(method: "GET",
                                       url: apiURL("/files/\(Self.pathID(fileID))/permissions", items))
        return try decodeObject(data)
    }

    func getPermission(fileID: String, permissionID: String) async throws -> [String: Any] {
        let items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields",
                         value: "id,type,role,emailAddress,domain,displayName,deleted,allowFileDiscovery,expirationTime,permissionDetails(role,inherited)"),
        ]
        let (data, _) = try await send(
            method: "GET",
            url: apiURL("/files/\(Self.pathID(fileID))/permissions/\(Self.pathID(permissionID))", items))
        return try decodeObject(data)
    }

    func createPermission(fileID: String, body: [String: Any], sendNotificationEmail: Bool?,
                          emailMessage: String?, transferOwnership: Bool?) async throws -> [String: Any] {
        var items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields",
                         value: "id,type,role,emailAddress,domain,allowFileDiscovery,expirationTime"),
        ]
        if let sendNotificationEmail {
            items.append(.init(name: "sendNotificationEmail", value: sendNotificationEmail ? "true" : "false"))
        }
        if let emailMessage, !emailMessage.isEmpty {
            items.append(.init(name: "emailMessage", value: emailMessage))
        }
        if transferOwnership == true {
            items.append(.init(name: "transferOwnership", value: "true"))
        }
        let (data, _) = try await send(
            method: "POST", url: apiURL("/files/\(Self.pathID(fileID))/permissions", items),
            body: try jsonData(body), contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    func updatePermission(fileID: String, permissionID: String, body: [String: Any],
                          transferOwnership: Bool?, removeExpiration: Bool?) async throws -> [String: Any] {
        var items = [
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "fields",
                         value: "id,type,role,emailAddress,domain,allowFileDiscovery,expirationTime"),
        ]
        if transferOwnership == true {
            items.append(.init(name: "transferOwnership", value: "true"))
        }
        if removeExpiration == true {
            items.append(.init(name: "removeExpiration", value: "true"))
        }
        let (data, _) = try await send(
            method: "PATCH",
            url: apiURL("/files/\(Self.pathID(fileID))/permissions/\(Self.pathID(permissionID))", items),
            body: try jsonData(body), contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    func deletePermission(fileID: String, permissionID: String) async throws {
        let items = [URLQueryItem(name: "supportsAllDrives", value: "true")]
        _ = try await send(method: "DELETE",
                           url: apiURL("/files/\(Self.pathID(fileID))/permissions/\(Self.pathID(permissionID))", items))
    }

    // MARK: - Comments and replies

    static let commentFields = "nextPageToken,comments(id,content,author(displayName,emailAddress),createdTime,modifiedTime,resolved,deleted,quotedFileContent(value),replies(id,content,author(displayName,emailAddress),createdTime,modifiedTime,action,deleted))"

    func listComments(fileID: String, pageSize: Int?, pageToken: String?,
                      includeDeleted: Bool?, startModifiedTime: String?) async throws -> [String: Any] {
        var items: [URLQueryItem] = [URLQueryItem(name: "fields", value: Self.commentFields)]
        if let pageSize { items.append(.init(name: "pageSize", value: String(min(max(pageSize, 1), 100)))) }
        if let pageToken, !pageToken.isEmpty { items.append(.init(name: "pageToken", value: pageToken)) }
        if includeDeleted == true { items.append(.init(name: "includeDeleted", value: "true")) }
        if let startModifiedTime, !startModifiedTime.isEmpty {
            items.append(.init(name: "startModifiedTime", value: startModifiedTime))
        }
        let (data, _) = try await send(method: "GET",
                                       url: apiURL("/files/\(Self.pathID(fileID))/comments", items))
        return try decodeObject(data)
    }

    /// `comments.get`: the fields parameter is required by Google.
    func getComment(fileID: String, commentID: String,
                    includeDeleted: Bool?) async throws -> [String: Any] {
        var items = [URLQueryItem(name: "fields",
                                  value: "id,content,author(displayName,emailAddress),createdTime,modifiedTime,resolved,deleted,quotedFileContent(value),replies(id,content,author(displayName,emailAddress),createdTime,modifiedTime,action,deleted)")]
        if includeDeleted == true { items.append(.init(name: "includeDeleted", value: "true")) }
        let (data, _) = try await send(
            method: "GET",
            url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))", items))
        return try decodeObject(data)
    }

    func createComment(fileID: String, content: String) async throws -> [String: Any] {
        let items = [URLQueryItem(name: "fields",
                                  value: "id,content,author(displayName,emailAddress),createdTime,modifiedTime,resolved")]
        let (data, _) = try await send(
            method: "POST", url: apiURL("/files/\(Self.pathID(fileID))/comments", items),
            body: try jsonData(["content": content]),
            contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    func updateComment(fileID: String, commentID: String, content: String?,
                       resolved: Bool?) async throws -> [String: Any] {
        var body: [String: Any] = [:]
        if let content { body["content"] = content }
        if let resolved { body["resolved"] = resolved }
        let items = [URLQueryItem(name: "fields",
                                  value: "id,content,author(displayName,emailAddress),createdTime,modifiedTime,resolved")]
        let (data, _) = try await send(
            method: "PATCH",
            url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))", items),
            body: try jsonData(body), contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    func deleteComment(fileID: String, commentID: String) async throws {
        _ = try await send(method: "DELETE",
                           url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))"))
    }

    func listReplies(fileID: String, commentID: String, pageSize: Int?, pageToken: String?,
                     includeDeleted: Bool?) async throws -> [String: Any] {
        var items = [URLQueryItem(name: "fields",
            value: "nextPageToken,replies(id,content,author(displayName,emailAddress),createdTime,modifiedTime,action,deleted)")]
        if let pageSize { items.append(.init(name: "pageSize", value: String(min(max(pageSize, 1), 100)))) }
        if let pageToken, !pageToken.isEmpty { items.append(.init(name: "pageToken", value: pageToken)) }
        if includeDeleted == true { items.append(.init(name: "includeDeleted", value: "true")) }
        let (data, _) = try await send(
            method: "GET",
            url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))/replies", items))
        return try decodeObject(data)
    }

    static let replyFields = "id,content,author(displayName,emailAddress),createdTime,modifiedTime,action,deleted"

    func getReply(fileID: String, commentID: String, replyID: String,
                  includeDeleted: Bool?) async throws -> [String: Any] {
        var items = [URLQueryItem(name: "fields", value: Self.replyFields)]
        if includeDeleted == true { items.append(.init(name: "includeDeleted", value: "true")) }
        let (data, _) = try await send(
            method: "GET",
            url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))/replies/\(Self.pathID(replyID))", items))
        return try decodeObject(data)
    }

    func updateReply(fileID: String, commentID: String, replyID: String,
                     content: String) async throws -> [String: Any] {
        let items = [URLQueryItem(name: "fields", value: Self.replyFields)]
        let (data, _) = try await send(
            method: "PATCH",
            url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))/replies/\(Self.pathID(replyID))", items),
            body: try jsonData(["content": content]),
            contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    func deleteReply(fileID: String, commentID: String, replyID: String) async throws {
        _ = try await send(
            method: "DELETE",
            url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))/replies/\(Self.pathID(replyID))"))
    }

    func createReply(fileID: String, commentID: String, content: String,
                     action: String?) async throws -> [String: Any] {
        var body: [String: Any] = ["content": content]
        if let action, !action.isEmpty { body["action"] = action }
        let items = [URLQueryItem(name: "fields",
                                  value: "id,content,author(displayName,emailAddress),createdTime,action")]
        let (data, _) = try await send(
            method: "POST",
            url: apiURL("/files/\(Self.pathID(fileID))/comments/\(Self.pathID(commentID))/replies", items),
            body: try jsonData(body), contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    // MARK: - Revisions

    static let revisionFields = "id,mimeType,modifiedTime,keepForever,published,size,lastModifyingUser(displayName,emailAddress)"

    func listRevisions(fileID: String, pageSize: Int?, pageToken: String?) async throws -> [String: Any] {
        var items = [URLQueryItem(name: "fields",
                                  value: "nextPageToken,revisions(\(Self.revisionFields))")]
        if let pageSize { items.append(.init(name: "pageSize", value: String(min(max(pageSize, 1), 1000)))) }
        if let pageToken, !pageToken.isEmpty { items.append(.init(name: "pageToken", value: pageToken)) }
        let (data, _) = try await send(method: "GET",
                                       url: apiURL("/files/\(Self.pathID(fileID))/revisions", items))
        return try decodeObject(data)
    }

    func getRevision(fileID: String, revisionID: String) async throws -> [String: Any] {
        let items = [URLQueryItem(name: "fields", value: Self.revisionFields)]
        let (data, _) = try await send(
            method: "GET",
            url: apiURL("/files/\(Self.pathID(fileID))/revisions/\(Self.pathID(revisionID))", items))
        return try decodeObject(data)
    }

    func deleteRevision(fileID: String, revisionID: String) async throws {
        _ = try await send(
            method: "DELETE",
            url: apiURL("/files/\(Self.pathID(fileID))/revisions/\(Self.pathID(revisionID))"))
    }

    func updateRevision(fileID: String, revisionID: String, body: [String: Any]) async throws -> [String: Any] {
        let items = [URLQueryItem(name: "fields", value: Self.revisionFields)]
        let (data, _) = try await send(
            method: "PATCH",
            url: apiURL("/files/\(Self.pathID(fileID))/revisions/\(Self.pathID(revisionID))", items),
            body: try jsonData(body), contentType: "application/json; charset=utf-8")
        return try decodeObject(data)
    }

    // MARK: - Changes

    func startChangeToken(driveID: String?) async throws -> [String: Any] {
        var items = [URLQueryItem(name: "supportsAllDrives", value: "true")]
        if let driveID, !driveID.isEmpty { items.append(.init(name: "driveId", value: driveID)) }
        let (data, _) = try await send(method: "GET",
                                       url: apiURL("/changes/startPageToken", items))
        return try decodeObject(data)
    }

    func listChanges(pageToken: String, pageSize: Int?, driveID: String?,
                     includeRemoved: Bool?, includeItemsFromAllDrives: Bool?) async throws -> [String: Any] {
        var items = [
            URLQueryItem(name: "pageToken", value: pageToken),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "spaces", value: "drive"),
            URLQueryItem(name: "fields",
                         value: "nextPageToken,newStartPageToken,changes(changeType,time,fileId,removed,file(id,name,mimeType,trashed,modifiedTime,parents,webViewLink))"),
        ]
        if let pageSize { items.append(.init(name: "pageSize", value: String(min(max(pageSize, 1), 1000)))) }
        if let driveID, !driveID.isEmpty { items.append(.init(name: "driveId", value: driveID)) }
        if includeRemoved == true { items.append(.init(name: "includeRemoved", value: "true")) }
        if includeItemsFromAllDrives != false {
            items.append(.init(name: "includeItemsFromAllDrives", value: "true"))
        }
        let (data, _) = try await send(method: "GET", url: apiURL("/changes", items))
        return try decodeObject(data)
    }
}
