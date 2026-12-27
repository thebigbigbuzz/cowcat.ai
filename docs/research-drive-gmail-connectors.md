# Research: adding Google Drive and Gmail connectors to cowcat.ai

Date 2026-12-18 · Status: research + recommendation (nothing built yet)

> **Update 2026-12-27:** the Google Drive connector shipped as a native Swift
> integration (OAuth 2.0 for Desktop Apps + Drive API v3 REST, full `drive`
> scope, three model tools, Sensitive-mode block, local-only content taint)
> rather than the Python dispatcher bridge recommended below. See
> [GOOGLE-DRIVE.md](GOOGLE-DRIVE.md). Gmail remains unbuilt.

## What cowcat.ai already has

- **A broker path for tools.** `DispatcherTools` exposes tools the model can call
  (web_search, dispatch/queue verbs) and every call is governed by `ToolPolicy`
  (automatic | ask | deny) and reviewed by `ToolReviewer`. A connector is
  therefore a *new set of tools*, not a new transport.
- **A connector status surface.** `ConnectorStatusStore` asks
  `router.py connector-status` for availability; the status strip now shows the
  four *model* classes, so service connectors belong in Settings, not the strip.
- **A privacy gate with teeth.** The dispatcher enforces privacy domains
  (`this-device` / `trusted-LAN` / `wan-allowed`) and hard bounds. This matters
  more for mail and files than for anything else in the app.
- **No OAuth, no HTTP client for third-party services.** The only hosted
  credential today is the Gemini key (server-side, dispatcher-owned).

## What Google actually requires (checked against the 2026 docs)

| Need | Scope | Class | Verification |
| --- | --- | --- | --- |
| Open/share one Drive file with the app | `drive.file` + Google Picker | **non-sensitive** | none |
| Search/read the whole Drive | `drive.readonly`, `drive.metadata.readonly` | **restricted** | verification **+ CASA** |
| Send mail the user approved | `gmail.send` | **sensitive** | verification |
| Read/search mail | `gmail.readonly`, `gmail.metadata` | **restricted** | verification **+ CASA** |
| Draft mail | `gmail.compose` | **restricted** | verification **+ CASA** |

- Desktop OAuth is well supported: **PKCE + loopback redirect**
  (`http://127.0.0.1:<port>`), no custom scheme needed.
- **Restricted scopes require an annual Cloud Application Security Assessment
  (CASA)**; the docs also allow a periodic third-party letter of assessment.
  This is the real cost line for Gmail read access — external, recurring, and
  quoted per vendor.
- **Quotas matter for a distributed app.** Per user/project: Gmail 6,000
  quota units/min, Drive 325,000/min; per project: 1.2M/min (Gmail), 1M/min
  (Drive). From May 2026 Workspace APIs also carry a **Standard Tier of 5,000
  requests/day/project** unless the project is in the Scaled Tier — a shared
  client ID means every user spends from that one project's daily budget.
- **Use case is allowed:** the Gmail policy explicitly lists "applications that
  enhance the email experience … generative AI summaries" as an approved use
  case, so cowcat.ai is not in prohibited territory — it just has to clear
  verification.

## Three architectures

**A. Dispatcher tool bridge (recommended).** A small Python connector inside
`Dispatcher/` owns the OAuth flow, token storage and API calls; the model reaches
it through the existing broker, exactly like `web_search`.
- OAuth in Python: PKCE, loopback listener, `ASWebAuthenticationSession` opens
  the consent page (or `open(1)` + localhost listener).
- Tokens in the login Keychain (`security add-generic-password`), never in
  `config.json`, so a config backup can't leak mail access.
- Works in every workspace kind, including SSH/remote, because the tool call is
  local. No new Swift networking or error surface.
- One implementation serves cowcat.ai and Bionic (the same skill).

**B. Native Swift connectors.** `ASWebAuthenticationSession` + `URLSession` +
Keychain, UI in Settings. Nicer system integration, but duplicates tool
plumbing, needs its own approval path, and the privacy gate would have to be
reimplemented app-side.

**C. MCP server.** Add an MCP client to cowcat.ai and run a Google MCP server.
Attractive long term (Google ships Workspace MCP servers), but cowcat.ai has no MCP
client today and the trust model for a third-party local server is another
surface to audit.

## Recommendation

**A, phased, with bring-your-own OAuth client as the default.**

1. **Phase 1 — no verification required (days).**
   - Drive: `drive.file` + Picker. "Open a file from Drive into this chat" and
     "export this chat to Drive". Non-sensitive scope, no review.
   - Gmail: `gmail.send` only. Composing happens locally; the message body is
     shown for approval before anything leaves the machine. Sensitive scope →
     verification, no CASA.
2. **Phase 2 — restricted scopes (weeks + external cost).**
   - `gmail.readonly` for search/read, `drive.readonly` for whole-Drive search.
   - Requires restricted-scope verification and an annual CASA. Do it only when
     Phase 1 usage proves the demand.
3. **Client ID: bring your own by default.** Settings → Connectors takes an
   OAuth client ID + secret, the same way it takes API keys. Each user's Cloud
   project then carries their own quota and their own unverified-app warning
   (add themselves as a test user), and cowcat.ai never becomes a shared project
   with 5,000 requests/day for everyone. Ship one client ID only if the app is
   ever distributed publicly with supported connectors.

## Non-negotiable: mail and files are sensitive

Per the standing priority-1 rule, **Drive and Gmail content may never reach a
WAN-hosted model.** That needs a mechanism, not a promise:

- Tag tool results with `sensitive: true` (Drive reads, mail reads, attachments).
- At send time, if the prompt contains a sensitive block, **force the privacy
  domain to `this-device`/`trusted-LAN`** and refuse hosted models with a plain
  reason; show "local only" in the pane bar.
- Ship the taint check before the tools exist, so no build can ship a connector
  that leaks.

## Tool surface (proposed)

| Tool | Phase | Policy default | Notes |
| --- | --- | --- | --- |
| `drive.pick` | 1 | ask | opens the Picker; returns one file |
| `drive.read` | 1 | automatic | only files already granted |
| `drive.export` | 1 | ask | writes to a user-chosen folder/Drive |
| `mail.draft` | 1 | automatic | local only; nothing sent |
| `mail.send` | 1 | ask (**always**) | shows recipient, subject, body |
| `mail.search` | 2 | ask | restricted scope |
| `mail.read` | 2 | automatic | restricted scope |

## Risks

- **Verification/CASA is the schedule risk**, and it applies to the *publisher*,
  not the code. Phase 1 exists to avoid it.
- **One shared client ID is a quota and security single point.** BYO client
  removes both.
- **Prompt injection through mail.** A message body is attacker-controlled text
  arriving in the model's context; mail tools must never run on the strength of
  content found in a message (only on the user's request).
- **Attachment handling** is where data volume and malware risk live; Phase 2
  should cap type/size and never auto-extract archives.
- **Token revocation and scope drift**: show granted scopes in Settings, and
  re-consent on 401 rather than silently retrying.

## Answer to "how much work"

- Phase 1 (Drive picker/export + Gmail send, dispatcher bridge, Keychain tokens,
  approval UI, taint gate): roughly a focused week, no external approvals.
- Phase 2 (Gmail read/search, Drive-wide search): code is smaller than Phase 1;
  the wait is verification + CASA, with recurring cost.
