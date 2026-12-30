import AppKit
import ApplicationServices

func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
}
func str(_ v: CFTypeRef?) -> String? { v as? String }
func bool(_ v: CFTypeRef?) -> Bool? { (v as? NSNumber)?.boolValue }
func pointAttr(_ v: CFTypeRef?) -> CGPoint? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    let ax = v as! AXValue
    guard AXValueGetType(ax) == .cgPoint else { return nil }
    var p = CGPoint.zero
    AXValueGetValue(ax, .cgPoint, &p)
    return p
}
func sizeAttr(_ v: CFTypeRef?) -> CGSize? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    let ax = v as! AXValue
    guard AXValueGetType(ax) == .cgSize else { return nil }
    var s = CGSize.zero
    AXValueGetValue(ax, .cgSize, &s)
    return s
}
func actionNames(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(el, &names) == .success,
          let list = names as? [String] else { return [] }
    return list
}
func emit(_ object: [String: Any], code: Int32 = 0) -> Never {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    let text = String(data: data, encoding: .utf8)!
    print(text)
    // When launched via LaunchServices (as AXHelper.app), stdout is not captured;
    // write the same JSON to --out so the harness can read the result.
    let argv = CommandLine.arguments
    if let i = argv.firstIndex(of: "--out"), i + 1 < argv.count {
        try? text.write(toFile: argv[i + 1], atomically: true, encoding: .utf8)
    }
    exit(code)
}
func walk(_ el: AXUIElement, depth: Int, out: inout [[String: Any]]) {
    if out.count > 3000 || depth > 12 { return }
    var d: [String: Any] = [:]
    d["role"] = str(attr(el, kAXRoleAttribute)) ?? ""
    d["subrole"] = str(attr(el, kAXSubroleAttribute)) ?? ""
    d["title"] = str(attr(el, kAXTitleAttribute)) ?? ""
    d["description"] = str(attr(el, kAXDescriptionAttribute)) ?? ""
    d["identifier"] = str(attr(el, kAXIdentifierAttribute)) ?? ""
    // Toggles/checkboxes expose AXValue as NSNumber (1/0), not a string;
    // keeping the numeric state lets the UI gate assert switch positions.
    let rawValue = attr(el, kAXValueAttribute)
    if let text = rawValue as? String {
        d["value"] = text
    } else if let number = rawValue as? NSNumber {
        d["value"] = number.stringValue
    } else if let attributed = rawValue as? NSAttributedString {
        d["value"] = attributed.string
    } else {
        d["value"] = ""
    }
    d["enabled"] = bool(attr(el, kAXEnabledAttribute)) ?? true
    d["focused"] = bool(attr(el, kAXFocusedAttribute)) ?? false
    // Menu items expose their key equivalent as attribute pairs. Without
    // these the UI suite could only see the title, not whether ⌘N is really
    // bound to New Chat or whether SwiftUI's default New Window still owns it.
    if (d["role"] as? String) == "AXMenuItem" {
        d["cmdChar"] = str(attr(el, kAXMenuItemCmdCharAttribute)) ?? ""
        d["cmdModifiers"] = (attr(el, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue ?? 0
    }
    // A split pane can report an infinite frame; JSONSerialization throws on
    // that and the whole tree is lost. Record what is finite, never crash.
    func finite(_ v: CGFloat) -> Double? {
        let d = Double(v)
        return d.isFinite ? d : nil
    }
    if let p = pointAttr(attr(el, kAXPositionAttribute)) {
        if let x = finite(p.x) { d["x"] = x }
        if let y = finite(p.y) { d["y"] = y }
    }
    if let s = sizeAttr(attr(el, kAXSizeAttribute)) {
        if let w = finite(s.width) { d["w"] = w }
        if let h = finite(s.height) { d["h"] = h }
    }
    let actions = actionNames(el)
    if !actions.isEmpty { d["actions"] = actions }
    out.append(d)
    if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children { walk(child, depth: depth + 1, out: &out) }
    }
}
func find(_ el: AXUIElement, _ query: String, depth: Int = 0) -> AXUIElement? {
    if depth > 12 { return nil }
    let id = str(attr(el, kAXIdentifierAttribute)) ?? ""
    let title = str(attr(el, kAXTitleAttribute)) ?? ""
    let desc = str(attr(el, kAXDescriptionAttribute)) ?? ""
    if id == query || title.caseInsensitiveCompare(query) == .orderedSame
        || desc.caseInsensitiveCompare(query) == .orderedSame {
        return el
    }
    if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children {
            if let hit = find(child, query, depth: depth + 1) { return hit }
        }
    }
    return nil
}
func appPID(_ explicit: pid_t?) -> pid_t? {
    if let explicit { return explicit }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "ai.cowcat.app")
    if let app = apps.first { return app.processIdentifier }
    let all = NSWorkspace.shared.runningApplications.filter {
        ($0.localizedName ?? "").lowercased().contains("cowcat.ai")
    }
    return all.first?.processIdentifier
}
func mainWindow(_ app: AXUIElement) -> AXUIElement? {
    var best: AXUIElement?
    var bestArea: CGFloat = 0
    for key in [kAXWindowsAttribute, kAXChildrenAttribute] {
        guard let list = attr(app, key) as? [AXUIElement] else { continue }
        for el in list {
            guard (str(attr(el, kAXRoleAttribute)) ?? "") == "AXWindow" else { continue }
            let s = sizeAttr(attr(el, kAXSizeAttribute))
            let area = (s?.width ?? 0) * (s?.height ?? 0)
            if best == nil || area > bestArea { best = el; bestArea = area }
        }
        if best != nil { break }
    }
    return best
}
func findSegment(_ el: AXUIElement, _ query: String, depth: Int = 0) -> AXUIElement? {
    if depth > 12 { return nil }
    let role = str(attr(el, kAXRoleAttribute)) ?? ""
    let subrole = str(attr(el, kAXSubroleAttribute)) ?? ""
    let title = str(attr(el, kAXTitleAttribute)) ?? ""
    let desc = str(attr(el, kAXDescriptionAttribute)) ?? ""
    if role == "AXRadioButton" && subrole == "AXSegment"
        && (title.caseInsensitiveCompare(query) == .orderedSame
            || desc.caseInsensitiveCompare(query) == .orderedSame) {
        return el
    }
    if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children {
            if let hit = findSegment(child, query, depth: depth + 1) { return hit }
        }
    }
    return nil
}
func windowID(pid: pid_t) -> CGWindowID? {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                          kCGNullWindowID) as? [[String: Any]] ?? []
    var bestID: CGWindowID = 0
    var bestArea: CGFloat = 0
    for w in info {
        guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
              (w[kCGWindowLayer as String] as? Int) == 0,
              let number = w[kCGWindowNumber as String] as? CGWindowID,
              let bounds = w[kCGWindowBounds as String] as? [String: Any],
              let width = bounds["Width"] as? CGFloat,
              let height = bounds["Height"] as? CGFloat else { continue }
        let area = width * height
        if area > bestArea { bestArea = area; bestID = number }
    }
    return bestID == 0 ? nil : bestID
}
func focusedWindow(_ app: AXUIElement) -> AXUIElement? {
    guard let value = attr(app, kAXFocusedWindowAttribute) else { return nil }
    return value as! AXUIElement
}
func namedWindow(_ app: AXUIElement, identifier: String) -> AXUIElement? {
    for key in [kAXWindowsAttribute, kAXChildrenAttribute] {
        guard let list = attr(app, key) as? [AXUIElement] else { continue }
        for window in list where str(attr(window, kAXRoleAttribute)) == "AXWindow" {
            if str(attr(window, kAXIdentifierAttribute)) == identifier { return window }
        }
    }
    return nil
}
func targetWindow(_ app: AXUIElement, identifier: String?) -> AXUIElement? {
    if let identifier { return namedWindow(app, identifier: identifier) }
    return mainWindow(app)
}
struct CGWindowMatch {
    let id: CGWindowID
    let bounds: CGRect
    let score: CGFloat
}
/// Match the requested AX window to the CG window that screencapture needs.
/// Window number is not shared by the two APIs, but owner, layer and frame are.
/// Never fall back to another window when an explicit target was requested.
func matchWindow(pid: pid_t, target: AXUIElement) -> CGWindowMatch? {
    guard let position = pointAttr(attr(target, kAXPositionAttribute)),
          let size = sizeAttr(attr(target, kAXSizeAttribute)) else { return nil }
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                          kCGNullWindowID) as? [[String: Any]] ?? []
    var best: CGWindowMatch?
    for window in info {
        guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
              (window[kCGWindowLayer as String] as? Int) == 0,
              let number = window[kCGWindowNumber as String] as? CGWindowID,
              let bounds = window[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? CGFloat, let y = bounds["Y"] as? CGFloat,
              let width = bounds["Width"] as? CGFloat,
              let height = bounds["Height"] as? CGFloat else { continue }
        let rect = CGRect(x: x, y: y, width: width, height: height)
        let score = abs(x - position.x) + abs(y - position.y)
            + abs(width - size.width) + abs(height - size.height)
        if best == nil || score < best!.score {
            best = CGWindowMatch(id: number, bounds: rect, score: score)
        }
    }
    // AX and CG normally agree exactly. Allow only small rounding differences;
    // a distant largest-window match is a capture error, not a usable fallback.
    guard let best, best.score <= 8 else { return nil }
    return best
}
func activate(_ pid: pid_t) -> Bool {
    guard let running = NSRunningApplication(processIdentifier: pid) else { return false }
    // activateIgnoringOtherApps matters for tests: after another app (Finder)
    // is made frontmost, macOS 14 cooperative activation can refuse a plain
    // activate request, leaving key/wheel events in the wrong app.
    return running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
}
/// Bring the app to the front and wait until it really is frontmost; input
/// events posted during the activation transition can land in the old app.
/// A single `activate` request can be refused or dropped while another app is
/// handing off focus (or right after a sheet closes), so keep re-requesting
/// until the app is frontmost and stays there for a beat.
func activateAndWait(_ pid: pid_t, timeout: Double = 5.0) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    var requested = false
    while Date() < deadline {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            // Confirm focus holds for a beat; a transition can bounce back.
            usleep(120_000)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
        }
        requested = activate(pid) || requested
        usleep(150_000)
    }
    usleep(80_000)
    return requested
        && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
}
/// Retry activation until the target is truly frontmost. Callers must not
/// post input events when this fails: the events would land in another app.
func ensureFrontmost(_ pid: pid_t, attempts: Int = 3) -> Bool {
    for _ in 0..<attempts {
        if activateAndWait(pid, timeout: 3.0) { return true }
        usleep(150_000)
    }
    return false
}
func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
    let source = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)!
    down.flags = flags
    let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)!
    up.flags = flags
    down.post(tap: .cghidEventTap)
    // Give the app a beat between keyDown and keyUp: menu key equivalents
    // (Cmd+A and friends) can be dropped when both arrive in the same tick.
    usleep(30_000)
    up.post(tap: .cghidEventTap)
}
func keyCode(_ name: String) -> CGKeyCode? {
    switch name.lowercased() {
    case "escape", "esc": return 53
    case "return", "enter": return 36
    case "tab": return 48
    case "space", " ": return 49
    case "delete", "backspace": return 51
    case "forwarddelete": return 117
    case "left": return 123
    case "right": return 124
    case "down": return 125
    case "up": return 126
    // ANSI virtual key codes for letters, digits and punctuation so app
    // shortcuts (Cmd+Shift+D/L/R, Cmd+,) can be driven by name.
    case "a": return 0
    case "s": return 1
    case "d": return 2
    case "f": return 3
    case "h": return 4
    case "g": return 5
    case "z": return 6
    case "x": return 7
    case "c": return 8
    case "v": return 9
    case "b": return 11
    case "q": return 12
    case "w": return 13
    case "e": return 14
    case "r": return 15
    case "y": return 16
    case "t": return 17
    case "1": return 18
    case "2": return 19
    case "3": return 20
    case "4": return 21
    case "6": return 22
    case "5": return 23
    case "=": return 24
    case "9": return 25
    case "7": return 26
    case "-": return 27
    case "8": return 28
    case "0": return 29
    case "]": return 30
    case "o": return 31
    case "u": return 32
    case "[": return 33
    case "i": return 34
    case "p": return 35
    case "l": return 37
    case "j": return 38
    case "'": return 39
    case "k": return 40
    case ";": return 41
    case "\\": return 42
    case ",": return 43
    case "/": return 44
    case "n": return 45
    case "m": return 46
    case ".": return 47
    case "`": return 50
    default: return nil
    }
}

