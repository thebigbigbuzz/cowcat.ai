# Status and roadmap

> **Pre-release alpha — 2027-01-01.** Current app: **0.72.10.63**. Dispatcher:
> **0.14.39**. Latest published release: **v0.72.10.63**. Maintainer-directed
> features and fixes ship as patch-level releases; see
> [DEVELOPING.md](DEVELOPING.md) for the change policy.

## Current release

cowcat.ai 0.72.10.63 is available for Apple silicon (`arm64`) and Intel
(`x86_64`) as signed, notarized, stapled `.pkg` installers. The app bundles its
Python dispatcher runtime and requires macOS 14 or later.

Release highlights:

- **Every turn now reaches the model.** Model history is built per turn: an
  unfinished turn travels as its query plus a line naming what happened to it,
  long turns are capped to their newest rounds, the newest turn is never
  dropped, and a request can no longer end on a tool call with no result.
- **Auto prompt sizing uses each model's true context window.** Gemini,
  open-network, local and LAN rows fill the window their catalog publishes,
  minus room for the published reply ceiling; only an unknown window falls
  back to a shared 32k default.
- **One-line tooltips.** The cloud-context pulldown, Mobile routing and Paid
  toggles, and the cache-hit counter state their behaviour in a single
  sentence instead of a wrapped paragraph.
- **Daily token cap of 0 means unlimited.** `bounds.daily_tokens = 0` lifts the
  dispatcher's daily token cap instead of refusing every call; daily request
  and daily token caps now share the 0 = unlimited rule, with per-minute rates
  and monthly spend keeping 0 = zero.
- **Routed reasoning models get their published output ceiling.** Open-network
  models send the provider-published `max_output_tokens` instead of the
  4096-token transport default, so reasoning models no longer return an empty
  truncated reply.
- **Sidebar telemetry rows.** Token counter (+ model memory badge), context
  gauge, and cloud-context pulldown each get their own row.
- **More reliable Settings and tools.** Daily-token-cap changes stay in order,
  concurrent provider refreshes are protected, and every sidebar tool reopens.
- **Current guide and screenshots.** Documentation follows the native shell and
  uses fictional Project Atlas content throughout the six refreshed captures.
- **No hourly dispatcher request cap.** Hourly usage remains informational;
  daily request, rolling-minute, token, spend, and loop-guard limits remain.
- **No blank-chat pile-up.** New chats are window-local drafts until their
  first message, and New Chat targets only the window that requested it.
- **Reliable Settings entry points.** Manage workspaces, Skills, and Settings
  tool buttons open the native Settings scene; Cancel/Done discard drafts.
- **Native macOS shell.** NavigationSplitView sidebar, system toolbar, six-tab
  Settings, single-instance tool windows, standard menus, semantic chrome, and
  transcript selection/copy/find/VoiceOver support.
- Separate provider key slots, chat rename, remaining-token/context indicators,
  300-second default shell timeout, failed-turn history filtering, Gemini
  rolling-minute waits, and hosted-credit fallback.

See [CHANGELOG.md](../CHANGELOG.md) for the authoritative release notes.

## Working today

### Chat and agent

- Local, LM Link, remote OpenAI-compatible, Gemini, GitHub Copilot (including
  Auto and Responses API), LM Studio Cloud, and enabled open-network models.
- Per-workspace chats, rename/delete, window-local drafts, multiple windows and
  tabs, selectable/searchable transcript, and adjustable pane text sizes.
- Workspace-sandboxed file tools, approval-gated normal-user shell, public web
  search, unlimited tool rounds option, and 1–600-second explicit command
  timeouts (300 seconds by default).
- Sensitive mode for on-device/fully-LAN-only routing, with WAN, LM Link, web
  search, Google Drive, and web research blocked at the app/dispatcher boundary.

### Models and routing

- Model Server controls for local and LM Link models, network discovery,
  trusted remote endpoints, and separate provider key slots.
- Dispatcher policies, capability/privacy filters, measured model fitness,
  circuit breakers, fallbacks/autoswitch, durable queue, cost ledger, and
  per-family bounds with no hourly cap.
- Local/LAN exemption from shared hosted caps; configurable daily token caps,
  paid gate, open-network enablement, and LAN/local timeout.
- Optional post-job and interaction reviews, learned standing instructions,
  wake-local-models, mobile routing, and SSH-only LAN peer statistics.

### Projects and research

- Local folders, LM Link, trusted remote HTTP, and SSH workspaces.
- Data Mining with plan review, 1–8 workers, source ledger, citation audit,
  checkpoints/resume, and saved reports.
- App-owned skill library and GitHub skill discovery/install review.
- Memory under `~/Documents/Master-Memory`, private workspace stores,
  per-workspace master grants, PII/credential write checks, and ballots.
- Opt-in full-scope Google Drive connector with Keychain tokens and permanent
  local/LAN chat taint after Drive content is read.
- Markdown viewer, Remote Files, and detached SSH/screen mobile chat.

### Native UI

The U0–U5 native-interface workstream is implemented in the current release:
the old custom app bar and bottom status strip are gone. Provider health,
Sensitive mode, context, cloud context, and model memory now live in the
sidebar's **Status** section. Settings has **General, Models, Connectors,
Dispatcher, Tools, Skills**; memory is under Connectors and version information
under General.

