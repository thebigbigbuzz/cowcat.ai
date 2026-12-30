#!/usr/bin/env python3
"""Exhaustive per-element UI test suite for cowcat.ai.

This suite walks every user-facing surface in the checkout bundle, using the
same AX-driven controls a user touches, and asserts the observable effect of
each element: main panes, menus, composer, chat lifecycle, tool approvals,
all six Settings tabs, the Dispatcher dashboard, Models window, Data Mining
composer/plan editor, shortcuts, Mobile chat, Markdown viewer and keyboard
shortcuts.

Safety:
  * runs against the checkout bundle with a throwaway workspace
    (COWCAT_AI_WORKSPACE); the installed app and real workspace are untouched
  * snapshots the entire ai.cowcat.app defaults domain, router paid flag,
    daily-token-cap policy and clipboard before the run, and restores all four
    in a finally block
  * never reveals or clears real API keys
  * never starts/stops the user's LM Studio server, loads/unloads models,
    installs skills, runs memory backup/sync, or starts the mobile session

Exit 0 only when every check passes and every interactive identifier observed
was either exercised or explicitly allowlisted with a reason.
"""
import argparse
import glob
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import ui_automation_tests as u  # noqa: E402
import ui_usage_journey as journey  # noqa: E402

OUT = os.path.join(ROOT, "dist", "ui_exhaustive.json")
DEFAULTS_DOMAIN = "ai.cowcat.app"
ROUTER = os.path.join(ROOT, "Dispatcher", "router.py")
ROUTER_HOME = os.path.expanduser("~/.cowcat.ai/dispatcher")

# Stable test baseline. The user's full defaults domain is snapshotted first and
# restored after the run; these values only make the assertions deterministic.
TEST_BASELINE = dict(journey.CLEAN_DEFAULTS)

MODEL_SAMPLES = [
    ("LAN", "Gemma 4 E4b"),
    ("LAN", "Qwen 3.8 Flash"),
    ("LAN", "Qwen 4 35b"),
    ("Gemini", "Flash Lite"),
    ("Gemini", "4 Hydrogen"),
    ("Gemini", "Gemma 4 31b"),
    ("Gemini", "Gemma 4 26b"),
    ("HF", "Liquidai Lfm3 1.7b"),
    ("HF", "MiniMax M2.5"),
    ("OpenRouter", "Amazon Nova"),
    ("NVIDIA", "Nvidia Ising 31b"),
    ("Groq", "GPT Oss 20b"),
]

DISPATCHER_POLICIES = ["balanced", "fastest", "cheapest", "best_quality",
                       "private", "high_stakes"]

SHORTCUT_ROWS = [
    ("Cmd+N", "New chat"),
    ("Shift+Cmd+N", "New window"),
    ("Cmd+T", "New window tab"),
    ("Cmd+W", "Close window"),
    ("Cmd+`", "Cycle windows"),
    ("Ctrl+Cmd+F", "Enter full screen"),
    ("Shift+Cmd+M", "Open Markdown viewer"),
    ("Shift+Cmd+K", "Open Settings on the Skills tab"),
    ("Shift+Cmd+L", "Open Models: This Mac & LM Link"),
    ("Shift+Cmd+R", "Open Data Mining"),
    ("Shift+Cmd+D", "Open Dispatcher dashboard"),
    ("Option+Cmd+/", "Show keyboard shortcuts"),
    ("Cmd+Enter", "Send message"),
    ("Shift+Cmd+A", "Show or hide the activity panel"),
    ("Esc", "Close a sheet or deny an approval"),
]

APP_MENU_ITEMS = [
    "New Chat", "New Window", "New Tab", "Settings…", "Markdown Viewer...",
    "Skills...", "Models: This Mac & LM Link...", "Mobile Chat...",
    "Data Mining...", "Dispatcher Dashboard...", "Keyboard Shortcuts...",
]


# ---------------------------------------------------------------- defaults / router

def defaults_export():
    p = subprocess.run(["defaults", "export", DEFAULTS_DOMAIN, "-"],
                       capture_output=True)
    return p.stdout if p.returncode == 0 and p.stdout else None


def defaults_dict(data=None):
    data = defaults_export() if data is None else data
    if not data:
        return {}
    try:
        parsed = plistlib.loads(data)
        return parsed if isinstance(parsed, dict) else {}
    except Exception:  # noqa: BLE001
        return {}


def defaults_restore(data):
    # `defaults import` merges into the existing domain, leaving keys that
    # were absent from the snapshot (e.g. a font size the app wrote during the
    # run). Delete the domain first so the restore is exact.
    subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN], capture_output=True)
    if data is None:
        return True
    fd, path = tempfile.mkstemp(suffix=".plist")
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        p = subprocess.run(["defaults", "import", DEFAULTS_DOMAIN, path],
                           capture_output=True, text=True)
        return p.returncode == 0
    finally:
        try:
            os.remove(path)
        except OSError:
            pass


def defaults_set_bool(key, value):
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, "-bool",
                    "true" if value else "false"], capture_output=True)


def defaults_set_string(key, value):
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, "-string",
                    str(value)], capture_output=True)


def apply_test_baseline():
    for key in journey.MONITORED_KEYS:
        value = TEST_BASELINE[key]
        if isinstance(value, bool):
            defaults_set_bool(key, value)
        else:
            defaults_set_string(key, value)


def read_default(key):
    return defaults_dict().get(key)


def read_clipboard():
    p = subprocess.run(["pbpaste"], capture_output=True, text=True)
    return p.stdout if p.returncode == 0 else ""


def write_clipboard(text):
    subprocess.run(["pbcopy"], input=text or "", text=True, check=False)


def iso_now():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def router_daily_caps():
    """Read the app's daily-cap policy, never provider keys or usage secrets.

    The checkout script defaults to a repository-local home, while the bundled
    app uses ~/.cowcat.ai/dispatcher. Use the same explicit home as the rest of
    this harness so snapshots and UI assertions inspect the actual app policy.
    """
    data = journey.router_json("bounds", "--json", timeout=20)
    caps = data.get("daily_token_caps")
    return caps if isinstance(caps, dict) else None


def router_daily_cap_set(target, enabled):
    value = "on" if enabled else "off"
    rc, _, _ = journey.router(
        "bounds", "--daily-token-cap", f"{target}={value}", "--json",
        timeout=20)
    return rc == 0


# ---------------------------------------------------------------- suite

