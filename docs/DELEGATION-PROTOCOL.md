# Delegation protocol (Dispatch mode)

How a cowcat.ai agent works locally, hands work to the dispatcher, and keeps
going while that work runs. Available to a model only when the pane is in
**Dispatch** mode; in Single mode none of these tools exist.

## 1. Local processes

- `run_shell` runs a command **inside the conversation's workspace** (the
  folder shown in the app bar). The working directory is the workspace, paths
  are sandbox-checked (symlinks resolved, escapes rejected), and output is
  captured.
- Default wall clock is **300 s** (five minutes). The agent can request up to
  600 s per call via `timeout_seconds`; `COWCAT_AI_SHELL_TIMEOUT` overrides the default for
  tests and advanced setups (the legacy `BIONIC_METAL_SHELL_TIMEOUT` /
  `METAL_BIONIC_SHELL_TIMEOUT` names are still read as fallbacks). On timeout
  the whole process group is killed, so nothing keeps running behind the
  agent's back.
- Long-running work therefore belongs in the dispatcher, not in `run_shell`.
  Short local steps (a test, a git status) stay local because they are faster
  than a round trip.

## 2. Non-blocking delegation (five steps)

1. **Declare job types.** The primary calls
   `dispatcher_plan {job_types: ["code", "research", ...]}` with the kinds of
   work it needs (a type keyword or a short description; up to six).
2. **Dispatcher answers with available models.** Each type comes back as one
   line: the dispatcher's recommended pick by current availability and its
   judgement, plus up to three alternatives; a type with no eligible model
   says `unavailable (...)`.
3. **Send sized packets.** `dispatcher_interact` submits one packet or up to
   eight with `tasks[]`; each packet is capped at `max_prompt_chars` (6,000 by
   default, 100,000 max) and may name a model from the plan or leave routing
   to the dispatcher. It returns job ids immediately. Workers are plain model
   calls with **no tools, shell or filesystem**: never tell a worker to open a
   file or run a command — include the content, or pass a task object
   `{path, instruction}` (file inside the workspace folder, up to 256 KB;
   raise `max_prompt_chars` to fit), `{ref: "memory:<slug>"}` (this workspace's
   store), or `{ref: "memory:master:<slug>"}` (the shared store) so the
   dispatcher reads the text into the prompt without it entering this
   conversation. Items may also override `delivery` or `thinking_budget`.
4. **Completion, then acceptance.** The primary reports the ids and ends its
   turn. When the job finishes the app appends a `DISPATCHER` completion
   notice (id, state, model, error - never the payload) and, for the default
   `push` delivery, starts a new turn so the primary is notified. The primary
   accepts the data explicitly with `dispatcher_result {id}`; reading a
   terminal result also acknowledges the handoff so it never re-delivers. By
   default `dispatcher_result` returns a compact **digest** (state, size, hash,
   record path, short head) and the rest is paged with `dispatcher_slice`;
   `mode=inline` returns text up to `max_chars` (400 default, 200 in a batch,
   max 8,000) and `mode=handle` returns metadata only. `ids[]` polls a batch.
   Progress events for one job are available from `dispatcher_updates`.
5. **The primary stays free.** Nothing waits inside the turn, so the user can
   keep typing while jobs run, the primary can take new commands or do other
   work, and a completion wakes the conversation only when it is idle (a
   notice that arrives while a turn is running is held for the next round).

Delivery modes on `dispatcher_interact` (`delivery`): `push` (default - wake
an idle pane with the notice), `inject` (notice waits for the next turn), and
`notify` (collect with `dispatcher_result` yourself). The app sets
`COWCAT_AI_DELIVERY_INJECT=1` and `COWCAT_AI_PUSH_WATCH=1` on every dispatcher
subprocess because it runs both consumers.

The Dispatch-mode tools mirror this protocol: `dispatcher_plan`,
`dispatcher_interact`, `dispatcher_updates`, `dispatcher_result`,
`dispatcher_slice`, `dispatcher_jobs`, `dispatcher_inbox`, `dispatcher_cancel`,
and `dispatcher_refresh_registry`.

`dispatcher_result {id, mode?, max_chars?, timeout_seconds?}`: `timeout_seconds`
is a bounded wait (0-600 s) only for when the user is explicitly awaiting that
exact result; it is not for watching background jobs. Polls with timeout 0
return at once.

## 3. Control dialogue (v2)

Every exchange uses the same compact shape, short keys, no prose:

