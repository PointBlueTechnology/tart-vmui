// SPDX-License-Identifier: MIT
// Copyright (c) 2026 PointBlue Technology — https://www.pointbluetech.com

// vmui — accessibility-tree and input helper that runs inside a macOS guest.
// Invoked from the host via `tart exec <vm> vmui <command> [--opts]`.
// All coordinates are global display points (top-left origin), the same space
// the Accessibility API reports frames in.

import AppKit
import ApplicationServices
import Foundation

// MARK: - Output / args

func emit(_ obj: Any) {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
}

func fail(_ msg: String, code: Int32 = 1) -> Never {
    emit(["ok": false, "error": msg])
    exit(code)
}

let vmuiVersion = "0.1.4"

/// Options that take no value. Every other `--name` consumes the next argument as its
/// value, even when that value itself starts with "--" (e.g. searching for the text "--role").
let flagNames: Set<String> = ["menus"]

var rawArgs = Array(CommandLine.arguments.dropFirst())
let command = rawArgs.isEmpty ? "help" : rawArgs.removeFirst()

/// Options parsed strictly left to right, so a value can never be mistaken for an option.
let (options, flags): ([String: String], Set<String>) = {
    var o: [String: String] = [:], f: Set<String> = []
    var i = 0
    while i < rawArgs.count {
        let a = rawArgs[i]
        guard a.hasPrefix("--"), a.count > 2 else { fail("unexpected argument '\(a)'", code: 2) }
        let name = String(a.dropFirst(2))
        if flagNames.contains(name) {
            f.insert(name); i += 1
        } else {
            guard i + 1 < rawArgs.count else { fail("--\(name) needs a value", code: 2) }
            o[name] = rawArgs[i + 1]; i += 2
        }
    }
    return (o, f)
}()

func opt(_ name: String) -> String? { options[name] }
func flag(_ name: String) -> Bool { flags.contains(name) }
func intOpt(_ name: String, _ def: Int) -> Int {
    guard let s = opt(name) else { return def }
    guard let v = Int(s) else { fail("--\(name) must be an integer, got '\(s)'", code: 2) }
    return v
}
func dblOpt(_ name: String) -> Double? { opt(name).flatMap { Double($0) } }
func requireDbl(_ name: String) -> Double {
    guard let v = dblOpt(name) else { fail("missing or invalid --\(name)") }
    return v
}

// MARK: - App resolution

func resolveApp() -> NSRunningApplication {
    let apps = NSWorkspace.shared.runningApplications
    if let p = opt("pid") {
        guard let pid = Int32(p), let a = NSRunningApplication(processIdentifier: pid) else { fail("no process with pid \(p)") }
        return a
    }
    if let name = opt("app") {
        if let a = apps.first(where: {
            ($0.localizedName?.caseInsensitiveCompare(name) == .orderedSame) || $0.bundleIdentifier == name
        }) { return a }
        fail("app not running: \(name)")
    }
    // Frontmost: ask the AX system-wide element, which is reliable from a CLI process.
    let sys = AXUIElementCreateSystemWide()
    if let v = attr(sys, kAXFocusedApplicationAttribute) {
        var pid: pid_t = 0
        if AXUIElementGetPid(v as! AXUIElement, &pid) == .success, let a = NSRunningApplication(processIdentifier: pid) {
            return a
        }
    }
    if let a = NSWorkspace.shared.frontmostApplication { return a }
    fail("could not determine the frontmost app; pass --app")
}

func appElement(_ app: NSRunningApplication) -> AXUIElement {
    let el = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(el, 3.0)
    return el
}

// MARK: - AX helpers

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func strAttr(_ e: AXUIElement, _ name: String) -> String? {
    guard let s = attr(e, name) as? String, !s.isEmpty else { return nil }
    return s
}

