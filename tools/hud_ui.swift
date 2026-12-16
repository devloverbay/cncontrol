// cncontrol floating HUD — SwiftUI views inspired by Freefall's companion:
// breathing, mic-reactive rings, orbiting highlight arcs, shimmer sweep,
// frosted material surfaces, spring transitions and a tailed speech bubble.

import SwiftUI
import AppKit
import Combine

final class HudModel: ObservableObject {
    @Published var display = HudDisplay()
    @Published var micLevel: Double = 0
    @Published var hovered = false
    var onHangup: (() -> Void)?
}

enum HudColors {
    static let red = Color(red: 1.00, green: 0.32, blue: 0.26)
    static let magenta = Color(red: 0.72, green: 0.28, blue: 0.98)
    static let violet = Color(red: 0.48, green: 0.30, blue: 1.00)
    static let blue = Color(red: 0.20, green: 0.44, blue: 1.00)
    static let cyan = Color(red: 0.18, green: 0.80, blue: 1.00)
    static let green = Color(red: 0.22, green: 0.83, blue: 0.52)
    static let amber = Color(red: 1.00, green: 0.68, blue: 0.22)

    static func state(_ kind: String) -> Color {
        switch kind {
        case "listening": return green
        case "speaking": return blue
        case "thinking": return amber
        case "busy": return Color(white: 0.72)
        default: return blue
        }
    }

    static var orbit: [Color] { [red, magenta, violet, blue, cyan, red] }
}

private struct HudFloatingSurface<S: Shape>: ViewModifier {
    let shape: S
    let material: Material
    var tint: Color = .clear

    func body(content: Content) -> some View {
        content
            .background {
                shape.fill(material)
                    .overlay(shape.fill(tint))
            }
            .overlay(shape.stroke(Color.primary.opacity(0.12), lineWidth: 0.7))
            .shadow(color: .black.opacity(0.20), radius: 10, x: 0, y: 6)
            .shadow(color: .black.opacity(0.12), radius: 1.5, x: 0, y: 1)
    }
}

extension View {
    func hudSurface<S: Shape>(_ shape: S, material: Material = .ultraThinMaterial, tint: Color = .clear) -> some View {
        modifier(HudFloatingSurface(shape: shape, material: material, tint: tint))
    }
}

enum HudSizing {
    private static let bubbleFont = NSFont.systemFont(ofSize: 15.5, weight: .semibold)

    static func preferredHeight(_ display: HudDisplay) -> CGFloat {
        let text = display.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            let clipped = text.count > 170 ? String(text.prefix(170)) + "…" : text
            let bounding = (clipped as NSString).boundingRect(
                with: NSSize(width: 430, height: 1200),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: bubbleFont])
            let th = ceil(bounding.height)
            // status pill 30 + gap 6 + tail 7 + text + vertical padding 22 + bottom pad 8
            return 30 + 6 + 7 + th + 22 + 8
        }
        if !display.action.isEmpty {
            return 30 + 8 + 26 + 8
        }
        return 30 + 6
    }
}

// MARK: - Orb

struct OrbHudView: View {
    @ObservedObject var model: HudModel

    private static let logo: NSImage? = {
        if let url = Bundle.main.url(forResource: "logo", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return nil
    }()

    private let panelSize = CGSize(width: 140, height: 100)
    private let center = CGPoint(x: 70, y: 42)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let d = model.display
            let hovered = model.hovered
            let accent = HudColors.state(d.kind)
            let breath = 0.5 + 0.5 * sin(t * (2 * .pi / 3.6) - .pi / 2)
            let level = min(1.0, max(0.0, model.micLevel))

            ZStack(alignment: .topLeading) {
                Color.clear
                if d.active && !hovered {
                    pulseRings(t: t, kind: d.kind, accent: accent, level: level)
                }
                Circle()
                    .fill(RadialGradient(
                        colors: [(hovered ? HudColors.red : accent).opacity(hovered ? 0.52 : 0.36), .clear],
                        center: .center, startRadius: 2, endRadius: 46))
                    .frame(width: 96, height: 96)
                    .position(x: center.x, y: center.y)
                    .blur(radius: hovered ? 4 : 7)
                    .scaleEffect(1 + 0.07 * breath)
                orbBody(t: t, d: d, hovered: hovered, accent: accent)
                    .scaleEffect(hovered ? 1.08 : 1 + 0.035 * breath)
                    .offset(y: hovered ? 0 : -1.5 * breath)
                    .position(x: center.x, y: center.y)
                if hovered {
                    hoverHint()
                        .position(x: center.x, y: 87)
                        .transition(.scale(scale: 0.84, anchor: .top).combined(with: .opacity))
                }
            }
            .frame(width: panelSize.width, height: panelSize.height)
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.spring(response: 0.32, dampingFraction: 0.76)) {
                model.hovered = hovering
            }
            if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .onTapGesture { model.onHangup?() }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func pulseRings(t: Double, kind: String, accent: Color, level: Double) -> some View {
        let duration: Double = (kind == "listening") ? 2.0 : 1.8
        ForEach(0..<2, id: \.self) { i in
            let phase = ((t / duration) + Double(i) * 0.5).truncatingRemainder(dividingBy: 1.0)
            let base: CGFloat = 30
            let extra: CGFloat = (kind == "listening")
                ? (8 + 10 * CGFloat(level))
                : (kind == "speaking" ? 14 : 12)
            let r = base + CGFloat(phase) * extra
            let alpha: Double = (kind == "listening")
                ? (0.58 * (1 - phase) * (0.65 + 0.5 * level))
                : 0.44 * (1 - phase)
            Circle()
                .stroke(accent.opacity(alpha), lineWidth: 2)
                .frame(width: r * 2, height: r * 2)
                .position(x: center.x, y: center.y)
        }
    }

