# macOS UI Compliance Specification

**Status:** proposal, 2026-12-18
**Scope:** the cowcat.ai app target (`Sources/CowcatAI/`), its window/modeless UI,
menus, settings, tools, icon, and accessibility behavior.
**Non-goals:** dispatcher/mobile behavior, packaging/signing changes, the Metal
renderer's internals (evaluated separately in the plan), and visual branding
beyond what the platform allows.

This document is the **spec** for
[the migration plan](superpowers/plans/2026-12-18-macos-native-gui.md). The plan
says how to get there; this file says what "there" is and why.

**Summary**

- Current macOS design is Liquid Glass (refined in macOS 27): standard toolbars,
  sidebars, sheets, and controls pick it up automatically; custom chrome
  backgrounds fight it.
- cowcat.ai violates explicit guidance in eight areas: custom app bar instead of a
  toolbar, forced dark appearance and hardcoded palette, custom monospaced chrome
  type, capsule/chip controls, a bottom status strip, Settings and long-lived
  tools presented as sheets, hand-rolled split handles, and an incomplete menu
  bar.
- The transcript (Metal) also lacks selection, copy, find, and VoiceOver text,
  which the accessibility guidance requires.
- Target: native window + toolbar + sidebar + inspector, a real Settings window,
  tool windows, semantic colors/type, one command catalog, and accessible
  content. Amber survives as the accent and an optional transcript theme.
- Work is broken into 19 tasks in five phases; the transcript engine is the one
  hard gate (performance must not be traded for compliance, or vice versa).

---

## 1. Baseline facts

| Item | Value |
| --- | --- |
| Host system | macOS 27.2.1 (build 26B131), Apple silicon |
| SDK | macOS 27.2, Swift 6.4.2 |
| Deployment target | macOS 14.0 (`Package.swift`, `LSMinimumSystemVersion`) |
| UI stack | SwiftUI `App` + AppKit bridges; custom Metal transcript; no SwiftPM deps |
| Current version | 0.71.2 (dispatcher 0.11.1) |
| Design language | Liquid Glass, refined in macOS 27 ("Golden Gate"): uniform toolbars, edge-to-edge sidebars, a system Liquid Glass tint slider, more detailed app icons |

**Interpretation of "fully macOS compliant":** every window is a standard
window, every command is in the menu bar, every control is a system control with
system colors, type, and metrics, the app follows the user's appearance and
accessibility settings, and standard keyboard/pointer/VoiceOver behaviors work.
The app may still have a distinct content identity (a transcript theme), the way
Terminal.app does.

### Sources (reviewed 2026-12-18)

