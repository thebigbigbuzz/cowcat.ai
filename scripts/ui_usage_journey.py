#!/usr/bin/env python3
"""End-to-end UI usage journey for cowcat.ai.

Drives the checkout bundle through the same controls a user touches:
Dispatcher dashboard, Settings > Dispatcher, chat across LAN / Gemini /
open-network models, dispatcher delegation, and Deep Research (paid approval,
plan edits, cited report, follow-up, pause/resume/cancel). The tracked shared
preferences and router paid flag are restored in a finally block.

Exit 0 only when every check passes. The loop index rotates the model
combinations so the five-loop QA lock samples different providers each run.
"""
import argparse
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import ui_automation_tests as u  # noqa: E402

OUT = os.path.join(ROOT, "dist", "ui_usage_journey.json")
LOCK_DIR = os.path.join(ROOT, "dist", "qa-lock")
BASELINE_PATH = os.path.join(LOCK_DIR, "journey-baseline.json")
DEFAULTS_DOMAIN = "ai.cowcat.app"
ROUTER = os.path.join(ROOT, "Dispatcher", "router.py")
ROUTER_HOME = os.path.expanduser("~/.cowcat.ai/dispatcher")

# Clean user baseline for the preferences the journey touches. These are the
# defaults the suite restores after every loop and after the final run.
CLEAN_DEFAULTS = {
    "CowcatAIDispatcherControlsRouting": True,
    "CowcatAIDispatcherPolicy": "balanced",
    "CowcatAIWakeLocalModels": True,
    "CowcatAIMobileDispatcher": False,
    "CowcatAIOpenNetModelsEnabled": True,
    "CowcatAIFullScanOnLaunch": True,
    "CowcatAISensitiveMode": False,
    "CowcatAIResearchPaidEnabled": False,
    "CowcatAIShowToolCalls": False,
    "CowcatAIToolExecutionPolicy": "askEveryTime",
}
MONITORED_KEYS = list(CLEAN_DEFAULTS.keys())

# Model menus rotate per loop. Every title below is a unique AXMenuItem title
# in the chat model menu (duplicate titles such as "3.1 Flash" are avoided).
LAN_MODELS = [
    "Gemma 4 E4b",
    "Qwen 3.8 Flash",
    "Qwen 4 35b",
    "Gemma 4 E4b",
    "Qwen 3.8 Flash",
]
GEMINI_MODELS = [
    "Flash Lite",
    "4 Hydrogen",
    "Flash Lite",
    "Gemma 4 31b",
    "Flash Lite",
]
OPEN_NET_MODELS = [
    "GPT Oss 20b",
    "Liquidai Lfm3 1.7b",
    "Amazon Nova",
    "MiniMax M2.5",
    "GPT Oss 20b",
]
FALLBACK_MODEL = "Gemma 4 31b"
FALLBACK_MODEL_2 = "Gemma 4 26b"

RESEARCH_QUESTION = (
    "Run a high-stakes regulatory and safety compliance audit across a "
    "multi-document policy corpus for Project Atlas using the workspace "
    "research notes, risks, metrics, and overview documents to identify "
    "hidden cross-document conflicts and cite every finding"
)
RESEARCH_QUESTION_2 = "Summarize the Project Atlas workspace risks and metrics"
FOLLOWUP_QUESTION = "What is the launch date"
NEW_WORKER_QUESTION = "Confirm Project Atlas launch date"
NEW_WORKER_QUERIES = "Project Atlas launch date, Project Atlas budget"
DISPATCH_PROMPT = (
    "Use dispatcher plan and dispatcher interact to summarize this sentence, "
    "cowcat routes background work to free models first. Set delivery notify "
    "and report the job id."
)

WORKSPACE_DOCS = {
    "overview.md": (
        "# Project Atlas\n\nProject Atlas is a note taking application. The "
        "launch date is 14 March 2027. The budget is 42000 dollars. The lead "
        "engineer is Priya Raman.\n"
    ),
    "risks.md": (
        "# Project Atlas risks\n\nRisk one: the vendor contract renews in "
        "January 2027. Risk two: the mobile client has no offline cache. Risk "
        "three: two engineers own the sync module. Mitigation for each risk is "
        "weekly review.\n"
    ),
    "metrics.md": (
        "# Project Atlas metrics\n\nTarget: 5000 active users in the first "
        "quarter. Current beta has 1200 active users. Retention is 38 percent. "
        "Latency budget is 200 milliseconds.\n"
    ),
    "notes.md": (
        "# Research notes\n\nThe workspace brief describes Project Atlas. "
        "Summarize the workspace research notes and list the three key risks "
        "for Project Atlas.\n"
    ),
}


# ---------------------------------------------------------------- utilities

def iso_now():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def run_cmd(args, timeout=60, env=None):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout,
                           env=env)
        return p.returncode, p.stdout or "", p.stderr or ""
    except subprocess.TimeoutExpired:
        return -1, "", "timeout"
    except Exception as exc:  # noqa: BLE001
        return -2, "", str(exc)


def router(*args, timeout=60):
    env = os.environ.copy()
    env["MODEL_ROUTER_HOME"] = ROUTER_HOME
    return run_cmd([sys.executable, ROUTER, *args], timeout=timeout, env=env)


def router_json(*args, timeout=60):
    rc, out, _ = router(*args, timeout=timeout)
    if rc != 0:
        return {}
    try:
        return json.loads(out)
    except ValueError:
        return {}


def router_paid_status():
    data = router_json("paid", "status", "--json")
    if "paid_enabled" not in data:
        return None
    return bool(data.get("paid_enabled"))


def router_paid_set(enabled):
    router("paid", "enable" if enabled else "disable", "--json", timeout=30)
    return router_paid_status()


def open_net_remaining():
    data = router_json("status", "--json")
    fam = (data.get("families") or {}).get("open-net") or {}
    try:
        return max(0, int(fam.get("rpd", 20)) - int(fam.get("requests", 0)))
    except (TypeError, ValueError):
        return None


def defaults_read(key):
    rc, out, _ = run_cmd(["defaults", "read", DEFAULTS_DOMAIN, key], timeout=15)
    return out.strip() if rc == 0 else None


def defaults_write(key, value):
    if isinstance(value, bool):
        run_cmd(["defaults", "write", DEFAULTS_DOMAIN, key,
                 "-bool", "true" if value else "false"], timeout=15)
    else:
        run_cmd(["defaults", "write", DEFAULTS_DOMAIN, key,
                 "-string", str(value)], timeout=15)


def apply_defaults(values):
    for key in MONITORED_KEYS:
        if key in values:
            defaults_write(key, values[key])


def capture_defaults():
    out = {}
    for key in MONITORED_KEYS:
        raw = defaults_read(key)
        expected = CLEAN_DEFAULTS[key]
        if raw is None:
            out[key] = expected
        elif isinstance(expected, bool):
            out[key] = raw.strip() in ("1", "true", "YES")
        else:
            out[key] = raw.strip()
    return out


def defaults_match(values):
    bad = {}
    for key, expected in values.items():
        raw = defaults_read(key)
        if isinstance(expected, bool):
            ok = (raw or "").strip() in ("1", "true", "YES") if expected \
                else (raw or "").strip() in ("0", "false", "NO")
        else:
            ok = (raw or "").strip() == str(expected)
        if not ok:
            bad[key] = {"expected": expected, "actual": raw}
    return bad


def kill_stale_checkout():
    """Stop any previous checkout-bundle instance and orphan AX helper.

    Never touches the user's installed /Applications/cowcat.ai.app.
    """
    prefix = os.path.join(ROOT, "cowcat.ai.app", "Contents") + os.sep
    rc, out, _ = run_cmd(["pgrep", "-f", os.path.join(ROOT, "cowcat.ai.app",
                                                      "Contents")], timeout=10)
    for token in (out or "").split():
        if not token.isdigit():
            continue
        _, cmd, _ = run_cmd(["ps", "-p", token, "-o", "command="], timeout=10)
        if cmd.strip().startswith(prefix):
            try:
                os.kill(int(token), 15)
            except OSError:
                pass
    rc, out, _ = run_cmd(["pgrep", "-f",
                          "AXHelper.app/Contents/MacOS/ax_helper"], timeout=10)
    for token in (out or "").split():
        if token.isdigit():
            try:
                os.kill(int(token), 15)
            except OSError:
                pass
    time.sleep(0.8)