    private func orbBody(t: Double, d: HudDisplay, hovered: Bool, accent: Color) -> some View {
        let orbitColors = hovered
            ? [Color(red: 1.0, green: 0.52, blue: 0.48), Color(red: 0.86, green: 0.12, blue: 0.28),
               Color(red: 1.0, green: 0.48, blue: 0.42), Color(red: 0.86, green: 0.12, blue: 0.28)]
            : HudColors.orbit
        let spinning = hovered ? 70.0 : (d.kind == "speaking" ? 42.0 : 26.0)

        return ZStack {
            // Two orbiting gradient arcs around the glass disc.
            Circle()
                .trim(from: 0.04, to: 0.34)
                .stroke(AngularGradient(gradient: Gradient(colors: orbitColors), center: .center),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(t * spinning))
                .frame(width: 65, height: 65)

            Circle()
                .trim(from: 0.55, to: 0.71)
                .stroke(AngularGradient(gradient: Gradient(colors: orbitColors.reversed()), center: .center),
                        style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                .rotationEffect(.degrees(-t * (hovered ? 42 : 17)))
                .opacity(0.85)
                .frame(width: 65, height: 65)

            // Frosted glass disc.
            ZStack {
                Circle().fill(.regularMaterial)
                if hovered {
                    Circle().fill(LinearGradient(
                        colors: [Color(red: 1.0, green: 0.50, blue: 0.46), Color(red: 0.82, green: 0.12, blue: 0.27)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    Circle().fill(LinearGradient(
                        colors: [Color.white.opacity(0.60), Color.white.opacity(0.10), Color.white.opacity(0.02)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                }

                if hovered {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(.white)
                } else if let logo = Self.logo {
                    Image(nsImage: logo)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .scaledToFit()
                        .frame(width: 41, height: 41)
                } else {
                    Text("C")
                        .font(.system(size: 28, weight: .heavy, design: .rounded))
                        .foregroundStyle(HudColors.blue)
                }

                if !hovered && (d.kind == "thinking" || d.kind == "speaking") {
                    ShimmerBandView(t: t, width: 18, height: 92)
                        .frame(width: 56, height: 56)
                        .clipped()
                        .mask(Circle())
                        .blendMode(.plusLighter)
                }

                // Glossy specular highlight, like a tiny tilted pill.
                Ellipse()
                    .fill(.white.opacity(hovered ? 0.30 : 0.34))
                    .frame(width: 30, height: 14)
                    .rotationEffect(.degrees(-30))
                    .offset(x: -7, y: -15)
                    .blur(radius: 0.3)
            }
            .frame(width: 56, height: 56)
            .clipShape(Circle())
            .overlay(Circle().stroke(.white.opacity(hovered ? 0.55 : 0.80), lineWidth: 1.3))
            .overlay(Circle().stroke((hovered ? Color.white.opacity(0.38) : accent.opacity(0.72)), lineWidth: 1.0)
                .padding(-2.5))
            .shadow(color: (hovered ? HudColors.red : accent).opacity(0.58), radius: hovered ? 16 : 12, x: 0, y: 4)
            .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 2)

            if d.active && !hovered {
                Circle()
                    .fill(accent)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().stroke(.white, lineWidth: 2.2))
                    .shadow(color: .black.opacity(0.18), radius: 2, x: 0, y: 1)
                    .offset(x: 19, y: 19)
            }
        }
        .frame(width: 66, height: 66)
    }

    private func hoverHint() -> some View {
        HStack(spacing: 5) {
            Image(systemName: "phone.down.fill")
                .font(.system(size: 9.5, weight: .bold))
            Text("点击挂断")
                .font(.system(size: 11.5, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .frame(height: 21)
        .background(
            Capsule().fill(LinearGradient(
                colors: [Color(red: 0.97, green: 0.27, blue: 0.34), Color(red: 0.72, green: 0.08, blue: 0.22)],
                startPoint: .top, endPoint: .bottom)))
        .overlay(Capsule().stroke(.white.opacity(0.28), lineWidth: 0.7))
        .shadow(color: Color(red: 0.80, green: 0.10, blue: 0.20).opacity(0.38), radius: 7, x: 0, y: 3)
        .fixedSize()
    }
}

private struct ShimmerBandView: View {
    let t: Double
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let phase = t.truncatingRemainder(dividingBy: 1.1) / 1.1
        LinearGradient(
            colors: [.clear, Color.white.opacity(0.88), HudColors.cyan.opacity(0.58), .clear],
            startPoint: .leading, endPoint: .trailing)
            .frame(width: width, height: height)
            .rotationEffect(.degrees(25))
            .offset(x: -42 + 84 * CGFloat(phase))
    }
}

// MARK: - Status pill + bubbles

struct BubbleHudView: View {
    @ObservedObject var model: HudModel

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let d = model.display
            let text = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let action = d.action.trimmingCharacters(in: .whitespacesAndNewlines)

            VStack(spacing: 0) {
                StatusPill(display: d, t: t)
                if !text.isEmpty {
                    let clipped = text.count > 170 ? String(text.prefix(170)) + "…" : text
                    SpeechBubble(text: clipped, speaker: d.speaker)
                        .padding(.top, 6)
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.94, anchor: .top).combined(with: .opacity),
                            removal: .opacity))
                } else if !action.isEmpty {
                    let clipped = action.count > 44 ? String(action.prefix(44)) + "…" : action
                    ActionPill(text: clipped)
                        .padding(.top, 8)
                        .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: model.display.text.isEmpty)
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: model.display.action.isEmpty)
        .accessibilityHidden(true)
    }
}

private struct StatusPill: View {
    let display: HudDisplay
    let t: Double

    private var label: String {
        var status = display.status.isEmpty ? "聆听中…" : display.status
        if display.active && !display.timerText.isEmpty {
            status += " · \(display.timerText)"
        }
        return status
    }

    var body: some View {
        let accent = HudColors.state(display.kind)
        let dotOpacity: Double = display.kind == "listening"
            ? 0.55 + 0.45 * cos(t * 2 * .pi / 1.2)
            : 1
        HStack(spacing: 7) {
            Circle()
                .fill(accent)
                .frame(width: 7, height: 7)
                .opacity(dotOpacity)
                .scaleEffect(display.kind == "speaking" ? 1 + 0.16 * sin(t * 9) : 1)
                .shadow(color: accent.opacity(0.75), radius: 3)
            statusText
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
        .hudSurface(Capsule(), material: .ultraThinMaterial)
        .fixedSize()
    }

    @ViewBuilder
    private var statusText: some View {
        let base = Text(label)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
        if (display.kind == "thinking" || display.kind == "speaking") && display.active {
            let phase = t.truncatingRemainder(dividingBy: 1.1) / 1.1
            base.overlay(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: max(0, phase - 0.28)),
                        .init(color: HudColors.blue.opacity(0.95), location: phase),
                        .init(color: .clear, location: min(1, phase + 0.28)),
                    ],
                    startPoint: .leading, endPoint: .trailing)
                    .mask(Text(label).font(.system(size: 13, weight: .semibold)))
            )
        } else {
            base
        }
    }
}

private struct ActionPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: 26)
            .hudSurface(Capsule(), material: .ultraThinMaterial)
            .fixedSize()
    }
}

