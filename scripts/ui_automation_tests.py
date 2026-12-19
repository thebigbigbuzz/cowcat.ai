#!/usr/bin/env python3
"""AX-driven UI automation for the pre-release gate.

Uses a compiled Swift helper (scripts/ax_helper.swift) for the accessibility
tree, presses, text entry, keys, scrolls, and window screenshots. Requires
macOS Accessibility (and optionally Screen Recording) for the process running
the test. If denied, the suite records SKIP and opens the Settings panes.
"""
import hashlib, json, os, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE = os.path.join(ROOT, "scripts", "ax_helper.swift")
# The helper compiles to a stable cache location, never dist/. macOS keys the
# Accessibility grant to the compiled binary's code signature, so a helper that
# is recompiled every run (dist/ is wiped by make_dist) changes identity and
# the grant does not carry over -- that was the repeated "grant Accessibility"
# prompt even though it was already on.
# Ship the helper as a proper .app bundle signed with a stable Developer ID (or
# 'cowcat.ai Dev') identity and a fixed bundle id. macOS then anchors both the
# Accessibility and Screen Recording grants to the certificate (not the
# per-compile cdhash), and Screen Recording is attributed to AXHelper.app when
# launched via LaunchServices -- so the grant survives rebuilds and does not
# depend on the parent app (Bionic/Terminal) holding Screen Recording.
HELPER_APP = os.path.join(os.path.expanduser("~"), ".cache", "cowcat.ai", "AXHelper.app")
HELPER = os.path.join(HELPER_APP, "Contents", "MacOS", "ax_helper")
HELPER_BUNDLE_ID = "ai.cowcat.axhelper"
FLAG = "--rebuild-helper"
OUT = os.path.join(ROOT, "dist", "ui_automation.json")
CORE_IDS = [
    "appbar.research", "appbar.dispatcher", "appbar.split", "appbar.models",
    "appbar.settings", "composer", "send", "banner.conversation",
    "banner.dispatcher", "banner.activity", "pane.model", "pane.reasoning",
    "pane.more",
]

def run(args, timeout=30):
    try:
        p = subprocess.run([HELPER] + args, capture_output=True, text=True, timeout=timeout)
        try:
            return p.returncode, json.loads(p.stdout or "{}"), p.stderr
        except ValueError:
            return p.returncode, {"raw": p.stdout}, p.stderr
    except subprocess.TimeoutExpired:
        return -1, {"error": "timeout"}, ""

def _dev_id():
    p = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"],
                       capture_output=True, text=True)
    for line in (p.stdout or "").splitlines():
        if "Developer ID Application" in line and '"' in line:
            return line.split('"')[1]
    return None

