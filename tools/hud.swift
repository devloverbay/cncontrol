// doubao-hud — floating always-on-top conversation bubble for the Doubao screen-control demo.
// Build: swiftc -O tools/hud.swift -o bin/doubao-hud
// It polls GET /api/hud and draws a click-through overlay: orb + status pill + subtitle bubble.

import AppKit
import Foundation

struct HudPayload: Decodable {
    var active: Bool?
    var status: String?
    var kind: String?
    var speaker: String?
    var text: String?
    var action: String?
}

struct HudDisplay {
    var active = false
    var status = "豆包 · 待命"
    var kind = "idle"
    var speaker = "assistant"
    var text = ""
    var action = ""
}

final class HudView: NSView {
    var state = HudDisplay()
    let maxWidth: CGFloat = 520
    let bubbleMaxTextWidth: CGFloat = 430

    override var isFlipped: Bool { true }

    private let bubbleFont = NSFont.systemFont(ofSize: 15.5, weight: .semibold)
    private let pillFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private let actionFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private let orbFont = NSFont.systemFont(ofSize: 19, weight: .bold)

    func dotColor() -> NSColor {
        switch state.kind {
        case "listening": return NSColor(calibratedRed: 0.18, green: 0.80, blue: 0.35, alpha: 1)
        case "speaking": return NSColor(calibratedRed: 0.10, green: 0.52, blue: 1.0, alpha: 1)
        case "thinking": return NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.10, alpha: 1)
        case "busy": return NSColor(calibratedWhite: 0.55, alpha: 1)
        default: return NSColor(calibratedWhite: 0.62, alpha: 1)
        }
    }

    private func clippedText(_ text: String, _ limit: Int) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }

    private func bubbleMetrics() -> (text: String, textRect: NSRect, width: CGFloat, height: CGFloat) {
        let t = clippedText(state.text.trimmingCharacters(in: .whitespacesAndNewlines), 170)
        let attrs: [NSAttributedString.Key: Any] = [.font: bubbleFont]
        let bounding = (t as NSString).boundingRect(
            with: NSSize(width: bubbleMaxTextWidth, height: 400),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        let tw = min(bubbleMaxTextWidth, ceil(bounding.width))
        let th = ceil(bounding.height)
        let w = tw + 34
        let h = th + 20
        return (t, NSRect(x: 0, y: 0, width: tw, height: th), w, h)
    }

    private func actionMetrics() -> (text: String, width: CGFloat) {
        let t = clippedText(state.action, 44)
        let attrs: [NSAttributedString.Key: Any] = [.font: actionFont]
        let w = ceil((t as NSString).size(withAttributes: attrs).width)
        return (t, w)
    }

    func preferredHeight() -> CGFloat {
        let txt = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !txt.isEmpty {
            let m = bubbleMetrics()
            return 50 + 28 + 12 + m.height + 14
        }
        if !state.action.isEmpty {
            return 50 + 28 + 8 + 24 + 12
        }
        return 50 + 28 + 10
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        // ---- orb ----
        let orbSize: CGFloat = 46
        let orbRect = NSRect(x: (bounds.width - orbSize) / 2, y: 0, width: orbSize, height: orbSize)
        let orbPath = NSBezierPath(ovalIn: orbRect)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 10
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.shadowColor = NSColor(calibratedRed: 0.25, green: 0.45, blue: 1.0, alpha: 0.45)
        shadow.set()
        NSColor(calibratedRed: 0.24, green: 0.47, blue: 1.0, alpha: 1).setFill()
        orbPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.42, green: 0.74, blue: 1.0, alpha: 1),
            NSColor(calibratedRed: 0.30, green: 0.38, blue: 0.98, alpha: 1),
            NSColor(calibratedRed: 0.48, green: 0.33, blue: 0.96, alpha: 1),
        ])
        gradient?.draw(in: orbPath, angle: -55)

        // inner lighter ring + glyph
        let innerRect = orbRect.insetBy(dx: 5, dy: 5)
        NSColor(calibratedWhite: 1, alpha: 0.16).setFill()
        NSBezierPath(ovalIn: innerRect).fill()
        let orbAttrs: [NSAttributedString.Key: Any] = [
            .font: orbFont, .foregroundColor: NSColor.white,
        ]
        let glyph = "豆" as NSString
        let gs = glyph.size(withAttributes: orbAttrs)
        glyph.draw(at: NSPoint(x: orbRect.midX - gs.width / 2, y: orbRect.midY - gs.height / 2 - 1), withAttributes: orbAttrs)

        // ---- status pill ----
        let statusText = (state.status.isEmpty ? "待命" : state.status) as NSString
        let pillAttrs: [NSAttributedString.Key: Any] = [.font: pillFont, .foregroundColor: NSColor(calibratedWhite: 0.10, alpha: 1)]
        let stSize = statusText.size(withAttributes: pillAttrs)
        let dotD: CGFloat = 8
        let pillH: CGFloat = 28
        let pillW = ceil(stSize.width) + dotD + 34
        let pillRect = NSRect(x: (bounds.width - pillW) / 2, y: 50, width: pillW, height: pillH)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
        NSGraphicsContext.saveGraphicsState()
        let pShadow = NSShadow()
        pShadow.shadowBlurRadius = 8
        pShadow.shadowOffset = NSSize(width: 0, height: -2)
        pShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.22)
        pShadow.set()
        NSColor(calibratedWhite: 1.0, alpha: 0.86).setFill()
        pillPath.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(calibratedWhite: 1.0, alpha: 0.55).setStroke()
        pillPath.lineWidth = 0.8
        pillPath.stroke()

        let textX = pillRect.minX + 16
        statusText.draw(at: NSPoint(x: textX, y: pillRect.midY - stSize.height / 2 - 0.5), withAttributes: pillAttrs)
        let dotRect = NSRect(x: textX + stSize.width + 9, y: pillRect.midY - dotD / 2, width: dotD, height: dotD)
        dotColor().setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        // ---- action capsule (only when there is no subtitle text) ----
        let txt = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !txt.isEmpty {
            // ---- subtitle bubble ----
            let m = bubbleMetrics()
            let bx = (bounds.width - m.width) / 2
            let by: CGFloat = 50 + 28 + 12
            let bubbleRect = NSRect(x: bx, y: by, width: m.width, height: m.height)
            let bubblePath = NSBezierPath(roundedRect: bubbleRect, xRadius: 17, yRadius: 17)
            NSGraphicsContext.saveGraphicsState()
            let bShadow = NSShadow()
            bShadow.shadowBlurRadius = 14
            bShadow.shadowOffset = NSSize(width: 0, height: -4)
            bShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.32)
            bShadow.set()
            if state.speaker == "user" {
                NSColor(calibratedRed: 0.10, green: 0.25, blue: 0.56, alpha: 0.88).setFill()
            } else {
                NSColor(calibratedRed: 0.055, green: 0.06, blue: 0.075, alpha: 0.86).setFill()
            }
            bubblePath.fill()
            NSGraphicsContext.restoreGraphicsState()
            let textColor: NSColor = state.speaker == "user"
                ? NSColor(calibratedRed: 0.86, green: 0.92, blue: 1.0, alpha: 1)
                : NSColor(calibratedWhite: 1.0, alpha: 0.97)
            let attrs: [NSAttributedString.Key: Any] = [.font: bubbleFont, .foregroundColor: textColor]
            (m.text as NSString).draw(
                with: NSRect(x: bubbleRect.minX + 17, y: bubbleRect.minY + 10, width: m.textRect.width + 2, height: m.textRect.height + 4),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
        } else if !state.action.isEmpty {
            let am = actionMetrics()
            let w = am.width + 26
            let h: CGFloat = 24
            let r = NSRect(x: (bounds.width - w) / 2, y: 50 + 28 + 8, width: w, height: h)
            let p = NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2)
            NSColor(calibratedWhite: 0.05, alpha: 0.55).setFill()
            p.fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: actionFont,
                .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.86),
            ]
            let asize = (am.text as NSString).size(withAttributes: attrs)
            (am.text as NSString).draw(
                at: NSPoint(x: r.minX + 13, y: r.midY - asize.height / 2 - 0.5),
                withAttributes: attrs
            )
        }
    }
}

