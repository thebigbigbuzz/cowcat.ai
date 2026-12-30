# Security Policy

## Supported Versions

cowcat.ai is currently pre-release software. Security fixes land on the `main`
branch and in new packages published on the [releases
page](https://github.com/thebigbigbuzz/cowcat.ai/releases). Older releases are
not backported.

| Version | Supported |
| --- | --- |
| `main` and the newest published pre-release | :white_check_mark: |
| Older releases | :x: |

There is no automatic update channel. Check for new releases and follow each
release’s signing and installation notes. Since v0.72.10.50, release `.pkg`
installers are signed with Developer ID Application (the app) and Developer ID
Installer (the package) certificates, notarized by Apple, and stapled.

## Scope notes

cowcat.ai is a single-user macOS app with no telemetry and no cowcat.ai account
system. The security-relevant surfaces are:

- **Agent tools** — `list_dir`, `read_file`, and `write_file` only touch files
  inside the workspace folder (symlinks resolved, escapes rejected). `run_shell`
  is a normal user shell starting in the workspace folder and is **not**
  confined to it; it runs locally or on the configured SSH host, is
  approval-gated by default, and caps output at 64 KB. The read-only
  `web_search` tool queries the public web and is disabled in Sensitive mode.
  See `docs/ROADMAP.md` (“Security posture”).
- **Memory stores** — all memory lives under `~/Documents/Master-Memory`: master
  notes and `MEMORY.md` at the root, per-workspace private stores under
  `workspaces/`. Stores are plain text, kept outside repositories, and injected
  into prompts; the write path refuses unencrypted PII and credential shapes,
  validation reports existing hits, and master access is granted per workspace.
  See `docs/MEMORY.md`.
- **Provider keys** — the dispatcher stores the Gemini key (and any optional
  open-network provider keys) in a 0600 file under `~/.cowcat.ai/dispatcher/`,
  owned by the Python dispatcher; the app never reads them and they never appear
  in process arguments. GitHub Copilot uses the user's `gh` CLI login and stores
  no key in cowcat.ai.
- **Google Drive connector (opt-in)** — OAuth 2.0 for Desktop Apps
  with PKCE S256 and a one-shot loopback listener on `127.0.0.1`; the system
  browser performs consent. Access and refresh tokens live in the login
  Keychain (service `ai.cowcat.google-drive`), the OAuth client ID/secret and
  connection flag live in app preferences, and tokens never appear in prompts,
  tool output, logs, or preferences. HTTP refuses redirects, resumable-upload
  session URIs must be HTTPS on `googleapis.com`, and the connector contacts
  only Google's OAuth and Drive endpoints. It requests the full Drive scope
  (`https://www.googleapis.com/auth/drive`) because the model is intended to
  have complete access; disconnecting revokes the refresh token. Drive results
  are tagged sensitive and pin the chat to on-device/LAN-only models, and
  Sensitive mode blocks the connector entirely. See `docs/GOOGLE-DRIVE.md`.
- **Dispatcher queue records** — jobs and results belong to the workspace that
  submitted them: queue reads, waits, updates and watches are restricted to that
  workspace unless an operator explicitly passes `--force` or sets
  `COWCAT_AI_OPERATOR=1`. Queue status returns metadata-only rows, inline prompts
  travel through owner-only files, and queue directories and job bodies are
  owner-only (0600/0700).
- **Network fetches** (model discovery, deep research, web search) — outbound;
  research fetches block loopback/private/link-local addresses and re-check every
  redirect hop. Local model discovery is on demand by default; the optional
  **Run a full scan at launch** setting performs the same key check and LAN scan
  at startup. Keyed probes are delegated to the dispatcher, which attaches the
  Bearer token only to a matching configured origin and refuses redirects.
- **Optional remote workspaces** — LM Link, LAN endpoints, and SSH workspaces
  exchange data with the destination selected by the user.
- **LAN dispatcher node sharing** — dispatcher nodes on the same LAN share
  sanitized model inventory, usage/fitness statistics and quality reviews in the
  background. Transport is SSH remote-exec only (stdin/stdout JSON): no
  dispatcher port is ever bound. Targets must be a loopback/private literal or
  a LAN-only name that resolves to a LAN address; the connection is pinned to
  that IP with `ProxyCommand=none`, `ProxyJump=none` and forwarding disabled,
  and a WAN hostname is refused before any name lookup. Shared snapshots never
  include prompts, task text, conversation data, workspace labels, task ids,
  notes, API keys or file paths. Received snapshots are allowlist-sanitized
  and isolated in `state/lan_peers.json`; they never modify local registry,
  inventory, usage, evals or routing. Disable with
  `config.json` → `lan_peers.enabled: false` or `COWCAT_AI_LAN_PEERS=0`.
- **Sensitive mode** — the **sidebar → Status → Sensitive** switch (also in
  **Settings → Dispatcher**) restricts the primary agent and every dispatcher
  subprocess to on-device models or a fully
  LAN-only server (every configured URL is loopback, private-range, or a
  `.local`/`.lan`/`.home.arpa` name). WAN is never admitted: Gemini, GitHub
  Copilot, LM Studio Cloud, open-network providers, public endpoints, llama-swap
  servers with any tunnel or public URL, and LM Link peers (which can relay over
  the internet) are refused with `privacy_domain`. The app exports `COWCAT_AI_SENSITIVE=1`
  and marks queued jobs sensitive so their workers keep the same boundary; the
  primary agent restricts its picker and streaming paths and warns when a LAN
  model is selected.

  **What it does not do:** Sensitive mode is an application-level egress policy
  for cowcat.ai's own model/dispatcher traffic, not a firewall, VPN, or OS
  sandbox. It blocks the agent's `web_search` tool and Google Drive connector,
  but does **not** block shell commands you approve (e.g. `curl`), other apps,
  or LM Studio itself; it does not encrypt LAN traffic or data at rest; and
  “LAN-only” is a hostname policy rather than a verified network path.
  Independently of Sensitive mode, a chat that has read Google Drive data is
  pinned to on-device/LAN-only models. See
  [`docs/SENSITIVE.md`](docs/SENSITIVE.md) for the complete can/cannot
  definition.

## Reporting a Vulnerability

Please report security issues privately by email to
[thebigbigbuzz@gmail.com](mailto:thebigbigbuzz@gmail.com). Expect an
acknowledgement within about a week. Do not include credentials, personal
conversations, or other sensitive material unless the maintainer agrees on a
safe way to share a minimal reproduction.

For non-sensitive bugs, you can instead [open a GitHub
issue](https://github.com/thebigbigbuzz/cowcat.ai/issues).