class Suite:
    def __init__(self, only=None):
        self.only = [p.strip() for p in (only or "").split(",") if p.strip()]
        self.pid = None
        self.ws = None
        self.started = time.time()
        self.checks = {}
        self.failures = []
        self.warnings = []
        self.errors = []
        self.tested = set()
        self.seen = {}          # identifier -> set(roles)
        self.baseline_defaults = None
        self.baseline_paid = None
        self.baseline_daily_caps = None
        self.baseline_clipboard = ""
        self.model_initial = None
        self.approval_model_used = None

    # -- logging
    def warn(self, message):
        self.warnings.append(str(message))
        print(f"  WARN {message}", flush=True)

    def mark(self, *idents):
        for ident in idents:
            if ident:
                self.tested.add(ident)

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

    # -- tree access
    def elems(self):
        try:
            els = u.tree(self.pid).get("elements", [])
        except Exception:  # noqa: BLE001
            return []
        for e in els:
            ident = e.get("identifier") or ""
            if ident:
                self.seen.setdefault(ident, set()).add(e.get("role") or "")
        return els

    def find(self, ident, els=None, role=None):
        els = self.elems() if els is None else els
        wanted = None
        if role is not None:
            wanted = (role,) if isinstance(role, str) else tuple(role)
        # Match the AX helper's contract: identifier, title or description.
        # Identifier matches take priority so a control with an id is never
        # shadowed by an unrelated label with the same text.
        pool = [e for e in els
                if wanted is None or e.get("role") in wanted]
        matches = [e for e in pool if e.get("identifier") == ident]
        if not matches:
            low = str(ident).strip().lower()
            matches = [e for e in pool
                       if (e.get("title") or "").strip().lower() == low
                       or (e.get("description") or "").strip().lower() == low]
        if not matches:
            return None
        # Prefer an enabled control when duplicate ids exist (e.g. SwiftUI
        # exposes a label and its popup under the same identifier).
        enabled = [e for e in matches if e.get("enabled") is not False]
        return (enabled or matches)[0]

    def find_role(self, ident, roles, els=None):
        return self.find(ident, els=els, role=roles)

    def value(self, ident, els=None, role=None):
        e = self.find(ident, els=els, role=role)
        if e is None:
            return None
        v = e.get("value")
        if v is None:
            v = e.get("title")
        return v

    def popup_value(self, ident, els=None):
        e = self.find_role(ident, ("AXPopUpButton", "AXMenuButton"), els=els)
        return None if e is None else e.get("value")

    def bool_value(self, ident, els=None):
        return str(self.value(ident, els=els) or "").strip() in ("1", "true", "On")

    def texts(self, els=None):
        return [str(e.get("value") or "") for e in
                (self.elems() if els is None else els)
                if e.get("role") == "AXStaticText"]

    def all_text(self, els=None):
        parts = []
        for e in (self.elems() if els is None else els):
            for key in ("value", "description", "title"):
                v = e.get(key)
                if v:
                    parts.append(str(v))
        return "\n".join(parts)

    def ids(self, els=None):
        return {e.get("identifier") for e in
                (self.elems() if els is None else els)
                if e.get("identifier")}

    def conversation(self):
        for e in self.elems():
            if (e.get("role") == "AXStaticText"
                    and (e.get("description") or "") == "Conversation"):
                return e.get("value") or ""
        return ""

    def activity_text(self):
        for e in self.elems():
            if (e.get("role") == "AXStaticText"
                    and (e.get("description") or "") in (
                        "Thinking & tools", "Dispatcher")):
                return e.get("value") or ""
        return ""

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

    def wait_id(self, ident, timeout=10, enabled=None, role=None):
        deadline = time.time() + timeout
        while time.time() < deadline:
            e = self.find(ident, role=role)
            if e is not None and (enabled is None
                                  or bool(e.get("enabled")) == enabled):
                return e
            time.sleep(0.25)
        return None

    def wait_text(self, needle, timeout=8, case=False):
        deadline = time.time() + timeout
        while time.time() < deadline:
            blob = self.all_text()
            hit = (needle in blob) if case else (needle.lower() in blob.lower())
            if hit:
                return True
            time.sleep(0.25)
        return False

    # -- interactions
    def press(self, name):
        r = u.press(self.pid, name)
        return r[0] == 0 and bool(r[1].get("ok"))

    def key(self, name, **flags):
        return u.key(self.pid, name, **flags)

    def click(self, ident):
        r = u.click_element(self.pid, ident)
        return r[0] == 0 and bool(r[1].get("ok"))

    def click_xy(self, x, y):
        r = u.run(["--pid", str(self.pid), "--click", str(int(x)), str(int(y))])
        return r[0] == 0 and bool(r[1].get("ok"))

    def activate(self):
        u.run(["--pid", str(self.pid), "--activate"])
        time.sleep(0.15)

    def close_modals(self, attempts=6):
        return u.close_modals(self.pid, attempts=attempts)

    def fill_exact(self, ident, text, role=None, secure=False):
        for attempt in range(4):
            e = self.find(ident, role=role)
            if e is None:
                return False
            if not self.click(ident):
                time.sleep(0.3)
                continue
            time.sleep(0.3)
            self.key("a", cmd=True)
            time.sleep(0.2)
            self.key("delete")
            time.sleep(0.2)
            if attempt < 2:
                u.key_text(self.pid, text)
            else:
                u.run(["--pid", str(self.pid), "--type", text], timeout=90)
            time.sleep(0.45)
            actual = self.value(ident, role=role)
            matched = actual == text
            if secure and actual is not None:
                # SecureField exposes one private-use bullet per character,
                # never the typed text. Check the observable mask length and
                # never include even a test draft's field value in the log.
                masked = str(actual)
                matched = (len(masked) == len(text)
                           and all(c in {"•", "*", "\uf79a"} for c in masked))
            if matched:
                return True
            detail = (f"masked length {len(str(actual))}" if secure
                      else repr(actual))
            self.warn(f"fill {ident} attempt {attempt + 1}: {detail}")
        return False

    def fill_by_description(self, desc, text):
        for attempt in range(3):
            r = u.click_element(self.pid, desc)
            if r[0] != 0 or not r[1].get("ok"):
                time.sleep(0.25)
                continue
            time.sleep(0.25)
            self.key("a", cmd=True)
            time.sleep(0.15)
            self.key("delete")
            time.sleep(0.15)
            u.key_text(self.pid, text)
            time.sleep(0.35)
            e = next((x for x in self.elems()
                      if x.get("description") == desc
                      and x.get("role") in ("AXTextField", "AXTextArea")), None)
            if e is not None and (e.get("value") or "") == text:
                return True
            self.warn(f"fill desc {desc} attempt {attempt + 1}: "
                      f"{(e or {}).get('value')!r}")
        return False

    def select_picker(self, ident, item, role="AXPopUpButton"):
        for attempt in range(3):
            r = u.run(["--pid", str(self.pid), "--select", ident, item])
            time.sleep(0.4)
            now = self.popup_value(ident)
            returned = (r[1].get("value") or "") if isinstance(r[1], dict) else ""
            ok = (r[0] == 0 and bool(r[1].get("ok"))
                  and str(now).strip().lower() == item.strip().lower())
            if not ok and str(returned).strip().lower() == item.strip().lower():
                ok = True
            if ok:
                return True
            self.warn(f"select {ident}={item} attempt {attempt + 1}: "
                      f"now={now!r} result={r[1]}")
            self.key("escape")
            time.sleep(0.25)
        return False

    def select_model(self, title):
        for attempt in range(4):
            if not self.open_menu("pane.model", attempts=1):
                self.warn(f"select model {title} attempt {attempt + 1}: "
                          "model menu did not open")
                continue
            # The menu can be visible a beat before its full item tree settles.
            r = (1, {"ok": False})
            for _ in range(3):
                r = u.press(self.pid, title)
                if r[0] == 0 and bool(r[1].get("ok")):
                    break
                time.sleep(0.2)
            time.sleep(0.7)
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

    def model_title(self):
        return str(self.value("pane.model") or "")

    def toggle(self, ident, want, timeout=6):
        e = self.find(ident)
        if e is None or e.get("enabled") is False:
            return False
        if self.bool_value(ident) == bool(want):
            return True
        self.press(ident)
        return self.wait_for(
            lambda: self.bool_value(ident) == bool(want), timeout=timeout)

    def wait_daily_cap(self, target, want, timeout=8):
        """Wait for the router, not just the optimistic SwiftUI toggle."""
        def matches():
            caps = router_daily_caps()
            if not caps:
                return False
            actual = (caps.get("all") if target == "all"
                      else (caps.get("values") or {}).get(target, True))
            return actual == bool(want)
        return self.wait_for(matches, timeout=timeout)

    def daily_cap_diagnostic(self, ident, target, toggle_ok, router_ok):
        """Capture both sides of a failed asynchronous cap transition."""
        caps = router_daily_caps() or {}
        stored = (caps.get("all") if target == "all"
                  else (caps.get("values") or {}).get(target, True))
        element = self.find(ident) or {}
        notes = [text for text in self.texts()
                 if "daily token cap" in text.lower()
                 and ("could not" in text.lower()
                      or "unavailable" in text.lower())]
        return (f"toggle={toggle_ok} router_wait={router_ok} "
                f"ui={self.bool_value(ident)} enabled={element.get('enabled')} "
                f"stored={stored} notes={notes}")

    def select_menu_value(self, menu_ident, item, expect):
        for attempt in range(4):
            if not self.open_menu(menu_ident, attempts=1):
                self.warn(f"menu {menu_ident}={item!r} attempt {attempt + 1}: "
                          "menu did not open")
                continue
            r = u.press(self.pid, item)
            time.sleep(0.45)
            now = self.value(menu_ident)
            self.dismiss_menu()
            if r[0] == 0 and bool(r[1].get("ok")) and now == expect:
                return True
            self.warn(f"menu {menu_ident}={item!r} attempt {attempt + 1}: "
                      f"value now {now!r}")
            time.sleep(0.2)
        return False

    def select_execution(self, item):
        want = "1" if "dispatch" in item.lower() else "0"
        for attempt in range(4):
            if not self.open_menu("pane.reasoning", attempts=1):
                self.warn(f"execution {item!r} attempt {attempt + 1}: "
                          "reasoning menu did not open")
                continue
            r = u.press(self.pid, item)
            time.sleep(0.45)
            now = str(read_default("CowcatAIDispatcherControlsRouting"))
            if now in ("1", "True"): now = "1"
            if now in ("0", "False"): now = "0"
            self.dismiss_menu()
            if r[0] == 0 and bool(r[1].get("ok")) and now == want:
                return True
            self.warn(f"execution {item!r} attempt {attempt + 1}: routing={now}")
            time.sleep(0.2)
        return False

    def menu_items(self, visible=False):
        items = [e for e in self.elems() if e.get("role") == "AXMenuItem"]
        if visible:
            items = [e for e in items
                     if (e.get("w") or 0) > 0 and (e.get("h") or 0) > 0]
        return items

    def menu_titles(self, visible=False):
        return [(e.get("title") or "").strip()
                for e in self.menu_items(visible=visible)
                if (e.get("title") or "").strip()]

    def menu_is_open(self):
        # Closed menus still expose macOS menu-bar items, all with w=0/h=0.
        # A SwiftUI Menu is only actually open when at least one item has a
        # non-zero frame.
        return bool(self.menu_titles(visible=True))

    def dismiss_menu(self, attempts=3):
        for _ in range(attempts):
            if not self.menu_is_open():
                return True
            self.key("escape")
            time.sleep(0.18)
        return not self.menu_is_open()

    def open_menu(self, ident, attempts=4, timeout=3.0):
        for attempt in range(attempts):
            self.activate()
            self.dismiss_menu()
            r = u.press(self.pid, ident)
            pressed = r[0] == 0 and bool(r[1].get("ok"))
            deadline = time.time() + timeout
            # SwiftUI Menu can return AXPress success without actually opening
            # while the window is still finishing a resize/focus transition.
            # Give AXPress a moment, then fall back to a real click, which is
            # what a user does and is accepted even in that state.
            click_at = time.time() + min(1.2, timeout / 2.0)
            clicked = False
            while time.time() < deadline:
                if self.menu_is_open():
                    # Let the popup finish populating nested submenu items.
                    time.sleep(0.15)
                    return True
                if not clicked and time.time() >= click_at:
                    clicked = True
                    self.activate()
                    r = u.click_element(self.pid, ident)
                time.sleep(0.08)
            self.warn(f"open menu {ident} attempt {attempt + 1}: "
                      f"pressed={pressed} clicked={clicked}")
            self.dismiss_menu()
            time.sleep(0.2)
        return False

    def choose_menu_item(self, ident, item, timeout=2.0):
        """Open a menu, press one item, and wait for the menu to close."""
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

    def open_menu_items(self, ident, expected=()):
        last = []
        for attempt in range(4):
            if not self.open_menu(ident, attempts=1):
                continue
            titles = self.menu_titles()
            last = titles
            self.dismiss_menu()
            missing = [item for item in expected if item not in titles]
            if not missing:
                return titles
            self.warn(f"menu {ident} missing {missing} attempt {attempt + 1}")
            time.sleep(0.2)
        return last

    def sheet_bounds(self, els=None):
        els = self.elems() if els is None else els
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

    @staticmethod
    def in_bounds(e, b, pad=8):
        if not b or e is None or e.get("w", 0) <= 0 or e.get("h", 0) <= 0:
            return False
        cx = e.get("x", 0) + e.get("w", 0) / 2.0
        cy = e.get("y", 0) + e.get("h", 0) / 2.0
        return (b[0] + pad <= cx <= b[0] + b[2] - pad
                and b[1] + pad <= cy <= b[1] + b[3] - pad)

    def scroll_into_view(self, matcher, down=True, attempts=14):
        last = None
        for _ in range(attempts):
            els = self.elems()
            e = matcher(els)
            if e is not None:
                last = e
                if self.in_bounds(e, self.sheet_bounds(els)):
                    return e
            u.run(["--pid", str(self.pid), "--scroll", "0",
                   "-700" if down else "700"])
            time.sleep(0.45)
        els = self.elems()
        e = matcher(els)
        return e if e is not None else last

    def click_row_action(self, row_text, action, down=True):
        for _ in range(14):
            els = self.elems()
            b = self.sheet_bounds(els)
            inside = [e for e in els
                      if e.get("role") in ("AXStaticText", "AXHeading")
                      and self.in_bounds(e, b, pad=0)]
            # Prefer an exact row label inside the focused window; toolbar
            # context and other labels that merely mention the text must not
            # match.
            row = next((e for e in inside
                        if str(e.get("value") or "") == row_text), None)
            if row is None:
                row = next((e for e in inside
                            if row_text in str(e.get("value") or "")
                            and len(str(e.get("value") or "")) < 160), None)
            if row is not None:
                ry = row.get("y", 0) + row.get("h", 0) / 2.0
                cands = [e for e in els
                         if e.get("role") == "AXButton"
                         and action in ((e.get("description") or ""),
                                        (e.get("title") or ""),
                                        (e.get("value") or ""))
                         and abs((e.get("y", 0) + e.get("h", 0) / 2.0) - ry) < 26]
                if cands:
                    cands.sort(key=lambda e: abs(
                        (e.get("y", 0) + e.get("h", 0) / 2.0) - ry))
                    c = cands[0]
                    if self.in_bounds(c, b):
                        x = c.get("x", 0) + c.get("w", 0) / 2.0
                        y = c.get("y", 0) + c.get("h", 0) / 2.0
                        ok = self.click_xy(x, y)
                        time.sleep(0.35)
                        return ok
            u.run(["--pid", str(self.pid), "--scroll", "0",
                   "-700" if down else "700"])
            time.sleep(0.45)
        return False

    def general_fields(self):
        # The General tab has seven placeholder-only fields in layout order:
        # remote name/url, ssh name/user/host/port/root.
        return [e for e in self.elems()
                if e.get("role") == "AXTextField"
                and e.get("identifier") in ("", None)]

    def press_role(self, role, label):
        r = u.run(["--pid", str(self.pid), "--press-role", role, label])
        return r[0] == 0 and bool(r[1].get("ok"))

    def click_static_text(self, text, within_sheet=True):
        els = self.elems()
        b = self.sheet_bounds(els) if within_sheet else None
        cands = [e for e in els
                 if e.get("role") in ("AXStaticText", "AXHeading")
                 and (e.get("value") or "") == text
                 and (not within_sheet or self.in_bounds(e, b, pad=2))]
        if not cands:
            return False
        e = cands[0]
        return self.click_xy(e.get("x", 0) + e.get("w", 0) / 2.0,
                             e.get("y", 0) + e.get("h", 0) / 2.0)

    def click_labeled_button(self, label, modal_only=True):
        els = self.elems()
        b = self.sheet_bounds(els) if modal_only else None
        cands = [e for e in els
                 if e.get("role") == "AXButton"
                 and e.get("enabled") is not False
                 and label in ((e.get("description") or ""),
                               (e.get("title") or ""),
                               (e.get("value") or ""))
                 and (not modal_only or self.in_bounds(e, b, pad=2))]
        if not cands:
            return False
        e = cands[0]
        return self.click_xy(e.get("x", 0) + e.get("w", 0) / 2.0,
                             e.get("y", 0) + e.get("h", 0) / 2.0)

    def fill_unnamed(self, index, text):
        for attempt in range(3):
            fields = self.general_fields()
            if index >= len(fields):
                return False
            e = fields[index]
            x = e.get("x", 0) + e.get("w", 0) / 2.0
            y = e.get("y", 0) + e.get("h", 0) / 2.0
            self.click_xy(x, y)
            time.sleep(0.25)
            self.key("a", cmd=True)
            time.sleep(0.15)
            self.key("delete")
            time.sleep(0.15)
            u.key_text(self.pid, text)
            time.sleep(0.35)
            fields = self.general_fields()
            if index < len(fields) and fields[index].get("value") == text:
                return True
            self.warn(f"fill General field {index} attempt {attempt + 1}: "
                      f"{(fields[index].get('value') if index < len(fields) else None)!r}")
        return False

    def popup_items_by_click(self, ident):
        e = self.find_role(ident, ("AXPopUpButton", "AXMenuButton"))
        if e is None:
            return []
        x = e.get("x", 0) + e.get("w", 0) / 2.0
        y = e.get("y", 0) + e.get("h", 0) / 2.0
        self.click_xy(x, y)
        time.sleep(0.55)
        titles = []
        for item in self.menu_items():
            t = (item.get("title") or "").strip()
            if t and t not in titles:
                titles.append(t)
        self.key("escape")
        time.sleep(0.25)
        return titles

    # -- windows / navigation
    def open_settings(self, tab=None):
        self.activate()
        if not u.open_settings_window(self.pid, timeout=8):
            self.warn("Settings window did not open")
            return False
        if tab and not u.select_settings_tab(self.pid, tab, timeout=6):
            self.warn(f"Settings tab {tab!r} did not select")
        self.wait_id("settings.cancel", 6)
        return True

    def close_settings(self):
        ok = u.close_settings_window(self.pid, timeout=8)
        self.close_modals(2)
        return ok

    def wait_settings_closed(self, timeout=6):
        return u.wait_for_window(self.pid, u.SETTINGS_WINDOW_ID,
                                 present=False, timeout=timeout)

    def open_tool(self, control, win_id, timeout=10):
        self.press(control)
        return u.wait_for_window(self.pid, win_id, present=True,
                                 timeout=timeout)

    def close_tool(self, win_id, timeout=6):
        return u.close_tool_window(self.pid, win_id, timeout=timeout)

    def new_chat(self):
        for attempt in range(4):
            self.activate()
            time.sleep(0.25 if attempt == 0 else 0.55)
            self.key("n", cmd=True)
            time.sleep(0.8)
            ctx = str(self.value("toolbar.context") or "")
            if "new chat" in ctx.lower():
                return True
            self.close_modals(2)
        self.choose_menu_item("pane.session", "New chat")
        time.sleep(0.9)
        return "new chat" in str(self.value("toolbar.context") or "").lower()

    def local_session_entries(self):
        path = os.path.join(self.ws, ".cowcat.ai", "workspaces", "local",
                            "index.json")
        try:
            data = json.load(open(path))
            return data if isinstance(data, list) else []
        except Exception:  # noqa: BLE001
            return []

    # -- chat
    def send_message(self, text):
        for attempt in range(4):
            # A previous turn can still be finishing when this is called (for
            # example right after a tool approval); wait for the composer to
            # actually accept input instead of counting a disabled Send button
            # as a failed attempt.
            self.wait_idle(timeout=45)
            if not self.click("composer"):
                time.sleep(0.25)
                continue
            time.sleep(0.25)
            self.key("a", cmd=True)
            time.sleep(0.15)
            self.key("delete")
            time.sleep(0.15)
            u.key_text(self.pid, text)
            ready = self.wait_for(
                lambda: self.value("composer") == text
                and (self.find("send") or {}).get("enabled") is True,
                timeout=15)
            if ready:
                r = u.press(self.pid, "send")
                if r[0] == 0 and bool(r[1].get("ok")):
                    return True
            self.warn(f"send attempt {attempt + 1}: "
                      f"{self.value('composer')!r} "
                      f"send={(self.find('send') or {}).get('enabled')} "
                      f"stop={self.find('pane.stop') is not None}")
            time.sleep(0.3)
        return False

    def wait_reply(self, prompt, token, timeout=90):
        deadline = time.time() + timeout
        last = ""
        while time.time() < deadline:
            conv = self.conversation()
            if conv:
                last = conv
            pos = last.rfind(prompt)
            after = last[pos + len(prompt):] if pos >= 0 else ""
            streaming = self.find("pane.stop") is not None
            if pos >= 0 and token.lower() in after.lower() and not streaming:
                return True, after[-300:]
            time.sleep(0.35)
        return False, last[-300:]

    def wait_idle(self, timeout=45):
        # Require the Stop control to stay gone for a beat: a single AX
        # snapshot taken during a UI transition can transiently miss it.
        deadline = time.time() + timeout
        gone_since = None
        while time.time() < deadline:
            if self.find("pane.stop") is None:
                if gone_since is None:
                    gone_since = time.time()
                elif time.time() - gone_since >= 0.8:
                    return True
            else:
                gone_since = None
            time.sleep(0.2)
        return self.find("pane.stop") is None

    # -- research helpers
    def research_tasks(self):
        return glob.glob(os.path.join(self.ws, ".cowcat.ai", "research", "*",
                                      "task.json"))

    def read_task(self, question):
        files = sorted(self.research_tasks(), key=os.path.getmtime,
                       reverse=True)
        for path in files:
            try:
                data = json.load(open(path))
            except Exception:  # noqa: BLE001
                continue
            if question is None or data.get("question") == question:
                return data, path
        return None, None

    # ================================================================ phases

    def phase_main(self):
        print("== Main window ==", flush=True)
        self.wait_for(lambda: self.find("composer") is not None
                      and self.find("toolbar.research") is not None, timeout=15)
        # The status strip loads provider status asynchronously.
        self.wait_for(lambda: any(i and i.startswith("connector.")
                                  for i in self.ids()), timeout=12)
        t = self.elems()
        found = self.ids(t)
        self.check("app_window", any(e.get("role") == "AXWindow" for e in t))
        ctx = str(self.value("toolbar.context", els=t) or "")
        self.check("seeded_session_loaded",
                   "This Mac" in ctx and "UI Probe Session" in ctx, ctx)

        core = [
            "toolbar.context", "toolbar.research", "toolbar.dispatcher",
            "toolbar.models", "pane.machine", "pane.session", "pane.model",
            "pane.reasoning", "pane.tools", "composer", "send",
            "pane.regenerate", "status.sensitive", "status.cloudContext",
            "status.context", "banner.conversation", "banner.dispatcher",
            "banner.activity", "hint.dispatcher", "hint.activity",
        ]
        for ident in core:
            self.check(f"main_has_{ident}", ident in found)
        for ident in ("toolbar.context", "toolbar.research", "toolbar.dispatcher",
                      "toolbar.models", "pane.machine", "pane.session",
                      "pane.model", "pane.reasoning", "pane.tools", "composer",
                      "send", "pane.regenerate", "status.sensitive",
                      "status.cloudContext"):
            self.mark(ident)
        self.check("resize_handle_present",
                   any((e.get("description") or "") == "Resize activity panel"
                       for e in t))
        self.check("send_disabled_empty",
                   (self.find("send", els=t) or {}).get("enabled") is False)
        self.check("sensitive_initially_off",
                   not self.bool_value("status.sensitive", els=t))
        ctx_meter = self.find("status.context", els=t)
        self.check("status_context_present",
                   ctx_meter is not None
                   and (ctx_meter.get("description") or "") == "Conversation history")
        connectors = [i for i in found if i and i.startswith("connector.")]
        self.check("connector_chips_present", len(connectors) >= 2,
                   str(connectors))

        win = next((e for e in t if e.get("role") == "AXWindow"), None)
        orig_w, orig_h = (win or {}).get("w"), (win or {}).get("h")
        r = u.resize(self.pid, 760, 520)
        time.sleep(0.5)
        t_small = self.elems()
        small = next((e for e in t_small if e.get("role") == "AXWindow"), None)
        small_ok = (r[0] == 0 and bool(r[1].get("ok")) and small is not None
                    and small.get("w", 0) >= 759 and small.get("h", 0) >= 519
                    and all(i in self.ids(t_small)
                            for i in ("composer", "send", "pane.model",
                                      "pane.reasoning", "pane.tools")))
        self.check("compact_layout_keeps_controls", small_ok,
                   str((small or {}).get("w")) + "x" + str((small or {}).get("h")))
        if orig_w and orig_h:
            u.resize(self.pid, orig_w, orig_h)
            time.sleep(0.35)

    def phase_pane_menus(self):
        print("== Pane menus ==", flush=True)
        # Machine
        machine_items = ("This Mac", "Add workspace on This Mac…",
                         "Refresh devices", "Manage workspaces…")
        titles = self.open_menu_items("pane.machine", expected=machine_items)
        for item in machine_items:
            self.check(f"machine_menu_{item}", item in titles)
        refreshed = self.choose_menu_item("pane.machine", "Refresh devices")
        self.check("machine_refresh_devices", refreshed)
        opened = False
        for _ in range(3):
            self.choose_menu_item("pane.machine", "Manage workspaces…")
            if self.wait_id("settings.cancel", 5) is not None:
                opened = True
                break
        self.check("machine_manage_opens_settings", opened)
        self.close_settings()
        self.mark("pane.machine")

        # Session
        session_items = ("Open", "Delete…", "New chat", "Delete this chat…",
                         "Hide activity")
        titles = self.open_menu_items("pane.session", expected=session_items)
        for item in session_items:
            self.check(f"session_menu_{item}", item in titles)
        # Hide/show activity
        self.check("session_hide_activity",
                   self.choose_menu_item("pane.session", "Hide activity")
                   and self.wait_for(lambda: "banner.activity" not in self.ids(),
                                     timeout=4))
        titles = self.open_menu_items("pane.session",
                                      expected=("Show activity",))
        self.check("session_show_activity_item", "Show activity" in titles)
        self.check("session_show_activity",
                   self.choose_menu_item("pane.session", "Show activity")
                   and self.wait_for(lambda: "banner.activity" in self.ids(),
                                     timeout=4))

        # New chat starts a window-local blank draft: it is not written to the
        # session index until its first message, so no "New Chat" row piles up.
        before_blank = [e.get("id") for e in self.local_session_entries()]
        self.choose_menu_item("pane.session", "New chat")
        time.sleep(0.8)
        new_ctx = str(self.value("toolbar.context") or "")
        self.check("session_new_chat", "New Chat" in new_ctx, new_ctx)
        time.sleep(0.5)
        after_blank = [e.get("id") for e in self.local_session_entries()]
        self.check("session_blank_draft_not_persisted",
                   after_blank == before_blank,
                   f"{before_blank} -> {after_blank}")
        titles = self.open_menu_items("pane.session",
                                      expected=("Open", "New chat"))
        self.check("session_blank_draft_has_no_delete",
                   "Delete this chat…" not in titles, str(titles))
        self.mark("pane.session")

        # Model picker: groups and sample rows across every provider class.
        self.model_initial = self.model_title()
        model_groups = ("LAN", "Gemini", "HF", "OpenRouter", "NVIDIA", "Groq")
        model_expected = tuple(model_groups) + tuple(
            title for _, title in MODEL_SAMPLES)
        titles = self.open_menu_items("pane.model", expected=model_expected)
        for group in model_groups:
            self.check(f"model_menu_group_{group.lower()}", group in titles)
        for _, title in MODEL_SAMPLES:
            self.check(f"model_menu_item_{title.lower().replace(' ', '_')}",
                       title in titles)
        for group, title in MODEL_SAMPLES:
            ok = self.select_model(title)
            self.check(f"model_select_{group.lower()}_{title.lower().replace(' ', '_')}", ok)
        restore_title = self.model_initial or "Qwen 3 Coder 30b"
        self.check("model_restore_initial", self.select_model(restore_title),
                   restore_title)
        self.mark("pane.model")

        # Reasoning / execution menu
        orig_reasoning = str(self.value("pane.reasoning") or "")
        reasoning_map = {
            "High": "High: deepest, slowest",
            "Med": "Medium: balanced",
            "Low": "Low: a quick check",
            "Off": "Off: answer immediately",
            "Auto": "Auto: the model decides",
        }
        for expect, item in reasoning_map.items():
            self.check(f"reasoning_{expect.lower()}",
                       self.select_menu_value("pane.reasoning", item, expect))
        self.check("reasoning_menu_single",
                   self.select_execution("Single: primary executes all work"))
        self.check("reasoning_menu_dispatch",
                   self.select_execution("Dispatch: delegate subtasks via dispatcher"))
        orig_routing = bool(TEST_BASELINE["CowcatAIDispatcherControlsRouting"])
        self.check("execution_restore",
                   self.select_execution(
                       "Dispatch: delegate subtasks via dispatcher"
                       if orig_routing else "Single: primary executes all work"))
        orig_item = next((item for exp, item in reasoning_map.items()
                          if exp == orig_reasoning), reasoning_map["Med"])
        self.check("reasoning_restore",
                   self.select_menu_value("pane.reasoning", orig_item,
                                          orig_reasoning or "Med"))
        self.mark("pane.reasoning")

        # Tool menu
        tool_items = [
            ("Automatic", "Automatic: run tools without asking"),
            ("Ask every time", "Ask every time: approve each call"),
            ("Model check", "Model check: a model reviews each call"),
            ("Off", "Off: no tools offered to the model"),
        ]
        orig_tool = str(self.value("pane.tools") or "")
        for expect, item in tool_items:
            self.check(f"tool_policy_{expect.lower().replace(' ', '_')}",
                       self.select_menu_value("pane.tools", item, expect))
        orig_show = read_default("CowcatAIShowToolCalls")
        want_show = not bool(orig_show)
        toggled = self.choose_menu_item("pane.tools", "Show tool calls")
        time.sleep(0.4)
        now_show = read_default("CowcatAIShowToolCalls")
        self.check("tool_show_calls_toggle",
                   toggled and bool(now_show) == want_show,
                   f"orig={orig_show} now={now_show}")
        self.choose_menu_item("pane.tools", "Show tool calls")
        time.sleep(0.4)
        self.check("tool_show_calls_restore",
                   bool(read_default("CowcatAIShowToolCalls")) == bool(orig_show))
        self.check("tool_policy_restore",
                   self.select_menu_value(
                       "pane.tools",
                       next(item for exp, item in tool_items
                            if exp == (orig_tool or "Ask every time")),
                       orig_tool or "Ask every time"))
        self.mark("pane.tools")

        # Cloud context limit
        cloud_items = ("Auto", "8k", "16k", "32k", "64k", "128k")
        titles = self.open_menu_items("status.cloudContext", expected=cloud_items)
        for opt in cloud_items:
            self.check(f"cloud_context_item_{opt.lower()}", opt in titles)
        self.check("cloud_context_16k",
                   self.select_menu_value("status.cloudContext", "16k", "16k")
                   and int(read_default("CowcatAICloudContextLimit") or 0) == 16000)
        self.check("cloud_context_32k",
                   self.select_menu_value("status.cloudContext", "32k", "32k")
                   and int(read_default("CowcatAICloudContextLimit") or 0) == 32000)
        self.check("cloud_context_auto",
                   self.select_menu_value("status.cloudContext", "Auto", "Auto")
                   and not read_default("CowcatAICloudContextLimit"))
        self.mark("status.cloudContext")

        # Sensitive mode boundary
        self.check("sensitive_on", self.toggle("status.sensitive", True))
        self.check("sensitive_defaults_on",
                   bool(read_default("CowcatAISensitiveMode")))
        wan_ids = sorted(i for i in self.ids()
                         if i and i.startswith("connector.")
                         and i not in ("connector.local", "connector.lan"))
        target = "connector.gemini" if "connector.gemini" in wan_ids \
            else (wan_ids[0] if wan_ids else None)
        if target:
            self.check("sensitive_blocks_connector",
                       self.wait_for(lambda: ": blocked by sensitive mode" in str(
                           self.value(target) or "").lower(), timeout=12))
        else:
            self.check("sensitive_blocks_connector", True,
                       "no WAN connector configured")
            self.warn("no WAN connector status available; skipped block check")
        titles = self.open_menu_items("pane.model", expected=("LAN",))
        self.check("sensitive_hides_wan_models",
                   not any(g in titles for g in
                           ("Gemini", "HF", "OpenRouter", "NVIDIA", "Groq"))
                   and "LAN" in titles)
        self.check("sensitive_off", self.toggle("status.sensitive", False))
        self.check("sensitive_defaults_off",
                   not bool(read_default("CowcatAISensitiveMode")))
        if target:
            self.check("sensitive_connector_restored",
                       self.wait_for(lambda: ": available" in str(
                           self.value(target) or "").lower(), timeout=12))
        else:
            self.check("sensitive_connector_restored", True,
                       "no WAN connector configured")
        self.mark("status.sensitive")

    def phase_chat(self):
        print("== Composer and chat ==", flush=True)
        # Flash Lite has a large daily quota; the LAN llama-swap pool is small
        # and is already exercised by the model-menu assertions and journey.
        self.check("chat_model_selected", self.select_model("Flash Lite"))
        self.check("chat_tool_policy_ask",
                   self.select_menu_value("pane.tools",
                                          "Ask every time: approve each call",
                                          "Ask every time"))
        self.check("chat_new_session", self.new_chat())

        # Text entry + Send button.
        self.check("composer_types",
                   self.fill_exact("composer", "Reply with exactly PONG"))
        self.check("send_enabled_with_text",
                   (self.find("send") or {}).get("enabled") is True)
        self.press("send")
        ok, detail = self.wait_reply("Reply with exactly PONG", "PONG",
                                     timeout=90)
        self.check("chat_send_button_reply", ok, detail)
        self.check("send_disabled_after_send",
                   (self.find("send") or {}).get("enabled") is False)

        # Cmd+Return shortcut.
        self.check("composer_cmd_enter_typed",
                   self.fill_exact("composer", "Reply with exactly DING"))
        self.key("return", cmd=True)
        ok, detail = self.wait_reply("Reply with exactly DING", "DING",
                                     timeout=90)
        self.check("chat_cmd_enter_reply", ok, detail)

        # Regenerate.
        self.check("regenerate_button_present",
                   self.find("pane.regenerate") is not None)
        self.mark("pane.regenerate")
        r = u.press(self.pid, "pane.regenerate")
        time.sleep(0.15)
        saw_stop = self.wait_for(lambda: self.find("pane.stop") is not None,
                                 timeout=8)
        done = self.wait_idle(timeout=90)
        conv = self.conversation()
        pos = conv.rfind("Reply with exactly DING")
        after = conv[pos:] if pos >= 0 else conv
        self.check("chat_regenerate_restarts",
                   r[0] == 0 and bool(r[1].get("ok"))
                   and (saw_stop or "DING" in after))
        self.check("chat_regenerate_completes",
                   done and "DING" in after, after[-200:])

        # Stop a long generation.
        long_prompt = (
            "Write a detailed 500-word essay about the history of computing, "
            "with several paragraphs. Do not summarize."
        )
        self.fill_exact("composer", long_prompt)
        self.press("send")
        stop_seen = self.wait_for(lambda: self.find("pane.stop") is not None,
                                  timeout=12, interval=0.1)
        self.check("chat_stop_appears_while_streaming", stop_seen)
        if stop_seen:
            self.mark("pane.stop")
            r = u.press(self.pid, "pane.stop")
            time.sleep(0.4)
            gone = self.wait_for(lambda: self.find("pane.stop") is None,
                                 timeout=8)
            self.check("chat_stop_ends_generation",
                       r[0] == 0 and bool(r[1].get("ok")) and gone)
            self.check("chat_stop_restores_regenerate",
                       self.find("pane.regenerate") is not None)
        else:
            self.check("chat_stop_ends_generation", False,
                       "Stop button never appeared")
            self.check("chat_stop_restores_regenerate", False)
        self.wait_idle(timeout=10)

        # Delete confirmation/removal on the disposable persisted chat created
        # above (a blank New chat draft has nothing to delete until a message).
        before_entries = self.local_session_entries()
        deleted_id = next((e.get("id") for e in before_entries
                           if e.get("id") != "seed0001"), None)
        self.check("chat_disposable_session_exists", deleted_id is not None,
                   str([e.get("id") for e in before_entries]))
        self.check("chat_delete_menu_available",
                   self.choose_menu_item("pane.session", "Delete this chat…"))
        time.sleep(0.6)
        dialog = any(e.get("role") in ("AXSheet", "AXDialog")
                     for e in self.elems())
        self.check("session_delete_confirmation", dialog)
        self.press("Cancel")
        time.sleep(0.5)
        self.check("session_delete_cancel_keeps_chat",
                   not any(e.get("role") in ("AXSheet", "AXDialog")
                           for e in self.elems())
                   and any(e.get("id") == deleted_id
                           for e in self.local_session_entries()))
        self.choose_menu_item("pane.session", "Delete this chat…")
        time.sleep(0.6)
        clicked = self.press_role("AXButton", "Delete")
        time.sleep(0.6)
        deleted_ok = False
        if deleted_id:
            session_file = os.path.join(
                self.ws, ".cowcat.ai", "workspaces", "local", "sessions",
                deleted_id + ".json")
            deleted_ok = self.wait_for(
                lambda: all(e.get("id") != deleted_id
                            for e in self.local_session_entries())
                and not os.path.exists(session_file), timeout=6)
        after_entries = self.local_session_entries()
        seed_survives = any(e.get("id") == "seed0001" for e in after_entries)
        fresh_exists = any(e.get("id") != "seed0001" for e in after_entries)
        self.check("session_delete_removes_chat",
                   clicked and deleted_id is not None and deleted_ok
                   and seed_survives and not fresh_exists,
                   f"deleted={deleted_id} ok={deleted_ok} "
                   f"seed={seed_survives} fresh={fresh_exists} "
                   f"ctx={self.value('toolbar.context')!r}")

    def phase_settings_general(self):
        print("== Settings: General ==", flush=True)
        self.open_settings("General")
        settings_tree = u.tree(self.pid)
        for name in ("General", "Models", "Connectors", "Dispatcher",
                     "Tools", "Skills"):
            self.check(f"settings_tab_{name.lower()}",
                       u.settings_tab_button(settings_tree, name) is not None)

        # Font picker.
        orig_font = str(self.popup_value("Conversation font") or "")
        cand = next((f for f in ("Menlo", "Monaco", "Courier New", "SF Mono",
                                 "Atkinson Hyperlegible Mono")
                     if f != orig_font), None)
        if cand:
            ok = self.select_picker("Conversation font", cand)
            self.check("settings_font_changes",
                       ok and str(read_default("CowcatAIFontFamily")) == cand,
                       f"{orig_font}->{cand} default={read_default('CowcatAIFontFamily')}")
            self.check("settings_font_restore",
                       self.select_picker("Conversation font", orig_font),
                       orig_font)
        else:
            self.check("settings_font_changes", False, "no alternate font")
            self.check("settings_font_restore", False)

        # Per-pane size pickers.
        size_specs = [
            ("settings.size.conversation", "CowcatAILeftFontSize"),
            ("settings.size.dispatcher", "CowcatAIDispatcherFontSize"),
            ("settings.size.activity", "CowcatAIRightFontSize"),
        ]
        for ident, key in size_specs:
            self.mark(ident)
            orig = str(self.popup_value(ident) or "")
            target = "14 pt" if orig != "14 pt" else "12 pt"
            ok = self.select_picker(ident, target)
            raw_default = read_default(key)
            try:
                default_ok = float(raw_default) == float(target.split()[0])
            except (TypeError, ValueError):
                default_ok = False
            self.check(f"{ident}_changes", ok and default_ok,
                       f"{orig}->{target} default={raw_default}")
            self.check(f"{ident}_restore", self.select_picker(ident, orig), orig)

        # Transcript theme.
        orig_crt = str(read_default("CowcatAICRTStyle") or "soft")
        self.press("Full amber CRT")
        time.sleep(0.35)
        self.check("settings_crt_full_amber",
                   str(read_default("CowcatAICRTStyle")) == "fullAmber")
        self.press("Soft CRT")
        time.sleep(0.35)
        self.check("settings_crt_soft",
                   str(read_default("CowcatAICRTStyle")) == "soft")
        if orig_crt == "fullAmber":
            self.press("Full amber CRT")
            time.sleep(0.25)

        # Refresh devices.
        r = u.press(self.pid, "Refresh devices")
        time.sleep(0.7)
        self.check("settings_refresh_devices",
                   r[0] == 0 and bool(r[1].get("ok"))
                   and self.find("settings.cancel") is not None)

        # Scroll to the workspace forms.
        self.scroll_into_view(
            lambda els: next((e for e in els if e.get("role") == "AXTextField"
                              and e.get("identifier") in ("", None)), None),
            down=True)
        fields = self.general_fields()
        self.check("settings_workspace_fields_present", len(fields) >= 7,
                   f"fields={len(fields)}")

        # Invalid remote URL.
        ok_names = self.fill_unnamed(0, "ProbeRemote")
        ok_url = self.fill_unnamed(1, "not a valid url")
        self.press("Add remote")
        time.sleep(0.55)
        err = str(self.value("settings.workspaceError") or "")
        self.check("settings_remote_invalid_url",
                   ok_names and ok_url and "valid host" in err, err)

        # Valid remote add + remove.
        self.fill_unnamed(0, "ProbeRemote")
        self.fill_unnamed(1, "http://127.0.0.1:59999")
        r = u.press(self.pid, "Add remote")
        time.sleep(0.9)
        added = self.wait_for(
            lambda: any("ProbeRemote" in v for v in self.texts()), timeout=6)
        self.check("settings_remote_add",
                   r[0] == 0 and bool(r[1].get("ok")) and added)
        removed = self.click_row_action("ProbeRemote", "Remove", down=False)
        self.check("settings_remote_remove",
                   removed and self.wait_for(
                       lambda: not any("ProbeRemote" in v for v in self.texts()),
                       timeout=5))

        # Invalid SSH port and missing user/host.
        self.fill_unnamed(2, "ProbeSSH")
        self.fill_unnamed(3, "tester")
        self.fill_unnamed(4, "127.0.0.1")
        self.fill_unnamed(5, "99999")
        r = u.press(self.pid, "Add SSH")
        time.sleep(0.55)
        err = str(self.value("settings.workspaceError") or "")
        self.check("settings_ssh_invalid_port",
                   r[0] == 0 and bool(r[1].get("ok"))
                   and "port must be a number" in err, err)
        self.fill_unnamed(5, "22")
        self.fill_unnamed(3, "")
        self.fill_unnamed(4, "")
        u.press(self.pid, "Add SSH")
        time.sleep(0.55)
        err = str(self.value("settings.workspaceError") or "")
        self.check("settings_ssh_requires_user_host",
                   "user and host are required" in err, err)

        # Valid SSH add + remove.
        self.fill_unnamed(2, "ProbeSSH")
        self.fill_unnamed(3, "tester")
        self.fill_unnamed(4, "127.0.0.1")
        self.fill_unnamed(5, "2222")
        self.fill_unnamed(6, "~")
        r = u.press(self.pid, "Add SSH")
        time.sleep(1.0)
        added = self.wait_for(
            lambda: any("ProbeSSH" in v for v in self.texts()), timeout=6)
        self.check("settings_ssh_add",
                   r[0] == 0 and bool(r[1].get("ok")) and added)
        removed = self.click_row_action("ProbeSSH", "Remove", down=False)
        self.check("settings_ssh_remove",
                   removed and self.wait_for(
                       lambda: not any("ProbeSSH" in v for v in self.texts()),
                       timeout=5))

        # Choose… opens a folder picker; Escape cancels and leaves Settings up.
        self.scroll_into_view(
            lambda els: next((e for e in els if e.get("role") == "AXButton"
                              and (e.get("description") or "") == "Choose…"),
                             None), down=False)
        # A real click opens NSOpenPanel without blocking the AX call.
        clicked = self.click_labeled_button("Choose…", modal_only=True)
        time.sleep(0.8)
        self.key("escape")
        time.sleep(0.5)
        self.check("settings_choose_folder_cancels",
                   clicked and self.find("settings.cancel") is not None)
        self.close_settings()

    def phase_settings_models(self):
        print("== Settings: Models ==", flush=True)
        self.open_settings("Models")
        ids = self.ids()
        self.check("settings_server_url_present", "settings.serverURL" in ids)
        self.mark("settings.serverURL")
        orig_url = str(self.value("settings.serverURL") or "")
        self.check("settings_keys_controls_present",
                   "settings.keys.reveal" in ids
                   and "settings.keys.refresh" in ids)
        key_ids = [i for i in ids if i and i.startswith("settings.key.value.")]
        self.check("settings_key_rows_present", len(key_ids) >= 1,
                   f"rows={len(key_ids)}")
        masked = True
        for ident in key_ids:
            v = str(self.value(ident) or "")
            if not v or set(v) - {"•"}:
                masked = False
        self.check("settings_keys_masked_by_default", masked)

        # Refresh the key list (does not reveal values).
        r = u.press(self.pid, "settings.keys.refresh")
        time.sleep(1.0)
        self.check("settings_keys_refresh",
                   r[0] == 0 and bool(r[1].get("ok"))
                   and self.find("settings.cancel") is not None)
        self.mark("settings.keys.refresh")

        # Provider selection and draft typing are safe without Save or Clear:
        # changing providers must clear the unsent draft, and restoring the
        # original provider leaves every stored credential untouched.
        provider_id = "settings.key.provider"
        field_id = "settings.key.field"
        original_provider = str(self.popup_value(provider_id) or "")
        target_provider = ("DeepInfra" if original_provider != "DeepInfra"
                           else "Cerebras")
        provider_changed = self.select_picker(provider_id, target_provider)
        target_field = self.find(field_id)
        self.check("settings_key_provider_changes",
                   provider_changed and target_field is not None
                   and target_field.get("description") == f"Key for {target_provider}"
                   and not target_field.get("value"))
        probe_draft = "cowcat-ui-probe-not-a-real-key"
        draft_entered = self.fill_exact(field_id, probe_draft, secure=True)
        self.check("settings_key_draft_entry", draft_entered)
        provider_restored = (bool(original_provider)
                             and self.select_picker(provider_id, original_provider))
        draft_cleared = self.wait_for(
            lambda: not self.value(field_id), timeout=5)
        self.check("settings_key_provider_restored_clears_draft",
                   provider_restored and draft_cleared)
        if self.value(field_id):
            self.fill_exact(field_id, "", secure=True)
        self.mark(provider_id, field_id)

        # Full-scan toggle persists immediately.
        orig_scan = self.bool_value("settings.discovery.fullScanOnLaunch")
        self.check("settings_full_scan_toggle",
                   self.toggle("settings.discovery.fullScanOnLaunch", not orig_scan)
                   and bool(read_default("CowcatAIFullScanOnLaunch")) != orig_scan)
        self.check("settings_full_scan_restore",
                   self.toggle("settings.discovery.fullScanOnLaunch", orig_scan)
                   and bool(read_default("CowcatAIFullScanOnLaunch")) == orig_scan)
        self.mark("settings.discovery.fullScanOnLaunch")

        # Invalid base URL keeps the Settings window open and does not save
        # the rejected draft.
        ok = self.fill_exact("settings.serverURL", "not a url")
        r = u.press(self.pid, "settings.save")
        time.sleep(0.65)
        invalid_ids = self.ids()
        self.check("settings_invalid_url_error",
                   ok and r[0] == 0 and bool(r[1].get("ok"))
                   and "settings.serverError" in invalid_ids
                   and self.find("settings.cancel") is not None)
        self.press("settings.cancel")
        self.check("settings_cancel_closes", self.wait_settings_closed(6))
        self.open_settings("Models")
        reopened = str(self.value("settings.serverURL") or "")
        self.check("settings_invalid_url_not_saved", reopened == orig_url,
                   f"{orig_url!r} vs {reopened!r}")
        self.mark("settings.serverURL", "settings.save", "settings.cancel")

        # Discovery Scan button (cancels cleanly; no server mutation).
        self.press("Scan")
        time.sleep(0.6)
        self.check("settings_discovery_scan_runs",
                   self.wait_for(
                       lambda: self.find("settings.cancel") is not None
                       and any(x in self.all_text() for x in
                               ("Scanning", "No unconfigured servers",
                                "Probing This Mac")), timeout=10))
        self.close_settings()

    def phase_settings_dispatcher(self):
        print("== Settings: Dispatcher ==", flush=True)
        self.open_settings("Dispatcher")
        ids = self.ids()
        toggles = {
            "settings.dispatcher.wakeLocal": "CowcatAIWakeLocalModels",
            "settings.dispatcher.mobileMode": "CowcatAIMobileDispatcher",
            "settings.dispatcher.openNet": "CowcatAIOpenNetModelsEnabled",
            "settings.dispatcher.sensitiveMode": "CowcatAISensitiveMode",
        }
        for ident in toggles:
            self.check(f"settings_has_{ident.split('.')[-1]}", ident in ids)
            self.mark(ident)
        self.check("settings_always_allowed_header",
                   any("Always-allowed tools" in v for v in self.texts()))

        orig = {ident: self.bool_value(ident) for ident in toggles}
        flipped = {}
        for ident, key in toggles.items():
            target = not orig[ident]
            ok = self.toggle(ident, target)
            flipped[ident] = target
            self.check(f"settings_flip_{key}", ok)
        r = u.press(self.pid, "settings.save")
        closed = self.wait_settings_closed(8)
        self.check("settings_dispatcher_save",
                   r[0] == 0 and bool(r[1].get("ok")) and closed)
        time.sleep(0.5)
        persisted = all(
            bool(read_default(key)) == flipped[ident]
            for ident, key in toggles.items())
        self.check("settings_dispatcher_persists", persisted,
                   str({k: read_default(v) for k, v in toggles.items()}))

        self.open_settings("Dispatcher")
        time.sleep(0.4)
        ui_persisted = all(
            self.bool_value(ident) == flipped[ident] for ident in toggles)
        self.check("settings_dispatcher_ui_persisted", ui_persisted)
        # Restore reverse order: sensitive off first so openNet is enabled.
        restore_ok = {}
        for ident, _ in reversed(list(toggles.items())):
            restore_ok[ident] = self.toggle(ident, orig[ident])
        u.press(self.pid, "settings.save")
        self.check("settings_dispatcher_restore_save",
                   self.wait_settings_closed(8) and all(restore_ok.values()),
                   str(restore_ok))
        time.sleep(0.4)
        self.check("settings_dispatcher_defaults_restored",
                   all(bool(read_default(key)) == orig[ident]
                       for ident, key in toggles.items()))
        self.open_settings("Dispatcher")
        ui_restored = all(self.bool_value(ident) == orig[ident]
                          for ident in toggles)
        self.check("settings_dispatcher_ui_restored", ui_restored)

        # Timeout and automatic review persist independently of Save.
        timeout_id = "settings.dispatcher.lanTimeout"
        review_id = "settings.dispatcher.autoReview"
        self.mark(timeout_id, review_id)
        timeout_seconds = {
            "1 hour (default)": 3600,
            "2 hours": 7200,
            "4 hours": 14400,
            "8 hours": 28800,
            "24 hours (max)": 86400,
        }
        original_timeout = str(self.popup_value(timeout_id) or "")
        original_timeout_seconds = read_default("CowcatAILanTimeoutSeconds") or 3600
        target_timeout = "4 hours" if original_timeout != "4 hours" else "2 hours"
        timeout_changed = self.select_picker(timeout_id, target_timeout)
        timeout_persisted = self.wait_for(
            lambda: read_default("CowcatAILanTimeoutSeconds")
            == timeout_seconds[target_timeout], timeout=5)
        self.check("settings_lan_timeout_changes",
                   timeout_changed and timeout_persisted)
        timeout_restored = self.select_picker(timeout_id, original_timeout)
        timeout_default_restored = self.wait_for(
            lambda: read_default("CowcatAILanTimeoutSeconds")
            == original_timeout_seconds, timeout=5)
        self.check("settings_lan_timeout_restored",
                   timeout_restored and timeout_default_restored)

        original_review = self.bool_value(review_id)
        review_changed = self.toggle(review_id, not original_review)
        review_persisted = self.wait_for(
            lambda: bool(read_default("CowcatAIAutoReviewEnabled"))
            == (not original_review), timeout=5)
        self.check("settings_auto_review_changes",
                   review_changed and review_persisted)
        review_restored = self.toggle(review_id, original_review)
        review_default_restored = self.wait_for(
            lambda: bool(read_default("CowcatAIAutoReviewEnabled"))
            == original_review, timeout=5)
        self.check("settings_auto_review_restored",
                   review_restored and review_default_restored)

        self.exercise_daily_token_caps()
        self.close_settings()

    def exercise_daily_token_caps(self):
        """Exercise every hosted-class switch and restore the exact snapshot."""
        caps = router_daily_caps()
        self.check("settings_daily_caps_available", bool(caps))
        if not caps:
            return
        master_id = "settings.dispatcher.dailyCapAll"
        original_all = bool(caps.get("all", True))
        original_values = dict(caps.get("values") or {})
        classes = list(caps.get("classes") or sorted(original_values))
        self.mark(master_id)

        # Per-class controls are disabled while the master is off. Enable it
        # temporarily when necessary; the original master state is restored
        # below and again by the suite's finally block.
        master_enabled = True
        if not original_all:
            master_enabled = (self.toggle(master_id, True)
                              and self.wait_daily_cap("all", True))
            self.check("settings_daily_cap_master_enables", master_enabled)

        if master_enabled:
            for cls in classes:
                ident = f"settings.dispatcher.dailyCap.{cls}"
                self.mark(ident)
                original = bool(original_values.get(cls, True))
                changed_toggle = self.toggle(ident, not original)
                changed_router = (changed_toggle
                                  and self.wait_daily_cap(cls, not original))
                changed = changed_toggle and changed_router
                self.check(f"settings_daily_cap_{cls}_changes", changed,
                           "" if changed else self.daily_cap_diagnostic(
                               ident, cls, changed_toggle, changed_router))
                restored_toggle = self.toggle(ident, original)
                restored_router = (restored_toggle
                                   and self.wait_daily_cap(cls, original))
                restored = restored_toggle and restored_router
                self.check(f"settings_daily_cap_{cls}_restored", restored,
                           "" if restored else self.daily_cap_diagnostic(
                               ident, cls, restored_toggle, restored_router))

        master_disabled = (self.toggle(master_id, False)
                           and self.wait_daily_cap("all", False))
        class_controls_disabled = all(
            (self.find(f"settings.dispatcher.dailyCap.{cls}") or {}).get("enabled")
            is False for cls in classes)
        self.check("settings_daily_cap_master_disables",
                   master_disabled and class_controls_disabled)
        master_restored = master_disabled
        if original_all:
            master_restored = (self.toggle(master_id, True)
                               and self.wait_daily_cap("all", True))
        self.check("settings_daily_caps_restored",
                   master_restored and router_daily_caps() == caps)

    def phase_approval(self):
        print("== Tool approval card ==", flush=True)
        # Revoke run_shell through Settings > Dispatcher if it is currently
        # always allowed; the row's Revoke button must be clickable.
        allowed = read_default("CowcatAIAlwaysAllowedTools") or []
        if "run_shell" in allowed:
            self.open_settings("Dispatcher")
            self.scroll_into_view(
                lambda els: next((e for e in els if e.get("role") == "AXStaticText"
                                  and "run_shell" in str(e.get("value") or "")),
                                 None), down=True)
            revoked = self.click_row_action("run_shell", "Revoke")
            time.sleep(0.4)
            now_allowed = read_default("CowcatAIAlwaysAllowedTools") or []
            self.check("approval_revoke_run_shell_ui",
                       revoked and "run_shell" not in now_allowed,
                       str(now_allowed))
            self.close_settings()
        else:
            self.check("approval_revoke_run_shell_ui", True,
                       "run_shell was already revoked")

        # Sensitive off, openNet on, no modal, ask policy.
        if bool(read_default("CowcatAISensitiveMode")):
            self.toggle("status.sensitive", False)
            time.sleep(0.5)
        self.check("approval_tool_policy_ask",
                   self.select_menu_value("pane.tools",
                                          "Ask every time: approve each call",
                                          "Ask every time"))
        self.check("approval_new_chat", self.new_chat())

        prompts = [
            "Use the run_shell tool with command: echo APPROVAL_OK. Then reply APPROVED.",
            "Call the run_shell tool now with command echo APPROVAL_OK. After the tool returns, reply APPROVED.",
        ]
        models = ["Flash Lite", "4 Hydrogen", "Gemma 4 31b"]
        card_seen = False
        for model in models:
            if not self.select_model(model):
                continue
            for prompt in prompts:
                if not self.send_message(prompt):
                    continue
                deadline = time.time() + 60
                while time.time() < deadline:
                    els = self.elems()
                    ids = self.ids(els)
                    if "approval.approve" in ids:
                        self.approval_model_used = model
                        card_seen = True
                        break
                    conv = self.conversation()
                    pos = conv.rfind(prompt)
                    after = conv[pos + len(prompt):] if pos >= 0 else ""
                    if pos >= 0 and "total " in after and self.find("pane.stop") is None:
                        break
                    time.sleep(0.45)
                if card_seen:
                    break
                self.warn(f"approval card did not appear with {model}")
                time.sleep(0.5)
            if card_seen:
                break
        self.check("approval_card_appears", card_seen)
        if not card_seen:
            for name in ("approval_card_controls", "approval_deny",
                         "approval_approve_runs_tool", "approval_always_allows"):
                self.check(name, False, "card never appeared")
            self.wait_idle(20)
            return

        ids = self.ids()
        self.check("approval_card_controls",
                   "approval.sheet.tool" in ids and "approval.deny" in ids
                   and "approval.always" in ids and "approval.approve" in ids)
        self.mark("approval.sheet.tool", "approval.deny", "approval.always",
                  "approval.approve")

        # Deny: card closes, tool stays disallowed.
        r = u.press(self.pid, "approval.deny")
        time.sleep(0.45)
        denied = self.wait_for(
            lambda: self.find("approval.approve") is None, timeout=5)
        self.check("approval_deny",
                   r[0] == 0 and bool(r[1].get("ok")) and denied
                   and "run_shell" not in (read_default("CowcatAIAlwaysAllowedTools") or []))
        self.wait_idle(30)

        # Approve once: tool executes, still not always allowed.
        ok = False
        prompt = prompts[0]
        for attempt in range(2):
            if attempt > 0:
                self.new_chat()
            if not self.send_message(prompt):
                continue
            if self.wait_for(lambda: self.find("approval.approve") is not None,
                             timeout=60, interval=0.4):
                ok = True
                break
        self.check("approval_prompt_for_approve", ok)
        if ok:
            r = u.press(self.pid, "approval.approve")
            time.sleep(0.45)
            executed = self.wait_for(
                lambda: "APPROVAL_OK" in (self.conversation() + "\n"
                                          + self.activity_text()), timeout=30)
            self.wait_idle(30)
            self.check("approval_approve_runs_tool",
                       r[0] == 0 and bool(r[1].get("ok")) and executed)
            self.check("approval_approve_not_always",
                       "run_shell" not in (read_default("CowcatAIAlwaysAllowedTools") or []))
        else:
            self.check("approval_approve_runs_tool", False, "card not shown")
            self.check("approval_approve_not_always", False)

        # Always allow: writes run_shell into the always-allowed list.
        ok = False
        for attempt in range(2):
            if attempt > 0:
                self.new_chat()
            if not self.send_message(prompt):
                continue
            if self.wait_for(lambda: self.find("approval.always") is not None,
                             timeout=60, interval=0.4):
                ok = True
                break
        self.check("approval_prompt_for_always", ok)
        if ok:
            r = u.press(self.pid, "approval.always")
            time.sleep(0.55)
            allowed_now = self.wait_for(
                lambda: "run_shell" in (read_default("CowcatAIAlwaysAllowedTools") or []),
                timeout=5)
            self.check("approval_always_allows",
                       r[0] == 0 and bool(r[1].get("ok")) and allowed_now)
            self.wait_idle(30)
        else:
            self.check("approval_always_allows", False, "card not shown")
        # Restore run_shell to the pre-test allowlist if it was absent.
        orig_allowed = self.baseline_defaults_dict.get("CowcatAIAlwaysAllowedTools")
        if orig_allowed is not None:
            subprocess.run(["defaults", "write", DEFAULTS_DOMAIN,
                            "CowcatAIAlwaysAllowedTools", "-array",
                            *[str(x) for x in orig_allowed]],
                           capture_output=True)
        self.wait_idle(10)

    def phase_settings_tools_skills_memory_version(self):
        print("== Settings: Tools / Skills / Memory / Version ==", flush=True)
        # Tools
        self.open_settings("Tools")
        ids = self.ids()
        for ident in ("settings.tools.markdown", "settings.tools.shortcuts",
                      "settings.tools.remoteFiles",
                      "settings.tools.unlimitedRounds"):
            self.check(f"settings_has_{ident.split('.')[-1]}", ident in ids)
            self.mark(ident)
        remote = self.find("settings.tools.remoteFiles")
        self.check("settings_remote_files_disabled_without_ssh",
                   remote is not None and remote.get("enabled") is False)
        orig_rounds = self.bool_value("settings.tools.unlimitedRounds")
        rounds_ok = (self.toggle("settings.tools.unlimitedRounds", not orig_rounds)
                     and self.toggle("settings.tools.unlimitedRounds", orig_rounds))
        self.check("settings_unlimited_rounds_toggle", rounds_ok)

        # Shortcuts via Tools button opens the real Keyboard Shortcuts window.
        self.press("settings.tools.shortcuts")
        opened = u.wait_for_window(self.pid, "tool.shortcuts", present=True,
                                   timeout=8)
        self.check("tools_opens_shortcuts",
                   opened and "Keyboard Shortcuts" in self.all_text())
        if opened:
            self.mark("tool.shortcuts")
        self.close_tool("tool.shortcuts")

        # Markdown via Tools button opens the Markdown Viewer window.
        self.open_settings("Tools")
        self.press("settings.tools.markdown")
        opened = u.wait_for_window(self.pid, "tool.markdown", present=True,
                                   timeout=8)
        opened_md = opened and self.wait_for(
            lambda: "Markdown Viewer" in self.all_text()
            and "overview.md" in self.all_text(), timeout=6)
        self.check("tools_opens_markdown", opened_md)
        time.sleep(0.4)
        # Files are sorted by full path, so the first selection is metrics.md;
        # selecting overview.md must switch the rendered document.
        clicked_file = False
        rendered = False
        for attempt in range(3):
            clicked_file = self.click_static_text("overview.md",
                                                 within_sheet=False)
            rendered = self.wait_for(
                lambda: "Project Atlas" in self.all_text()
                and "14 March 2027" in self.all_text(), timeout=4)
            if clicked_file and rendered:
                break
            self.warn(f"markdown overview selection attempt {attempt + 1}: "
                      f"clicked={clicked_file} rendered={rendered}")
            time.sleep(0.45)
        self.check("markdown_renders_content", clicked_file and rendered,
                   self.all_text()[-300:])
        r = u.press(self.pid, "Reload")
        time.sleep(0.5)
        self.check("markdown_reload",
                   r[0] == 0 and bool(r[1].get("ok")))
        self.close_tool("tool.markdown")

        # Skills
        self.open_settings("Skills")
        count = str(self.value("settings.skills") or "")
        self.check("settings_skills_installed_count",
                   bool(re.match(r"\d+ installed", count)), count)
        self.mark("settings.skills", "skills.find")
        r = u.press(self.pid, "Refresh")
        time.sleep(0.5)
        self.check("settings_skills_refresh",
                   r[0] == 0 and bool(r[1].get("ok")))
        self.press("skills.find")
        time.sleep(0.9)
        q = self.wait_id("skills.find.query", 5)
        self.check("skills_find_sheet", q is not None)
        if q is not None:
            search_empty = self.find("skills.find.search")
            self.check("skills_find_search_disabled_empty",
                       search_empty is not None
                       and search_empty.get("enabled") is False)
            typed = self.fill_exact("skills.find.query", "demo")
            enabled = self.wait_for(
                lambda: (self.find("skills.find.search") or {}).get("enabled") is True,
                timeout=4)
            self.check("skills_find_query_enables_search", typed and enabled)
            self.check("skills_find_query_clear",
                       self.fill_exact("skills.find.query", ""))
            self.mark("skills.find.query", "skills.find.search")
        self.press("Close")
        time.sleep(0.5)
        self.close_settings()

        # Memory lives under Connectors in the six-pane Settings window.
        self.open_settings("Connectors")
        self.check("settings_memory_tab",
                   "Workspace memory" in str(self.value("settings.memory") or ""))
        self.mark("settings.memory", "settings.memory.validate",
                  "settings.memory.compact", "settings.memory.allowWorkspace",
                  "settings.memory.backup", "settings.memory.sync")
        orig_allow = self.bool_value("settings.memory.allowWorkspace")
        ok = self.toggle("settings.memory.allowWorkspace", not orig_allow)
        restored = self.toggle("settings.memory.allowWorkspace", orig_allow)
        self.check("settings_memory_allow_toggle", ok and restored)

        before = set(self.texts())
        r = u.press(self.pid, "settings.memory.validate")
        time.sleep(0.6)
        after = set(self.texts())
        new_text = " ".join(sorted(after - before))
        self.check("settings_memory_validate_output",
                   r[0] == 0 and bool(r[1].get("ok"))
                   and (bool(new_text.strip()) or "clean" in self.all_text().lower()),
                   new_text[:120])
        before = set(self.texts())
        r = u.press(self.pid, "settings.memory.compact")
        time.sleep(0.6)
        after = set(self.texts())
        new_text = " ".join(sorted(after - before))
        self.check("settings_memory_compact_output",
                   r[0] == 0 and bool(r[1].get("ok")) and bool(new_text.strip()),
                   new_text[:120])

        # Version lives under General in the six-pane Settings window.
        self.open_settings("General")
        self.check("settings_version_controls",
                   self.find("settings.version.app") is not None
                   and self.find("settings.version.dispatcher") is not None)
        self.mark("settings.version.app", "settings.version.dispatcher")
        version = "v" + open(os.path.join(ROOT, "VERSION")).read().strip()
        r = u.press(self.pid, "settings.version.app")
        time.sleep(0.45)
        clip = read_clipboard()
        self.check("settings_version_app_copy",
                   r[0] == 0 and bool(r[1].get("ok")) and clip == version,
                   f"{clip!r}")
        r = u.press(self.pid, "settings.version.dispatcher")
        time.sleep(0.45)
        clip2 = read_clipboard()
        self.check("settings_version_dispatcher_copy",
                   r[0] == 0 and bool(r[1].get("ok")) and bool(clip2.strip()))
        write_clipboard(self.baseline_clipboard)
        self.close_settings()

    def phase_dashboard(self):
        print("== Dispatcher dashboard ==", flush=True)
        opened = self.open_tool("toolbar.dispatcher", "tool.router")
        if not opened or self.wait_id("dashboard.paid", 12) is None:
            self.check("dashboard_opens", False)
            self.close_tool("tool.router")
            return
        self.check("dashboard_opens", True)
        self.wait_for(lambda: "REQUEST QUEUE" in self.all_text(), timeout=10)
        self.mark("dashboard.mobileRouting", "dashboard.wakeModels",
                  "dashboard.paid", "dashboard.taskText")

        # Protocol segment + policy enabling.
        u.press_segment(self.pid, "Single model")
        time.sleep(0.55)
        single = "Single-model mode" in self.all_text()
        policy = self.find_role("Policy", ("AXPopUpButton",))
        self.check("dashboard_single_model_mode",
                   single and policy is not None
                   and policy.get("enabled") is False)
        u.press_segment(self.pid, "Dispatcher")
        time.sleep(0.55)
        dispatch = "Dispatch mode" in self.all_text()
        policy = self.find_role("Policy", ("AXPopUpButton",))
        self.check("dashboard_dispatch_mode",
                   dispatch and policy is not None
                   and policy.get("enabled") is not False)

        for pol in DISPATCHER_POLICIES:
            self.check(f"dashboard_policy_{pol}",
                       self.select_picker("Policy", pol))
        baseline_policy = str(TEST_BASELINE["CowcatAIDispatcherPolicy"])
        self.check("dashboard_policy_restore",
                   self.select_picker("Policy", baseline_policy))

        for ident in ("dashboard.mobileRouting", "dashboard.wakeModels",
                      "dashboard.taskText"):
            name = ident.split(".")[-1]
            orig = self.bool_value(ident)
            ok = self.toggle(ident, not orig) and self.toggle(ident, orig)
            self.check(f"dashboard_toggle_{name}", ok)

        orig_paid = self.baseline_paid
        want_paid = not bool(orig_paid)
        ok = self.toggle("dashboard.paid", want_paid, timeout=15)
        if not ok:
            ok = self.bool_value("dashboard.paid") == want_paid
        router_ok = self.wait_for(
            lambda: journey.router_paid_status() is want_paid, timeout=10)
        chip_ok = self.wait_for(
            lambda: ("paid allowed" in self.all_text()) == want_paid, timeout=8)
        self.check("dashboard_paid_toggle_ui", ok and chip_ok)
        self.check("dashboard_paid_toggle_router", router_ok)
        # Restore paid immediately after the assertion.
        self.toggle("dashboard.paid", bool(orig_paid), timeout=15)
        self.wait_for(lambda: journey.router_paid_status() is bool(orig_paid),
                      timeout=10)

        # Wait for the dashboard's initial refresh to finish; while it is in
        # flight the button reads "Refreshing..." and is disabled.
        self.wait_id("Refresh", 12, enabled=True, role="AXButton")
        r = u.press(self.pid, "Refresh")
        time.sleep(1.2)
        jobs = (journey.router_json("queue", "list", "--limit", "25",
                                    "--json").get("jobs") or [])
        found_job = None
        if jobs:
            # The dashboard requests limit 25 and shows jobs.suffix(12); mirror
            # that exact window so a long-lived queue does not shift the rows.
            wanted = [(str(j.get("id")), str(j.get("status")))
                      for j in jobs[-12:]]
            for _ in range(7):
                blob = self.all_text()
                found_job = next((pair for pair in wanted
                                  if pair[0] in blob and pair[1] in blob), None)
                if found_job:
                    break
                u.run(["--pid", str(self.pid), "--scroll", "0", "-600"])
                time.sleep(0.45)
        if jobs:
            self.check("dashboard_queue_shows_jobs",
                       r[0] == 0 and bool(r[1].get("ok"))
                       and found_job is not None,
                       f"jobs={len(jobs)} found={found_job}")
        else:
            self.check("dashboard_queue_shows_jobs",
                       r[0] == 0 and bool(r[1].get("ok"))
                       and "No queued or completed jobs." in self.all_text())
        self.check("dashboard_closes", self.close_tool("tool.router"))

    def phase_models_sheet(self):
        print("== Models window ==", flush=True)
        self.open_tool("toolbar.models", "tool.modelServer")
        time.sleep(1.2)
        blob = self.all_text()
        self.check("models_window_opens",
                   "Models: This Mac & LM Link" in blob
                   and "This Mac: available models" in blob.upper()
                   or "available models" in blob.lower())
        self.check("models_status_visible",
                   any(x in blob for x in ("Serving", "Stopped", "Unknown")))
        self.check("models_filter_present",
                   any((e.get("description") or "") == "Filter models or devices"
                       for e in self.elems()))
        self.check("models_load_options_present",
                   any((e.get("description") or "") == "Load context length"
                       for e in self.elems())
                   and any((e.get("description") or "") == "Load GPU offload"
                           for e in self.elems())
                   and any((e.get("description") or "") == "Load time to live"
                           for e in self.elems()))
        self.check("models_resolve_control_present",
                   any((e.get("title") or "").startswith("Resolve:")
                       for e in self.elems())
                   or any((e.get("value") or "").startswith("Resolve:")
                          for e in self.elems()))

        # Filter field narrows/changes the list and reports no-match.
        filtered = self.fill_by_description("Filter models or devices",
                                            "zzzz-no-such-model")
        time.sleep(0.5)
        no_match = "No local models match" in self.all_text() or \
            "No LM Link devices match" in self.all_text()
        self.check("models_filter_no_match", filtered and no_match)
        self.fill_by_description("Filter models or devices", "")
        time.sleep(0.4)

        # Load options are editable but no load is triggered.
        gpu = self.select_picker("Load GPU offload", "GPU max")
        time.sleep(0.3)
        self.check("models_load_gpu_picker", gpu)
        self.check("models_load_gpu_restore",
                   self.select_picker("Load GPU offload", "GPU auto"))
        typed_ctx = self.fill_by_description("Load context length", "4096")
        cleared_ctx = self.fill_by_description("Load context length", "")
        self.check("models_load_context_field", typed_ctx and cleared_ctx)
        typed_ttl = self.fill_by_description("Load time to live", "60")
        cleared_ttl = self.fill_by_description("Load time to live", "")
        self.check("models_load_ttl_field", typed_ttl and cleared_ttl)

        # Refresh button.
        r = u.run(["--pid", str(self.pid), "--press",
                   "Refresh server, local models, and LM Link devices"])
        time.sleep(0.8)
        self.check("models_refresh_button",
                   r[0] == 0 and bool(r[1].get("ok")))

        self.check("models_window_closes", self.close_tool("tool.modelServer"))

    def phase_research(self):
        print("== Data Mining ==", flush=True)
        opened = self.open_tool("toolbar.research", "tool.research")
        if not opened or self.wait_id("research.question", 10) is None:
            self.check("research_opens", False)
            self.close_tool("tool.research")
            return
        self.check("research_opens", True)
        # Wait for discovery so the dispatcher/role controls are live.
        self.wait_for(lambda: (self.find("research.dispatcher") or {}).get("enabled") is True,
                      timeout=45)
        core = ["research.question", "research.workspaceScope",
                "research.webScope", "research.privateOnly", "research.depth",
                "research.reasoning", "research.priority", "research.paid",
                "research.rescan", "research.dispatcher", "research.lead",
                "research.workers", "research.verifier", "research.createPlan",
                "research.workerCount"]
        for ident in core:
            self.check(f"research_has_{ident.split('.')[-1]}", ident in self.ids())
        self.mark("research.question", "research.workspaceScope",
                  "research.webScope", "research.privateOnly", "research.depth",
                  "research.reasoning", "research.priority", "research.paid",
                  "research.rescan", "research.dispatcher", "research.lead",
                  "research.workers", "research.verifier", "research.createPlan")
        self.check("research_limits_text",
                   "Limits:" in self.all_text() and "workers" in self.all_text())

        # Scope toggles / relationships.
        self.toggle("research.workspaceScope", True)
        self.toggle("research.webScope", False)
        self.toggle("research.privateOnly", True)
        self.check("research_private_only_on", self.bool_value("research.privateOnly"))
        self.toggle("research.webScope", True)
        time.sleep(0.45)
        priv = self.find("research.privateOnly")
        warn = "Web pages are untrusted" in self.all_text()
        self.check("research_web_scope_warning", warn)
        self.check("research_web_disables_private_only",
                   priv is not None and priv.get("enabled") is False
                   and self.bool_value("research.privateOnly") is False)
        self.toggle("research.webScope", False)
        time.sleep(0.4)
        priv = self.find("research.privateOnly")
        self.check("research_web_off_restores_private_only",
                   priv is not None and priv.get("enabled") is True)
        self.toggle("research.privateOnly", False)

        # Pickers.
        for value in ("Quick", "Standard", "Deep"):
            self.check(f"research_depth_{value.lower()}",
                       self.select_picker("research.depth", value))
        self.check("research_depth_restore",
                   self.select_picker("research.depth", "Standard"))
        for value in ("auto", "off", "low", "medium", "high"):
            self.check(f"research_reasoning_{value}",
                       self.select_picker("research.reasoning", value))
        self.check("research_reasoning_restore",
                   self.select_picker("research.reasoning", "auto"))
        for value in ("normal", "high"):
            self.check(f"research_priority_{value}",
                       self.select_picker("research.priority", value))
        self.check("research_priority_restore",
                   self.select_picker("research.priority", "normal"))

        # Worker count stepper via AXIncrement/AXDecrement.
        wc = self.find("research.workerCount")
        start = int(str((wc or {}).get("value") or 4))
        r_inc = u.run(["--pid", str(self.pid), "--increment", "research.workerCount"])
        time.sleep(0.3)
        mid = int(str((self.find("research.workerCount") or {}).get("value") or 0))
        r_dec = u.run(["--pid", str(self.pid), "--decrement", "research.workerCount"])
        time.sleep(0.3)
        end = int(str((self.find("research.workerCount") or {}).get("value") or 0))
        self.check("research_worker_count_increment",
                   r_inc[0] == 0 and bool(r_inc[1].get("ok"))
                   and mid == min(8, start + 1))
        self.check("research_worker_count_decrement",
                   r_dec[0] == 0 and bool(r_dec[1].get("ok")) and end == start)
        self.mark("research.workerCount")

        # Paid toggle + approval sheet gate.
        self.check("research_paid_on", self.toggle("research.paid", True))
        time.sleep(0.4)
        self.check("research_paid_limit_present",
                   self.find("research.paidLimit") is not None)
        self.mark("research.paidLimit", "research.approval")
        approval = self.find("research.approval")
        self.check("research_approval_disabled_empty",
                   approval is not None and approval.get("enabled") is False)
        self.fill_exact("research.question", "Draft question for approval gate")
        time.sleep(0.35)
        approval = self.find("research.approval")
        self.check("research_approval_enabled_with_question",
                   approval is not None and approval.get("enabled") is True)
        self.press("research.approval")
        time.sleep(0.6)
        self.check("research_approval_sheet_opens",
                   self.wait_id("approval.topic", 6) is not None)
        if self.find("approval.topic") is not None:
            self.mark("approval.topic", "approval.poll", "approval.use",
                      "approval.cancel")
            poll = self.find("approval.poll")
            use = self.find("approval.use")
            self.check("research_approval_controls",
                       poll is not None and poll.get("enabled") is True
                       and use is not None and use.get("enabled") is False
                       and self.find("approval.cancel") is not None)
            self.press("approval.cancel")
            time.sleep(0.4)
            self.check("research_approval_sheet_cancels",
                       self.wait_for(lambda: self.find("approval.topic") is None,
                                     timeout=4)
                       and self.find("research.question") is not None)
        else:
            self.check("research_approval_controls", False)
            self.check("research_approval_sheet_cancels", False)
        self.toggle("research.paid", False)
        time.sleep(0.35)
        self.check("research_paid_off_hides_limit",
                   self.find("research.paidLimit") is None)

        # Dispatcher toggle + role pickers.
        self.toggle("research.dispatcher", True)
        time.sleep(0.35)
        self.check("research_dispatcher_policy_text",
                   "Dispatcher policy: balanced" in self.all_text())
        self.check("research_role_pickers_disabled",
                   all((self.find(x) or {}).get("enabled") is False
                       for x in ("research.lead", "research.workers",
                                 "research.verifier")))
        self.toggle("research.dispatcher", False)
        time.sleep(0.35)
        self.check("research_role_pickers_enabled",
                   all((self.find(x) or {}).get("enabled") is True
                       for x in ("research.lead", "research.workers",
                                 "research.verifier")))
        flash_role = None
        for ident in ("research.lead", "research.workers", "research.verifier"):
            options = self.popup_items_by_click(ident)
            if flash_role is None:
                flash_role = next((o for o in options
                                   if o.startswith("Flash Lite -")), None)
            choice = next((o for o in options if o and o != "Auto"), None)
            if choice:
                ok = self.select_picker(ident, choice)
                self.check(f"{ident}_selects_candidate", ok, choice[:80])
                self.check(f"{ident}_restore_auto",
                           self.select_picker(ident, "Auto"))
            else:
                self.check(f"{ident}_selects_candidate", False,
                           f"options={options[:5]}")
                self.check(f"{ident}_restore_auto", self.select_picker(ident, "Auto"))
        # Keep manual role selection for the live run and pin every role to the
        # high-quota Flash Lite family. Auto-assignment can pick a daily-capped
        # family late in a long QA session; this keeps the suite deterministic
        # without changing the router's quota policy.
        self.toggle("research.dispatcher", False)
        time.sleep(0.35)
        if flash_role:
            roles_ok = all(self.select_picker(ident, flash_role)
                           for ident in ("research.lead", "research.workers",
                                         "research.verifier"))
            self.check("research_live_roles_flash_lite", roles_ok,
                       flash_role)
        else:
            self.warn("Flash Lite not offered as a research role candidate")

        # Rescan control.
        r = u.press(self.pid, "research.rescan")
        time.sleep(0.5)
        self.check("research_rescan_runs",
                   r[0] == 0 and bool(r[1].get("ok"))
                   and self.wait_for(
                       lambda: (self.find("research.rescan") or {}).get("enabled") is True,
                       timeout=25))

        # Create-plan enable rules.
        question = "Summarize the Project Atlas risks and metrics"
        self.check("research_question_filled",
                   self.fill_exact("research.question", question))
        self.check("research_create_plan_enabled",
                   self.wait_id("research.createPlan", 4, enabled=True) is not None)
        self.toggle("research.workspaceScope", False)
        time.sleep(0.35)
        self.check("research_no_scope_disables_create",
                   (self.find("research.createPlan") or {}).get("enabled") is False)
        self.toggle("research.workspaceScope", True)
        time.sleep(0.35)
        self.check("research_scope_restores_create",
                   (self.find("research.createPlan") or {}).get("enabled") is True)

        # Quick, 2 workers, workspace-only, non-paid task.
        self.select_picker("research.depth", "Quick")
        self.select_picker("research.reasoning", "medium")
        self.select_picker("research.priority", "high")
        self.toggle("research.webScope", False)
        self.toggle("research.privateOnly", False)
        for _ in range(8):
            wc = self.find("research.workerCount")
            try:
                v = int(str(wc.get("value") or ""))
            except Exception:  # noqa: BLE001
                break
            if v == 2:
                break
            u.run(["--pid", str(self.pid), "--decrement"
                   if v > 2 else "--increment", "research.workerCount"])
            time.sleep(0.25)
        self.press("research.createPlan")
        plan_ready = self.wait_id("research.approveRun", 150) is not None
        self.check("research_plan_ready", plan_ready)
        if not plan_ready:
            for name in ("research_task_title", "research_plan_fields",
                         "research_plan_remove", "research_plan_add",
                         "research_plan_persist", "research_run_pause",
                         "research_run_resume", "research_run_completed",
                         "research_report_and_sources", "research_followup_controls",
                         "research_cancel_second_task"):
                self.check(name, False, "plan never ready")
            self.close_tool("tool.research")
            return

        # Plan editor.
        title = str(self.value("research.taskTitle") or "")
        self.check("research_task_title", title == question, title)
        self.mark("research.taskTitle")
        qpat = re.compile(r"^research\.plan\.question\.(\d+)$")
        qs = sorted(int(qpat.match(i).group(1)) for i in self.ids() if qpat.match(i))
        self.check("research_plan_fields",
                   bool(qs) and all(f"research.plan.queries.{i}" in self.ids()
                                    for i in qs)
                   and "Lead:" in self.all_text(), str(qs))
        for i in qs:
            self.mark(f"research.plan.question.{i}", f"research.plan.queries.{i}",
                      f"research.plan.remove.{i}")
        if len(qs) > 1:
            last = qs[-1]
            self.mark(f"research.plan.remove.{last}")
            self.press(f"research.plan.remove.{last}")
            removed = self.wait_for(
                lambda: len([i for i in self.ids()
                             if qpat.match(i)]) == len(qs) - 1, timeout=5)
            qs = qs[:-1]
        else:
            removed = True
        self.check("research_plan_remove", removed)
        self.press("research.plan.addWorker")
        time.sleep(0.5)
        new_q = sorted(int(qpat.match(i).group(1)) for i in self.ids()
                       if qpat.match(i))
        new_idx = new_q[-1] if new_q else None
        self.check("research_plan_add",
                   new_idx is not None and len(new_q) == len(qs) + 1)
        if new_idx is not None:
            self.mark(f"research.plan.question.{new_idx}",
                      f"research.plan.queries.{new_idx}",
                      "research.plan.addWorker")
            self.check("research_empty_plan_disables_approve",
                       (self.find("research.approveRun") or {}).get("enabled") is False)
            self.check("research_plan_fill_new_worker",
                       self.fill_exact(f"research.plan.question.{new_idx}",
                                       "Confirm Project Atlas launch date")
                       and self.fill_exact(f"research.plan.queries.{new_idx}",
                                           "Project Atlas launch date"))
            task_data, task_path = self.read_task(question)
            subs = ((task_data or {}).get("plan") or {}).get("subquestions") or []
            self.check("research_plan_persist",
                       bool(subs)
                       and subs[-1].get("question") == "Confirm Project Atlas launch date")
            # Trim back down to two workers so the live run stays quick and
            # exercises the remove affordance on the newly added worker too.
            self.press(f"research.plan.remove.{new_idx}")
            time.sleep(0.35)
            remaining = sorted(int(qpat.match(i).group(1)) for i in self.ids()
                               if qpat.match(i))
            # One worker keeps the live run quick and avoids piling several
            # provider calls into every loop of the harness.
            while len(remaining) > 1:
                drop = remaining[-1]
                self.mark(f"research.plan.remove.{drop}")
                self.press(f"research.plan.remove.{drop}")
                time.sleep(0.35)
                remaining = remaining[:-1]
            self.check("research_plan_trimmed", len(remaining) == 1,
                       str(remaining))
            self.check("research_plan_approve_enabled",
                       (self.find("research.approveRun") or {}).get("enabled") is True)

        # Approve + pause + resume + complete.
        self.mark("research.approveRun")
        self.press("research.approveRun")
        paused = False
        self.wait_for(lambda: (self.find("research.pause") or {}).get("enabled") is True,
                      timeout=6, interval=0.08)
        if self.find("research.pause") is not None:
            self.mark("research.pause")
            self.press("research.pause")
            paused = self.wait_for(
                lambda: self.find("research.resume") is not None
                or "Paused" in self.all_text(), timeout=5)
        self.check("research_run_pause", paused)
        if paused:
            self.mark("research.resume")
            self.press("research.resume")
            resumed = self.wait_for(
                lambda: (self.find("research.resume") is None
                         or "Running" in self.all_text()), timeout=5)
            self.check("research_run_resume", resumed)
        else:
            self.check("research_run_resume", False)
        # Wait for completion in the store.
        phase = ""
        deadline = time.time() + 240
        final_task, final_path = None, None
        while time.time() < deadline:
            d, path = self.read_task(question)
            if d:
                phase = str(d.get("phase") or "")
                if phase in ("completed", "failed", "cancelled"):
                    final_task, final_path = d, path
                    break
            time.sleep(0.6)
        detail = str((final_task or {}).get("error") or phase)
        if phase != "completed":
            live, _ = self.read_task(question)
            if live:
                detail += (" workers=" + str([(w.get("state"),
                                               str(w.get("error") or "")[:80])
                                              for w in (live.get("workers") or [])])
                           + " events=" + str([(e.get("message") or "")[:60]
                                              for e in (live.get("events") or [])[-4:]]))
        self.check("research_run_completed", phase == "completed", detail)
        self.check("research_completed_ui",
                   phase == "completed" and self.wait_text("Completed", 8))
        report = ""
        if final_path:
            rp = os.path.join(os.path.dirname(final_path), "report.md")
            if os.path.exists(rp):
                report = open(rp).read()
        sources = (final_task or {}).get("sources") or []
        self.check("research_report_and_sources",
                   len(report) > 100 and len(sources) >= 1
                   and any(v.strip().upper().startswith("SOURCES (")
                           for v in self.texts())
                   and "source IDs cited" in self.all_text(),
                   f"report={len(report)} sources={len(sources)}")

        # Follow-up controls.
        self.scroll_into_view(
            lambda els: next((e for e in els
                              if e.get("identifier") == "research.followUp"),
                             None), down=True)
        fu = self.wait_id("research.followUp", 6)
        ask = self.find("research.ask")
        self.check("research_followup_controls",
                   fu is not None and ask is not None
                   and ask.get("enabled") is False)
        if fu is not None:
            self.mark("research.followUp", "research.ask")
            self.fill_exact("research.followUp", "What is the launch date")
            time.sleep(0.3)
            self.check("research_followup_enables_ask",
                       (self.find("research.ask") or {}).get("enabled") is True)
            self.fill_exact("research.followUp", "")
            time.sleep(0.3)
            self.check("research_followup_clear_disables_ask",
                       (self.find("research.ask") or {}).get("enabled") is False)

        # Second quick task to exercise cancel.
        self.press("New Data Mining")
        time.sleep(0.5)
        q2 = "List the Project Atlas workspace documents"
        self.fill_exact("research.question", q2)
        self.select_picker("research.depth", "Quick")
        self.select_picker("research.reasoning", "medium")
        self.select_picker("research.priority", "normal")
        self.toggle("research.workspaceScope", True)
        self.toggle("research.webScope", False)
        for _ in range(8):
            wc = self.find("research.workerCount")
            try:
                v = int(str(wc.get("value") or ""))
            except Exception:  # noqa: BLE001
                break
            if v <= 2:
                break
            u.run(["--pid", str(self.pid), "--decrement", "research.workerCount"])
            time.sleep(0.2)
        self.press("research.createPlan")
        ready2 = self.wait_id("research.approveRun", 150) is not None
        self.check("research_second_plan_ready", ready2)
        if ready2:
            self.mark("research.cancel")
            self.press("research.approveRun")
            self.wait_for(lambda: self.find("research.cancel") is not None,
                          timeout=6, interval=0.08)
            r = u.press(self.pid, "research.cancel")
            cancelled = False
            deadline = time.time() + 30
            while time.time() < deadline:
                d, _ = self.read_task(q2)
                if d and d.get("phase") == "cancelled":
                    cancelled = True
                    break
                time.sleep(0.25)
            self.check("research_cancel_second_task",
                       r[0] == 0 and bool(r[1].get("ok")) and cancelled
                       and "Cancelled" in self.all_text())
        else:
            self.check("research_cancel_second_task", False, "plan not ready")
        self.check("research_task_count",
                   len(self.research_tasks()) >= 2
                   and "2 tasks" in self.all_text())
        self.check("research_closes", self.close_tool("tool.research"))

    def phase_shortcuts_mobile_markdown(self):
        print("== Shortcuts, Mobile chat, Markdown, app menus ==", flush=True)
        # App menu entries and key equivalents.
        items = self.menu_items()
        titles = {(e.get("title") or "").strip() for e in items}
        for title in APP_MENU_ITEMS:
            self.check(f"app_menu_{title.lower().replace(' ', '_').replace('...', '')}",
                       title in titles)
        def has_shortcut(title, char, modifiers):
            return any((e.get("title") or "").strip() == title
                       and (e.get("cmdChar") or "").upper() == char
                       and e.get("cmdModifiers") == modifiers
                       for e in items)
        self.check("app_menu_new_chat_shortcut", has_shortcut("New Chat", "N", 0))
        self.check("app_menu_new_window_shortcut", has_shortcut("New Window", "N", 1))
        self.check("app_menu_new_tab_shortcut", has_shortcut("New Tab", "T", 0))

        # Keyboard Shortcuts window via Option+Cmd+/.
        opened = False
        for pause in (0.5, 0.9, 1.3):
            self.activate()
            time.sleep(pause)
            self.key("/", cmd=True, option=True)
            if u.wait_for_window(self.pid, "tool.shortcuts", present=True,
                                 timeout=3):
                opened = True
                break
        opened = opened and self.wait_for(
            lambda: "Keyboard Shortcuts" in self.all_text(), timeout=4)
        self.check("shortcuts_sheet_opens", opened)
        if opened:
            self.mark("tool.shortcuts")
            blob = self.all_text()
            for combo, action in SHORTCUT_ROWS:
                self.check(f"shortcuts_row_{action.lower().replace(' ', '_')[:35]}",
                           combo in blob and action in blob,
                           f"{combo} / {action}")
        self.check("shortcuts_sheet_closes", self.close_tool("tool.shortcuts"))

        # Menu: Markdown Viewer...
        self.press("Markdown Viewer...")
        opened = u.wait_for_window(self.pid, "tool.markdown", present=True,
                                   timeout=8)
        self.check("menu_markdown_opens",
                   opened and "Markdown Viewer" in self.all_text()
                   and "overview.md" in self.all_text())
        self.press("Reload")
        time.sleep(0.4)
        self.close_tool("tool.markdown")

        # Menu: Skills... focuses Settings on the Skills pane.
        self.press("Skills...")
        opened = u.wait_for_window(self.pid, u.SETTINGS_WINDOW_ID,
                                   present=True, timeout=8)
        sw = u.settings_window(u.tree(self.pid)) if opened else None
        self.check("menu_skills_opens_settings_tab",
                   opened and (sw or {}).get("title") == "Skills"
                   and self.wait_id("settings.skills", 5) is not None,
                   str((sw or {}).get("title")))
        self.close_settings()

        # Menu: Mobile Chat... (inspect + Refresh; never Start/Stop).
        self.press("Mobile Chat...")
        opened = u.wait_for_window(self.pid, "tool.mobile", present=True,
                                   timeout=8)
        blob = self.all_text()
        self.check("menu_mobile_opens",
                   opened and "Mobile chat" in blob
                   and any(x in blob for x in ("Stopped", "Running")))
        self.check("mobile_controls_present",
                   self.find("Refresh") is not None
                   and self.find("Start") is not None
                   and self.find("Stop") is not None)
        r = u.press(self.pid, "Refresh")
        time.sleep(0.4)
        self.check("mobile_refresh", r[0] == 0 and bool(r[1].get("ok")))
        self.check("mobile_closes", self.close_tool("tool.mobile"))

        # Shortcuts: M (Markdown), K (Skills), B (Mobile), R (Data Mining).
        shortcut_targets = [
            ("m", True, True, False, "tool.markdown", "Markdown Viewer",
             "shortcut_markdown"),
            ("k", True, True, False, u.SETTINGS_WINDOW_ID, "Skills",
             "shortcut_skills"),
            ("b", True, True, False, "tool.mobile", "Mobile chat",
             "shortcut_mobile"),
            ("r", True, True, False, "tool.research", "Data Mining",
             "shortcut_research"),
        ]
        for key_name, cmd, shift, opt, win_id, needle, label in shortcut_targets:
            self.close_modals(3)
            # The first key after another window closes can be swallowed while
            # macOS moves key-window status; retry like ui_automation_tests.
            opened = False
            for pause in (0.5, 0.9, 1.3):
                self.activate()
                time.sleep(pause)
                self.key(key_name, cmd=cmd, shift=shift, option=opt)
                if u.wait_for_window(self.pid, win_id, present=True,
                                     timeout=3):
                    opened = True
                    break
            if opened and win_id == u.SETTINGS_WINDOW_ID:
                opened = self.wait_for(lambda: (
                    (u.settings_window(u.tree(self.pid)) or {}).get("title")
                    == "Skills" and self.find("settings.skills") is not None),
                    timeout=4)
            elif opened:
                opened = self.wait_for(
                    lambda: needle in self.all_text(), timeout=4)
            self.check(f"{label}_shortcut", opened)
            if win_id == u.SETTINGS_WINDOW_ID:
                self.close_settings()
            else:
                self.close_tool(win_id)

    # ================================================================ main run

    def snapshot(self):
        self.baseline_defaults = defaults_export()
        self.baseline_defaults_dict = defaults_dict(self.baseline_defaults)
        self.baseline_paid = journey.router_paid_status()
        self.baseline_daily_caps = router_daily_caps()
        self.baseline_clipboard = read_clipboard()

    def restore(self):
        journey.kill_stale_checkout()
        if self.pid:
            u.stop_isolated_app(self.pid, self.ws)
            self.pid = None
        ok_defaults = defaults_restore(self.baseline_defaults)
        after = defaults_dict()
        before = self.baseline_defaults_dict
        # Compare the keys we could have touched; ignore unrelated volatile
        # keys written by the system while the test ran.
        restored_equal = True
        for key in set(before) | set(after):
            if before.get(key) != after.get(key):
                restored_equal = False
                self.warn(f"defaults restore mismatch {key}: "
                          f"{before.get(key)!r} != {after.get(key)!r}")
        paid_after = journey.router_paid_set(bool(self.baseline_paid))
        if self.baseline_daily_caps is not None:
            targets = {"all": self.baseline_daily_caps.get("all", True)}
            values = self.baseline_daily_caps.get("values", {})
            # Unknown legacy keys are left untouched; the CLI accepts only the
            # registered classes, and the UI never mutates those legacy keys.
            targets.update({name: values.get(name, True)
                            for name in self.baseline_daily_caps.get("classes", [])})
            restore_results = [router_daily_cap_set(target, enabled)
                               for target, enabled in targets.items()]
            after_caps = router_daily_caps()
            self.check("restored_daily_token_caps",
                       all(restore_results)
                       and after_caps == self.baseline_daily_caps)
        write_clipboard(self.baseline_clipboard)
        self.check("restored_defaults", ok_defaults and restored_equal,
                   f"import={ok_defaults} equal={restored_equal}")
        self.check("restored_router_paid",
                   paid_after == self.baseline_paid,
                   f"{paid_after} vs {self.baseline_paid}")

    def coverage_check(self):
        interactive_roles = {
            "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
            "AXMenuButton", "AXTextField", "AXTextArea", "AXIncrementor",
            "AXSlider", "AXStepper", "AXLink",
        }
        allow = {
            # Deliberately never touched: would reveal real API keys or mutate
            # the real memory store / start environment services.
            "settings.keys.reveal": "revealing real API keys is a privacy risk",
            "settings.key.save": "would overwrite a real provider credential; dispatcher key tests cover storage",
            "settings.key.clear": "would clear a real provider credential; dispatcher key tests cover storage",
            "tool.markdown": "sidebar open/reopen covered by scripts/test_sidebar_tools.py",
            "tool.mobile": "sidebar open/reopen covered by scripts/test_sidebar_tools.py",
            "tool.modelServer": "sidebar open/reopen covered by scripts/test_sidebar_tools.py",
            "tool.research": "sidebar open/reopen covered by scripts/test_sidebar_tools.py",
            "tool.router": "sidebar open/reopen covered by scripts/test_sidebar_tools.py",
            "settings.connectors.googleDrive.clientID":
                "shows the user's real OAuth client; not overwritten by automation",
            "settings.connectors.googleDrive.clientSecret":
                "secret field; never populated by automation",
            "settings.connectors.googleDrive.save":
                "saving a different OAuth client invalidates real stored tokens",
            "settings.connectors.googleDrive.connect":
                "would open a real Google OAuth flow in the browser",
            "settings.connectors.googleDrive.disconnect":
                "would revoke the user's real Google Drive grant",
            "settings.memory.backup": "mutates the user's real master memory backup",
            "settings.memory.sync": "runs the user's external memory sync script",
            "banner.conversation.latest": "scroll-follow affordance covered by ui_automation_tests",
            "hint.dispatcherGuide": "opens an external documentation URL; not opened by automation",
        }
        allow_prefixes = ("action-button-",)
        observed = {}
        for ident, roles in self.seen.items():
            if ident in allow:
                continue
            if ident.startswith(("_", "menuAction", "ID(id:", "chat.delete.") + allow_prefixes):
                continue
            if ident.endswith(":"):
                continue
            if any(r in interactive_roles for r in roles):
                observed[ident] = sorted(roles)
        untested = sorted(set(observed) - self.tested)
        self.check("coverage_no_untested_interactive", not untested,
                   str(untested[:20]))
        return {
            "observed_interactive": len(observed),
            "tested": len(self.tested),
            "allowlisted": sorted(allow),
            "untested": untested,
        }

    def finalize(self):
        coverage = (self.coverage_check() if not self.only
                    else {"skipped": "phase-filtered development run"})
        ok = (bool(self.checks) and all(self.checks.values())
              and not self.errors)
        status = "ok" if ok else "failed"
        report = {
            "schema": 1,
            "status": status,
            "checks": self.checks,
            "failures": self.failures,
            "warnings": self.warnings,
            "errors": self.errors,
            "tested": sorted(self.tested),
            "coverage": coverage,
            "approval_model": self.approval_model_used,
            "duration_seconds": round(time.time() - self.started, 1),
            "generated": iso_now(),
        }
        os.makedirs(os.path.dirname(OUT), exist_ok=True)
        with open(OUT, "w") as fh:
            json.dump(report, fh, indent=2)
        passed = sum(1 for v in self.checks.values() if v)
        print(f"UI exhaustive: {status} ({passed}/{len(self.checks)} checks) "
              f"-> {OUT}", flush=True)
        for w in self.warnings[:20]:
            print("  warning:", w, flush=True)
        for f in self.failures[:25]:
            print("  failed:", f, flush=True)
        for e in self.errors:
            print("  error:", e, flush=True)
        return 0 if ok else 1

    def run(self):
        self.snapshot()
        try:
            # Establish the deterministic baseline before launching.
            journey.kill_stale_checkout()
            apply_test_baseline()
            journey.router_paid_set(False)
            if not u.ensure_helper():
                self.errors.append("AX helper could not be built")
                return self.finalize()
            _, trust, _ = u.run_as_app(["--trust"])
            if not trust.get("ax"):
                self.errors.append("Accessibility permission is not granted to AXHelper.app")
                return self.finalize()
            pid, ws = u.launch_isolated_app()
            self.pid, self.ws = pid, ws
            if not pid:
                self.errors.append("isolated checkout app did not launch")
                return self.finalize()
            # Workspace docs for Markdown Viewer and Data Mining.
            for name, text in journey.WORKSPACE_DOCS.items():
                with open(os.path.join(ws, name), "w") as fh:
                    fh.write(text)
            u.run(["--pid", str(self.pid), "--activate"])
            self.close_modals(3)
            # Wait for models to populate the picker.
            self.wait_for(
                lambda: bool(self.model_title()) and "Loading" not in self.model_title(),
                timeout=30)

            phases = [
                self.phase_main,
                self.phase_pane_menus,
                self.phase_chat,
                self.phase_settings_general,
                self.phase_settings_models,
                self.phase_settings_dispatcher,
                self.phase_approval,
                self.phase_settings_tools_skills_memory_version,
                self.phase_dashboard,
                self.phase_models_sheet,
                self.phase_research,
                self.phase_shortcuts_mobile_markdown,
            ]
            if self.only:
                phases = [p for p in phases
                          if p.__name__ in self.only
                          or p.__name__.replace("phase_", "") in self.only]
                if not phases:
                    self.errors.append(f"no phases matched {self.only}")
            for phase in phases:
                try:
                    self.close_modals(4)
                    phase()
                except Exception as exc:  # noqa: BLE001
                    name = phase.__name__
                    self.errors.append(f"{name}: {type(exc).__name__}: {exc}")
                    self.check(f"{name}_completed", False, str(exc))
                    print(f"  ERROR {name}: {type(exc).__name__}: {exc}",
                          flush=True)
                    try:
                        self.close_modals(4)
                    except Exception:  # noqa: BLE001
                        pass
        except Exception as exc:  # noqa: BLE001
            self.errors.append(f"{type(exc).__name__}: {exc}")
            print(f"  ERROR {type(exc).__name__}: {exc}", flush=True)
        finally:
            try:
                self.restore()
            except Exception as exc:  # noqa: BLE001
                self.errors.append(f"restore: {type(exc).__name__}: {exc}")
                self.check("restored_defaults", False, str(exc))
        return self.finalize()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--only", default="",
                        help="comma-separated phase names for development")
    args = parser.parse_args()
    return Suite(only=args.only).run()


if __name__ == "__main__":
    sys.exit(main())