/// Popup buttons and menu-style Pickers expose a value but no useful title;
/// find them by identifier, description, title or current value.
func findPopup(_ el: AXUIElement, query: String, depth: Int = 0) -> AXUIElement? {
    if depth > 12 { return nil }
    let role = str(attr(el, kAXRoleAttribute)) ?? ""
    if role == "AXPopUpButton" || role == "AXMenuButton" {
        let id = str(attr(el, kAXIdentifierAttribute)) ?? ""
        let title = str(attr(el, kAXTitleAttribute)) ?? ""
        let desc = str(attr(el, kAXDescriptionAttribute)) ?? ""
        let value = str(attr(el, kAXValueAttribute)) ?? ""
        if id == query || title.caseInsensitiveCompare(query) == .orderedSame
            || desc.caseInsensitiveCompare(query) == .orderedSame
            || value.caseInsensitiveCompare(query) == .orderedSame {
            return el
        }
    }
    if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children {
            if let hit = findPopup(child, query: query, depth: depth + 1) { return hit }
        }
    }
    return nil
}
func collectMenuItems(_ el: AXUIElement, depth: Int = 0, out: inout [AXUIElement]) {
    if depth > 14 || out.count > 4000 { return }
    if (str(attr(el, kAXRoleAttribute)) ?? "") == "AXMenuItem" { out.append(el) }
    if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children { collectMenuItems(child, depth: depth + 1, out: &out) }
    }
}
func visibleMenuItem(_ app: AXUIElement, title: String) -> AXUIElement? {
    var items: [AXUIElement] = []
    collectMenuItems(app, out: &items)
    let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    for item in items {
        let t = (str(attr(item, kAXTitleAttribute)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased() != wanted { continue }
        if !(bool(attr(item, kAXEnabledAttribute)) ?? true) { continue }
        let s = sizeAttr(attr(item, kAXSizeAttribute))
        let p = pointAttr(attr(item, kAXPositionAttribute))
        if (s?.width ?? 0) > 0 && (s?.height ?? 0) > 0
            && (p?.x ?? 0) > 0 && (p?.y ?? 1440) < 1400 {
            return item
        }
    }
    return nil
}

let args = CommandLine.arguments
let prompt = args.contains("--prompt")
if args.contains("--trust") {
    if prompt {
        // Request Accessibility alone. Screen Recording is asked separately so
        // that a run that only needs AX never triggers a second system prompt;
        // the orchestrator opts into it with --ask-screen right before it would
        // take a screenshot.
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if args.contains("--ask-screen") {
            _ = CGRequestScreenCaptureAccess()
        }
    }
    emit(["ax": AXIsProcessTrusted(),
          "screen": CGPreflightScreenCaptureAccess()])
}
var pidArg: pid_t?
if let i = args.firstIndex(of: "--pid"), i + 1 < args.count {
    pidArg = pid_t(args[i + 1])
}
var windowArg: String?
if let i = args.firstIndex(of: "--window"), i + 1 < args.count {
    windowArg = args[i + 1]
}
guard let pid = appPID(pidArg) else { emit(["error": "app_not_running"], code: 2) }
let app = AXUIElementCreateApplication(pid)
if args.contains("--json") {
    var elements: [[String: Any]] = []
    walk(app, depth: 0, out: &elements)
    emit(["pid": pid, "count": elements.count, "elements": elements])
}
if let i = args.firstIndex(of: "--press"), i + 1 < args.count {
    let query = args[i + 1]
    guard let el = find(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
    emit(["ok": err == .success, "query": query, "error": err.rawValue], code: err == .success ? 0 : 1)
}
if let i = args.firstIndex(of: "--select"), i + 2 < args.count {
    let query = args[i + 1], item = args[i + 2]
    guard let pop = findPopup(app, query: query) else {
        emit(["ok": false, "error": "not_found", "query": query], code: 1)
    }
    let activated = activateAndWait(pid)
    _ = AXUIElementSetAttributeValue(pop, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    usleep(120_000)
    // AXPress focuses a SwiftUI menu Picker but does not always open it; a
    // Space on the focused control reliably opens the item list.
    _ = AXUIElementPerformAction(pop, kAXPressAction as CFString)
    usleep(300_000)
    var target = visibleMenuItem(app, title: item)
    if target == nil {
        postKey(49)
        usleep(400_000)
        target = visibleMenuItem(app, title: item)
    }
    guard let target else {
        postKey(53)
        emit(["ok": false, "error": "item_not_found", "query": query, "item": item,
              "activated": activated], code: 1)
    }
    let err = AXUIElementPerformAction(target, kAXPressAction as CFString)
    usleep(300_000)
    let now = str(attr(pop, kAXValueAttribute)) ?? ""
    let ok = (err == .success && now.caseInsensitiveCompare(item) == .orderedSame)
        || now.caseInsensitiveCompare(item) == .orderedSame
    emit(["ok": ok, "query": query, "item": item, "value": now,
          "activated": activated, "error": err.rawValue])
}
if let i = args.firstIndex(of: "--press-segment"), i + 1 < args.count {
    let query = args[i + 1]
    guard let el = findSegment(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
    emit(["ok": err == .success, "query": query, "error": err.rawValue], code: err == .success ? 0 : 1)
}
if let i = args.firstIndex(of: "--press-role"), i + 2 < args.count {
    let role = args[i + 1], query = args[i + 2]
    func matchRole(_ el: AXUIElement, _ depth: Int = 0) -> AXUIElement? {
        if depth > 12 { return nil }
        if (str(attr(el, kAXRoleAttribute)) ?? "") == role {
            let id = str(attr(el, kAXIdentifierAttribute)) ?? ""
            let title = str(attr(el, kAXTitleAttribute)) ?? ""
            let desc = str(attr(el, kAXDescriptionAttribute)) ?? ""
            if id == query || title.caseInsensitiveCompare(query) == .orderedSame
                || desc.caseInsensitiveCompare(query) == .orderedSame {
                return el
            }
        }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            for child in children {
                if let hit = matchRole(child, depth + 1) { return hit }
            }
        }
        return nil
    }
    guard let el = matchRole(app) else {
        emit(["ok": false, "error": "not_found", "role": role, "query": query], code: 1)
    }
    let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
    emit(["ok": err == .success, "role": role, "query": query, "error": err.rawValue],
         code: err == .success ? 0 : 1)
}
if let i = args.firstIndex(of: "--increment"), i + 1 < args.count {
    let query = args[i + 1]
    guard let el = find(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    let err = AXUIElementPerformAction(el, "AXIncrement" as CFString)
    usleep(120_000)
    emit(["ok": err == .success, "query": query, "error": err.rawValue,
          "value": str(attr(el, kAXValueAttribute)) ?? ""])
}
if let i = args.firstIndex(of: "--decrement"), i + 1 < args.count {
    let query = args[i + 1]
    guard let el = find(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    let err = AXUIElementPerformAction(el, "AXDecrement" as CFString)
    usleep(120_000)
    emit(["ok": err == .success, "query": query, "error": err.rawValue,
          "value": str(attr(el, kAXValueAttribute)) ?? ""])
}
if let i = args.firstIndex(of: "--focus"), i + 1 < args.count {
    let query = args[i + 1]
    guard let el = find(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    _ = activateAndWait(pid)
    let err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    usleep(120_000)
    let focused = bool(attr(el, kAXFocusedAttribute)) ?? false
    emit(["ok": err == .success, "focused": focused, "query": query, "error": err.rawValue],
         code: (err == .success && focused) ? 0 : 1)
}
if let i = args.firstIndex(of: "--click-element"), i + 1 < args.count {
    let query = args[i + 1]
    guard let el = find(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    guard let p = pointAttr(attr(el, kAXPositionAttribute)),
          let s = sizeAttr(attr(el, kAXSizeAttribute)) else {
        emit(["ok": false, "error": "no_frame", "query": query], code: 1)
    }
    let point = CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
    guard ensureFrontmost(pid) else {
        emit(["ok": false, "query": query, "error": "not_activated"], code: 1)
    }
    CGWarpMouseCursorPosition(point)
    let source = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(60_000)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(120_000)
    let focused = bool(attr(el, kAXFocusedAttribute)) ?? false
    emit(["ok": true, "query": query, "x": point.x, "y": point.y, "focused": focused])
}
if let i = args.firstIndex(of: "--set-value"), i + 2 < args.count {
    let query = args[i + 1], value = args[i + 2]
    guard let el = find(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFString)
    emit(["ok": err == .success, "query": query, "error": err.rawValue], code: err == .success ? 0 : 1)
}
if let i = args.firstIndex(of: "--key"), i + 1 < args.count {
    guard let code = keyCode(args[i + 1]) else { emit(["ok": false, "error": "unknown_key"], code: 1) }
    var flags: CGEventFlags = []
    if args.contains("--cmd") { flags.insert(.maskCommand) }
    if args.contains("--shift") { flags.insert(.maskShift) }
    if args.contains("--option") || args.contains("--alt") { flags.insert(.maskAlternate) }
    if args.contains("--ctrl") || args.contains("--control") { flags.insert(.maskControl) }
    // Target keyboard events at the requested app, not whichever helper/app
    // happened to be frontmost when the event was posted. If activation never
    // succeeds, refuse to post rather than typing into the wrong app.
    let activated = ensureFrontmost(pid)
    if !activated {
        emit(["ok": false, "key": args[i + 1], "activated": false,
              "error": "not_activated"], code: 1)
    }
    postKey(code, flags: flags)
    emit(["ok": true, "key": args[i + 1], "activated": activated])
}
if let i = args.firstIndex(of: "--resize"), i + 2 < args.count,
   let width = Double(args[i + 1]), let height = Double(args[i + 2]) {
    guard let win = targetWindow(app, identifier: windowArg) else {
        emit(["ok": false, "error": "no_window", "window": windowArg ?? ""], code: 2)
    }
    let originalOrigin = pointAttr(attr(win, kAXPositionAttribute))
    var target = CGSize(width: width, height: height)
    guard let value = AXValueCreate(.cgSize, &target) else {
        emit(["ok": false, "error": "bad_size"], code: 2)
    }
    let err = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, value)
    usleep(250_000)
    // Resizing near the minimum can make AppKit recenter the window; put the
    // origin back when the caller asks so tests leave the layout untouched.
    if args.contains("--keep-origin"), let origin = originalOrigin {
        var restored = origin
        if let pv = AXValueCreate(.cgPoint, &restored) {
            _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv)
            usleep(150_000)
        }
    }
    let now = sizeAttr(attr(win, kAXSizeAttribute))
    emit(["ok": err == .success, "error": err.rawValue,
          "w": now.map { Double($0.width) } ?? 0,
          "h": now.map { Double($0.height) } ?? 0])
}
if let i = args.firstIndex(of: "--move"), i + 2 < args.count,
   let x = Double(args[i + 1]), let y = Double(args[i + 2]) {
    guard let win = targetWindow(app, identifier: windowArg) else {
        emit(["ok": false, "error": "no_window", "window": windowArg ?? ""], code: 2)
    }
    var origin = CGPoint(x: x, y: y)
    guard let value = AXValueCreate(.cgPoint, &origin) else {
        emit(["ok": false, "error": "bad_point"], code: 2)
    }
    let err = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, value)
    usleep(150_000)
    let now = pointAttr(attr(win, kAXPositionAttribute))
    emit(["ok": err == .success, "error": err.rawValue,
          "x": now.map { Double($0.x) } ?? 0,
          "y": now.map { Double($0.y) } ?? 0])
}
if args.contains("--activate") {
    // Wait until the app is actually frontmost; AXPress on SwiftUI Menus is
    // dropped while another app owns focus.
    let activated = ensureFrontmost(pid)
    emit(["ok": activated, "activated": activated, "pid": pid])
}
// Real mouse click at a screen point: SwiftUI fields take focus from a
// mouse-down, and an AX press cannot stand in for it.
if let i = args.firstIndex(of: "--click"), i + 2 < args.count {
    let point = CGPoint(x: Double(args[i + 1]) ?? 0, y: Double(args[i + 2]) ?? 0)
    guard ensureFrontmost(pid) else {
        emit(["ok": false, "error": "not_activated"], code: 1)
    }
    CGWarpMouseCursorPosition(point)
    let source = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(60_000)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    emit(["ok": true, "x": point.x, "y": point.y])
}
// ASCII text via virtual key codes. Unlike --type (a Unicode string event),
// this is delivered to modal sheet fields as normal keyDown/keyUp pairs.
if let i = args.firstIndex(of: "--keys"), i + 1 < args.count {
    let text = args[i + 1]
    guard ensureFrontmost(pid) else {
        emit(["ok": false, "error": "not_activated"], code: 1)
    }
    let source = CGEventSource(stateID: .hidSystemState)
    // Shifted punctuation needs the unshifted virtual key plus Shift; without
    // this map underscores, colons and parentheses were silently dropped.
    let shifted: [Character: String] = [
        "_": "-", "+": "=", ":": ";", "\"": "'", "<": ",", ">": ".",
        "?": "/", "{": "[", "}": "]", "|": "\\", "!": "1", "@": "2",
        "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
        "(": "9", ")": "0", "~": "`",
    ]
    var sent = 0
    for ch in text {
        var flags: CGEventFlags = []
        var keyName = String(ch).lowercased()
        if let base = shifted[ch] {
            keyName = base
            flags.insert(.maskShift)
        } else if ch.isUppercase {
            flags.insert(.maskShift)
        }
        guard let code = keyCode(keyName) else { continue }
        let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)!
        down.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(8_000)
        let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)!
        up.flags = flags
        up.post(tap: .cghidEventTap)
        sent += 1
        usleep(12_000)
    }
    emit(["ok": true, "keys": sent])
}
// Type arbitrary text as Unicode keystrokes (layout independent).
if let i = args.firstIndex(of: "--type"), i + 1 < args.count {
    let text = args[i + 1]
    _ = activateAndWait(pid)
    let source = CGEventSource(stateID: .hidSystemState)
    // Post in small chunks: one code unit per event drops characters when the
    // app's input is slower than the event tap.
    var units = Array(text.utf16)
    var sent = 0
    while !units.isEmpty {
        let chunk = Array(units.prefix(16))
        units.removeFirst(chunk.count)
        var buffer = chunk
        if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
            down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: &buffer)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
            buffer = chunk
            up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: &buffer)
            up.post(tap: .cghidEventTap)
        }
        sent += chunk.count
        usleep(15_000)
    }
    emit(["ok": true, "units": sent])
}
if let i = args.firstIndex(of: "--scroll"), i + 2 < args.count {
    let dx = Int(args[i + 1]) ?? 0, dy = Int(args[i + 2]) ?? 0
    // Wheel events follow the frontmost window, not the requested pid.
    let activated = ensureFrontmost(pid)
    if !activated {
        emit(["ok": false, "dx": dx, "dy": dy, "activated": false,
              "error": "not_activated"], code: 1)
    }
    let center: CGPoint
    // Wheel events belong under the focused window's pointer. Choosing the
    // largest CG window scrolls the main chat behind Settings or a tool.
    if let win = focusedWindow(app) ?? mainWindow(app),
       let position = pointAttr(attr(win, kAXPositionAttribute)),
       let size = sizeAttr(attr(win, kAXSizeAttribute)) {
        center = CGPoint(x: position.x + size.width / 2,
                         y: position.y + size.height / 2)
    } else { center = CGPoint(x: 400, y: 300) }
    CGWarpMouseCursorPosition(center)
    let source = CGEventSource(stateID: .hidSystemState)
    let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                        wheelCount: 1, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)!
    event.location = center
    event.post(tap: .cghidEventTap)
    emit(["ok": true, "dx": dx, "dy": dy, "activated": activated])
}
if let i = args.firstIndex(of: "--screenshot"), i + 1 < args.count {
    let selected: CGWindowMatch
    if let windowArg {
        guard let target = namedWindow(app, identifier: windowArg) else {
            emit(["ok": false, "error": "window_not_found", "window": windowArg], code: 2)
        }
        guard let match = matchWindow(pid: pid, target: target) else {
            emit(["ok": false, "error": "cg_window_not_matched", "window": windowArg], code: 2)
        }
        selected = match
    } else {
        guard let win = windowID(pid: pid) else { emit(["ok": false, "error": "no_window"], code: 2) }
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, win) as? [[String: Any]] ?? []
        let bounds = info.first?[kCGWindowBounds as String] as? [String: Any] ?? [:]
        selected = CGWindowMatch(id: win, bounds: CGRect(
            x: bounds["X"] as? CGFloat ?? 0, y: bounds["Y"] as? CGFloat ?? 0,
            width: bounds["Width"] as? CGFloat ?? 0,
            height: bounds["Height"] as? CGFloat ?? 0), score: 0)
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    // Window shadows add a fixed padding that is not part of the AX/CG bounds.
    // Exclude it so captures have exact, reproducible documentation dimensions.
    proc.arguments = ["-l", String(selected.id), "-o", "-x", args[i + 1]]
    do { try proc.run(); proc.waitUntilExit() } catch {
        emit(["ok": false, "error": "screencapture_launch", "detail": String(describing: error)], code: 2)
    }
    if proc.terminationStatus != 0 || !FileManager.default.fileExists(atPath: args[i + 1]) {
        emit(["ok": false, "error": "screen_capture_denied",
              "status": proc.terminationStatus], code: 2)
    }
    emit(["ok": true, "path": args[i + 1], "window": windowArg ?? "",
          "x": Double(selected.bounds.origin.x), "y": Double(selected.bounds.origin.y),
          "w": Double(selected.bounds.width), "h": Double(selected.bounds.height)])
}
emit(["error": "no_action"], code: 1)
