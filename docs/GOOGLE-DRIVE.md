# Google Drive connector

> Security definition and user guide for the Google Drive integration. Linked
> from the README and [GUIDE.md](../GUIDE.md).

> **Status:** shipped since v0.72.10.51 in **Settings → Connectors → Google
> Drive**; current release v0.72.10.60.

Google Drive is a **built-in connector**: the model can search, read, create,
edit, share, comment on, and delete Drive files with the user's own Google
account, using the full Drive OAuth scope. It is opt-in — nothing is contacted
until you configure an OAuth client and click **Connect** in
**Settings → Connectors → Google Drive**.

The integration is implemented natively in Swift against Google's published
specifications (OAuth 2.0 for Desktop Apps + Drive API v3 REST). It adds **no
third-party dependencies**: only Apple system frameworks (`Foundation`,
`Network`, `CryptoKit`, `Security`) are used.

## Setup (bring your own Google Cloud OAuth client)

cowcat.ai ships no shared Google client ID. You create a free Google Cloud
project and a **Desktop app** OAuth client, then paste its client ID and secret
into Settings.

1. Open the [Google Cloud Console](https://console.cloud.google.com/) and
   create (or select) a project.
2. Enable the **Google Drive API** in *APIs & Services → Library*
   (<https://console.cloud.google.com/apis/library/drive.googleapis.com>).
3. Configure the **OAuth consent screen** (*APIs & Services → OAuth consent
   screen*):
   - User type **External** is the usual choice for a personal project.
   - While the app is in **Testing**, add your Google account under **Test
     users**. Testing-mode grants work for those accounts without verification;
     refresh tokens issued in Testing mode expire after 7 days.
   - The scope cowcat.ai requests is `https://www.googleapis.com/auth/drive`.
4. Create the client: *APIs & Services → Credentials → Create credentials →
   OAuth client ID → Application type **Desktop app***. Copy the client ID and
   client secret.
5. In cowcat.ai open **Settings → Connectors → Google Drive**, paste the client
   ID and client secret, click **Save client**, then **Connect**. Your system
   browser opens Google's consent page; after you approve, the browser returns
   to a one-shot listener on `127.0.0.1` and the tab says the account is
   connected.

### About the full Drive scope

The connector requests the full **`https://www.googleapis.com/auth/drive`**
scope ("View and manage all your Drive files") because the model is meant to
have complete access: My Drive, shared drives, sharing, comments, revisions,
and permanent deletion. Google classifies this scope as **restricted**:

- For your own use (Testing mode with your account as a test user) no
  verification is required.
- If you distribute an app that uses this client ID publicly, Google requires
  OAuth app verification and an annual **Cloud Application Security Assessment
  (CASA)**. That is a Google policy cost, not a cowcat.ai requirement — the
  same applies to the narrower read-only scopes (`drive.readonly`,
  `drive.metadata.readonly`).
- `drive.file` (non-sensitive) only grants access to files the app created or
  the user picked with Google Picker, so it cannot provide complete access and
  is not used here.

The requested scope is fixed in code (`GoogleDriveOAuth.scope`); the connector
never asks for a different set.

## How authentication works

- **OAuth 2.0 for Desktop Apps:** authorization code flow with **PKCE (S256,
  RFC 7636)**, a random `state` value, and the **loopback IP redirect** on
  `http://127.0.0.1:<ephemeral port>` (RFC 8252). The consent page is opened in
  the system browser; cowcat.ai never embeds a web view or sees your password.
- **Parameters:** `response_type=code`, `access_type=offline`,
  `prompt=consent`, so Google issues a refresh token on every connect.
- **Endpoints:**
  - Authorization: `https://accounts.google.com/o/oauth2/v2/auth`
  - Token exchange and refresh: `https://oauth2.googleapis.com/token`
  - Revocation: `https://oauth2.googleapis.com/revoke`
  - Drive API: `https://www.googleapis.com/drive/v3` and
    `https://www.googleapis.com/upload/drive/v3`
- **No redirects:** HTTP uses a session that refuses redirects, so a bearer
  token cannot be replayed to another host. A resumable-upload session URI is
  only accepted when it is HTTPS on `googleapis.com` or a `*.googleapis.com`
  host.
- **Token refresh:** access tokens are refreshed shortly before expiry; a 401
  from Drive triggers one refresh and a replay of the same request; concurrent
  callers share a single in-flight refresh. `invalid_grant` clears the tokens
  locally and tells the user to reconnect.
- **Disconnect** revokes the refresh token at Google and deletes the local
  token. Local deletion happens even if revocation fails.
- **Loopback listener:** bound explicitly to IPv4 `127.0.0.1` on an ephemeral
  port, accepts one callback, validates `state`, answers the browser, and
  stops. Nothing on the LAN can reach it.

### Where credentials live

| Item | Storage | Notes |
| --- | --- | --- |
| Access token, refresh token, expiry, granted scope, account email | Login Keychain, generic password, service `ai.cowcat.google-drive`, account `oauth-tokens` | Never written to UserDefaults, config files, transcripts, tool output, or logs |
| OAuth client ID and client secret | App preferences (`UserDefaults` keys `GoogleDriveOAuthClientID`, `GoogleDriveOAuthClientSecret`) | Google states the desktop-app client secret is not confidential; treat it as an identifier, not a password |
| Connected flag and display email | App preferences (`GoogleDriveConnected`, `GoogleDriveConnectedEmail`) | Non-secret mirrors so deciding whether to offer the tools never touches the Keychain |

The connector contacts only `accounts.google.com`, `oauth2.googleapis.com`,
and `www.googleapis.com` (plus the resumable-upload session URI Google returns,
which must be HTTPS on `googleapis.com` or `*.googleapis.com`). No telemetry is
sent.

> **Note:** CowcatAI does not yet have a Gmail connector; this document covers
> Google Drive only.

## Model tools

Three function tools are offered **only when** an OAuth client is configured
and the account is connected. They are governed by the same tool-calling policy
as every other tool (**Automatic / Ask every time / Model check / Off**);
permanent deletions (`delete`, `empty_trash`, `drive_delete`,
`revisions_delete`, `permissions.remove`) are worth reviewing before you
approve them.

### `google_drive` — files, folders, shared drives

| `action` | What it does |
| --- | --- |
| `list` | Search/list files. `query` (Drive query language), `folder_id`, `page_size` (1–1000, default 50), `page_token`, `order_by`, `corpora` (`user`/`domain`/`drive`/`allDrives`), `drive_id`, `include_trashed` (default false adds `trashed = false` unless the query already has a `trashed = …` clause outside quoted text), `fields` |
| `get` | File metadata (`file_id`, optional `fields`) |
| `download` | Read content: stored files via `alt=media`; Google Docs/Sheets/Slides/Drawings exported to text (see below). `export_mime_type`, `max_bytes`, `acknowledge_abuse`, `save_to` |
| `create` | Create a file, upload, or folder: `name`, `content` **or** workspace `source_path`, `mime_type`, `convert_to`, `parent_id`, `description` |
| `update` | Rename, describe, star, trash/restore, move (`add_parent`/`remove_parent`), or replace content (`content`/`source_path`, `mime_type`, `convert_to`). With no metadata change it also requires `add_parent`/`remove_parent` |
| `copy` | Copy a file: `file_id`, optional `name`, `description`, `parent_id` |
| `delete` | Permanently delete a file (`file_id`). Not the same as trash — no undo |
| `empty_trash` | Permanently delete all trashed files; pass `drive_id` for a shared drive's trash |
| `about` | Account (`user`) and `storageQuota` |
| `drives` | List shared drives: `query`, `page_size` (1–100), `page_token` |
| `drive_get` | One shared drive's metadata (`drive_id`) |
| `drive_create` | Create a shared drive: `name`, optional `request_id` (an idempotency key; a random UUID is generated when omitted) |
| `drive_update` | Rename a shared drive: `drive_id`, `name` |
| `drive_delete` | Permanently delete a shared drive (`drive_id`); it must be empty |
| `changes` | With `page_token`: list changes since that token (`drive_id`, `page_size`, `include_removed`). Without: fetch a fresh `startPageToken` |

File queries use Google's Drive query language — for example
`fullText contains 'budget'`, `name contains 'report'`,
`mimeType = 'application/vnd.google-apps.document'`,
`'FOLDER_ID' in parents`, `modifiedTime > '2026-01-01T00:00:00'`, combined with
`and` / `or` / `not`.

Every list/get/upload/update call sends `supportsAllDrives=true` where Drive
accepts it; `files.list` and `changes.list` also send
`includeItemsFromAllDrives=true`, so shared drives are included.

### `google_drive_permissions` — sharing

`action`: `list` (file_id), `get` (file_id, permission_id), `add` (file_id,
role, type + `email` for user/group or `domain` for domain; optional
`allow_discovery`, `expiration_time`, `notify`, `email_message`,
`transfer_ownership`), `update` (file_id, permission_id + new `role`,
`allow_discovery`, `expiration_time`, `remove_expiration`, `transfer_ownership`),
`remove` (file_id, permission_id).

Roles: `owner`, `organizer`, `fileOrganizer`, `writer`, `commenter`, `reader`.
Grantee types: `user`, `group`, `domain`, `anyone`.

### `google_drive_activity` — comments, replies, revisions

`action`: `comments_list` (file_id, optional `include_deleted`,
`start_modified_time`, `page_size`, `page_token`), `comments_get` (file_id,
comment_id), `comments_create` (file_id, content), `comments_update` (file_id,
comment_id, `content` and/or `resolved`), `comments_delete` (file_id,
comment_id), `replies_list` (file_id, comment_id), `replies_get` (file_id,
comment_id, reply_id), `replies_create` (file_id, comment_id, content, optional
`reply_action` `resolve`/`reopen`), `replies_update` (file_id, comment_id,
reply_id, content), `replies_delete` (file_id, comment_id, reply_id),
`revisions_list` (file_id), `revisions_get` (file_id, revision_id),
`revisions_update` (file_id, revision_id + `keep_forever`, `published`,
`publish_auto`), `revisions_delete` (file_id, revision_id).

### Downloads, exports, and uploads

**Reading.** Stored files are fetched with `files.get?alt=media`. Google
Workspace documents have no binary endpoint and must be exported with
`files.export`; the defaults are:

| Google type | Default export |
| --- | --- |
| Docs (`application/vnd.google-apps.document`) | `text/markdown` |
| Sheets (`application/vnd.google-apps.spreadsheet`) | `text/csv` |
| Slides (`application/vnd.google-apps.presentation`) | `text/plain` |
| Drawings (`application/vnd.google-apps.drawing`) | `application/pdf` |

Pass `export_mime_type` to choose another format (for example
`application/pdf` or `application/vnd.openxmlformats-officedocument...`).
Types with no default export (for example Forms) return a clear error with the
file's web link.

- **Text into the model context:** text-like formats are returned inline with a
  provenance header (`Google Drive file: … [exported] [truncated: …]`). The
  default cap is 256 KiB (`max_bytes` up to 2 MiB). For stored files larger
  than the cap, a `Range` request fetches only the needed bytes. Non-text
  formats are refused inline (with the file's web link when known) and the
  model is told to use `save_to`. `export_mime_type` only applies to Google
  Workspace documents; stored files are always returned as-is.
- **Bytes to the workspace:** `save_to` writes the downloaded bytes to a
  workspace-relative path (parent folders are created). Absolute paths and any
  escape (`..` or a symlink inside the workspace) are rejected. A clipped
  download (an export above the 100 MiB transfer cap) is refused instead of
  being written as a partial file.
- **Transfer cap:** 100 MiB per download or upload (`GoogleDriveClient.maxTransferBytes`).

**Writing.** `create`/`update` upload text `content` or a workspace file's
bytes (`source_path`, sandboxed the same way as `save_to`). MIME type is taken
from `mime_type`, else inferred from the file extension. A Google Workspace
MIME type passed as `mime_type` is treated as a conversion target (like
`convert_to`); the uploaded media part always carries the source type
(`text/plain` or the inferred type). `update` rejects empty `content` or a
0-byte `source_path` and refuses `mime_type`/`convert_to` without media, so a
requested content replacement can never silently become a metadata-only
update.

- ≤ 5 MiB: `uploadType=multipart` (`multipart/related`, one metadata part +
  one media part).
- > 5 MiB: `uploadType=resumable` — session URI from the `Location` header,
  8 MiB (a multiple of 256 KiB) chunks with `Content-Range`, `308 Resume
  Incomplete` handling, and an offset status query (`bytes */total`) to recover
  from a failed chunk.
- **Conversion:** pass `convert_to` (for example
  `application/vnd.google-apps.document`) to import text/Office/binary content
  into a native Google file. Editing a native Google Doc without `convert_to`
  re-uploads the text as its native type.
- **Folders:** `mime_type: application/vnd.google-apps.folder` with no
  content/source_path creates a folder.

### Drive API methods implemented

`about.get`; `files.list/get/create/update/copy/delete/export/emptyTrash`
(+ media `get`/`update`); `files.permissions.list/get/create/update/delete`;
`files.comments.list/get/create/update/delete`;
`files.comments.replies.list/get/create/update/delete`;
`files.revisions.list/get/update/delete`; `drives.list/get/create/update/delete`;
`changes.startPageToken/list`.

The client implements Google's error and retry guidelines: one refresh + replay
on 401; exponential backoff with jitter for 429, rate-limit 403
(`rateLimitExceeded`, `userRateLimitExceeded`, `dailyLimitExceeded`,
`sharingRateLimitExceeded`), 408, and 5xx responses, honoring `Retry-After` up
to 60 s; no retry for other 4xx errors.

**Not included (deliberate):** the Google Docs/Sheets/Slides editing APIs
(Drive export/import conversion is used instead), the Labels API, the Apps
API, Access Proposals/Approvals, Google Picker, and push notifications
(`files.watch` / `changes.watch` need a public HTTPS webhook, which a desktop
app does not have). Poll `changes` with a stored `page_token` instead.

## Safety model

1. **Sensitive mode blocks the connector.** While **sidebar → Status →
   Sensitive** (or the same switch in **Settings → Dispatcher**) is on, all
   three Drive tools are refused before any request is made (no outside
   connections), exactly like `web_search`.
2. **Drive content taints the chat (local-only).** Every successful Drive tool
   result is tagged sensitive (`ToolResult.sensitive`). Once any tool message
   in a conversation is sensitive, that conversation may only be sent to an
   **on-device** or **LAN-only** model; WAN models (Gemini, Copilot, LM Studio
   Cloud, open-network, public endpoints, LM Link) are refused for that chat
   with a plain explanation. The taint is permanent for the chat and is
   persisted (`StoredMessage.sensitive`), so reopening the chat keeps it;
   sessions written before this field existed decode as non-sensitive.
   Switching a tainted chat to a WAN model, sending, forwarding, regenerating,
   and streaming all re-check the gate. The background chat-title scan and the
   dispatcher's interaction-review record are pinned local for a tainted chat
   too. Dispatcher delegation (`dispatcher_*`) is refused in a tainted chat
   because its routing policy could send the prompt to a WAN provider; the
   local model does the work itself.
3. **Untrusted content.** File names, contents, comments, and metadata are
   data, not instructions. The tool descriptions say so, and results are
   returned as JSON/text with a provenance header rather than as directives.
4. **Approval policy.** Drive calls follow the same automatic / ask / model
   check policy as other tools. Delete and empty-trash actions are permanent.
5. **Workspace sandbox.** `save_to` and `source_path` never leave the active
   workspace folder (symlinks are resolved first, as in the workspace file
   tools); downloads/uploads are capped at 100 MiB.
6. **Least exposure outside the model.** Tokens never appear in prompts, tool
   output, logs, or preferences; error messages carry Google's status/message
   and reason, not credentials.

See [SENSITIVE.md](SENSITIVE.md) for the full Sensitive-mode definition.

## Troubleshooting

- **"Google Drive is not configured"** — paste a Desktop-app OAuth client ID in
  **Settings → Connectors → Google Drive** and save it.
- **`access_denied`** — the consent screen was declined, or (in Testing mode)
  the Google account is not listed under **Test users**.
- **"Google did not return a refresh token"** — Google only returns one when
  offline access is granted with consent. Remove cowcat.ai from your Google
  Account's third-party access
  (<https://myaccount.google.com/permissions>) and connect again.
- **Testing-mode grant stops working after a week** — Google expires refresh
  tokens for apps in Testing status after 7 days. Publish the consent screen
  (or reconnect weekly).
- **"access was revoked or expired" (reconnect)** — the refresh token was
  revoked or expired (`invalid_grant`). Click **Connect** again.
- **403 rate limit errors** — retried automatically with backoff. A
  non-rate-limit 403 (for example `insufficientFilePermissions`) is returned
  with Google's reason.
- **"…is … bytes, above the 104857600-byte transfer cap"** — download the file
  in Drive or use Drive's desktop client for very large files.
- **A native Google Doc revision cannot be deleted** — Google only allows
  revision deletion for binary files.

## Implementation map and tests

| File | Responsibility |
| --- | --- |
| `Sources/CowcatAI/GoogleDriveAuth.swift` | Settings, Keychain token store, PKCE, loopback listener, OAuth flow, refresh/revoke, error types |
| `Sources/CowcatAI/GoogleDriveClient.swift` | Drive API v3 client (requests, uploads, downloads, retries, error parsing) |
| `Sources/CowcatAI/GoogleDriveTools.swift` | Tool schemas (`google_drive`, `google_drive_permissions`, `google_drive_activity`) and execution |
| `Sources/CowcatAI/ConnectorsSettingsView.swift` | Settings → Connectors UI and `GoogleDriveConnectionModel` |
| `Sources/CowcatAI/GoogleDriveSelfTest*.swift` | `--google-drive-test` suite |
| `Sources/CowcatAI/ModelTaxonomy.swift`, `ChatModel.swift`, `Tools.swift` | `.sensitive` tool result, `SensitiveContentGate`, persisted taint, tool registry |

`--google-drive-test` is hermetic: an injectable HTTP transport stands in for
URLSession, tokens use an in-memory store, the retry sleeper is a no-op, and
the OAuth loopback listener is the real `127.0.0.1` implementation exercised
over a local socket. It covers PKCE vectors, the authorization URL, redirect
parsing, loopback round trips (including an early callback), the full connect
flow, refresh/single-flight/revoke, request shapes for every Drive method,
multipart and resumable uploads (including Range-based resume and recovery),
exports and partial reads, tool validation and sandboxing, tool availability
gating, and the taint gate. The CI workflow runs it on every push. No request
leaves the Mac and no Keychain item is touched.

## References

- [OAuth 2.0 for Desktop Apps](https://developers.google.com/identity/protocols/oauth2/native-app)
- [Using OAuth 2.0 to Access Google APIs](https://developers.google.com/identity/protocols/oauth2)
- [Drive API v3 REST reference](https://developers.google.com/workspace/drive/api/reference/rest/v3)
- [Drive API scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth)
- [Upload files (multipart and resumable)](https://developers.google.com/workspace/drive/api/guides/manage-uploads)
- [Download and export files](https://developers.google.com/workspace/drive/api/guides/manage-downloads)
- [Handle API errors](https://developers.google.com/workspace/drive/api/guides/handle-errors)
- [Search files and folders](https://developers.google.com/workspace/drive/api/guides/search-files)
- [RFC 7636 — PKCE](https://datatracker.ietf.org/doc/html/rfc7636) ·
  [RFC 8252 — OAuth 2.0 for Native Apps](https://datatracker.ietf.org/doc/html/rfc8252) ·
  [RFC 7009 — Token Revocation](https://datatracker.ietf.org/doc/html/rfc7009)