func children(_ e: AXUIElement) -> [AXUIElement] {
    (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func axFrame(_ e: AXUIElement) -> CGRect? {
    guard let pv = attr(e, kAXPositionAttribute), let sv = attr(e, kAXSizeAttribute),
          CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    AXValueGetValue(pv as! AXValue, .cgPoint, &p)
    AXValueGetValue(sv as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}

func valueString(_ e: AXUIElement) -> String? {
    guard let v = attr(e, kAXValueAttribute) else { return nil }
    if let s = v as? String { return s.isEmpty ? nil : truncate(s, 200) }
    if let n = v as? NSNumber { return n.stringValue }
    return nil
}

func axActions(_ e: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(e, &names) == .success, let arr = names as? [String] else { return [] }
    // Drop noisy actions that every element has.
    let noise: Set<String> = ["AXShowMenu", "AXScrollToVisible", "AXShowDefaultUI", "AXShowAlternateUI"]
    return arr.filter { !noise.contains($0) && !$0.hasPrefix("Name:") }
}

func boolAttr(_ e: AXUIElement, _ name: String) -> Bool? {
    (attr(e, name) as? NSNumber)?.boolValue
}

func truncate(_ s: String, _ n: Int) -> String {
    let one = s.replacingOccurrences(of: "\n", with: "⏎")
    return one.count > n ? String(one.prefix(n)) + "…" : one
}

/// The single element that has keyboard focus in the app being inspected.
var focusedElement: AXUIElement?

func loadFocus(_ root: AXUIElement) {
    if let f = attr(root, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() {
        focusedElement = (f as! AXUIElement)
    }
}

struct NodeInfo {
    let role: String
    let subrole: String?
    let title: String?
    let desc: String?
    let value: String?
    let ident: String?
    let enabled: Bool?
    let focused: Bool?
    let frame: CGRect?
    let actions: [String]

    init(_ e: AXUIElement) {
        role = strAttr(e, kAXRoleAttribute) ?? "?"
        subrole = strAttr(e, kAXSubroleAttribute)
        title = strAttr(e, kAXTitleAttribute).map { truncate($0, 120) }
        desc = strAttr(e, kAXDescriptionAttribute).map { truncate($0, 120) }
        value = valueString(e)
        ident = strAttr(e, kAXIdentifierAttribute)
        enabled = boolAttr(e, kAXEnabledAttribute)
        focused = focusedElement.map { CFEqual($0, e) } ?? false ? true : nil
        frame = axFrame(e)
        actions = axActions(e)
    }

    var label: String? { title ?? desc ?? ident }

    func text(path: String) -> String {
        var s = "\(path.isEmpty ? "app" : path) \(role)"
        if let sr = subrole { s += "/\(sr)" }
        if let t = title { s += " \"\(t)\"" }
        if let d = desc, d != title { s += " desc=\"\(d)\"" }
        if let v = value { s += " value=\"\(v)\"" }
        if let i = ident { s += " id=\(i)" }
        if let f = frame {
            s += String(format: " [%d,%d %dx%d]", Int(f.minX), Int(f.minY), Int(f.width), Int(f.height))
        }
        if enabled == false { s += " disabled" }
        if focused == true { s += " focused" }
        if !actions.isEmpty { s += " (" + actions.joined(separator: ",") + ")" }
        return s
    }

    func dict(path: String) -> [String: Any] {
        var d: [String: Any] = ["path": path, "role": role]
        if let v = subrole { d["subrole"] = v }
        if let v = title { d["title"] = v }
        if let v = desc { d["description"] = v }
        if let v = value { d["value"] = v }
        if let v = ident { d["identifier"] = v }
        if let v = enabled { d["enabled"] = v }
        if let v = focused { d["focused"] = v }
        if let f = frame {
            d["frame"] = ["x": Int(f.minX), "y": Int(f.minY), "w": Int(f.width), "h": Int(f.height)]
            d["center"] = ["x": Int(f.midX), "y": Int(f.midY)]
        }
        if !actions.isEmpty { d["actions"] = actions }
        return d
    }

    /// Structural containers with nothing to say — collapsed out of text output.
    var isBoring: Bool {
        (role == "AXGroup" || role == "AXUnknown" || role == "AXLayoutArea") &&
            title == nil && desc == nil && value == nil && ident == nil && actions.isEmpty
    }
}


/// Paths are child indexes from the app element, e.g. "0.2.1". The tree prints the app
/// itself as "app", so "app" and an "app." prefix are accepted too.
func normalizePath(_ path: String) -> String {
    if path == "app" { return "" }
    if path.hasPrefix("app.") { return String(path.dropFirst(4)) }
    return path
}

func resolvePath(_ root: AXUIElement, _ rawPath: String) -> AXUIElement {
    var cur = root
    let path = normalizePath(rawPath)
    if path.isEmpty { return root }
    for part in path.split(separator: ".") {
        guard let i = Int(part) else { fail("bad path component '\(part)' in \(path)") }
        let kids = children(cur)
        guard i >= 0, i < kids.count else {
            fail("path \(path) is stale: index \(i) out of range (\(kids.count) children). Re-read the tree, or select by --id.")
        }
        cur = kids[i]
    }
    return cur
}

/// Elements searched at most when looking for an identifier, as find does.
let identifierSearchLimit = 8000

/// Every element under `root` (the menu bar included) whose AXIdentifier is exactly `id`,
/// with its path. `complete` is false when the search stopped at identifierSearchLimit.
func elementsWithIdentifier(_ root: AXUIElement, _ id: String) -> (hits: [(AXUIElement, String)], complete: Bool) {
    var hits: [(AXUIElement, String)] = []
    var visited = 0
    func walk(_ e: AXUIElement, _ path: String) {
        guard visited < identifierSearchLimit else { return }
        visited += 1
        if !path.isEmpty, strAttr(e, kAXIdentifierAttribute) == id { hits.append((e, path)) }
        for (i, c) in children(e).enumerated() { walk(c, path.isEmpty ? "\(i)" : "\(path).\(i)") }
    }
    walk(root, "")
    return (hits, visited < identifierSearchLimit)
}

/// The element a command acts on: --id, an exact accessibility identifier that must match
/// exactly one element (stable across runs, unlike a path), or --path. Returns nil only when
/// neither is given and `required` is false.
func resolveTarget(_ root: AXUIElement, required: Bool = true) -> (element: AXUIElement, path: String)? {
    let path = opt("path"), id = opt("id")
    if path != nil && id != nil { fail("give --path or --id, not both", code: 2) }
    if let id = id {
        guard !id.isEmpty else { fail("--id is empty", code: 2) }
        let (hits, complete) = elementsWithIdentifier(root, id)
        if hits.isEmpty {
            fail("no element with identifier '\(id)'" +
                 (complete ? "" : " in the first \(identifierSearchLimit) elements; select by --path instead"))
        }
        if hits.count > 1 {
            let paths = hits.prefix(5).map { $0.1 }.joined(separator: ", ")
            fail("identifier '\(id)' matches \(hits.count) elements (\(paths)\(hits.count > 5 ? ", …" : "")); select one by --path")
        }
        return hits[0]
    }
    if let p = path { return (resolvePath(root, p), p) }
    if required { fail("\(command) needs --path or --id", code: 2) }
    return nil
}

// MARK: - Commands: inspection

func cmdApps() {
    let list = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular }
        .map { a -> [String: Any] in
            var d: [String: Any] = ["name": a.localizedName ?? "?", "pid": Int(a.processIdentifier),
                                    "active": a.isActive, "hidden": a.isHidden]
            if let b = a.bundleIdentifier { d["bundleId"] = b }
            return d
        }
    let front = resolveApp()
    emit(["ok": true, "frontmost": front.localizedName ?? "?", "apps": list])
}

func cmdScreen() {
    let id = CGMainDisplayID()
    let b = CGDisplayBounds(id)
    let mode = CGDisplayCopyDisplayMode(id)
    let pw = mode?.pixelWidth ?? Int(b.width)
    let ph = mode?.pixelHeight ?? Int(b.height)
    let loc = CGEvent(source: nil)?.location ?? .zero
    emit(["ok": true, "width": Int(b.width), "height": Int(b.height),
          "pixelWidth": pw, "pixelHeight": ph, "scale": Double(pw) / Double(max(b.width, 1)),
          "mouse": ["x": Int(loc.x), "y": Int(loc.y)],
          "axTrusted": AXIsProcessTrusted()])
}

func cmdTree() {
    let app = resolveApp()
    let root = appElement(app)
    loadFocus(root)
    let maxDepth = intOpt("depth", 25)
    let maxNodes = intOpt("max", 600)
    let includeMenus = flag("menus")
    let json = opt("format") == "json"
    let target = resolveTarget(root, required: false)
    let start = normalizePath(target?.path ?? "")
    let startEl = target?.element ?? root

    var count = 0
    var truncated = false
    var lines: [String] = []

    func walkText(_ e: AXUIElement, _ path: String, _ depth: Int, _ indent: Int) {
        if count >= maxNodes { truncated = true; return }
        let info = NodeInfo(e)
        count += 1
        let collapse = info.isBoring && depth > 0
        if !collapse { lines.append(String(repeating: "  ", count: indent) + info.text(path: path)) }
        guard depth < maxDepth else { return }
        for (i, c) in children(e).enumerated() {
            let p = path.isEmpty ? "\(i)" : "\(path).\(i)"
            if path.isEmpty && !includeMenus, strAttr(c, kAXRoleAttribute) == "AXMenuBar" {
                lines.append("\(p) AXMenuBar (omitted; pass menus=true)")
                continue
            }
            walkText(c, p, depth + 1, collapse ? indent : indent + 1)
        }
    }

    func walkJSON(_ e: AXUIElement, _ path: String, _ depth: Int) -> [String: Any]? {
        if count >= maxNodes { truncated = true; return nil }
        count += 1
        var d = NodeInfo(e).dict(path: path)
        if depth < maxDepth {
            var kids: [[String: Any]] = []
            for (i, c) in children(e).enumerated() {
                let p = path.isEmpty ? "\(i)" : "\(path).\(i)"
                if path.isEmpty && !includeMenus, strAttr(c, kAXRoleAttribute) == "AXMenuBar" { continue }
                if let k = walkJSON(c, p, depth + 1) { kids.append(k) }
            }
            if !kids.isEmpty { d["children"] = kids }
        }
        return d
    }

    let header = "app \"\(app.localizedName ?? "?")\" pid=\(app.processIdentifier)"
    if json {
        let tree = walkJSON(startEl, start, 0) ?? [:]
        emit(["ok": true, "app": app.localizedName ?? "?", "pid": Int(app.processIdentifier),
              "nodes": count, "truncated": truncated, "tree": tree])
    } else {
        walkText(startEl, start, 0, 0)
        var out = header + " nodes=\(count)" + (truncated ? " TRUNCATED (raise max or narrow with path)" : "") + "\n"
        out += lines.joined(separator: "\n")
        print(out)
    }
}

func cmdFind() {
    let app = resolveApp()
    let root = appElement(app)
    loadFocus(root)
    let role = opt("role")?.lowercased()
    let text = opt("text")?.lowercased()
    let exactID = opt("id")
    let limit = intOpt("limit", 30)
    guard role != nil || text != nil || exactID != nil else { fail("find needs --role, --text and/or --id") }
    var matches: [[String: Any]] = []
    var visited = 0

    func walk(_ e: AXUIElement, _ path: String) {
        if matches.count >= limit || visited > 8000 { return }
        visited += 1
        let info = NodeInfo(e)
        var ok = true
        if let r = role {
            let full = info.role.lowercased()
            ok = full == r || full == "ax" + r || (info.subrole?.lowercased() == r)
        }
        if ok, let t = text {
            let hay = [info.title, info.desc, info.value, info.ident].compactMap { $0?.lowercased() }
            ok = hay.contains { $0.contains(t) }
        }
        if ok, let i = exactID { ok = info.ident == i }
        if ok && !path.isEmpty { matches.append(info.dict(path: path)) }
        for (i, c) in children(e).enumerated() {
            walk(c, path.isEmpty ? "\(i)" : "\(path).\(i)")
        }
    }
    walk(root, "")
    emit(["ok": true, "app": app.localizedName ?? "?", "count": matches.count, "matches": matches])
}

func cmdHit() {
    let x = requireDbl("x"), y = requireDbl("y")
    let sys = AXUIElementCreateSystemWide()
    var el: AXUIElement?
    let err = AXUIElementCopyElementAtPosition(sys, Float(x), Float(y), &el)
    guard err == .success, let e = el else { fail("no element at \(Int(x)),\(Int(y)) (AXError \(err.rawValue))") }
    var pid: pid_t = 0
    AXUIElementGetPid(e, &pid)
    var d = NodeInfo(e).dict(path: "?")
    d.removeValue(forKey: "path")
    d["pid"] = Int(pid)
    d["app"] = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
    emit(["ok": true, "element": d])
}

// MARK: - Commands: AX actions

func cmdPress() {
    let app = resolveApp()
    let (e, path) = resolveTarget(appElement(app))!
    let action = opt("action") ?? kAXPressAction
    let err = AXUIElementPerformAction(e, action as CFString)
    guard err == .success else { fail("\(action) failed on \(path) (AXError \(err.rawValue))") }
    emit(["ok": true, "performed": action, "element": NodeInfo(e).dict(path: path)])
}

func cmdSetValue() {
    let app = resolveApp()
    guard let value = opt("value") else { fail("setvalue needs --value") }
    let (e, path) = resolveTarget(appElement(app))!
    let err = AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, value as CFString)
    guard err == .success else { fail("setting AXValue failed on \(path) (AXError \(err.rawValue))") }
    emit(["ok": true, "element": NodeInfo(e).dict(path: path)])
}

func cmdFocus() {
    let app = resolveApp()
    let root = appElement(app)
    if let (e, path) = resolveTarget(root, required: false) {
        let err = AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard err == .success else { fail("focusing \(path) failed (AXError \(err.rawValue))") }
        emit(["ok": true, "focused": NodeInfo(e).dict(path: path)])
    } else {
        // Bring the app itself to the front.
        let err = AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if err != .success { _ = app.activate(options: []) }
        emit(["ok": true, "frontmost": app.localizedName ?? "?"])
    }
}

// MARK: - Commands: synthetic input

func post(_ e: CGEvent?) {
    e?.post(tap: .cghidEventTap)
    usleep(12_000)
}

func moveMouse(_ p: CGPoint) {
    let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
    ev?.flags = []
    post(ev)
}

func cmdClick() {
    let p = CGPoint(x: requireDbl("x"), y: requireDbl("y"))
    let right = opt("button") == "right"
    let count = max(1, min(3, intOpt("count", 1)))
    let (down, up, btn): (CGEventType, CGEventType, CGMouseButton) =
        right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
    let flags = modifierFlags(opt("modifiers") ?? "")
    moveMouse(p)
    for n in 1...count {
        for type in [down, up] {
            let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: btn)
            ev?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            ev?.flags = flags
            post(ev)
        }
    }
    emit(["ok": true, "clicked": ["x": Int(p.x), "y": Int(p.y)], "button": right ? "right" : "left", "count": count])
}

func cmdDrag() {
    let a = CGPoint(x: requireDbl("x"), y: requireDbl("y"))
    let b = CGPoint(x: requireDbl("x2"), y: requireDbl("y2"))
    let steps = max(2, intOpt("steps", 20))
    moveMouse(a)
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left))
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left))
    }
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left))
    emit(["ok": true, "from": ["x": Int(a.x), "y": Int(a.y)], "to": ["x": Int(b.x), "y": Int(b.y)]])
}

