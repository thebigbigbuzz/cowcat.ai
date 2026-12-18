# Status and roadmap

Current version: **0.62.2** (dispatcher **0.8.1**); latest published **v0.60.0**
(the **v0.62.2-prealpha.1** prerelease is the tree under release). The app is
self-contained — it bundles its own Python runtime. LM Studio is optional — models can come
from any OpenAI-compatible server on the network, found through discovery in
Settings; LM Link peers require the user-installed llmster. LM Link is being
replaced by the Tailscale + SSH model fabric below.

Ordered queue: session migration (M2–M4) stays the active priority; the
Tailscale + SSH model fabric (T1–T4) follows, **LAN-first**.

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
over SSH. LM Link and linked-device model management are legacy and are removed
at T4.

## Requested by users in public discussion

Gathered from the LM Studio Bionic launch threads (Hacker News, r/LocalLLM) and
similar projects. These are the capabilities people asked for that cowcat.ai
does not have yet.

| Request | State | Notes |
| --- | --- | --- |
| Telegram / Discord bridge | Planned | "If they add telegram it will become my main harness" - remote control of a running session |
| Phone companion (Android / iPhone) | Partially covered | 0.49.0 serves one workspace to a phone over SSH/screen (⇧⌘B); a native app or LAN chat is still open; LAN-first |
| Scheduled jobs (cron) | Partial | Dispatcher 0.8.x has a schedule/hold verb (`--schedule at:<ISO>` / `--run-after`) for held dispatch; a cron-style recurring trigger is still open |
| Model load progress percentage | Nice to have | Loads report start/finish today; a percentage needs the CLI's TTY stream |
| Multi-user auth | Not planned | Deliberately single-user; LAN-first with optional ACL-restricted Tailscale; conflicting goals |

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

## Next up: Tailscale + SSH model fabric (replaces LM Link)

Direction chosen 2026-12-18 (Option 1): keep the runtime external — LM Studio or
any OpenAI-compatible `/v1` server — and replace LM Link with explicit Tailscale
topology plus SSH-forwarded, loopback-bound model endpoints. No built-in model
loader; cowcat.ai stays a front end/orchestrator. Design:
`docs/superpowers/specs/2026-12-18-tailnet-ssh-design.md`.

Prerequisites: SSH key auth and `known_hosts` entries on peers; an
OpenAI-compatible server bound to `127.0.0.1:<port>` on each peer. T3 additionally
needs the `tailscale` CLI+daemon on the controller (user-provided, like llmster).

Sequencing is **LAN-first**: T1–T2 work over plain SSH on the LAN; T3 layers
Tailscale topology/monitoring on top; T4 removes LM Link only after T1–T3 prove
the replacement.

| # | Milestone | State | Exit criterion |
| --- | --- | --- | --- |
| T0 | Design | Written | Spec reviewed and approved |
| T1 | SSH transport (LAN) | Proposed | `openai-call --model tailnet:<host>:<model>` reaches a peer's loopback `/v1` through `ssh -L` on the LAN; tunnels reuse while alive and stop at exit |
| T2 | Dispatch integration | Proposed | `list`/`dispatch` include cached `tailnet:` models; plain `list` opens no SSH |
| T3 | Tailnet discovery + monitor | Proposed | `tailnet status/peers/models/refresh/events` report live topology (online, direct vs DERP) and per-peer model inventories; diffs emit `peer_up/down`, `path_change`, `model_added/removed` |
| T4 | Remove LM Link | Proposed | `link`/`link_clients` and device-segmented ids removed; `sync-local` is this-device only; SKILL/CHANGELOG updated |

Security: loopback-only end services; SSH (and, at T3, Tailscale WireGuard) with
strict host-key checking; no LAN bind; `tailscale serve` not required.

## Pending

| Item | State | Notes |
| --- | --- | --- |
| Notarized distribution | Deferred | Ad-hoc signing; first launch needs right-click Open. Developer ID + notarytool when ready |
| Peer workspace access | Not started | Read-only browse and chat between cowcat.ai instances over the LAN; design and plan written |
| Tailscale + SSH model fabric | Design written | Replaces LM Link with tailnet topology + SSH-forwarded loopback `/v1` endpoints; spec `docs/superpowers/specs/2026-12-18-tailnet-ssh-design.md` |
| CI coverage for new selftests | **Enforced** | Release gate `scripts/release_check.sh` (a CI step) fails any release whose registered selftests are not run by CI |
| Bionic parity milestones | Partially superseded | Migration and capability parity now tracked as M0–M4 above; the remaining workflow-parity list stays open |
| Open-network providers | Inactive | Endpoints for 8 providers are defined but disabled with zero models; enable with your own keys |
| Intel / Windows builds | Declined | Apple silicon only; documented as unsupported |
| Release history | — | See `CHANGELOG.md` and the GitHub releases page; only the current prerelease is tracked here |

## Security posture

No inbound LAN/WAN listeners: model servers bind loopback, and remote peers are
reached outbound (SSH tunnels; Tailscale, when enabled, is ACL-restricted). No
telemetry, no idle network traffic. State and the dispatcher's key file live
under `~/Library/Application Support/cowcat.ai` (owner-only 0700/0600); the app
never reads the key.
