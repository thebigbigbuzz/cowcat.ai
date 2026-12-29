> **Pre-release alpha (2026-12-28).** Current version: app **0.72.10.59**,
> dispatcher **0.14.37**. Latest published release: **v0.72.10.59**. The
> 2026-12-20 feature freeze is no longer in force; maintainer-directed features
> and fixes ship as patch-level bumps. See `docs/DEVELOPING.md` for the change
> policy.

# Status and roadmap

The current release is **v0.72.10.59** (app 0.72.10.59, dispatcher 0.14.37),
a pre-release alpha for Apple silicon (arm64) and Intel (x86_64). Both
architectures are officially supported and ship as matching `.pkg` installers
signed with Developer ID certificates, notarized by Apple, and stapled. The
app is self-contained — it bundles its own Python runtime. LM Studio is
optional: models can come from any OpenAI-compatible server on the network,
found through discovery in Settings. LM Link peers require the user-installed
llmster; LM Link is being replaced by the Tailscale + SSH model fabric below.

**Recent highlights:**

- **Per-provider key slots** — Settings → Models now picks the provider before
  saving a key, so a DeepInfra key can no longer overwrite the Gemini key;
  `router.py key set/clear/status --provider <id>` targets one provider's slot.
- **Chat rename** — any chat can be renamed from the chat menu or its row in
  the chat list; a user-chosen name is kept and never overwritten by the
  automatic title scan.
- **Remaining-token traffic light** — the model menu shows a simple
  green/yellow/red dot for the remaining daily token quota (no numbers), and
  the Models window shows a matching dot for remaining chat context when the
  model's context length is known.
- **Longer default command timeout** — `run_shell` now defaults to 300 s
  (five minutes; previously 120 s); `timeout_seconds` still allows 1–600 s.
- **Google Drive connector** — setup in **Settings → Connectors**; native
  OAuth 2.0 for Desktop Apps plus Drive API v3 tools for files, shared drives,
  permissions, comments, replies, and revisions.
- **Gemini free-tier quota waiting** — interactive chat and research wait out
  the rolling per-minute window instead of failing mid-turn, with a live wait
  status in chat; paid-tier limits are ready for when billing is linked.
- **Failed-turn history filtering** — incomplete turns never reach the model,
  so an old failed query is not answered out of sequence during a later
  interaction.
- **Cloud credit fallback** — a hosted provider's credit exhaustion retries
  the turn once on a free, local, or LAN model with a visible notice.
- **Dispatcher reliability** — llama-swap prompt caching, stale-fitness
  pruning, a steeper slow-model latency penalty, automatic 6-hour state
  compaction, and watchdog supervision.

## Working today

Chat (local, LM Link, remote endpoints, Gemini, GitHub Copilot including the
Auto router and Responses API, and enabled open-network providers — Hugging
Face, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral, DeepInfra),
chat rename from the chat menu or chat list, a green/yellow/red remaining-token
and remaining-context dot in the model menu and Models window when quota data
is available,
first-run without LM Studio, network model discovery, wake-local-models
(server start + JIT queries before dispatch), agent tools with approval and an
**Unlimited tool rounds** toggle, a read-only `web_search` agent tool (public
web results with title, URL and snippet; blocked in Sensitive mode), an opt-in
Google Drive connector (Settings → Connectors; native
OAuth 2.0 desktop flow + Drive API v3 tools for files, shared drives,
permissions, comments, replies, and revisions; blocked in Sensitive mode and
local-only once it returns data), persistent memory under
`~/Documents/Master-Memory` (per-workspace stores, per-workspace master grants,
PII guard, ballots), Data Mining deep research with citations, split transcript
panes, per-pane font sizes, workspaces (folders, LM Link devices, SSH, remote
HTTP), skills, model server management for linked devices, dispatcher routing
with layered per-family bounds and cost tracking (including GitHub Copilot as
a first-class dispatcher provider, DeepInfra as an open-network provider,
shared provider wire contracts, measured capability observations, credits-exhaustion
auto-fallback to a free/local model, llama-swap prompt caching, interactive
Gemini quota waiting with live wait status, failed-turn history filtering
(incomplete turns are never sent to the model), and automatic 6 h state
compaction), code dispatches defaulting to thinking off, a
configurable LAN/local job timeout,
an optional silent post-job review plus background interaction review that
learns standing instructions, a dispatcher-owned 0600 Gemini key (no Keychain
prompts), automatic server recovery, and the mobile chat pane (⇧⌘B) that
serves one workspace to a phone over SSH/screen. The mobile chat runs in a
detached `screen` session (it survives quitting the app) and exposes a
scripted one-shot mode (`Mobile/wsk.py --once`), which is the current external
cron/launchd workaround.
LM Link and linked-device model management are legacy and are removed at T4.
The visible shell is still the custom dark/amber UI; the native macOS redesign
is tracked as U0–U5 below.

