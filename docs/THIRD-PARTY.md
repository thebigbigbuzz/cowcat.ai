# Third-party software

This project is licensed **GPL-2.0-only** (see [LICENSE](../LICENSE)). This page
records every piece of software that is bundled, used, or interfaced with, and
states the provenance of the code in this repository.

## 1. Bundled in the application

| Component | Version | License | Notes |
| --- | --- | --- | --- |
| CPython | 3.12.7 (macOS: arm64 on Apple silicon builds, x86_64 on Intel builds; python-build-standalone release 20241016, https://github.com/astral-sh/python-build-standalone; upstream CPython source: https://github.com/python/cpython at v3.12.7) | Python Software Foundation License 2.0 | Ships as `Contents/Resources/python` (interpreter, `libpython3.12.dylib`, standard library, a few extension modules such as `_crypt`). Unmodified; the runtime is only used to execute this project's own dispatcher script |
| Statically linked components inside that CPython build | as shipped upstream | OpenSSL (Apache-2.0), zlib (zlib license), expat (MIT), bzip2 (BSD-style), xz/liblzma (public domain), libffi (MIT), ncurses (MIT-style) | Not modified; included by the upstream standalone build |

No other binaries, libraries, fonts, images, or models are bundled. The
application binary links only Apple system frameworks (`Foundation`, `SwiftUI`,
`AppKit`, `Metal`, `MetalKit`, `CoreText`, `CryptoKit`, `Security`, `Network`,
`SQLite3`, `simd`, `Combine`, `UniformTypeIdentifiers`, `Darwin`).

## 2. Invoked as separate software (not incorporated)

| Software | License | How it is used |
| --- | --- | --- |
| LM Studio and its `lms` command line tool | Proprietary (LM Studio Ltd.) | Run as an external process and spoken to over its local HTTP API. Nothing from LM Studio is copied, linked, or redistributed; the user installs it separately |
| Google Gemini API | Google API terms | Network calls from the dispatcher with the user's own API key |
| Google OAuth 2.0 and Google Drive API v3 | Google API terms | Opt-in network calls from the app using the user's own Google Cloud Desktop OAuth client and granted account tokens. The connector is implemented natively in Swift (`CryptoKit`, `Network`, `Security`, `Foundation`); no Google SDK, client library, or other third-party code is bundled, linked, or vendored |
| GitHub Copilot API (`api.githubcopilot.com`) and the `gh` CLI | GitHub terms of service | Network calls from the app using the token the user's own `gh auth login` (or `GH_TOKEN`/`GITHUB_TOKEN`) provides. Nothing from GitHub or Copilot is bundled; the token is read at runtime and never stored by cowcat.ai |
| Atkinson Hyperlegible Mono | SIL Open Font License 1.1 | Referenced **by name only**; the font is not bundled. If it is not installed the app falls back to the system monospaced face |

## 3. Interoperability with LM Studio Bionic

The import feature reads a user's **own** Bionic project registry, session files
and SQLite databases so their history can be brought into cowcat.ai. That is
data interoperability only:

- no Bionic source code, assets, SDK, or binaries are used;
- nothing is reverse engineered at the binary level - the import reads the data
  files Bionic writes into the user's project folders;
- the import never modifies or deletes Bionic data.

## 4. Provenance of this repository

All source files here were written for this project (agent-assisted, human
directed). Verification performed for this release:

- no file carries a third-party copyright or SPDX header;
- every Swift import is an Apple SDK module; `Package.swift` declares **no
  package dependencies**;
- the Python dispatcher imports only the standard library;
- every tracked file (`git ls-files`) was authored here - no vendored files,
  archives, fonts, or third-party binaries are tracked (the documentation
  screenshots are made by this project);
- no LM Studio or Bionic SDK is linked or bundled; those names appear only in
  documentation and in the session-import/migration code that reads the user's
  own LM Studio data.

## 5. Source availability and license texts

- GPL-2.0 obliges anyone distributing binaries to make the corresponding source
  available. The complete source for every release is the public repository at
  https://github.com/thebigbigbuzz/cowcat.ai at the matching tag.
- Shipped with every build (in `Contents/Resources/legal/`): the full
  `GPL-2.0.txt`, this notice file, and the full Python Software Foundation
  License 2.0 text (`PYTHON-PSF-2.0.txt`). The same texts live in the
  repository under `LICENSE` and `docs/licenses/`.
- Names: "LM Studio", "Bionic" and "LM Link" are trademarks of their owner.
  This project is an independent, unaffiliated work; the name "cowcat.ai" is
  descriptive of the interface it provides and does not claim endorsement. If
  that is judged too close to the "Bionic" product name, rename the project
  before wide distribution - it is a branding change, not a code change.
- No warranty: the GPL-2.0 warranty disclaimer in LICENSE applies in full.

## 6. Licensing of derivative use

cowcat.ai is distributed under GPL-2.0-only, which is compatible with the
PSF-2.0 licensed runtime it bundles. If you redistribute the application
bundle, keep this file and the CPython license text that ships inside the
bundled runtime.