func cmdScroll() {
    if let x = dblOpt("x"), let y = dblOpt("y") { moveMouse(CGPoint(x: x, y: y)) }
    // Clamp: a huge value would overflow Int32, and no real scroll needs more than this.
    let dy = Int32(max(-10_000, min(10_000, intOpt("dy", 0))))
    let dx = Int32(max(-10_000, min(10_000, intOpt("dx", 0))))
    // Positive dy scrolls content up (toward the top); negative scrolls down.
    post(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
    emit(["ok": true, "dy": Int(dy), "dx": Int(dx)])
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
    "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
    "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
    "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
    ".": 47, "`": 50,
    "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
    "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101,
    "f10": 109, "f11": 103, "f12": 111,
]

func modifierFlags(_ spec: String) -> CGEventFlags {
    var f: CGEventFlags = []
    for m in spec.lowercased().split(whereSeparator: { $0 == "+" || $0 == "," }) {
        switch m {
        case "cmd", "command": f.insert(.maskCommand)
        case "shift": f.insert(.maskShift)
        case "alt", "opt", "option": f.insert(.maskAlternate)
        case "ctrl", "control": f.insert(.maskControl)
        case "fn": f.insert(.maskSecondaryFn)
        default:
            // Never guess: a dropped modifier turns a shortcut into typed text.
            fail("unknown modifier '\(m)' in '\(spec)'. Use cmd, shift, alt (opt), ctrl or fn.", code: 2)
        }
    }
    return f
}

/// Modifier keys in press order, with the flag each one contributes.
let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
    (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55), (.maskSecondaryFn, 63),
]

