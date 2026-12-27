# Sensitive mode — what it does and doesn't do

> This document is the security definition of Sensitive mode, linked from the
> README and [SECURITY.md](../SECURITY.md).

**Short version.** Sensitive mode is an **application-level egress policy for
cowcat.ai's own model and dispatcher traffic**. While it is on, the prompts
cowcat.ai sends to models — and every model/API call the dispatcher makes on
its behalf — must go to a model running on **This Mac** or to a server
cowcat.ai classifies as **fully LAN-only**. It is **not** a firewall, VPN, or
operating-system sandbox.

The **Sensitive** button is at the left of the bottom strip, before the
**PROVIDERS** list. It is dark muted red at rest and lights up with a red glow
while engaged. The setting persists across launches. When the active model is
on a LAN server the button reads **Sensitive · LAN**.

## What Sensitive mode blocks

Everything below is refused **before a request is made**; there is no fallback
to a WAN provider and no CLI flag or explicit model argument can widen it:

- **Gemini** models and API calls (including the Gemini key path).
- **GitHub Copilot** models and the Copilot API through the `gh` login.
- **LM Studio Cloud** models.
- **Open-network** providers and models.
- **LM Link** devices and workspaces (LM Link can relay over the internet, so a
  peer cannot be proven LAN-only from this Mac).
- **Public/WAN HTTP endpoints** — any remote workspace whose host is not a
  LAN/loopback address, and any **llama-swap** server where *any* configured URL
  is not LAN-only.
- **Network embedding models**, cloud `call` / `dispatch`, open-network
  probing, network model refresh, and managed-research HTTP calls (dispatcher).
- **Data Mining web sources**: web scope/toggles are disabled; research models
  are limited to on-device or LAN-only; only workspace sources are used.
- **Google Drive connector**: the `google_drive`, `google_drive_permissions`,
  and `google_drive_activity` tools are refused before any request is made, so
  no token refresh or Drive API call leaves the Mac.
- **Primary-agent selection and sends**: blocked models are hidden from the
  picker and refused if selected, sent, regenerated, or still streaming;
  switching workspaces refuses LM Link and public endpoints; turning Sensitive
  on reconciles the pane to This Mac / an on-device or LAN model.
- **Dispatcher**: the app passes `COWCAT_AI_SENSITIVE=1` to every dispatcher
  subprocess and marks queued jobs `sensitive`, which workers inherit. The
  router refuses non-allowlisted providers/models (for example with
  `privacy_domain`) even when a model is passed explicitly or persisted.

## What Sensitive mode allows

- **On-device** — LM Studio models running on **This Mac** over loopback.
- **LAN-only** — an OpenAI-compatible or llama-swap server whose **every**
  configured URL passes the hostname check:
  - loopback: `localhost`, `127.0.0.0/8`, `::1`
  - private / link-local IPv4: `10.0.0.0/8`, `172.16.0.0/12`,
    `192.168.0.0/16`, `169.254.0.0/16`
  - names ending in `.local`, `.lan`, or `.home.arpa`
  - the dispatcher's llama-swap check additionally accepts IPv6 ULA
    (`fc00::/7`) and link-local (`fe80::/10`) literals; the app's own picker
    check accepts `::1` only for IPv6
- **SSH workspaces** — model traffic goes to the loopback server on This Mac;
  file and shell tools run on the SSH host you configured.
- The agent's **workspace tools** (`list_dir`, `read_file`, `write_file`,
  `run_shell`) remain available, subject to the normal tool approval policy (see
  the next section). The **`web_search` tool is blocked** while Sensitive mode
  is on, because it always dials out to a search engine regardless of the
  configured model host. The **Google Drive tools** are blocked for the same
  reason: they would refresh OAuth tokens and call Google's Drive API over
  HTTPS.

