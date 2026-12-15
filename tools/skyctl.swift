// skyctl — tiny macOS mouse/keyboard automation helper for the cncontrol "Skydive" demo.
// Build: swiftc -O tools/skyctl.swift -o bin/skyctl
// Requires Accessibility permission for the responsible terminal/app.
//
// Commands:
//   info
//   pos
//   move <x> <y>
//   click <x> <y> [left|right|double]
//   scroll <x> <y> <up|down|left|right> <lines>
//   drag <x1> <y1> <x2> <y2>
//   type <text>
//   key <keyname> [cmd] [shift] [alt] [ctrl]

import Foundation
import CoreGraphics
import ApplicationServices
import AppKit
import Vision

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func emit(_ obj: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}

func doubleArg(_ index: Int, _ name: String) -> Double {
    guard CommandLine.arguments.count > index, let v = Double(CommandLine.arguments[index]) else {
        fail("missing or invalid \(name)")
    }
    return v
}

func mousePost(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton, clickState: Int64 = 1) {
    guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
        fail("cannot create mouse event")
    }
    if clickState > 1 {
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
    }
    event.post(tap: .cghidEventTap)
}

func moveCursor(_ point: CGPoint) {
    mousePost(.mouseMoved, point, .left)
    usleep(30_000)
}

func ensureTrusted() {
    if !AXIsProcessTrusted() {
        fail("accessibility permission not granted: 系统设置 → 隐私与安全性 → 辅助功能，勾选运行本服务的终端/应用")
    }
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fail("usage: skyctl <info|pos|move|click|scroll|drag|type|key> ...")
}

switch args[1] {
case "info":
    let id = CGMainDisplayID()
    let bounds = CGDisplayBounds(id)
    emit([
        "trusted": AXIsProcessTrusted(),
        "display": [
            "x": bounds.origin.x,
            "y": bounds.origin.y,
            "w": bounds.width,
            "h": bounds.height,
        ],
        "pixel": [
            "w": CGDisplayPixelsWide(id),
            "h": CGDisplayPixelsHigh(id),
        ],
    ])

case "pos":
    let loc = CGEvent(source: nil)?.location ?? .zero
    emit(["x": loc.x, "y": loc.y])

case "move":
    ensureTrusted()
    let point = CGPoint(x: doubleArg(2, "x"), y: doubleArg(3, "y"))
    mousePost(.mouseMoved, point, .left)
    emit(["ok": true, "x": point.x, "y": point.y])

case "click":
    ensureTrusted()
    let point = CGPoint(x: doubleArg(2, "x"), y: doubleArg(3, "y"))
    let mode = args.count > 4 ? args[4].lowercased() : "left"
    moveCursor(point)
    if mode == "right" {
        mousePost(.rightMouseDown, point, .right)
        usleep(45_000)
        mousePost(.rightMouseUp, point, .right)
    } else if mode == "double" {
        mousePost(.leftMouseDown, point, .left, clickState: 1)
        usleep(45_000)
        mousePost(.leftMouseUp, point, .left, clickState: 1)
        usleep(90_000)
        mousePost(.leftMouseDown, point, .left, clickState: 2)
        usleep(45_000)
        mousePost(.leftMouseUp, point, .left, clickState: 2)
    } else {
        mousePost(.leftMouseDown, point, .left, clickState: 1)
        usleep(45_000)
        mousePost(.leftMouseUp, point, .left, clickState: 1)
    }
    emit(["ok": true, "mode": mode, "x": point.x, "y": point.y])

case "longpress":
    ensureTrusted()
    let point = CGPoint(x: doubleArg(2, "x"), y: doubleArg(3, "y"))
    let ms = args.count > 4 ? max(300, min(5000, Int(args[4]) ?? 1200)) : 1200
    moveCursor(point)
    usleep(110_000)
    mousePost(.leftMouseDown, point, .left, clickState: 1)
    usleep(useconds_t(ms * 1000))
    mousePost(.leftMouseUp, point, .left, clickState: 1)
    emit(["ok": true, "x": point.x, "y": point.y, "hold_ms": ms])

case "scroll":
    ensureTrusted()
    let point = CGPoint(x: doubleArg(2, "x"), y: doubleArg(3, "y"))
    let direction = args.count > 4 ? args[4].lowercased() : "down"
    let lines = args.count > 5 ? Int(args[5]) ?? 3 : 3
    moveCursor(point)
    var wheel1: Int32 = 0
    var wheel2: Int32 = 0
    switch direction {
    case "up": wheel1 = Int32(lines)
    case "down": wheel1 = Int32(-lines)
    case "left": wheel2 = Int32(lines)
    case "right": wheel2 = Int32(-lines)
    default: fail("direction must be up/down/left/right")
    }
    let steps = max(1, min(10, abs(lines)))
    let perStep1 = Int32(truncatingIfNeeded: Int(wheel1) / steps)
    let perStep2 = Int32(truncatingIfNeeded: Int(wheel2) / steps)
    for _ in 0..<steps {
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: perStep1, wheel2: perStep2, wheel3: 0) {
            event.post(tap: .cghidEventTap)
        }
        usleep(18_000)
    }
    emit(["ok": true, "direction": direction, "lines": lines])

