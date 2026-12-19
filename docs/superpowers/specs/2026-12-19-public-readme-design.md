# cowcat.ai Public README Design

## Intent

Present cowcat.ai clearly to Apple silicon users who want a native, responsive AI workspace rather than an Electron-based interface. Make the public README useful to a general audience.

## Goals

- Lead with what the app does, why it feels lightweight, and how to try it.
- Use six real, freshly captured app screenshots with synthetic demo content.
- Explain local-model, agent, research, routing, skills, and privacy features in plain language.
- Use `thebigbigbuzz@gmail.com` for maintainer and security contact.
- Remove stale maintainer placeholders and inaccurate installation/signing claims.

## Non-goals and anti-goals

- No invented benchmarks, universal speed claims, or claim that every interface is finished.
- No personal paths, usernames, real conversations, device names, API keys, or image metadata in new public material.
- No new app feature, compatibility layer, version bump, or release.
- No synthetic UI mockup presented as an app screenshot.

## Approaches

1. **Reuse the existing images.** Rejected: Settings exposes a real home path and other screens are empty or show errors.
2. **Build marketing mockups.** Rejected: the request calls for clean images of the actual app.
3. **Capture the real app in an isolated demo environment.** Selected. A temporary home, workspace, local demo endpoint, fake `lms` inventory, and synthetic sessions provide representative screens without personal state.

## Implementation decisions

- Use a concise product-led README with a hero image, five additional feature images, installation, privacy, safety, and contact sections.
- Keep technical architecture detail available through the developer guide rather than crowding the introduction.
- Describe speed through the implementation: native SwiftUI, Metal, CoreText, viewport-windowed background rasterisation, and no Electron/Chromium runtime.
- Describe the published GitHub release v0.71.2 as pre-alpha and distinguish the signed and notarized app from the DMG, which is not separately signed.
- Capture `main`, `settings`, `modelserver`, `router`, `skills`, and `research` from the real app, then visually inspect and OCR-scan every image.

## Verification

- The README links all six screenshots and contains the approved contact address.
- No maintainer placeholder or personal home path remains in public documents/images.
- Every PNG is valid, strips nonessential metadata, and passes OCR/privacy scans.
- Repository identity, release consistency, Python suites, Swift builds, and app self-tests pass.
- After publication, repository and raw-image URLs resolve publicly.
