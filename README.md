# cowcat.ai

[![CI](https://github.com/thebigbigbuzz/cowcat.ai/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/thebigbigbuzz/cowcat.ai/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/thebigbigbuzz/cowcat.ai?include_prereleases&label=release)](https://github.com/thebigbigbuzz/cowcat.ai/releases/latest)
[![Platforms](https://img.shields.io/badge/platforms-arm64%20%7C%20x86__64-blue)](#made-for-macos)
[![License](https://img.shields.io/github/license/thebigbigbuzz/cowcat.ai)](LICENSE)

**A native AI workspace for your Mac — Apple silicon and Intel, both officially
supported.** Chat with the models you already use, give an agent a job, run
cited research, and route background work—without an Electron shell or a
Chromium runtime getting in the way.

[Download v0.72.10.60](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.60) ·
[User guide](GUIDE.md) · [Build from source](#build-from-source) ·
[GPL-2.0](LICENSE)

**Project status: pre-release alpha** (v0.72.10.60, dispatcher 0.14.38).
cowcat.ai is under active development; see the
[changelog](CHANGELOG.md) and [roadmap](docs/ROADMAP.md).

![cowcat.ai showing a conversation beside thinking and tool activity](docs/images/main.png)

## Why you’ll like it

- **Native and responsive by design.** SwiftUI provides the interface; a custom
  Metal renderer draws the transcript. CoreText handles layout, while background
  rendering is limited to the visible viewport. There is no Electron or Chromium
  runtime and no third-party Swift package dependency.
- **Your models, your choice.** Connect to LM Studio on your Mac, LM Link devices,
  an OpenAI-compatible server, optional Gemini cloud models, GitHub Copilot
  models through your existing `gh` login (including the server-side **Auto**
  router on Copilot Free/Student plans), or an enabled open-network provider
  (Hugging Face, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral,
  DeepInfra) with your own API key. You can start or stop the local
  server and load or unload models without switching apps.
- **Sensitive mode when it matters.** One click on the bottom-strip
  **Sensitive** button (muted red at rest, lit red while engaged) keeps both
  the primary agent and the dispatcher on This Mac or a fully LAN-only server,
  and blocks every WAN model and API used by cowcat.ai — Gemini, cloud,
  open-network, public endpoints, and LM Link. A LAN model is flagged with a
  warning so you always know where the prompt runs. The canonical security
  definition of what Sensitive mode can and cannot do is
  [docs/SENSITIVE.md](docs/SENSITIVE.md).
- **An agent that works where you choose.** Ask it to read files, draft changes,
  or run commands inside a project workspace. Writes and commands require
  approval under the default policy, and workspace boundaries block file escapes.
  The agent can also search the public web (read-only `web_search`; blocked in
  Sensitive mode). The shell tool allows up to 300 s per command by default
  (up to 600 s with an explicit timeout), and an **Unlimited tool rounds**
  toggle removes the eight-round cap for long multi-file tasks.
- **Memory that stays on your Mac.** Every store lives under
  `~/Documents/Master-Memory`: master notes at the root and a private store per
  workspace under `workspaces/`. A workspace reaches the shared master store
  only when you grant it, and the write path refuses unencrypted PII and
  credential shapes. See [docs/MEMORY.md](docs/MEMORY.md).
- **Research with a paper trail.** Data Mining lets you review a plan, choose the
  number of workers, gather sources, audit citations, and save a written report.
- **Background work without the babysitting.** The dispatcher can match tasks to
  models, enforce quotas and spending limits, retry failed work, and keep a
  durable queue while you continue chatting. Code dispatches default to thinking
  off, LAN/local jobs get a long timeout you can raise for slow servers, the
  silent post-job quality review can be turned off in Settings, and a background
  interaction review turns recurring corrections into learned instructions for
  future turns.
- **Google Drive when you connect it.** Bring your own Google Cloud Desktop
  OAuth client in **Settings → Connectors** to give the model complete access
  to your Drive — search, read, create, edit, share, comment, manage shared
  drives — following Google's OAuth 2.0 desktop and Drive API v3 specifications.
  Drive results stay local: a chat that has read Drive data is kept on This Mac
  or LAN-only models, and Sensitive mode blocks the connector. See
  [docs/GOOGLE-DRIVE.md](docs/GOOGLE-DRIVE.md).
- **A workflow you can extend.** Add reusable skills, keep separate workspaces
  and conversations, read Markdown reports in the app, serve one workspace to
  your phone over SSH (⇧⌘B), and connect to other Macs over SSH when your
  projects live elsewhere.

## Made for macOS

cowcat.ai is built specifically for **Macs running macOS 14 or later**
(Apple silicon and Intel). It uses Apple’s native UI, text, and graphics
frameworks instead of shipping a desktop web stack. Large local models still need enough unified
memory; the app shows model memory and its own footprint so you can see what is
using resources.

**Apple silicon and Intel are both officially supported.** Release artifacts
carry the architecture (`arm64` or `x86_64`), built from the same `main`
sources; the Intel build cross-compiles on Apple silicon (`COWCAT_ARCH=x86_64
./scripts/make_app.sh`). LM Studio does not support Intel Macs, so on Intel
"This Mac" models are unavailable; point the app at an OpenAI-compatible
server on the Mac or LAN (Ollama, llama.cpp, vLLM), an LM Link peer, or Gemini
cloud models. The renderer compiles its Metal shaders for whatever GPU the Mac
has.

No account, telemetry, or cloud provider is required for local-model use.

The interface was rebuilt on a system-native chrome (NavigationSplitView shell,
system toolbar and Settings, single-instance tool windows, semantic colour
tokens, and full transcript selection/copy/find/VoiceOver) and verified against
a 30-requirement compliance matrix (`docs/UI-REQUIREMENTS.md`); the live record
is `docs/ui-compliance-evidence.md`.

## A closer look

| Control your models | Route work in the background |
| --- | --- |
| ![Local model server with loaded and available models](docs/images/modelserver.png) | ![Dispatcher with routing controls, quotas, and queues](docs/images/router.png) |
| Start, stop, load, and unload from one panel. | Choose a routing policy and see quota, cost, and queued work. |

| Research with citations | Extend the agent with skills |
| --- | --- |
| ![Data Mining research task with sources and a report](docs/images/research.png) | ![Skills manager with reusable agent abilities](docs/images/skills.png) |
| Review the plan before workers begin, then inspect the evidence. | Turn abilities on or off and see where each skill came from. |

### Settings without the treasure hunt

Choose a workspace, connect a server, adjust text sizes, review allowed tools,
manage memory grants, and manage optional providers from one Settings window
with eight tabs: **General** (workspace, workspaces, appearance), **Models**
(model server, network discovery, provider keys), **Connectors** (Google Drive
OAuth client, connect/disconnect), **Dispatcher** (behaviour,
LAN/local timeout, finished-job reviews, daily token caps, open-network models,
Sensitive mode, always-allowed tools), **Tools** (Markdown viewer, keyboard
shortcuts, remote workspace files, unlimited tool rounds), **Skills**,
**Memory** (store layout, master grant, validation), and **Version**.

![cowcat.ai Settings open to the Dispatcher tab using a generic demo workspace](docs/images/settings.png)

*Screenshot of the Settings window (Dispatcher tab) from the v0.72.10.58 build.*

## Get cowcat.ai

### Download

The latest published GitHub release is
[cowcat.ai v0.72.10.60](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.60).

**Highlights:**

- **No hourly request cap.** Hosted provider families are no longer capped at
  80 requests per hour; the hourly count stays visible in `router.py bounds`
  for information only. Daily request, per-minute rate, token, spend and
  loop-guard caps still apply.
- **No more empty “New Chat” rows.** A new chat stays a window-local draft
  until its first message is sent, so repeated **New chat**, extra windows, or
  deleting the open chat no longer pile up blank entries. Legacy empty
  placeholders are hidden and pruned on load.
- **Settings opens from every entry point again.** **Manage workspaces…**,
  **Skills…** (⇧⌘K), and the Settings tool buttons work on current macOS;
  drafts discard on Cancel/Done, and the toolbar title tracks chat changes.
- **Rename any chat.** The chat menu has **Rename this chat…** for the open
  chat, and every chat row offers **Open / Rename… / Delete…** — so any chat
  can be renamed without opening it first.
- **Remaining-token traffic light.** The model picker shows a simple
  red/yellow/green dot (no numbers) when the remaining token budget is known:
  daily token quota for hosted models, remaining chat context in the Models
  window.
- **Longer default command timeout.** Shell commands run up to 300 s (five
  minutes) by default, up from 120 s; the agent can still pass
  `timeout_seconds` (up to 600 s) for longer work.
- **Failed turns are never answered later, out of order.** A message that fails,
  is stopped, or is interrupted mid-task stays in the transcript (as an `ERROR`
  block) but is left out of the history sent to the model. Press **↺** to retry
  it.
- **Free-tier Gemini chats wait instead of failing.** When a multi-step turn
  reaches Gemini's per-minute limit, the chat waits for the next slot and shows
  the wait in the status line.
- **Cloud credit fallback.** If a hosted provider runs out of credits, the turn
  retries once on a free, local, or LAN model with a visible notice.
- **Google Drive connector** (since v0.72.10.51): full Drive access through
  your own Google Cloud OAuth client in **Settings → Connectors**.

Apple silicon (arm64):

- [cowcat.ai-0.72.10.60-arm64.pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-arm64.pkg)
- [cowcat.ai-0.72.10.60-arm64.sha256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-arm64.sha256)
- [cowcat.ai-0.72.10.60-arm64.txt](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-arm64.txt)

Intel (x86_64):

- [cowcat.ai-0.72.10.60-x86_64.pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-x86_64.pkg)
- [cowcat.ai-0.72.10.60-x86_64.sha256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-x86_64.sha256)
- [cowcat.ai-0.72.10.60-x86_64.txt](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-x86_64.txt)

**This release is a pre-release alpha.** Both `.pkg` installers are signed
with the project's Developer ID certificates (**Developer ID Application** for
`cowcat.ai.app`, **Developer ID Installer** for the package), notarized by Apple,
and stapled: double-click the `.pkg` for your Mac and Gatekeeper verifies it.
It is for evaluation, not important production work. Read its release notes,
verify the checksum, and only install it if you are comfortable running
pre-release software.

```sh
shasum -a 256 -c cowcat.ai-0.72.10.60-arm64.sha256
```

For the newest development code, build the app yourself instead.

### Build from source

You need Xcode 15 or later with the Swift 5.10 toolchain.

```sh
git clone https://github.com/thebigbigbuzz/cowcat.ai.git
cd cowcat.ai
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release
./scripts/make_app.sh
open cowcat.ai.app
```

See [docs/DEVELOPING.md](docs/DEVELOPING.md) for requirements, tests, and release
checks. A packaged app bundles its Python dispatcher runtime; Python is not a
separate requirement when running that package.

## Your first conversation

1. Choose a folder to use as your workspace.
2. Open **Models** (top bar or bottom strip) to see local and LM Link models
   and start LM Studio, or add an OpenAI-compatible endpoint in Settings.
3. Load and select a model.
4. Type a message and press **⌘Return**.

LM Studio is optional when you use another compatible endpoint. LM Link peers
require llmster; cowcat.ai detects it but does not bundle it.

## Privacy in plain English

- Local conversations and workspace files are stored in the workspace you choose.
- Local and LAN models receive the prompts you send on your own machine or
  network. Cloud providers receive prompts when you choose or route to them.
  Web research and web search also send requests to external services.
- For sensitive work, turn on **Sensitive** mode: the primary agent and the
  dispatcher are restricted to LM Studio models on This Mac or a fully
  LAN-only server (with a warning when the model is on your LAN); every WAN
  model and API used by cowcat.ai is blocked, including GitHub Copilot, and the
  agent's `web_search` tool and Google Drive connector are disabled. Sensitive
  mode is **not** a firewall:
  it does not block shell commands you approve (e.g. `curl`), other apps, or
  LM Studio itself. Read
  [Sensitive mode — what it does and doesn't do](docs/SENSITIVE.md) for the
  full security definition.
- Google Drive is opt-in in **Settings → Connectors**: tokens live in the
  login Keychain, the connector contacts only Google's OAuth and Drive
  endpoints, and any chat that has read Drive data stays on This Mac or a
  LAN-only model.
- Memory lives under `~/Documents/Master-Memory`: master notes at the root and
  a private store for each workspace under `workspaces/`. Workspace memory is
  private to that workspace; the shared master store is readable only after you
  grant it to that workspace. The write path refuses unencrypted PII and
  credential shapes, and validation reports any existing hits.
- Provider keys (Gemini and optional open-network keys) are stored by the
  dispatcher in an owner-only (0600) file under `~/.cowcat.ai/dispatcher/`,
  outside the app bundle and process arguments. Each provider has its own key
  slot: choose the provider in **Settings → Models** before pasting its key, so
  a DeepInfra key never overwrites your Gemini key. GitHub Copilot uses your
  existing `gh` login and stores no key in cowcat.ai.
- There is no telemetry and no cowcat.ai account system.
- Agent writes and shell commands are approval-gated by default. Review each
  request carefully; “always allow” permissions can be revoked in Settings.

Read [SECURITY.md](SECURITY.md) for the security scope and reporting contact.

## A note on pre-release software

cowcat.ai is built and maintained largely by AI agents under human direction.
Automated checks can miss mistakes. Watch what the agent does, keep backups,
review approvals, and cross-check answers before relying on them.

## Documentation

- [User guide](GUIDE.md) — everyday features, keyboard shortcuts, and troubleshooting
- [What is the Dispatcher?](docs/WHAT-IS-THE-DISPATCHER.md) — end-user guide to routing, privacy, the queue, and autoswitch
- [Memory system](docs/MEMORY.md) — the single memory root, workspace grants, ballots, PII rules, and tools
- [Sensitive mode](docs/SENSITIVE.md) — what the Sensitive button does and doesn't do (security definition)
- [Google Drive connector](docs/GOOGLE-DRIVE.md) — setup, OAuth details, model tools, scopes, and the local-only taint rule
- [Dispatcher delegation protocol](docs/DELEGATION-PROTOCOL.md) — how the agent hands work to the dispatcher and accepts results
- [Dispatcher core API](Dispatcher/docs/API.md) — CLI, queue, capability, and Swift bridge reference
- [Changelog](CHANGELOG.md) — what changed in the latest release (earlier history is in Git)
- [Developing](docs/DEVELOPING.md) — architecture, build, and test instructions
- [Releasing](docs/RELEASING.md) — release checklist
- [Roadmap](docs/ROADMAP.md) — planned and completed work
- [Third-party software](docs/THIRD-PARTY.md) — bundled components and licenses

## Contact

Maintainer requests: [thebigbigbuzz@gmail.com](mailto:thebigbigbuzz@gmail.com).
For bugs and feature requests, you can also
[open a GitHub issue](https://github.com/thebigbigbuzz/cowcat.ai/issues).
Use the email address for sensitive security reports rather than posting them
publicly.

## License and source

cowcat.ai is free and open-source software under **GPL-2.0-only**. The matching
source for each release is available from this repository at the same tag.

cowcat.ai is independent and is not affiliated with or endorsed by LM Studio
Ltd. “LM Studio” and “LM Link” are their owner’s trademarks, used here only to
describe interoperability.