final class HudController: NSObject, NSApplicationDelegate {
    var window: NSPanel!
    var view: HudView!
    var statusItem: NSStatusItem!
    var pollURL: URL!
    var visible = true
    let width: CGFloat = 520
    let topMargin: CGFloat = 64

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let screen = NSScreen.main ?? NSScreen.screens.first!
        let frame = NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - topMargin - 92, width: width, height: 92)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.sharingType = .none  // keep the overlay out of screen captures / OCR sent to the model
        panel.isMovableByWindowBackground = false
        let v = HudView(frame: NSRect(x: 0, y: 0, width: width, height: 92))
        v.autoresizingMask = [.width, .height]
        panel.contentView = v
        self.window = panel
        self.view = v
        panel.orderFrontRegardless()

        // menu bar item so the user can hide or quit the overlay
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "豆包悬浮窗") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "豆包"
            }
        }
        let menu = NSMenu()
        let toggle = NSMenuItem(title: "隐藏悬浮窗", action: #selector(toggleVisible), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        let quit = NSMenuItem(title: "退出悬浮窗", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu

        Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in self?.poll() }
        poll()
    }

    @objc func toggleVisible() {
        visible.toggle()
        if visible {
            window.orderFrontRegardless()
            statusItem.menu?.item(at: 0)?.title = "隐藏悬浮窗"
        } else {
            window.orderOut(nil)
            statusItem.menu?.item(at: 0)?.title = "显示悬浮窗"
        }
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }

    func poll() {
        guard visible else { return }
        var req = URLRequest(url: pollURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 1.0
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            let payload: HudPayload?
            if let data = data {
                payload = try? JSONDecoder().decode(HudPayload.self, from: data)
            } else {
                payload = nil
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let p = payload {
                    self.apply(p)
                } else {
                    self.apply(HudPayload(active: false, status: "未连接", kind: "idle", speaker: "", text: "", action: ""))
                }
            }
        }.resume()
    }

    func apply(_ p: HudPayload) {
        var d = HudDisplay()
        d.active = p.active ?? false
        d.status = (p.status?.isEmpty == false ? p.status! : (d.active ? "聆听中…" : "豆包 · 待命"))
        d.kind = p.kind ?? "idle"
        d.speaker = p.speaker ?? ""
        d.text = p.text ?? ""
        d.action = p.action ?? ""
        if !d.active && d.text.isEmpty {
            d.status = d.status == "未连接" ? "未连接" : "豆包 · 待命"
            d.action = ""
        }
        view.state = d
        view.needsDisplay = true
        // Keep the top edge fixed; grow/shrink downward based on content.
        let h = max(40, view.preferredHeight() + 6)
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let topY = screen.frame.maxY - topMargin
        let x = screen.frame.midX - width / 2
        window.setFrame(NSRect(x: x, y: topY - h, width: width, height: h), display: true)
    }
}

let app = NSApplication.shared
let controller = HudController()
var urlString = "http://127.0.0.1:8790/api/hud"
let args = CommandLine.arguments
if let i = args.firstIndex(of: "--url"), i + 1 < args.count {
    urlString = args[i + 1]
}
controller.pollURL = URL(string: urlString)!
app.delegate = controller
app.run()
