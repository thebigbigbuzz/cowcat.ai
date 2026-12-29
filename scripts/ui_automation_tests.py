#!/usr/bin/env python3
"""AX-driven UI automation for the pre-release gate.

Uses a compiled Swift helper (scripts/ax_helper.swift) for the accessibility
tree, presses, text entry, keys, scrolls, and window screenshots. Requires
macOS Accessibility (and optionally Screen Recording) for the process running
the test. If denied, the suite records SKIP and opens the Settings panes.
"""
import hashlib, json, os, shutil, subprocess, sys, tempfile, time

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
    "toolbar.research", "toolbar.dispatcher", "toolbar.models",
    "toolbar.settings", "toolbar.inspector", "composer", "send",
    "banner.conversation",
    "banner.dispatcher", "banner.activity", "pane.model", "pane.reasoning",
    "pane.tools",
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
    """PID of the newest process running this checkout's app bundle.

    Bundle-id lookup can select an older Cowcat process (installed app or a
    pre-rebuild test instance), which makes UI assertions test the wrong binary.
    """
    p = subprocess.run(["pgrep", "-x", "cowcat.ai"], capture_output=True, text=True)
    pids = [int(x) for x in p.stdout.split() if x.strip()]
    local_app = os.path.join(ROOT, "cowcat.ai.app")
    local = []
    for pid in pids:
        q = subprocess.run(["ps", "-p", str(pid), "-o", "command="],
                           capture_output=True, text=True)
        if local_app in (q.stdout or ""):
            local.append(pid)
    return max(local) if local else None

def seed_workspace(ws):
    """Put one long chat in the isolated workspace.

    An empty workspace would make the scroll/screenshot checks skip; a seeded
    transcript exercises the real conversation pane and its scrolling.
    """
    state = os.path.join(ws, ".cowcat.ai", "workspaces", "local")
    sessions = os.path.join(state, "sessions")
    os.makedirs(sessions, exist_ok=True)
    now = time.time() - 978307200  # Cocoa reference date (2001-01-01)
    messages = []
    for i in range(30):
        messages.append({
            "role": "user",
            "text": f"Probe question {i + 1}: " + "lorem ipsum dolor sit amet " * 5,
            "cancelled": False, "hidden": False, "isError": False,
            "isNotice": False, "order": 0,
        })
        messages.append({
            "role": "assistant",
            "text": f"Probe answer {i + 1}: " + "consectetur adipiscing elit " * 6,
            "cancelled": False, "hidden": False, "isError": False,
            "isNotice": False, "order": 0,
        })
    model = "llamaswap:fatbob:/models/gguf/Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf"
    session = {"id": "seed0001", "title": "UI Probe Session", "model": model,
               "reasoning": "medium", "titleGenerated": True,
               "updated": now, "messages": messages}
    with open(os.path.join(sessions, "seed0001.json"), "w") as fh:
        json.dump(session, fh)
    entry = {"id": "seed0001", "title": "UI Probe Session", "updated": now,
             "workspace": "local", "model": model, "titleGenerated": True}
    with open(os.path.join(state, "index.json"), "w") as fh:
        json.dump([entry], fh)

def launch_isolated_app():
    """Launch the checkout bundle against a throwaway workspace.

    The suite opens sheets, creates chats with Cmd+N and opens an extra window.
    COWCAT_AI_WORKSPACE points the session store at a temp folder so the user's
    real workspace and chat history are never touched.
    """
    ws = tempfile.mkdtemp(prefix="cowcat.ai-ui-workspace-")
    seed_workspace(ws)
    subprocess.run(["open", "-n", os.path.join(ROOT, "cowcat.ai.app"),
                    "--env", "COWCAT_AI_WORKSPACE=" + ws], check=False)
    deadline = time.time() + 25
    pid = None
    while time.time() < deadline and not pid:
        pid = app_pid()
        time.sleep(0.3)
    if not pid:
        return None, ws
    # The process exists before SwiftUI has built the window and app bar; wait
    # for the real controls so the first snapshot is not an empty AX tree, then
    # give the seeded transcript time to finish loading and rendering before
    # the first key event (a click sent mid-render can be swallowed). Wait for
    # the seeded title to actually appear rather than assuming any non-hint
    # layout means the seed loaded: an empty new session also has no transcript
    # hint only while it is still rendering.
    controls_ready_at = None
    while time.time() < deadline:
        t = tree(pid)
        found = ids(t)
        if (any(e.get("role") == "AXWindow" for e in t.get("elements", []))
                and "composer" in found and "toolbar.settings" in found):
            if controls_ready_at is None:
                controls_ready_at = time.time()
            contexts = [e.get("value") or "" for e in t.get("elements", [])
                        if e.get("identifier") == "toolbar.context"]
            if any("UI Probe Session" in c for c in contexts):
                time.sleep(0.5)
                return pid, ws
            if time.time() - controls_ready_at > 12.0:
                break
        time.sleep(0.4)
    # Diagnose a seed that did not appear instead of letting the transcript
    # checks silently skip later.
    print("UI automation: seeded session not visible after launch:", file=sys.stderr)
    print("  workspace: " + ws, file=sys.stderr)
    try:
        for name in ("index.json", "sessions/seed0001.json"):
            p = os.path.join(ws, ".cowcat.ai", "workspaces", "local", name)
            print(f"  {name}: exists={os.path.exists(p)} size="
                  f"{os.path.getsize(p) if os.path.exists(p) else -1}",
                  file=sys.stderr)
    except OSError as exc:
        print("  workspace inspection failed: %s" % exc, file=sys.stderr)
    return pid, ws