case "hover":
    ensureTrusted()
    let point = CGPoint(x: doubleArg(2, "x"), y: doubleArg(3, "y"))
    let dwellMs = args.count > 4 ? max(0, min(5000, Int(args[4]) ?? 1000)) : 1000
    let cur = CGEvent(source: nil)?.location ?? point
    // Glide towards the target so hover regions / auto-hide Dock / submenus notice the pointer.
    for i in 1...8 {
        let t = Double(i) / 8.0
        let p = CGPoint(x: cur.x + (point.x - cur.x) * t, y: cur.y + (point.y - cur.y) * t)
        mousePost(.mouseMoved, p, .left)
        usleep(16_000)
    }
    usleep(30_000)
    // Tiny jiggle to wake pointer-enter tracking, then settle on the exact spot.
    mousePost(.mouseMoved, CGPoint(x: point.x + 1, y: point.y), .left)
    usleep(25_000)
    mousePost(.mouseMoved, point, .left)
    usleep(useconds_t(dwellMs * 1000))
    emit(["ok": true, "x": point.x, "y": point.y, "dwell_ms": dwellMs])

case "drag":
    ensureTrusted()
    let start = CGPoint(x: doubleArg(2, "x1"), y: doubleArg(3, "y1"))
    let end = CGPoint(x: doubleArg(4, "x2"), y: doubleArg(5, "y2"))
    moveCursor(start)
    usleep(120_000)
    mousePost(.leftMouseDown, start, .left, clickState: 1)
    usleep(180_000)
    // First small move to cross the drag threshold, then glide to the target.
    let first = CGPoint(x: start.x + (end.x - start.x) * 0.03, y: start.y + (end.y - start.y) * 0.03)
    mousePost(.leftMouseDragged, first, .left, clickState: 1)
    usleep(90_000)
    let steps = 28
    for i in 2...steps {
        let t = Double(i) / Double(steps)
        let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
        mousePost(.leftMouseDragged, p, .left, clickState: 1)
        usleep(22_000)
    }
    // Dwell on the drop target so it highlights before releasing.
    usleep(240_000)
    mousePost(.leftMouseUp, end, .left, clickState: 1)
    emit(["ok": true, "from": [start.x, start.y], "to": [end.x, end.y]])

case "type":
    ensureTrusted()
    guard args.count > 2, !args[2].isEmpty else { fail("text is required") }
    let text = args[2]
    let units = Array(text.utf16)
    var index = 0
    while index < units.count {
        let end = min(index + 6, units.count)
        let chunk = Array(units[index..<end])
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: isDown) else { continue }
            chunk.withUnsafeBufferPointer { buffer in
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buffer.baseAddress!)
            }
            event.post(tap: .cghidEventTap)
            usleep(9_000)
        }
        index = end
        usleep(8_000)
    }
    emit(["ok": true, "chars": text.count, "mode": "type"])

case "paste":
    ensureTrusted()
    guard args.count > 2, !args[2].isEmpty else { fail("text is required") }
    let text = args[2]
    let pb = NSPasteboard.general
    // Snapshot the plain-text clipboard so we can restore it after pasting.
    let savedString = pb.string(forType: .string)
    pb.clearContents()
    pb.setString(text, forType: .string)
    let vCode: CGKeyCode = 9 // 'v'
    if let down = CGEvent(keyboardEventSource: nil, virtualKey: vCode, keyDown: true) {
        down.flags = .maskCommand
        down.post(tap: .cghidEventTap)
    }
    usleep(35_000)
    if let up = CGEvent(keyboardEventSource: nil, virtualKey: vCode, keyDown: false) {
        up.flags = .maskCommand
        up.post(tap: .cghidEventTap)
    }
    usleep(650_000)
    if let saved = savedString {
        pb.clearContents()
        pb.setString(saved, forType: .string)
    }
    emit(["ok": true, "chars": text.count, "mode": "paste"])

case "key":
    ensureTrusted()
    guard args.count > 2 else { fail("key name is required") }
    let rawName = args[2].lowercased()
    let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "backspace": 51, "delete": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "arrowleft": 123, "arrowright": 124, "arrowdown": 125, "arrowup": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98,
        "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]
    let aliases: [String: String] = [
        "return": "return", "enter": "return", "esc": "escape", "escape": "escape",
        "delete": "backspace", "backspace": "backspace", "del": "forwarddelete",
        "spacebar": "space", "space": "space", "tab": "tab",
        "up": "up", "down": "down", "left": "left", "right": "right",
        "cmd": "command", "command": "command", "⌘": "command",
        "shift": "shift", "alt": "option", "option": "option", "opt": "option",
        "ctrl": "control", "control": "control",
    ]
    let name = aliases[rawName] ?? rawName
    guard let code = keyCodes[name] else { fail("unknown key: \(rawName)") }
    var flags: CGEventFlags = []
    for mod in args.dropFirst(3) {
        switch aliases[mod.lowercased()] ?? mod.lowercased() {
        case "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "option": flags.insert(.maskAlternate)
        case "control": flags.insert(.maskControl)
        default: break
        }
    }
    if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
        down.flags = flags
        down.post(tap: .cghidEventTap)
    }
    usleep(35_000)
    if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
        up.flags = flags
        up.post(tap: .cghidEventTap)
    }
    emit(["ok": true, "key": name, "code": Int(code)])