/// Press a combo like "cmd+shift+n". Modifiers are pressed and released as real key
/// events, so the system's modifier state is left clean for whatever comes next.
func pressKey(_ combo: String) {
    let parts = combo.lowercased().split(separator: "+").map(String.init)
    guard let keyName = parts.last, let code = keyCodes[keyName] else { fail("unknown key in '\(combo)'") }
    let want = modifierFlags(parts.dropLast().joined(separator: "+"))
    let mods = modifierKeys.filter { want.contains($0.0) }

    var flags: CGEventFlags = []
    for (f, k) in mods {
        flags.insert(f)
        let ev = CGEvent(keyboardEventSource: nil, virtualKey: k, keyDown: true)
        ev?.flags = flags
        post(ev)
    }
    for down in [true, false] {
        let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        ev?.flags = flags
        post(ev)
    }
    for (f, k) in mods.reversed() {
        flags.remove(f)
        let ev = CGEvent(keyboardEventSource: nil, virtualKey: k, keyDown: false)
        ev?.flags = flags
        post(ev)
    }
}

func cmdKey() {
    guard let keys = opt("keys") else { fail("key needs --keys, e.g. cmd+shift+n or return") }
    // Allow a space-separated sequence: "cmd+a delete"
    let combos = keys.split(separator: " ").map(String.init)
    guard !combos.isEmpty else { fail("--keys is empty", code: 2) }
    // Validate the whole sequence before pressing anything, so a typo can't leave it half done.
    for c in combos {
        let parts = c.lowercased().split(separator: "+").map(String.init)
        guard let k = parts.last, keyCodes[k] != nil else { fail("unknown key in '\(c)'", code: 2) }
        _ = modifierFlags(parts.dropLast().joined(separator: "+"))
    }
    for c in combos { pressKey(c) }
    emit(["ok": true, "pressed": combos])
}

