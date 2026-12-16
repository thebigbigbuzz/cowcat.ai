# Status and roadmap

Current release: **0.47.5** (dispatcher **0.6.8**). The app is self-contained:
it bundles its own Python runtime. LM Studio is optional — models can come
from any OpenAI-compatible server on the network, found through discovery in
Settings; LM Link peers require the user-installed llmster.

## Working today

Chat (local, LM Link, remote endpoints, Gemini), first-run without LM Studio,
network model discovery, wake-local-models (server start + JIT queries before
dispatch), agent tools with approval, a read-only `web_search` agent tool
(public web results with title, URL and snippet),
deep research with citations, split transcript panes, per-pane font sizes,
workspaces (folders, LM Link devices, SSH, remote HTTP), skills, model server
management for linked devices, dispatcher routing with quota and cost tracking,
a dispatcher-owned 0600 Gemini key (no Keychain prompts), automatic server
recovery.

## Requested by users in public discussion

Gathered from the LM Studio Bionic launch threads (Hacker News, r/LocalLLM) and
similar projects. These are the capabilities people asked for that cowcat.ai
does not have yet.

| Request | State | Notes |
| --- | --- | --- |
| Local web search for models | Shipped (0.48.0) | The research stack's DuckDuckGo search is now exposed to the chat agent as a read-only `web_search` tool |
| Telegram / Discord bridge | Planned | "If they add telegram it will become my main harness" - remote control of a running session |
| Phone companion (Android / iPhone) | Planned | Chat with the machine's models from a phone; must stay LAN-only |
| Scheduled jobs (cron) | Planned | Run an agent task on a schedule without the window open |
| Model load progress percentage | Nice to have | Loads report start/finish today; a percentage needs the CLI's TTY stream |
| Multi-user auth | Not planned | Deliberately single-user and LAN-only; conflicting goals |

Already delivered ahead of the requests: SSH workspaces, per-workspace folders
(no single-directory lock), model load/unload with context/GPU/TTL controls,
GPL-2.0-only licensing, no account or telemetry, file drag-and-drop into the
prompt, and a context-size estimate in the input bar.

## Pending

| Item | State | Notes |
| --- | --- | --- |
| Notarized distribution | Deferred | Ad-hoc signing; first launch needs right-click Open. Developer ID + notarytool when ready |
| Peer workspace access | Not started | Read-only browse and chat between cowcat.ai instances over the LAN; design and plan written |
| CI coverage for new selftests | **Enforced** | Release gate `scripts/release_check.sh` (a CI step) fails any release whose registered selftests are not run by CI |
| Bionic parity milestones | Proposed | Workflow parity list (migration, capabilities); not scheduled |
| Open-network providers | Inactive | Endpoints for 8 providers are defined but disabled with zero models; enable with your own keys |
| Intel / Windows builds | Declined | Apple silicon only; documented as unsupported |
| Release 0.47.5 | **Shipped** | `v0.47.5` is the latest published release: runs without LM Studio, LAN discovery, dispatcher review fixes, wake local models, new icon | 
| Releases 0.47.6–0.48.0 | **Shipped** | Published on GitHub (v0.48.0 is Latest) with installer assets; installers also in Drive `dist/<version>` |
| Release 0.49.0 | **Prepared** | Mobile chat ships in the app (⇧⌘B); installer built and in Drive `dist/0.49.0`; tag and publish on the user's order |

## Security posture

No listening ports, no telemetry, no idle network traffic. State and the
dispatcher's key file live under `~/Library/Application Support/cowcat.ai`
(owner-only 0700/0600); the app never reads the key. LAN peer features, when
added, stay LAN-only.
