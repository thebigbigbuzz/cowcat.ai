# What is the Dispatcher?

The Dispatcher is a local routing service built directly into cowcat.ai. It manages model selection, admission checks, usage accounting, and a background queue for delegated work on your Mac. The single benefit that matters is simple: your chosen model keeps planning your task, while heavy or repetitive subtasks are sent to the best available model, prioritizing free options first.

In this version, the service runs on your Mac as an internal command-line helper named `router.py`. It is not a web service and opens no network ports. It is not a service you manage: it starts when model work needs it and exits when the queue is idle. All of its private records, including your local ledger, queue files, keys, and learned scores, live locally in your `~/.cowcat.ai/dispatcher` folder.

## What happens when you turn it on

You control the Dispatcher with the **Protocol** picker in the Dispatcher dashboard (⇧⌘D): **Single model** or **Dispatcher**. The thinking menu’s **EXECUTION** section offers the same Single/Dispatch choice, and Data Mining has a **Dispatcher protocol** toggle.

When **Single model** is selected, the app talks to your selected model directly and the **Dispatcher** pane in the activity column reads **off**. In this mode, your selected model handles every step of the conversation and execution itself.

When **Dispatcher** is selected, the pane reads **armed** (and **live** while a reply streams). In this mode, cowcat.ai divides labor between two distinct roles:

*   **Primary agent:** This is the model you chose in the chat dropdown. It talks with you, directs the work, makes every tool call, and organizes the solution. It is never replaced mid-conversation.
*   **Dispatcher:** This service receives delegated work requests from the primary agent. It chooses the best target model, runs the job, tracks usage, and returns the result back to your conversation. The Dispatcher never talks to you directly, and it never calls tools itself.

## One request, end to end

When your primary agent delegates a subtask, the request moves through a structured pipeline that validates safety, checks budgets, and monitors delivery.

![How a request moves through the dispatcher](images/dispatcher-flow.svg)

The lifecycle of a single request follows these steps:

1.  **Request submission:** The primary agent submits a subtask description and prompt, specifying any technical requirements such as vision or JSON formatting.
2.  **Model discovery:** The Dispatcher checks available model sources. These include local models in LM Studio on This Mac, connected LM Link devices, local-network llama-swap servers, Gemini, GitHub Copilot models (through your `gh` login, including the server-side Auto router), LM Studio Cloud, Hugging Face, DeepInfra, and any optional open-network endpoints you enabled in Settings.
3.  **Hard filtering and scoring:** Unqualified models are filtered out based on rules, context size, and privacy settings. The remaining models are scored, producing one primary choice and up to three ranked fallbacks.
4.  **Quota admission:** The service checks your limits before making any network call. Quotas track requests and input tokens per minute and per day (resetting at midnight Pacific time). If a daily admission limit is hit, the request is stopped immediately so you do not burn quota. Interactive chat and research requests instead wait out a full per-minute window (`--wait`) and show the wait in the chat status line, so a multi-round agent turn on free-tier Gemini Flash-Lite does not fail mid-task; a request that alone exceeds the per-minute token budget is still refused at once.
5.  **Execution:** The Dispatcher runs the request through the selected model provider. If the model fails with a temporary error, the Dispatcher automatically retries or switches models.
6.  **Handoff delivery:** Once the answer is generated, the Dispatcher marks the job complete and returns the resulting content directly back to your asking chat session.

## How it chooses a model

The Dispatcher follows strict elimination rules before it ranks candidates. It never guesses, and it never substitutes models behind your back. If no model qualifies, the Dispatcher refuses the job and tells you why.

![How the dispatcher chooses a model](images/dispatcher-selection.svg)

### 1. Hard filters
A candidate model must pass every filter to remain in consideration. If a model misses a single filter, it is removed immediately:

*   **Primary exclusion:** The model currently acting as your primary conversation partner is never chosen for delegation.
*   **Privacy domain:** The model must satisfy the locality requirement of the request (`this-device`, `trusted-LAN`, or `wan-allowed`).
*   **Paid toggle:** Paid models are excluded unless the machine-wide paid switch is turned on. For gated Gemini models, billing verification and a recorded approval poll are also required.
*   **Quotas and limits:** Models that have exhausted their per-minute or daily request or token allowances are removed. Hosted families have layered hard caps (daily request envelopes, rolling minute windows, token caps, and a duplicate loop guard); local and LAN tiers are exempt from shared caps, and hourly request counts are informational only. The daily token cap can be switched off per model class or for all in Settings → Dispatcher, while the other bounds remain enforced.
*   **Circuit breakers:** A model with three failures in its last five attempts within an hour is benched for a five-minute cooldown.
*   **Task needs:** The model must support the context length, tools, JSON mode, or vision capabilities required by the job.
*   **Device exclusions:** Any model or hardware matching your configured device blacklist or exclusion rules is skipped.

