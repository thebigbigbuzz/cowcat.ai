#!/usr/bin/env python3
"""Mock-user task matrix: routing permutations + a capped live model sample."""
import json, os, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_ROUTER = os.path.join(ROOT, "Dispatcher", "router.py")
SRC_REGISTRY = os.path.join(ROOT, "Dispatcher", "registry.json")
# Same resolution the app uses: an explicit override, then the machine's
# dispatcher home, then the bundle home. Hard-coding the bundle path made the
# live sample report "No Gemini API key" on a machine whose keys live elsewhere.
def _real_home():
    env = (os.environ.get("MODEL_ROUTER_HOME") or "").strip()
    if env:
        return os.path.expanduser(env)
    for candidate in ("~/.cowcat.ai/dispatcher",
                      "~/Library/Application Support/cowcat.ai/dispatcher"):
        path = os.path.expanduser(candidate)
        if os.path.isfile(os.path.join(path, "config.json")):
            return path
    return os.path.expanduser("~/Library/Application Support/cowcat.ai/dispatcher")


REAL_HOME = _real_home()

# Test the shipped registry shape: the dev registry keeps synthetic LM Link
# fixtures for unit tests, but the installer sanitizes them out.
import shutil, tempfile
TMP = tempfile.mkdtemp(prefix="cowcat.ai-matrix-")
ROUTER = os.path.join(TMP, "router.py")
shutil.copy(SRC_ROUTER, ROUTER)
shutil.copy(SRC_REGISTRY, os.path.join(TMP, "registry.json"))
subprocess.run([sys.executable, os.path.join(ROOT, "scripts", "sanitize_registry.py"),
                os.path.join(TMP, "registry.json"),
                os.path.join(TMP, "registry.json")],
               check=True, capture_output=True)
try:
    cfg = json.load(open(os.path.join(REAL_HOME, "config.json")))
except Exception:
    cfg = {}
json.dump({"api_key": cfg.get("api_key", "")},
          open(os.path.join(TMP, "config.json"), "w"))
HOME = TMP
ENV = dict(os.environ, MODEL_ROUTER_HOME=TMP)

def routable_rows():
    """Rows the dispatcher would actually serve right now (its own list).

    `list --json` filters lmstudio-local entries to live models, so a live
    `lmstudio-local` row also tells us a local chat model is available.
    Returns None when the list command itself fails, so the matrix keeps the
    local-requiring permutations (and fails loudly) instead of skipping them.
    """
    try:
        p = subprocess.run([sys.executable, ROUTER, "list", "--json"],
                           capture_output=True, text=True, env=ENV, timeout=90)
        rows = json.loads(p.stdout)
        return rows if isinstance(rows, list) else None
    except Exception:  # noqa: BLE001 - a matrix failure is reported, not raised
        return None


ROUTABLE_ROWS = routable_rows()
ROUTABLE = set()
for _row in ROUTABLE_ROWS or []:
    _model = _row.get("model") or {}
    for _key in ("id", "name"):
        if _model.get(_key):
            ROUTABLE.add(_model[_key])
# None = unknown (list failed); False = definitively no live local chat model.
HAS_LIVE_LOCAL = (None if ROUTABLE_ROWS is None
                  else any(r.get("provider") == "lmstudio-local"
                           for r in ROUTABLE_ROWS))

JOBS = [
    ("summarize", "Summarize into three bullets: warehouse shipped 12,480 units, returns rose 4% from a packaging defect, labor flat at 3,200 hours."),
    ("extract", "Extract vendor, invoice_no, total as compact JSON: Invoice INV-7 from Northwind, total $190.08."),
    ("classify", "Classify this support ticket as billing, bug, shipping, or other: charged twice for order 5512."),
    ("code", "Write a Python function reverse_string(s: str) -> str. Output code only."),
    ("math", "Compute 37*19+11. Reply with the number only."),
]
POLICIES = ["balanced", "fastest", "cheapest", "best_quality", "private", "high_stakes"]
LIVE = [
    ("gemini", "models/gemini-flash-lite-latest", "flash-lite"),
    ("openai", "local:lmstudio-community/Qwen3-14B-MLX-4bit", "local-qwen14b"),
    ("gemini", "models/gemma-4-26b-a4b-it", "gemma-4-26b"),
]

def call(args, timeout=90):
    t = time.time()
    try:
        p = subprocess.run([sys.executable, ROUTER] + args, capture_output=True,
                           text=True, timeout=timeout, env=ENV)
        return p.returncode, p.stdout, p.stderr, round((time.time()-t)*1000)
    except subprocess.TimeoutExpired:
        return -1, "", "timeout", round((time.time()-t)*1000)

