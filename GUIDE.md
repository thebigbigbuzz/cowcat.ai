# cowcat.ai User Guide

| | |
| --- | --- |
| App version | **0.72.10.60** |
| Dispatcher | **0.14.38** |
| Release | [v0.72.10.60 (alpha)](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.60) |
| Updated | 2026-12-30 |

## Welcome

cowcat.ai is a native macOS workspace for chatting with AI models and giving an
agent practical work: inspect a project, edit files, run commands, research a
question, or delegate background jobs. You choose the workspace, model, and
approval policy.

> **Alpha software:** cowcat.ai is built largely by AI agents under human
> direction. Keep backups, review approvals, and verify important answers.
> cowcat.ai is free software under GPL-2.0-only; third-party components are
> listed in [docs/THIRD-PARTY.md](docs/THIRD-PARTY.md).

## Install and set up

### What you need

- **macOS 14 or later** on Apple silicon or Intel.
- At least one reachable model provider:
  - LM Studio on this Mac;
  - an OpenAI-compatible server such as Ollama, llama.cpp, or vLLM;
  - an LM Link peer (requires the user-installed llmster tools);
  - Google Gemini or an enabled open-network provider with your own API key; or
  - GitHub Copilot through an authenticated `gh` CLI or `GH_TOKEN` /
    `GITHUB_TOKEN`.

LM Studio is optional. It does not support Intel Macs, so Intel users need a
compatible local/LAN server, an LM Link peer, or a hosted provider.

### Install

Download the Apple silicon (`arm64`) or Intel (`x86_64`) installer from the
[current release](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.60).
The published `.pkg` and app are Developer ID signed, notarized, and stapled.
Verify the matching `.sha256` file before installing:

```sh
shasum -a 256 -c cowcat.ai-0.72.10.60-arm64.sha256
```

Use the `x86_64` checksum on Intel. Open the package to install cowcat.ai in
`/Applications`.

### Start your first chat

1. Choose a **workspace folder** when prompted. The agent's file tools use this
   folder as their boundary, and its cowcat.ai chat records live here.
2. Open **Model Server** in the sidebar (**⇧⌘L**).
3. Start the server and load a model, or configure a different provider in
   **Settings → Models**.
4. Above the conversation, choose the **machine/workspace**, **chat**, and
   **model**.
5. Type a message and press **⌘Return**.