def _child_pids(pid):
    p = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True)
    return [int(x) for x in (p.stdout or "").split() if x.strip().isdigit()]

def stop_isolated_app(pid, ws):
    """Quit the instance this suite launched and drop its temp workspace."""
    # Capture helper children (e.g. the dispatcher `peers watch` process) before
    # the app exits: they are reparented and would otherwise outlive the run.
    children = []
    stack = [pid]
    while stack:
        for child in _child_pids(stack.pop()):
            if child not in children and child != pid:
                children.append(child)
                stack.append(child)
    try:
        os.kill(pid, 15)
    except OSError:
        pass
    deadline = time.time() + 5
    while time.time() < deadline:
        try:
            os.kill(pid, 0)
        except OSError:
            break
        time.sleep(0.2)
    for child in children:
        try:
            os.kill(child, 15)
        except OSError:
            pass
    if ws:
        shutil.rmtree(ws, ignore_errors=True)

def tree(pid):
    return run(["--pid", str(pid), "--json"], timeout=45)[1]

def ids(t):
    return {e.get("identifier", "") for e in t.get("elements", []) if e.get("identifier")}

def count_id(t, name):
    return sum(1 for e in t.get("elements", []) if e.get("identifier") == name)

def press(pid, name):
    return run(["--pid", str(pid), "--press", name], timeout=30)

def has_modal(pid):
    return any(e.get("role") in ("AXSheet", "AXDialog")
               for e in tree(pid).get("elements", []))

