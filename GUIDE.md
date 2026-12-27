# cowcat.ai — User Guide

| | |
| --- | --- |
| App version | 0.72.10.50 (dispatcher 0.14.35) |
| Latest release | v0.72.10.50 (alpha) |
| Guide revision | 123 |
| Updated | 2026-12-26 |

## Welcome

cowcat.ai is free software under the GNU General Public License v2.0
(see LICENSE). Third-party components are listed in docs/THIRD-PARTY.md.

cowcat.ai is a lightweight AI workspace for your Mac. It connects to the
models you already have in LM Studio and adds chat, agent tools, deep research,
and smart model routing on top. This guide explains how to use it.

> **Please read first:** cowcat.ai is built mostly by AI agents under human
> direction and may contain mistakes. Watch what it does, review every approval,
> keep backups of important work, and verify its answers before acting on them.

## What you need

- A Mac running macOS 14 or later with Apple silicon (arm64) or Intel
  (x86_64). Both architectures are officially supported; download the release
  archive matching your Mac (see [README](README.md#made-for-macos)).
  LM Studio does not support Intel Macs: on Intel, local models need Ollama,
  llama.cpp, an LM Link / LAN peer, or Gemini.
- Models somewhere reachable: [LM Studio](https://lmstudio.ai) on this Mac, an
  OpenAI-compatible server on your network (Ollama, llama.cpp, vLLM, and
  others), an LM Link peer (requires llmster), Gemini with your own API key, or
  GitHub Copilot models when the `gh` CLI is logged in (`gh auth login`) or
  `GH_TOKEN` / `GITHUB_TOKEN` is set. LM Studio is optional. Copilot is a cloud
  provider: it is blocked while Sensitive mode is on. Only models cowcat.ai can
  call appear: `/chat/completions` models directly, plus the server-side
  **Auto** router on Copilot Free/Student auto-only plans (Auto picks a model
  per session and cowcat.ai speaks both `/chat/completions` and `/responses`).
  Metered and paid-plan models are hidden on those plans so every row shown
  can actually be called.

## Install

The latest published release is
[cowcat.ai v0.72.10.50](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.50).
It is an **alpha pre-release**. The app is signed with the project's stable
development identity and is **not notarized by Apple**; the `.pkg` is unsigned,
so install from the zip. It is intended for evaluation, not important production work.

1. Download the archive for your Mac. Apple silicon: [cowcat.ai-0.72.10.50-arm64.zip](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-arm64.zip),
   [cowcat.ai-0.72.10.50-arm64.pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-arm64.pkg),
   [cowcat.ai-0.72.10.50-arm64.sha256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-arm64.sha256),
   [cowcat.ai-0.72.10.50-arm64.txt](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-arm64.txt).
   Intel: [cowcat.ai-0.72.10.50-x86_64.zip](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-x86_64.zip),
   [cowcat.ai-0.72.10.50-x86_64.pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-x86_64.pkg),
   [cowcat.ai-0.72.10.50-x86_64.sha256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-x86_64.sha256),
   [cowcat.ai-0.72.10.50-x86_64.txt](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.50/cowcat.ai-0.72.10.50-x86_64.txt).
2. Verify the download with
   `shasum -a 256 -c cowcat.ai-0.72.10.50-arm64.sha256` (or the `-x86_64` file).
3. Read the release notes. Only continue if you are comfortable installing
   pre-release software.
4. Extract the ZIP, drag `cowcat.ai.app` to Applications, then launch cowcat.ai.

On first launch macOS will block an app that is not notarized: right-click the
app and choose **Open**, or allow it under **System Settings → Privacy &
Security → Open Anyway**. For the newest development code, build from source
using [docs/DEVELOPING.md](docs/DEVELOPING.md).

## Your first conversation

1. When asked, choose a **workspace folder** — this is where your files and
   conversations live.
2. Open the **model server** panel (the server icon in the top bar).
3. If the server is stopped, start it, then load a model.
4. Pick that model from the **model menu** and start typing.

The model list refreshes automatically when you start the server or load a model.

## Chatting

- The bar under the title reads left to right in the order you choose:
  **machine → chat → model → thinking → tools**.
- The **machine menu** names where the work runs — **This Mac**, a linked
  device, or a remote server — and lists that machine's workspaces, with
  **Add workspace on …** at the end of each machine's submenu.
- The **chat menu**, immediately to its right, shows the open chat's title and
  lists this workspace's chats with a checkmark on the open one. It also holds
  **New chat** (also **File → New Chat**, ⌘N), **Delete this chat…**,
  **Add workspace on …**, and **Show/Hide activity** (⇧⌘A). File → New Window
  (⇧⌘N) opens another window and File → New Tab (⌘T) opens a tab. A machine
  with a single workspace skips the
  middle level instead of making you click through a menu of one.
- The **model menu** groups models by where they live: this Mac, a linked
  device, or a remote server. Cloud models get their own sections — Gemini's
  free tier, and LM Studio cloud models when the server offers them. Because
  the machine menu already names the origin, a model's row shows just the model.
- **Sensitive** is the shield button at the left of the bottom strip, before
  the **PROVIDERS** list — dark muted red at rest, bright lit red with a glow
  while engaged. While it is on, both the
  primary agent and the dispatcher use **This Mac** models or a **fully
  LAN-only** server — a llama-swap box whose every configured address is a
  loopback, private-range, or LAN-only (`.local`, `.lan`, `.home.arpa`) address.
  Every WAN API and WAN model is blocked: Gemini, LM Studio Cloud,
  open-network providers, public endpoints, and **LM Link** (LM Link can relay
  over the internet, so it cannot be proven LAN-only). When the selected model
  runs on the LAN rather than This Mac, the button reads **Sensitive · LAN**
  and the model menu notes it — prompts leave This Mac
  but stay on your local network. A public or LM Link workspace switches to
  This Mac, Data Mining is limited to on-device or LAN-only models and
  workspace sources, and the dispatcher receives `COWCAT_AI_SENSITIVE=1` so no
  dispatcher call can widen the model boundary. Click the button again to turn
  it off. Hover the button for a one-line reminder of what it does.
  The agent's `web_search` tool is disabled while Sensitive is on; shell
  commands you approve (e.g. `curl`) can still reach the internet, and other
  apps or LM Studio itself are unaffected — Sensitive mode is not a firewall.
  GitHub Copilot models are blocked as a WAN provider. See
  [docs/SENSITIVE.md](docs/SENSITIVE.md) for the complete security definition.
- **Single / Dispatch** live in the **thinking menu** under the **EXECUTION**
  heading — both answer “how is this reply produced”, so they sit together in
  one explainable place instead of a bare icon.
  **Single** sends every message to the model you selected. **Dispatch** adds
  delegation: the agent can hand work to the dispatcher — policy-based model
  choice, durable queue, retries — and keep chatting while it runs. The
  dispatcher's policy and its **Dispatcher controls routing** switch live in
  the Dispatcher dashboard (⇧⌘D).
- **LAN dispatcher nodes** share sanitized model information, statistics
  (usage totals, decayed fitness, queue counts) and quality reviews with other
  cowcat.ai dispatchers on the same network, in the background. This is
  SSH-only (no port is opened), LAN-only by construction (a LAN hostname that
  resolves to a LAN address, pinned with relaying disabled; WAN targets are
  refused before any lookup), and never includes prompts, task text,
  workspace labels, notes, API keys or file paths. Inspect with
  `router.py peers status`; choose peers in `config.json` → `lan_peers.hosts`
  (or relay on `~/.ssh/config` LAN aliases); disable with
  `"lan_peers": {"enabled": false}` or `COWCAT_AI_LAN_PEERS=0`.
- The dispatcher's model list can be refreshed on request: ask the assistant
  to update its models (it uses the registry-refresh tool), or run
  `refresh --probe --update-registry` in the dispatcher folder. It adds new
  models, retires ones Google no longer serves, and asks a working free model
  to categorise the additions. Use it occasionally, not every turn.
- The **thinking menu** — the tuxedo cat — sets how much the model reasons
  before answering. The dropdown itself is the cowcat icon (black fur, white
  blaze and muzzle, green eyes), and the cowcat changes as thinking increases:

  | State | Cowcat | Meaning |
  | --- | --- | --- |
  | Auto | plain tuxedo, calm eyes | the model or provider decides |
  | Off | dimmed, closed eyes + Z | asleep (answer immediately) |
  | Low | wink + one amber spark | a quick check |
  | Medium | round glasses + two sparks | balanced |
  | High | glasses + graduation cap + sparks | deepest, slowest |

  The menu is headed **THINKING EFFORT — how long the model reasons**, and each
  row says what it does, so the control explains itself.
- **Send** submits your message; the **↺** resend arrow sits next to it on the
  right and regenerates the last answer, becoming **Stop** while a reply is
  streaming.
- Provider availability is shown by the status dots on the bottom-strip
  provider chips. Each pane has a header line: **Agent mode** with the primary
  model name over the conversation, **Dispatcher** over the protocol trace,
  and **Thinking & tools** over the right-hand activity pane. All three show
  live activity while a reply streams.
- Very long conversations keep the most recent part and show an "earlier context
  trimmed" marker where older messages were dropped.
- The transcript splits into two panes: the **conversation** (with tool
  notices) on the left and streamed **thinking + tool output** on the right.
  In the conversation pane, your messages carry an amber `YOU` label and
  assistant replies carry a complementary-colour `COWCAT` label; both bodies
  are plain text aligned to the same left edge as their label. Each completed
  reply carries a small timestamp and total work-time note, right-justified on
  the far right of the conversation pane under the reply. The
  divider is draggable (double-click to equalize), and each pane has its own
  font size (Settings → General → Appearance, 10–32 pt, remembered).
- Drag files onto the prompt to insert their paths; the input bar shows an
  approximate context estimate ("ctx 3.4k") for the next request.
- ANSI colours from tool and shell output are rendered; other escape sequences
  are stripped. This is a rich text view, not a terminal.

## The Models window

Open it from the **Models** button in the top bar or `⇧⌘L`. It lists every model available to the app:

- **This Mac — available models** — loaded local models first, then the rest of
  the downloaded local LLMs. **Load** a model (with context length, GPU offload,
  and TTL options), **Unload** a loaded one, or **Use** it in this pane.
- **LM Link devices** — each LM Link peer with its **Connected** or
  **Disconnected** state and the models available through it: the models the
  device reports as loaded plus any inventory or running record for that device.
  **Use** switches to that device's workspace and picks the model; **Load** and
  **Unload** go through the LM Link bridge. A peer with nothing loaded shows
  what to do instead of an empty list.
- **Remote endpoints** — configured HTTP workspaces, read-only, managed on
  their own machine.
- A server card with **Start** / **Stop** for the LM Studio server on this Mac,
  plus a filter and a refresh button.

Models are labelled by where they come from: **This Mac**, **LM Link ·
device**, or **Remote endpoint · workspace**.

## Where a model runs

Every model belongs to exactly one provider class — your hardware or a named
hosted provider. Every provider has equal standing; none is lumped into a
catch-all "Provider" class and HF is not treated as a special aggregator class:

| Class | What it is | Cost | Works offline | Who sees your prompt |
| --- | --- | --- | --- | --- |
| **Local** | runs on this Mac | free | yes | nobody else |
| **LAN** | your hardware on a private network: linked peers, self-hosted inference servers, SSH boxes | free | yes | nobody else |
| **Gemini** | Google Gemini API, your key | metered | no | Google |
| **HF** | Hugging Face inference API, your key | metered | no | Hugging Face |
| **GitHub Copilot** | Copilot API through your `gh` login (`gh auth login` or `GH_TOKEN`) | plan-based | no | GitHub |
| **OpenRouter / NVIDIA / Groq / Cerebras / Together / Mistral / DeepInfra** | each provider's API, your key | metered | no | that vendor |
| **LM Studio Cloud** | hosted models served by LM Studio | metered | no | LM Studio |

GitHub Models retired on July 30, 2026; GitHub access is through the first-class
**GitHub Copilot** provider, not a dead open-network endpoint.

The model menu nests as **class → machine/vendor → model**: a section per
provider (Local, LAN, Gemini, HF, OpenRouter, …), a submenu only when a class
holds more than one origin (LAN devices), and leaves that are the model's own
name — no `machine - vendor - model` prefixes. A class with a single origin
names it in the section header instead ("LAN: Mac-mini.lan"). Menu copy
uses colons, never em dashes: "High: deepest, slowest", "Thinking: Auto".

The status strip has one chip per provider — Local, LAN, HF, Gemini, OpenRouter,
NVIDIA, Groq, … — shown when configured or reachable, and the tooltip on a model
row answers the three questions people actually ask: *will it cost me, does it
work offline, is my data safe*. Every provider is listed, dispatched, and
accounted through the same dispatcher path.

Only **Local** and **LAN** may carry real material — see the priority rule on
hosted models.

## Strict bounds (Dispatch on)

Turning **Dispatch** on makes the dispatcher the only way out to a model. No
setting, retry, or fallback calls a provider directly; every call is authorized
first and its cost is booked.

- **Local and LAN are own-hardware tiers.** Models on **This Mac** or on a
  LAN-only host are exempt from every shared limit: no request, token or spend
  cap applies, and their usage never counts against the caps that gate HF or
  other hosted provider models. Only the hardware's own context window, memory
  and throughput bound them. `router.py bounds` prints both tiers as
  **EXEMPT** so the split stays visible.
- **Layered hard caps** live in `~/.cowcat.ai/dispatcher/config.json` under
  `bounds`:
  - **Per-family envelopes:** `daily_requests` (400), `hourly_requests` (80),
    `requests_per_minute` (30), `daily_tokens` (400000) and
    `tokens_per_minute` (250000) apply to each provider family's own usage,
    so one family running hot cannot lock out the others. Optional overrides
    per family live under `families`.
  - **Rolling minute windows:** `requests_per_minute` and
    `tokens_per_minute` brake bursts before they become a daily overrun; the
    refusal carries `retry_after_s`.
  - **Shared spend:** `monthly_spend_usd` (2.00) is one wallet cap across all
    hosted families.
  - **Duplicate loop guard:** identical requests are allowed
    `duplicate_limit` (3) times within `duplicate_window_s` (120); the next
    is refused with `loop_guard` and `retry_after_s`. Requests are compared
    by an opaque payload hash, never by storing the prompt. Set
    `duplicate_limit` to `0` to disable this guard — the one documented
    exception to the rule below.
  A cap of `0` means zero — it never means unlimited (except
  `duplicate_limit: 0`, above). Any cap is enforced on the attempt, before a
  request is sent. Request, rate, spend and loop caps have no disable switch;
  the **daily token cap** is the exception: Settings → Dispatcher → **Daily
  token caps** has an **Enforce daily token caps** master switch plus a toggle
  for each hosted model class (Gemini, Copilot, LM Studio Cloud, HF,
  OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral, DeepInfra, Provider
  and llama-swap). Switching a class off disables its provider `tpd_input` guard
  and strict `daily_tokens` ceiling together; an all-off master preserves the
  per-class choices. Local and LAN stay exempt. From the CLI:
  `router.py bounds --daily-token-cap gemini=off` or `all=off`.
- **What you see when a cap is hit:** the reply fails immediately with the
  dispatcher's own words, e.g. *"Dispatcher refused this call: daily request cap
  reached (12 of 400)"*. Nothing is sent to the model, and no tokens are spent.
- **Check headroom** with `router.py bounds` (or Settings → Dispatcher
  dashboard); it prints each family's day/hour/minute usage against its caps,
  plus global bounded totals and monthly spend.
- **Every call is accounted:** hosted models are executed by the dispatcher;
  LM Studio models are session-managed, so the app asks the dispatcher for a
  short lease first and reports the completion afterwards
  (`log --tokens-only`). An unaccounted call cannot happen.

## Dispatcher dashboard (⇧⌘D)

The dashboard opens with the dispatcher's **role and live mode**: whether chat
is in Single or Dispatch mode, the routing policy (`balanced`, `fastest`,
`cheapest`, `best quality`, `private`, `high stakes`), and switches for
**mobile routing**, **wake models** and **paid models** — the same switches
are also in Settings. Below that it shows Routing today (free-tier quota per
provider), open tasks, the request queue with cancel and retry, the fleet of
workspaces active today, the model blacklist, and actual/notional cost from the
shared ledger.

With routing control on, chat and Data Mining let the dispatcher choose
models; with it off, your selected model leads and only delegated work follows
dispatcher policy.

The dashboard refreshes while it is open. Queued and running jobs carry their
workspace; a workspace sees its own queue, and an operator can inspect the whole
queue with `router.py queue ... --force` or `COWCAT_AI_OPERATOR=1`.

**Wake local models** (Settings, on by default) starts the LM Studio server
when it is down and queries `/v1/models` before the dispatcher acts, so local
and LM Link models are visible and load just in time on first use. The models
from this Mac and connected LM Link devices are indexed for routing
automatically (device-policy exclusions apply). Turn it off
to keep the machine from starting a server on its own.

**Dispatcher behaviour in Settings:**

- **Review finished queue jobs** (on by default) runs a silent second-model
  quality review after each successful queue job and records the rating as
  routing feedback. The same switch also covers the background **interaction
  review**: each chat turn writes a small, bounded local record (request,
  outcome, errors, model), a separate free model (local/LAN only for sensitive
  turns) turns recurring corrections and failures into short *learned
  instructions*, and those instructions plus the Interaction review core rule
  are injected into future agent turns. Turn it off to save model calls and
  tokens; explicit feedback and job outcomes still train routing.
  `COWCAT_AI_INTERACTION_REVIEW=0` disables only the interaction loop.
- **LAN/local timeout** sets the default per-job timeout for models on This Mac
  and the LAN (default one hour; raise it for very slow servers such as a large
  llama-swap model). An explicit per-job timeout still wins.
- **Daily token caps** is a master switch plus per-class toggles. Turn a class
  off (or the master off) to remove only its daily token ceiling; request,
  rate, spend and duplicate-loop bounds stay in force. The Router Dashboard
  labels a switched-off family **daily token cap off**.
- **Code dispatches default to thinking off.** The dispatcher classifies each
  dispatch; code tasks run with the thinking budget set to 0 unless the agent
  explicitly asks for reasoning. Non-code tasks keep the model default.

## Working with the agent

When you give the agent a task, it can read your files, write changes, and run
commands. Every tool call follows the **tool-calling dropdown** (the cat with
the shield badge on the second bar). Nothing is hardcoded on or off by model,
provider or workspace:

- **Automatic**: every tool call, including dispatcher calls, runs without asking.
- **Ask every time**: prompt before every tool call.
- **Model check**: a model reviews each call and asks you if it denies or is unsure.
- **Off**: no tools are offered to the model.

Tools work with every primary model (This Mac, LAN, Gemini, open-network) and
in every workspace. Dispatch mode adds the dispatcher tools so the primary
model can hand external model requests to the dispatcher; dispatched jobs stay
text-only and never call tools themselves. All tool calls come from the primary
model. The primary declares the job types it needs with `dispatcher_plan` (the
dispatcher answers with the models available now), sends sized packets with
`dispatcher_interact`, and ends its turn: when a job finishes a DISPATCHER
completion notice arrives, the primary accepts the data with
`dispatcher_result`, and the user can keep typing while jobs run.

The agent can also **search the web** (`web_search`): it queries the public
web and reads back ranked results with title, URL and snippet. The search is
read-only — the agent cannot open pages or post anything — and results are
treated as untrusted evidence, so verify links before relying on them. While
Sensitive mode is on, `web_search` is blocked because it would leave this Mac.

The agent can also work with **Google Drive** once you connect it in
**Settings → Connectors → Google Drive** (paste a Google Cloud Desktop-app
OAuth client ID and secret, then **Connect**; setup steps are in
[docs/GOOGLE-DRIVE.md](docs/GOOGLE-DRIVE.md)). It can search and list files and
shared drives, read content (Google Docs, Sheets, Slides, and Drawings export
to text), create folders and files, upload text or workspace files, update,
copy, trash/restore, permanently delete, manage sharing permissions, comments,
replies, and revisions, and manage shared drives. Downloads can be saved to
the workspace, uploads and downloads are capped at 100 MiB, and paths stay
inside the workspace. Drive results are treated as untrusted data and carry
sensitive taint: a chat that has read Drive data stays on This Mac or a
LAN-only model (dispatcher delegation is refused for that chat), and while
Sensitive mode is on the Drive tools are blocked. By
default the connector requests the full Drive scope, which can see and change
all files your account can access; Google treats that as a restricted scope
(see the Drive guide for verification and CASA notes).

**Always allow.** The approval card offers *Always allow <tool>*, which
approves the current call and stops future prompts for that tool. Settings
lists always-allowed tools with a Revoke button.

**Tool rounds.** By default the agent stops after eight tool rounds in one
message when it has not produced a final answer. Turn on **Unlimited tool
rounds** in Settings → Tools (or the tool menu) for long multi-file tasks; Stop
still ends the turn.

**Tool calls are hidden by default.** The transcript shows the answer, not the
machinery; turn on **Show tool calls** in the tool menu (or Settings) to see
each call and its result. Approvals always appear, whatever the switch says.

Safety rules:

- `list_dir`, `read_file` and `write_file` only touch files inside your
  workspace folder; paths outside it, and shortcuts that would escape it, are
  blocked. The agent is told the workspace path so it can name the boundary.
- `run_shell` is a normal user shell on this Mac (or the SSH host), starting in
  the workspace folder and **not** confined to it — that is how the agent can
  inspect the rest of your system, including external drives under `/Volumes`,
  when a task needs a path outside the workspace. Approve shell commands with
  that in mind. Commands run up to 120 s by default; the agent can pass
  `timeout_seconds` (up to 600) for builds or full test suites, and
  `COWCAT_AI_SHELL_TIMEOUT` changes the default.
- Approval is default-deny: **Esc** declines, and there is deliberately no
  keyboard shortcut for Approve, so a stray Return cannot approve a call.
- Never approve a command you don't trust.

## Memory

cowcat.ai keeps its memory in one place: `~/Documents/Master-Memory`.

- **Master memory** lives at the root: `MEMORY.md` (the index) and one
  Markdown note per fact. It is shared across workspaces.
- **Workspace memory** lives under `workspaces/<workspace-name>-<hash>/`. Each
  workspace has its own private store, separate from every other workspace.
- **Grants are per workspace and off by default.** A workspace can read and
  search the shared master store only after you grant it: the agent asks once in
  chat, or you manage grants in **Settings → Memory**. A grant opens master
  notes at the root and the workspace's own store — never another workspace's
  store.
- **No unencrypted PII.** The memory write path refuses email addresses, phone
  numbers, government or payment IDs, private keys, API keys, labeled personal
  names, and numbered street addresses. `memory_validate` reports any hits in
  notes, the index, `archive/`, and `polls/`. Sensitive facts belong in the
  Keychain or an encrypted bundle, with only a pointer in memory.
- **Ballots for destructive changes.** Deleting or promoting a note requires a
  poll (`memory_poll`); only an explicit checked `- [x] <slug> — approve` line
  on a matching poll approves it.
- **Settings → Memory** shows the workspace and master store locations, note
  counts, the switch that grants the active workspace access to master memory,
  validation, compaction, and backup/sync actions. Archived notes and polls stay
  under `archive/` and `polls/` inside the memory root.

See [docs/MEMORY.md](docs/MEMORY.md) for the full contract, tools, and write
rules.

## Data Mining

Data Mining answers a multi-step question by planning a set of searches across
your workspace and the web, running a team of worker agents, and writing a
report with citations.

- You review and edit the plan before it runs, and choose 1–8 workers.
- Lead, worker, and verifier models are assigned by ability, and you can change
  each role.
- A source ledger and citation audit check every claim against fetched pages;
  the report and its sources are kept with the research task.
- Runs checkpoint as they go, so an interrupted or long task can resume, and
  follow-up questions reuse the same sources.
- Paid models stay off unless you enable them; per-project paid-token caps are
  hard limits.
- Workers inherit the workspace's standing rules and skill index (AgentContext),
  the same per-request context the chat pane uses.
- A **Priority** picker (normal/high) and an **On-device only** toggle control
  how the dispatcher routes the run. On-device only is unavailable for
  web-scoped runs, because web search leaves this Mac.

## Workspaces

cowcat.ai can switch between different contexts using the workspace menu. The
menu is grouped by the machine that owns each workspace — **THIS MAC**,
**LM LINK** and **REMOTE** — and each row shows its state (models loaded,
online or offline, SSH host) with a checkmark on the active one:

- **This Mac** — models on LM Studio running here, and files in your local folder.
- **Linked devices** — models on another Mac shared through LM Link. Picking a
  device scopes the model menu to that device's loaded models, so switching
  devices really changes where your chat runs. If a device has nothing loaded,
  load a model on it in LM Studio first.
- **Remote servers** — another LM Studio-compatible server on your network.
  Type the address with or without a scheme: public hosts resolve to `https`,
  loopback and private addresses to `http`, and Settings shows what will be
  saved. Servers discovered on the LAN must be explicitly trusted before they
  can receive workspace content.
- **Another Mac over SSH** — browse and edit files, run commands, and use the
  agent on a remote Mac.

Each workspace keeps its own conversation history, so switching never mixes them
up.

### Finding models on the network

**Settings → Models → Find models on the network** scans this Mac and your
LAN for OpenAI-compatible servers on their standard ports — LM Studio (1234),
Ollama (11434), llama.cpp (8080), vLLM (8000), text-generation-webui (5000),
KoboldCpp (5001), Jan (1337). A server counts when `/v1/models` answers with at
least one model, either unauthenticated or with a configured key.

- **Scan** starts by checking which API keys it can use (Gemini, configured
  llama-swap servers, open-network providers) and shows a secret-free summary.
  A server that answers 401/403 is retried through the dispatcher with its
  configured Bearer key, so keyed llama-swap hosts appear too.
- **Run a full scan at launch** (off by default, under the same section) runs
  that whole pass when the app starts: API-key check, local model refresh,
  LM Link peer refresh, and the network scan.
- **Use** turns a result into a trusted remote workspace and switches to it.
  Keyed remote workspaces authenticate through the dispatcher automatically.
  You can also type an address under **Add remote**; a missing scheme is
  resolved for you (`https` for public hosts, `http` for private ones).
- LM Link peers appear in the Workspaces list when `lms`/llmster is installed.
  Without it, the section shows the install requirement:
  `curl -fsSL https://lmstudio.ai/install.sh | bash`, then `lms login` and
  `lms link enable`. llmster is never bundled with cowcat.ai.

## Skills

Skills live permanently in cowcat.ai's own storage directory:

```
~/Library/Application Support/cowcat.ai/skills/<skill-name>/SKILL.md
```

That is the only place cowcat.ai reads skills from, the only place it installs
them, and the only skill path the tool sandbox may open.

**Moving in from LM Studio.** The first launch copies skills in from the folders
you already had — `~/.lmstudio/skills`, LM Studio's bundled set, the old
`~/Documents/cowcat.ai/Skills` library and a workspace's `skills/` — using a
newer-or-absent rule, then writes `.skill-import.json` in the storage directory.
The copy is one-time: after that marker exists, cowcat.ai never reads those
folders again, so a skill you add to LM Studio later is deliberately ignored.
Your originals are never written to or removed; delete them whenever you like.

### Find skills online

**Skills → Find skills…** searches the open web (DuckDuckGo, no account needed)
for `SKILL.md` files and installs one into this workspace's `skills/` folder.

- Only `https://github.com` and `https://raw.githubusercontent.com` are accepted;
  any other host, scheme, suffix look-alike (`github.com.evil…`) or non-`https`
  URL is refused before a request is made.
- A repository link is resolved to its real skill files through GitHub's tree
  API, so a repo that keeps skills in `skills/<name>/SKILL.md` works too.
- Every candidate is fetched with a 12 s timeout and a 256 KB cap, parsed, and
  validated (front-matter name, description, body size). Broken candidates are
  listed as skipped notes instead of being silently dropped.
- A skill whose instructions point at other files (`scripts/x.py`,
  `assets/data.json`) raises a **blocking modal** listing them. Those files are
  never downloaded; approving installs the markdown only, and you are told that
  the extra files are not part of it.
- Installing shows the source URL and the SHA-256 first. A redirect that leaves
  the allowlist is refused, and the download is size-checked before it is read
  into memory. Nothing runs at install
  time, nothing is overwritten silently, and the name becomes the folder name, so
  it must be lowercase-hyphenated.
- Where each skill came from is recorded in `skills/.cowcat.ai-skill-sources.json`
  (URL, hash, timestamp) so an installed file can always be traced.

A downloaded skill is **untrusted text the model will follow**: read it before
you trust it, and remember that skills can contain instructions that ask for
tools.

### Managing skills

Skills add reusable abilities to the agent. Open **Settings → Skills** (or press ⇧⌘K)
to see what's installed and turn skills on or off.

cowcat.ai lists skills from its storage directory only
(`~/Library/Application Support/cowcat.ai/skills`). The list re-scans each time
the manager opens; nothing outside that directory is consulted.

**Importing skills when moving in.** `cowcat.ai --import-skills` copies existing
skills into an installed skill folder when they are newer or not already
present, and never overwrites an installed copy with an older source. This is
part of the workflow move-in; importing is cowcat.ai-native and does not call
LM Studio or LM Link code.

## Markdown viewer (⇧⌘M)

Scans the workspace folder for Markdown files and renders the selected one
read-only with the app's own renderer — handy for reading reports or notes the
agent produced without leaving cowcat.ai.

## Mobile chat (⇧⌘B)

cowcat.ai can serve one workspace to your phone as a narrow, text-only chat over
SSH. It runs on this Mac with the same agent tools, so the phone can read and
edit files, search, and run shell commands in the workspace folder.

1. Turn on **Remote Login** (System Settings → General → Sharing).
2. Open **Mobile chat** (⇧⌘B) and press **Start**. The panel shows the folder,
   the model, and the exact command to copy.
3. From the phone, run the `ssh ...` command shown — or attach locally with
   `screen -r wsk-mobile`.

Good to know:

- Exactly one session exists at a time, system-wide; a lock in `~/.wsk` enforces
  it. Starting again reports the running session instead of creating a second.
- The chat runs in a detached `screen` window, so quitting cowcat.ai does not
  interrupt it.
- Inside the chat, `/help` lists commands (`/model`, `/jobs`, `/thinking`,
  `/paste`, `/undo`); `@mobile` stops the session.
- Shell commands ask for confirmation on the phone unless you answer `always`
  or start the session with `--yes`.
- Dispatcher calls made through the phone client run in **mobile mode**: they
  route for speed and cap output at 700 tokens with a terseness instruction.
  Settings → *Treat dispatcher calls as mobile* applies the same to every
  dispatcher call from this Mac.

## Privacy & security

- Your conversations and files stay on your Mac, in your workspace folder.
- cowcat.ai uses the models already in LM Studio; it does not upload your files
  as part of normal use.
- Cloud models receive the prompts you send. Review prompts before sending
  anything sensitive, and keep backups of important work.
- Use the left-of-bottom-strip **Sensitive** button for sensitive work: it
  keeps the primary agent and the dispatcher on on-device or fully LAN-only
  models and blocks every WAN model and API used by cowcat.ai — Gemini, GitHub
  Copilot, cloud, open-network, LM Link, public endpoints, and llama-swap
  servers with any tunnel or public URL. A LAN model is allowed with a visible
  warning. It also disables the agent's `web_search` tool and Google Drive
  connector, but does not block shell commands you approve, and it is not a
  firewall; read [docs/SENSITIVE.md](docs/SENSITIVE.md).
- Memory is stored separately under `~/Documents/Master-Memory`; workspace
  stores are private to their workspace, and master access is granted per
  workspace. No unencrypted PII is stored in any memory store.

## Troubleshooting

- **"The server won't start"** — open the model server panel and read the error
  banner; often another program is already using the port.
- **"Offline"** — make sure the local server is running and a model is loaded,
  or check the remote server's address.
- **A model is read-only or won't load** — it's probably hosted on another
  device; load or unload it there.
- **Can't connect to another Mac** — make sure that Mac has Remote Login (SSH)
  enabled and your key is set up.
- **Cloud models don't appear** — check that your Gemini key is configured
  in Settings (the dispatcher stores it in a 0600 file outside the app), or that
  `gh auth login` (or `GH_TOKEN` / `GITHUB_TOKEN`) is valid for GitHub Copilot.
  Copilot models your plan cannot call are hidden; the server-side **Auto**
  router covers Free/Student auto-only plans.
- **A local or LAN model times out on a big task** — raise **LAN/local timeout**
  in Settings → Dispatcher, or pass a per-job timeout; hosted jobs keep their
  own default.
- **A long agent task stops after eight tool rounds** — turn on **Unlimited tool
  rounds** in Settings → Tools (or the tool menu).
- **Loading a large model takes a long time** — this is normal; keep the panel
  open to watch progress.
- **Dispatch work seems stuck** — open the Dispatcher dashboard (⇧⌘D) and check the
  queue; entries can be cancelled or retried there, and the protocol trace in
  the right pane shows the last exchanges.
- **"Gatekeeper will not open the pkg"** — right-click the pkg and choose
  **Open**, or approve it under **System Settings → Privacy & Security**.
- **A llama-swap box (JaspurrOS) disappears or times out** — it is JIT: models
  load on demand, and the box may drop off the LAN. cowcat.ai now checks
  reachability accepting a keyed 401 as "alive", promotes the endpoint that last
  worked for two minutes, and if a call drops mid-flight it retries on the other
  path (LAN ⇄ SSH tunnel) and prewarms there. Unloaded is normal, not an error —
  the first call loads the model.
- **A model on a linked device fails, or the dispatcher says "connection
  refused"** — two causes, neither of which is a dead peer. LM Studio may not be
  on the default port 1234 (another app can hold it; cowcat.ai now asks `lms
  server status` and uses the live port), or the peer has disconnected since the
  model was indexed, in which case the dispatcher answers `device_disconnected`
  instead of a bare "invalid model identifier". Reconnect the device, or pick a
  model this Mac can serve.
- **Dispatcher says the key is missing** — set the Gemini key in Settings; it
  is stored by the dispatcher in a 0600 file, outside the app bundle.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘N` | New chat |
| `⇧⌘N` | New window |
| `⌘T` | New tab |
| `⌘,` | Settings |
| `⇧⌘M` | Markdown viewer |
| `⇧⌘K` | Skills manager |
| `⇧⌘L` | Models window (This Mac & LM Link) |
| `⇧⌘B` | Mobile chat |
| `⇧⌘R` | Data Mining |
| `⇧⌘D` | Usage & routing dashboard |
| `⌥⌘/` | Keyboard shortcuts |
| `⌘↩` | Send message |
| `Esc` | Close a window or decline an approval |
| `⇧⌘A` | Show or hide the activity panel |

The bottom strip starts with **Sensitive**, then the **PROVIDERS** tag and one
chip per provider — all providers stay visible, and the strip scrolls
horizontally only when the window is too narrow. The right side groups
**context meter**, **cloud ctx** (the cloud context-limit pulldown:
Auto / 8k / 16k / 32k / 64k / 128k; caps prompt tokens sent to cloud models,
including Copilot models with their own published windows and answer reserves;
local and LAN models are unaffected), **MDL** (memory the loaded models occupy, from
`lms ps`: this Mac first, then `+N GB LAN` for a load on a linked device —
hover for a per-model breakdown); on a narrow window those stats move offside
before any provider chip is lost. On Apple silicon a local load's RAM and VRAM
are the same unified memory, so one number covers both.

## Keyboard and accessibility

cowcat.ai follows the CAST **UDL Guidelines 3.0** and **WCAG 2.2 AA** where those
apply to a desktop chat app. Nothing here needs a configuration flag.

- **One path, in order.** Machine → Chat → Model sits in the bar in the order
  you choose it, with no second copy of any picker below it.
- **Labels and hints.** Every button, menu, field, and pane exposes a VoiceOver
  label, and the main controls add a hint describing the outcome (machine, chat,
  model, thinking effort, tool calling, more actions). Icon-only buttons
  announce a name instead of “button”.
- **State by two channels.** The thinking cat changes shape *and* colour, so the
  effort level is readable with colour-blindness or with VoiceOver off.
- **Text size.** Settings → General → Appearance scales the conversation, dispatcher,
  and activity panes independently (WCAG 1.4.4) from 10 to 32 points.
- **Target size.** Icon controls are at least 24×24 points (WCAG 2.5.8).
- **One type scale, one corner scale.** Every label picks from the same
  six-step monospaced scale (micro, label, body, heading, title) and every
  surface uses one of two radii (chips 6, cards 10), so sheets and the chat
  window read as one product instead of a dozen near-misses.
- **Quiet empty states.** A pane with nothing in it stays empty; the banner
  above it already says what it is, so no "nothing here yet" lines.
- **Colour roles.** Amber is for interactive, active and focused controls and
  the terminal identity; warm off-white carries reading text; status uses the
  dark-tuned `ok`/`warn`/`danger`/`info` tokens. Selection is an amber wash plus
  a 2 px amber edge; separators are decorative, controls use a ≥3:1 border.
- **Transcript style.** Settings → General → Appearance switches between **Soft CRT**
  (warm off-white body, amber headings/links; the default) and **Full amber CRT**
  (the original phosphor body).
- **Tabs.** Settings is split into eight section tabs: **General** (workspace
  folder, workspaces list, appearance), **Models** (model server, network
  discovery, and provider keys — Gemini key entry plus a per-provider key list
  with values masked until **Show key values** is on), **Connectors** (Google
  Drive OAuth client, connect/disconnect), **Dispatcher** (behaviour,
  LAN/local timeout, finished-job reviews, always-allowed tools), **Tools**
  (including **Unlimited tool rounds**), **Skills**, **Memory** (store layout,
  master grant, validation), and **Version**. The Version tab lists the
  cowcat.ai version, build stamp and dispatcher core version, each with a Copy
  button.
- **Contrast.** Body and UI text are at least 4.5:1 on their surface (long-form
  reading text is 7:1 or better). Control borders are at least 3.3:1, so
  controls stay visible without relying on colour alone (WCAG 1.4.3, 1.4.11).
  The separator line is decorative.
- **Status by two channels.** Idle, thinking, waiting for approval, and error
  states differ in icon and wording, not only in colour.
- **Calmer motion.** The activity panel can be hidden (⇧⌘A) when streaming text
  is distracting.

**Manual check.** With VoiceOver (⌘F5), the bar should announce “Machine”,
“Chat”, “Model”, “Thinking effort”, and “Tool calling settings”, each
followed by its hint.

## Revision history

| Guide revision | App revision | Date | Change |
| --- | --- | --- | --- |
| 1 | 0.23.0 | 2026-12-14 | Initial guide covering installation, chat, the model server, workspaces, tools, skills, Markdown, Gemini, privacy, and troubleshooting. |
| 2 | 0.23.1 | 2026-12-14 | Updated pane controls, model-server actions, split panes, status badges, and shortcuts. |
| 3 | 0.24.0 | 2026-12-14 | Added tool controls and Data Mining, and refreshed installation instructions. |
| 4 | 0.25.0 | 2026-12-14 | Added dual version display and HTTPS endpoint handling. |
| 5 | 0.26.0 | 2026-12-15 | Added dispatcher policies, capability context, and the request queue dashboard. |
| 6 | 0.27.0 | 2026-12-15 | Improved linked-device discovery and switching, model-list reliability, cloud model sections, and access to the Single / Dispatch switch. |
| 7 | 0.27.1 | 2026-12-15 | Fixed source-build automation for the separate dispatcher-core dependency. |
| 8 | 0.28.1 | 2026-12-15 | The dispatcher now ships inside the app; setup no longer needs a separate skill folder or checkout, and dispatcher state lives in Application Support. |
| 9 | 0.28.2 | 2026-12-15 | Added the on-request model-registry refresh (tool and CLI) with live probing and model-assisted classification. |
| 10 | 0.34.0 | 2026-12-15 | Self-contained bundled runtime; first-launch check; split panes with per-pane fonts; LM Link load/unload; session deletion; HTTPS endpoint handling. |
| 11 | 0.36.0 | 2026-12-15 | License changed to GPL-2.0-only; third-party notices shipped with the app. |
| 12 | 0.45.0 | 2026-12-16 | Amber phosphor theme, single activity banner, dispatcher protocol trace pane. |
| 13 | 0.45.1 | 2026-12-16 | Dispatcher-owned Gemini key (no Keychain prompts); one support folder. |
| 14 | 0.46.0 | 2026-12-16 | Installer is a pkg on the releases page; cowcat.ai naming throughout. |
| 15 | 0.46.0 | 2026-12-16 | Feature sweep: dispatch delegation, router dashboard, drag-and-drop and context estimate, LAN endpoint trust, always-allow, updated shortcuts. |
| 16 | 0.47.0 | 2026-12-16 | Runs without LM Studio; network discovery on standard ports; LM Link requires llmster. |
| 17 | 0.47.1 | 2026-12-16 | Dispatcher 0.6.5: idempotent quota settlements, durable state saves. |
| 18 | 0.47.2 | 2026-12-16 | Dispatcher 0.6.6: queue wakeups, worker isolation and teardown; duplicate-endpoint fix. |
| 19 | 0.47.3 | 2026-12-16 | Dispatcher 0.6.7: stream tail delivery, watcher fd fix. |
| 20 | 0.47.4 | 2026-12-16 | Wake local models switch: server start + JIT-ready models before dispatch. |
| 21 | 0.47.5 | 2026-12-16 | New amber cat app icon. |
| 22 | 0.47.6 | 2026-12-16 | Dispatcher 0.6.9: local and LM Link models indexed automatically. |
| 23 | 0.47.7 | 2026-12-16 | Readable registry errors; scrollable thinking pane; tighter chrome; self-explaining errors; compact dispatcher protocol (−40 tokens/request). |
| 24 | 0.48.0 | 2026-12-16 | New `web_search` agent tool: public web results (title, URL, snippet), read-only, governed by the tool policy. |
| 25 | 0.49.0 | 2026-12-16 | Mobile chat (⇧⌘B): the SSH/screen workspace chat ships in the app and starts from a pane, with stream-loss and model-selection fixes. |
| 26 | 0.50.0 | 2026-12-16 | Workspace memory and skill index reach every request; mobile chat autosizes to the terminal width instead of a fixed 50 columns. |
| 27 | 0.60.0 | 2026-12-16 | "Buzzwald": dispatcher 0.6.11 mobile mode (fast routing, capped output, terse replies) with an opt-in Mac-wide switch; tool calls hidden by default; mobile client 2.9.2 costs less per turn; import preview fixed. |
| 28 | 0.61.0 | 2026-12-16 | Streaming freeze fixed; reasoning renders coalesced; machine-grouped workspace menu; titled chats; command-bar cleanup (sizes and tools under Settings); Dispatcher dashboard; model-check prefers a secondary reviewer. |
| 29 | 0.62.0 | 2026-12-17 | Dispatcher 0.8.0: schedule/hold verb, explicit privacy domains (this-device/trusted-LAN/wan-allowed) with on-device-only enforcement, priority cost-ladder override, and large-payload `interact` via stdin/prompt-file. |
| 30 | 0.62.1 | 2026-12-18 | Data Mining (formerly Deep Research): panel renamed; role prompts inherit workspace standing rules and skills via AgentContext; Priority picker and On-device-only toggle route through the dispatcher's privacy/priority controls. |
| 31 | 0.70.0 | 2026-12-18 | "If you build it, they will Buzz": dispatcher 0.10.0 metadata routing + embeddings, code-specialty and trusted-LAN llama.cpp hosts; Developer ID signing/notarization tooling; AXHelper TCC persistence; migration fixes. |
| 32 | 0.70.01 | 2026-12-18 | Queue runner graceful SIGTERM/SIGINT shutdown (signal test green); follow-up review fixes (trusted-LAN privacy, migration, metadata refresh, embed cost, pkg signing). |
| 33 | 0.70.01 | 2026-12-18 | Accessibility pass: single Machine → Workspace → Chat scope control; duplicate pane selectors and font menus removed; VoiceOver labels and hints on the main controls; 24×24 targets; 3:1 control borders; collapsible activity (⇧⌘A); ⌘N and ⌘\ shortcuts; this keyboard/accessibility section. |
| 34 | 0.70.01 | 2026-12-18 | Bar reorganized as machine → chat → model → thinking → tools: the machine and chat pickers moved out of the title bar onto the working bar, the model row drops the repeated machine name, and the thinking menu is now a labelled cat whose shape and colour change with the effort level. Dispatch/Single are explicit rows instead of a segmented control that a menu collapsed to one line. |
| 35 | 0.70.01 | 2026-12-18 | Interface normalization: one six-step type scale and one two-step corner scale across every view; one capsule treatment (and one 28 pt icon-button target) reused by the bar and sheets; three-tone text hierarchy; search fields carry the same 3:1 border as other controls; the empty dispatcher and thinking panes no longer print "no dispatcher traffic yet" or a lone end-of-output marker. |
| 36 | 0.70.01 | 2026-12-18 | Strict bounds: Dispatch on makes the dispatcher the only egress. Hard caps (requests/day, requests/hour, tokens/day, spend/month, per-family) with no disable switch; `authorize` leases gate the session-managed LM Studio path and book the request at admission; `log --tokens-only` closes the accounting. This section. |
| 37 | 0.70.01 | 2026-12-18 | Numeric readouts are fixed-column: the context meter, RAM pill and every Routing-today row reserve their digit widths and the quota bar has a fixed track, so a value moving from 9 to 10 (or `1.4k` to `14.3k`) changes the number, never the layout. |
| 38 | 0.70.01 | 2026-12-18 | Model placement is one axis — This Mac / LAN / HF / Provider — after a three-model design review. Menu grouped by class, four status chips, LAN vs Endpoint origin labels, per-model facts tooltip, and a `class` field on every dispatcher model row. "Cloud" and "Remote" retired. |
| 39 | 0.70.01 | 2026-12-18 | LAN fixes: the dispatcher discovers LM Studio's live port (1234 can be taken; 1235 was serving), and local models whose LM Link peer is disconnected are hidden from the list and refused with `device_disconnected` instead of a provider 400. New taxonomy/liveness tests. |
| 40 | 0.70.01 | 2026-12-18 | Local tier made explicit: This Mac models are exempt from strict bounds and excluded from shared request/token/spend aggregates; usage is recorded per class so LAN (same quota family) stays bounded and auditable. Fixture seam for inventory tests. |
| 41 | 0.70.01 | 2026-12-18 | Status strip shows model memory (`MDL`, from `lms ps --json`): local load, linked-device load, and a per-model hover breakdown, with decimal units that match the CLI. Shared compact size formatter keeps MDL and RAM inside fixed widths. |
| 42 | 0.70.01 | 2026-12-18 | JIT + flapping llama-swap: health treats 401/403 as alive, last-good endpoint promoted for 120 s, mid-call failover between LAN and tunnel with prewarm on the new path. |
| 43 | 0.70.01 | 2026-12-18 | Menus tidied: model menu nests class → origin → model with plain model names, single-origin classes named in the header, and all dash-joined labels and em-dash descriptions replaced by colons. |
| 44 | 0.71.0 | 2026-12-18 | "Own the Tier": model taxonomy, strict bounds with local exemption, dispatcher port discovery, peer liveness, JIT llama-swap failover, model-memory pill, tidy menus. Audit: 37/37 gate, 8/8 stress. See docs/release-audit-0.71.0.md. |
| 45 | 0.71.1 | 2026-12-18 | "Read the Manual": installed skills are readable from the tool sandbox (read-only roots, canonicalised), IPv6 LAN ranges, fail-closed `authorize`, llama-swap classification. Dispatcher 0.11.1. |
| 46 | 0.71.1 | 2026-12-18 | Packaging fix: the dist app is notarized and stapled after signing (it was re-signed post-staple, so Gatekeeper refused it), and an app `.zip` ships beside the `.pkg` without an Installer signature. |
| 47 | 0.71.1.1 | 2026-12-18 | Packaging re-release: notarized, stapled app zip is the install path; pkg without an Installer signature kept for when a certificate exists. No app code changed. |
| 48 | 0.71.1.1 | 2026-12-18 | Skill marketplace: open-web search for SKILL.md, host allowlist, size/time caps, validation, confirmation with source + hash, provenance file, workspace-scoped install. |
| 49 | 0.71.1.1 | 2026-12-18 | Skills live in ~/Documents/cowcat.ai/Skills; LM Studio's folders are read-only courtesy with an offered copy; installing a skill that references extra files needs a blocking modal approval. |
| 50 | 0.71.2 | 2026-12-18 | "Bootstrap": skills marketplace (open-web search, GitHub resolution, allowlist, caps, hash + provenance), cowcat.ai skill library in ~/Documents/cowcat.ai/Skills, LM Studio read-only courtesy with an offered copy, blocking modal for secondary files. |
| 51 | 0.71.3 | 2026-12-19 | "Models & Keys" (alpha): API-key-aware network scans, optional full scan at launch, Models window listing This Mac and LM Link available models, keyed remote-workspace auth, pre-rename key-home migration. |
| 52 | 0.71.4 | 2026-12-19 | "Sensitive Mode" (alpha): bottom-centre Sensitive button keeps the dispatcher and primary agent on on-device or fully LAN-only models, with a LAN warning; every WAN API and WAN model (including LM Link) is blocked. Dispatcher 0.12.0. |
| 53 | 0.71.5 | 2026-12-19 | Provider parity: one model class and one bottom-strip chip per provider (Local, LAN, Gemini, HF, OpenRouter, NVIDIA, Groq, …); the dispatcher lists, routes, and reports every provider uniformly, and open-provider chat now calls `openai-call` instead of the Gemini-only `call`. Dispatcher 0.12.1. |
| 54 | 0.71.6 | 2026-12-19 | "Readable UI": default text is 20% larger across the app (terminal windows and output-only traces keep fixed sizes), the Sensitive selector is ~20% larger, and explanatory notes were tightened for technical readers. |
| 55 | 0.71.7 | 2026-12-19 | Composer layout: Sensitive selector moved directly under the message box; version, context and memory grouped on the right of the bottom strip; duplicate bottom-strip Models button removed. |
| 56 | 0.71.8 | 2026-12-19 | Single chat menu: the duplicate far-right ellipsis actions menu was removed and its unique actions folded into the Chat menu. |
| 57 | 0.71.9 | 2026-12-19 | Bottom strip tidy: Sensitive moved left of the provider list with a PROVIDERS tag; chips scroll with a trailing fade; chat bar fits the 980 pt minimum width; status and response action grouped on the right. |
| 58 | 0.71.10 | 2026-12-19 | Removed the top-bar Offline status badge; provider status is on the bottom-strip chips and live activity is in the pane banner. |
| 59 | 0.71.11 | 2026-12-19 | Provider first: all provider chips stay visible with the bottom strip scrolling only when narrow; Sensitive is smaller, darker when idle and brighter when engaged; removed the conversation pane's idle Status line. |
| 60 | 0.71.12 | 2026-12-19 | Agent banner: the empty-chat welcome splash was removed and the conversation pane header now shows Agent mode plus the primary model name. |
| 61 | 0.71.13 | 2026-12-19 | Tuxedo cat icons: black fur, white blaze and muzzle, green eyes across the app icon, app-bar mark, and thinking-effort cat. |
| 62 | 0.71.14 | 2026-12-19 | Sensitive clarity: brief Sensitive button tooltip; new docs/SENSITIVE.md with a strict can/cannot security definition; README/SECURITY pointers and a roadmap note to publish the Sensitive page on GitHub. |
| 63 | 0.71.15 | 2026-12-19 | Cloud context cap: bottom-strip pulldown (Auto / 8k / 16k / 32k / 64k / 128k) caps prompt tokens sent to cloud models by trimming older messages; local/LAN models unaffected; the context meter reflects the active cap. |
| 64 | 0.71.16 | 2026-12-19 | Reviewed palette: wider warm-black surfaces, warm off-white text, amber reserved for interactive/active/focus, dark-tuned status tokens, shape cues on provider chips and context meter, Soft CRT transcript default with Full amber CRT in Settings, Sensitive resting/engaged contrast fix, selection wash + edge, composer double focus ring, app-wide dark appearance. |
| 65 | 0.71.17 | 2026-12-19 | Tidy bar: app RAM chip removed from the bottom strip; resend arrow moved next to Send on the right; thinking dropdown is an icon-only cowcat that gains intelligence (sleeping Z → plain → spark → glasses → graduation cap + sparks). |
| 66 | 0.71.18 | 2026-12-19 | Version tab: removed the bottom-strip version chip; Settings now has General and Version tabs, with app version, build stamp and dispatcher core version (each copyable) on the Version tab. |
| 67 | 0.71.19 | 2026-12-19 | "LAN Nodes": dispatcher nodes on the same LAN share sanitized model information, statistics and reviews in the background over SSH remote-exec only (no port bound, LAN-only targets pinned to a validated LAN IP, WAN refused before lookup). Dispatcher 0.13.0. |
| 68 | 0.71.20 | 2026-12-19 | "Reviewed Layout": top-bar workspace · chat anchor; second bar balanced (scope left, thinking cat + tool settings right, icon-only compact menus when narrow); centered empty-pane cues; clearer pane banner dots; Send active state, hidden resend in empty chat, dimmer placeholder; bottom-strip telemetry/metadata rule. |
| 69 | 0.71.21 | 2026-12-19 | "Tool Cat": tool settings dropdown follows the thinking dropdown conventions — icon-only capsule with a badged tuxedo cat, Toggle rows with 16 pt cat glyphs, CAPS dash section headers, accessibility value naming the current policy. |
| 70 | 0.71.22 | 2026-12-19 | "Dispatch Stays Dispatch": the Dispatch invariant is enforced whenever the primary model changes (session restore, refresh, Sensitive switch), not only in the picker; Sensitive reconciliation is synchronous inside the toggle; turning Sensitive off refreshes the cloud model catalog; entering Sensitive with a non-loopback server URL clears the blocked selection. |
| 71 | 0.71.23 | 2026-12-19 | "Quiet Sensitive, Aligned Menus": Sensitive resting state recessed to a faint rose; all menus use colons instead of em dashes; menu rows aligned (Single/Dispatch cat glyphs, info icons on notes). |
| 72 | 0.71.24 | 2026-12-19 | "Thinking Cowcat": pane banners show a cowcat thinking indicator while streaming (Agent mode banner uses the cat for the current thinking effort) instead of the system spinner. |
| 73 | 0.71.25 | 2026-12-19 | "Settings Size Picker": the Appearance text-size dropdowns update immediately after a selection (each picker observes ChatModel) and show an unexpected stored size instead of a blank control. |
| 74 | 0.72.0 | 2026-12-19 | "Sensitive": Sensitive mode (device or fully LAN-only, WAN blocked), cloud context cap, LAN peer sharing (Dispatcher 0.13.0), per-provider parity, tuxedo-cat identity, reviewed palette and layout, Settings Version tab, dispatch-invariant and HF listing fixes. |
| 75 | 0.72.1 | 2026-12-19 | "Tool Call Parity": removed built-in tool-calling limits (Gemini, open-network and HTTP workspaces get tools; Dispatch never disabled by provider; model check works for any primary); the tool-calling dropdown is the only gate, with a new Off choice; dispatcher tools follow the dropdown; only the primary model calls tools. |
| 76 | 0.72.2 | 2026-12-19 | "Quiet Frame": removed the white focus ring around the message frame (single amber edge); 5 px bottom padding on the pane header bars above each text frame. |
| 77 | 0.72.3 | 2026-12-19 | "Unlinked Panes": Conversation, Dispatcher and Thinking & tools each scroll independently (own position and follow state, own Latest control); short panes no longer detach; session switches start at latest; viewport rasteriser lays out the full document and slices it correctly, keeps bottom-follow aligned, and supports full transcript height. |
| 78 | 0.72.4 | 2026-12-19 | "Under Text": moved the 5 px pane spacing from below the header bars to below each transcript window. |
| 79 | 0.72.5 | 2026-12-19 | "Header Signals": removed the tiny animated cat from the Agent mode bar; Agent mode, Dispatcher and Thinking & tools headers now tint green while thinking, amber while an approval prompt is up, red after an error, and keep the original color when idle. |
| 80 | 0.72.6 | 2026-12-19 | "No Empty Chip": the model RAM chip and its separator are hidden from the bottom strip when no local model is loaded. |
| 81 | 0.72.7 | 2026-12-19 | "Active Cats": pulldown cowcat icons highlight the active setting (dimmed inactive rows, Dispatch badge on the thinking capsule, state icon on Show tool calls). |
| 82 | 0.72.8 | 2026-12-19 | "Input and Output": the conversation marks user input with a YOU label and light accent wash and assistant output with a dim COWCAT label and indented body. |
| 83 | 0.72.9 | 2026-12-19 | "Text Gutter": 6 pt of black space at the top and bottom of each transcript text window (conversation, Dispatcher, Thinking & tools). |
| 84 | 0.72.9.01 | 2026-12-19 | "Held Line": first build on the held 0.72.9 line; version bumps now increment the two-digit build suffix (0.72.9.01, 0.72.9.02, ...). |
| 85 | 0.72.9.02 | 2026-12-19 | "Signature": Gemini tool calls replay `thoughtSignature` (with legacy fallback); Thinking Off maps to `reasoning_effort: none` for LM Studio; send/regenerate re-attach transcript panes to latest. |
| 86 | 0.72.9.10 | 2026-12-19 | "Signature": full published release rolling up 0.72.1 through 0.72.9.02 since v0.72.0. |
| 87 | 0.72.9.11 | 2026-12-19 | "Provider Gates": model chooser uses per-provider submenus and merges dispatcher Local/LAN models (llama-swap and LM Studio registry entries) so LAN models are selectable from any workspace. |
| 88 | 0.72.9.12 | 2026-12-19 | "Keyring": Settings split into section tabs (General, Models, API Keys, Dispatcher, Workspaces, Tools, Version); API Keys tab lists every provider key with values masked by default. |
| 89 | 0.72.9.13 | 2026-12-19 | "Visible Errors": single leading system message for OpenAI-compatible LAN models; failed turns persist and display inline error detail; Sensitive mode blocks WAN provider chips; remote-workspace active chip fix; current-turn tool banner; cloud-ready idle status; label and em-dash cleanup. |
| 90 | 0.72.9.14 | 2026-12-19 | "Timed Replies": unified transcript left alignment and line metrics; YOU/COWCAT use complementary colours; each reply carries a small completion time and total work-time note persisted with the session. |
| 91 | 0.72.9.15 | 2026-12-19 | "Research Lamp": small centered lamp in the second UI row, dark when idle and lit amber while a deep research project is active. |
| 92 | 0.72.9.16 | 2026-12-19 | "Plain Input": removed the highlighted background behind the user's message text; roles are distinguished by the YOU and COWCAT labels alone. |
| 93 | 0.72.9.17 | 2026-12-19 | "Routed Thinking": dispatcher-routed Local/LAN/open models now return and display their reasoning text in the Thinking & tools pane. |
| 94 | 0.72.9.18 | 2026-12-19 | "Right Notes": reply timestamp and total work-time note now right-justified at the far right of the conversation pane. |
| 95 | 0.72.9.19 | 2026-12-19 | "Own Hardware": LAN-only models are exempt from strict bounds like Local; their usage never counts against hosted caps; llama-swap LAN servers classify as LAN on the call path. |
| 96 | 0.72.9.20 | 2026-12-19 | "One Context": model list row stats show context once (loaded context when running, otherwise maximum). |
| 97 | 0.72.9.21 | 2026-12-19 | "Model Copy": Models page says Serving for the server, running for an active loaded model, hides idle/queued-0 noise, and drops "running records" from the explanation text. |
| 98 | 0.72.9.22 | 2026-12-19 | "Free Primary": dispatcher_plan for job types to available models; primary reports job ids and ends its turn; idle watcher delivers DISPATCHER completion notices and wakes push jobs; dispatcher_result waits capped; inject and push delivery enabled. |
| 99 | 0.72.9.23 | 2026-12-20 | "Skills Tab": Skills manager moved from a Tools button and separate sheet into its own Settings tab; ⇧⌘K opens Settings on that tab. |
| 100 | 0.72.9.24 | 2026-12-20 | "Quiet Reviews": the dispatcher (0.14.0) automatically grades every completed queue job's answer with a separate model and records the rating as routing feedback, silently and with no notification. |
| 101 | 0.72.9.25 | 2026-12-20 | "Short Names": chat titles stay at 20 characters or fewer and get one silent AI naming scan after five turns; the chat dropdown shows short titles; model names drop paths, dashes and quant noise and are capped at 20 characters (Qwen4-35B shows as Qwen 4 35b). |
| 102 | 0.72.9.26 | 2026-12-20 | "Lean Path": request budgets charge system prefixes and tool specs before trimming history, small local windows reserve reply room, trimmed chats keep a short original-request anchor, dispatcher results and polls are compact, inbox polling stops when no jobs are in flight, skill summaries cap at 120 characters, and silent job reviews read smaller excerpts (dispatcher 0.14.1). |
| 103 | 0.72.10.06 | 2026-12-20 | In-app master memory: agents reach the shared store through `memory_*` tools; Settings gains a Memory tab (0.72.10.09); memory grants become per workspace and off by default (0.72.10.14). |
| 104 | 0.72.10.21 | 2026-12-24 | Memory rules move into the agent context; `dispatcher_interact` accepts files and memory by reference, `dispatcher_result` returns a compact digest by default, and memory ballot/promotion hardening lands. |
| 105 | 0.72.10.24 | 2026-12-24 | Reliability pass: inline Settings errors, visible eight-round tool-cap stop, honest context budgeting, model-check budget fit, duplicate session ids merge, accessibility identifiers. |
| 106 | 0.72.10.26 | 2026-12-24 | LAN/local models lose the default token cap; Stop cancels routed and LAN calls; Deep Research survives transient provider failures; File menu gains New Chat (⌘N). |
| 107 | 0.72.10.27 | 2026-12-23 | GitHub Copilot models: list and chat through your existing `gh` login; Auto router and Responses API client follow in 0.72.10.29–.30, with plan-incompatible models hidden. |
| 108 | 0.72.10.28 | 2026-12-23 | Layered admission bounds: per-family envelopes, rolling minute windows, and a duplicate loop guard; local and LAN tiers stay exempt. |
| 109 | 0.72.10.32 | 2026-12-24 | Unique, descriptive model names in every dropdown and research role picker (one row per model id). |
| 110 | 0.72.10.33 | 2026-12-24 | Accurate token accounting for session-managed turns; Dispatcher usage page regrouped into one card per model with real allotments only. |
| 111 | 0.72.10.36 | 2026-12-24 | Agent told where tools run (This Mac or SSH), so cloud models can see the system again; `invalid request body` tool-call pairing fixed. |
| 112 | 0.72.10.38 | 2026-12-24 | `run_shell` default timeout raised to 120 s; per-call `timeout_seconds` up to 600 s. |
| 113 | 0.72.10.40 | 2026-12-24 | **Unlimited tool rounds** toggle removes the eight-round per-message cap for long tasks. |
| 114 | 0.72.10.41 | 2026-12-24 | LAN/local sessions get a much longer default timeout (dispatcher 0.14.29); the app stream watchdog no longer kills healthy LAN sessions. |
| 115 | 0.72.10.42 | 2026-12-24 | Dispatcher dashboard updates while open; green pane bars pulse slowly while thinking; built-in agent instructions allow variable verbosity. |
| 116 | 0.72.10.44 | 2026-12-24 | **LAN/local timeout** setting for very slow servers (default one hour); autoswitch recomputes the timeout per location class. |
| 117 | 0.72.10.45 | 2026-12-24 | Code dispatches default to thinking off; `interact`, `queue submit`, and `queue batch` accept explicit thinking controls. |
| 118 | 0.72.10.46 | 2026-12-24 | One Master-Memory root (`~/Documents/Master-Memory`), workspace stores under `workspaces/`, one-time migration, and an unencrypted-PII write guard. |
| 119 | 0.72.10.47 | 2026-12-24 | Review hardening: checked-only ballots, PII-guarded polls/archive, interprocess memory index lock, queue reads scoped to the owning workspace, bounded queue output drain, and the Settings toggle **Review finished queue jobs** (dispatcher 0.14.34). |
| 120 | 0.72.10.48 | 2026-12-26 | Background interaction review updates learned instructions; GitHub Copilot is a first-class dispatcher provider; shared provider contracts gate stream fields and no-redirect keyed HTTP; Gemini schema 400 hardening; mobile `list_dir` hides secrets; per-class daily token-cap switches; dispatcher tests split by domain (dispatcher 0.14.35). |
| 121 | 0.72.10.49 | 2026-12-26 | Intel (x86_64) build support integrated into main; arm64 and x86_64 release artifacts; LM Studio Intel caveat. |
| 122 | 0.72.10.50 | 2026-12-26 | Stabilise the stderr-drain selftest on CI runners (POSIX probe, 10 s wait). |
| 123 | 0.72.10.50 | 2026-12-26 | Intel (x86_64) is an officially supported platform alongside Apple silicon; download the matching architecture archive. |
| 124 | unreleased | 2026-12-27 | Settings → Connectors with Google Drive: native OAuth 2.0 desktop flow, full Drive API v3 model tools, Sensitive-mode block, and the local-only taint rule for Drive-tainted chats. |
