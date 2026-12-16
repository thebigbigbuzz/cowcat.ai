# Security Policy

## Supported Versions

cowcat.ai ships installers from the [releases page](https://github.com/maintainer/cowcat.ai/releases).
Security fixes land on the current release line only; older versions are not
backported.

| Version | Supported          |
| ------- | ------------------ |
| 0.48.x  | :white_check_mark: |
| < 0.48  | :x:                |

## Scope notes

cowcat.ai is a single-user macOS app with no listening ports, no telemetry and
no accounts. The security-relevant surfaces are:

- **Agent tools** (file read/write, shell) — sandboxed to the workspace folder;
  approval is default-deny. See `docs/ROADMAP.md` ("Security posture").
- **The dispatcher's Gemini API key** — a 0600 file under
  `~/Library/Application Support/cowcat.ai`, owned by the Python dispatcher;
  the app never reads it and it never appears in process arguments.
- **Network fetches** (model discovery, deep research, web search) — outbound
  only; research fetches block loopback/private/link-local addresses and
  re-check every redirect hop.

## Reporting a Vulnerability

Please report security issues by email to security@cowcat.ai (or open a
GitHub issue for anything that is not sensitive). Expect an acknowledgement
within about a week. For fixes, note that releases are ad-hoc signed rather
than notarized; there is no automatic update channel, so updates require
installing a new package.