**Operational boundary (2026-12-23).** The main agent runs only while the GUI
app is open: there is no launch-at-login, background agent daemon, recurring
scheduler, automation UI, or file-change trigger. Mobile chat's detached
`screen` session is the exception, but it needs a reachable LM Studio server
and does not wake the main chat. The desktop agent can edit the repo and run
shell commands, but `run_shell` defaults to a 300 s timeout (the local release
build takes ~50 s; a call can ask for up to 600 s via `timeout_seconds`), file tools are workspace-sandboxed while
`run_shell` is a normal user shell behind approval, and there is no built-in
auto-update or self-relaunch. Installing into a privileged location, granting
Accessibility/TCC permissions, and System Settings changes remain user actions.

## Requested by users in public discussion

Gathered from the LM Studio LmStudio launch threads (Hacker News, r/LocalLLM) and
similar projects. These are the capabilities people asked for that cowcat.ai
does not have yet.

| Request | State | Notes |
| --- | --- | --- |
| Telegram / Discord bridge | Planned | "If they add telegram it will become my main harness" - remote control of a running session |
| Phone companion (Android / iPhone) | Partially covered | Mobile chat (⇧⌘B, client 2.9.4) serves one workspace to a phone over SSH/screen; the detached `screen` session survives quitting the app, and `Mobile/wsk.py --once` supports scripted runs. A native app or LAN chat is still open; LAN-first |
| Scheduled jobs (cron) | Partial | Dispatcher has a one-shot schedule/hold verb (`--schedule at:<ISO>` / `--run-after`) for held model calls; there is no in-app recurring scheduler, automation UI, or file-change trigger. External launchd/cron can drive `Mobile/wsk.py --once` as a workaround |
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
| M0 | Verification pass | CLI part done; GUI waits for U2 | Every requirement below has recorded evidence; gaps confirmed or corrected |
| M1 | Memory & skills continuity | **Shipped in 0.50.0** (`--agent-context-test`, 12 checks) | The agent applies the standing rules without being told where memory lives |
| M2 | Import fidelity | **In progress** | An imported session round-trips visibly identical, tool calls included; this is the gate for moving the workflow in, so it supersedes U/UI work. **Hard constraint (2026-12-18): LM Studio endpoints are allowed, but NO LM Studio or LM Link code or resources may ever be used — not on the import path, not anywhere.** Import now preserves reasoning/hidden/order/tool-execution state + skill import (newer-or-absent). |
| M3 | Release-workflow parity | Proposed | Build → dist → publish stays inside cowcat.ai on the U2 command/settings surface, including local install/relaunch and update steps; publishing still gated on order. Prerequisites: raise the agent shell timeout above the local build time (done 2026-12-24: 600 s max per call via `timeout_seconds`; default raised from 120 s to 300 s in 0.72.10.58; the build is ~50 s), document the privilege/TCC boundary (no sudo or System Settings changes by the agent), and require no silent self-update |
| M4 | Cutover & rollback | Not started | Two consecutive real tasks completed in cowcat.ai end to end, including one build → test → install → relaunch cycle of cowcat.ai itself; includes a rollback path and an explicit statement of what remains interactive versus always-on |

The first three exit criteria are already true today: any folder opens as a
workspace, file and shell tools run inside it behind a sandbox, and LmStudio
sessions import (`--import-lmstudio`).

**Self-maintenance gaps folded into M3/M4 (2026-12-23).** M3's release parity
must cover the local maintenance loop as well as distribution: longer shell
timeouts for release builds, a safe replace/relaunch step for the running app,
and explicit user hand-offs for root-owned installs and TCC/Accessibility
grants. M4's cutover evidence must include one self-hosted build/install cycle;
full-time unattended operation is tracked separately below rather than assumed.

