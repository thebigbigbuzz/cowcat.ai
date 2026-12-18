# Design: Tailscale + SSH model fabric (replace LM Link)

Status: proposed (Option 1 chosen 2026-12-18)
Scope: dispatcher (`Dispatcher/router.py`, stdlib only) + config; Swift app reuses `SSHWorkspace.swift`.
Runtime stays external (LM Studio or any OpenAI-compatible `/v1` server). We do **not** build a model loader.

## Goal
- Remove LM Link-specific support (LM Studio's embedded Tailscale/llmster, `lms link`, device-segmented ids).
- Reach peer model servers over **Tailscale + SSH** instead: services stay loopback-bound, reached through `ssh -L` over the tailnet.
- A **monitor** tracks tailnet topology and each peer's model inventory, detects changes, and informs `list`/`dispatch`/`openai-call`.

## Prerequisites (user-provided, like llmster today)
1. `tailscale` CLI + daemon on the controller (read-only `tailscale status --json`). Absent → degrade to SSH-only, topology `unknown`.
2. SSH server on each peer; key-based auth; host in `known_hosts`.
3. An OpenAI-compatible server on each peer bound to `127.0.0.1:<model_port>` (default 1234).

## Config (`config.json`, 0600)
```json
{"tailnet": {
  "model_port": 1234,
  "poll_seconds": 60,
  "ssh_user": "maintainer",
  "hosts": [
    {"name": "testdeviceb", "ssh": "testdeviceb", "user": "maintainer", "model_port": 1234, "ssh_port": 22},
    {"name": "testdevicea", "ssh": "100.x.y.z", "user": "maintainer"}
  ]
}}
```
`hosts` is explicit and stable (no auto-trust). Tailscale supplies online/path for each host.

## Components (all in router.py; single-file artifact preserved)
- `tailscale_status()` → `tailscale status --json` → `{available, backend, self, peers:[{name,dns,ips,online,os,cur_addr,relay,last_seen}]}`.
- `_TailnetTunnel` manager → per host, start `ssh -N -L 127.0.0.1:<lp>:127.0.0.1:<model_port> [-p port] user@ssh`; reuse while alive; stop at exit (`atexit`); local port allocated per host.
- `_probe_models(base)` → `GET /v1/models` through the tunnel.
- `tailnet_refresh(force)` → snapshot `{generated, tailscale, hosts:[{name,topology,tunnel,models,error}]}`; diff vs prior: `peer_up/down`, `path_change` (direct↔relay), `model_added/removed`; append to `state/tailnet_events.jsonl`; write `state/tailnet.json`.
- TTL refresh (`poll_seconds`); `watch` loops.

## Commands
```
router.py tailnet status [--json]
router.py tailnet peers  [--json]
router.py tailnet models [--refresh] [--json]
router.py tailnet refresh [--json]
router.py tailnet watch  [--interval S]
router.py tailnet events [--limit N] [--json]
```
- `list` appends `tailnet:<host>:<model>` from the cached snapshot (no SSH on plain list).
- `openai-call --model tailnet:<host>:<model>` → ensures tunnel → posts to `http://127.0.0.1:<lp>/v1/chat/completions`.
- `dispatch` may target `tailnet:` ids when a snapshot exists.

## Remove LM Link
Delete `link_clients`/`clear_link_clients`/`active_device_ids`, the `link` command, startup elucidation + queue-loop refresh, and `active_devices` use in `local_inventory_entries`. `local_inventory_entries` skips rows with a `deviceIdentifier` (LM Link remote). `sync-local` uses `lms ls` for **this device only**. Update SKILL/CHANGELOG.

## Security
Loopback-only end services; encrypted by Tailscale (WireGuard) and SSH; `StrictHostKeyChecking=yes` + `known_hosts`; no LAN bind; no `tailscale serve` needed.

## Testing (no real Tailscale/SSH in CI)
- Fake `tailscale` CLI script → parser tests.
- Injected prober (`MODEL` env or test hook) → diff/event tests.
- Config validation; snapshot/events shape; `list` includes cached tailnet ids.
- Real SSH path documented, manually verified.

## Out of scope
Built-in model loader; Swift UI beyond reusing `SSHWorkspace`; `tailscale serve`; LM Studio changes.