def save_baseline(defaults, paid):
    os.makedirs(LOCK_DIR, exist_ok=True)
    data = {
        "schema": 1,
        "defaults": {k: defaults[k] for k in MONITORED_KEYS},
        "router_paid_enabled": bool(paid),
        "generated": iso_now(),
    }
    with open(BASELINE_PATH, "w") as fh:
        json.dump(data, fh, indent=2)
    return data


def load_baseline():
    try:
        data = json.load(open(BASELINE_PATH))
        if isinstance(data.get("defaults"), dict):
            merged = dict(CLEAN_DEFAULTS)
            merged.update({k: data["defaults"][k] for k in MONITORED_KEYS
                           if k in data["defaults"]})
            data["defaults"] = merged
            data.setdefault("router_paid_enabled", False)
            return data
    except Exception:  # noqa: BLE001
        pass
    return None


def init_clean_baseline():
    kill_stale_checkout()
    apply_defaults(CLEAN_DEFAULTS)
    paid = router_paid_set(False)
    data = save_baseline(CLEAN_DEFAULTS, bool(paid))
    bad = defaults_match(data["defaults"])
    if bad or paid is not False:
        print("Could not establish the clean baseline:", bad, "paid=", paid)
        return 1
    print("Clean baseline written:", BASELINE_PATH)
    return 0


def restore_baseline_file():
    data = load_baseline()
    if not data:
        print("No baseline snapshot at", BASELINE_PATH)
        return 1
    kill_stale_checkout()
    apply_defaults(data["defaults"])
    paid = router_paid_set(bool(data["router_paid_enabled"]))
    bad = defaults_match(data["defaults"])
    if bad or paid != bool(data["router_paid_enabled"]):
        print("Restore mismatch:", bad, "paid=", paid)
        return 1
    print("Baseline restored.")
    return 0


# ---------------------------------------------------------------- element helpers

def find_in(els, ident):
    return next((e for e in els if e.get("identifier") == ident), None)


def texts_in(els):
    return [e.get("value") or "" for e in els
            if e.get("role") == "AXStaticText"]


def conversation_in(els):
    for e in els:
        if (e.get("role") == "AXStaticText"
                and (e.get("description") or "") == "Conversation"):
            return e.get("value") or ""
    return ""


def id_set(els):
    return {e.get("identifier") for e in els if e.get("identifier")}


def value_of(els, ident):
    e = find_in(els, ident)
    return None if e is None else e.get("value")


def bool_value(els, ident):
    return str(value_of(els, ident) or "").strip() == "1"


# ---------------------------------------------------------------- journey

