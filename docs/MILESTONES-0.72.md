# Milestones after 0.71.0 — adapted plan

**Status: approved 2026-12-18; revised 2026-12-23** to fold in the operational
review findings. M5 is implemented and green; M6.0 (taint gate) is next, before
M6. M8 now states its text-only/tool-enabled worker boundary; M9 records the
always-on operation and self-maintenance gap as post-0.74. M10 records
chat-window command queueing as post-0.74.

Supersedes the ordering in `docs/ROADMAP.md` where they disagree. Inputs: the
0.71.0 audit, `docs/migration-assessment.md`, and the two connector research
docs. Target: **0.72** for M5–M6, **0.73** for M7, **0.74** for M8.

## Review inputs

This plan was reviewed by five code-flagged models on 2026-12-18: the LAN
llama-swap Qwen3-Coder-30B and the local Qwen3-14B saw the plan **and** the
critical code (they are on this machine / the LAN); Qwen3-Coder-30B,
Qwen2.5-Coder-32B and Qwen3.8-27B (hosted) saw the plan **only**, because private
source does not leave the device for a WAN model. Findings applied below:
IPv6 LAN detection, fail-closed `authorize`, taint-gate ordering, sticky taint,
MCP env allowlist, symlink canonicalisation.

## Guiding constraints (unchanged, they decide the order)

1. **Local is its own tier** and is exempt from bounds; nothing here may change
   that or pool it with hosted tiers.
2. **No sensitive material to WAN models** — the taint gate is a *prerequisite*
   for any connector work, not a follow-up.
3. **One source of truth per feature** — no parallel skill copies, no second
   routing table, no write paths into connectors this cycle.
4. **Ship small, gate hard**: every milestone must extend
   `scripts/pre_release_test.sh` (and `dispatcher_stress.py` where it touches
   the dispatcher) before it can be called done.

## M5 — Skill parity (0.72) · **done** 2026-12-18

**Problem:** cowcat.ai indexes `~/.lmstudio/skills` but cannot read the bodies
(`WorkspaceBackend.resolve` jails paths). Global skills are dead pointers.

- Allow **read-only** access to the global skill roots (`~/.lmstudio/skills`,
  the bundled skills dir) through the tool backend, with a strict allowlist.
- **Canonicalise before comparing**: resolve symlinks and `..` first, then test
  containment against the canonical root. A string-prefix check on an unresolved
  path is bypassable by a symlink pointing at `/etc`.
- Escape tests: `../`, symlinks out of the root, absolute paths elsewhere — all
  still refused with the same message.
- M5 ships with M6 in 0.72: a skill that references an MCP tool must not look
  broken because the tool surface is missing.
- Skill body reads are `automatic` policy (they are instructions, not actions).
- Surface the skill a turn used in the pane (which SKILL.md was read) so the
  behaviour is explainable.

**Exit (met):** `LocalBackend` carries `readOnlyRoots` (default
`SkillStore.globalRoots()`), canonicalised before comparison; reads and listings
reach the installed libraries, writes and shell stay workspace-only, and a
symlink planted inside a skill root cannot reach `/etc`. Selftest checks:
`skill_root_readable`, `skill_root_read_only`, `skill_root_escape_blocked` — plus
the pre-existing workspace escape and symlink escape checks, all green.

## M6.0 — Taint gate (0.72, **before M6**) · days

Promoted from "prerequisite for connectors" to "prerequisite for anything that
brings outside text into a prompt", because MCP is such a thing.

- Tools and MCP results carry `sensitive: true`; a tool must declare
  `sensitive: false` explicitly to be trusted (default-deny).
- Taint is **sticky for the conversation**: once a sensitive block enters the
  context, every later turn in that session routes `this-device`/`trusted-LAN`
  until the user starts a new chat or clears it. Per-message taint is bypassable
  by mixing clean and sensitive turns.
- Hosted models are refused with a plain reason, and the pane shows a "local
  only" badge while the session is tainted.

**Exit:** tests for sticky taint, refusal, and clear; UI badge; no connector or
MCP tool can be enabled without the gate present.