M1 landed on 2026-12-16: `AgentContext` injects the workspace's standing rules
(the app's master memory store, injected as a bounded index) plus a bounded skill index as a
system message on every request, rebuilt per turn and never stored in the
transcript or session files. It is covered by `--agent-context-test` (registered
in CI), so it needs no GUI to verify; the remaining M0 steps are the ones that
can only be done by clicking through the app. Those clicks are now sequenced
after U2 so M0 is verified once, on the final shell, rather than twice.

## Next up: native macOS UI (parallel foundation for M0/M3)

Goal: replace the custom dark/amber chrome with a fully macOS-compliant
interface — system window chrome, toolbar, sidebar, inspector, a real Settings
window, tool windows, full menu-bar coverage, semantic colors/type, and an
accessible transcript — without changing chat, dispatcher, or workspace
behavior.

U0 can start now and runs alongside M2: it is a lint ratchet, a semantic
palette, a compliance selftest, and a transcript-engine benchmark, with no
layout rework. U1–U2 then replace the shell and the Settings/menu surface.
U3–U5 overlap M3–M4; M3's release controls build on the U2 command/settings
interfaces instead of the old sheets. T1–T4 are unaffected and remain after M4.

Dependencies: U0 → U1 → U2 → U3 → U4 → U5. Task 15 is in U0 and gates the
transcript hosting in U1/U4.

Compliance coverage: U1 carries R1–R3 (windows, toolbar, navigation), U2
R4–R5 (menu bar, Settings), U3 R6 (modality/tool windows), U4 R7–R11
(materials, color, type, controls, accessibility), and U5 R12 (identity) plus
the full §9 verification matrix.

| # | Milestone | State | Tasks | Exit criterion |
| --- | --- | --- | --- | --- |
| U0 | Foundation | **Done** (2026-12-28) | 1–2, 15–16 | UI lint ratchet in CI (baseline may only shrink); `--ui-compliance-test` green; transcript-engine memo with a migration/optimization decision |
| U1 | Native shell | **Done** (2026-12-28) | 3–6 |
| U2 | Commands & Settings | **Done** (2026-12-28) | 2–3 |
| U3 | Tools | **Done** (2026-12-28) | 2–4 |
| U4 | Modality & content | **Done** (2026-12-28) | 14, 16–17 | No custom app bar or bottom status strip; system toolbar, sidebar, inspector, composer, and 1 pt split divider; usable at 980×640 |
| U2 | Commands & Settings | Proposed | 7–8 | Every toolbar action is in the menu bar with a unique standard shortcut; Settings is a `Settings` scene at ⌘, with six panes, last-pane restore, and a single Settings item |
| U3 | Tool windows | Proposed | 9–13 | Model Server, Data Mining, Dispatcher, Skills, Markdown, Mobile, and Remote Files are single-instance windows; only LmStudio import remains a sheet (approval becomes one in U4); each names its workspace |
| U4 | Modality & content | Proposed | 14, 16–17 | Approval is a sheet with no Return-key approve; transcript has selection, copy, find, VoiceOver, and theme support; chrome uses system type/controls; lint leaves only the two allowed sheets |
| U5 | Identity & verification | **Done** (2026-12-28) | 18–19 | Layered icon + About/Help/plist; Accessibility Inspector, VoiceOver, Full Keyboard Access, and Light/Dark/Increase Contrast matrix pass; evidence and GUIDE/README/CHANGELOG updated |

**Hard gate:** U4's transcript work (Task 16) cannot claim R11.4 until
selection, copy, find, and VoiceOver all work. The U0 engine memo
(`docs/transcript-engine-memo.md`) decided: keep the Metal renderer (floor met
with ~30x headroom); U4 must add a selection/copy/find/VoiceOver layer or run
the TextKit 2 fallback branch before claiming R11.4.

U0 deliverables (landed 2026-12-28): `scripts/ui_lint.py` ratchet with frozen
baseline (33 violations) in CI; `--ui-compliance-test` selftest writing
`docs/ui-compliance-evidence.md`; `docs/transcript-engine-memo.md` with the
benchmark (`scripts/transcript_bench.py`, `--transcript-bench`);
`docs/concurrency-inventory.md` stub; requirements defined in
`docs/UI-REQUIREMENTS.md` (R1–R12, §9 matrix).

**Not in this workstream:** notarization/signing, dispatcher or mobile behavior
changes, and new third-party dependencies. The deployment floor stays macOS 14;
Liquid Glass appears automatically on macOS 26+ through standard components,
with classic chrome on 14–15.

### UI/code review integration (2026-12-25)

The 2026-12-25 review rated the architecture and code value highly but identified
the near-term risks as complexity, UI maturity, and operational friction. Only the
technical/UI findings below are integrated here; provider, memory, pricing, and
market work are deliberately excluded.

| Review finding | Roadmap integration | Acceptance / evidence |
| --- | --- | --- |
| Monolithic Swift shell (`ContentView.swift`, `ChatModel.swift`) | U1/U4 split the shell, composer, inspector, and chat state into independently testable view-model/state types. Split by responsibility, not only by line count. | System `NavigationSplitView`, toolbar, inspector, and composer; focused shell-state tests; unchanged chat/dispatcher behavior; UI lint baseline does not grow. |
| Oversized aggregate selftest surface | U0/U4/U5 move assertions into UI compliance, shell-state, transcript, and accessibility selftests; keep a thin compatibility entry point while CI still expects the aggregate flag. | Assertions have owner modules; every registered selftest still runs; `release_check.sh` passes. |
| Global caches and `NSLock`/`@unchecked Sendable` concurrency risk | U0/U4 add a concurrency inventory before shell/content migration. Each shared mutable state object names its owner, actor/queue, and lock rationale. | Inventory exists in the plan/spec; no new unowned `@unchecked Sendable` mutable state without a documented reason. |
| Custom dark/amber chrome limits native usability | U1–U5 remain the path to system chrome, semantic colors/type, standard controls, and native window behavior. Amber remains only as the accent and optional transcript theme. | R1–R12 matrix passes; light/dark/Increase Contrast/Reduce Transparency evidence is recorded; forced appearance is removed from chrome. |
| Transcript lacks selection/copy/find/VoiceOver | Task 15 remains the hard gate for U4. The migration cannot claim R11.4 until standard text behavior works. | Benchmark records CPU/frames; TextKit 2 migration occurs if it meets the floor; otherwise Metal implements the missing behaviors before U5. |
| Long-lived tools are sheets rather than durable windows | U2/U3 move Settings and long-lived tools to a real Settings scene, command catalog, single-instance tool windows, workspace-targeted windows, and standard modality. | Former sheet tools are menu-reachable; only short scoped tasks remain sheets; tool windows name their workspace; no duplicate shortcuts. |
| Dense status surfaces make setup/state hard to read | U2/U3/U5 improve onboarding and status clarity without changing dispatcher semantics: clearer workspace/model/dispatch/approval states, better empty/loading/error states, and Help/Shortcuts generated from the command catalog. | A new user can identify workspace, model, active dispatch, and approval state without reading the protocol trace; screenshots cover empty, loading, error, and active states. |
| Release/self-update friction compounds UI complexity | M3/M4 keep build → dist → install → relaunch and rollback ownership; UI work supplies the command/settings surfaces those steps use. | One self-hosted build/install/relaunch cycle completes; rollback is documented; no silent self-update; privilege/TCC handoffs remain explicit. |

**Review integration constraints:**

- Technical/UI only: no new provider, memory, pricing, account, or market-entry milestones.
- Preserve behavior: chat, dispatcher, workspace, memory, skills, and mobile semantics stay unchanged.
- Decompose, do not merely delete: each extracted type needs a clear responsibility and test path.
- Keep macOS 14 as the deployment floor and avoid new third-party UI dependencies.
- Every phase leaves the app buildable and the current test suite green.

## Next up: Tailscale + SSH model fabric (replaces LM Link)

Direction chosen 2026-12-18 (Option 1): keep the runtime external — LM Studio or
any OpenAI-compatible `/v1` server — and replace LM Link with explicit Tailscale
topology plus SSH-forwarded, loopback-bound model endpoints. No built-in model
loader; cowcat.ai stays a front end/orchestrator.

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
| Sensitive button documentation | Resolved in-repo | README and SECURITY link [`docs/SENSITIVE.md`](SENSITIVE.md) directly; it is the canonical security definition of what Sensitive mode can and cannot do. No separate GitHub wiki/Pages page is required. |
| Notarized distribution | Shipped | Release `.pkg` installers since v0.72.10.50 (latest: v0.72.10.58, arm64 and x86_64) are signed with Developer ID Application + Developer ID Installer certificates, notarized by Apple, and stapled; no Gatekeeper bypass is needed. Reproduced locally by `COWCAT_AI_NOTARIZE=1 ./scripts/make_dist.sh` with the certificates and notary profile configured |
| Peer workspace access | Not started | Read-only browse and chat between cowcat.ai instances over the LAN |
| Agent-orchestrated workers and research | Future milestone | Primary agents can set up and determine workers with the help of the dispatcher, and initiate deep research jobs directly from the main window. Dispatched jobs are text-only today; tool-enabled workers require the ToolRegistry/ToolPolicy and the Sensitive-mode taint gate |
| Always-on / full-time operation | Not started | Launch at login/background agent service, recurring timers and file-change triggers, and headless wake; currently the GUI must stay open, while detached mobile chat plus `Mobile/wsk.py --once` (external cron/launchd) is the only long-running option |
| Self-update / local install loop | Partially covered by M3 | Build script produces the app locally, but there is no in-app auto-update or self-relaunch; replacing a root-owned bundle, granting Accessibility/TCC permissions, and System Settings changes remain user actions. The desktop shell timeout is 300 s by default, with up to 600 s per call via `timeout_seconds` |
| Native macOS UI | Planned | U0–U5 replace the custom shell with a native toolbar/sidebar/inspector, Settings window, tool windows, and accessible content, with explicit decomposition, concurrency-inventory, onboarding/status-clarity, and transcript accessibility gates |
| Tailscale + SSH model fabric | Design written | Replaces LM Link with tailnet topology + SSH-forwarded loopback `/v1` endpoints |
| CI coverage for new selftests | **Enforced** | Release gate `scripts/release_check.sh` (a CI step) fails any release whose registered selftests are not run by CI |
| LmStudio parity milestones | Partially superseded | Migration and capability parity now tracked as M0–M4 above; the remaining workflow-parity list stays open |
| Open-network providers | Opt-in | Endpoints for 8 providers (Hugging Face, OpenRouter, NVIDIA, Groq, Cerebras, Together, Mistral, DeepInfra) are defined but disabled with zero models; enable **Open-network models** in Settings → Dispatcher and add your own keys |
| Intel Mac builds | **Supported** | Intel (x86_64) is officially supported alongside Apple silicon since 0.72.10.49; matching arm64 and x86_64 artifacts ship from one version |
| Fully portable single binary | Considered for future expansion | A single self-contained binary with the workspace fully self-contained (bundled Python runtime, dispatcher, models/runtime state, and workspace carried together) so the app runs from anywhere with no install or external runtime |
| Windows builds | Declined | macOS only (Apple silicon and Intel); Windows is documented as unsupported |
| Release history | — | See `CHANGELOG.md` (latest release plus unreleased changes) and the GitHub releases page; older history is in Git |

## Security posture

No inbound LAN/WAN listeners: model servers bind loopback, and remote peers are
reached outbound (SSH tunnels; Tailscale, when enabled, is ACL-restricted). No
telemetry, no idle network traffic. Secure state and the dispatcher's key file
live under `~/.cowcat.ai` (owner-only 0700/0600); the app never reads the key.
Memory lives under `~/Documents/Master-Memory` with an unencrypted-PII write
guard (see [MEMORY.md](MEMORY.md)), and dispatcher queue reads are scoped to the
submitting workspace unless an operator overrides explicitly.

**Sensitive mode** is an application-level egress policy for cowcat.ai's own
model and dispatcher traffic only — not a firewall, VPN, or OS sandbox. It
blocks the agent's `web_search` tool and Google Drive connector, but does not
block shell commands you approve, other apps, or LM Studio itself. A chat that
has read Google Drive data stays on on-device/LAN-only models even when
Sensitive mode is off. See [`docs/SENSITIVE.md`](SENSITIVE.md) for the full
can/cannot definition.