Requirement definitions live in [UI-REQUIREMENTS.md](UI-REQUIREMENTS.md).
Generated results and remaining manual accessibility/appearance evidence are
in [ui-compliance-evidence.md](ui-compliance-evidence.md); pending checks are
not represented as completed manual verification.

## Operational boundaries

- The main desktop agent runs while the GUI app is open. There is no general
  launch-at-login agent daemon, recurring automation UI, file-change trigger,
  or built-in self-update.
- Detached mobile chat is the exception: its `screen` session can survive an
  app quit, but it needs a reachable model server and does not wake the main
  chat.
- File tools are workspace-sandboxed; `run_shell` is a normal user shell behind
  the selected approval policy and is not confined to the workspace.
- Installing into privileged locations, granting Accessibility/TCC permissions,
  and changing System Settings remain user actions.
- Dispatched jobs are text-only. Tool-enabled background workers remain future
  work and must preserve ToolRegistry/ToolPolicy and sensitive-content gates.

## Next: session migration and self-hosted workflow

The migration milestones move an existing agent workflow—workspace, history,
standing rules, and release loop—into cowcat.ai without weakening approval or
privacy boundaries.

| Milestone | State | Exit criterion |
| --- | --- | --- |
| **M0 — Verification pass** | In progress | Current native shell has recorded requirement evidence; remaining manual gaps are named and corrected or accepted explicitly |
| **M1 — Memory and skills continuity** | Shipped | AgentContext applies standing rules and the bounded skill index without being told where memory lives |
| **M2 — Import fidelity** | In progress | An imported session round-trips visibly, including reasoning, ordering, and tool-execution state; no LM Studio/LM Link code or resources are used by the importer |
| **M3 — Release-workflow parity** | Proposed | Build → test → dist → install/relaunch can run inside cowcat.ai with explicit publish, privilege, and rollback hand-offs |
| **M4 — Cutover and rollback** | Not started | Two real end-to-end tasks and one self-hosted build/install/relaunch cycle complete, with rollback and interactive-vs-background limits documented |

M3 already has longer shell timeouts and native command/settings surfaces. It
still requires an explicit safe replace/relaunch flow; silent self-update is not
planned.

## Next: Tailscale + SSH model fabric

The planned replacement for LM Link keeps model runtimes external and uses
SSH-forwarded, loopback-bound OpenAI-compatible endpoints. LAN-only SSH comes
first; Tailscale adds topology and monitoring only after the transport works.

| Milestone | State | Exit criterion |
| --- | --- | --- |
| **T0 — Design** | Written | Loopback-only end services, strict SSH host-key checking, no LAN bind |
| **T1 — SSH transport on LAN** | Proposed | A peer's loopback `/v1` server is reachable through a reusable SSH tunnel that closes at exit |
| **T2 — Dispatch integration** | Proposed | Catalog and dispatch include cached `tailnet:` models; plain catalog reads open no SSH connection |
| **T3 — Tailnet discovery and monitor** | Proposed | Topology, path, and per-peer model changes are reported from user-provided Tailscale tooling |
| **T4 — Remove LM Link** | Proposed | LM Link/device-segmented IDs are removed only after T1–T3 prove the replacement |

## Requests and longer-term items

| Item | State | Notes |
| --- | --- | --- |
| Telegram / Discord bridge | Planned | Remote control of a running session |
| Native phone companion | Partially covered | SSH/screen mobile chat works; a native iPhone/Android app remains open |
| Recurring scheduled jobs | Partial | One-shot held dispatcher calls exist; no in-app recurring scheduler or file-change trigger |
| Model load percentage | Nice to have | Start/finish is reported; percentage needs the CLI's TTY progress stream |
| Peer workspace access | Not started | Read-only browse/chat between cowcat.ai instances on a LAN |
| Agent-orchestrated tool workers | Future | Requires tool policy and sensitive-content isolation for background workers |
| Always-on operation | Not started | Launch-at-login/background agent, recurring timers, and headless wake |
| In-app self-update | Not planned as silent automation | Local build/install remains an explicit, reviewable maintenance flow |
| Fully portable single binary | Under consideration | App, runtime, dispatcher, models/state, and workspace carried together |
| Multi-user auth | Not planned | Deliberately single-user |
| Windows builds | Declined | macOS only |
| Open-network providers | Shipped, opt-in | Enable in Settings → Dispatcher and add separate provider keys |
| Intel builds | Shipped | Officially supported beside Apple silicon |
| Notarized distribution | Shipped | Current arm64 and x86_64 packages are signed, notarized, and stapled |
| Release/selftest CI coverage | Enforced | The release gate fails unregistered or unwired selftests |

## Security posture

There is no inbound dispatcher listener. Model servers are expected to bind
loopback or explicitly trusted LAN endpoints; peer sharing uses outbound SSH
with strict target checks. There is no telemetry or cowcat.ai account system.
Secure dispatcher state and provider keys live under `~/.cowcat.ai` with
owner-only permissions. Queue reads are workspace-scoped unless an operator
explicitly overrides them.

Sensitive mode is an application-level egress policy, not a firewall, VPN, OS
sandbox, or encryption system. It does not block approved shell commands,
other apps, or LM Studio itself. See [SENSITIVE.md](SENSITIVE.md) and
[SECURITY.md](../SECURITY.md) for the complete boundaries.
