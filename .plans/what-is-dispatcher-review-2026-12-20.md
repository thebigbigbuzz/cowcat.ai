# “What is the Dispatcher?” — review record

Page: `docs/WHAT-IS-THE-DISPATCHER.md`
Authoring model: Gemini 3.8 Flash (cloud), fed the verified fact sheet,
`Dispatcher/SKILL.md`, and the dispatcher technical summary.
Review model: Gemini 3.6 Flash (cloud), strict fact-check against the fact sheet.

## Rounds

1. Draft review flagged three **UNVERIFIED** claims. Each was checked against
   the source and found true (five-minute circuit cooldown; Sensitive button in
   the bottom strip; the widened output budget before an empty/truncated reply
   fails), so the fact sheet was extended rather than the page weakened.
2. Second review: “two or three fallbacks” corrected to “up to three”; circuit
   breaker threshold made explicit; the dispatcher pane description narrowed to
   the protocol trace (not “admission decisions”).
3. Third review: fact sheet gained the runner’s auto-start/idle-exit behaviour
   and the LAN address forms accepted by Sensitive mode.
4. Final review: **pass**, no issues.

## Standing rule

Every release that changes dispatcher behaviour re-runs this check against the
release’s fact sheet; the page footer records the version it was checked
against.