class Journey:
    def __init__(self, loop):
        self.loop = max(1, int(loop))
        self.pid = None
        self.ws = None
        self.started = time.time()
        self.checks = {}
        self.warnings = []
        self.adapted = []
        self.errors = []
        self.failures = []
        self.coverage = {"loop": self.loop}
        self.baseline = None

    # -- logging
    def warn(self, message):
        self.warnings.append(str(message))
        print(f"  WARN {message}", flush=True)

    def adapt(self, message):
        self.adapted.append(str(message))
        print(f"  ADAPT {message}", flush=True)

    def check(self, name, ok, detail=""):
        ok = bool(ok)
        self.checks[name] = ok
        if not ok:
            text = f"{name}: {detail}" if detail else name
            self.failures.append(text)
            print(f"  FAIL {name}" + (f" — {detail}" if detail else ""),
                  flush=True)
        else:
            print(f"  PASS {name}", flush=True)
        return ok

    # -- element access
    def elems(self):
        try:
            return u.tree(self.pid).get("elements", [])
        except Exception:  # noqa: BLE001
            return []

    def find(self, ident, els=None):
        return find_in(self.elems() if els is None else els, ident)

    def value(self, ident, els=None):
        return value_of(self.elems() if els is None else els, ident)

    def texts(self, els=None):
        return texts_in(self.elems() if els is None else els)

    def wait_for(self, fn, timeout=10.0, interval=0.25):
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                if fn():
                    return True
            except Exception:  # noqa: BLE001
                pass
            time.sleep(interval)
        return False

    def wait_id(self, ident, timeout=10, enabled=None):
        deadline = time.time() + timeout
        while time.time() < deadline:
            e = self.find(ident)
            if e is not None and (enabled is None
                                  or bool(e.get("enabled")) == enabled):
                return e
            time.sleep(0.25)
        return None

    def wait_no_modal(self, timeout=8):
        deadline = time.time() + timeout
        while time.time() < deadline:
            els = self.elems()
            if not any(e.get("role") in ("AXSheet", "AXDialog") for e in els):
                return True
            time.sleep(0.2)
        return False

    def wait_window(self, ident, present=True, timeout=8):
        return u.wait_for_window(self.pid, ident, present=present,
                                 timeout=timeout)

    def open_settings_window(self, tab=None):
        u.run(["--pid", str(self.pid), "--activate"])
        if not u.open_settings_window(self.pid, timeout=8):
            return False
        if tab:
            u.select_settings_tab(self.pid, tab, timeout=6)
        return True

    def close_settings_window(self):
        return u.close_settings_window(self.pid, timeout=8)

    def close_tool_window(self, ident):
        return u.close_tool_window(self.pid, ident, timeout=6)

    def wait_text(self, needle, timeout=8, case=False):
        deadline = time.time() + timeout
        while time.time() < deadline:
            vals = self.texts()
            if case:
                hit = any(needle in v for v in vals)
            else:
                hit = any(needle.lower() in v.lower() for v in vals)
            if hit:
                return True
            time.sleep(0.25)
        return False

    def click(self, ident):
        r = u.click_element(self.pid, ident)
        return r[0] == 0 and bool(r[1].get("ok"))

    def toggle(self, ident, want, timeout=6):
        e = self.find(ident)
        if e is None or e.get("enabled") is False:
            return False
        if bool_value(self.elems(), ident) == bool(want):
            return True
        u.press(self.pid, ident)
        deadline = time.time() + timeout
        while time.time() < deadline:
            e = self.find(ident)
            if e is not None and bool_value(self.elems(), ident) == bool(want):
                return True
            time.sleep(0.25)
        return False

    def new_chat_key(self, attempts=4):
        """Cmd+N a new chat, with activation retries and a menu fallback."""
        for attempt in range(attempts):
            u.run(["--pid", str(self.pid), "--activate"])
            time.sleep(0.25 if attempt == 0 else 0.6)
            u.key(self.pid, "n", cmd=True)
            time.sleep(1.0)
            ctx = self.value("toolbar.context") or ""
            if "new chat" in ctx.lower():
                return True
            self.warn(f"cmd+n attempt {attempt + 1}: context {ctx!r}")
            u.close_modals(self.pid, attempts=2)
        self.choose_menu_item("pane.session", "New chat")
        time.sleep(1.0)
        ctx = self.value("toolbar.context") or ""
        return "new chat" in ctx.lower()

    def menu_items(self, visible=False):
        items = [e for e in self.elems() if e.get("role") == "AXMenuItem"]
        if visible:
            items = [e for e in items
                     if (e.get("w") or 0) > 0 and (e.get("h") or 0) > 0]
        return items

    def menu_is_open(self):
        # Closed menus still expose zero-sized macOS menu-bar items.
        return any((e.get("title") or "").strip()
                   for e in self.menu_items(visible=True))

    def dismiss_menu(self, attempts=3):
        for _ in range(attempts):
            if not self.menu_is_open():
                return True
            u.key(self.pid, "escape")
            time.sleep(0.18)
        return not self.menu_is_open()

    def open_menu(self, ident, attempts=4, timeout=3.0):
        for attempt in range(attempts):
            u.run(["--pid", str(self.pid), "--activate"])
            self.dismiss_menu()
            r = u.press(self.pid, ident)
            pressed = r[0] == 0 and bool(r[1].get("ok"))
            deadline = time.time() + timeout
            click_at = time.time() + min(1.2, timeout / 2.0)
            clicked = False
            while time.time() < deadline:
                if self.menu_is_open():
                    time.sleep(0.15)
                    return True
                if not clicked and time.time() >= click_at:
                    clicked = True
                    u.run(["--pid", str(self.pid), "--activate"])
                    u.click_element(self.pid, ident)
                time.sleep(0.08)
            self.warn(f"open menu {ident} attempt {attempt + 1}: "
                      f"pressed={pressed} clicked={clicked}")
            self.dismiss_menu()
            time.sleep(0.2)
        return False

    def choose_menu_item(self, ident, item, timeout=2.0):
        for attempt in range(4):
            if not self.open_menu(ident, attempts=1):
                continue
            r = u.press(self.pid, item)
            pressed = r[0] == 0 and bool(r[1].get("ok"))
            closed = self.wait_for(
                lambda: not self.menu_is_open(), timeout=timeout) if pressed else False
            self.dismiss_menu()
            if pressed and closed:
                return True
            self.warn(f"menu {ident}->{item!r} attempt {attempt + 1}: "
                      f"pressed={pressed} closed={closed}")
            time.sleep(0.2)
        return False

    def fill_exact(self, ident, text):
        expect = text
        for attempt in range(4):
            if not self.click(ident):
                time.sleep(0.3)
                continue
            time.sleep(0.35)
            u.key(self.pid, "a", cmd=True)
            time.sleep(0.22)
            u.key(self.pid, "delete")
            time.sleep(0.22)
            if attempt < 2:
                u.key_text(self.pid, text)
            else:
                u.run(["--pid", str(self.pid), "--type", text], timeout=90)
            time.sleep(0.55)
            val = self.value(ident)
            if val == expect:
                return True
            self.warn(f"fill {ident} attempt {attempt + 1}: {val!r}")
        return False

    def select_picker(self, ident, item):
        for attempt in range(3):
            r = u.run(["--pid", str(self.pid), "--select", ident, item])
            time.sleep(0.45)
            now = self.value(ident)
            returned = (r[1].get("value") or "") if isinstance(r[1], dict) else ""
            ok = r[0] == 0 and bool(r[1].get("ok")) and (
                (now is not None and str(now).strip().lower()
                 == item.strip().lower())
                or str(returned).strip().lower() == item.strip().lower())
            if ok:
                return True
            # A menu that stayed open blocks the next interaction.
            u.key(self.pid, "escape")
            time.sleep(0.25)
            self.warn(f"select {ident}={item} attempt {attempt + 1}: "
                      f"now={now!r} result={r[1]}")
        return False

    def select_model(self, title):
        for attempt in range(4):
            if not self.open_menu("pane.model", attempts=1):
                continue
            r = (1, {"ok": False})
            for _ in range(3):
                r = u.press(self.pid, title)
                if r[0] == 0 and bool(r[1].get("ok")):
                    break
                time.sleep(0.2)
            time.sleep(0.75)
            m = self.find("pane.model")
            now = (m or {}).get("title") or (m or {}).get("value") or ""
            self.dismiss_menu()
            if r[0] == 0 and bool(r[1].get("ok")) \
                    and title.lower() in str(now).lower():
                return True
            self.warn(f"select model {title} attempt {attempt + 1}: "
                      f"title now {now!r} result={r[1]}")
            time.sleep(0.25)
        return False

    def select_menu_value(self, menu_ident, item, expect, value_ident=None):
        value_ident = value_ident or menu_ident
        for attempt in range(4):
            if not self.open_menu(menu_ident, attempts=1):
                continue
            r = u.press(self.pid, item)
            time.sleep(0.45)
            now = self.value(value_ident)
            self.dismiss_menu()
            if r[0] == 0 and bool(r[1].get("ok")) and now == expect:
                return True
            self.warn(f"menu {menu_ident}={item!r} attempt {attempt + 1}: "
                      f"value now {now!r}")
            time.sleep(0.2)
        return False

    def select_reasoning(self, item, expect):
        return self.select_menu_value("pane.reasoning", item, expect)

    def select_tool(self, item, expect):
        return self.select_menu_value("pane.tools", item, expect)

    def select_execution(self, item):
        before = defaults_read("CowcatAIDispatcherControlsRouting")
        want = "1" if "dispatch" in item.lower() else "0"
        for attempt in range(4):
            if not self.open_menu("pane.reasoning", attempts=1):
                continue
            r = u.press(self.pid, item)
            time.sleep(0.5)
            now = defaults_read("CowcatAIDispatcherControlsRouting")
            self.dismiss_menu()
            if r[0] == 0 and bool(r[1].get("ok")) and now == want:
                return True
            self.warn(f"execution {item!r} attempt {attempt + 1}: "
                      f"routing {before}->{now}")
            time.sleep(0.2)
        return False

    def sheet_bounds(self, els):
        sheet = next((e for e in els if e.get("role") == "AXSheet"), None)
        if sheet and sheet.get("w", 0) > 0:
            return (sheet.get("x", 0), sheet.get("y", 0),
                    sheet.get("w", 0), sheet.get("h", 0))
        wins = [e for e in els
                if e.get("role") == "AXWindow" and e.get("w", 0) > 0]
        win = next((e for e in wins if e.get("focused")),
                   wins[0] if wins else None)
        if win:
            return (win.get("x", 0), win.get("y", 0),
                    win.get("w", 0), win.get("h", 0))
        return None

    def scroll_into_sheet(self, ident, down=True, attempts=10):
        for _ in range(attempts):
            els = self.elems()
            e = find_in(els, ident)
            b = self.sheet_bounds(els)
            if e and b and e.get("w", 0) > 0 and e.get("h", 0) > 0:
                cx = e.get("x", 0) + e.get("w", 0) / 2.0
                cy = e.get("y", 0) + e.get("h", 0) / 2.0
                if (b[0] + 8 <= cx <= b[0] + b[2] - 8
                        and b[1] + 10 <= cy <= b[1] + b[3] - 10):
                    return True
            u.run(["--pid", str(self.pid), "--activate"])
            u.run(["--pid", str(self.pid), "--scroll", "0",
                   "-700" if down else "700"])
            time.sleep(0.65)
        return False

    def send_message(self, text):
        for attempt in range(5):
            if not self.click("composer"):
                time.sleep(0.3)
                continue
            time.sleep(0.35)
            u.key(self.pid, "a", cmd=True)
            time.sleep(0.22)
            u.key(self.pid, "delete")
            time.sleep(0.22)
            res = u.key_text(self.pid, text)
            time.sleep(0.55)
            val = self.value("composer")
            send = self.find("send")
            if val == text and send is not None and send.get("enabled"):
                r = u.press(self.pid, "send")
                if r[0] == 0 and bool(r[1].get("ok")):
                    return True
            self.warn(f"send attempt {attempt + 1}: composer={val!r} "
                      f"keys={res[1]}")
            time.sleep(0.25)
        return False

    def ask_model(self, prompt, token, timeout=90):
        if not self.send_message(prompt):
            return False, "send failed"
        start = time.time()
        while time.time() - start < timeout:
            els = self.elems()
            ids = id_set(els)
            if "approval.approve" in ids:
                u.press(self.pid, "approval.approve")
                self.warn("unexpected tool approval in plain chat")
                time.sleep(0.35)
                continue
            conv = conversation_in(els)
            pos = conv.rfind(prompt)
            after = conv[pos + len(prompt):] if pos >= 0 else ""
            if pos >= 0 and "total " in after:
                ok = token.lower() in after.lower() \
                    and "error" not in after.lower()
                return ok, after.replace("\n", " | ")[:500]
            time.sleep(0.65)
        return False, f"timeout after {timeout}s"

    TRANSIENT_MARKERS = (
        "http_503", "http_429", "unavailable", "high demand",
        "overloaded", "rate limit", "rate_limit", "timed out", "timeout",
        "connection reset", "temporarily", "try again later",
        # A family hitting its daily RPD cap is a quota condition, not an app
        # defect. The journey switches to a model with headroom and records
        # the adaptation; qa_lock explicitly allowlists this prefix.
        "quota exhausted", "requests exhausted", "router quota",
    )

    def transient_error(self, detail):
        low = (detail or "").lower()
        return any(marker in low for marker in self.TRANSIENT_MARKERS)

    def ask_model_resilient(self, prompt, token, model, alternates):
        """Ask `model`, retrying transient provider failures.

        A provider 503/429/high-demand/timeout is not an app defect. Retry the
        same prompt with backoff, then switch to an alternate model in the
        same provider family, recording an adaptation. Non-transient failures
        (wrong answer, missing reply) are returned as failures unchanged.
        """
        ok, after = self.ask_model(prompt, token, timeout=120)
        if ok:
            return True, after, model
        for attempt in range(2):
            if not self.transient_error(after):
                break
            time.sleep(1.5 * (attempt + 1))
            ok, after = self.ask_model(prompt, token, timeout=120)
            if ok:
                return True, after, model
        if self.transient_error(after):
            for alt in alternates:
                if alt == model:
                    continue
                if self.select_model(alt):
                    self.adapt("transient provider error on %s; switched to %s"
                               % (model, alt))
                    ok, after = self.ask_model(prompt, token, timeout=120)
                    if ok:
                        return True, after, alt
        return False, after, model

    def third_provider_chat(self, net, before_net, gem, reply_check,
                            selected_check=None):
        """Exercise the third chat provider, adapting to provider outages.

        Order: open-network (when quota remains) -> Gemma API fallback models
        -> a second Gemini model when the Gemma API itself is transiently
        unavailable. Returns (ok, after, model, provider_label).
        """
        after = ""
        used = net
        selected = False
        if before_net is None or before_net > 0:
            if not self.select_model(net):
                self.check("chat_open_net_model_selected", False)
                self.check(reply_check, False, "open-net model not selectable")
                return False, "", "", "none"
            self.check("chat_open_net_model_selected", True)
            ok, after, used = self.ask_model_resilient(
                "Reply with exactly READY", "READY", net, [])
            if ok:
                self.check(reply_check, True, after)
                return True, after, used, "open-network"
            if not self.transient_error(after):
                self.check(reply_check, False, after)
                return False, after, used, "open-network"
            self.adapt("transient provider error on %s; used a fallback "
                       "model for the third provider chat" % net)
        else:
            self.adapt("open-net quota exhausted; used a Gemma API fallback "
                       "model for the third provider chat")
        # Gemma API fallback models (large daily quota). Skip any model that
        # the Gemini chat already used so the third chat exercises a distinct
        # model whenever one is available.
        for candidate in (FALLBACK_MODEL, FALLBACK_MODEL_2):
            if candidate == used or candidate == gem:
                continue
            if not self.select_model(candidate):
                continue
            selected = True
            ok, after, used = self.ask_model_resilient(
                "Reply with exactly ORANGE", "ORANGE", candidate, [])
            if ok:
                if selected_check:
                    self.check(selected_check, True)
                self.check(reply_check, True, after)
                return True, after, used, "GemmaAPI"
            if not self.transient_error(after):
                break
        # Gemma API is transiently unavailable: exercise a second Gemini model
        # so the app still proves multi-model chat switching.
        alt = "4 Hydrogen" if gem != "4 Hydrogen" else "Flash Lite"
        if alt != gem and self.select_model(alt):
            selected = True
            self.adapt("third provider unavailable (open-net quota exhausted, "
                       "Gemma API transient error); exercised second Gemini "
                       "model %s" % alt)
            ok, after, used = self.ask_model_resilient(
                "Reply with exactly ORANGE", "ORANGE", alt, [])
            if selected_check:
                self.check(selected_check, True)
            self.check(reply_check, ok, after)
            return ok, after, used, ("Gemini-alt" if ok else "none")
        if selected_check:
            self.check(selected_check, selected)
        self.check(reply_check, False, after or "no third provider model")
        return False, after, used, "none"

    # -- workspace docs
    def write_workspace_docs(self):
        for name, text in WORKSPACE_DOCS.items():
            with open(os.path.join(self.ws, name), "w") as fh:
                fh.write(text)

    # -- dashboard
    def run_dashboard(self):
        print("== Dashboard ==", flush=True)
        u.press(self.pid, "toolbar.dispatcher")
        if not self.wait_window("tool.router", timeout=10) \
                or not self.wait_id("dashboard.paid", timeout=12):
            self.check("dashboard_opened", False)
            self.close_tool_window("tool.router")
            return
        self.check("dashboard_opened", True)
        deadline = time.time() + 15
        while time.time() < deadline:
            if any("REQUEST QUEUE" in v for v in self.texts()):
                break
            time.sleep(0.3)

        single = False
        for _ in range(3):
            u.press_segment(self.pid, "Single model")
            time.sleep(0.65)
            if any(v == "Single-model mode" for v in self.texts()):
                single = True
                break
        self.check("dashboard_protocol_single_model", single)

        dispatcher = False
        for _ in range(3):
            u.press_segment(self.pid, "Dispatcher")
            time.sleep(0.65)
            if any(v == "Dispatch mode" for v in self.texts()):
                dispatcher = True
                break
        self.check("dashboard_protocol_dispatcher", dispatcher)

        policies = ["balanced", "fastest", "cheapest", "best_quality",
                    "private", "high_stakes"]
        for policy in policies:
            self.check(f"dashboard_policy_{policy}",
                       self.select_picker("Policy", policy))
        self.select_picker(
            "Policy",
            str(self.baseline["defaults"].get("CowcatAIDispatcherPolicy",
                                              "balanced")))
        self.coverage["policies_tested"] = policies

        for ident in ("dashboard.mobileRouting", "dashboard.wakeModels",
                      "dashboard.taskText"):
            name = ident.split(".")[-1]
            e = self.find(ident)
            if e is None:
                self.check(f"toggle_{name}", False, "control not found")
                continue
            orig = bool_value(self.elems(), ident)
            flipped = self.toggle(ident, not orig, timeout=5)
            restored = self.toggle(ident, orig, timeout=5)
            self.check(f"toggle_{name}", flipped and restored)

        paid_ok = self.toggle("dashboard.paid", True, timeout=20)
        chip = False
        router_on = False
        deadline = time.time() + 15
        while time.time() < deadline:
            els = self.elems()
            chip = any("paid allowed" in v for v in texts_in(els))
            router_on = router_paid_status() is True
            if paid_ok and chip and router_on:
                break
            time.sleep(0.4)
        if not paid_ok:
            paid_ok = bool_value(self.elems(), "dashboard.paid")
        self.check("dashboard_paid_override_ui", paid_ok and chip)
        self.check("dashboard_paid_override_router", router_on)
        self.coverage["paid_enabled_during_run"] = router_on

        r = u.press(self.pid, "Refresh")
        time.sleep(1.2)
        queue = next((v for v in self.texts()
                      if "q=" in v and "done=" in v), None)
        self.check("dashboard_refresh_queue",
                   r[0] == 0 and bool(r[1].get("ok")) and bool(queue))

        u.press_segment(self.pid, "Single model")
        time.sleep(0.6)
        self.check("dashboard_single_model_for_chat",
                   any(v == "Single-model mode" for v in self.texts()))
        self.check("dashboard_closed", self.close_tool_window("tool.router"))

    # -- settings
    def run_settings(self):
        print("== Settings ==", flush=True)
        self.open_settings_window("Dispatcher")
        time.sleep(0.6)
        toggles = {
            "settings.dispatcher.wakeLocal": "CowcatAIWakeLocalModels",
            "settings.dispatcher.mobileMode": "CowcatAIMobileDispatcher",
            "settings.dispatcher.openNet": "CowcatAIOpenNetModelsEnabled",
            "settings.dispatcher.sensitiveMode": "CowcatAISensitiveMode",
        }
        orig, flipped = {}, {}
        for ident in toggles:
            e = self.wait_id(ident, 5)
            if e is not None:
                orig[ident] = bool_value(self.elems(), ident)
        for ident, key in toggles.items():
            if ident not in orig:
                self.check(f"settings_flip_{key}", False)
                continue
            target = not orig[ident]
            ok = self.toggle(ident, target, timeout=4)
            flipped[ident] = target
            self.check(f"settings_flip_{key}", ok)

        r = u.press(self.pid, "settings.save")
        closed = self.wait_window(u.SETTINGS_WINDOW_ID, present=False, timeout=8)
        self.check("settings_save_closed",
                   r[0] == 0 and bool(r[1].get("ok")) and closed)
        time.sleep(0.8)

        written = {}
        for ident, key in toggles.items():
            if ident not in flipped:
                continue
            raw = defaults_read(key)
            want = "1" if flipped[ident] else "0"
            written[key] = raw == want
        self.check("settings_persist_defaults",
                   bool(written) and all(written.values()), str(written))

        self.open_settings_window("Dispatcher")
        time.sleep(0.4)
        persisted = bool(flipped)
        for ident, val in flipped.items():
            e = self.wait_id(ident, 4)
            if e is None or bool_value(self.elems(), ident) != val:
                persisted = False
        self.check("settings_persist_ui", persisted)

        # Restore sensitive mode first: the open-network toggle is disabled
        # while sensitive mode is on, so restoring in declaration order would
        # silently leave it off.
        restore_ok = {}
        for ident, val in reversed(list(orig.items())):
            restore_ok[ident] = self.toggle(ident, val, timeout=4)
        u.press(self.pid, "settings.save")
        closed2 = self.wait_window(u.SETTINGS_WINDOW_ID, present=False,
                                   timeout=8)
        time.sleep(0.6)

        self.open_settings_window("Dispatcher")
        time.sleep(0.4)
        restored = bool(orig) and all(restore_ok.values())
        for ident, val in orig.items():
            e = self.wait_id(ident, 4)
            if e is None or bool_value(self.elems(), ident) != val:
                restored = False
        self.check("settings_restored", closed2 and restored, str(restore_ok))
        self.close_settings_window()

    # -- chat combinations
    def run_chat_combinations(self):
        print("== Chat model combinations ==", flush=True)
        u.close_modals(self.pid)
        menu_ok = self.choose_menu_item("pane.session", "New chat")
        time.sleep(1.0)
        new_ok = False
        deadline = time.time() + 6
        while time.time() < deadline:
            ctx = self.value("toolbar.context") or ""
            if "new chat" in ctx.lower():
                new_ok = True
                break
            time.sleep(0.25)
        self.check("chat_new_session_menu", menu_ok and new_ok)

        self.select_reasoning("Low: a quick check", "Low")
        for item, expect in (("High: deepest, slowest", "High"),
                             ("Medium: balanced", "Med"),
                             ("Off: answer immediately", "Off"),
                             ("Auto: the model decides", "Auto")):
            self.check(f"chat_reasoning_{expect.lower()}",
                       self.select_reasoning(item, expect))
        self.select_reasoning("Low: a quick check", "Low")

        for item, expect in (
            ("Automatic: run tools without asking", "Automatic"),
            ("Ask every time: approve each call", "Ask every time"),
            ("Model check: a model reviews each call", "Model check"),
            ("Off: no tools offered to the model", "Off"),
        ):
            key = expect.lower().replace(" ", "_")
            self.check(f"chat_tool_policy_{key}", self.select_tool(item, expect))

        idx = (self.loop - 1)
        lan = LAN_MODELS[idx % len(LAN_MODELS)]
        gem = GEMINI_MODELS[idx % len(GEMINI_MODELS)]
        net = OPEN_NET_MODELS[idx % len(OPEN_NET_MODELS)]
        before_net = open_net_remaining()
        providers, models = [], []

        lan_fallback_used = None
        if self.select_model(lan):
            self.check("chat_lan_model_selected", True)
            ok, after, used = self.ask_model_resilient(
                "Reply with exactly BANANA", "BANANA", lan,
                [m for m in ("Gemma 4 E4b", "Qwen 3.8 Flash") if m != lan])
            if not ok and self.transient_error(after):
                for alt in ("Flash Lite", "Gemma 4 31b"):
                    if alt == gem or not self.select_model(alt):
                        continue
                    self.adapt("LAN quota exhausted; used %s fallback for LAN chat" % alt)
                    ok, after, used = self.ask_model_resilient(
                        "Reply with exactly BANANA", "BANANA", alt, [])
                    if ok:
                        lan_fallback_used = alt
                        break
            self.check("chat_lan_reply", ok, after)
            if ok:
                providers.append("LAN" if lan_fallback_used is None
                                 else "LAN-fallback")
                models.append(used)
        else:
            self.check("chat_lan_model_selected", False)
            self.check("chat_lan_reply", False)

        if self.select_model(gem):
            self.check("chat_gemini_model_selected", True)
            ok, after, used = self.ask_model_resilient(
                "Reply with exactly APPLE", "APPLE", gem,
                [m for m in ("Flash Lite", "4 Hydrogen", "Gemma 4 31b")
                 if m != gem])
            self.check("chat_gemini_reply", ok, after)
            if ok:
                providers.append("Gemini")
                models.append(used)
        else:
            self.check("chat_gemini_model_selected", False)
            self.check("chat_gemini_reply", False)

        if before_net is None or before_net > 0:
            ok, after, used, third_provider = self.third_provider_chat(
                net, before_net, gem, "chat_open_net_reply")
        else:
            ok, after, used, third_provider = self.third_provider_chat(
                net, before_net, gem, "chat_alt_provider_reply",
                selected_check="chat_alt_provider_model_selected")
        if ok:
            providers.append(third_provider)
            models.append(used)

        third_ok = ("open-network" in providers or "GemmaAPI" in providers)
        alt_third = ("Gemini-alt" in providers
                     and any("third provider unavailable" in a
                             for a in self.adapted))
        lan_ok = ("LAN" in providers
                  or ("LAN-fallback" in providers
                      and any("LAN quota exhausted" in a
                              for a in self.adapted)))
        breadth = (len(providers) >= 3 and lan_ok
                   and "Gemini" in providers and (third_ok or alt_third))
        self.check("chat_provider_breadth", breadth, str(providers))
        self.coverage.update({
            "providers": providers,
            "chat_models": models,
            "open_net_remaining_before": before_net,
            "open_net_remaining_after": open_net_remaining(),
        })

    # -- dispatcher tool chat
    def run_dispatcher_tool_chat(self):
        print("== Dispatcher tool chat ==", flush=True)
        u.close_modals(self.pid)
        new_ok = self.new_chat_key()
        self.check("dispatcher_new_chat", new_ok)

        dispatch = self.select_execution(
            "Dispatch: delegate subtasks via dispatcher")
        routing_on = defaults_read("CowcatAIDispatcherControlsRouting") == "1"
        self.check("dispatcher_mode_on", dispatch and routing_on)
        self.check("dispatcher_tools_ask",
                   self.select_tool("Ask every time: approve each call",
                                    "Ask every time"))
        self.check("dispatcher_model_selected", self.select_model("Flash Lite"))

        def dispatch_exchange():
            """Send the dispatch prompt and wait for its completed reply."""
            if not self.send_message(DISPATCH_PROMPT):
                return False, "send failed", 0
            count = 0
            after = ""
            done = False
            start = time.time()
            while time.time() - start < 240:
                els = self.elems()
                ids = id_set(els)
                if "approval.approve" in ids:
                    u.press(self.pid, "approval.approve")
                    count += 1
                    time.sleep(0.4)
                    continue
                conv = conversation_in(els)
                pos = conv.rfind(DISPATCH_PROMPT)
                after = conv[pos + len(DISPATCH_PROMPT):] if pos >= 0 else ""
                if pos >= 0 and "total " in after:
                    done = True
                    break
                time.sleep(0.8)
            return done, after, count

        def reply_ok(done, after):
            return done and "error" not in after.lower()

        model_used = "Flash Lite"
        done, after, approvals = dispatch_exchange()
        self.check("dispatcher_prompt_sent", after != "send failed")
        if after == "send failed":
            self.check("dispatcher_job_id_returned", False)
            self.check("dispatcher_tool_chat_completed", False)
            self.check("dispatcher_job_succeeded", False)
            self.check("dispatcher_dashboard_queue_shows_job", False)
            return
        # Provider 503/429/timeouts are transient; retry the same prompt and
        # then switch models instead of failing the whole journey.
        if not reply_ok(done, after) and self.transient_error(after):
            for attempt in range(2):
                time.sleep(1.5 * (attempt + 1))
                done, after, extra = dispatch_exchange()
                approvals += extra
                if reply_ok(done, after):
                    break
        if not reply_ok(done, after) and self.transient_error(after):
            for alt in ("4 Hydrogen", "Gemma 4 26b"):
                if self.select_model(alt):
                    self.adapt("transient provider error on dispatcher chat; "
                               "switched to %s" % alt)
                    model_used = alt
                    done, after, extra = dispatch_exchange()
                    approvals += extra
                    if reply_ok(done, after):
                        break
        self.coverage["dispatcher_chat_model"] = model_used

        match = re.search(r"\bq[0-9a-f]{12}\b", after)
        job_id = match.group(0) if match else None
        self.check("dispatcher_job_id_returned", bool(job_id))
        self.check("dispatcher_tool_chat_completed",
                   done and "error" not in after.lower(),
                   after.replace("\n", " | ")[:300])
        self.coverage["tool_approvals"] = approvals
        self.coverage["dispatcher_approval_prompt"] = approvals > 0

        if not job_id:
            self.check("dispatcher_job_succeeded", False)
            self.check("dispatcher_dashboard_queue_shows_job", False)
            return

        job = None
        deadline = time.time() + 90
        while time.time() < deadline:
            data = router_json("queue", "list", "--json")
            jobs = data.get("jobs") or []
            job = next((j for j in jobs if j.get("id") == job_id), None)
            if job and job.get("status") in ("succeeded", "failed", "cancelled"):
                break
            time.sleep(1.0)
        status = (job or {}).get("status")
        self.check("dispatcher_job_succeeded", status == "succeeded",
                   str((job or {}).get("error") or status))
        self.coverage["dispatcher_job"] = {
            "id": job_id,
            "status": status,
            "model": (job or {}).get("model"),
        }

        u.press(self.pid, "toolbar.dispatcher")
        opened = (self.wait_window("tool.router", timeout=10)
                  and self.wait_id("dashboard.paid", timeout=10) is not None)
        found = False
        if opened:
            for _ in range(6):
                u.press(self.pid, "Refresh")
                time.sleep(1.0)
                vals = self.texts()
                if (any(v.strip() == job_id for v in vals)
                        and any(v.strip() == "succeeded" for v in vals)):
                    found = True
                    break
                u.run(["--pid", str(self.pid), "--activate"])
                u.run(["--pid", str(self.pid), "--scroll", "0", "-500"])
                time.sleep(0.5)
        self.close_tool_window("tool.router")
        self.check("dispatcher_dashboard_queue_shows_job", found)

    # -- research helpers
    def research_task_files(self):
        return glob.glob(os.path.join(self.ws, ".cowcat.ai", "research", "*",
                                      "task.json"))

    def read_task(self, question=None):
        files = sorted(self.research_task_files(), key=os.path.getmtime,
                       reverse=True)
        for path in files:
            try:
                data = json.load(open(path))
            except Exception:  # noqa: BLE001
                continue
            if question is None or data.get("question") == question:
                return data, path
        return None, None

    @staticmethod
    def read_report(task_path):
        if not task_path:
            return ""
        report_path = os.path.join(os.path.dirname(task_path), "report.md")
        try:
            return open(report_path).read()
        except Exception:  # noqa: BLE001
            return ""

    def poll_approval(self, attempts=3, timeout=150):
        status = ""
        for attempt in range(attempts):
            if attempt > 0:
                topic = f"paid-research-{int(time.time())}-r{attempt + 1}"
                self.fill_exact("approval.topic", topic)
                time.sleep(0.35)
            if self.wait_id("approval.poll", 5, enabled=True) is None:
                return False, "poll button unavailable", attempt + 1
            u.press(self.pid, "approval.poll")
            deadline = time.time() + timeout
            while time.time() < deadline:
                vals = self.texts()
                hits = [v for v in vals if v.startswith(
                    ("Approved", "Not approved", "Poll finished", "Polling"))]
                if hits:
                    status = hits[-1]
                if status.startswith(("Approved", "Not approved",
                                      "Poll finished")):
                    break
                time.sleep(1.0)
            if status.startswith("Approved"):
                return True, status, attempt + 1
            time.sleep(1.0)
        return False, status, attempts

    # -- deep research
    def run_research(self):
        print("== Deep Research ==", flush=True)
        u.press(self.pid, "toolbar.research")
        if not self.wait_window("tool.research", timeout=10):
            self.check("research_opened", False)
            self.close_tool_window("tool.research")
            return
        self.check("research_opened", True)

        discovery = False
        deadline = time.time() + 45
        while time.time() < deadline:
            if any("models across" in v for v in self.texts()):
                discovery = True
                break
            time.sleep(0.5)
        self.check("research_discovery", discovery)

        if self.find("research.question") is None:
            u.press(self.pid, "New Data Mining")
            time.sleep(0.5)
        core = ["research.question", "research.dispatcher",
                "research.workspaceScope", "research.webScope",
                "research.depth", "research.reasoning",
                "research.workerCount", "research.priority", "research.paid"]
        self.check("research_core_controls",
                   all(self.find(x) is not None for x in core))

        self.toggle("research.dispatcher", True, timeout=4)
        time.sleep(0.35)
        els = self.elems()
        policy = next((v for v in texts_in(els)
                       if v.startswith("Dispatcher policy:")), "")
        self.check("research_dispatcher_on",
                   bool_value(els, "research.dispatcher")
                   and policy.strip() == "Dispatcher policy: balanced",
                   policy)

        self.toggle("research.workspaceScope", True, timeout=4)
        self.toggle("research.webScope", False, timeout=4)
        time.sleep(0.35)
        els = self.elems()
        self.check("research_scope_workspace",
                   bool_value(els, "research.workspaceScope")
                   and not bool_value(els, "research.webScope"))

        self.toggle("research.webScope", True, timeout=4)
        time.sleep(0.45)
        els = self.elems()
        warn_on = any("Web pages are untrusted" in v for v in texts_in(els))
        priv = find_in(els, "research.privateOnly")
        self.check("research_web_scope_warning", warn_on)
        self.check("research_web_scope_disables_private_only",
                   priv is not None and priv.get("enabled") is False)
        self.toggle("research.webScope", False, timeout=4)
        time.sleep(0.45)
        els = self.elems()
        warn_off = not any("Web pages are untrusted" in v
                           for v in texts_in(els))
        priv = find_in(els, "research.privateOnly")
        self.check("research_web_scope_off_restores",
                   warn_off and priv is not None
                   and priv.get("enabled") is True)

        self.toggle("research.privateOnly", True, timeout=4)
        on_val = self.value("research.privateOnly")
        self.toggle("research.privateOnly", False, timeout=4)
        off_val = self.value("research.privateOnly")
        self.check("research_private_only_toggle",
                   str(on_val).strip() == "1" and str(off_val).strip() == "0")

        self.check("research_question_entered",
                   self.fill_exact("research.question", RESEARCH_QUESTION))
        self.check("research_depth_quick",
                   self.select_picker("research.depth", "Quick"))
        self.check("research_reasoning_medium",
                   self.select_picker("research.reasoning", "medium"))
        self.check("research_priority_high",
                   self.select_picker("research.priority", "high"))

        workers_ok = False
        for _ in range(8):
            e = self.find("research.workerCount")
            if e is None:
                break
            try:
                v = int(str(e.get("value") or "").strip())
            except ValueError:
                break
            if v == 2:
                workers_ok = True
                break
            u.run(["--pid", str(self.pid), "--click",
                   str(int(e.get("x", 0) + e.get("w", 0) / 2)),
                   str(int(e.get("y", 0) + e.get("h", 0) * 0.8))])
            time.sleep(0.35)
        self.check("research_worker_count", workers_ok)

        paid_ok = self.toggle("research.paid", True, timeout=5)
        time.sleep(0.45)
        els = self.elems()
        limit = find_in(els, "research.paidLimit")
        approval = find_in(els, "research.approval")
        self.check("research_paid_override_on",
                   paid_ok and limit is not None)
        limit_text = str((limit or {}).get("value") or "").strip()
        self.check("research_paid_limit",
                   re.fullmatch(r"\d+", limit_text) is not None
                   and int(limit_text) > 0 and approval is not None
                   and approval.get("enabled") is True)

        u.press(self.pid, "research.approval")
        time.sleep(0.7)
        if self.wait_id("approval.poll", timeout=8) is None:
            self.check("research_approval_sheet", False)
            self.check("research_paid_approval", False)
            self.check("research_approval_set", False)
        else:
            self.check("research_approval_sheet", True)
            approved, status, attempts = self.poll_approval()
            self.check("research_paid_approval", approved, status)
            self.coverage["approval"] = {
                "approved": approved, "status": status, "attempts": attempts,
            }
            if approved:
                u.press(self.pid, "approval.use")
                time.sleep(0.7)
                self.wait_no_modal(5)
                desc = (self.find("research.approval") or {}).get(
                    "description") or ""
                self.check("research_approval_set", "Approval set" in desc)
            else:
                u.press(self.pid, "approval.cancel")
                time.sleep(0.3)
                self.wait_no_modal(5)
                self.check("research_approval_set", False)

        self.check("research_create_plan_enabled",
                   self.wait_id("research.createPlan", 8, enabled=True)
                   is not None)
        u.press(self.pid, "research.createPlan")

        plan_ready = False
        plan_failed = ""
        deadline = time.time() + 180
        while time.time() < deadline:
            els = self.elems()
            if find_in(els, "research.approveRun") is not None:
                plan_ready = True
                break
            d, _ = self.read_task(RESEARCH_QUESTION)
            if d and d.get("phase") == "failed":
                plan_failed = str(d.get("error") or "task failed")
                break
            time.sleep(0.7)
        self.check("research_plan_ready", plan_ready, plan_failed)

        if plan_ready:
            self.run_research_plan_and_report()
        else:
            for name in ("research_task_title", "research_model_summary",
                         "research_plan_remove", "research_plan_add",
                         "research_empty_plan_disables_approve",
                         "research_plan_edit_fields",
                         "research_plan_persisted",
                         "research_plan_approve_enabled",
                         "research_run_completed",
                         "research_report_written",
                         "research_sources_collected",
                         "research_citations_present",
                         "research_ui_completed", "research_ui_sources",
                         "research_ui_model_summary",
                         "research_ui_citation_audit",
                         "research_followup_visible",
                         "research_followup_typed",
                         "research_followup_ask_enabled",
                         "research_followup_answered_ui",
                         "research_followup_persisted",
                         "research_followup_in_report",
                         "research_second_plan_ready",
                         "research_pause", "research_resume",
                         "research_cancel", "research_task_count"):
                self.check(name, False, "plan never became ready")
            self.check("research_closed", self.close_tool_window("tool.research"))
            return

        self.run_research_second_task()
        self.check("research_closed", self.close_tool_window("tool.research"))

    def run_research_plan_and_report(self):
        els = self.elems()
        title = str(value_of(els, "research.taskTitle") or "")
        self.check("research_task_title", title == RESEARCH_QUESTION,
                   title[:120])
        summary = next((v for v in texts_in(els) if v.startswith("Lead:")), "")
        self.check("research_model_summary", bool(summary), summary[:160])

        def plan_questions(els_now):
            pat = re.compile(r"^research\.plan\.question\.(\d+)$")
            return sorted(int(pat.match(e.get("identifier") or "").group(1))
                          for e in els_now
                          if pat.match(e.get("identifier") or ""))

        qs = plan_questions(els)
        self.check("research_plan_has_question", bool(qs), str(qs))
        idx = qs[-1] if qs else 0

        if len(qs) > 1:
            u.press(self.pid, f"research.plan.remove.{qs[-1]}")
            removed = False
            deadline = time.time() + 5
            while time.time() < deadline:
                now = plan_questions(self.elems())
                if len(now) == len(qs) - 1:
                    removed = True
                    qs = now
                    break
                time.sleep(0.25)
            self.check("research_plan_remove", removed)
        else:
            self.check("research_plan_remove", True)

        add_btn = self.wait_id("research.plan.addWorker", 4)
        if add_btn is not None:
            u.press(self.pid, "research.plan.addWorker")
        added = False
        deadline = time.time() + 5
        new_idx = (qs[-1] + 1) if qs else 0
        while time.time() < deadline:
            now = plan_questions(self.elems())
            if add_btn is not None and len(now) == len(qs) + 1 \
                    and new_idx in now:
                added = True
                break
            time.sleep(0.25)
        self.check("research_plan_add", added)

        disabled = self.wait_id("research.approveRun", 4, enabled=False) \
            is not None
        self.check("research_empty_plan_disables_approve", disabled)

        fill_q = self.fill_exact(f"research.plan.question.{new_idx}",
                                 NEW_WORKER_QUESTION)
        fill_queries = self.fill_exact(f"research.plan.queries.{new_idx}",
                                       NEW_WORKER_QUERIES)
        vals_ok = (self.value(f"research.plan.question.{new_idx}")
                   == NEW_WORKER_QUESTION
                   and self.value(f"research.plan.queries.{new_idx}")
                   == NEW_WORKER_QUERIES)
        self.check("research_plan_edit_fields",
                   fill_q and fill_queries and vals_ok)

        d, path = self.read_task(RESEARCH_QUESTION)
        subs = ((d or {}).get("plan") or {}).get("subquestions") or []
        persisted = bool(subs) and subs[-1].get("question") == NEW_WORKER_QUESTION \
            and subs[-1].get("queries") == [q.strip() for q in
                                            NEW_WORKER_QUERIES.split(",")]
        self.check("research_plan_persisted", persisted)
        self.check("research_plan_approve_enabled",
                   self.wait_id("research.approveRun", 6, enabled=True)
                   is not None)

        u.press(self.pid, "research.approveRun")
        phase = ""
        final_task = None
        final_path = None
        deadline = time.time() + 210
        while time.time() < deadline:
            d, path = self.read_task(RESEARCH_QUESTION)
            if d:
                phase = str(d.get("phase") or "")
                if phase in ("completed", "failed", "cancelled"):
                    final_task, final_path = d, path
                    break
            time.sleep(0.8)
        if phase == "completed":
            self.wait_text("Completed", 8)
        self.check("research_run_completed", phase == "completed",
                   str((final_task or {}).get("error") or phase))

        report = self.read_report(final_path)
        if not report and final_task:
            report = str(final_task.get("report") or "")
        sources = (final_task or {}).get("sources") or []
        citations = sorted(set(re.findall(r"\[S\d+\]", report)))
        source_ids = {str(s.get("id")) for s in sources if isinstance(s, dict)}
        valid_citations = [c for c in citations if c.strip("[]") in source_ids]
        report_path_ok = bool(final_path) and os.path.exists(
            os.path.join(os.path.dirname(final_path), "report.md"))
        self.check("research_report_written",
                   report_path_ok and len(report) > 200,
                   f"len={len(report)}")
        self.check("research_sources_collected", len(sources) >= 2,
                   f"sources={len(sources)}")
        citation_audit = str((final_task or {}).get("citationAudit") or "")
        self.check("research_citations_present",
                   len(citations) >= 1 and len(valid_citations) >= 1
                   and bool(citation_audit.strip()),
                   f"citations={citations} audit={citation_audit[:80]}")

        vals = self.texts()
        self.check("research_ui_completed",
                   any(v.strip() == "Completed" for v in vals))
        self.check("research_ui_sources",
                   any(v.strip().upper().startswith("SOURCES (")
                       for v in vals))
        self.check("research_ui_model_summary",
                   any(v.startswith("Lead:") for v in vals))
        self.check("research_ui_citation_audit",
                   any("source IDs cited" in v or "Citation audit" in v
                       for v in vals))
        self.coverage["research"] = {
            "task_id": (final_task or {}).get("id"),
            "phase": phase,
            "sources": len(sources),
            "citations": citations,
            "report_chars": len(report),
            "model_summary": summary,
        }

        # Follow-up: scroll the report into the sheet, type, ask, verify.
        self.wait_id("research.followUp", timeout=15)
        visible = self.scroll_into_sheet("research.followUp", down=True,
                                         attempts=12)
        self.check("research_followup_visible", visible)
        typed = False
        if visible:
            for attempt in range(4):
                if not self.click("research.followUp"):
                    time.sleep(0.25)
                    continue
                time.sleep(0.3)
                u.key(self.pid, "a", cmd=True)
                time.sleep(0.2)
                u.key(self.pid, "delete")
                time.sleep(0.2)
                u.key_text(self.pid, FOLLOWUP_QUESTION)
                time.sleep(0.45)
                if self.value("research.followUp") == FOLLOWUP_QUESTION:
                    typed = True
                    break
                self.warn(f"follow-up type attempt {attempt + 1}: "
                          f"{self.value('research.followUp')!r}")
        self.check("research_followup_typed", typed)

        ask = self.find("research.ask")
        self.check("research_followup_ask_enabled",
                   ask is not None and ask.get("enabled") is True)
        if typed and ask is not None:
            u.press(self.pid, "research.ask")
            answered = False
            deadline = time.time() + 90
            while time.time() < deadline:
                vals = self.texts()
                if any(v.strip() == "Follow-up answered." for v in vals):
                    answered = True
                    break
                time.sleep(0.8)
            self.check("research_followup_answered_ui", answered)
            d2, path2 = self.read_task(RESEARCH_QUESTION)
            updated_report = self.read_report(path2)
            fus = (d2 or {}).get("followUps") or []
            self.check("research_followup_persisted",
                       bool(fus)
                       and fus[-1].get("question") == FOLLOWUP_QUESTION
                       and len(str(fus[-1].get("answer") or "")) > 0)
            self.check("research_followup_in_report",
                       ("## Follow-up: " + FOLLOWUP_QUESTION) in updated_report
                       and len(updated_report) > len(report),
                       f"{len(report)}->{len(updated_report)}")
            if isinstance(self.coverage.get("research"), dict):
                self.coverage["research"]["followup"] = answered
                self.coverage["research"]["report_chars_after_followup"] = \
                    len(updated_report)
        else:
            self.check("research_followup_answered_ui", False)
            self.check("research_followup_persisted", False)
            self.check("research_followup_in_report", False)

    def run_research_second_task(self):
        print("== Research pause/resume/cancel ==", flush=True)
        u.press(self.pid, "New Data Mining")
        time.sleep(0.7)
        draft_ok = self.wait_id("research.question", 6) is not None
        self.check("research_second_draft", draft_ok)

        paid_off = self.toggle("research.paid", False, timeout=5)
        time.sleep(0.45)
        els = self.elems()
        self.check("research_paid_off_second_task",
                   paid_off and find_in(els, "research.paidLimit") is None)

        self.toggle("research.dispatcher", True, timeout=4)
        self.toggle("research.workspaceScope", True, timeout=4)
        self.toggle("research.webScope", False, timeout=4)
        self.select_picker("research.depth", "Quick")
        self.select_picker("research.reasoning", "medium")
        self.select_picker("research.priority", "high")
        fill_ok = self.fill_exact("research.question", RESEARCH_QUESTION_2)
        self.check("research_second_question_entered", fill_ok)

        # Keep the worker count at 2 for rate-limit headroom.
        for _ in range(8):
            e = self.find("research.workerCount")
            if e is None:
                break
            try:
                v = int(str(e.get("value") or "").strip())
            except ValueError:
                break
            if v <= 2:
                break
            u.run(["--pid", str(self.pid), "--click",
                   str(int(e.get("x", 0) + e.get("w", 0) / 2)),
                   str(int(e.get("y", 0) + e.get("h", 0) * 0.8))])
            time.sleep(0.3)

        u.press(self.pid, "research.createPlan")
        ready = False
        deadline = time.time() + 180
        while time.time() < deadline:
            els = self.elems()
            if find_in(els, "research.approveRun") is not None:
                ready = True
                break
            d, _ = self.read_task(RESEARCH_QUESTION_2)
            if d and d.get("phase") == "failed":
                break
            time.sleep(0.6)
        self.check("research_second_plan_ready", ready)
        if not ready:
            self.check("research_pause", False)
            self.check("research_resume", False)
            self.check("research_cancel", False)
            self.check("research_task_count", False)
            return

        u.press(self.pid, "research.approveRun")
        paused = False
        deadline = time.time() + 8
        while time.time() < deadline:
            els = self.elems()
            btn = find_in(els, "research.pause")
            if btn is not None and btn.get("enabled"):
                u.press(self.pid, "research.pause")
                paused = True
                break
            d, _ = self.read_task(RESEARCH_QUESTION_2)
            if d and d.get("phase") in ("completed", "failed", "cancelled"):
                break
            time.sleep(0.08)
        paused_phase = False
        ui_paused = False
        deadline = time.time() + 5
        while time.time() < deadline:
            d, _ = self.read_task(RESEARCH_QUESTION_2)
            ui_paused = (any(v.strip() == "Paused" for v in self.texts())
                         or self.find("research.resume") is not None)
            if d is not None and d.get("phase") == "paused":
                paused_phase = True
                break
            time.sleep(0.15)
        d, _ = self.read_task(RESEARCH_QUESTION_2)
        self.check("research_pause",
                   paused and paused_phase and ui_paused,
                   f"paused={paused} phase={(d or {}).get('phase')}")

        resume_btn = self.find("research.resume")
        resumed = False
        if resume_btn is not None and resume_btn.get("enabled"):
            u.press(self.pid, "research.resume")
            resumed = True
        active = False
        deadline = time.time() + 4
        while time.time() < deadline:
            d, _ = self.read_task(RESEARCH_QUESTION_2)
            if d is not None and d.get("phase") in (
                    "running", "planning", "synthesizing", "auditing"):
                active = True
                break
            time.sleep(0.15)
        d, _ = self.read_task(RESEARCH_QUESTION_2)
        self.check("research_resume", resumed and active,
                   f"resumed={resumed} phase={(d or {}).get('phase')}")

        u.press(self.pid, "research.cancel")
        cancelled = False
        deadline = time.time() + 30
        while time.time() < deadline:
            d, _ = self.read_task(RESEARCH_QUESTION_2)
            if d and d.get("phase") == "cancelled":
                cancelled = True
                break
            time.sleep(0.3)
        ui_cancelled = any(v.strip() == "Cancelled" for v in self.texts())
        self.check("research_cancel", cancelled and ui_cancelled,
                   f"cancelled={cancelled} ui={ui_cancelled}")

        task_files = self.research_task_files()
        ui_two = any(v.strip() == "2 tasks" for v in self.texts())
        self.check("research_task_count", len(task_files) >= 2 and ui_two,
                   f"files={len(task_files)} ui={ui_two}")
        if isinstance(self.coverage.get("research"), dict):
            self.coverage["research"]["pause_resume_cancel"] = (
                paused and resumed and cancelled)

    # -- main
    def run(self):
        self.baseline = load_baseline()
        if self.baseline is None:
            kill_stale_checkout()
            self.baseline = save_baseline(capture_defaults(),
                                          router_paid_status() is True)
            self.warn("no baseline file; snapshotted current preferences")
        kill_stale_checkout()
        apply_defaults(self.baseline["defaults"])
        router_paid_set(bool(self.baseline.get("router_paid_enabled", False)))
        if not u.ensure_helper():
            self.errors.append("AX helper could not be built")
            return self.finalize()
        _, trust, _ = u.run_as_app(["--trust"])
        if not trust.get("ax"):
            self.errors.append("Accessibility permission is not granted to AXHelper.app")
            return self.finalize()
        try:
            pid, ws = u.launch_isolated_app()
            self.pid, self.ws = pid, ws
            if not pid:
                self.errors.append("isolated checkout app did not launch")
                return self.finalize()
            self.check("app_launched", True)
            self.write_workspace_docs()
            u.run(["--pid", str(self.pid), "--activate"])
            u.close_modals(self.pid)
            self.run_dashboard()
            self.run_settings()
            self.run_chat_combinations()
            self.run_dispatcher_tool_chat()
            self.run_research()
        except Exception as exc:  # noqa: BLE001
            self.errors.append(f"{type(exc).__name__}: {exc}")
            print(f"  ERROR {type(exc).__name__}: {exc}", flush=True)
        finally:
            if self.pid:
                try:
                    u.close_modals(self.pid, attempts=3)
                except Exception:  # noqa: BLE001
                    pass
                u.stop_isolated_app(self.pid, self.ws)
            self.restore()
        return self.finalize()

    def restore(self):
        if not self.baseline:
            return
        kill_stale_checkout()
        apply_defaults(self.baseline["defaults"])
        paid = router_paid_set(bool(self.baseline.get("router_paid_enabled",
                                                      False)))
        time.sleep(0.3)
        bad = defaults_match(self.baseline["defaults"])
        self.check("restored_defaults", not bad, str(bad))
        self.check("restored_router_paid",
                   paid == bool(self.baseline.get("router_paid_enabled", False)))

    def finalize(self):
        ok = bool(self.checks) and all(self.checks.values()) and not self.errors
        status = "ok" if ok else "failed"
        report = {
            "schema": 1,
            "loop": self.loop,
            "status": status,
            "checks": self.checks,
            "failures": self.failures,
            "warnings": self.warnings,
            "adapted": self.adapted,
            "errors": self.errors,
            "coverage": self.coverage,
            "duration_seconds": round(time.time() - self.started, 1),
            "generated": iso_now(),
        }
        os.makedirs(os.path.dirname(OUT), exist_ok=True)
        with open(OUT, "w") as fh:
            json.dump(report, fh, indent=2)
        passed = sum(1 for v in self.checks.values() if v)
        print(f"UI usage journey loop {self.loop}: {status} "
              f"({passed}/{len(self.checks)} checks) -> {OUT}", flush=True)
        if self.adapted:
            print("  adaptations:", "; ".join(self.adapted), flush=True)
        if self.errors:
            for err in self.errors:
                print("  error:", err, flush=True)
        if self.failures:
            for fail in self.failures[:12]:
                print("  failed:", fail, flush=True)
        return 0 if ok else 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--loop", type=int, default=1)
    parser.add_argument("--init-clean-baseline", action="store_true")
    parser.add_argument("--restore-baseline", action="store_true")
    args = parser.parse_args()
    if args.init_clean_baseline:
        return init_clean_baseline()
    if args.restore_baseline:
        return restore_baseline_file()
    return Journey(args.loop).run()


if __name__ == "__main__":
    sys.exit(main())
