# cowcat.ai

[![CI](https://github.com/thebigbigbuzz/cowcat.ai/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/thebigbigbuzz/cowcat.ai/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/thebigbigbuzz/cowcat.ai?include_prereleases&label=release)](https://github.com/thebigbigbuzz/cowcat.ai/releases/latest)
[![Platforms](https://img.shields.io/badge/platforms-arm64%20%7C%20x86__64-blue)](#download)
[![License](https://img.shields.io/github/license/thebigbigbuzz/cowcat.ai)](LICENSE)

**A native AI workspace for your Mac.** Chat with local or hosted models, let an
agent work in a project folder, run cited research, and delegate background
jobs—all without an Electron or Chromium runtime.

[Download v0.72.10.62](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.62) ·
[User guide](GUIDE.md) · [Build from source](#build-from-source) ·
[GPL-2.0-only](LICENSE)

> **Pre-release alpha:** cowcat.ai 0.72.10.62 includes dispatcher 0.14.39.
> Use it for evaluation, keep backups, and review agent approvals carefully.

![cowcat.ai main window with a Project Atlas conversation, provider status in the sidebar, and dispatcher and tool activity panes](docs/images/main.png)

## What you can do

- **Use the models you already have.** Run models in LM Studio on this Mac,
  connect an OpenAI-compatible server on your LAN, use LM Link devices, or sign
  in to supported hosted providers. Start, stop, load, and unload local models
  without leaving cowcat.ai.
- **Work on a real project.** Choose a workspace folder and ask the agent to
  read files, draft changes, or run commands. File tools stay inside the
  workspace; writes and shell commands follow your approval policy.
- **Keep private work local.** The **Sensitive** switch in the sidebar's
  **Status** section restricts cowcat.ai and its dispatcher to This Mac or a
  fully LAN-only server. It also blocks the app's web-search and Google Drive
  tools. See [what Sensitive mode does and does not protect](docs/SENSITIVE.md).
- **Delegate background work.** Dispatch mode lets your primary model hand
  subtasks to a policy-based router with a durable queue, retries, usage
  accounting, and spending limits. There is **no hourly request cap**; hourly
  counts are informational. Daily request, per-minute rate, token, spend, and
  duplicate-loop limits still apply.
- **Research with citations.** Data Mining plans a multi-source investigation,
  runs workers, audits citations, and saves a report you can reopen.
- **Extend the workflow.** Install reusable skills, keep per-workspace memory,
  read Markdown reports, connect Google Drive, use a workspace from your phone
  over SSH, or work on another Mac through SSH.

## Download

cowcat.ai requires **macOS 14 or later**. Apple silicon and Intel are both
officially supported. The app bundles its Python dispatcher runtime; you do not
need to install Python separately.

| Your Mac | Installer | Checksum | Build manifest |
| --- | --- | --- | --- |
| Apple silicon | [arm64 .pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.62/cowcat.ai-0.72.10.62-arm64.pkg) | [SHA-256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.62/cowcat.ai-0.72.10.62-arm64.sha256) | [Details](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.62/cowcat.ai-0.72.10.62-arm64.txt) |
| Intel | [x86_64 .pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.62/cowcat.ai-0.72.10.62-x86_64.pkg) | [SHA-256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.62/cowcat.ai-0.72.10.62-x86_64.sha256) | [Details](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.62/cowcat.ai-0.72.10.62-x86_64.txt) |

1. Read the [release notes](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.62)
   and download the installer and checksum for your Mac.
2. Verify the download. For Apple silicon:

   ```sh
   shasum -a 256 -c cowcat.ai-0.72.10.62-arm64.sha256
   ```

   On Intel, use the `x86_64` checksum file instead.
3. Open the `.pkg`. The published app and installer are Developer ID signed,
   notarized by Apple, and stapled, so Gatekeeper can verify them normally.

LM Studio is optional when you use another compatible endpoint. LM Studio does
not support Intel Macs; on Intel, use Ollama, llama.cpp, vLLM, another LAN
server, an LM Link peer, or a hosted provider. LM Link peers require the
user-installed llmster tools.

## Your first chat

1. Launch cowcat.ai and choose a **workspace folder**. This is where the agent
   works and where the app's chat records for that project live.
2. Open **Model Server** in the sidebar (or press **⇧⌘L**). Start the local
   server and load a model, or configure another provider under **Settings →
   Models**.
3. In the chat controls, choose the **machine/workspace**, **chat**, and
   **model**.
4. Type a message and press **⌘Return**.

A new chat remains a window-local draft until you send its first message.
Repeated **New Chat** commands and extra windows therefore do not create a pile
of empty “New Chat” entries.

## Find your way around

- **Sidebar → Workspace:** return to chats.
- **Sidebar → Tools:** open Model Server, Data Mining, Dispatcher, Skills,
  Markdown, Mobile, and Remote Files. These are single-instance tool windows.
- **Sidebar → Status:** turn Sensitive mode on or off, review provider health,
  see conversation context, set the cloud context limit, and inspect model
  memory.
- **Chat controls:** choose machine/workspace, chat, model, execution and
  thinking effort, and tool-approval policy. Active research and dispatcher
  timers appear in the same row.
- **Conversation and activity:** the left pane contains the conversation; the
  right side contains the dispatcher trace and thinking/tool output. Hide the
  activity panes with **⇧⌘A**.

Settings (**⌘,**) has six tabs: **General**, **Models**, **Connectors**,
**Dispatcher**, **Tools**, and **Skills**. Workspace and version information
are under General; memory controls are under Connectors.

![Settings open to General, showing workspace, appearance, workspace management, and version controls with the footer fully visible](docs/images/settings.png)

## A closer look

| Manage models | Route background work |
| --- | --- |
| ![Model Server showing loaded local models, a connected LM Link device, and load and unload controls](docs/images/modelserver.png) | ![Dispatcher dashboard showing routing policy, usage, completed queue jobs, workspaces, and cost](docs/images/router.png) |
| Start or stop the server and choose loaded models. | Choose a policy, inspect usage, and manage queued work. |

| Research with evidence | Reuse agent skills |
| --- | --- |
| ![Data Mining report with a completed plan, workspace sources, citation markers, and activity](docs/images/research.png) | ![Skills manager with three fictional skills and a populated settings JSON editor](docs/images/skills.png) |
| Review the plan, sources, report, and citation audit. | Enable skills and edit validated skill settings. |

## What changed in this release

- Removed the dispatcher's 80-requests-per-hour provider cap. Hourly usage is
  still reported, but it does not block work.
- Fixed blank chat drafts accumulating when **New Chat** is used repeatedly or
  multiple windows are open.
- Restored Settings entry points and made New Chat target the window that
  requested it.
- Kept the native macOS shell, six-tab Settings scene, single-instance tools,
  transcript selection/copy/find, and VoiceOver support introduced in the
  previous release.

See the [changelog](CHANGELOG.md) for the complete release notes.

## Privacy in plain English

- There is no cowcat.ai account system and no telemetry.
- Local and LAN models receive the prompts you send on your own hardware or
  network. Hosted providers receive prompts when you select or route to them.
  Web research, web search, and connected services also make external requests.
- **Sensitive mode** is an application-level routing guard, not a firewall. It
  does not restrict other apps, LM Studio itself, or shell commands you approve.
- Conversations are plaintext JSON in the workspace's `.cowcat.ai` directory.
  Memory is plain Markdown under `~/Documents/Master-Memory`; workspace stores
  are private, shared master access is granted per workspace, and the memory
  write path rejects common unencrypted PII and credential shapes.
- Provider keys are stored by the dispatcher in an owner-only file under
  `~/.cowcat.ai/dispatcher/`. GitHub Copilot uses your existing `gh` login.
- Google Drive is opt-in under **Settings → Connectors**. OAuth tokens live in
  the login Keychain. After Drive data enters a chat, that chat is restricted to
  on-device or LAN-only models.
- Agent writes and shell commands are approval-gated by default. Review every
  request; “Always allow” permissions can be revoked in **Settings →
  Dispatcher**.

Read [SECURITY.md](SECURITY.md) and [Sensitive mode](docs/SENSITIVE.md) for the
security scope and reporting contact.

## Build from source

You need Xcode 15 or later with the Swift 5.10 toolchain.

```sh
git clone https://github.com/thebigbigbuzz/cowcat.ai.git
cd cowcat.ai
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release
./scripts/make_app.sh
open cowcat.ai.app
```

See [docs/DEVELOPING.md](docs/DEVELOPING.md) for architecture, isolated test
settings, and verification commands.

## Documentation

- [User guide](GUIDE.md) — everyday tasks, controls, shortcuts, and troubleshooting
- [What is the Dispatcher?](docs/WHAT-IS-THE-DISPATCHER.md) — routing, limits, privacy, and the queue
- [Sensitive mode](docs/SENSITIVE.md) — the complete security boundary
- [Memory system](docs/MEMORY.md) — storage, grants, write rules, and tools
- [Google Drive connector](docs/GOOGLE-DRIVE.md) — setup, OAuth, scopes, and safety
- [Dispatcher delegation protocol](docs/DELEGATION-PROTOCOL.md) — agent handoffs and results
- [Dispatcher core API](Dispatcher/docs/API.md) — CLI, queue, capability, and Swift bridge reference
- [Developing](docs/DEVELOPING.md) and [Releasing](docs/RELEASING.md)
- [Roadmap](docs/ROADMAP.md) and [changelog](CHANGELOG.md)
- [Third-party software](docs/THIRD-PARTY.md)

## A note on pre-release software

cowcat.ai is built and maintained largely by AI agents under human direction.
Automated checks can miss mistakes. Watch what the agent does, keep backups,
review approvals, and cross-check answers before relying on them.

Maintainer requests: [thebigbigbuzz@gmail.com](mailto:thebigbigbuzz@gmail.com).
For non-sensitive bugs and feature requests,
[open a GitHub issue](https://github.com/thebigbigbuzz/cowcat.ai/issues). Use
email for private security reports.

## License

cowcat.ai is free and open-source software under **GPL-2.0-only**. Matching
source is available at each release tag. cowcat.ai is independent and is not
affiliated with or endorsed by LM Studio Ltd. “LM Studio” and “LM Link” are
their owner's trademarks, used only to describe interoperability.
