# macOS UI compliance requirements (R1–R12)

> **Pre-release alpha.** This document defines the requirement identifiers
> (R1–R12) and the verification matrix (§9) referenced by `docs/ROADMAP.md`
> milestones U0–U5. Each requirement is testable: it names the observable
> property a checker (human or script) can assert. The deployment floor is
> macOS 14; Liquid Glass arrives on macOS 26+ through standard components.

## Scope

Applies to the cowcat.ai macOS app shell, Settings, tool windows, transcript,
and identity surfaces. Does not change chat, dispatcher, or workspace
behavior. Amber (#FFB000 accent family) remains only as the accent and an
optional transcript theme once U1 lands.

## R1 Windows

- **R1.1** Every top-level surface is a real `NSWindow`-backed scene; no
  window uses `.windowStyle(.hiddenTitleBar)` as a substitute for chrome.
- **R1.2** Windows are resizable down to the smallest size their content
  supports; the main window is fully usable at 980×640.
- **R1.3** Long-lived tools (Model Server, Data Mining, Dispatcher, Skills,
  Markdown, Mobile, Remote Files) are single-instance windows that name their
  workspace in the title or a labeled header.
- **R1.4** Only two sheet styles remain app-wide: tool approval and the LmStudio
  import flow. Every other former sheet is a window or a Settings pane.

## R2 Toolbar

- **R2.1** The main window uses the system toolbar (`NavigationSplitView` +
  `.toolbar`), not a custom app bar view.
- **R2.2** Toolbar items are SF Symbols or the app's identity glyph, with
  help tags; no text-only custom buttons in the toolbar.
- **R2.3** The bottom status strip is removed or expressed as window-status
  items; no custom bar duplicates menu commands.

## R3 Navigation

- **R3.1** Sidebar navigation uses `List(selection:)` in a
  `NavigationSplitView`; selection state is observable and restorable.
- **R3.2** An inspector pane exists for per-item detail and is toggleable
  from the toolbar and the menu.
- **R3.3** Keyboard: Full Keyboard Access reaches every control; no
  mouse-only affordances in the main shell.

## R4 Menu bar

- **R4.1** Full standard menu coverage: Apple, app, File, Edit, View, Window,
  Help. Edit includes Undo/Redo, Cut/Copy/Paste, Select All, Find.
- **R4.2** Every toolbar action appears in the menu bar with a unique standard
  shortcut (⌘-family, no duplicates across commands).
- **R4.3** The Settings item appears exactly once, in the app menu, bound to
  ⌘,; no second "Settings"/"Preferences" entry anywhere.

## R5 Settings

- **R5.1** Settings is a `Settings` scene (⌘,) with six panes: General,
  Models, Dispatcher, Connectors, Memory, Skills.
- **R5.2** The last-used pane is restored on reopen; the first pane is General.
- **R5.3** Each pane uses standard form layout, system toggles/pickers, and
  inline validation; no custom sheets inside Settings.

## R6 Modality & tool windows

- **R6.1** Tool approval is a sheet attached to the owning window; the Return
  key does not approve (Enter/⌘↩ only, or an explicit button).
- **R6.2** Each long-lived tool window (R1.3) is reachable from the menu bar.
- **R6.3** Modal sheets never stack more than one deep.

## R7 Materials & chrome

- **R7.1** No forced `.preferredColorScheme(.dark)` on shell chrome; the app
  follows the system appearance (transcript may keep its own theme).
- **R7.2** Standard materials (sidebar, header, sheet backgrounds) are used;
  custom opaque fills only where a material would fail contrast.
- **R7.3** Reduce Transparency is honored: no information exists only as a
  translucency effect.

## R8 Color

- **R8.1** Chrome uses semantic colors (`Color.accentColor`, system label/
  secondary/background colors) — not fixed hex tokens — except the amber
  accent identity and the optional transcript theme.
- **R8.2** Status colors never encode meaning by hue alone (icon or text
  accompanies every state dot).
- **R8.3** Light and Dark mode both pass the contrast floors: body text
  ≥4.5:1, non-text indicators ≥3:1 (measured, recorded in §9 evidence).

## R9 Typography

- **R9.1** Chrome uses system fonts and Dynamic Type sizes (`.body`,
  `.callout`, etc.); the 1.2× custom scale applies only to the transcript's
  optional theme.
- **R9.2** Text resizes with the system text-size setting without clipping in
  the main shell.

## R10 Controls

- **R10.1** Standard controls (Button, Toggle, Picker, Menu) with system
  styling; custom-drawn controls only where no standard exists.
- **R10.2** Destructive actions use the `.destructive` role or a confirmation.
- **R10.3** Focus rings are visible on every interactive control in both
  appearance modes.

## R11 Transcript & content

- **R11.1** Transcript text supports selection and Copy (⌘C) via standard
  text behavior.
- **R11.2** Find (⌘F) operates within the transcript.
- **R11.3** VoiceOver reads transcript content in logical order, including
  role and status of each entry.
- **R11.4** Hard gate: R11.1–R11.3 all pass before U4 claims this
  requirement. A Metal fallback without selection does not satisfy it.
- **R11.5** Markdown rendering inside the transcript and the Markdown viewer
  uses the same content model; no divergent parsers.

## R12 Identity

- **R12.1** Layered app icon (standard macOS icon grid) ships in the bundle.
- **R12.2** About box shows name, version, copyright, and links; Help menu
  opens documentation; `Info.plist` identity matches the bundle.
- **R12.3** Shortcuts documentation is generated from the command catalog, not
  hand-maintained.

## §9 Verification matrix

Evidence is recorded per requirement, per app version, in
`docs/ui-compliance-evidence.md` (created by U0's compliance selftest):

| Requirement | Verified by | Tool |
| --- | --- | --- |
| R1–R3 | U1 exit | `--ui-compliance-test` + AX audit (`scripts/ui_automation_tests.py`) |
| R4–R5 | U2 exit | `--ui-compliance-test` + menu walk in exhaustive tests |
| R6 | U3 exit | `--ui-compliance-test` |
| R7–R11 | U4 exit | `--ui-compliance-test` + Accessibility Inspector + VoiceOver manual pass |
| R12 | U5 exit | `scripts/check_project_identity.py` + full matrix manual pass |

Matrix pass criteria for U5: Accessibility Inspector (no unlabeled controls),
VoiceOver (full transcript traversal), Full Keyboard Access (all controls
reachable), Light/Dark/Increase Contrast/Reduce Transparency screenshots for
the main shell in empty, loading, and error states.