**LAN warning:** a LAN model is still another machine on your network.
Prompts leave this Mac, traffic to a LAN server is **not encrypted by
cowcat.ai** (usually plain HTTP), and the server may log prompts. The button
shows **Sensitive · LAN** and the model menu notes it so you always know where
the prompt runs.

## What Sensitive mode does NOT do (security limits)

These are guarantees Sensitive mode does **not** make:

1. **It is not a firewall, VPN, or OS sandbox.** It constrains only
   cowcat.ai's own model/API routing, research, and dispatcher. Other apps,
   browsers, macOS itself, and LM Studio's own features (model downloads,
   update checks, LM Studio cloud, its logs) are unaffected. cowcat.ai itself
   still performs LAN-scoped discovery/status checks (mDNS/ARP/subnet probes,
   LAN endpoint status) because those are part of finding local servers.
2. **It does not block agent shell commands that can use the network.**
   - `run_shell` executes commands as your macOS user with your full network
     access (`curl`, `ssh`, `git`, `pip`, etc.).
   - Under the default **Ask every time** tool policy it requires your
     approval. If you switch to **Automatic** or choose **always allow** for
     `run_shell`, it can reach the network without a prompt. Sensitive mode does
     not change tool approval policy.
   - The agent's own `web_search` tool and Google Drive connector *are* blocked
     while Sensitive mode is on; shell commands you approve are not.
3. **It does not stop prompts reaching the machine you chose.** On-device
   models still receive the prompt; LM Studio or a LAN server may log it. LAN
   traffic is not encrypted by cowcat.ai.
4. **"LAN-only" is a hostname policy, not a path proof.** cowcat.ai checks the
   configured URL's host string; it does not resolve DNS or verify the network
   path. A `.local`/`.lan` name could point to a public address if local
   DNS/mDNS is misconfigured, a private IP could be routed off-LAN by a
   VPN/tunnel, and a "fully LAN-only" llama-swap server is judged from its
   configured URLs. Only the address forms listed above are recognized by the
   app; other IPv6 literals are treated as WAN by the app (the dispatcher's
   llama-swap check accepts ULA/link-local IPv6 as noted above).
5. **It does not protect data at rest.** Conversations are plaintext JSON in
   the workspace's `.cowcat.ai` directory under normal file permissions; the
   dispatcher's Gemini key is an owner-only (`0600`) file under
   `~/.cowcat.ai/dispatcher/`; memory stores are plain Markdown under
   `~/Documents/Master-Memory` (the memory write path refuses unencrypted PII
   and credential shapes, but it is not encryption). Google Drive OAuth tokens
   live in the login Keychain and the OAuth client ID/secret in app
   preferences; everything else has no encryption at rest, no account, and no
   multi-user auth.
6. **It is not tamper-proof.** The setting lives in your macOS UserDefaults for
   your user. Any process or local user that can run the app or the dispatcher
   can turn it off or launch `router.py` without `COWCAT_AI_SENSITIVE`. Think
   of it as a guardrail for your own intent, not a boundary against malware,
   root, or another local user.
7. **It does not make tool calls safe.** Writes and shell commands still run in
   the workspace or SSH host under the same approval policy. Sensitive mode
   does not restrict file operations, stop destructive commands, or protect
   against data being written to disk.
8. **It does not cover other clients.** Only dispatcher/gateway processes
   launched by the Mac app get the sensitive flag. A phone session, a
   separately launched dispatcher, or other tools are outside this policy
   unless they inherit `COWCAT_AI_SENSITIVE=1`.
9. **It is a one-click toggle.** Turning it off is immediate and
   unconfirmed; it is not a lock or password-protected switch.

### The mobile bridge shell is outside this boundary

Sensitive mode governs which models the app and dispatcher may contact. It does
not sandbox the mobile chat's `run_command` tool, which executes shell commands
in its workspace root by design, under the mobile client's authenticated
session. If a task must not run shell commands, do not use that tool, and keep
the mobile bridge on a trusted network.

## Decision table

