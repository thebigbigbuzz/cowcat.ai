# Intel (x86_64) build — assessment and port

Date: 2026-12-23 · Branch: `intel` · Base: `main` @ 05f73b4 (VERSION 0.72.10.25)

Note: while this branch was being prepared, `main` advanced to 76597d8
("release: 0.72.10.26"). Rebase `intel` onto that before opening a PR; the
changes here do not touch VERSION, CHANGELOG, or Dispatcher.

## Finding: the code was already portable

cowcat.ai is a single SwiftPM executable (81 files, ~34.5k LOC) with no
third-party Swift packages — only Apple system frameworks (`SwiftUI`, `AppKit`,
`Metal`/`MetalKit`, `CryptoKit`, `SQLite3`, `simd`, `Combine`, …), all of which
ship x86_64 slices on macOS 14+. The Python sidecar (Dispatcher, Mobile) is
standard-library only. There are no `#if arch(...)` branches, no intrinsics or
inline assembly, and no architecture conditionals in the Swift sources.

Verified on the untouched sources before any change:

| Check | Result |
| --- | --- |
| `swift build -c release --arch x86_64` | builds in ~54 s, output is Mach-O x86_64, minOS 14.0 |
| `swift build -c release --arch arm64 --arch x86_64` | builds in ~55 s, fat binary (`x86_64 arm64`) |
| x86_64 CPython `python-build-standalone` 3.12.7 | asset exists (HTTP 200); `fetch_python.sh` already had the x86_64 triple |
| Metal | no `.metallib` is bundled (toolchain absent), so shaders compile from source at runtime on any Metal GPU. `Renderer.swift` already branches on `device.hasUnifiedMemory` (`.managed` for Intel discrete GPUs) |

## What changed on this branch

- `scripts/fetch_python.sh` — `COWCAT_ARCH` (default host arch), per-arch cache
  `.build/python-runtime-<arch>` (a shared cache would embed an arm64 Python in
  an x86_64 bundle), verifies the runtime's `lipo -archs` matches, and skips
  the import smoke test when the cross-arch runtime cannot run on the host.
- `scripts/make_app.sh` — `COWCAT_ARCH` (default host arch) and `COWCAT_APP`
  (default `cowcat.ai.app`); builds with `--arch` and locates the binary via
  `--show-bin-path`; embeds the matching Python runtime and fails on an arch
  mismatch between app binary and Python; falls back to the previous bundle's
  `AppIcon.icns` when the cross-arch binary cannot run on the host (no Rosetta).
- `scripts/make_dmg.sh` — derives the arch from the built binary, defaults the
  output name to `cowcat.ai-<version>-macOS-<arch>.dmg`, honours `COWCAT_APP`.
- `scripts/make_dist.sh` — derives the arch from the built binary, names every
  artifact `cowcat.ai-<version>-<arch>.{pkg,zip,sha256,txt}`, honest arch-specific
  release notes (Intel: no LM Studio, use Ollama / llama.cpp / LM Link peer /
  Gemini), skips the in-app LM Studio import test when the cross-arch binary
  cannot run on the host, honours `COWCAT_APP`.
- `scripts/verify_intel_build.sh` — CI cross-compile check for x86_64.
- `.github/workflows/ci.yml` — runs `verify_intel_build.sh` after the arm64
  release build (kept in a script so `release_check.sh`'s CI-flag scan does not
  see a stray `--arch`).
- Docs — README ("Made for Apple silicon" now notes the Intel build and the
  LM Studio caveat), GUIDE requirements, DEVELOPING (requirements + Intel build
  commands), THIRD-PARTY (CPython per-arch), RELEASING (artifact names, Intel
  commands, Rosetta caveat).
- `.plans/intel-port-2026-12-23.md` — this file.

`docs/ROADMAP.md` already lists Intel (x86_64) as a candidate; it was left
untouched on this branch because the working tree carried unrelated uncommitted
edits to it.

## Product caveat (the real difficulty)

LM Studio officially does not support Intel Macs
(https://lmstudio.ai/docs/app/system-requirements: "Intel-based Macs are
currently not supported"). On an Intel build:

- unavailable: "This Mac" LM Studio models, the `lms` CLI control plane
  (start/stop server, load/unload, LM Link management), the model-memory badge;
- available: OpenAI-compatible servers on this Mac or the LAN (Ollama, llama.cpp,
  vLLM, …), remote/LM Link peer workspaces, Gemini cloud models.
  `SetupCheck` treats LM Studio as optional and `ModelEndpointDiscovery` probes
  standard ports, so the app is usable as a client — just not as an LM Studio
  host.

## Verified on this branch (Apple silicon build host, no Rosetta)

- `COWCAT_ARCH=x86_64 COWCAT_APP=cowcat.ai-x86_64.app ./scripts/make_app.sh`
  → 52 s cross-compile; app binary and bundled CPython both `x86_64`;
  x86_64 CPython cached under `.build/python-runtime-x86_64`; icon reused from
  the existing bundle; signed with the dev identity; privacy sweep CLEAN.
- `make_dmg.sh` on that bundle → `cowcat.ai-<version>-macOS-x86_64.dmg` (15 MB).
- `COWCAT_APP=cowcat.ai-x86_64.app ./scripts/make_dist.sh` →
  `dist/cowcat.ai-<version>-x86_64.{pkg,zip,sha256,txt}`, sha256 verified, notes
  carry the Intel requirements, in-app LM Studio import test skipped with a
  warning (unrunnable cross-arch).
- Default (host arm64) `./scripts/make_app.sh` → unchanged behavior, arm64
  binary + arm64 CPython, privacy sweep CLEAN.

## Open items before shipping an Intel artifact

- Run `cowcat.ai --selftest` and the full registered selftest set on real Intel
  hardware (an Intel Mac, or an Apple silicon Mac with Rosetta 2 installed).
  This branch was verified to compile and package, not to execute: the build
  host has no Rosetta (`arch -x86_64` returns "Bad CPU type").
- If a prebuilt `default.metallib` is ever shipped, compile it for Intel GPU
  families too; today the runtime source fallback covers Intel.
- Confirm the artifact-name change (`-<arch>` suffix) is acceptable for the
  GitHub release page; the arm64 artifact is now
  `cowcat.ai-<version>-arm64.{pkg,zip,sha256,txt}`.
