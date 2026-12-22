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
    "appbar.research", "appbar.dispatcher", "appbar.models",
    "appbar.settings", "composer", "send", "banner.conversation",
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
    if not pid:
        subprocess.run(["open", "-n", os.path.join(ROOT, "cowcat.ai.app")])
        time.sleep(2)
        pid = app_pid()
    if not pid:
        write_report("failed", {}, [], "cowcat.ai checkout bundle is not running")
        return 1

    checks, warnings = {}, []
    # Start from a clean modal baseline; global key events target this process.
    close_modals(pid)
    t = tree(pid)
    found = ids(t)
    checks["ax_window"] = any(e.get("role") == "AXWindow" for e in t.get("elements", []))
    for name in CORE_IDS:
        checks[f"has_{name}"] = name in found
    send_empty = next((e for e in t.get("elements", [])
                       if e.get("identifier") == "send"), None)
    checks["send_disabled_when_empty"] = bool(
        send_empty and send_empty.get("enabled") is False)
    if not all(checks.values()):
        warnings.append("core controls missing; UI may still be loading")

    # Sheets.
    for control, label in (("appbar.settings", "settings"),
                           ("appbar.dispatcher", "dispatcher"),
                           ("appbar.models", "models"),
                           ("appbar.research", "research")):
        if not close_modals(pid):
            warnings.append(f"{label} test started with a modal still open")
        before = len(tree(pid).get("elements", []))
        press(pid, control); time.sleep(0.9)
        after = tree(pid)
        checks[f"open_{label}"] = len(after.get("elements", [])) > before + 5 or any(
            e.get("role") in ("AXSheet", "AXDialog") for e in after.get("elements", []))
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
    # Clear the draft without sending (re-focus and retry once if a key event
    # was swallowed while the Send button changed state).
    cleared = False
    for _ in range(2):
        click_element(pid, "composer")
        time.sleep(0.3)
        key(pid, "a", cmd=True)
        time.sleep(0.35)
        key(pid, "delete")
        time.sleep(0.5)
        t_clear = tree(pid)
        comp = next((e for e in t_clear.get("elements", [])
                     if e.get("identifier") == "composer"), None)
        send_cleared = next((e for e in t_clear.get("elements", [])
                             if e.get("identifier") == "send"), None)
        if (comp is not None and (comp.get("value") or "") == ""
                and send_cleared is not None
                and send_cleared.get("enabled") is False):
            cleared = True
            break
    checks["send_disabled_after_clear"] = cleared

    # Text size lives in Settings > Appearance now that the per-pane font menus
    # are gone.
    press(pid, "appbar.settings"); time.sleep(0.9)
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
        checks[f"settings_tab_{tab_name.lower()}"] = bool(
            r[0] == 0 and r[1].get("ok") and probe_id in ids(tree(pid)))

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
        press(pid, "appbar.settings")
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
        # chord sent mid-animation can be swallowed by the closing window.
        time.sleep(0.5)
        r = key(pid, key_name, cmd=is_cmd, shift=is_shift, option=is_option)
        opened = wait_modal(pid, timeout=4.0) if r[0] == 0 else False
        if not opened:
            time.sleep(0.8)
            r = key(pid, key_name, cmd=is_cmd, shift=is_shift, option=is_option)
            opened = wait_modal(pid, timeout=4.0) if r[0] == 0 else False
        checks[f"shortcut_{label}_opens"] = bool(
            r[0] == 0 and r[1].get("ok") and r[1].get("activated") is True
            and opened)
        if not checks[f"shortcut_{label}_opens"]:
            warnings.append(f"shortcut {label}: helper={r[1]} modal={opened}")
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
    park = run(["--pid", str(pid), "--scroll", "0", "100000"], timeout=20)
    time.sleep(0.4)
    before_png = os.path.join(ROOT, "dist", "ui_before.png")
    after_png = os.path.join(ROOT, "dist", "ui_after.png")
    shot_before = screenshot(pid, before_png)
    scroll = run(["--pid", str(pid), "--scroll", "0", "-240"], timeout=20)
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

    checks["app_alive"] = app_pid() == pid
    status = "ok" if all(checks.values()) else "failed"
    write_report(status, checks, warnings)
    return 0 if status == "ok" else 1

if __name__ == "__main__":
    sys.exit(main())