### 2. Scoring
Models that pass every filter are scored using five criteria:

*   **Quality:** Expected competence for the specific task class (such as code, extraction, summarization, or research).
*   **Speed:** Recent observed latency and processing speed.
*   **Cost:** Free models and your own local hardware are prioritized first.
*   **Privacy:** On-device and trusted local models receive preference over remote servers.
*   **Track record:** Observed past outcomes, penalizing models that recently produced empty replies, truncated output, or connection drops.

The top-scoring candidate becomes the primary worker, followed by up to three diverse fallbacks.

## Your privacy

The Dispatcher enforces data boundaries using explicit network domains rather than vague settings. You can review the three privacy domains below:

| Domain | Allowed destinations | What is blocked |
|---|---|---|
| `this-device` | Models installed on This Mac through LM Studio (`privacy: local`). | All LAN peers, external servers, and internet connections. |
| `trusted-LAN` | This Mac, LM Link peer devices, and local llama-swap servers using private network addresses. | Commercial cloud models, public endpoints, and tunneled servers. |
| `wan-allowed` | All available local, LAN, and configured cloud providers (the default setting). | None, provided the model passes capability and cost filters. |

### Sensitive mode
When you engage Sensitive mode with the button at the bottom left of the window, the Dispatcher applies a strict privacy boundary. In this mode, work can only run on an on-device LM Studio model or a fully local-network server whose addresses are strictly private (such as loopback, `.local`, or `.lan`). 

Under Sensitive mode, WAN models, Gemini, GitHub Copilot, LM Studio Cloud, open-network endpoints, and any server using an internet tunnel are completely blocked. LM Link devices are also blocked because their communication can relay over the internet. Any request violating this boundary fails with an immediate refusal and makes no outside connections. Sensitive mode also blocks the primary agent's `web_search` tool and Google Drive connector, though shell commands you approve can still reach the network.

Independently of Sensitive mode, a chat that has read Google Drive data is pinned to on-device or LAN-only models, and dispatcher delegation is refused for that chat.

### Local network peer sharing
If you have multiple Macs running cowcat.ai on the same local network, they can share basic performance telemetry over an authenticated SSH connection. 

*   **What peers share:** Clean model identifiers, technical capability flags, aggregate usage totals (requests and token counts), and objective quality scores.
*   **What peers never share:** Your prompts, model answers, API keys, file paths, project folder names, conversation text, or LM Link device names.

API keys are stored in a private configuration file on your Mac set to user-only permissions (file mode 0600). The Dispatcher never writes keys to logs, job records, or network peer snapshots.

## The queue: work that keeps going

When delegated work begins, it becomes a durable job managed by a file-backed queue in your application directory. Jobs move through a clear lifecycle: queued, running, succeeded, and delivered.

![One job’s life in the queue](images/dispatcher-queue.svg)

Because jobs are stored on disk, they survive closing your active chat or restarting cowcat.ai entirely. If the app closes while a job is running, the next time the queue runner starts it requeues the interrupted work instead of losing it.

Each job belongs to the workspace that submitted it. A workspace sees only its own queue rows and results; an operator can inspect the whole queue with `--force` or `COWCAT_AI_OPERATOR=1`. Worker output is drained into a bounded buffer, so a runaway reply is truncated with a visible marker rather than stalling the job or filling the disk.

### Thinking and review defaults

- **Code dispatches default to thinking off.** The Dispatcher classifies each job; code tasks run with the thinking budget set to 0 unless the submission asks for reasoning explicitly. Non-code tasks keep the model default.
- **Silent post-job review is optional.** After a successful queue job, a second model grades the answer and records the rating as routing feedback. Turn off **Review finished queue jobs** in Settings → Dispatcher to save model calls and tokens; explicit feedback and job outcomes still train routing.
- **LAN/local timeout.** Jobs on This Mac or a LAN host use a long default timeout (one hour) that you can raise in Settings → Dispatcher for slow local servers. Hosted jobs keep their own default, and an explicit per-job timeout always wins.

### Autoswitch
The Dispatcher includes an automatic recovery feature called autoswitch, which is enabled by default. If a running model fails with a temporary network error or rate limit, you do not have to restart your work manually. The Dispatcher takes your exact subtask payload and immediately routes it to the next ranked fallback model. 