## M6 — MCP client (0.72) · ~1 week

**Problem:** Bionic runs MCP servers; cowcat.ai has none, so half a workflow cannot
move.

- Stdio + streamable-HTTP transports; server list in Settings (command, args,
  env, enable).
- **Environment is an allowlist**: a server gets only the variables its entry
  names. Inheriting the host environment would hand every MCP server the
  dispatcher's API keys.
- Every MCP tool is registered through the existing `ToolPolicy` and
  `ToolReviewer` path — no second permission model.
- MCP calls count against **nothing** quota-wise (they are not model calls), but
  their *results entering a prompt* obey the taint gate once M7 lands.
- Failure isolation: a dead server greys its tools; it never blocks chat.

**Exit:** one reference server (filesystem or fetch) usable end-to-end; a dead
server degrades cleanly; tool policy honoured; gate extended.

## M7 — Connectors, read-only (0.73)

**M7.0 — taint gate (prerequisite, must land first).** Tool results carry
`sensitive: true`; when a prompt contains sensitive blocks, routing is forced to
`this-device`/`trusted-LAN` and hosted models are refused with a plain reason.
Ship with tests and a UI badge before any connector exists.

**M7.1 — WebDAV / Nextcloud.** No OAuth; URL + app password; PROPFIND + GET.
**M7.2 — OneDrive** (`Files.Read`). OAuth PKCE + Keychain.
**M7.3 — Dropbox** (`files.content.read`, `files.metadata.read`).

- Read-only enforced three ways: scopes requested, HTTP verbs allowed
  (GET/PROPFIND), tool surface (no write verbs exist).
- One tool vocabulary for every provider: `files.list`, `files.read`,
  `files.attach`. No `files.search` this cycle (that needs broad scopes and
  reviews).
- Caps: 512 KB per read, MIME allowlist, archives refused, filenames sanitised.

**Exit:** three providers behind one interface; tokens only in Keychain; taint
gate proven by test; disconnect revokes.

## M8 — Subagents (0.74) · 1–2 weeks

- Fan-out through the dispatcher queue (retries/leases already exist), results
  collected per pane; local models preferred, bounds respected.
- Each subagent is a bounded task with its own token ceiling; the parent never
  silently spends the whole budget.
- Current dispatcher jobs are text-only and never call tools. M8 must state the
  worker capability explicitly: review/research workers stay text-only; any
  worker that reads/edits the workspace or runs commands goes through the
  existing `ToolRegistry`/`ToolPolicy` path and the taint gate.
- UI: one row per worker with state, model, tokens, cancel.

**Exit:** N workers on one task; cancellation reclaims capacity; ledger shows the
split; no increase in unaccounted calls; worker capability is explicit in
records and UI.

## M9 — Always-on operation & self-maintenance (post-0.74) · unscheduled

**Problem:** cowcat.ai can be left open all day and used interactively, but it
is not a full-time unattended service. The main agent runs only while the GUI is
open; there is no launch-at-login/background service, recurring scheduler,
automation UI, or file-change trigger. Mobile chat's detached `screen` session
survives quitting the app, but needs a reachable LM Studio server and does not
wake the main chat. `Mobile/wsk.py --once` plus external cron/launchd is the
current workaround. There is also no built-in self-build/install/relaunch or
auto-update loop.

- Launch at login / optional background agent service, or an explicit headless
  entry point that can be driven by launchd without a GUI session.
- Recurring timers and event triggers (file change, queue completion, time)
  that wake an agent turn, distinct from one-shot dispatcher held jobs.
- Self-maintenance path for this repo: configurable shell timeout above the
  release-build time (currently 30 s default vs ~50 s build), a build → test →
  install → relaunch helper, and clear user hand-offs for root-owned installs,
  Accessibility/TCC grants, and System Settings.
- Conservative default tool policy for unattended runs, with per-trigger opt-in
  and an audit trail; no silent auto-update.

