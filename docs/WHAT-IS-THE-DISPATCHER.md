# What is the Dispatcher?

The Dispatcher is cowcat.ai's local model-routing and background-job service.
It lets your chosen chat model stay in charge of the conversation while
independent subtasks run on other eligible models. It also checks limits before
a call, records usage, retries suitable failures, and keeps a durable queue.

The dispatcher runs on your Mac as the bundled `router.py` helper. It is not a
public server, opens no listening port, and needs no separate service
management. Its configuration, keys, queue, and usage records live under
`~/.cowcat.ai/dispatcher/`.

**Current versions:** cowcat.ai 0.72.10.61 · dispatcher 0.14.38.

## Should you use Single or Dispatch?

Open the cowcat **execution and thinking** menu above the conversation:

- **Single:** the selected primary model performs the whole turn itself.
- **Dispatch:** the primary model may delegate independent subtasks through the
  dispatcher while remaining your conversation partner.

The **Dispatcher dashboard** (**⇧⌘D**) has the same choice as **Single model**
and **Dispatcher** under **Protocol**. Data Mining also uses the selected
dispatcher protocol when assigning roles.

Use Single for a straightforward conversation or when you want every step to
stay on one model. Use Dispatch for work that can be split into independent
research, summarization, extraction, or code-related subtasks.

## Who does what?

- **Primary agent:** the model you selected in chat. It talks with you, plans
  the work, and makes every agent tool call.
- **Dispatcher:** chooses eligible worker models, admits and runs delegated
  jobs, tracks usage, and returns results to the primary agent.
- **Worker model:** answers the delegated text prompt. It does not get the
  agent's file, shell, web, Drive, or memory tools.

The dispatcher never replaces your primary model mid-conversation and never
runs shell commands or edits files itself.

## A delegated request, end to end

![Diagram showing a delegated request moving from the primary agent through dispatcher filtering, admission, execution, and result delivery](images/dispatcher-flow.svg)

1. **Submission:** the primary agent describes a subtask and its requirements,
   such as context size, JSON, or vision.
2. **Discovery:** the dispatcher considers available local, LAN, and configured
   hosted models.
3. **Filtering:** privacy, capability, paid access, quota, device exclusions,
   and circuit-breaker rules remove ineligible models.
4. **Ranking:** remaining models are scored for task fit, quality, speed, cost,
   privacy, and recent reliability.
5. **Admission:** request, token, spend, and loop limits are checked before the
   provider is contacted.
6. **Execution:** the selected worker answers. A retryable failure can retry or
   move to an eligible fallback.
7. **Delivery:** the result is recorded and returned to the asking chat. The
   primary agent decides how to use it.

## How model selection works

![Diagram showing dispatcher hard filters followed by quality, speed, cost, privacy, and reliability scoring](images/dispatcher-selection.svg)

### Filters come first

A candidate must satisfy every applicable rule:

- **Privacy:** this-device, trusted-LAN, or WAN-allowed.
- **Task needs:** modality, context, JSON, and other declared capabilities.
- **Paid access:** paid models stay out unless the machine-wide **Paid** switch
  and any provider-specific approval requirements allow them.
- **Quota and bounds:** exhausted daily or rolling-minute allowances are not
  selected.
- **Reliability:** a model with repeated recent failures can be placed in a
  short circuit-breaker cooldown.
- **Exclusions:** blacklisted models and excluded devices are skipped.

### Then eligible models are ranked

The dispatcher uses the selected policy—balanced, fastest, cheapest, best
quality, private, or high stakes—together with observed latency, successful
outcomes, empty/truncated replies, cost, and privacy. It records a primary
choice and eligible fallbacks so the decision can be inspected.

If nothing qualifies, the job fails with a reason instead of silently sending
the prompt somewhere unapproved.

## Limits without the hourly cap

**There is no hourly request cap.** The former 80-requests-per-hour provider
family limit has been removed. Hourly counts still appear in `router.py bounds`
for visibility, but they never refuse a call.

Other safeguards remain:

- daily request and input-token allowances per hosted provider family;
- rolling per-minute request and token limits;
- a shared monthly spending cap;
- a duplicate-request loop guard;
- provider-side quotas and billing limits.

Local and LAN models are exempt from the shared hosted caps and appear as
**EXEMPT** in bounds output. **Settings → Dispatcher → Daily token caps** can
turn off daily token limits globally or for a hosted class; request, rate,
spend, and loop limits remain active.

A cap refusal occurs before a provider call, so that attempt does not spend
provider quota. Interactive Gemini requests that hit only a rolling per-minute
window can wait for the next slot and show the wait in chat. Daily exhaustion
fails immediately.

## Privacy boundaries