func typeChunk(_ s: String) {
    let units = Array(s.utf16)
    for down in [true, false] {
        let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
        ev?.flags = []  // never inherit a held modifier: that turns text into shortcuts
        units.withUnsafeBufferPointer { ev?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
        post(ev)
    }
}

func cmdType() {
    guard let text = opt("text") else { fail("type needs --text") }
    var buf = ""
    func flush() { if !buf.isEmpty { typeChunk(buf); buf = "" } }
    for ch in text {
        switch ch {
        // Swift treats "\r\n" as a single Character, so it needs its own case.
        case "\n", "\r", "\r\n": flush(); pressKey("return")
        case "\t": flush(); pressKey("tab")
        default:
            buf.append(ch)
            if buf.utf16.count >= 16 { flush() }
        }
    }
    flush()
    emit(["ok": true, "typed": text.count])
}

// MARK: - Main

let help = """
vmui <command> [options]
  apps                                   running GUI apps + frontmost
  screen                                 display size (points/pixels), mouse, AX trust
  tree   [--app N|--pid P] [--path P|--id I] [--depth D] [--max M] [--menus] [--format json]
  find   [--app N] [--role R] [--text T] [--id I] [--limit L]
  hit    --x X --y Y                     element under a point
  press  [--app N] (--path P | --id I) [--action AXPress]
  setvalue [--app N] (--path P | --id I) --value V
  focus  [--app N] [--path P|--id I]     focus element, or bring app to front
  click  --x X --y Y [--button right] [--count 2] [--modifiers cmd+shift]
  drag   --x X --y Y --x2 X --y2 Y [--steps N]
  scroll [--x X --y Y] --dy N [--dx N]
  key    --keys "cmd+shift+n"            space-separated sequence allowed
  type   --text "hello"
  version                                helper version
Coordinates are global display points, top-left origin (same as AX frames).
Paths are child indexes and go stale; --id is an exact accessibility identifier,
which must match one element, and stays valid across runs.
"""

switch command {
case "version": emit(["ok": true, "version": vmuiVersion])
case "apps": cmdApps()
case "screen": cmdScreen()
case "tree": cmdTree()
case "find": cmdFind()
case "hit": cmdHit()
case "press": cmdPress()
case "setvalue": cmdSetValue()
case "focus": cmdFocus()
case "click": cmdClick()
case "drag": cmdDrag()
case "scroll": cmdScroll()
case "key": cmdKey()
case "type": cmdType()
case "help", "-h", "--help": print(help)
default: fail("unknown command '\(command)'. Run `vmui help`.", code: 2)
}