private struct BubbleTailShape: Shape {
    func path(in r: CGRect) -> Path {
        let tail: CGFloat = 7
        let tailWidth: CGFloat = 16
        let bodyRect = CGRect(x: r.minX, y: r.minY + tail, width: r.width, height: r.height - tail)
        var p = Path(roundedRect: bodyRect,
                     cornerRadius: min(18, bodyRect.height / 2),
                     style: .continuous)
        let cx = r.midX
        p.move(to: CGPoint(x: cx - tailWidth / 2, y: bodyRect.minY + 0.5))
        p.addQuadCurve(to: CGPoint(x: cx, y: r.minY),
                       control: CGPoint(x: cx - tailWidth / 4, y: r.minY + 1))
        p.addQuadCurve(to: CGPoint(x: cx + tailWidth / 2, y: bodyRect.minY + 0.5),
                       control: CGPoint(x: cx + tailWidth / 4, y: r.minY + 1))
        return p
    }
}

private struct SpeechBubble: View {
    let text: String
    let speaker: String

    var body: some View {
        let isUser = speaker == "user"
        Text(text)
            .font(.system(size: 15.5, weight: .semibold))
            .foregroundStyle(.primary)
            .lineSpacing(2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 430, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 7 + 11)
            .padding(.bottom, 11)
            .hudSurface(BubbleTailShape(),
                        material: .regularMaterial,
                        tint: isUser ? HudColors.blue.opacity(0.16) : Color.clear)
            .fixedSize()
    }
}
