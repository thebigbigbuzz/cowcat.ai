# Review brief

You are reviewing the production dispatcher core of cowcat.ai. It is one Python
file (~10,000 lines) that decides which model runs a task, enforces quota and
paid gates, executes Gemini and OpenAI-compatible calls, and runs a durable
background queue for agent delegation. It ships inside a macOS app and is also
loaded as an agent skill, so it is real production code with real money and
privacy consequences.

## What I need

1. **Fixes** — defects that are wrong *as written*: correctness, accounting,
   concurrency, security, privacy, data loss, error handling, resource leaks.
2. **Updates** — behaviour that works but should change: contract drift between
   docs and code, misleading fields, dead code, fragile assumptions, missed
   edge cases, performance traps.
3. **New features** — small, high-value additions that fit the existing design
   (one file, stdlib only, CLI + JSON, no listener). Propose only what the code
   clearly needs; do not redesign the product.

## Ground rules

- Judge against the **expected function report**. Quote the invariant id (e.g.
  `A1`, `E4`) that a finding violates.
- Cite every finding as `function_name (lines a–b)` using the line numbers in
  the source listing. If a defect spans functions, list the entry point first.
- **Only report what you can justify from the code shown.** No guessing about
  code that is not in the listing. If you need to see something that is not
  there, say so explicitly under "Open questions".
- No style-only comments. A style note is allowed only when it hides a bug
  (e.g. shadowed name, mutable default, ambiguous precedence).
- Do not propose breaking CLI or JSON compatibility unless the current
  behaviour is unsafe; if you do, give the migration path.
- Prefer concrete patches: show the smallest correct change (a few lines), not
  a rewrite of the region.

## Severity

- **critical** — data loss, spend/accounting error, privacy escape, secret
  exposure, or a crash that takes out the queue or ledger.
- **high** — wrong result, silent failure, bypass of a gate/policy, or a
  concurrency bug that corrupts state under normal use.
- **medium** — misleading output, resource/perf trap, missing validation on a
  realistic input, contract drift that will bite an integrator.
- **low** — hardening, dead code, unclear failure message, small polish.

## Output format

Return Markdown, nothing else. No preamble.

### Findings

For each finding, in severity order:

```
### F<n> [critical|high|medium|low] <one-line title>
Invariant: <A1, B3, ...>
Where: `func_name (lines 1234-1289)`
What: <what the code does>
Why: <concrete failure scenario — inputs/state that trigger it>
Fix: <minimal patch, code block if useful>
Test: <one test that would have caught it>
```

### Updates

Numbered list. Each item: what to change, where, and what improves.

### New features

Numbered list. Each item: the gap, the smallest design that closes it, and the
CLI surface.

### Open questions

Anything you could not determine from the listing.

## Scoring the review

Be exhaustive on correctness and security before breadth. A short list of real
critical bugs is worth more than a long list of speculation. If a subsystem is
sound, say so in one line at the end ("Reviewed and found sound: ...").
