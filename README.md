# cowcat.ai

**A native AI workspace for your Apple silicon Mac.** Chat with the models you
already use, give an agent a job, run cited research, and route background work—
without an Electron shell or a Chromium runtime getting in the way.

[Download v0.72.9.37](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.9.37) ·
[User guide](GUIDE.md) · [Build from source](#build-from-source) ·
[GPL-2.0](LICENSE)

**Project status: feature freeze** (2026-12-20). Only blocking-bug fixes are
accepted; see [the change policy](docs/DEVELOPING.md#change-policy).

![cowcat.ai showing a conversation beside thinking and tool activity](docs/images/main.png)

## Why you’ll like it

- **Native and responsive by design.** SwiftUI provides the interface; a custom
  Metal renderer draws the transcript. CoreText handles layout, while background
  rendering is limited to the visible viewport. There is no Electron or Chromium
  runtime and no third-party Swift package dependency.
- **Your models, your choice.** Connect to LM Studio on your Mac, LM Link devices,
  an OpenAI-compatible server, or optional Gemini cloud models. You can start or
  stop the local server and load or unload models without switching apps.
- **Sensitive mode when it matters.** One click on the bottom-strip
  **Sensitive** button (muted red at rest, lit red while engaged) keeps both
  the primary agent and the dispatcher on This Mac or a fully LAN-only server,
  and blocks every WAN model and API used by cowcat.ai — Gemini, cloud,
  open-network, public endpoints, and LM Link. A LAN model is flagged with a
  warning so you always know where the prompt runs. **Note:** a dedicated
  **Sensitive** page will be generated and published on GitHub; its source is
  [docs/SENSITIVE.md](docs/SENSITIVE.md), which states clearly what Sensitive
  mode can and cannot do from a security standpoint.
- **An agent that works where you choose.** Ask it to read files, draft changes,
  or run commands inside a project workspace. Writes and commands require
  approval under the default policy, and workspace boundaries block file escapes.
- **Research with a paper trail.** Data Mining lets you review a plan, choose the
  number of workers, gather sources, audit citations, and save a written report.
- **Background work without the babysitting.** The dispatcher can match tasks to
  models, enforce quotas and spending limits, retry failed work, and keep a
  durable queue while you continue chatting.
- **A workflow you can extend.** Add reusable skills, keep separate workspaces
  and conversations, read Markdown reports in the app, and connect over SSH when
  your projects live on another Mac.

## Made for Apple silicon

cowcat.ai is built specifically for **Apple silicon Macs running macOS 14 or
later**. It uses Apple’s native UI, text, and graphics frameworks instead of
shipping a desktop web stack. Large local models still need enough unified
memory; the app shows model memory and its own footprint so you can see what is
using resources.

**Intel Macs (x86_64):** an Intel build is available from the `intel` branch —
the same sources cross-compiled for x86_64 (`COWCAT_ARCH=x86_64
./scripts/make_app.sh`). LM Studio does not support Intel Macs, so on Intel
"This Mac" models are unavailable; point the app at an OpenAI-compatible
server on the Mac or LAN (Ollama, llama.cpp, vLLM), an LM Link peer, or Gemini
cloud models. The renderer compiles its Metal shaders for whatever GPU the
Mac has.

No account, telemetry, or cloud provider is required for local-model use.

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
and manage optional providers from one settings window.

![cowcat.ai settings using a generic demo workspace](docs/images/settings.png)

## Get cowcat.ai

### Download

The latest published GitHub release is
[cowcat.ai v0.72.9.10](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.9.10).

- [cowcat.ai-0.72.9.10.zip](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.9.10/cowcat.ai-0.72.9.10.zip)
- [cowcat.ai-0.72.9.10.sha256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.9.10/cowcat.ai-0.72.9.10.sha256)
- [cowcat.ai-0.72.9.10.txt](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.9.10/cowcat.ai-0.72.9.10.txt)

**This release is a pre-release alpha.** The app is signed and notarized by Apple; the
`.pkg` is not separately signed, so install from the zip. It is for evaluation, not important production
work. Read its release notes, verify the checksum, and only install it if you
are comfortable running pre-release software.

```sh
shasum -a 256 -c cowcat.ai-0.72.9.10.sha256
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
  model and API used by cowcat.ai is blocked. Sensitive mode is **not** a
  firewall: it does not block the agent's `web_search` tool or shell commands
  you approve (e.g. `curl`), other apps, or LM Studio itself. Read
  [Sensitive mode — what it does and doesn't do](docs/SENSITIVE.md) for the
  full security definition; a dedicated GitHub page is planned (see
  [Roadmap](docs/ROADMAP.md)).
- The optional Gemini key is stored by the dispatcher in an owner-only file,
  outside the app bundle and process arguments.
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
- [Sensitive mode](docs/SENSITIVE.md) — what the Sensitive button does and doesn't do (security definition; source for the planned GitHub page)
- [Changelog](CHANGELOG.md) — what changed in each version
- [Developing](docs/DEVELOPING.md) — architecture, build, and test instructions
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