case "front":
    let app = NSWorkspace.shared.frontmostApplication
    emit(["ok": true, "name": app?.localizedName ?? "", "bundle": app?.bundleIdentifier ?? ""])

case "ocr":
    guard args.count > 2 else { fail("usage: skyctl ocr <image path>") }
    let path = args[2]
    guard let image = NSImage(contentsOfFile: path),
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let cg = rep.cgImage else { fail("cannot load image: \(path)") }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    let handler = VNImageRequestHandler(cgImage: cg, options: [:])
    do {
        try handler.perform([request])
    } catch {
        fail("ocr failed: \(error)")
    }
    let observations = request.results ?? []
    // Top-to-bottom, then left-to-right.
    let sorted = observations.sorted { a, b in
        let ay = a.boundingBox.midY, by = b.boundingBox.midY
        if abs(ay - by) > 0.012 { return ay > by }
        return a.boundingBox.minX < b.boundingBox.minX
    }
    var lines: [String] = []
    var items: [[String: Any]] = []
    for obs in sorted {
        if let s = obs.topCandidates(1).first?.string, !s.isEmpty {
            lines.append(s)
            let bb = obs.boundingBox
            items.append([
                "text": s,
                "x": Int(round(bb.midX * 1000)),
                "y": Int(round((1.0 - bb.midY) * 1000)),
            ])
        }
    }
    emit(["ok": true, "text": lines.joined(separator: "\n"), "lines": lines.count, "items": items])

case "space":
    // Switch macOS Spaces directly through SkyLight (no Ctrl/arrow shortcut needed).
    let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    let cs = dlopen("/System/Library/Frameworks/ColorSync.framework/ColorSync", RTLD_LAZY)
    typealias MainConnFn = @convention(c) () -> UInt32
    typealias CopySpacesFn = @convention(c) (UInt32, CFString) -> Unmanaged<CFArray>?
    typealias SetSpaceFn = @convention(c) (UInt32, CFString, UInt64) -> Void
    typealias UUIDFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFUUID>?
    guard let sky, let cs,
          let symConn = dlsym(sky, "CGSMainConnectionID"),
          let symCopy = dlsym(sky, "CGSCopyManagedDisplaySpaces"),
          let symSet = dlsym(sky, "CGSManagedDisplaySetCurrentSpace"),
          let symUUID = dlsym(cs, "CGDisplayCreateUUIDFromDisplayID") else {
        fail("SkyLight space API unavailable")
    }
    let mainConn = unsafeBitCast(symConn, to: MainConnFn.self)
    let copySpaces = unsafeBitCast(symCopy, to: CopySpacesFn.self)
    let setSpace = unsafeBitCast(symSet, to: SetSpaceFn.self)
    let uuidFn = unsafeBitCast(symUUID, to: UUIDFn.self)
    let cid = mainConn()
    guard let uuid = uuidFn(CGMainDisplayID())?.takeRetainedValue() else { fail("no display uuid") }
    let uuidStr = CFUUIDCreateString(nil, uuid) as String
    guard let displays = copySpaces(cid, uuidStr as CFString)?.takeRetainedValue() as? [[String: Any]],
          let display = displays.first else { fail("no spaces on main display") }
    func spaceID(_ dict: [String: Any]) -> UInt64? {
        if let n = dict["id64"] as? NSNumber { return n.uint64Value }
        return dict["id64"] as? UInt64
    }
    let current = spaceID(display["Current Space"] as? [String: Any] ?? [:]) ?? 0
    let spaces = display["Spaces"] as? [[String: Any]] ?? []
    let ids = spaces.compactMap { spaceID($0) }
    let action = args.count > 2 ? args[2].lowercased() : "info"
    let currentIndex = ids.firstIndex(of: current) ?? -1
    if action == "info" {
        emit(["ok": true, "current": current, "index": currentIndex, "total": ids.count])
        break
    }
    guard currentIndex >= 0 else { fail("current space not found") }
    var target = currentIndex
    switch action {
    case "left", "prev": target = max(0, currentIndex - 1)
    case "right", "next": target = min(ids.count - 1, currentIndex + 1)
    case "switch":
        guard args.count > 3, let n = Int(args[3]), n >= 1, n <= ids.count else {
            fail("usage: skyctl space info|left|right|switch <1-\(ids.count)>")
        }
        target = n - 1
    default:
        fail("usage: skyctl space info|left|right|switch <N>")
    }
    if target == currentIndex {
        emit(["ok": true, "changed": false, "index": currentIndex, "total": ids.count])
        break
    }
    setSpace(cid, uuidStr as CFString, ids[target])
    usleep(300_000)
    emit(["ok": true, "changed": true, "from": currentIndex, "to": target, "total": ids.count])

default:
    fail("unknown command: \(args[1])")
}