| Situation | Allowed in Sensitive mode? | Notes |
| --- | --- | --- |
| LM Studio model on This Mac | Yes | Loopback. |
| LM Studio Cloud model | No | WAN. |
| Gemini model / Gemini API path | No | WAN. |
| GitHub Copilot model | No | WAN (GitHub). |
| Open-network model | No | WAN. |
| LM Link device or workspace | No | Can relay over the internet. |
| Remote HTTP on a private/LAN host | Yes, with LAN warning | Prompts leave this Mac for your LAN. |
| Remote HTTP on a public hostname | No | WAN. |
| SSH workspace (model on local loopback) | Yes | Shell/file tools run on the SSH host. |
| llama-swap server whose every URL is LAN-only | Yes, with LAN warning | Any non-LAN URL blocks the server. |
| Data Mining web sources / web scope | No | Workspace sources only. |
| Agent `web_search` tool | No (blocked) | Would send queries to a search engine over HTTPS. |
| Agent Google Drive tools | No (blocked) | Would refresh OAuth tokens and call Google Drive over HTTPS. |
| WAN model in a chat that has read Drive data | No | Drive results are tagged sensitive; the chat stays on This Mac or LAN-only models even with Sensitive mode off (see below). |
| `run_shell` (`curl`, `ssh`, …) | Yes (not blocked) | Runs as your user; approval policy applies. |
| Other apps, browser, OS, LM Studio UI | Not affected | This is not a firewall. |
| Conversation files on disk | Unchanged | Plaintext JSON, normal file permissions. |

## Drive content taint (independent of Sensitive mode)

Successful Google Drive tool results are tagged sensitive (`ToolResult.sensitive`,
persisted as `StoredMessage.sensitive`). Once any message in a chat is
sensitive, that chat may only be sent to an **on-device** or **LAN-only**
model: WAN models are refused when selecting, sending, regenerating, or
streaming, even with Sensitive mode off. While the agent loop is running, a
sensitive tool result ends the turn for a WAN model before the next request is
built, so Drive content is never replayed to a WAN-hosted model. The taint is
permanent for that chat. Background calls derived from the chat also stay
local: the chat-title scan does not run against a WAN model, the Model-check
tool reviewer is restricted to on-device/LAN candidates, and the dispatcher's
interaction-review record is marked sensitive so its reviewer is
on-device/LAN only. Dispatcher delegation (`dispatcher_*` tools) is also
refused in a tainted chat, because the dispatcher's routing policy could send
the prompt to a WAN provider. The Drive tools themselves are only blocked by
Sensitive mode; with it off, the model may call Drive on any model until the
first result enters the chat and pins it local.

## How it is enforced (where to verify)

- **App policy:** `SensitiveModePolicy` and `SensitiveContentGate`
  (`ModelTaxonomy.swift`), shared by the picker, primary agent, workspaces, and
  streaming guards (`ChatModel.swift`, `LLMClient.swift`), and the research
  filters (`Research*.swift`). `GoogleDriveTools.execute` refuses every Drive
  action while Sensitive mode is on, and `ToolRegistry.executeAny` refuses
  `dispatcher_*` tools when the chat holds sensitive content.
- **Dispatcher:** `sensitive_mode()`, `_sensitive_allows()`,
  `sensitive_refusal()`, and `worker_env(sensitive:)` in `Dispatcher/router.py`;
  the app sets `COWCAT_AI_SENSITIVE=1` via `RouterClient.subprocessEnvironment`.
- **Tests:** `--selftest` includes sensitive-policy checks,
  `--google-drive-test` covers the Drive Sensitive-mode block and the taint
  gate matrix, and `Dispatcher/tests/test_router_harness.py` and
  `test_router_queue.py` cover dispatcher refusals, queue flags, and worker env
  inheritance.

This page describes the intended behavior of the current release. The code is
the final authority; if this page and the code disagree, report it as a
documentation or security issue via [SECURITY.md](../SECURITY.md).