routing = []
skipped = []
failures = []
for name, task in JOBS:
    combos = [(p, "wan-allowed", "low") for p in POLICIES]
    combos += [(p, "this-device", "low") for p in ("balanced", "private")]
    combos += [(p, "wan-allowed", "high") for p in ("balanced", "best_quality", "high_stakes")]
    for policy, privacy, complexity in combos:
        # private policy is forced to this-device, so both need a live local
        # chat model. With none loaded the dispatcher correctly returns
        # no_eligible_models; skip those permutations instead of blaming
        # routing for the machine's LM Studio state.
        if HAS_LIVE_LOCAL is False and (privacy == "this-device" or policy == "private"):
            skipped.append({"job": name, "policy": policy, "privacy": privacy,
                            "complexity": complexity,
                            "reason": "no live local chat model"})
            continue
        rc, out, err, ms = call(["dispatch", "--task", task, "--policy", policy,
                                 "--privacy", privacy, "--complexity", complexity,
                                 "--json"], timeout=45)
        rec = {"job": name, "policy": policy, "privacy": privacy,
               "complexity": complexity, "ok": False, "ms": ms}
        if rc == 0:
            try:
                d = json.loads(out)
                primary = d.get("primary", {})
                fallbacks = [f.get("model") for f in d.get("fallbacks", [])]
                rec.update(ok=bool(primary.get("model")),
                           model=primary.get("model"),
                           provider=primary.get("provider"),
                           tier=primary.get("tier"))
                if primary.get("model") in fallbacks:
                    rec["ok"] = False
                    rec["error"] = "primary in fallbacks"
                # A device-qualified id is legitimate when that peer is
                # connected, so judge routability instead of punctuation: the
                # chosen model must appear in the dispatcher's own list.
                chosen = str(primary.get("model") or "")
                if chosen and ROUTABLE and chosen not in ROUTABLE:
                    rec["ok"] = False
                    rec["error"] = "model not routable (phantom or disconnected peer)"
                if privacy == "this-device" and primary.get("provider") != "lmstudio-local":
                    rec["ok"] = False
                    rec["error"] = "privacy violation"
                if primary.get("tier") == "paid":
                    rec["ok"] = False
                    rec["error"] = "paid model with paid disabled"
            except Exception as e:  # noqa: BLE001
                rec["error"] = f"json: {e}"
        else:
            rec["error"] = (err or out)[:160]
        routing.append(rec)
        if not rec["ok"]:
            failures.append(rec)

live = []
live_skipped = []
for kind, model, label in LIVE:
    if kind != "gemini" and HAS_LIVE_LOCAL is False:
        live_skipped.append({"model": label,
                             "reason": "no live local chat model"})
        continue
    for name, prompt in JOBS[:3]:
        if kind == "gemini":
            args = ["call", "--model", model, "--prompt", prompt,
                    "--max-output-tokens", "40", "--timeout", "45", "--json"]
        else:
            args = ["openai-call", "--model", model, "--prompt", prompt,
                    "--max-output-tokens", "40", "--json"]
        rc, out, err, ms = call(args, timeout=60)
        live.append({"model": label, "job": name, "ok": rc == 0 and bool(out.strip()),
                     "ms": ms, "error": ("" if rc == 0 else (err or out)[:120])})

summary = {
    "routing": {"total": len(routing), "ok": len(routing) - len(failures),
                "skipped": skipped,
                "skip_reason": ("no live local chat model" if skipped else ""),
                "failures": failures[:20],
                "models": {}},
    "live": live,
    "live_skipped": live_skipped,
}
for r in routing:
    if r.get("model"):
        summary["routing"]["models"][r["model"]] = summary["routing"]["models"].get(r["model"], 0) + 1

out_path = os.path.join(ROOT, "dist", "task_matrix.json")
os.makedirs(os.path.dirname(out_path), exist_ok=True)
json.dump({"schema": 1, **summary}, open(out_path, "w"), indent=2)

print("Routing permutations: %d/%d ok" % (summary["routing"]["ok"], len(routing)))
if skipped:
    print("  skipped %d local-only permutations (no live local chat model loaded)"
          % len(skipped))
for m, n in sorted(summary["routing"]["models"].items(), key=lambda x: -x[1]):
    print(f"  {n:3d}  {m}")
if failures:
    print("Failures:")
    for f in failures[:10]:
        print("  ", f["job"], f["policy"], f["privacy"], f["complexity"], f.get("error"))
print("\nLive sample:")
for r in live:
    print(f"  {r['model']:16s} {r['job']:10s} ok={r['ok']} {r['ms']:5d}ms {r['error']}")
for row in live_skipped:
    print(f"  {row['model']:16s} skipped ({row['reason']})")
print(f"\n-> {out_path}")
sys.exit(0 if not failures and any(r['ok'] for r in live) else 1)