The model list refreshes after the server starts or a model loads. If no models
appear, see [Troubleshooting](#troubleshooting).

## The main window

![The cowcat.ai main window showing the native sidebar, Project Atlas conversation, dispatcher trace, thinking and tool activity, and composer](docs/images/main.png)

### Sidebar

The sidebar has three sections:

- **Workspace:** select **Chats** to return to the conversation.
- **Tools:** open Model Server, Data Mining, Dispatcher, Skills, Markdown,
  Mobile, or Remote Files. Tool rows open single-instance windows; clicking a
  row again after closing its window reopens it.
- **Status:** control Sensitive mode, inspect provider readiness, see the
  conversation's context estimate, choose a cloud context limit, and view model
  memory when available.

Hide or show the sidebar with **⌃⌘S**.

### Chat controls

The row above the transcript follows the order in which you set up a reply:

1. **Machine/workspace:** choose This Mac, a linked device, a remote endpoint,
   or an SSH host, then one of its workspaces. **Manage workspaces…** opens
   Settings.
2. **Chat:** switch chats, create one, rename or delete the open chat, and show
   or hide activity. Each listed chat also has **Open**, **Rename…**, and
   **Delete…** actions.
3. **Model:** choose the primary model, grouped by provider and origin. When
   the dispatcher knows a hosted model's daily token allowance, a
   green/yellow/red dot summarizes remaining headroom without showing numbers.
4. **Execution and thinking:** the cowcat menu selects **Single** or
   **Dispatch**, then Auto, Off, Low, Medium, or High reasoning. The cat's
   appearance changes with the selected effort.
5. **Tool calling:** choose Automatic, Ask every time, Model check, or Off;
   show tool calls; and allow unlimited tool rounds.

Research and dispatcher job timers appear in this row while work is active.
Hover a timer for its model, provider, and workspace details.

### Chats and drafts

- **⌘N** starts a chat in the window that received the command.
- A new chat is a **window-local draft** until its first message is sent.
  Repeated New Chat commands, new windows, or deleting the open chat do not add
  empty “New Chat” rows. Legacy empty placeholders are hidden and pruned.
- **⇧⌘N** opens another window; **⌘T** opens a tab.
- A manually renamed chat keeps its name when the automatic title scan runs.
- Each workspace keeps its own conversation history.

### Conversation and activity

- The **Agent mode** pane contains your messages, assistant replies, and tool
  notices.
- The **Dispatcher** pane shows the protocol trace when Dispatch is enabled.
- **Thinking & tools** shows reasoning and tool output. Use **⇧⌘A** or the chat
  menu to hide/show the activity column.
- Drag the divider to resize the activity column; double-click it to reset the
  width.
- Select transcript text to copy it, and use **⌘F** to find text in the
  transcript.
- Change conversation, dispatcher, and activity text sizes independently in
  **Settings → General → Appearance**.
- Drag files onto the composer to insert their paths. The composer shows an
  approximate context estimate for the next request.

### Send, stop, and retry

- **⌘Return** sends; **Stop** interrupts a running reply.
- **↺** resends your last message and replaces the previous attempt.
- A failed or stopped turn remains visible, including an `ERROR` block when
  appropriate, but incomplete turns are not sent as successful history later.
  Use **↺** or retype the question to retry it.
- Very long conversations trim older context and show a marker where trimming
  occurred.

## Models and providers

### Provider choices

| Provider | Where prompts run | Account/key |
| --- | --- | --- |
| Local | This Mac | LM Studio or another local compatible server |
| LAN | Your private-network hardware | A trusted compatible endpoint; LM Link requires llmster |
| Google Gemini | Google | Your Gemini API key |
| GitHub Copilot | GitHub | Existing `gh` login or GitHub token |
| LM Studio Cloud | LM Studio | Offered by the connected LM Studio server |
| Hugging Face, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral, DeepInfra | That provider | Your provider key; open-network models must be enabled |

Hosted models require internet access. Local and LAN models can work offline,
subject to the server and network you configure.

### Model Server window

Open **Model Server** in the sidebar or press **⇧⌘L**.

- **This Mac:** start/stop the server, filter models, refresh, load with
  context/GPU/TTL options, unload, or choose **Use**.
- **LM Link devices:** inspect connection state and available models; use,
  load, or unload through the LM Link bridge.
- **Remote endpoints:** see configured HTTP workspaces. Manage them from
  **Settings → General → Workspaces**.

When a model's context length is known, a green/yellow/red dot summarizes the
open chat's remaining context: green below 70% used, yellow from 70% to 90%,
and red at 90% or more.

### Hosted provider keys

1. Open **Settings → Models → Provider API keys**.
2. Choose the provider before pasting its key. Each provider has a separate
   slot, so saving one cannot overwrite another.
3. Choose **Save**. **Clear** removes only the selected provider's key.
4. Under **All API keys**, choose **Refresh** to scan keyed providers. Values
   remain masked unless you enable **Show key values**.

The dispatcher stores keys in an owner-only (`0600`) file under
`~/.cowcat.ai/dispatcher/`; they are not placed in process arguments. Copilot
uses your GitHub login instead of a cowcat.ai key slot.

For open-network providers, also enable **Settings → Dispatcher → Open-network
models**. For Copilot, run `gh auth login` or set `GH_TOKEN` / `GITHUB_TOKEN`.
Models your Copilot plan cannot call are hidden; supported Free/Student plans
can use the server-side **Auto** router.

### Find models on your network

**Settings → Models → Find models on the network** checks common ports for LM
Studio, Ollama, llama.cpp, vLLM, text-generation-webui, KoboldCpp, and Jan. A
server is listed when `/v1/models` responds with a model, using a configured
key when required.

- **Scan** runs on demand.
- **Run a full scan at launch** repeats the key, local-model, LM Link, and LAN
  checks at startup.
- **Use** trusts a discovered server and switches to its workspace.
- **Settings → General → Workspaces → Add remote** accepts a host or URL.
  Private/loopback addresses default to HTTP; public hosts default to HTTPS.

Only connect to servers you trust. A LAN server can see and log the prompts you
send it.

## Sensitive mode

Turn **Sensitive** on in **sidebar → Status**, or use **Settings → Dispatcher →
Sensitive mode: on-device and LAN-only**. The setting persists across launches.

Sensitive mode restricts both the primary agent and dispatcher to:

- models on **This Mac**; or
- a fully LAN-only compatible server whose configured addresses are loopback,
  private/link-local, or recognized LAN names.

It blocks Gemini, Copilot, LM Studio Cloud, open-network providers, public
endpoints, LM Link, web search, Google Drive tools, and web-scoped Data Mining.
When a LAN model is selected, the switch reads **Sensitive · LAN** as a warning
that prompts leave this Mac for another machine on your network.

**Sensitive mode is not a firewall, VPN, sandbox, or encryption system.** It
does not block shell commands you approve, other apps, or LM Studio itself; it
does not encrypt conversations or LAN traffic; and its LAN check is a hostname
policy, not proof of the network path. Read the complete
[Sensitive mode security definition](docs/SENSITIVE.md) before relying on it.

Independently, a chat that has read Google Drive data is permanently restricted
to on-device or LAN-only models, even when Sensitive mode is off.

## Let the agent use tools

The **tool-calling** menu controls every tool call:

| Policy | Behavior |
| --- | --- |
| **Automatic** | Run tools without asking, including dispatcher calls |
| **Ask every time** | Show an approval request before each call |
| **Model check** | A model reviews each call; denial or uncertainty asks you |
| **Off** | Do not offer tools to the model |

Approval is default-deny: **Esc** declines, and plain Return does not approve a
router approval. **Always allow** approves the current call and future calls to
that tool; revoke these grants under **Settings → Dispatcher → Always-allowed
tools**.

Safety boundaries:

- `list_dir`, `read_file`, and `write_file` resolve paths and symlinks inside
  the active workspace and reject escapes.
- `run_shell` starts in the workspace but is a normal user shell, **not** a
  sandbox. It can reach other folders and the network, locally or on an SSH
  host. Never approve a command you do not trust.
- Shell commands default to a 300-second timeout; a call can request up to 600
  seconds.
- The agent stops after eight tool rounds without a final answer unless
  **Unlimited tool rounds** is enabled in the tool menu or **Settings → Tools**.
- Tool calls are hidden by default. Enable **Show tool calls** to inspect them;
  approval requests always appear.
- `web_search` returns public search results only and is blocked in Sensitive
  mode. Treat results as untrusted evidence.

## Dispatcher and background work

Use **Single** when the selected primary model should do everything itself.
Use **Dispatch** when it may delegate independent subtasks to the dispatcher.
The primary model still owns the conversation and all agent tool calls;
dispatched jobs are text-only and do not call tools themselves.

Open the **Dispatcher** dashboard from the sidebar or with **⇧⌘D** to:

- choose **Single model** or **Dispatcher** and a routing policy;
- control Mobile routing, Wake models, and Paid routing;
- inspect provider usage, open tasks, the durable queue, active workspaces,
  blacklisted models, and cost;
- cancel or retry queued work.

![Dispatcher dashboard with routing controls, local and LAN usage, queue history, workspace totals, and cost](docs/images/router.png)

### Limits and quotas

- **There is no hourly request cap.** Hourly counts remain visible for
  information only.
- Hosted provider families still have daily request, rolling per-minute
  request/token, daily token, shared monthly spend, and duplicate-loop limits.
- Local and LAN models are exempt from shared hosted caps.
- **Settings → Dispatcher → Daily token caps** can disable daily token limits
  globally or per hosted class. Request, rate, spend, and loop limits remain.
- A refusal happens before the provider is called. Per-minute interactive
  Gemini limits can wait for the next slot; daily exhaustion fails immediately.
- `router.py bounds` reports caps and headroom for CLI users. Local and LAN are
  marked **EXEMPT**.

See [What is the Dispatcher?](docs/WHAT-IS-THE-DISPATCHER.md) for the routing
lifecycle, privacy domains, autoswitch, and queue behavior.

### Dispatcher settings

**Settings → Dispatcher** includes:

- **Wake local models before dispatch** — start LM Studio and refresh local/LM
  Link inventory before routing.
- **Treat dispatcher calls as mobile** — latency-biased routing, terse output,
  and a 700-token output cap.
- **LAN/local timeout** — a long default for slow own-hardware jobs; an explicit
  job timeout wins.
- **Review finished queue jobs** — optional second-model quality review. This
  also controls background interaction review, which learns bounded standing
  instructions from recurring corrections.
- **Daily token caps**, **Open-network models**, **Sensitive mode**, and
  **Always-allowed tools**.

Code dispatches default to thinking off unless reasoning is explicitly
requested.

## Data Mining

Open **Data Mining** from the sidebar or press **⇧⌘R**. Use it for a question
that needs several workspace or public-web sources.

1. Describe the question and create a plan.
2. Review or edit the plan, choose 1–8 workers, and inspect the lead, worker,
   and verifier model assignments.
3. Approve the run. Watch source collection and activity as checkpoints save.
4. Read the report, inspect its source ledger and citation audit, copy it, or
   reveal it in Finder.

![A completed Project Atlas Data Mining task with two workspace sources, activity, and a cited launch-readiness report](docs/images/research.png)

Runs can resume after interruption, and follow-up questions reuse their
sources. Paid models stay off unless allowed. **On-device only** restricts
routing; it is unavailable for web-scoped runs because web access leaves the
Mac. Sensitive mode limits research to workspace sources and local/LAN models.

## Workspaces

The machine/workspace menu groups workspaces by where they run:

- **This Mac:** local project folders and local model serving.
- **LM Link devices:** models and workspaces associated with a linked peer.
- **Remote servers:** trusted OpenAI-compatible HTTP endpoints.
- **SSH hosts:** browse/edit files and run agent tools on another Mac while the
  selected model remains available through the configured model path.

Manage local, remote, and SSH workspaces in **Settings → General → Workspaces**.
SSH requires Remote Login and working SSH authentication on the target. Each
workspace has separate chats and private workspace memory.

## Memory

cowcat.ai stores memory under `~/Documents/Master-Memory`:

- master notes and `MEMORY.md` at the root;
- one private store per workspace under `workspaces/<name>-<hash>/`.

Open **Settings → Connectors → Workspace memory** to:

- reveal the workspace store;
- enable **Allow this workspace** for shared master memory;
- inspect master notes and review dates;
- validate, view a compaction report, or use configured backup/sync actions.

Master access is off per workspace until granted. The agent may also ask in
chat when a master-memory tool needs it. A grant never opens another
workspace's private store.

Memory is plain Markdown, not encrypted storage. The write path rejects common
unencrypted PII and credential shapes, and destructive promotion/deletion uses
an explicit ballot. See [docs/MEMORY.md](docs/MEMORY.md) for the complete
contract.

## Skills

Skills are reusable instructions the agent can apply. Open the standalone
manager from **sidebar → Skills**, or open **Settings → Skills** with **⇧⌘K**.

![Skills manager showing three fictional Project Atlas skills, invocation toggles, a relative skill path, and populated JSON settings](docs/images/skills.png)

The app-owned library is:

```text
~/Library/Application Support/cowcat.ai/skills/<skill-name>/SKILL.md
```

The manager shows app-owned paths relative to that library, loads the selected
skill's settings editor, validates JSON before saving, and lets you enable or
disable invocation options.

**Find skills…** searches for public `SKILL.md` files. Only HTTPS GitHub and
`raw.githubusercontent.com` sources are accepted. Review the source URL and
SHA-256 before installing. Referenced secondary files are not downloaded; a
blocking review tells you when a skill expects them. Downloaded skills are
untrusted instructions—read them before enabling them.

On first launch, cowcat.ai can copy skills from legacy LM Studio and cowcat.ai
locations using a newer-or-absent rule. After that one-time import, only the
app-owned library is read.

## More tools

### Markdown viewer — ⇧⌘M

Browse Markdown files in the workspace and read them with the app's shared
Markdown renderer. The viewer is read-only.

### Mobile chat — ⇧⌘B

Serve one workspace to a phone as a text-only SSH chat:

1. Enable **System Settings → General → Sharing → Remote Login**.
2. Open **Mobile**, choose **Start**, and copy the shown SSH command to the
   phone.

One detached `screen` session runs at a time and survives quitting cowcat.ai.
Use `/help` inside the session for commands. Shell commands require confirmation
unless you explicitly choose otherwise. Mobile dispatcher calls use faster,
terser routing with a 700-token output cap.

### Remote Files

Open **Remote Files** from the sidebar or **Settings → Tools** while an SSH
workspace is active. It provides remote workspace file access without mixing
those files into a local workspace.

### Google Drive

Connect Google Drive under **Settings → Connectors → Google Drive** with your
own Google Cloud **Desktop app** OAuth client. The model can then use Drive
files, shared drives, permissions, comments, replies, and revisions through the
same approval policy as other tools.

Drive is opt-in and requests the full Drive scope. Tokens live in the login
Keychain; transfers are capped at 100 MiB; workspace download/upload paths are
sandboxed. Sensitive mode blocks Drive, and reading Drive data pins the chat to
local/LAN models. See the [Google Drive setup and safety guide](docs/GOOGLE-DRIVE.md).

## Settings reference

| Tab | What you can do |
| --- | --- |
| **General** | Choose/reveal the workspace; adjust fonts, pane sizes, and transcript theme; manage local, remote, and SSH workspaces; copy app, build, and dispatcher versions |
| **Models** | Set the compatible server URL; save and inspect provider keys; refresh provider catalogs; discover LAN models |
| **Connectors** | Configure Google Drive; manage workspace/master memory, validation, compaction, backup, and sync |
| **Dispatcher** | Configure wake/mobile behavior, LAN timeouts, reviews, daily token caps, open-network models, Sensitive mode, and always-allowed tools |
| **Tools** | Open Markdown, keyboard shortcuts, and Remote Files; enable unlimited tool rounds |
| **Skills** | Manage installed skills and their invocation/settings |

![Settings General tab with workspace, appearance, workspace management, version information, and visible Cancel and Save buttons](docs/images/settings.png)

**Cancel** discards unsaved server/workspace drafts. **Save & Reconnect**
applies the server URL; the Connectors tab uses **Done** because connector and
memory controls have their own actions. Settings remembers the last-used tab.

## Privacy and security

- No cowcat.ai account or telemetry is required.
- Local/LAN prompts go to your chosen hardware; hosted prompts go to that
  provider. Research, web search, and connectors make the external requests
  their features require.
- Chat transcripts are plaintext JSON in the workspace's `.cowcat.ai` folder.
- Memory is plain Markdown under `~/Documents/Master-Memory` with per-workspace
  master grants and PII/credential write checks.
- Provider keys live in the dispatcher's owner-only config. Google Drive tokens
  live in the Keychain. Copilot uses your GitHub login.
- Agent file tools are workspace-sandboxed; shell commands are not. Review
  approvals and keep backups.

See [SECURITY.md](SECURITY.md) for scope and private vulnerability reporting.

## Troubleshooting

### No models appear

- Open **Model Server** and confirm the server is running and a model is loaded.
- Choose **Refresh** in Settings → Models or reopen the model menu.
- For a remote server, verify its `/v1` URL and that it is reachable.
- For Gemini/open-network providers, select the correct provider in **Settings
  → Models**, save its key, then choose **Refresh** under **All API keys**.
- For open-network providers, enable **Settings → Dispatcher → Open-network
  models**.
- For Copilot, check `gh auth status` or your GitHub token. Unsupported plan
  models are intentionally hidden.

### The local server will not start

Read the error in Model Server. Another process may already use the configured
port. Check the server URL under **Settings → Models** and the LM Studio `lms`
CLI installation.

### A linked or remote model fails

Reconnect the peer or check the endpoint. LM Studio may be using a non-default
port; cowcat.ai asks `lms server status` for the live port. A disconnected peer
is not an empty model list—reconnect it or choose a model available on This Mac.

### A local or LAN job times out

Raise **Settings → Dispatcher → LAN/local timeout** for slow servers. An
explicit per-job timeout takes precedence.

### Gemini pauses or reports a rate limit

Interactive requests can wait for a rolling per-minute window and show the wait
in chat. Daily exhaustion still fails immediately. Wait, shorten the task, or
choose another model. There is no local hourly request cap; hourly usage is
informational only.

### A hosted provider runs out of credits

cowcat.ai retries the turn once on an eligible free, local, or LAN model and
shows a notice. Sensitive mode keeps that fallback local/LAN-only. Top up the
provider or choose another model if you need a specific hosted model.

### Dispatch work seems stuck

Open **Dispatcher** (**⇧⌘D**) and inspect the queue. Retry or cancel jobs there,
and inspect the chat's Dispatcher pane for the latest protocol exchange.

### A long agent task stops after eight rounds

Enable **Unlimited tool rounds** in the tool-calling menu or **Settings →
Tools**. Stop remains available.

### Memory says the workspace is not allowed

Open **Settings → Connectors → Workspace memory** and enable **Allow this
workspace**, or approve the in-chat request. Workspace-private memory does not
need this grant.

### Settings or a tool does not look right

Update to the current release. Settings has six tabs and opens with **⌘,**;
long-lived tools open from the sidebar. Version and build details are under
**Settings → General → Version** and have Copy buttons for bug reports.

### Gatekeeper blocks a locally built app

Published packages are signed, notarized, and stapled; verify the checksum and
re-download if necessary. For your own unsigned/local build, right-click and
choose **Open**, or review **System Settings → Privacy & Security**.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| **⌘N** | New chat in the current window |
| **⇧⌘N** | New window |
| **⌘T** | New tab |
| **⌘W** | Close window |
| **⌃⌘S** | Toggle sidebar |
| **⌘,** | Settings |
| **⇧⌘L** | Model Server |
| **⇧⌘R** | Data Mining |
| **⇧⌘D** | Dispatcher dashboard |
| **⇧⌘K** | Settings → Skills |
| **⇧⌘M** | Markdown viewer |
| **⇧⌘B** | Mobile chat |
| **⇧⌘A** | Show/hide activity |
| **⌥⌘/** | Keyboard shortcuts |
| **⌘Return** | Send message |
| **⌘F** | Find in transcript |
| **Esc** | Close a window or decline an approval |

## Accessibility

cowcat.ai uses native window chrome, a NavigationSplitView sidebar, standard
Settings and tool windows, visible keyboard focus, labeled controls, status
icons plus text/shape cues, and transcript selection/copy/find/VoiceOver
support. Conversation, dispatcher, and activity text sizes are independently
adjustable from 10 to 32 pt. Chrome follows system Light/Dark appearance,
Increase Contrast, and Reduce Transparency; the transcript theme is chosen in
Settings.

The requirement matrix and current automated/manual evidence are in
[docs/UI-REQUIREMENTS.md](docs/UI-REQUIREMENTS.md) and
[docs/ui-compliance-evidence.md](docs/ui-compliance-evidence.md). Pending manual
checks are identified there rather than implied to have passed.

---

This guide describes **cowcat.ai 0.72.10.60** with dispatcher **0.14.38**.
Earlier revisions are available in Git history and release notes.