def _write_info_plist():
    plist = f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>{HELPER_BUNDLE_ID}</string>
  <key>CFBundleName</key><string>AXHelper</string>
  <key>CFBundleDisplayName</key><string>AXHelper</string>
  <key>CFBundleExecutable</key><string>ax_helper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>'''
    with open(os.path.join(HELPER_APP, "Contents", "Info.plist"), "w") as fh:
        fh.write(plist)

def _sign_helper():
    ident = _dev_id()
    if not ident:
        p = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"],
                           capture_output=True, text=True)
        if '"cowcat.ai Dev"' in (p.stdout or ""):
            ident = "cowcat.ai Dev"
    if not ident:
        # No certificate: sign ad-hoc so the helper is at least signed/launchable
        # (its identity still changes per rebuild, so TCC may still re-prompt).
        subprocess.run(["codesign", "--force", "--deep", "--sign", "-", HELPER_APP],
                       capture_output=True, text=True)
        return None
    r = subprocess.run(["codesign", "--force", "--deep", "--sign", ident, HELPER_APP],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print("UI automation: helper signing failed: "
              + (r.stderr or "").strip()[:200], file=sys.stderr)
        return None
    return ident

def ensure_helper(force=False):
    os.makedirs(os.path.dirname(HELPER), exist_ok=True)
    built = False
    if force or not os.path.exists(HELPER) or os.path.getmtime(SOURCE) > os.path.getmtime(HELPER):
        p = subprocess.run(["swiftc", "-O", SOURCE, "-o", HELPER],
                           capture_output=True, text=True, timeout=240)
        if p.returncode != 0:
            print((p.stderr or "").strip()[:300], file=sys.stderr)
            return False
        with open(HELPER + ".src-hash", "w") as fh:
            fh.write(hashlib.sha256(open(SOURCE, "rb").read()).hexdigest())
        built = True
    plist = os.path.join(HELPER_APP, "Contents", "Info.plist")
    if built or not os.path.exists(plist):
        _write_info_plist()
        ident = _sign_helper()
        tag = ("Developer ID: " + ident) if ident else "ad-hoc (no signing cert found)"
        print(f"UI automation: AXHelper.app ready ({tag})", file=sys.stderr)
    return True

def run_as_app(args, timeout=60):
    """Launch AXHelper.app via LaunchServices so TCC attributes Accessibility and
    Screen Recording to it (not the parent app), then read its --out JSON."""
    tmp = tempfile.mktemp(suffix=".json")
    try:
        # No -W: blocking on an LSUIElement app that exits fast is flaky. Launch,
        # then poll for the --out file the helper writes just before exiting.
        subprocess.run(["open", "-n", "-a", HELPER_APP, "--args"]
                       + list(args) + ["--out", tmp], timeout=timeout)
    except subprocess.TimeoutExpired:
        return -1, {"error": "timeout"}, ""
    deadline = time.time() + timeout
    data = {}
    while time.time() < deadline:
        try:
            data = json.load(open(tmp))
            break
        except Exception:
            time.sleep(0.1)
    try: os.remove(tmp)
    except OSError: pass
    return (0 if data else 1), data, ""

def app_pid():
    p = subprocess.run(["pgrep", "-x", "cowcat.ai"], capture_output=True, text=True)
    pids = [int(x) for x in p.stdout.split() if x.strip()]
    return pids[0] if pids else None

def tree(pid):
    return run(["--pid", str(pid), "--json"], timeout=45)[1]

def ids(t):
    return {e.get("identifier", "") for e in t.get("elements", []) if e.get("identifier")}

def count_id(t, name):
    return sum(1 for e in t.get("elements", []) if e.get("identifier") == name)

def press(pid, name):
    return run(["--pid", str(pid), "--press", name], timeout=30)

def set_value(pid, name, value):
    return run(["--pid", str(pid), "--set-value", name, value], timeout=30)

def key(pid, name, cmd=False):
    args = ["--pid", str(pid), "--key", name]
    if cmd:
        args.append("--cmd")
    return run(args, timeout=30)

def screenshot(pid, path):
    return run_as_app(["--pid", str(pid), "--screenshot", path], timeout=60)

def write_report(status, checks, warnings, error=None):
    report = {"schema": 1, "status": status, "checks": checks,
              "warnings": warnings}
    if error:
        report["error"] = error
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    json.dump(report, open(OUT, "w"), indent=2)
    print(f"UI automation: {status}")
    for k, v in checks.items():
        print(f"  {'PASS' if v else 'FAIL'} {k}")
    for w in warnings:
        print(f"  WARN {w}")
    if error:
        print(f"  ERROR {error}")
    print(f"-> {OUT}")

def main():
    rebuild = FLAG in sys.argv
    if rebuild:
        print("INFO rebuilding ax_helper; the Accessibility grant will reset once.", file=sys.stderr)
    if not ensure_helper(force=rebuild):
        write_report("failed", {}, [], "ax_helper compile failed")
        return 1
    # Request Accessibility only. Screen Recording is asked separately, and only
    # if the caller explicitly opts in with --ask-screen; otherwise a missing
    # Screen Recording grant just skips the screenshots. Prompting for both at
    # once was the source of the double prompt, and auto-opening System Settings
    # on every run made it feel like an endless nag.
    args = ["--trust", "--prompt"]
    ask_screen = "--ask-screen" in sys.argv
    if ask_screen:
        args.append("--ask-screen")
    code, trust, _ = run_as_app(args)
    ax = bool(trust.get("ax"))
    screen = bool(trust.get("screen"))
    if not ax:
        write_report("skipped", {}, [
            "Accessibility permission is not granted to the compiled test helper.",
            "Grant it once in System Settings > Privacy & Security > Accessibility, then rerun.",
            "The grant is tied to AXHelper.app (%s); it persists across rebuilds." % HELPER_APP,
            "Screen Recording is optional (screenshots only).",
        ], "accessibility_permission")
        return 0
    # The helper persists across runs, so once AX is granted we are done: no
    # need to open the Settings panes (and none opens automatically).

    pid = app_pid()
    if not pid:
        subprocess.run(["open", "-a", os.path.join(ROOT, "cowcat.ai.app")])
        time.sleep(2)
        pid = app_pid()
    if not pid:
        write_report("failed", {}, [], "cowcat.ai is not running")
        return 1

    checks, warnings = {}, []
    t = tree(pid)
    found = ids(t)
    checks["ax_window"] = any(e.get("role") == "AXWindow" for e in t.get("elements", []))
    for name in CORE_IDS:
        checks[f"has_{name}"] = name in found
    if not all(checks.values()):
        warnings.append("core controls missing; UI may still be loading")

    # Split panes on/off. The run may start split or unsplit, so toggle twice
    # and accept a two-pane tree at either sample.
    def pane_count():
        el = tree(pid).get("elements", [])
        return max(sum(1 for e in el if e.get("identifier") == i)
                   for i in ("banner.conversation", "composer", "send"))

    start_panes = pane_count()
    press(pid, "appbar.split"); time.sleep(0.8)
    t2 = tree(pid)
    mid_panes = pane_count()
    press(pid, "appbar.split"); time.sleep(0.6)
    end_panes = pane_count()
    # Two panes means two conversations, two composers and two send buttons.
    checks["split_adds_pane"] = max(start_panes, mid_panes, end_panes) >= 2

    # Sheets.
    for control, label in (("appbar.settings", "settings"),
                           ("appbar.dispatcher", "dispatcher"),
                           ("appbar.models", "models"),
                           ("appbar.research", "research")):
        before = len(tree(pid).get("elements", []))
        press(pid, control); time.sleep(0.9)
        after = tree(pid)
        checks[f"open_{label}"] = len(after.get("elements", [])) > before + 5 or any(
            e.get("role") in ("AXSheet", "AXDialog") for e in after.get("elements", []))
        key(pid, "escape"); time.sleep(0.6)

    # Composer entry.
    set_value(pid, "composer", "ui automation probe")
    time.sleep(0.3)
    t3 = tree(pid)
    values = [e.get("value") for e in t3.get("elements", [])
              if e.get("identifier") == "composer"]
    checks["composer_accepts_text"] = any("ui automation probe" in (v or "") for v in values)
    set_value(pid, "composer", "")

    # Text size lives in More actions now that the per-pane font menus are gone.
    press(pid, "pane.more"); time.sleep(0.6)
    t4 = tree(pid)
    menu_items = [e for e in t4.get("elements", [])
                  if e.get("role") == "AXMenuItem"]
    titles = {(e.get("title") or "").strip() for e in menu_items}
    checks["font_menu_opens"] = len(menu_items) > 0
    checks["text_size_in_more_actions"] = "Text size" in titles or "Larger" in titles
    target = next((e for e in menu_items
                   if (e.get("title") or "").strip() in ("16 pt", "18 pt")), None)
    if target:
        press(pid, target.get("title") or "18 pt"); time.sleep(0.4)
    else:
        key(pid, "escape")

    # Scroll + screenshots (screen recording optional).
    before_png = os.path.join(ROOT, "dist", "ui_before.png")
    after_png = os.path.join(ROOT, "dist", "ui_after.png")
    shot_before = screenshot(pid, before_png)
    scroll = run(["--pid", str(pid), "--scroll", "0", "-240"], timeout=20)
    time.sleep(0.6)
    shot_after = screenshot(pid, after_png)
    checks["scroll_posts"] = scroll[0] == 0 and bool(scroll[1].get("ok"))
    if shot_before[0] == 0 and shot_after[0] == 0:
        h1 = hashlib.sha256(open(before_png, "rb").read()).hexdigest()
        h2 = hashlib.sha256(open(after_png, "rb").read()).hexdigest()
        checks["screenshots_captured"] = True
        checks["scroll_changed_frame"] = h1 != h2
        if h1 == h2:
            warnings.append("scroll produced an identical frame (short transcript?)")
    else:
        warnings.append("screenshots unavailable (Screen Recording not granted)")

    checks["app_alive"] = app_pid() == pid
    status = "ok" if all(checks.values()) else "failed"
    write_report(status, checks, warnings)
    return 0 if status == "ok" else 1

if __name__ == "__main__":
    sys.exit(main())
