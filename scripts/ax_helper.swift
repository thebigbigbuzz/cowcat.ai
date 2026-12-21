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
    d["value"] = str(attr(el, kAXValueAttribute)) ?? ""
    d["enabled"] = bool(attr(el, kAXEnabledAttribute)) ?? true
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
func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
    let source = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)!
    down.flags = flags
    let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)!
    up.flags = flags
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
}
func keyCode(_ name: String) -> CGKeyCode? {
    switch name.lowercased() {
    case "escape", "esc": return 53
    case "return", "enter": return 36
    case "tab": return 48
    case "space": return 49
    case "w": return 13
    default: return nil
    }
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
if let i = args.firstIndex(of: "--set-value"), i + 2 < args.count {
    let query = args[i + 1], value = args[i + 2]
    guard let el = find(app, query) else { emit(["ok": false, "error": "not_found", "query": query], code: 1) }
    let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFString)
    emit(["ok": err == .success, "query": query, "error": err.rawValue], code: err == .success ? 0 : 1)
}
if let i = args.firstIndex(of: "--key"), i + 1 < args.count {
    guard let code = keyCode(args[i + 1]) else { emit(["ok": false, "error": "unknown_key"], code: 1) }
    let flags: CGEventFlags = args.contains("--cmd") ? .maskCommand : []
    postKey(code, flags: flags)
    emit(["ok": true, "key": args[i + 1]])
}
// Real mouse click at a screen point: SwiftUI fields take focus from a
// mouse-down, and an AX press cannot stand in for it.
if let i = args.firstIndex(of: "--click"), i + 2 < args.count {
    let point = CGPoint(x: Double(args[i + 1]) ?? 0, y: Double(args[i + 2]) ?? 0)
    CGWarpMouseCursorPosition(point)
    let source = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(60_000)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    emit(["ok": true, "x": point.x, "y": point.y])
}
// Type arbitrary text as Unicode keystrokes (layout independent).
if let i = args.firstIndex(of: "--type"), i + 1 < args.count {
    let text = args[i + 1]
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
    let center: CGPoint
    if let win = windowID(pid: pid),
       let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, win) as? [[String: Any]],
       let bounds = info.first?[kCGWindowBounds as String] as? [String: Any],
       let width = bounds["Width"] as? CGFloat, let height = bounds["Height"] as? CGFloat,
       let x = bounds["X"] as? CGFloat, let y = bounds["Y"] as? CGFloat {
        center = CGPoint(x: x + width / 2, y: y + height / 2)
    } else { center = CGPoint(x: 400, y: 300) }
    CGWarpMouseCursorPosition(center)
    let source = CGEventSource(stateID: .hidSystemState)
    let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                        wheelCount: 1, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)!
    event.location = center
    event.post(tap: .cghidEventTap)
    emit(["ok": true, "dx": dx, "dy": dy])
}
if let i = args.firstIndex(of: "--screenshot"), i + 1 < args.count {
    guard let win = windowID(pid: pid) else { emit(["ok": false, "error": "no_window"], code: 2) }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-l", String(win), "-x", args[i + 1]]
    do { try proc.run(); proc.waitUntilExit() } catch {
        emit(["ok": false, "error": "screencapture_launch", "detail": String(describing: error)], code: 2)
    }
    if proc.terminationStatus != 0 || !FileManager.default.fileExists(atPath: args[i + 1]) {
        emit(["ok": false, "error": "screen_capture_denied",
              "status": proc.terminationStatus], code: 2)
    }
    emit(["ok": true, "path": args[i + 1]])
}
emit(["error": "no_action"], code: 1)
