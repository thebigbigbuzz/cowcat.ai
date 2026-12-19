# cowcat.ai

A native macOS AI workspace for the models you already run in
[LM Studio](https://lmstudio.ai) — local, LM Link, or any OpenAI-compatible
endpoint on your network — with a built-in agent, deep research, and a model
dispatcher that routes work across providers.

[User guide](GUIDE.md) · [Changelog](CHANGELOG.md) · [Developing](docs/DEVELOPING.md) · [Roadmap](docs/ROADMAP.md) · [Third-party software](docs/THIRD-PARTY.md) · GPL-2.0

## What it is

cowcat.ai is a fast, focused front end for models you already have running:

- **Chat** with streaming Markdown, a split transcript (conversation beside
  streamed thinking and full tool output), per-pane font sizes, and ANSI
  colour rendering.
- **An agent** that reads files, edits them, and runs shell commands inside
  your workspace — every action gated by an approval policy.
- **Data Mining**: plan approval, bounded parallel workers, inherited standing
  rules, dispatcher priority/on-device routing, source ledger, citation audit,
  and written reports.
- **Dispatch**: hand work to a separate dispatcher that picks models by
  capability and policy, tracks quota and cost, and runs a durable queue while
  you keep chatting. **Wake local models** (on by default) starts the LM Studio
  server and queries local/LM Link models before it routes, so they load just
  in time; models on this Mac and connected LM Link devices are indexed
  automatically for routing.
- **Model control**: start/stop LM Studio, load and unload local models with
  context/GPU/TTL options, and manage linked devices — all from the app.
- **Workspaces**: project folders (any number), LM Link devices, SSH hosts, and
  OpenAI-compatible servers. **Find models on the network** in Settings scans
  the standard ports of the common local servers and turns a result into a
  trusted workspace in one click. Each workspace keeps its own conversation
  history. LM Link peers need llmster installed; it is detected, never bundled.
- **Skills**: reusable abilities from `~/Documents/cowcat.ai/Skills` (cowcat.ai' own
  library, visible), read-only courtesy copies in `~/.lmstudio/skills`, and
  `skills/` or `.agents/skills` inside a workspace. **Skills → Find skills…**
  searches GitHub for a `SKILL.md`, validates it, shows its hash, and records
  where it came from; skills that reference extra files need explicit approval.
  `.agents/skills` in the project.
- **Gemini**: cloud models through the dispatcher, with the key held in a
  0600 file outside the app bundle.

It is not a model downloader and does not replace LM Studio. No account, no
telemetry, no vendor cloud required.

## Architecture (short version)

- **SwiftUI app, one target, zero package dependencies.** The transcript is a
  custom Metal renderer: CoreText layout, viewport-windowed rasterisation on a
  background queue, ANSI SGR colour emulation (16/256/24-bit). Not a terminal;
  other escape sequences are stripped.
- **Dispatcher is bundled Python** (3.12, stdlib only:
  `cowcat.ai.app/Contents/Resources/Dispatcher/`). Capability and policy routing
  (`balanced`, `fastest`, `cheapest`, `best_quality`, `private`,
  `high_stakes`), Bayesian quality priors, circuit breakers, free-first quota
  gates, durable multi-worker queue with fallback rotation, cross-workspace
  cost ledger, and a narrow Gemini HTTP proxy. State and key live in
  `~/Library/Application Support/cowcat.ai/dispatcher/` (0700/0600).
- **LM Studio is the control plane** for models: the app drives the installed
  `lms` CLI for server lifecycle and model loading, and talks the
  OpenAI-compatible API for generation. LM Link devices are discovered through
  `lms`; LAN servers are discovered and must be explicitly trusted before they
  can receive workspace content.
- **Sandboxed agent tools.** File and shell operations resolve symlinks, reject
  escapes from the workspace root, and default-deny approval (Deny is Esc;
  Approve has no keyboard shortcut). "Always allow" persists per tool and can
  be revoked in Settings. A read-only `web_search` tool brings public web
  results (title, URL, snippet) into the chat.

More detail: [docs/DEVELOPING.md](docs/DEVELOPING.md) (build, tests, layout)
and [docs/DELEGATION-PROTOCOL.md](docs/DELEGATION-PROTOCOL.md) (agent →
dispatcher delegation).

## Screenshots

| | |
| --- | --- |
| **Conversation + activity**<br><img src="docs/images/main.png" width="100%" alt="Chat with the conversation on the left and dispatcher/thinking panes on the right"> | **Settings**<br><img src="docs/images/settings.png" width="100%" alt="Settings: workspace, server URL, Gemini API key, always-allowed tools, workspaces"> |
| **Local model server**<br><img src="docs/images/modelserver.png" width="100%" alt="Model server page: loaded models, load options, available models"> | **Router dashboard**<br><img src="docs/images/router.png" width="100%" alt="Router dashboard: quota, workspaces, queue, blacklist, cost"> |
| **Skills**<br><img src="docs/images/skills.png" width="100%" alt="Skills manager with per-skill settings"> | |

Screenshots come from a throwaway demo workspace; no personal data is shown.

## Requirements

- Apple silicon Mac, macOS 14 or later. Intel Macs and Windows are not
  supported.
- [LM Studio](https://lmstudio.ai) with a downloaded model, **or** any
  OpenAI-compatible server on your network (Ollama, llama.cpp, vLLM,
  text-generation-webui, KoboldCpp, Jan). cowcat.ai scans for them.
- Optional: an LM Link peer — requires llmster (the headless LM Studio daemon;
  cowcat.ai detects it but never bundles it).
- Optional: a Gemini API key for cloud models.

The app bundles its own Python runtime; you do not need Python, Xcode, or
developer tools to run it.

## Install

Download the latest `cowcat.ai-<version>.zip` from the
[releases page](https://github.com/thebigbigbuzz/cowcat.ai/releases), then:

1. Unzip it.
2. Drag **cowcat.ai.app** into **Applications** (or `ditto cowcat.ai.app /Applications/`).

The app is signed with a Developer ID and notarized, with the ticket stapled, so
macOS opens it without a warning. A `.pkg` ships beside the zip, but it is
**unsigned** on this machine (there is no Developer ID Installer certificate), so
macOS refuses it with *"Apple could not verify"*. Use the zip.

Verify what you downloaded with the checksum beside it:

```sh
shasum -a 256 -c cowcat.ai-<version>.sha256
```

Apple silicon and macOS 14 or later are required; LM Studio is optional.

## Please read this first

cowcat.ai is built and maintained mostly by AI agents under human direction.
Code and behavior may contain mistakes that automated checks missed. Do not
trust it for important work without watching what it does: review approvals
carefully, keep backups, and cross-check its answers before acting on them.

## Privacy and safety

- Conversations, files, and workspace data stay under the folder you choose.
- The Gemini API key lives in a dispatcher-owned file, mode 0600, under
  Application Support — never in the app bundle and never in argv.
- No telemetry and no idle network traffic; with no request in flight the app
  holds no network connections and opens no listening ports.
- Prompts leave your Mac only when you use a cloud model or explicitly route to
  a provider; that provider then receives them.
- Linked-device and LAN features are LAN-only by design.
- Agent file and shell actions require approval unless you change the tool
  policy; approval is default-deny.

## Known limitations

- Apple silicon only; Intel and Windows builds are out of scope.
- Notarized and stapled, but the `.pkg` installer is unsigned until a Developer ID Installer certificate exists — ship the zip.
- Large local models need enough unified memory; memory use is shown in the
  app.
- The transcript renderer emulates ANSI colour, not a full terminal.
- AI-generated code: verify results and keep backups.

## Build from source

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release
./scripts/make_app.sh
```

See [docs/DEVELOPING.md](docs/DEVELOPING.md) for tests, the release gate, and
environment overrides.

## Contact

maintainer [at] gmail [dot] com (obfuscated against scrapers).

## License and source

cowcat.ai is GPL-2.0-only. The corresponding source for every release is this
repository at the matching tag, satisfying the GPL's source-availability
obligation. Bundled components and their license texts are listed in
[docs/THIRD-PARTY.md](docs/THIRD-PARTY.md) and ship inside the app under
`Contents/Resources/legal/`.

cowcat.ai is an independent project: it is **not affiliated with, endorsed by,
or connected to LM Studio Ltd.** "LM Studio", "LmStudio", and "LM Link" are
their owner's trademarks, used only to describe interoperability.