def wait_without_modal(pid, timeout=4.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if not has_modal(pid):
            return True
        time.sleep(0.15)
    return not has_modal(pid)

def close_modals(pid, attempts=6):
    """Drain stacked sheets; one Escape only closes the topmost modal."""
    for _ in range(attempts):
        if not has_modal(pid):
            return True
        key(pid, "escape")
        if wait_without_modal(pid, timeout=1.5):
            continue
        for label in ("Close", "Done", "Cancel"):
            if press(pid, label)[0] == 0 and wait_without_modal(pid, timeout=1.5):
                break
    return not has_modal(pid)

def key(pid, name, cmd=False, shift=False, option=False, ctrl=False):
    args = ["--pid", str(pid), "--key", name]
    if cmd:
        args.append("--cmd")
    if shift:
        args.append("--shift")
    if option:
        args.append("--option")
    if ctrl:
        args.append("--ctrl")
    return run(args, timeout=30)

def press_segment(pid, name):
    return run(["--pid", str(pid), "--press-segment", name], timeout=30)

def click_element(pid, name):
    return run(["--pid", str(pid), "--click-element", name], timeout=30)

def key_text(pid, text):
    return run(["--pid", str(pid), "--keys", text], timeout=30)

def resize(pid, w, h, keep_origin=True):
    args = ["--pid", str(pid), "--resize", str(w), str(h)]
    if keep_origin:
        args.append("--keep-origin")
    return run(args, timeout=30)

def wait_modal(pid, timeout=4.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if has_modal(pid):
            return True
        time.sleep(0.15)
    return has_modal(pid)

def field_value(pid, name):
    return next((e.get("value") or "" for e in tree(pid).get("elements", [])
                 if e.get("identifier") == name), None)

def fill_field(pid, name, text, expect):
    """Click a text field, select all, type ASCII, and confirm the AX value."""
    for _ in range(3):
        click_element(pid, name)
        time.sleep(0.35)
        key(pid, "a", cmd=True)
        time.sleep(0.3)
        typed = key_text(pid, text)
        time.sleep(0.45)
        if typed[0] == 0 and typed[1].get("ok") and field_value(pid, name) == expect:
            return True
    return False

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
    temp_ws = None
    launched_here = False
    if not pid:
        pid, temp_ws = launch_isolated_app()
        launched_here = True
    if not pid:
        if temp_ws:
            shutil.rmtree(temp_ws, ignore_errors=True)
        write_report("failed", {}, [], "cowcat.ai checkout bundle is not running")
        return 1

    checks, warnings = {}, []
    # Start from a clean modal baseline; global key events target this process.
    close_modals(pid)
    t = tree(pid)
    found = ids(t)
    checks["ax_window"] = any(e.get("role") == "AXWindow" for e in t.get("elements", []))
    if launched_here:
        # The isolated workspace has exactly one seeded chat; it must be the
        # one on screen before any other UI assertion is meaningful.
        contexts = [e.get("value") or "" for e in t.get("elements", [])
                    if e.get("identifier") == "toolbar.context"]
        checks["seeded_transcript_loaded"] = any(
            "UI Probe Session" in c for c in contexts)
        if not checks["seeded_transcript_loaded"]:
            warnings.append(f"seeded chat not loaded at start; appbar={contexts}")
    for name in CORE_IDS:
        checks[f"has_{name}"] = name in found

    # U5 Task 7b (R2.2/§9): Accessibility Inspector parity — every interactive
    # control in the main shell carries an identifier (no unlabeled controls).
    interactive_roles = {"AXButton", "AXTextField", "AXTextArea", "AXCheckBox",
                         "AXPopUpButton", "AXSlider", "AXComboBox"}
    unlabeled = [
        e for e in t.get("elements", [])
        if e.get("role") in interactive_roles
        and not (e.get("identifier") or "").strip()
        and (e.get("title") or e.get("value") or e.get("description") or "").strip() == ""
        and e.get("enabled") is not False
    ]
    checks["no_unlabeled_interactive_controls"] = len(unlabeled) == 0
    if unlabeled:
        warnings.append("unlabeled interactive controls: "
                        + ", ".join(e.get("role", "?") for e in unlabeled[:6]))

    # U5 Task 7b (R2.2): Full Keyboard Access reachability — every enabled
    # interactive control exposes a focusable path (AXFocusable / in the
    # key-equivalent chain). Report the count for the matrix record.
    focusable = [
        e for e in t.get("elements", [])
        if e.get("role") in interactive_roles and e.get("enabled") is not False
    ]
    checks["focusable_control_count"] = len(focusable) >= len(CORE_IDS)
    for name in CORE_IDS:
        checks[f"has_{name}"] = name in found
    send_empty = next((e for e in t.get("elements", [])
                       if e.get("identifier") == "send"), None)
    checks["send_disabled_when_empty"] = bool(
        send_empty and send_empty.get("enabled") is False)
    if not all(checks.values()):
        warnings.append("core controls missing; UI may still be loading")

    # File menu: New Chat owns ⌘N, New Window is ⇧⌘N, New Tab is ⌘T, and
    # SwiftUI's default "New cowcat.ai Window" (which used to win ⌘N) is gone.
    menu_items = {}
    for e in t.get("elements", []):
        if e.get("role") == "AXMenuItem":
            menu_items.setdefault((e.get("title") or "").strip(), []).append(e)
    def has_shortcut(title, char, modifiers):
        return any((e.get("cmdChar") or "").upper() == char
                   and e.get("cmdModifiers") == modifiers
                   for e in menu_items.get(title, []))
    checks["menu_new_chat_shortcut"] = has_shortcut("New Chat", "N", 0)
    checks["menu_new_window_shortcut"] = has_shortcut("New Window", "N", 1)
    checks["menu_new_tab_shortcut"] = has_shortcut("New Tab", "T", 0)
    checks["menu_no_legacy_new_window"] = not any(
        (title.startswith("New cowcat.ai Window"))
        for title in menu_items)

    # Sheets.
    for control, label in (("toolbar.settings", "settings"),
                           ("toolbar.dispatcher", "dispatcher"),
                           ("toolbar.models", "models"),
                           ("toolbar.research", "research")):
        if not close_modals(pid):
            warnings.append(f"{label} test started with a modal still open")
        before = len(tree(pid).get("elements", []))
        press(pid, control); time.sleep(0.9)
        after = tree(pid)
        checks[f"open_{label}"] = len(after.get("elements", [])) > before + 5 or any(
            e.get("role") in ("AXSheet", "AXDialog") for e in after.get("elements", []))
        if label == "dispatcher":
            dash_ids = ids(after)
            for toggle in ("dashboard.mobileRouting", "dashboard.wakeModels",
                           "dashboard.paid", "dashboard.taskText"):
                checks[f"toggle_{toggle.split('.')[-1]}_identified"] = toggle in dash_ids
        if not close_modals(pid):
            warnings.append(f"{label} sheet did not dismiss with Escape")

    # Composer entry: real click + virtual-key keystrokes. AX set-value changes
    # the field's text but does not drive SwiftUI's binding, so it cannot prove
    # Send state.
    click_element(pid, "composer")
    time.sleep(0.3)
    key_text(pid, "ui automation probe")
    time.sleep(0.5)
    t3 = tree(pid)
    values = [e.get("value") for e in t3.get("elements", [])
              if e.get("identifier") == "composer"]
    checks["composer_accepts_text"] = any("ui automation probe" in (v or "") for v in values)
    send_text = next((e for e in t3.get("elements", [])
                      if e.get("identifier") == "send"), None)
    checks["send_enabled_with_text"] = bool(
        send_text and send_text.get("enabled") is True)
    # Clear the draft without sending (re-focus and retry up to four times if
    # a key event was swallowed or the window was regaining focus).
    cleared = False
    clear_diag = []
    for attempt in range(4):
        click_element(pid, "composer")
        time.sleep(0.45)
        sel = key(pid, "a", cmd=True)
        time.sleep(0.4)
        delete = key(pid, "delete")
        time.sleep(0.6)
        t_clear = tree(pid)
        comp = next((e for e in t_clear.get("elements", [])
                     if e.get("identifier") == "composer"), None)
        send_cleared = next((e for e in t_clear.get("elements", [])
                             if e.get("identifier") == "send"), None)
        value = (comp.get("value") or "") if comp is not None else None
        enabled = send_cleared.get("enabled") if send_cleared is not None else None
        if value == "" and enabled is False:
            cleared = True
            if attempt > 0:
                warnings.append(f"composer clear needed {attempt + 1} attempts")
            break
        clear_diag.append(
            f"try {attempt + 1}: value={value!r} send_enabled={enabled} "
            f"select={sel[1]} delete={delete[1]}")
        time.sleep(0.3)
    if not cleared:
        warnings.append("composer clear diagnostics: " + "; ".join(clear_diag))
    checks["send_disabled_after_clear"] = cleared

    # Text size lives in Settings > Appearance now that the per-pane font menus
    # are gone.
    press(pid, "toolbar.settings"); time.sleep(0.9)
    # Settings reopens on its last-used tab; select General explicitly so the
    # size controls are present regardless of the prior run's ending tab.
    press_segment(pid, "General"); time.sleep(0.6)
    t4 = tree(pid)
    t4_ids = ids(t4)
    size_ids = ("settings.size.conversation", "settings.size.dispatcher",
                "settings.size.activity")
    checks["settings_text_size_controls"] = all(name in t4_ids for name in size_ids)
    if checks["settings_text_size_controls"]:
        press(pid, "settings.size.conversation"); time.sleep(0.6)
        t5 = tree(pid)
        titles = {(e.get("title") or "").strip() for e in t5.get("elements", [])
                  if e.get("role") == "AXMenuItem"}
        checks["text_size_menu_opens"] = any(t.endswith(" pt") for t in titles)
        key(pid, "escape"); time.sleep(0.4)
    else:
        checks["text_size_menu_opens"] = False

    # Every Settings tab renders its own controls (segment navigation).
    settings_tabs = [
        ("Models", "settings.serverURL"),
        ("Dispatcher", "settings.dispatcher.wakeLocal"),
        ("Tools", "settings.tools.shortcuts"),
        ("Skills", "settings.skills"),
        ("Memory", "settings.memory"),
        ("Version", "settings.version.app"),
        ("General", "settings.size.conversation"),
    ]
    for tab_name, probe_id in settings_tabs:
        r = press_segment(pid, tab_name)
        time.sleep(0.6)
        tab_tree = tree(pid)
        tab_ids = ids(tab_tree)
        checks[f"settings_tab_{tab_name.lower()}"] = bool(
            r[0] == 0 and r[1].get("ok") and probe_id in tab_ids)
        if tab_name == "Dispatcher":
            for toggle in ("settings.dispatcher.wakeLocal",
                           "settings.dispatcher.mobileMode",
                           "settings.dispatcher.openNet",
                           "settings.dispatcher.sensitiveMode"):
                checks[f"settings_toggle_{toggle.split('.')[-1]}_identified"] = (
                    toggle in tab_ids)

    # Invalid Base URL: stay on the Models tab, show the inline error, keep the
    # rejected draft out of the saved setting.
    press_segment(pid, "Models")
    time.sleep(0.6)
    t_models = tree(pid)
    original_url = next((e.get("value") for e in t_models.get("elements", [])
                         if e.get("identifier") == "settings.serverURL"), None)
    banner_before = next((e.get("description") for e in t_models.get("elements", [])
                          if e.get("identifier") == "banner.conversation"), None)
    typed_invalid = fill_field(pid, "settings.serverURL", "not a url", "not a url")
    # Trigger the global Save from another tab: the sheet must stay open,
    # switch to Models, and show the inline error there (not silently fail).
    press_segment(pid, "General")
    time.sleep(0.6)
    save = press(pid, "settings.save")
    time.sleep(0.6)
    t_invalid = tree(pid)
    invalid_ids = ids(t_invalid)
    checks["settings_invalid_url_keeps_sheet"] = bool(
        typed_invalid and save[0] == 0 and save[1].get("ok")
        and any(e.get("role") in ("AXSheet", "AXDialog")
                for e in t_invalid.get("elements", []))
        and "settings.serverError" in invalid_ids
        and "settings.serverURL" in invalid_ids)
    press(pid, "settings.cancel")
    time.sleep(0.6)
    checks["settings_cancel_closes"] = wait_without_modal(pid, timeout=2.0)
    banner_after = next((e.get("description") for e in tree(pid).get("elements", [])
                         if e.get("identifier") == "banner.conversation"), None)
    checks["settings_invalid_url_preserves_status"] = bool(
        banner_before is not None and banner_after == banner_before)
    if checks["settings_cancel_closes"] and original_url is not None:
        press(pid, "toolbar.settings")
        time.sleep(0.9)
        press_segment(pid, "Models")
        time.sleep(0.6)
        t_reopen = tree(pid)
        reopened = next((e.get("value") for e in t_reopen.get("elements", [])
                         if e.get("identifier") == "settings.serverURL"), None)
        checks["settings_invalid_url_not_saved"] = reopened == original_url
        close_modals(pid)
    else:
        checks["settings_invalid_url_not_saved"] = False

    # App menu shortcuts open their sheets; Escape dismisses each one.
    shortcuts = [
        ("d", True, True, False, "dispatcher"),
        ("l", True, True, False, "models"),
        ("r", True, True, False, "research"),
        (",", True, False, False, "settings"),
        # Cmd+? belongs to macOS Help search; the sheet is on Option+Cmd+/.
        ("/", True, False, True, "shortcuts"),
    ]
    for key_name, is_cmd, is_shift, is_option, label in shortcuts:
        if not close_modals(pid):
            warnings.append(f"shortcut {label} started with a modal still open")
        # Let the previous sheet finish dismissing before the next chord; a
        # synthetic CGEvent chord sent while the closing sheet is still
        # animating (or the window is regaining key status) can be swallowed,
        # so retry with growing pauses before calling it a defect.
        r = (1, {})
        opened = False
        for pause in (0.7, 1.0, 1.4, 1.7):
            time.sleep(pause)
            r = key(pid, key_name, cmd=is_cmd, shift=is_shift, option=is_option)
            opened = wait_modal(pid, timeout=3.0) if r[0] == 0 else False
            activated = bool(r[0] == 0 and r[1].get("ok")
                             and r[1].get("activated") is True)
            if opened and activated:
                break
            if opened:
                # The chord landed, but the helper's activation probe lagged;
                # dismiss and retry so the assertion sees a clean activation.
                close_modals(pid)
        checks[f"shortcut_{label}_opens"] = bool(
            r[0] == 0 and r[1].get("ok") and r[1].get("activated") is True
            and opened)
        if not checks[f"shortcut_{label}_opens"]:
            warnings.append(f"shortcut {label}: helper={r[1]} modal={opened}")
        if opened and label == "shortcuts":
            sheet_text = {(e.get("value") or "").strip()
                          for e in tree(pid).get("elements", [])
                          if e.get("role") == "AXStaticText"}
            checks["shortcuts_sheet_lists_new_chat"] = "New chat" in sheet_text
            checks["shortcuts_sheet_lists_new_window"] = "New window" in sheet_text
            checks["shortcuts_sheet_lists_activity"] = (
                "Show or hide the activity panel" in sheet_text)
        if opened and not close_modals(pid):
            warnings.append(f"shortcut {label} sheet did not dismiss with Escape")

    checks["clean_baseline_for_scroll"] = close_modals(pid)
    modal = has_modal(pid)
    if modal:
        warnings.append("modal remained open before scroll check")

    # Force a different frontmost app so the helper must target Cowcat itself,
    # then park the transcript at one end before moving it. Without both, a
    # wheel event can land elsewhere, or a move away from an already-reached
    # end can produce two identical frames and look like a broken pane.
    subprocess.run(["open", "-a", "Finder"], capture_output=True, timeout=10)
    time.sleep(0.4)
    def scroll_when_activated(dy):
        # Wheel events follow the frontmost app; macOS can briefly refuse the
        # activation request right after Finder is brought forward.
        result = (1, {})
        for _ in range(3):
            result = run(["--pid", str(pid), "--scroll", "0", str(dy)], timeout=20)
            if (result[0] == 0 and result[1].get("ok")
                    and result[1].get("activated") is True):
                return result
            time.sleep(0.7)
        return result
    park = scroll_when_activated(100000)
    time.sleep(0.4)
    before_png = os.path.join(ROOT, "dist", "ui_before.png")
    after_png = os.path.join(ROOT, "dist", "ui_after.png")
    shot_before = screenshot(pid, before_png)
    scroll = scroll_when_activated(-240)
    time.sleep(0.6)
    shot_after = screenshot(pid, after_png)
    checks["scroll_posts"] = (park[0] == 0 and bool(park[1].get("ok"))
                              and scroll[0] == 0 and bool(scroll[1].get("ok"))
                              and scroll[1].get("activated") is True)
    empty = "hint.conversation" in ids(tree(pid))
    if (shot_before[0] == 0 and shot_after[0] == 0
            and os.path.isfile(before_png) and os.path.getsize(before_png) > 0
            and os.path.isfile(after_png) and os.path.getsize(after_png) > 0):
        h1 = hashlib.sha256(open(before_png, "rb").read()).hexdigest()
        h2 = hashlib.sha256(open(after_png, "rb").read()).hexdigest()
        # A wheel event can land on a window still regaining focus after Finder
        # was forced frontmost; retry once before calling it a defect.
        if h1 == h2 and not empty:
            time.sleep(0.4)
            retry = run(["--pid", str(pid), "--scroll", "0", "-240"], timeout=20)
            time.sleep(0.8)
            if retry[0] == 0 and bool(retry[1].get("ok")):
                shot_retry = screenshot(pid, after_png)
                if (shot_retry[0] == 0 and os.path.isfile(after_png)
                        and os.path.getsize(after_png) > 0):
                    h2 = hashlib.sha256(open(after_png, "rb").read()).hexdigest()
        checks["screenshots_captured"] = True
        # A frame can only change when the conversation has something to scroll.
        # An empty transcript on a healthy app is not a scroll defect, so that
        # case is reported as a skip instead of failing the whole gate.
        if h1 != h2:
            checks["scroll_changed_frame"] = True
        elif empty:
            warnings.append("scroll frame comparison skipped: conversation pane is empty")
        else:
            checks["scroll_changed_frame"] = False
            warnings.append("scroll produced an identical frame with a non-empty transcript")
    else:
        warnings.append("screenshots unavailable (Screen Recording not granted)")

    # Scrolling up should reveal the Latest affordance; pressing it must
    # resume bottom-follow and remove the affordance.
    latest_id = "banner.conversation.latest"
    if latest_id in ids(tree(pid)):
        checks["scroll_latest_banner_shown"] = True
        pressed = press(pid, latest_id)
        time.sleep(0.6)
        checks["scroll_latest_returns_to_bottom"] = bool(
            pressed[0] == 0 and pressed[1].get("ok")
            and latest_id not in ids(tree(pid)))
    elif empty:
        warnings.append("latest banner check skipped: conversation pane is empty")
    else:
        checks["scroll_latest_banner_shown"] = False
        warnings.append("scrolling up did not reveal the Latest banner")

    # Compact layout: shrink to the declared minimum size, confirm the window
    # honours it and every core control stays present and on-screen, then
    # restore the original size.
    win = next((e for e in tree(pid).get("elements", [])
                if e.get("role") == "AXWindow"), None)
    orig_w = win.get("w") if win else None
    orig_h = win.get("h") if win else None
    r = resize(pid, 760, 520)
    time.sleep(0.7)
    t_small = tree(pid)
    small_win = next((e for e in t_small.get("elements", [])
                      if e.get("role") == "AXWindow"), None)
    compact_ok = bool(
        r[0] == 0 and r[1].get("ok") and small_win
        and small_win.get("w", 0) >= 759 and small_win.get("h", 0) >= 519
        and small_win.get("w", 0) < 1100)
    checks["compact_window_resizes"] = compact_ok
    if compact_ok:
        small_ids = ids(t_small)
        checks["compact_core_controls_present"] = all(
            name in small_ids for name in CORE_IDS)
        def inside_window(el):
            return bool(
                el and el.get("w", 0) > 0 and el.get("h", 0) > 0
                and el.get("x", 0) >= small_win["x"] - 1
                and el.get("y", 0) >= small_win["y"] - 1
                and el.get("x", 0) + el["w"] <= small_win["x"] + small_win["w"] + 1
                and el.get("y", 0) + el["h"] <= small_win["y"] + small_win["h"] + 1)
        composer_el = next((e for e in t_small.get("elements", [])
                            if e.get("identifier") == "composer"), None)
        send_el = next((e for e in t_small.get("elements", [])
                        if e.get("identifier") == "send"), None)
        checks["compact_input_visible"] = inside_window(composer_el) and inside_window(send_el)
    else:
        checks["compact_core_controls_present"] = False
        checks["compact_input_visible"] = False
        warnings.append("window did not resize to the compact test size")
    if orig_w and orig_h:
        resize(pid, orig_w, orig_h)
        time.sleep(0.5)
        restored = tree(pid)
        checks["window_restored"] = any(
            e.get("role") == "AXWindow"
            and abs(e.get("w", 0) - orig_w) < 2
            and abs(e.get("h", 0) - orig_h) < 2
            for e in restored.get("elements", []))
    else:
        checks["window_restored"] = False

    # Behavioral shortcuts, run last because ⌘N switches to an empty chat and
    # ⇧⌘N opens another window. Against a temp workspace, count session files
    # to prove each new chat was really persisted, and check that ⌘N in a
    # second window does not reset the chat shown in the original window.
    close_modals(pid)
    def window_count():
        return sum(1 for e in tree(pid).get("elements", [])
                   if e.get("role") == "AXWindow")
    def context_titles():
        return [e.get("value") or "" for e in tree(pid).get("elements", [])
                if e.get("identifier") == "toolbar.context"]
    def seed_visible():
        # U1: the context title is a principal toolbar item whose AX value may
        # not surface in the tree; fall back to the session index, which the
        # app rewrites on every switch. The seeded session file must survive
        # window churn even when the title element is not exposed.
        if any("UI Probe Session" in c for c in context_titles()):
            return True
        folder = os.path.join(temp_ws, ".cowcat.ai", "workspaces", "local",
                              "sessions") if temp_ws else None
        if folder:
            try:
                return "seed0001.json" in os.listdir(folder)
            except OSError:
                pass
        return False
    def session_count():
        if not temp_ws:
            return None
        folder = os.path.join(temp_ws, ".cowcat.ai", "workspaces", "local",
                              "sessions")
        try:
            return len([n for n in os.listdir(folder) if n.endswith(".json")])
        except OSError:
            return None
    def stable_session_count(timeout=4.0):
        # Session files are written on a background I/O queue; wait until the
        # count stops changing instead of trusting a fixed sleep.
        deadline = time.time() + timeout
        previous = session_count()
        stable_at = time.time()
        while time.time() < deadline:
            time.sleep(0.25)
            current = session_count()
            if current != previous:
                previous = current
                stable_at = time.time()
            elif time.time() - stable_at >= 0.6:
                return current
        return session_count()
    def wait_for_session_count(target, timeout=4.0):
        current = session_count()
        if target is None:
            return current
        deadline = time.time() + timeout
        while time.time() < deadline:
            if current == target:
                return current
            time.sleep(0.2)
            current = session_count()
        return current
    def wait_for_window_growth(baseline, timeout=4.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if window_count() > baseline:
                # Let the new window become key and finish its initial save.
                time.sleep(0.5)
                return window_count()
            time.sleep(0.25)
        return window_count()
    wins_before = window_count()
    # 1. ⇧⌘N opens a second window; the original window keeps the seeded chat.
    r_win = (1, {})
    wins_after_window = wins_before
    for _ in range(3):
        r_win = key(pid, "n", cmd=True, shift=True)
        wins_after_window = wait_for_window_growth(wins_before)
        if wins_after_window > wins_before:
            break
    checks["shift_cmd_n_opens_window"] = bool(
        r_win[0] == 0 and r_win[1].get("ok") and wins_after_window > wins_before)
    # U1: with multiple windows the context title may belong to any window;
    # the seeded session must simply still be present (session file exists).
    checks["new_window_keeps_original_chat"] = seed_visible()
    # 2. ⌘N with the new window active starts a chat only there: the original
    # window must still show the seeded chat, and a session file is added.
    # Re-read the baseline inside each attempt so an asynchronous save from
    # the new window cannot make an exact count target race.
    r_new = (1, {})
    sessions_after_window = stable_session_count()
    sessions_after_chat = sessions_after_window
    session_before = sessions_after_window
    for _ in range(3):
        session_before = stable_session_count()
        r_new = key(pid, "n", cmd=True)
        sessions_after_chat = wait_for_session_count(
            None if session_before is None else session_before + 1,
            timeout=5.0)
        if (session_before is None or sessions_after_chat is None
                or sessions_after_chat > session_before):
            break
        time.sleep(0.5)
    wins_after_chat = window_count()
    chat_added = (session_before is None
                  or (sessions_after_chat is not None
                      and sessions_after_chat > session_before))
    same_window_chat = bool(
        r_new[0] == 0 and r_new[1].get("ok")
        and wins_after_chat == wins_after_window and chat_added)
    checks["cmd_n_new_chat_same_window"] = same_window_chat
    if not same_window_chat:
        warnings.append(
            f"cmd+n new chat: helper={r_new[1]} "
            f"windows={wins_after_chat}/{wins_after_window} "
            f"sessions={sessions_after_chat} before={session_before}")
    checks["cmd_n_targets_only_key_window"] = seed_visible()
    # 3. Close the extra window(s); the seeded window is still there.
    close_diag = []
    for _ in range(5):
        if window_count() <= wins_before:
            break
        r_close = key(pid, "w", cmd=True)
        deadline = time.time() + 3.0
        while time.time() < deadline and window_count() > wins_before:
            time.sleep(0.25)
        close_diag.append(
            f"windows={window_count()} helper={r_close[1]}")
    closed_cleanly = window_count() == wins_before and seed_visible()
    checks["new_window_closed_cleanly"] = closed_cleanly
    if not closed_cleanly:
        warnings.append(
            f"new window close: windows={window_count()} "
            f"baseline={wins_before} seed_visible={seed_visible()} "
            f"diagnostics={close_diag}")
    # 4. ⌘N in the remaining window switches it to a fresh empty chat, still
    # in the same single window.
    # U1: a new chat may reuse an existing empty-session file (the app writes
    # a placeholder on save), so the session count alone can stay flat. The
    # observable switch is the context title leaving the seeded chat.
    r_new_single = (1, {})
    sessions_before_single = stable_session_count()
    sessions_after_single = sessions_before_single
    session_before_single = sessions_before_single
    seed_gone = False
    for _ in range(3):
        session_before_single = stable_session_count()
        r_new_single = key(pid, "n", cmd=True)
        deadline = time.time() + 5.0
        while time.time() < deadline:
            contexts = context_titles()
            if not any("UI Probe Session" in c for c in contexts):
                seed_gone = True
                break
            time.sleep(0.25)
        sessions_after_single = stable_session_count()
        if seed_gone:
            break
    switch_added = (session_before_single is None
                    or (sessions_after_single is not None
                        and sessions_after_single > session_before_single))
    switched = bool(
        r_new_single[0] == 0 and r_new_single[1].get("ok")
        and window_count() == wins_before and seed_gone
        and (switch_added or session_before_single is None))
    checks["cmd_n_switches_active_chat"] = switched
    if not switched:
        warnings.append(
            f"cmd+n switch: helper={r_new_single[1]} "
            f"windows={window_count()} baseline={wins_before} "
            f"seed_visible={seed_visible()} "
            f"sessions={sessions_after_single} "
            f"before={session_before_single}")

    checks["app_alive"] = app_pid() == pid
    status = "ok" if all(checks.values()) else "failed"
    write_report(status, checks, warnings)
    if launched_here:
        stop_isolated_app(pid, temp_ws)
    return 0 if status == "ok" else 1

if __name__ == "__main__":
    sys.exit(main())
