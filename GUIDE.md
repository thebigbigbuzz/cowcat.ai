# cowcat.ai — User Guide

| | |
| --- | --- |
| App version | 0.72.10.60 (dispatcher 0.14.38) |
| Latest release | v0.72.10.60 (alpha) |
| Updated | 2026-12-30 |

## Welcome

cowcat.ai is free software under the GNU General Public License v2.0
(see LICENSE). Third-party components are listed in docs/THIRD-PARTY.md.

cowcat.ai is a lightweight AI workspace for your Mac. It connects to the
models you already have in LM Studio and adds chat, agent tools, deep research,
and smart model routing on top. This guide explains how to use it.

> **Please read first:** cowcat.ai is built mostly by AI agents under human
> direction and may contain mistakes. Watch what it does, review every approval,
> keep backups of important work, and verify its answers before acting on them.

### Highlights

- **No hourly request cap.** Hosted provider families are no longer capped at
  80 requests per hour; hourly counts are informational only. Daily request,
  per-minute rate, token, spend and loop-guard caps still apply.
- **No more empty “New Chat” rows.** A new chat stays a window-local draft
  until its first message is sent, so repeated **New chat** or extra windows
  no longer pile up blank entries. Legacy empty placeholders are pruned.
- **Settings opens from every entry point again.** **Manage workspaces…**,
  **Skills…** (⇧⌘K), and the Settings tool buttons work again, and drafts
  discard on Cancel/Done.
- **Each provider key has its own slot.** In **Settings → Models**, choose the
  provider (Google Gemini, DeepInfra, Hugging Face, OpenRouter, NVIDIA, Groq,
  Cerebras, Together, Mistral, or a llama-swap server) before pasting its key.
  Saving a DeepInfra key no longer replaces your Gemini key, and **Clear**
  removes only the selected provider's key. The status line names the chosen
  provider.
- **Rename any chat.** Give a chat a name of your own from the chat menu or
  the chat list — pick **Rename this chat…** or **Rename…** — and the name you
  choose is kept even when the automatic title scan runs later.