| Domain | Allowed destinations |
| --- | --- |
| `this-device` | Models on This Mac |
| `trusted-LAN` | This Mac and eligible private-network providers |
| `wan-allowed` | Local, LAN, and configured hosted providers that pass the other filters |

### Sensitive mode

Use **sidebar → Status → Sensitive** or **Settings → Dispatcher → Sensitive
mode** to restrict both chat and dispatch to This Mac or a fully LAN-only
server. Sensitive mode blocks hosted providers, public endpoints, LM Link, the
agent's web-search tool, Google Drive tools, and web-scoped research.

A LAN selection is visibly marked because prompts still leave this Mac.
Sensitive mode is not a firewall: approved shell commands, other apps, and LM
Studio itself are outside its boundary. See [SENSITIVE.md](SENSITIVE.md) for the
full security definition.

A chat that has read Google Drive data is independently pinned to on-device or
LAN-only models, and dispatcher delegation is refused for that chat.

### LAN peer sharing

Optional dispatcher nodes on the same LAN can exchange sanitized model
inventory, aggregate usage, queue counts, and quality statistics over
authenticated SSH remote execution. They do not share prompts, answers,
workspace names, task text, API keys, or file paths. No listening port is
opened. Disable sharing with `COWCAT_AI_LAN_PEERS=0` or the dispatcher's
`lan_peers.enabled` configuration.

## The dashboard and live status

Open **Dispatcher** in the sidebar or press **⇧⌘D**.

![Dispatcher dashboard showing protocol and policy controls, local and LAN usage, queue history, active workspaces, and cost](images/router.png)

The dashboard shows:

- the active protocol and routing policy;
- Mobile routing, Wake models, and Paid controls;
- provider usage and allotments;
- open tasks and the request queue, with cancel/retry actions;
- workspaces active today, the model blacklist, and actual/notional cost.

In the main window, the **Dispatcher** activity pane reads **off**, **armed**,
or **live** and shows the protocol trace. Provider readiness is in **sidebar →
Status**. Active job timers appear in the chat controls row; hover one for its
model, provider, and workspace.

## Durable queue and recovery

Delegated jobs are stored on disk and move through queued, running, succeeded,
failed, cancelled, and delivered states.

![Diagram showing a dispatcher job moving through the durable queue, execution, delivery, and retry paths](images/dispatcher-queue.svg)

- Jobs survive closing a chat or restarting cowcat.ai. Interrupted running jobs
  are requeued when the runner restarts, subject to their attempt limits.
- Each job belongs to its submitting workspace. Normal queue reads see only
  that workspace; an operator can explicitly override with `--force` or
  `COWCAT_AI_OPERATOR=1`.
- Worker output is drained into bounded buffers so a runaway reply cannot block
  a pipe or grow without limit.
- Code dispatches default to thinking off unless reasoning is explicitly
  requested.
- Local/LAN jobs have a long configurable timeout under **Settings →
  Dispatcher → LAN/local timeout**.
- **Review finished queue jobs** controls optional second-model quality review
  and the related background interaction-review loop.

### Autoswitch

When a worker fails with a retryable provider or network error, autoswitch can
route the same subtask to the next eligible fallback. The job keeps its
identity, already-failed models are excluded, the original privacy boundary is
preserved, and the switch is recorded on the job.

## Questions people ask

**Does the dispatcher use tokens while idle?**

No delegated model calls run while the queue is idle. Lightweight local
inventory/status work does not generate model answers.

**Can the dispatcher read my project or run commands?**

No. It processes the text handed to it by the primary agent. Only the primary
agent has cowcat.ai's workspace and shell tools, subject to your approval
policy.

**Does Dispatch require internet access?**

No. Local and eligible LAN models can be used without hosted providers. Web
research and hosted providers naturally require their respective networks.

**Does switching back to Single delete the queue or history?**

No. It stops new delegation; existing conversations and dispatcher records
remain on your Mac.

**What happens when no model qualifies?**

The request fails with the relevant capability, privacy, quota, or reliability
reason. The dispatcher does not silently widen the boundary.

**Where are provider keys stored?**

In the dispatcher's owner-only (`0600`) configuration under
`~/.cowcat.ai/dispatcher/`. Key values are not written to logs, job records, or
LAN peer snapshots. GitHub Copilot uses your existing GitHub CLI login.

For CLI, JSON, queue, and Swift bridge details, see
[Dispatcher API reference](../Dispatcher/docs/API.md). For everyday app
controls, see the [User Guide](../GUIDE.md).

---

Checked against cowcat.ai **0.72.10.61** and dispatcher **0.14.38** on
2026-12-30. If this page and the current app disagree, treat the app and source
as authoritative and report the documentation issue.