The job identifier does not change, and models that have already failed during the job are excluded from the new dispatch. The Dispatcher records the switch event on the job file, strictly respects the original privacy domain, and continues processing without delay.

### Active timers
When jobs are in progress, you can track them in real time across your workspaces.

![Dispatcher timers in the second bar](images/dispatcher-timers.png)

The second bar displays a small timer badge for each active or waiting job. Hovering over a badge reveals the job details, including the assigned model, provider, and target workspace.

## Where you see it

You can check the status of the Dispatcher at any time using the right pane of the application window.

When the service is disabled, the pane confirms that the app is connecting directly to your chosen chat model:

![Dispatcher off, with the guide link](images/dispatcher-off.png)

When you turn the feature on in the Dispatcher dashboard or Settings, the pane reads **armed** (and **live** while a reply streams) and shows the live protocol trace: each handoff from the primary to the dispatcher, and the result that comes back.

![Dispatcher armed](images/dispatcher-on.png)

At the very bottom of the window, a status strip shows the live readiness of your configured providers — Local, LAN, Gemini, GitHub Copilot, LM Studio Cloud, and open-network providers such as Hugging Face, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral, and DeepInfra.

## Cost and limits

The Dispatcher is designed to keep external model costs predictable and transparent. Free models and your own hardware are always used first. Paid models are only engaged when you turn on the shared **Paid** switch in the Dispatcher dashboard and the task complexity justifies the cost.

Admission checks calculate request limits and token totals before dialing a provider. If a call is blocked at the gate, it spends zero quota. Interactive chat and research requests that hit only the rolling per-minute window wait for the next slot instead of failing (with a live status note), and a transient provider 429/5xx on stream open is retried briefly before anything is shown. Similarly, cached answers are served at no cost and consume no quota. A monthly spending cap can also be configured to block paid requests once your budget threshold is reached.

The app's model menu shows the remaining daily token quota the Dispatcher reports as a simple green/yellow/red dot (green at 50% or more left, yellow from 20% to 50%, red below 20% or exhausted) — never as numbers.

To maintain safety and operational boundaries, the Dispatcher has strict functional limits:

*   It never executes tools, edits local files, or runs scripts on your computer (only your primary chat agent can do that).
*   It never opens a network port, accepts remote incoming connections, or functions as a public model server.
*   It never trains or fine-tunes models.
*   It never transmits your conversation prompts, subtask text, or generated answers to local-network peers.
*   It cannot guarantee the uptime or performance of third-party cloud APIs, but it checks local gates before attempting a connection.

## Questions people ask

**Does the Dispatcher consume tokens when it is idle?**  
No. When no delegated work is running, the Dispatcher consumes no tokens, makes no API calls, and uses no network bandwidth. Local inventory syncs and network checks run lightweight local inspections without generating text.

**What happens if a working model fails mid-task?**  
If a model returns a retryable error, such as a temporary connection drop or rate limit, autoswitch re-routes the identical subtask to the next ranked fallback model immediately. If a model returns an empty reply or runs out of room while reasoning, the Dispatcher first tries a larger output budget, then lets the job switch models or fail with the reason. If all configured fallbacks fail, the job halts safely and returns the exact error.

**Does turning off the Dispatcher delete my history or queue?**  
No. Switching to **Single model** simply stops new subtasks from being routed through the Dispatcher. Your past conversations, completed task records, cache files, and private logs remain safely saved on your Mac in `~/.cowcat.ai/dispatcher`.

**Can the Dispatcher read or browse my private files?**  
No. The Dispatcher has no tool-execution capabilities and cannot read your file system or execute commands. It only processes the prompt text explicitly handed to it by your primary chat model for a subtask.

**Does the Dispatcher require an active internet connection?**  
No. If you work offline or without internet access, you can use `this-device` or `trusted-LAN` domains with local models managed by LM Studio or local-network servers. The Dispatcher operates entirely on your local machine without needing an external network.

**What happens if no available model qualifies for a task?**  
The Dispatcher will never quietly swap in an unqualified model or send private data to an unapproved server. Instead, it stops, refuses the request, and provides a clear diagnostic message explaining why no candidate passed (such as missing vision support, token limits, or closed circuits).

For more controls, provider toggles, and limit settings, open Settings (⌘,).

## How this page is kept current

This page is written from the dispatcher's own technical documentation and checked against the source for each release. If a sentence here disagrees with the app, the app is right: open Settings (⌘,) and check the current version.

Last checked against the dispatcher core in cowcat.ai 0.72.10.60 (dispatcher 0.14.38), 30 December 2026.