- **Remaining-token traffic light.** The model menu shows a small
  green/yellow/red dot for your remaining daily token quota (no numbers), and
  the Models window shows the same kind of dot for how much context the open
  chat has left. See [Chatting](#chatting).
- **Longer default command timeout.** Shell commands run up to 300 s (five
  minutes) by default, up from 120 s, so builds and full test suites finish
  without asking for more time. The agent can still pass `timeout_seconds`
  (up to 600 s).
- **Failed turns are no longer answered later, out of order.** If a message
  fails, is stopped, or is interrupted mid-task, it stays visible in the
  transcript as a red `ERROR` block, but it is left out of the history sent to
  the model on later messages. Press **↺** to try it again. See
  [When a message fails or you stop it](#when-a-message-fails-or-you-stop-it).
- **Free-tier Gemini chats wait instead of failing.** When a multi-step turn
  reaches Gemini's per-minute limit, the chat waits for the next slot and shows
  the wait in the status line.
- **Cloud credit fallback.** If a hosted provider runs out of credits, the turn
  retries once on a free, local, or LAN model with a visible `NOTICE`.
- **Google Drive connector** (since v0.72.10.51): connect your own Google Cloud
  OAuth client in **Settings → Connectors** to give the model full access to
  your Drive. See [docs/GOOGLE-DRIVE.md](docs/GOOGLE-DRIVE.md).

Full details are in the release notes and [CHANGELOG.md](CHANGELOG.md).

## What you need

- A Mac running macOS 14 or later with Apple silicon (arm64) or Intel
  (x86_64). Both architectures are officially supported; download the release
  archive matching your Mac (see [README](README.md#made-for-macos)).
  LM Studio does not support Intel Macs: on Intel, local models need Ollama,
  llama.cpp, an LM Link / LAN peer, or Gemini.
- Models somewhere reachable: [LM Studio](https://lmstudio.ai) on this Mac, an
  OpenAI-compatible server on your network (Ollama, llama.cpp, vLLM, and
  others), an LM Link peer (requires llmster), Gemini or an enabled open-network
  provider (Hugging Face, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral,
  DeepInfra) with your own API key, or GitHub Copilot models when the `gh` CLI
  is logged in (`gh auth login`) or `GH_TOKEN` / `GITHUB_TOKEN` is set. LM
  Studio is optional. Copilot and the open-network providers are cloud
  providers: they are blocked while Sensitive mode is on. Only models cowcat.ai can
  call appear: `/chat/completions` models directly, plus the server-side
  **Auto** router on Copilot Free/Student auto-only plans (Auto picks a model
  per session and cowcat.ai speaks both `/chat/completions` and `/responses`).
  Metered and paid-plan models are hidden on those plans so every row shown
  can actually be called.

## Install

The latest published release is
[cowcat.ai v0.72.10.60](https://github.com/thebigbigbuzz/cowcat.ai/releases/tag/v0.72.10.60).
It is an **alpha pre-release**. Both `.pkg` installers are signed with the
project's Developer ID certificates (**Developer ID Application** for
`cowcat.ai.app`, **Developer ID Installer** for the package), notarized by Apple,
and stapled. It is intended for evaluation, not important production work.

1. Download the installer for your Mac. Apple silicon: [cowcat.ai-0.72.10.60-arm64.pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-arm64.pkg),
   [cowcat.ai-0.72.10.60-arm64.sha256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-arm64.sha256),
   [cowcat.ai-0.72.10.60-arm64.txt](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-arm64.txt).
   Intel: [cowcat.ai-0.72.10.60-x86_64.pkg](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-x86_64.pkg),
   [cowcat.ai-0.72.10.60-x86_64.sha256](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-x86_64.sha256),
   [cowcat.ai-0.72.10.60-x86_64.txt](https://github.com/thebigbigbuzz/cowcat.ai/releases/download/v0.72.10.60/cowcat.ai-0.72.10.60-x86_64.txt).
2. Verify the download with
   `shasum -a 256 -c cowcat.ai-0.72.10.60-arm64.sha256` (or the `-x86_64` file).
3. Read the release notes. Only continue if you are comfortable installing
   pre-release software.
4. Double-click the `.pkg` to install `cowcat.ai.app` in `/Applications`, then
   launch cowcat.ai. Gatekeeper verifies the signed, notarized, and stapled
   installer and app, so no bypass is needed.

For the newest development code, build from source using
[docs/DEVELOPING.md](docs/DEVELOPING.md).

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
  **New chat** (also **File → New Chat**, ⌘N), **Rename this chat…**,
  **Delete this chat…**, **Add workspace on …**, and **Show/Hide activity**
  (⇧⌘A). Each chat row in the list has its own **Open**, **Rename…**, and
  **Delete…** items. A renamed chat keeps its name — the automatic title scan
  will not overwrite it. Starting a new chat creates a blank draft in the
  window; it joins the chat list only after you send the first message, so
  repeated **New chat** or extra windows never pile up empty **New Chat**
  rows. File → New Window
  (⇧⌘N) opens another window and File → New Tab (⌘T) opens a tab. A machine
  with a single workspace skips the
  middle level instead of making you click through a menu of one.
- The **model menu** groups models by where they live: this Mac, a linked
  device, or a remote server. Cloud models get their own sections — Gemini's
  free tier, GitHub Copilot models (including the server-side **Auto** router),
  LM Studio Cloud when the server offers it, and any enabled open-network
  provider. Because the machine menu already names the origin, a model's row
  shows just the model. When the dispatcher reports a daily token quota for a
  model family, its row also shows a small **green/yellow/red dot** for how
  much of today's input-token allowance is left: green at 50% or more left,
  yellow from 20% to 50%, red below 20% or once the daily request limit is
  used up. The same dot appears on the provider submenu and next to the
  selected model. There are no numbers, and models without quota data show
  no dot.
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
  The agent's `web_search` tool and Google Drive connector are disabled while
  Sensitive is on; shell commands you approve (e.g. `curl`) can still reach the
  internet, and other apps or LM Studio itself are unaffected — Sensitive mode
  is not a firewall. GitHub Copilot models are blocked as a WAN provider. See
  [docs/SENSITIVE.md](docs/SENSITIVE.md) for the complete security definition.
- **Single / Dispatch** live in the **thinking menu** under the **EXECUTION**
  heading — both answer “how is this reply produced”, so they sit together in
  one explainable place instead of a bare icon.
  **Single** sends every message to the model you selected. **Dispatch** adds
  delegation: the agent can hand work to the dispatcher — policy-based model
  choice, durable queue, retries — and keep chatting while it runs. The
  dispatcher's policy and the matching **Protocol** picker (**Single model** /
  **Dispatcher**) live in the Dispatcher dashboard (⇧⌘D).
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
  right re-sends your last message — it clears the last reply, if any, and asks
  again, which is also how you retry a failed message — becoming **Stop**
  while a reply is streaming.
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

### When a message fails or you stop it

- A failed reply appears in the transcript as a red `ERROR` block; your message
  stays above it. If you press **Stop**, whatever was already written stays
  visible. Neither is a lost message.
- Only **completed** turns — your question plus a finished answer — are sent to
  the model as history. A failed, stopped, or interrupted turn stays visible in
  the transcript but is left out of later requests, so an old failed question
  is never answered out of order in the middle of a later reply.
- To try the failed message again, press **↺** (resend). It re-sends your last
  message and clears the failed attempt. If you type a new message instead
  (for example, "try again"), the failed text is not included — retype it or
  use **↺**.
- Dispatcher notices still appear in the order they arrive, and a notice wake
  does not bring a failed question back.

## The Models window

Open it from the **Models** button in the top bar or `⇧⌘L`. It lists this Mac's
local models, LM Link devices, and remote endpoints; Gemini, Copilot, and
open-network models are chosen from the **model menu** instead:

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
device**, or **Remote endpoint · workspace**. When a model's context length
is known, its row also shows a small **green/yellow/red dot** for how much
context the open chat has left: green below 70% used, yellow from 70% to 90%,
and red at 90% or more (the same thresholds as the context meter). No dot is
shown when the context length is unknown.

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

The status strip has one chip per provider class — Local, LAN, Gemini, Copilot,
LM Studio Cloud, and each open-network provider (Hugging Face, OpenRouter,
NVIDIA, Groq, Cerebras, Together, Mistral, DeepInfra). A provider appears once
it is configured, reachable, or has models, and visible chips are never dropped
or truncated. The tooltip on a model row answers the three questions people
actually ask: *will it cost me, does it work offline, is my data safe*. Every
provider is listed, dispatched, and accounted through the same dispatcher
path.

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
  - **Per-family envelopes:** `daily_requests` (400),
    `requests_per_minute` (30), `daily_tokens` (400000) and
    `tokens_per_minute` (250000) apply to each provider family's own usage,
    so one family running hot cannot lock out the others. Optional overrides
    per family live under `families`. Hourly request counts are shown for
    visibility only and are never capped.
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
  dashboard); it prints each family's day/minute usage against its caps,
  its hourly count (informational, uncapped), plus global bounded totals and
  monthly spend.
- **Every call is accounted:** hosted models are executed by the dispatcher;
  LM Studio models are session-managed, so the app asks the dispatcher for a
  short lease first and reports the completion afterwards
  (`log --tokens-only`). An unaccounted call cannot happen.

## Dispatcher dashboard (⇧⌘D)

The dashboard opens with the dispatcher's **role and live mode**: whether chat
is in Single or Dispatch mode, the routing policy (`balanced`, `fastest`,
`cheapest`, `best quality`, `private`, `high stakes`), and switches for
**Mobile routing**, **Wake models**, and **Paid**. Mobile routing and Wake
models are also in Settings → Dispatcher; **Paid** is a machine-wide switch
shown only here. Below that it shows Routing today (free-tier quota per
provider), open tasks, the request queue with cancel and retry, the fleet of
workspaces active today, the model blacklist, and actual/notional cost from the
shared ledger.

With **Dispatcher** selected, chat and Data Mining let the dispatcher choose
models; with **Single model**, your selected model leads and only delegated
work follows dispatcher policy.

The dashboard refreshes while it is open. Queued and running jobs carry their
workspace; a workspace sees its own queue, and an operator can inspect the whole
queue with `router.py queue ... --force` or `COWCAT_AI_OPERATOR=1`.

**Wake local models before dispatch** (Settings → Dispatcher, on by default)
starts the LM Studio server when it is down and queries `/v1/models` before the
dispatcher acts, so local and LM Link models are visible and load just in time
on first use. The models from this Mac and connected LM Link devices are
indexed for routing automatically (device-policy exclusions apply). Turn it off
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
  rate, spend and duplicate-loop bounds stay in force. The Dispatcher dashboard
  labels a switched-off family **daily token cap off**.
- **Open-network models** (off by default) enables the keyed open-network
  endpoints: Hugging Face, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral,
  and DeepInfra. A configured key is also required.
- **Sensitive mode: on-device and LAN-only** is the same persisted switch as
  the bottom-strip button; enabling it here restricts the app and dispatcher to
  This Mac and fully LAN-only servers.
- **Always-allowed tools** lists every tool granted *Always allow*, each with a
  Revoke button.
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
Sensitive mode is on the Drive tools are blocked. The connector requests the
full Drive scope, which can see and change all files your account can access;
Google treats that as a restricted scope (see the Drive guide for verification
and CASA notes).

**Always allow.** The approval card offers *Always allow <tool>*, which
approves the current call and stops future prompts for that tool. Settings
lists always-allowed tools with a Revoke button.

**Tool rounds.** By default the agent stops after eight tool rounds in one
message when it has not produced a final answer. Turn on **Unlimited tool
rounds** in Settings → Tools (or the tool menu) for long multi-file tasks; Stop
still ends the turn.

**Tool calls are hidden by default.** The transcript shows the answer, not the
machinery; turn on **Show tool calls** in the tool menu (the cat with the
shield badge) to see each call and its result. Approvals always appear,
whatever the switch says.

Safety rules:

- `list_dir`, `read_file` and `write_file` only touch files inside your
  workspace folder; paths outside it, and shortcuts that would escape it, are
  blocked. The agent is told the workspace path so it can name the boundary.
- `run_shell` is a normal user shell on this Mac (or the SSH host), starting in
  the workspace folder and **not** confined to it — that is how the agent can
  inspect the rest of your system, including external drives under `/Volumes`,
  when a task needs a path outside the workspace. Approve shell commands with
  that in mind. Commands run up to 300 s (five minutes) by default; the agent
  can pass `timeout_seconds` (up to 600) for longer builds or full test
  suites, and `COWCAT_AI_SHELL_TIMEOUT` changes the default.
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
menu is grouped by the machine that owns each workspace — **This Mac**, each
linked device, each remote host, and each SSH host — and the active workspace
carries a checkmark:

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
for `SKILL.md` files and installs one into the app's skill library
(`~/Library/Application Support/cowcat.ai/skills/`).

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
  in **Settings → Models** with **Google Gemini** selected in the provider
  picker (the dispatcher stores it in a 0600 file outside the app), or that
  `gh auth login` (or `GH_TOKEN` / `GITHUB_TOKEN`) is valid for GitHub Copilot.
  Copilot models your plan cannot call are hidden; the server-side **Auto**
  router covers Free/Student auto-only plans.
- **An open-network model stays missing after pasting its key** — open
  **Settings → Models**, choose that provider (for example **DeepInfra**) in
  the provider picker, paste its key, and press **Save**; then press
  **Refresh** in **All API keys** to scan the provider.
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
- **Gemini says "Rate limit hit; retry shortly" or a reply pauses for a few
  seconds** — free-tier Gemini models allow a limited number of requests per
  minute (for example 15 requests/minute for Gemini Flash-Lite). When a long
  multi-step agent turn reaches that limit, cowcat.ai waits for the next slot
  instead of failing the turn, and the status line shows the wait (for
  example, `Rate limit hit; retry shortly - waiting 12s for the Gemini quota
  window`). A daily limit still fails immediately and says so, and a single
  request larger than the per-minute token budget fails at once rather than
  waiting. Wait a moment, shorten the task, or switch to a local or paid model.
- **A failed message was never answered** — a message that failed, was
  stopped, or was interrupted mid-task stays visible in the transcript (red
  `ERROR` block) but is not sent to the model on later messages, so it will not
  be answered out of order during a later reply. Press **↺** to retry it, or
  type it again.
- **A hosted model ran out of credits** — the turn retries once on a free,
  local, or LAN model chosen by the dispatcher, with a `NOTICE` in the
  transcript (for example, `Credits exhausted for … — retrying this turn with
  …`). In Sensitive mode the fallback is always a local or LAN-only model. Top
  up the provider or pick a different model if you need that specific one.
- **"Gatekeeper will not open the pkg"** — the published `.pkg` is signed with a
  Developer ID Installer certificate, notarized, and stapled, so macOS should
  accept it. Re-download and confirm the checksum first; if a locally built app
  is blocked, right-click it and choose **Open**, or approve it under
  **System Settings → Privacy & Security**.
- **A llama-swap box (JaspurrOS) disappears or times out** — it is JIT: models
  load on demand, and the box may drop off the LAN. cowcat.ai accepts a keyed
  401 as "alive", promotes the endpoint that last worked for two minutes, and
  if a call drops mid-flight it retries on the other path (LAN ⇄ SSH tunnel)
  and prewarms there. Unloaded is normal, not an error — the first call loads
  the model.
- **A model on a linked device fails, or the dispatcher says "connection
  refused"** — two causes, neither of which is a dead peer. LM Studio may not be
  on the default port 1234 (another app can hold it; cowcat.ai asks `lms
  server status` and uses the live port), or the peer has disconnected since the
  model was indexed, in which case the dispatcher answers `device_disconnected`
  instead of a bare "invalid model identifier". Reconnect the device, or pick a
  model this Mac can serve.
- **Dispatcher says the key is missing** — set the key for that provider in
  **Settings → Models**: choose the provider in the picker, then paste and save
  its key. It is stored by the dispatcher in a 0600 file, outside the app
  bundle.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘N` | New chat |
| `⇧⌘N` | New window |
| `⌘T` | New tab |
| `⌘W` | Close window |
| `` ⌘` `` | Cycle windows |
| `⌃⌘F` | Enter full screen |
| `⌘,` | Settings |
| `⇧⌘M` | Markdown viewer |
| `⇧⌘K` | Skills manager |
| `⇧⌘L` | Models window (This Mac & LM Link) |
| `⇧⌘B` | Mobile chat |
| `⇧⌘R` | Data Mining |
| `⇧⌘D` | Dispatcher dashboard |
| `⌥⌘/` | Keyboard shortcuts |
| `⌘↩` | Send message |
| `Esc` | Close a window or decline an approval |
| `⇧⌘A` | Show or hide the activity panel |

The bottom strip starts with **Sensitive**, then the **PROVIDERS** tag and one
chip per configured or reachable provider — chips are never dropped or
truncated, and the strip scrolls horizontally when the window is too narrow. The right side groups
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
  discovery, and provider keys — a provider picker and key field that saves
  only the chosen provider's slot, plus a per-provider key list with values
  masked until **Show key values** is on), **Connectors** (Google
  Drive OAuth client, connect/disconnect), **Dispatcher**
  (behaviour, LAN/local timeout, finished-job reviews, daily token caps,
  open-network models, Sensitive mode, always-allowed tools), **Tools**
  (Markdown viewer, keyboard shortcuts, remote workspace files, and
  **Unlimited tool rounds**), **Skills**, **Memory** (store layout, master
  grant, validation), and **Version**. The Version tab lists the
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
- **About and Help.** The About panel (app menu → About cowcat.ai) shows the
  name, version, copyright, and links; **Help → cowcat.ai Help** opens this
  guide (R12.2).
- **Appearance.** The app follows the system appearance — light, dark, Increase
  Contrast, and Reduce Transparency all render correctly; no forced dark is
  applied to the chrome (R7.1).
- **Verification.** The UI is checked against a 30-requirement compliance matrix
  (`docs/UI-REQUIREMENTS.md`); the live record is
  `docs/ui-compliance-evidence.md`, regenerated by `--ui-compliance-test`.
  `scripts/ui_automation_tests.py` audits the main shell for unlabeled
  interactive controls and keyboard focus coverage.

**Manual check.** With VoiceOver (⌘F5), the bar should announce “Machine”,
“Chat”, “Model”, “Thinking effort”, and “Tool calling settings”, each
followed by its hint.

## Revision history

This guide describes cowcat.ai **0.72.10.60** (dispatcher **0.14.38**), the
current version. Earlier revisions are recorded in the Git history of
`GUIDE.md` and in the release notes.