**Exit:** a scheduled trigger completes a workspace task unattended on a reboot
or login; the same agent can build/install/relaunch cowcat.ai with only the
documented privileged/TCC steps left to the user; every unattended run is
logged and cancellable.

## M10 — Chat-window command queueing (post-0.74) · unscheduled

**Problem:** a chat pane can only run one turn at a time and `ChatModel.send()`
is a no-op while `isStreaming`, so a follow-up typed during a long agent,
tool, or research turn is silently dropped. The only alternative is Stop,
which cancels the in-flight work. Users have to sit idle and retype each
message one at a time.

- Per-pane FIFO queue in `ChatModel`: a send while a turn is streaming
  enqueues the command instead of dropping it, and the next queued command
  starts automatically when the current turn finishes or errors.
- Queue is visible and editable above the composer: one chip per pending
  command with edit, reorder, and remove; a count badge appears on the send
  control when entries are waiting.
- **Stop stays explicit:** Stop cancels only the current turn and leaves the
  queue paused, with a clear "resume queue" action and a separate "clear
  queue"; nothing drains without the user seeing it.
- A failed turn pauses the queue and surfaces the error instead of
  replaying the rest of the queue blindly. Tool-approval prompts hold the
  queue until resolved; queueing never pre-approves a tool or shell command.
- Routing and safety checks run again at dequeue time, not enqueue time:
  the model, workspace, taint state, and sensitive-mode policy in force
  when a command actually starts are what apply.
- Queue entries are text commands only and are not dispatcher jobs: this
  does not add dispatcher lease/quota paths or a second scheduler; it only
  serializes turns within one pane.
- Switching panes or workspaces must not lose queued commands; a closed
  session discards its queue with a confirmation.

**Exit:** queue five or more commands during a long streaming turn and see
all of them run in order without retyping; Stop pauses without draining,
approvals are never skipped, errors pause visibly, and a pane switch keeps
the queue intact. Selftest/ui-test coverage for enqueue-while-streaming,
ordering, drain, stop/clear, error pause, approval hold, and re-validation
at dequeue, added to `scripts/pre_release_test.sh`.

## Folded-in quick wins (ride with whichever milestone touches the file)

| Item | Where | Effort |
| --- | --- | --- |
| Split-pane squeeze at minimum width | U-series / M5 | days |
| Provider 503 → plain "busy, retrying" with fallback | dispatcher | hours |
| Local tok/s in the MDL tooltip | status strip | hours |
| First-run wizard (detect LM Studio → load a starter model) | onboarding | days |
| Drive upload of each release (process, needs connector) | release | minutes |

## Explicitly not this cycle

- Connector **writes**, deletes, sharing changes.
- Whole-drive **search** (needs `drive.readonly` / `Files.Read.All` / Full
  Dropbox, i.e. reviews; also the biggest prompt-injection surface).
- Gmail read (restricted scope + CASA) — send-only stays the option.
- Native UI rewrite (U0–U5) — parallel track, unchanged.
- Launch-at-login/background agent daemon and recurring agent automation — M9,
  post-0.74 (dispatcher one-shot held jobs and external `wsk.py --once` remain
  the interim options).
- Windows/Intel targets.

## Risk register

| Risk | Mitigation |
| --- | --- |
| MCP server is a new code-execution surface | same approval path as `run_shell`; per-server enable; no auto-install |
| Connector scopes creep to "read all" for convenience | phase gate: no search until M7 ships and users ask |
| Taint gate bypassed by a tool that forgets the flag | default-deny: tools must declare `sensitive: false` explicitly to be trusted |
| Provider review delays (Drive/Box) | none of M5–M7 needs a review |
| Subagents multiply cost | per-worker ceilings + bounds already enforced |
| Unattended M9 runs execute shell commands without a user watching | conservative default policy, per-trigger opt-in, audit log, and cancellation |

## Gate changes required by this plan

- `pre_release_test.sh`: add `dispatcher_stress.py`, add sandbox escape tests,
  add taint-gate tests once M7.0 lands.
- `release_check.sh`: fail if a connector ships without a taint-gate test.
