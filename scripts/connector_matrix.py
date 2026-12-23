#!/usr/bin/env python3
"""Probe every configured connector without spending generation where avoidable."""
import json, os, subprocess, sys, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROUTER = os.path.join(ROOT, "Dispatcher", "router.py")
# Use the same home the app uses. Hard-coding the legacy Application Support
# path recreated that folder on every run, and the next app/router start then
# archived it as another dispatcher.merged-* backup.
def _real_home():
    env = (os.environ.get("MODEL_ROUTER_HOME") or "").strip()
    if env:
        return os.path.expanduser(env)
    for candidate in ("~/.cowcat.ai/dispatcher",
                      "~/Library/Application Support/cowcat.ai/dispatcher"):
        path = os.path.expanduser(candidate)
        if os.path.isfile(os.path.join(path, "config.json")):
            return path
    return os.path.expanduser("~/.cowcat.ai/dispatcher")


HOME = _real_home()
ENV = dict(os.environ, MODEL_ROUTER_HOME=HOME)

def router(args, timeout=60):
    t = time.time()
    try:
        p = subprocess.run([sys.executable, ROUTER] + args, capture_output=True,
                           text=True, timeout=timeout, env=ENV)
        return p.returncode, p.stdout, p.stderr, round((time.time()-t)*1000)
    except subprocess.TimeoutExpired:
        return -1, "", "timeout", round((time.time()-t)*1000)

def http_json(url, timeout=5):
    t = time.time()
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode()), round((time.time()-t)*1000)
    except Exception as e:  # noqa: BLE001
        return -1, {"error": str(e)[:160]}, round((time.time()-t)*1000)

results = []
def add(name, kind, ok, detail, ms):
    results.append({"connector": name, "kind": kind, "ok": bool(ok),
                    "detail": str(detail)[:240], "ms": ms})

# Gemini free tier (one tiny generation + catalog)
rc, out, err, ms = router(["call", "--model", "models/gemini-flash-lite-latest",
    "--prompt", "Reply with OK", "--max-output-tokens", "6", "--timeout", "30", "--json"])
add("gemini-flash-lite", "WAN/Google", rc == 0 and bool(out.strip()), (out or err)[:160], ms)
rc, out, err, ms = router(["list", "--provider", "gemini", "--json"])
add("gemini-catalog", "WAN/Google", rc == 0 and bool(out.strip()), f"{len(out)} bytes", ms)

# Gemma API (free, high quota) - one tiny call
rc, out, err, ms = router(["call", "--model", "models/gemma-4-26b-a4b-it",
    "--prompt", "Reply OK", "--max-output-tokens", "6", "--timeout", "30", "--json"])
add("gemma4-api", "WAN/Google", rc == 0 and bool(out.strip()), (out or err)[:160], ms)

# LM Studio local
st, body, ms = http_json("http://127.0.0.1:1234/v1/models")
models = [m.get("id") for m in body.get("data", [])] if isinstance(body, dict) else []
add("lmstudio-local", "LAN/local", st == 200 and bool(models),
    f"{len(models)} models: {', '.join(models[:4])}", ms)
rc, out, err, ms = router(["openai-call", "--model",
    "local:lmstudio-community/Qwen3-14B-MLX-4bit", "--prompt", "Reply with OK",
    "--max-output-tokens", "6", "--json"])
add("lmstudio-local-call", "LAN/local", rc == 0 and bool(out.strip()), (out or err)[:160], ms)

# LM Studio cloud
rc, out, err, ms = router(["list", "--provider", "lmstudio-cloud", "--json"])
add("lmstudio-cloud", "WAN/cloud", rc == 0, out.strip()[:160], ms)

# Open networks (free /models GET per endpoint)
rc, out, err, ms = router(["probe-open-net", "--json"], timeout=90)
ok = False; detail = (out or err)[:160]
try:
    data = json.loads(out); res = data.get("summary", data.get("results", data))
    if isinstance(res, dict):
        good = [k for k, v in res.items() if isinstance(v, dict) and v.get("kind") == "ok"]
        auth = [k for k, v in res.items() if isinstance(v, dict) and v.get("kind") == "auth"]
        ok = rc == 0 and bool(good)
        detail = f"ok={good}; auth={auth}"
except Exception:  # noqa: BLE001
    pass
add("open-networks", "WAN/open-net", ok, detail, ms)

# LM Link peers
lms = os.path.expanduser("~/.lmstudio/bin/lms")
try:
    p = subprocess.run([lms, "link", "status", "--json"], capture_output=True,
                       text=True, timeout=15)
    d = json.loads(p.stdout)
    peers = d.get("peers", [])
    connected = [x.get("deviceName") for x in peers if x.get("status") == "connected"]
    add("lm-link", "LAN/P2P", p.returncode == 0,
        f"{len(peers)} peers, connected={connected}", 0)
except Exception as e:  # noqa: BLE001
    add("lm-link", "LAN/P2P", False, str(e)[:160], 0)

# SSH endpoint inventory (manual transport)
try:
    kh = os.path.expanduser("~/.ssh/known_hosts")
    count = sum(1 for line in open(kh, encoding="utf-8", errors="ignore")
                if line.strip() and not line.startswith("#"))
    add("ssh", "LAN/SSH", count > 0, f"{count} known hosts (manual transport)", 0)
except Exception as e:  # noqa: BLE001
    add("ssh", "LAN/SSH", False, str(e)[:160], 0)

out_path = os.path.join(ROOT, "dist", "connector_matrix.json")
os.makedirs(os.path.dirname(out_path), exist_ok=True)
json.dump({"schema": 1, "results": results}, open(out_path, "w"), indent=2)
print("Connector matrix")
print("| Connector | Kind | OK | Detail | ms |")
print("|---|---|---|---|---|")
for r in results:
    print(f"| {r['connector']} | {r['kind']} | {'yes' if r['ok'] else 'NO'} | {r['detail']} | {r['ms']} |")
print(f"\n{sum(r['ok'] for r in results)}/{len(results)} connectors OK -> {out_path}")
sys.exit(0 if any(r['ok'] for r in results) else 1)