| Step | Call | Reply |
| --- | --- | --- |
| plan | `{job_types: [..6]}` | one line per type: `pick model [provider/tier/class/privacy ctxN] | also ...` |
| submit | `{task, prompt?, model?, complexity?, needs?, delivery?}` | `{id, state}` |
| **batch submit** | `{tasks: [..8 prompts or {prompt|path|ref, instruction?, delivery?}]}` | one `id:state` line per subtask; add `:clipped` when the prompt hit `max_prompt_chars`, and `:fallback:<mode>` when delivery fell back |
| poll / accept | `{id, mode?, max_chars?, timeout_seconds?}` | digest (state, size, hash, record path, short head) by default; `mode=inline` returns `result: {reply, reply_chars, truncated}`, `mode=handle` metadata only; `error?` |
| slice | `{id, offset?, limit?}` | a slice of a finished reply (default 2,000 chars, max 8,000) — page instead of re-reading whole replies |
| **batch poll** | `{ids: [..16], include_done?: false, max_chars?}` | `id:state[:text]` lines; finished jobs omitted by default, so an all-finished batch returns a notice instead of the replies — pass `include_done: true` or poll one id to read them (`ids[]` ignores `mode`) |
| list | `{limit?, detail?: false}` | `id:state model` lines |
| wait | `{id, timeout_seconds}` | same as poll, blocks at most the timeout |
| cancel | `{id}` | `{id, state}` |

Prompts are hard-capped at 6,000 characters per packet (marker added when
cut; path and memory references are clipped to the same cap); split larger
inputs across packets. Clipping is reported back to the dispatching agent — a
`warnings` entry on a single submit, a `:clipped` marker on a batch line — so a
partial review is never mistaken for a full one. Poll payloads omit job event
logs unless explicitly requested.

**Thinking:** code dispatches default to no thinking (`thinking_budget: 0`), so
coder/reasoning models do not burn the output budget before answering. Pass
`thinking_budget` on the call or on a `tasks[]` item to override: `0` disables
thinking, `> 0` allows reasoning; omitting it keeps the dispatcher default. The
capabilities prompt, tool schema, and `dispatcher_interact` reply carry the
applied `thinking_budget`.

Every completed job's answer is also reviewed automatically and silently by a
separate free model when **Review finished queue jobs** is enabled (the default;
Settings → Dispatcher, `COWCAT_AI_AUTO_REVIEW=0`, or `config.json` →
`auto_review: false` turns it off); the 1-5 rating feeds dispatcher routing.
Nothing about the review is shown to the user and it creates no queue entry or
notification. Each job snapshots the setting at submission.

States: `queued -> running -> succeeded | failed`. `failed` carries `error`;
`succeeded` stores the full reply in `result.reply`. The `dispatcher_result`
tool returns a compact digest by default; `mode=inline` caps the returned text
at `max_chars` (400 default, 200 in a batch, max 8,000) with `reply_chars` and
`truncated` telling the agent whether to page with `dispatcher_slice`.

## 4. Token budget rules

- The request budget covers the whole call: standing memory, the skill index,
  the dispatcher protocol block and the serialized tool specs are charged
  first, then the conversation is trimmed into what remains. A trimmed chat
  keeps a one-line anchor of its original request, so long conversations do
  not lose the task intent.

- Task lines are short: one imperative sentence, target < 40 tokens.
- Never restate the conversation in a subtask; pass only what the sub-model
  cannot infer, and prefer a file path over pasted content.
- One poll costs tens of tokens, so poll **after** doing local work, not in a
  loop.
- Keep the default 800-character result cap unless the full text is needed;
  request the remainder once, deliberately.
- `dispatcher_jobs` defaults to compact `id:state` lines; use `detail: true`
  only for debugging.
- Submit parallel subtasks first, then poll all ids once, instead of waiting on
  each in turn.

## 5. Failure handling

- `failed` + `error` is terminal for that job; resubmit with a sharper task if
  it is worth retrying, otherwise report it.
- Transport failures on the local endpoint trigger the app's server auto-start
  and a single retry before the call is reported as failed.
- The dispatcher never routes work back to the conversation model, so a
  subtask cannot deadlock on its own parent.

## 6. Why this shape

The agent loop is sequential per tool call but the dispatcher is asynchronous:
submitting first and polling later lets one conversation keep several models
busy, keeps every payload bounded, and makes a stalled provider a `failed`
state rather than a hung session.

## 7. Optimization record

The protocol was reviewed by three models in two passes, as the project's
dispatcher is itself the tool being optimized:

| Pass | Model | Verdict / notable advice | Adopted |
| --- | --- | --- | --- |
| 1 | gemini-3.1-flash-lite | drop event logs from polls, batch the poll, avoid re-sending finished states | yes (batch poll, events opt-in) |
| 1 | Qwen3-14B-MLX | batch submit, pre-truncate long prompts, let the dispatcher choose the model | yes (tasks[], 6k prompt cap) |
| 2 | Qwen4-35B-A3B-abliterated (a policy-excluded device) | "ship v2 now"; default batch polls to non-terminal ids; collapse state vocabulary | yes (finished jobs omitted unless asked) |

Rejected, with reasons: binary/Protobuf transport (breaks debuggability, saves
little on short JSON), websocket push and callbacks (new moving parts for a
LAN tool), removing `wait` (it keeps idle agents from spinning), removing the
explicit `model` option (needed for pinning), session-handle rework (the app
already supplies workspace identity).

Measured effect of v2 on a typical 3-subtask delegation: one submit call and
one poll call instead of six round trips, and poll payloads are bounded at 400
characters per unfinished job.