| Area | Source |
| --- | --- |
| Platform overview | [Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos) |
| Windows, window states, bottom bars | [Windows](https://developer.apple.com/design/human-interface-guidelines/windows) |
| Toolbar structure, grouping, items | [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) |
| Sidebar structure and behavior | [Sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars) |
| Split views and dividers | [Split views](https://developer.apple.com/design/human-interface-guidelines/split-views) |
| Menu bar anatomy and standard menus | [The menu bar](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar), [Menus](https://developer.apple.com/design/human-interface-guidelines/menus) |
| Settings window | [Settings](https://developer.apple.com/design/human-interface-guidelines/settings) |
| Sheets, alerts, popovers, panels, modality | [Sheets](https://developer.apple.com/design/human-interface-guidelines/sheets), [Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts), [Popovers](https://developer.apple.com/design/human-interface-guidelines/popovers), [Panels](https://developer.apple.com/design/human-interface-guidelines/panels), [Modality](https://developer.apple.com/design/human-interface-guidelines/modality) |
| Materials and Liquid Glass | [Materials](https://developer.apple.com/design/human-interface-guidelines/materials), [Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass), [Applying Liquid Glass to custom views](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) |
| Color, Dark Mode, contrast | [Color](https://developer.apple.com/design/human-interface-guidelines/color), [Dark Mode](https://developer.apple.com/design/human-interface-guidelines/dark-mode) |
| Typography | [Typography](https://developer.apple.com/design/human-interface-guidelines/typography) |
| Layout and adaptability | [Layout](https://developer.apple.com/design/human-interface-guidelines/layout) |
| Controls | [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons), [Progress indicators](https://developer.apple.com/design/human-interface-guidelines/progress-indicators), [SF Symbols](https://developer.apple.com/design/human-interface-guidelines/sf-symbols) |
| Keyboard | [Keyboards](https://developer.apple.com/design/human-interface-guidelines/keyboards) |
| Accessibility | [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility) |
| Full screen | [Going full screen](https://developer.apple.com/design/human-interface-guidelines/going-full-screen) |
| App icon | [App icons](https://developer.apple.com/design/human-interface-guidelines/app-icons) |
| 2026/2027 API changes | [SwiftUI updates](https://developer.apple.com/documentation/updates/swiftui) (June 2026) |
| macOS 27 design refinements | [Apple Support 127257](https://support.apple.com/en-us/127257) |

HIG change-log dates observed in these pages: toolbars and buttons
2025-12-16, sidebars 2026-06-08, sheets 2026-03-24, app icons 2026-10-28,
SwiftUI toolbar APIs June 2026. Where the HIG and an older WWDC talk differ, the
HIG page wins.

---

## 2. Requirements

Each requirement is written so it can be checked. "Current" is assessed in
§3. R-numbers are referenced by plan tasks and by the verification matrix (§9).

### R1 — Window structure and chrome

- R1.1 Use the system window frame and controls; do not draw a custom title bar
  or window buttons. ([Windows](https://developer.apple.com/design/human-interface-guidelines/windows))
- R1.2 A toolbar lives in the window frame, integrated with or below the title
  bar; toolbar items have no bezel. ([Toolbars/macOS](https://developer.apple.com/design/human-interface-guidelines/toolbars))
- R1.3 Title the window for its content (the open chat), not with the app name;
  keep the title short. A subtitle may name the workspace.
- R1.4 A bottom bar may show only a small amount of information directly related
  to the window's content or selection. Never put critical actions there.
- R1.5 Windows resize, zoom, tile, enter full screen, restore size/position, and
  support native window tabs. Window controls never overlap toolbar items.
- R1.6 Set sensible minimum and default sizes; content must not clip at the
  minimum.
- R1.7 Inactive windows must use the system's inactive appearance (dimmed
  controls, no vibrancy). Do not force an appearance.

### R2 — Toolbar

- R2.1 Three groups maximum: leading (navigation/title), center (common
  controls), trailing (inspector, search, More, primary action).
- R2.2 Group items by function; separate groups with `ToolbarSpacer`/fixed space
  so items sharing a background are logically related.
- R2.3 Every toolbar item is also a menu bar command. Toolbar customization is
  supported when the item set is large.
- R2.4 Let the system place overflow; never add a manual overflow menu.
- R2.5 Use system controls and SF Symbols (outline in toolbars), monochrome
  labels, no custom tinted backgrounds; one prominent action at most, trailing.
- R2.6 Hide entire toolbar items (`.toolbar(..., hidden:)`), not their content.

### R3 — Navigation: sidebar, content, inspector

- R3.1 A leading sidebar navigates between top-level collections (chats,
  workspaces); it is not a command palette. Maximum two hierarchy levels.
- R3.2 Selection is persistently highlighted; sidebar rows use SF Symbols and
  the accent color; no critical actions at the bottom.
- R3.3 The sidebar can be hidden/shown from the toolbar and View menu; width is
  preserved; it may auto-collapse at narrow widths; provide multiple ways to
  restore it.
- R3.4 Use a standard split view with a thin (1 pt) divider and sensible
  min/max pane sizes. Do not hand-roll drag handles.
- R3.5 Use a trailing inspector (`.inspector`) for details of the current
  selection; it has its own toolbar toggle and a View menu command.

### R4 — Menu bar and keyboard

- R4.1 Standard menus in standard order: App (About, Settings…, Services, Hide,
  Hide Others, Show All, Quit), File, Edit, View, app-specific menus, Window,
  Help.
- R4.2 Always show menu items; disable unavailable items instead of hiding them.
- R4.3 Every command is reachable from the menu bar, including commands that
  also appear in toolbars or sidebars.
- R4.4 Use standard shortcuts for standard actions (`⌘,` Settings, `⌘N` new,
  `⌘W` close, `⌘Z/⌘X/⌘C/⌘V/⌘A`, `⌃⌘F` full screen, `⌘?` help). Command is the
  main modifier; avoid Control; use ellipses for commands that need more input.
- R4.5 Menu titles are short, title-style, and reflect state (Show/Hide).
- R4.6 Support Full Keyboard Access: every control is reachable and labeled.

### R5 — Settings

- R5.1 Settings open from the App menu and `⌘,` in a dedicated settings window,
  not a sheet.
- R5.2 The settings window has a non-customizable toolbar of panes; the title
  reflects the visible pane; minimize/zoom are dimmed; the last pane is restored.
- R5.3 Keep settings few and scoped; no app-specific light/dark override; no
  duplicate system settings.

### R6 — Modality

- R6.1 Sheets only for short, scoped tasks tied to the parent window; one sheet
  at a time; Cancel/Done; no sheet stacking.
- R6.2 Long-lived tools (dashboards, editors, browsers, research) are separate
  windows or inspectors, not sheets.
- R6.3 Alerts only for critical, actionable, often irreversible situations;
  ≤3 buttons; Cancel leading; destructive role in red; no alert at launch.
- R6.4 Popovers for small, transient content; one at a time; never for warnings.
- R6.5 Destructive confirmations use the destructive role and an explicit
  Cancel; data loss must be recoverable or confirmed.

### R7 — Materials and Liquid Glass

- R7.1 Liquid Glass is the functional layer only (bars, sidebars, inspectors,
  sheets, popovers). Do not use it in the content layer.
- R7.2 Prefer standard components; remove custom backgrounds from bars,
  sidebars, toolbars, and sheets so system glass and scroll-edge effects work.
- R7.3 Use standard materials in content; support Reduce Transparency and
  Increase Contrast; test with the Liquid Glass tint setting.
- R7.4 On macOS 26+, custom controls may use `glassEffect`/`glass` button
  styles sparingly; never wrap content in glass.

### R8 — Color and appearance

- R8.1 Use semantic system colors (`labelColor`, `secondaryLabelColor`,
  `separatorColor`, `windowBackgroundColor`, `textBackgroundColor`,
  `controlAccentColor`); support Light, Dark, and Auto.
- R8.2 Do not hardcode appearance-specific colors or offer an app-level
  appearance switch.
- R8.3 Contrast: ≥4.5:1 for text up to 17 pt; ≥3:1 for 18 pt+ or bold; target
  7:1 for custom small text. Verify in both appearances.
- R8.4 Convey state with shape/symbol/text in addition to color.
- R8.5 Respect the system accent color; an app accent (asset `AccentColor`) is
  applied only when the user selects Multicolor. Desktop tinting: neutral custom
  surfaces may be slightly translucent.

### R9 — Typography

- R9.1 Use SF Pro and built-in text styles for chrome; macOS default 13 pt,
  minimum 10 pt; avoid light weights.
- R9.2 Use one typeface family for UI. Monospaced type only for code, shell
  output, identifiers, and tabular numbers (`.monospacedDigit()`); never for
  ordinary labels.
- R9.3 Support larger text: content text sizes are adjustable; layout adapts
  without clipping. Do not ship a custom font dependency unless it is bundled
  and licensed.

### R10 — Controls and metrics

- R10.1 Standard controls and styles (`.bordered`, `.borderedProminent`,
  `.borderless`, `.switch`, segmented/menu pickers, `ProgressView`).
- R10.2 macOS default control size 28×28 pt, minimum 20×20 pt; allow ~12 pt
  around bezeled controls; icon-only actions have tooltips and accessibility
  labels.
- R10.3 One or two prominent buttons per view; primary action trailing; button
  roles for cancel/destructive.
- R10.4 Progress: spinner for indeterminate background work; don't label a
  spinner; don't switch spinner↔bar.
- R10.5 Use `ContentUnavailableView` for empty states; `Table`/`List` for
  collections; `Form`/`LabeledContent` for settings; `.searchable` for search.
- R10.6 No fixed widths that clip at the window minimum; use flexible layout and
  alignment.

### R11 — Accessibility

- R11.1 VoiceOver: every control has a role, label, and value; custom views
  (the transcript) expose their text.
- R11.2 Keyboard-only operation, including Full Keyboard Access; visible focus.
- R11.3 Respect Reduce Motion, Reduce Transparency, Increase Contrast, and
  Differentiate Without Color.
- R11.4 Standard text behaviors in content: selection, copy, find, and links
  where present.
- R11.5 No time-boxed dismissal of information; no color-only status.

### R12 — Identity: icon, About, Help

- R12.1 App icon: 1024×1024 layered artwork, system-masked, with dark/tinted
  variants; no text; system supplies highlights/shadows. ([App icons](https://developer.apple.com/design/human-interface-guidelines/app-icons))
- R12.2 About panel available from the App menu with name, version, copyright,
  and credits.
- R12.3 Help menu provides help, keyboard shortcuts, release notes, and a way to
  report an issue.
- R12.4 `Info.plist` identifies the app: display name, identifier, category,
  copyright, development region, minimum system version.

---

## 3. Current UI inventory and gap analysis

Line numbers are from 2026-12-18 `main` (0.62.8). Severity: **B** = blocker for
"fully macOS compliant", **M** = major, **m** = minor.

### 3.1 Shell and windows

| # | Finding | Where | R | Sev |
| --- | --- | --- | --- | --- |
| 1 | Content is `VStack { custom app bar; panes; custom status strip }`; no `NSToolbar`/`.toolbar`. The app bar is inside the content area. | `ContentView.swift:198-207`, `349-425` | R1.1, R1.2, R2 | B |
| 2 | Window title is always "cowcat.ai" (app name), not the chat. | `CowcatAIApp.swift:171` | R1.3 | B |
| 3 | Bottom strip shows app + dispatcher versions and memory at all times; version is unrelated to the window's content and is hidden when the window bottom is offscreen. | `ContentView.swift:286-300`, `AppVersion.swift`, `MemoryStatus.swift` | R1.4 | M |
| 4 | Minimum size 760×520 but the 3-column layout needs ~980×640; panes clip. | `CowcatAIApp.swift:172`, `WindowTabbingAccessor.minimumSize` | R1.6, R10.6 | M |
| 5 | Custom split handles are 18 pt wide with hover-only visuals, 3-column `HStack`; no standard split view/divider. | `ContentView.swift:113-157`, `579-596` | R3.4 | M |
| 6 | The window is forced active on appear (`activate(ignoringOtherApps:)`) and sets activation policy at runtime. | `ContentView.swift:277-281` | R1.7 | m |

### 3.2 Chrome, color, type

| # | Finding | Where | R | Sev |
| --- | --- | --- | --- | --- |
| 7 | Hardcoded palette (`#0B0B0A`, `#100F0D`, amber `#FFB000`, white opacities); no light appearance. | `SheetChrome.swift:3-13`; 98 `.white.opacity` uses | R8.1, R8.2 | B |
| 8 | Five screens force `.preferredColorScheme(.dark)`. | `ShortcutsView:72`, `RouterDashboardView:117`, `RouterApprovalSheet:103`, `ModelServerView:80`, `ResearchView:55` | R8.2 | B |
| 9 | Whole window uses a custom font (`.custom("Atkinson Hyperlegible Mono", 16)`); the font is **not bundled**, only installed on some Macs; the fallback is implicit. | `ContentView.swift:213`, `Markdown.swift:43` | R9.1, R9.3 | B |
| 10 | Chrome uses a bespoke monospaced 10/11/12/13 pt scale for every label, including buttons and section titles. 68 explicit `.font(.system…)`, 33 monospaced designs. | `SheetChrome.swift:18-33` and all views | R9.1, R9.2 | M |
| 11 | Metal transcript clears to hardcoded near-black and draws white/amber text; no appearance adaptation. | `Renderer.swift:96,116,489-490,567` | R8.1, R8.2 | B |
| 12 | Markdown viewer hardcodes black text/background. | `MarkdownViewer.swift:155-175` | R8.2 | B |
| 13 | Status is often color-only (red/green dots, colored capsules); the amber accent is used for all selection and focus. | e.g. `ContentView.swift:875`, `MemoryStatus.swift:40` | R8.3, R8.4, R11.5 | M |

### 3.3 Controls and commands

| # | Finding | Where | R | Sev |
| --- | --- | --- | --- | --- |
| 14 | Workspace/chat/tool pickers are custom capsule "chips" built from `Menu` + `.background(.white.opacity…)`; icon actions are `.plain` buttons with ad-hoc 28 pt frames. | `ContentView.swift:365-408`, `470-515`, `780-820` | R2.5, R10.1, R10.2 | M |
| 15 | Toolbar-equivalent actions (Data Mining, Dispatcher, split, model server, Settings) live only in the content app bar; no menu commands for most of them. | `ContentView.swift:349-425`, `CowcatAIApp.swift:176-224` | R2.3, R4.3 | B |
| 16 | Settings is a sheet opened through a custom notification; it is also placed in the File menu group, not the App menu; `⌘,` is a custom command. | `ContentView.swift:210-221`, `CowcatAIApp.swift:180-183` | R5.1 | B |
| 17 | Menu bar has no View, Tools, or Help menus; no About; no Show/Hide Sidebar/Inspector/Toolbar; no New Chat or Find. Tools are appended to File after New Tab. | `CowcatAIApp.swift:176-224` | R4.1-R4.5 | M |
| 18 | No search fields anywhere (`.searchable`): chats, models, skills, markdown, dispatcher queue all require scrolling. | all views | R10.5 | M |
| 19 | 53 fixed `frame(width:)` values; forms are hand-assembled `HStack`s rather than `Form`/`LabeledContent`. | all views | R10.6 | M |
| 20 | Custom status badges/pills duplicate what `Label` + `ProgressView` provide; spinner is embedded in the app bar. | `ContentView.swift:428-435`, `838-852` | R10.2, R10.4 | m |

### 3.4 Modality

| # | Finding | Where | R | Sev |
| --- | --- | --- | --- | --- |
| 21 | Ten sheets, including long-lived tools: Settings, Markdown, Skills, Bionic import, Model Server, Mobile, Shortcuts, Research, Dispatcher, Remote files. | `ContentView.swift:210-260` | R6.1, R6.2 | M |
| 22 | Tool approval is a custom full-window overlay with a 62% black scrim and a hand-built card, not a sheet or alert. | `ContentView.swift:320-340`, `898-940` | R6.1, R6.3 | M |
| 23 | Setup problems render as a blocking full-window overlay at launch. | `ContentView.swift:315-350` | R6.3 | M |
| 24 | Each sheet hand-builds a title bar (`SheetTitle`) and Close buttons instead of using the window/sheet title and standard dismissal. | `SheetChrome.swift:36-48` + every sheet | R6.1, R1.3 | m |

### 3.5 Accessibility and content

| # | Finding | Where | R | Sev |
| --- | --- | --- | --- | --- |
| 25 | The transcript is a Metal texture: no text selection, copy, find, or VoiceOver text. Keyboard access is limited to Page Up/Down/Home/End. | `ContentView.swift:1-108`, `Renderer.swift` | R11.1, R11.4 | B |
| 26 | Good foundations to retain: `.help` + `.accessibilityLabel` on icon actions, Reduce Motion checks on two transitions, `NSOpenPanel`, native window tabbing. | `ContentView.swift:110-135`, `420-440`, `1290-1320` | R11.2 | — |
| 27 | The ASCII activity banner and colored badges are the only "thinking" signal in some states; the spinner is unlabeled but the banner is decorative. | `ContentView.swift:552-575` | R10.4, R11.5 | m |

### 3.6 Identity

| # | Finding | Where | R | Sev |
| --- | --- | --- | --- | --- |
| 28 | App icon is a raster drawn at build time; one appearance, no dark/tinted variants, no Icon Composer layering. | `IconExport.swift`, `scripts/make_app.sh` | R12.1 | M |
| 29 | `Info.plist` has no category, copyright, or development region; no About/credits; no Help menu or help content in the bundle. | `scripts/make_app.sh` | R12.2-R12.4 | M |

### 3.7 What stays

- `TechnicalFormat` + `Text(verbatim:)` raw numbers/ports (durable UI rule).
- Approval default-deny: no Return-key approval.
- Tooltips and accessibility labels on icon-only actions.
- Metal transcript as an optional renderer if the engine evaluation (§6.6)
  fails; otherwise its content behavior must be reproduced with TextKit.
- Window tabs, native open panels, local-first privacy posture.
- Amber as an **accent** and an optional transcript theme, never as a hardcoded
  global palette.

---

## 4. Target information architecture

```
┌──────────────────────────────── cowcat.ai window ────────────────────────────────┐
│ [◀ ▶] [Chat title ▾]                 [Model ▾] [Reasoning ▾] [Dispatch]  [⚙]  │  toolbar
├───────────────┬───────────────────────────────────────────────┬───────────────┤
│ Sidebar       │ Content                                       │ Inspector     │
│               │                                               │               │
│ CHATS         │  transcript (selectable, themed)              │ [Dispatcher]  │
│  Chat A       │                                               │ [Activity]    │
│  Chat B       │                                               │               │
│               │                                               │  trace…       │
│ WORKSPACES    │                                               │               │
│  This Mac     │                                               │               │
│  Project X    │                                               │               │
│  peer-mac     │  ┌─────────────────────────────────────────┐  │               │
│               │  │ Message…                    ctx 12,481  │  │               │
│               │  │                              [Send]     │  │               │
│               │  └─────────────────────────────────────────┘  │               │
└───────────────┴───────────────────────────────────────────────┴───────────────┘
        ⇧⌘S toggle sidebar        ⇧⌘I toggle inspector
```

- **Sidebar** (leading, 220–340 pt): Chats section (current workspace sessions,
  searchable, New Chat), Workspaces section (This Mac / Bionic projects / LM
  Link / Remote / SSH, active checkmark, context menus). Tools are commands,
  not sidebar destinations.
- **Content**: one chat, or two chats in a standard horizontal split. Each pane
  has a compact header only when split (title + model), because one window
  toolbar cannot belong to two chats.
- **Inspector** (trailing, 260–520 pt): Dispatcher trace and Thinking/Tools,
  selected with a segmented picker; belongs to the active pane.
- **Tool windows** (separate `Window` scenes): Local Model Server, Data Mining,
  Dispatcher, Skills, Markdown, Mobile Chat, Keyboard Shortcuts.
- **Settings window** (Settings scene): General, Appearance, Models, Workspaces,
  Tools & Permissions, Advanced.

### Screen mapping

| Today | Target | Presentation |
| --- | --- | --- |
| Main app bar | Window toolbar | Standard toolbar items |
| Chat menu in pane bar | Sidebar Chats + document menu beside title | Sidebar / toolbar menu |
| Workspace menu in app bar | Sidebar Workspaces; title-bar menu for quick switch | Sidebar / toolbar menu |
| Split handle + 3 columns | `HSplitView` panes + `.inspector` | Standard split/inspector |
| Bottom status strip | Inspector status + Settings > General > About | Removed |
| Settings sheet | Settings window | `Settings` scene |
| Model Server sheet | Model Server window | `Window` + `NavigationSplitView` |
| Data Mining sheet | Data Mining window | `Window` + `NavigationSplitView` |
| Dispatcher sheet | Dispatcher window | `Window` + `TabView` |
| Skills sheet | Skills window | `Window` + `NavigationSplitView` |
| Markdown sheet | Markdown window | `Window` + sidebar + text view |
| Mobile sheet | Mobile Chat window | `Window` + `Form` |
| Shortcuts sheet | Keyboard Shortcuts window | `Window` + generated from command catalog |
| Remote files sheet | Remote Files window | `Window` (SSH workspace only) |
| Approval overlay | Approval sheet | `.sheet` with standard buttons |
| Setup overlay | Inline banner in content + Settings link | Non-modal |
| Delete chat confirmation | Alert | `.alert` with destructive role |

---

## 5. Design tokens

### 5.1 Color (semantic)

| Token | Source | Usage |
| --- | --- | --- |
| `windowBackground` | `NSColor.windowBackgroundColor` | Window/sidebar/detail base |
| `contentBackground` | `NSColor.textBackgroundColor` | Transcript content, text editors |
| `textPrimary` | `NSColor.labelColor` | Primary labels, transcript body (System theme) |
| `textSecondary` | `NSColor.secondaryLabelColor` | Captions, metadata |
| `textTertiary` | `NSColor.tertiaryLabelColor` | Disabled/tertiary metadata |
| `separator` | `NSColor.separatorColor` | Dividers, borders |
| `accent` | Asset `AccentColor` (amber `#FFB000`) | Selection, prominent buttons, focus ring |
| `success` / `warning` / `danger` | `systemGreen` / `systemOrange` / `systemRed` | Status, always with symbol/text |
| `controlBackground` | `NSColor.controlBackgroundColor` | Composer/field containers |
| `selection` | `NSColor.selectedContentBackgroundColor` | List selection |

Rules: no `Color(red:…)` outside `Palette.swift` and the transcript themes;
no `.white.opacity`/`Color.black` in chrome; status colors never carry meaning
alone. Amber remains the brand accent but only through the asset.

### 5.2 Type

| Role | Style | Size/weight |
| --- | --- | --- |
| Window/view title | `.title3` / toolbar title | 15 pt semibold |
| Section header | `.headline` | 13 pt bold |
| Body/labels | `.body` | 13 pt regular |
| Secondary metadata | `.callout` / `.caption` | 12/11 pt |
| Micro metadata | `.caption2` | 10 pt (floor) |
| Numeric tables | `.body.monospacedDigit()` | 13 pt |
| Code/transcript | System monospaced (`.monospaced`) or bundled, licensed font | 11–16 pt, user-selectable |
| Model IDs, ports, tokens | Monospaced + `TechnicalFormat` | 11–13 pt |

Chrome never uses a custom font. The transcript may use a chosen font only if it
is bundled and licensed, or falls back explicitly to `NSFont.monospacedSystemFont`.

### 5.3 Metrics

- Control size: regular (28 pt); small only in dense tables/toolbars.
- Icon-only hit target: ≥28×28 pt (existing `AppTheme.hitTarget` value is right;
  move it to `AppPalette/AppMetrics`).
- Spacing: 8 pt inside groups, 12–16 pt between groups, 20 pt content margins.
- Sidebar: min 220, ideal 260, max 340.
- Inspector: min 260, ideal 360, max 520.
- Window: min 980×640, default 1280×800.
- Divider: 1 pt system split divider.
- Corner radii: use system defaults (concentric with bars); no custom 10/12 pt
  radii on chrome.

### 5.4 Transcript themes

| Theme | Background | Body | Dim | Accent | Use |
| --- | --- | --- | --- | --- | --- |
| System (default) | `textBackgroundColor` | `labelColor` | `secondaryLabelColor` | `controlAccentColor` | Native look; light/dark |
| Phosphor | `#0B0B0A` | `#FFF4D6` | `#B9AE94` | `#FFB000` | Opt-in terminal identity |
| High contrast | `textBackgroundColor` | `labelColor` | `labelColor` | `controlAccentColor` | Increase Contrast / accessibility |

All themes must pass contrast in both appearances. The transcript may keep its
own appearance theme (like Terminal.app), but the window chrome always follows
the system.

---

## 6. Window-by-window specification

### 6.1 Main window

- `WindowGroup("cowcat.ai", id: "main")`, `.defaultSize(1280, 800)`,
  `.windowResizability(.contentMinSize)`.
- `NavigationSplitView` with `columnVisibility`, `.navigationSplitViewStyle(.balanced)`.
- `.toolbar`: leading `Menu` for workspace + chat title (document menu),
  trailing model `Menu`, reasoning `Menu`, dispatch `Picker` (segmented or
  menu), inspector toggle, More menu, primary `Send` action in the composer.
- `.navigationTitle(chatTitle)`, `.navigationSubtitle(workspaceName)`.
- `.inspector(isPresented:)` with `ActivityInspector`.
- Window tabs remain; `⌘T` opens a tab, `⌘N` starts a new chat in the active window, `⇧⌘N` opens a new window.
- Streaming: `ProgressView().controlSize(.small)` in the toolbar or pane header;
  no custom spinner-in-a-capsule.

### 6.2 Composer

- `TextField("Message", text:, axis: .vertical)` in a `RoundedRectangle`
  (system radius) filled with `controlBackground`, 1 pt separator, focus ring in
  accent.
- `Send` `.borderedProminent`, `Stop` `.bordered` while streaming; `⌘↩` sends;
  Return inserts a newline unless the field is empty (document the choice).
- Context estimate: `.caption` `.secondary` `.monospacedDigit()` with
  `TechnicalFormat` (never locale-grouped).
- Drag-and-drop highlight uses accent stroke; drop behavior unchanged.

### 6.3 Inspector

- Segmented `Picker` (Dispatcher / Activity) in the inspector toolbar/header.
- Two transcript views, each minimum 160 pt tall; divider is 1 pt.
- Footer status: `LabeledContent("Context", value: …)` and a `Label` for the
  active model; no version strings.

### 6.4 Settings

- `Settings { SettingsView() }`; panes via `TabView` with `Label` tabs.
- Each pane: `Form { Section("…") { … } }.formStyle(.grouped)`.
- General: workspace folder, launch behavior, version/dispatcher version,
  memory, links to Help/Release notes.
- Appearance: transcript theme, conversation/activity text size, show tool calls
  (no app light/dark switch).
- Models: LM Studio base URL, Gemini key, wake-local, mobile dispatcher.
- Workspaces: list, add remote, add SSH, discovery, remove.
- Tools & Permissions: execution policy, always-allowed list, revoke.
- Advanced: import from Bionic, state/log paths, diagnostics.
- Last pane restored; title reflects pane; minimize/zoom dimmed.

### 6.5 Tool windows

Tool windows are **single-instance** and follow the workspace they were last opened
for; the window title/subtitle names it, and opening the tool from another
workspace updates the existing window instead of creating a duplicate. Markdown
is a single viewer that replaces its file. This avoids duplicate utility windows
while keeping the HIG's window semantics.

- **Local Model Server**: sidebar (This Mac / devices / remote endpoints) +
  detail (server card, load options, model `Table` with search). Toolbar:
  Start/Stop (prominent), Refresh, Load/Unload.
- **Data Mining**: sidebar of research tasks (search, status) + detail (question
  form, scopes, run/cancel, report, sources table). Approval is a sheet.
- **Dispatcher**: `TabView` (Overview, Queue, Cost, Activity) with standard
  metrics/table; toolbar Refresh; paid toggle with confirmation.
- **Skills**: sidebar list + editor (`TextEditor`), Save/Revert/Reveal toolbar,
  `⌘S`, dirty indicator, unsaved-close confirmation.
- **Markdown**: sidebar file list (search) + read-only `NSTextView` with system
  colors; toolbar Open/Reveal.
- **Mobile Chat**: small `Form` window with status, Start/Stop, attach command,
  model picker, error text.
- **Keyboard Shortcuts**: generated from `CommandCatalog`, grouped by menu,
  `Table`/`Form` with shortcut glyphs.
- **Remote Files**: `Window` for SSH workspaces; browser + command output with
  standard split view.

### 6.6 Transcript engine decision gate

The Metal renderer gives performance but no selection, find, or VoiceOver
text. R11.4 (standard text behavior) is non-negotiable for "fully compliant",
so the content surface must support selection, copy, find, and VoiceOver before
this work is done.

Run a spike comparing `NSTextView` (TextKit 2) with the current renderer:

- 100k and 500k character transcripts, 12 Hz streaming updates, 60 s.
- Acceptance: idle CPU < 2%, streaming CPU < 15% on the target Mac, no dropped
  frames beyond the current renderer, selection/copy/find/VoiceOver work, links
  clickable.
- If it passes: migrate `ChatPaneView` to `TranscriptTextView` and retire the
  Metal view path (keep the renderer only for `--perf`/benchmarks).
- If it misses: profile and optimize the TextKit path (chunked storage,
  viewport-only layout, batched attribute updates) and re-run. If it still
  misses, the renderer needs its own selection/find implementation, which is a
  separate plan with its own performance tests; the UI migration cannot claim
  R11.4 until that ships.

This gate exists because a renderer rewrite must not silently degrade streaming
performance, and because shipping without selection/copy/find would not meet the
standard the rest of this document sets.

---

## 7. Command catalog (menu bar)

| Menu | Commands (shortcut) |
| --- | --- |
| App | About cowcat.ai; Settings… (⌘,); Services; Hide cowcat.ai (⌘H); Hide Others (⌥⌘H); Show All; Quit cowcat.ai (⌘Q) |
| File | New Chat (⌘N); New Window (⇧⌘N); New Tab (⌘T); Open Workspace… (⌘O); Import from Bionic…; Close Tab (⌘W); Close Window (⇧⌘W) |
| Edit | Undo/Redo; Cut/Copy/Paste; Select All; Find… (⌘F); Copy Transcript (⇧⌘C) |
| View | Show/Hide Sidebar (⌃⌘S); Show/Hide Inspector (⇧⌘I); Show/Hide Toolbar (⌥⌘T); Split Pane (⌥⌘S); Larger Text (⌘+); Smaller Text (⌘−); Enter Full Screen (⌃⌘F) |
| Chat | Send (⌘↩); Stop (⌘.); Regenerate (⌘R); Delete Chat… |
| Model | Choose Model (submenu); Reasoning (submenu); Use Dispatcher (toggle) |
| Tools | Markdown Viewer… (⇧⌘M); Skills… (⇧⌘K, opens Settings on the Skills tab); Local Model Server… (⇧⌘L); Mobile Chat… (⇧⌘B); Data Mining… (⇧⌘R); Dispatcher… (⇧⌘D); Remote Files… |
| Window | Minimize (⌘M); Zoom; Move Tab to New Window; Merge All Windows; Bring All to Front; open windows/tabs (system) |
| Help | cowcat.ai Help; Keyboard Shortcuts (⌥⌘/); Release Notes; Report an Issue |

The catalog is data (`AppCommand`), the menus are rendered from it, and the
Keyboard Shortcuts window lists the same data. No shortcut may be defined in
two places.

---

## 8. Deliberate deviations

1. **Approval has no Return default.** HIG gives a sheet's primary action the
   Return key. cowcat.ai keeps `Approve` prominent but unbound, because a stray
   Return while composing must never execute a tool (durable default-deny rule).
   `Cancel` is `Esc`; the sheet explains the tool and its arguments.
2. **Composer at the bottom.** HIG warns that a window's bottom edge can be
   offscreen. The composer is content-adjacent (as in Messages) and also
   reachable with `⌘↩`; the window minimum height keeps it visible.
3. **Two chat panes.** A standard `HSplitView` preserves the side-by-side
   workflow (allowed by the split-view guidance) instead of forcing tabs only.
4. **Transcript theme.** The content surface may use a terminal palette (opt-in),
   like Terminal.app; window chrome never does. System is the default.
5. **No notarization yet.** Distribution/signing is out of scope for UI
   compliance; the first-launch workaround remains documented.
6. **Ad-hoc `WindowTabbingAccessor` repair.** A real macOS tiling/restore bug can
   shrink the window; the guard stays but is reduced to tabbing identifier and
   minimum-size enforcement, with no custom chrome.

---

## 9. Verification matrix

| Requirement | Method | Pass criteria |
| --- | --- | --- |
| R1.1-R1.3, R1.5-R1.7 | Visual matrix + Accessibility Inspector | No custom title bar; title = chat; tabs/full screen/resize work; inactive window dims |
| R1.4 | Visual + code review | No version/memory in a bottom bar |
| R2 | Visual + command coverage audit | ≤3 groups; every toolbar item in a menu; overflow automatic |
| R3 | Visual + keyboard | Sidebar/inspector toggle from toolbar and View menu; 1 pt divider; selection persists |
| R4 | `--ui-compliance-test` + menu walk | Unique shortcuts; standard shortcuts; every command present; disabled not hidden |
| R5 | Settings walk | ⌘, opens window; panes in toolbar; last pane restored; title matches |
| R6 | Modal walk | One sheet at a time; tools are windows; alerts only destructive; Esc cancels |
| R7 | Appearance matrix | Bars/sidebar use system glass; no custom bar backgrounds; Reduce Transparency works |
| R8 | Contrast test + light/dark screenshots | ≥4.5:1; no forced scheme; status has symbols/text |
| R9 | Screenshot + font audit | System type in chrome; monospaced only for technical content; no unbundled font dependency |
| R10 | Control audit | Standard styles/sizes; 28 pt targets; no clipped fixed widths |
| R11 | Accessibility Inspector + VoiceOver script + Full Keyboard Access | Labels/roles/values; transcript readable; focus visible; selection/copy/find work |
| R12 | Icon/About/Help walk + `plutil` | Layered icon with variants; About shows version/copyright; Help menu works; plist keys present |

### Evidence to record per release

- Version and date, macOS build, appearance (light/dark/auto), accessibility
  settings used.
- Screenshot set: main (single/split, inspector on/off), settings (each pane),
  each tool window, approval sheet, empty/error states, 980×640 and full screen.
- Accessibility Inspector results (issues count, before/after).
- `--ui-compliance-test` and `scripts/ui_check.sh` output.

---

## 10. Decisions and open questions

**Decided**

- Native chrome, sidebar, inspector, real toolbar, real Settings window.
- System appearance only; semantic colors; amber via the accent asset and the
  optional transcript theme.
- Tools become windows; only short, scoped tasks remain sheets.
- Commands, palette, and transcript themes each have one source of truth.
- Keep the macOS 14 deployment target; build with the 27 SDK and gate 26+ APIs
  with `#available`. Pre-26 systems get the classic (non-glass) appearance.

**Open — needs a product decision before/while implementing**

1. **Activity cat.** Drop the ASCII banner from chrome and keep the glyph as an
   optional transcript motif, or remove it entirely? Recommendation: remove from
   chrome; add it to the Phosphor theme's status line so the personality survives
   without occupying layout.
2. **Split panes vs tabs.** Keep two panes in one window (recommended, preserves
   the workflow) or replace with native tabs and a "Open in New Tab" menu?
3. **Transcript engine.** Migrate to TextKit 2 if the spike passes (recommended).
   If it misses the floor, optimize it before falling back; a Metal fallback must
   still deliver selection/copy/find/VoiceOver, which is a separate plan. The UI
   migration is not complete while R11.4 is unmet.
4. **Font.** Default the transcript to system monospaced; bundle Atkinson
   Hyperlegible Mono (OFL) only if the user wants it as an option. Chrome never
   uses it.
5. **App accent.** Ship amber as `AccentColor` (brand) while respecting the
   system accent when the user picks a color. Confirm this is wanted.
