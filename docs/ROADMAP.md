# Status and roadmap

Current release: **0.62.1** (dispatcher **0.8.0**). The app is self-contained:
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
recovery, and the mobile chat pane (⇧⌘B) that serves one workspace to a phone
over SSH.

## Requested by users in public discussion

Gathered from the LM Studio Bionic launch threads (Hacker News, r/LocalLLM) and
similar projects. These are the capabilities people asked for that cowcat.ai
does not have yet.

| Request | State | Notes |
| --- | --- | --- |
| Local web search for models | Shipped (0.48.0) | The research stack's DuckDuckGo search is now exposed to the chat agent as a read-only `web_search` tool |
| Telegram / Discord bridge | Planned | "If they add telegram it will become my main harness" - remote control of a running session |
| Phone companion (Android / iPhone) | Partially covered | 0.49.0 serves one workspace to a phone over SSH/screen (⇧⌘B); a native app or LAN chat is still open, and must stay LAN-only |
| Scheduled jobs (cron) | Partial | Dispatcher 0.8.0 has a schedule/hold verb (`--schedule at:<ISO>` / `--run-after`) for held dispatch; a cron-style recurring trigger is still open |
| Model load progress percentage | Nice to have | Loads report start/finish today; a percentage needs the CLI's TTY stream |
| Multi-user auth | Not planned | Deliberately single-user and LAN-only; conflicting goals |

Already delivered ahead of the requests: SSH workspaces, per-workspace folders
(no single-directory lock), model load/unload with context/GPU/TTL controls,
GPL-2.0-only licensing, no account or telemetry, file drag-and-drop into the
prompt, and a context-size estimate in the input bar.

## Next up: session migration

The priority now is moving an existing agent workflow — workspace, history,
standing rules and the release loop — out of a general-purpose harness and into
cowcat.ai. Milestones run in order; each has its own exit criteria.

| # | Milestone | State | Exit criterion |
| --- | --- | --- | --- |
| M0 | Verification pass | CLI part done, GUI deferred | Every requirement below has recorded evidence; gaps confirmed or corrected |
| M1 | Memory & skills continuity | **Shipped in 0.50.0** (`--agent-context-test`, 12 checks) | The agent applies the standing rules without being told where memory lives |
| M2 | Import fidelity | Proposed | An imported session round-trips visibly identical, tool calls included |
| M3 | Release-workflow parity | Proposed | Build → dist → publish stays inside cowcat.ai; publishing still gated on order |
| M4 | Cutover & rollback | Not started | Two consecutive real tasks completed in cowcat.ai end to end |

Verification steps V1–V6 and the gap register live with the milestone plan.
The first three are already true today: any folder opens as a workspace, file
and shell tools run inside it behind a sandbox, and Bionic sessions import
(`--import-bionic`).

M1 landed on 2026-12-16: `AgentContext` injects the workspace's standing rules
(`.engramory-memory/MEMORY.md`, capped at 4 KiB) plus a bounded skill index as a
system message on every request, rebuilt per turn and never stored in the
transcript or session files. It is covered by `--agent-context-test` (registered
in CI), so it needs no GUI to verify; the remaining M0 steps are the ones that
can only be done by clicking through the app.

## Pending

| Item | State | Notes |
| --- | --- | --- |
| Notarized distribution | Deferred | Ad-hoc signing; first launch needs right-click Open. Developer ID + notarytool when ready |
| Peer workspace access | Not started | Read-only browse and chat between cowcat.ai instances over the LAN; design and plan written |
| CI coverage for new selftests | **Enforced** | Release gate `scripts/release_check.sh` (a CI step) fails any release whose registered selftests are not run by CI |
| Bionic parity milestones | Partially superseded | Migration and capability parity now tracked as M0–M4 above; the remaining workflow-parity list stays open |
| Open-network providers | Inactive | Endpoints for 8 providers are defined but disabled with zero models; enable with your own keys |
| Intel / Windows builds | Declined | Apple silicon only; documented as unsupported |
| Release 0.47.5 | **Shipped** | Published release: runs without LM Studio, LAN discovery, dispatcher review fixes, wake local models, new icon |
| Releases 0.47.6–0.48.0 | **Shipped** | Published on GitHub with installer assets; installers also in Drive `dist/<version>` |
| Release 0.49.0 | **Shipped** | Mobile chat ships in the app (⇧⌘B); installer on the releases page and in Drive `dist/0.49.0` |
| Release 0.50.0 | **Shipped** | `v0.50.0` is the latest published release: workspace memory and skill index reach every request (M1); mobile chat autosizes to the terminal; installer in Drive `dist/0.50.0` |
| Release 0.60.0 "Buzzwald" | **Shipped** | `v0.60.0` is the latest published release: dispatcher mobile mode, hidden tool calls, leaner mobile payloads, fixed import preview; installer on the releases page and in Drive `dist/0.60.0` |

## Security posture

No listening ports, no telemetry, no idle network traffic. State and the
dispatcher's key file live under `~/Library/Application Support/cowcat.ai`
(owner-only 0700/0600); the app never reads the key. LAN peer features, when
added, stay LAN-only.
