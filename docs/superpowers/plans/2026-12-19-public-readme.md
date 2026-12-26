# cowcat.ai Public README Implementation Plan

> **Status: SHIPPED — the implementation is in the tree; this plan is an audit record.**

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Publish a persuasive, accurate, privacy-safe cowcat.ai introduction with six fresh app screenshots.

**Architecture:** Rewrite only public documentation and capture the existing app against isolated synthetic state. Keep capture tooling in scratch space, verify the rendered assets, then publish the reviewed branch to `main`.

**Tech Stack:** Markdown, SwiftUI/Metal app, Python stdlib demo fixtures, macOS Accessibility/screencapture, Tesseract OCR, Git/GitHub.

**Spec:** `docs/superpowers/specs/2026-12-19-public-readme-design.md`

## Global Constraints

- Product name is exactly `cowcat.ai`; the old project identity must not return.
- Maintainer/security contact is exactly `thebigbigbuzz@gmail.com`.
- Apple silicon and macOS 14+ requirements must be clear.
- No personal paths, usernames, real conversations, device names, credentials, or nonessential image metadata.
- No unsupported benchmark or completed-HIG-compliance claim.
- Public v0.71.2 pre-alpha installation state, app-only signing, and Apple notarization must be described accurately; the DMG is not separately signed.

## Review Focus

- Personal data rendered into pixels: Task 2 OCR plus visual inspection covers every screenshot.
- Speed copy drifting into invented benchmarks: Task 1 checks every performance statement against `Package.swift` and the renderer architecture.
- Stale package/signing instructions: Task 1 checks copy against the public release page and removes contradictory guide/security claims.
- Placeholder contacts outside the README: Task 1 scans all tracked Markdown for maintainer/email placeholders and corrects repository-owner links.

---

### Task 1: Product-Led Public Copy

**Files:**
- Create: `docs/superpowers/specs/2026-12-19-public-readme-design.md`
- Create: `docs/superpowers/plans/2026-12-19-public-readme.md`
- Modify: `README.md`
- Modify: `GUIDE.md`
- Modify: `SECURITY.md`
- Modify: `docs/RELEASING.md`
- Modify: `docs/THIRD-PARTY.md`
- Modify: `docs/superpowers/plans/2026-12-18-macos-native-gui.md`
- Modify: `docs/superpowers/plans/2026-12-16-first-run-discovery.md`
- Modify: `docs/superpowers/plans/2026-12-19-cowcat-ai-identity.md`

**Interfaces:**
- Produces: the approved public message, six-image README structure, correct contact/repository links, and accurate installation/privacy copy.

- [ ] **Step 1: Run the failing public-document check**
Expected: failure for missing approved contact, missing sixth image, and maintainer placeholders.
- [ ] **Step 2: Rewrite the README and correct linked documentation**
Use only source-supported feature/performance claims; retain the AI-assisted-development caution and explicit cloud/web privacy boundary.
- [ ] **Step 3: Run the public-document check and placeholder scan**
Expected: approved contact present, six images linked, no generic maintainer contact, no personal home path, and no stale repository-owner URL.
- [ ] **Step 4: Commit the copy and plan**
Commit `docs: refresh cowcat.ai public introduction`.

### Task 2: Sanitized Real-App Screenshots

**Files:**
- Regenerate: `docs/images/main.png`
- Regenerate: `docs/images/settings.png`
- Regenerate: `docs/images/modelserver.png`
- Regenerate: `docs/images/router.png`
- Regenerate: `docs/images/skills.png`
- Create: `docs/images/research.png`
- Create only in scratch space: isolated demo fixtures and capture driver

**Interfaces:**
- Consumes: the six README image names from Task 1.
- Produces: six valid PNGs showing representative synthetic content and no identifying information.

- [ ] **Step 1: Reproduce the existing privacy failure with OCR**
Expected: the old Settings image exposes a `/Users/<name>` path.
- [ ] **Step 2: Capture the six screens from an isolated real-app run**
Use a temporary home/workspace, synthetic chat/research/skills/router state, a loopback demo API, and a fake `lms` inventory. Do not read or capture real conversations.
- [ ] **Step 3: Visually inspect every image and recapture defects**
Expected: no empty hero, errors, clipped primary content, personal path, real device name, or unrelated desktop content.
- [ ] **Step 4: Strip metadata and run OCR/privacy/format checks**
Expected: six RGB/RGBA PNGs, no identifying OCR text, no personal PNG text chunks, and nonzero distinct image hashes.
- [ ] **Step 5: Commit the images**
Commit `docs: add sanitized cowcat.ai product screenshots`.

### Task 3: Full Verification and Publication

**Files:**
- Modify only if verification exposes a task-scoped documentation/image defect

**Interfaces:**
- Consumes: the six published image paths and approved public copy.
- Produces: a verified public `main` branch.

- [ ] **Step 1: Run final document, image, privacy, identity, build, and test checks**
Expected: every check exits 0; any pre-existing failure is reported separately rather than claimed as passing.
- [ ] **Step 2: Perform the whole-diff review and commit**
Commit the reviewed documentation after comparing every change against the spec.
- [ ] **Step 3: Merge and publish the reviewed branch**
Fast-forward `main`, push it, and verify the public repository plus all six raw-image URLs.
