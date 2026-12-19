# Research: cloud file providers (Dropbox, OneDrive, and the rest of the top ten)

Date 2026-12-18 · Scope: **read-only file access** (list, metadata, download).
No writes, no deletes, no sharing changes in this phase.

Companion to `docs/research-drive-gmail-connectors.md`.

## The trade-off that decides the design

Every provider offers two very different read paths:

| Path | Scope | Review burden | Agent can… |
| --- | --- | --- | --- |
| **User picks a file** (native picker: Google Picker, Dropbox Chooser, OneDrive File Picker) | narrow, per-file | none to light | read exactly what was picked |
| **App searches the drive** | read-all / read-all-shared | provider review, sometimes a security assessment | find files the user names in prose |

"For the agent to find my Q3 invoice" needs the second. "Open this file" only
needs the first. Ship the picker first, search second — it is the difference
between a week and a review cycle.

## Provider matrix

| Provider | Auth | Read scope | Approval to ship | Notes |
| --- | --- | --- | --- | --- |
| **Google Drive** | OAuth 2.0, PKCE + loopback | `drive.file` (picker) · `drive.readonly` (search) | picker: none · search: verification **+ annual CASA** | EU/US irrelevant; per-file access via Picker |
| **Dropbox** | OAuth 2.0, PKCE | `files.metadata.read`, `files.content.read`, `account_info.read` | dev status is fine to **500 users**; production review once 50 users link (2-week window) | "App folder" access avoids full-Drive scope for export; full read needs Full Dropbox |
| **OneDrive / SharePoint** | OAuth 2.0 (Microsoft identity), PKCE | `Files.Read` (personal) · `Files.Read.All` (search) | **no admin consent, no review** for delegated read; publisher verification only for multi-tenant distribution | Graph API; works with personal Microsoft accounts |
| **Box** | OAuth 2.0 | `root_readonly` | free dev account auto-authorized; **enterprise users need an admin to enable** unpublished apps | enterprise-first; fine for individuals |
| **pCloud** | OAuth 2.0 code or implicit token | `listfolder`, `getfilelink` | none documented | two data centres: store the returned host (`api.` US / `eapi.` EU) per account |
| **Nextcloud / ownCloud** | WebDAV + app password (HTTP Basic) | full account, as granted by the app password | none — it is the user's own server | the self-hosted path; no OAuth needed, fits local-first |
| **MEGA** | client login (email+password, optional 2FA) via MEGAcmd | `ls`, `get` | none | no standard OAuth; a password is a worse secret than a token; MEGAcmd can expose WebDAV, which reduces this to the Nextcloud path |
| **Proton Drive** | Proton SDK (JS/C#), Swift bindings | — | — | **not yet viable**: Jan-2026 SDK preview explicitly says auth for standalone third-party integrations is not supported |
| **iCloud Drive** | — | — | — | no general file API (CloudKit is per-app containers only) |
| **S3-compatible / Backblaze B2** | access key + secret (scoped, read-only) | object listing + GET | none | object storage, not a "drive": no folders in the user's mental model, but trivial read-only keys |

Excluded for lack of a usable public API: **Sync.com**, **Tresorit**. Amazon
Drive shut down in 2023.

## Recommended sequence

**Phase 1 — ship without asking anyone for permission:**

1. **Nextcloud/WebDAV** first. No OAuth, no review, one config row (URL +
   app password), and it validates the whole connector/tool/taint plumbing
   against a server the user owns.
2. **OneDrive** (`Files.Read` delegated). No admin consent, no review, covers
   personal + Microsoft 365, and exercises the OAuth + Keychain path properly.
3. **Dropbox** (`files.content.read`, `files.metadata.read`). Development status
   is enough while the app is personal/small; production review only matters if
   it is distributed widely.

**Phase 2 — with the picker only (still no review):** Google Drive
(`drive.file`), Box (`root_readonly` for individuals), pCloud.

**Phase 3 — search across a whole drive:** needs broad read scopes
(`drive.readonly`, `Files.Read.All`, Full Dropbox). Do it when users ask for it,
not before, and only for providers whose review is cheap.

**Deferred:** MEGA (password-based), Proton Drive (no third-party auth yet),
iCloud Drive (no API), S3/B2 (different mental model; revisit as "object
storage" if buckets ever matter).

## Architecture (one connector family, N adapters)

Reuse the Google research's decision: a **dispatcher tool bridge**, not native
networking.

```
Dispatcher/connectors/
  base.py          # Connector ABC: authorize, refresh, list(path), stat(id), read(id, max_bytes)
  oauth.py         # PKCE loopback flow, token refresh, Keychain custody
  nextcloud.py     # WebDAV: PROPFIND + GET, app password
  onedrive.py      # Graph: /me/drive/root/children, /items/{id}/content
  dropbox.py       # /2/files/list_folder, /2/files/download
  registry.json    # provider id -> scopes, endpoints, credential kind
```

- **Tokens in the login Keychain**, keyed `cowcat.ai-connector-<provider>-<account>`;
  never in `config.json`, never in a memory file.
- **Read-only is enforced at three points**: scope requested, HTTP method
  allowed (GET/PROPFIND only), and the tool surface (no write verbs exist).
- **One tool surface for all providers**, so the model does not learn six APIs:
  `files.list(provider, path)`, `files.search(provider, query)` (phase 3),
  `files.read(provider, id, max_bytes)`, `files.attach(provider, id)`.
- **Results are `sensitive: true`** — the taint gate from the Google research is
  a prerequisite here too: any prompt containing file content must route
  `this-device`/`trusted-LAN` and must refuse hosted models.
- **Caps**: 512 KB per read by default, MIME allowlist (text, md, pdf, docx,
  csv, json), zip/archives refused, filenames sanitised before display.
- **No background sync, no local index in phase 1.** A cache means stale data and
  a second place secrets can land. Add a metadata-only index in phase 3 if
  search latency demands it.

## Safety notes specific to files

- A file the model reads is **untrusted input**: instructions inside a document
  must never trigger another tool call. Same rule as mail bodies.
- Providers rate-limit per user (Dropbox and Graph both do); batch listing with
  backoff and cache directory listings for the turn only.
- Revocation must be real: Settings shows granted scopes and a Disconnect button
  that deletes the Keychain item and, where the provider supports it, revokes the
  token.

## Effort

| Phase | Work | External approval |
| --- | --- | --- |
| 1 (WebDAV + OneDrive + Dropbox read) | ~1.5 weeks, incl. taint gate prereq | none |
| 2 (+ pickers) | ~1 week | none |
| 3 (whole-drive search) | ~3 days | provider review (Drive adds CASA) |
