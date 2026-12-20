import SwiftUI
import AppKit

/// Original Blueski mark: sweeping twin sky-wings rising toward a floating 4-point AI spark.
struct BlueskiWingsShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let ox = rect.minX, oy = rect.minY
        var p = Path()
        // Sweeping symmetric avian / horizon wings (clean geometric curves, crisp at 16px–1024px)
        p.move(to: CGPoint(x: ox + w * 0.50, y: oy + h * 0.72))
        // Left wing outer sweep up & left
        p.addCurve(
            to: CGPoint(x: ox + w * 0.08, y: oy + h * 0.34),
            control1: CGPoint(x: ox + w * 0.34, y: oy + h * 0.68),
            control2: CGPoint(x: ox + w * 0.16, y: oy + h * 0.56)
        )
        // Left wing upper tip return to center valley
        p.addCurve(
            to: CGPoint(x: ox + w * 0.50, y: oy + h * 0.53),
            control1: CGPoint(x: ox + w * 0.22, y: oy + h * 0.36),
            control2: CGPoint(x: ox + w * 0.38, y: oy + h * 0.44)
        )
        // Right wing upper edge out to tip
        p.addCurve(
            to: CGPoint(x: ox + w * 0.92, y: oy + h * 0.34),
            control1: CGPoint(x: ox + w * 0.62, y: oy + h * 0.44),
            control2: CGPoint(x: ox + w * 0.78, y: oy + h * 0.36)
        )
        // Right wing lower sweep back to center keel
        p.addCurve(
            to: CGPoint(x: ox + w * 0.50, y: oy + h * 0.72),
            control1: CGPoint(x: ox + w * 0.84, y: oy + h * 0.56),
            control2: CGPoint(x: ox + w * 0.66, y: oy + h * 0.68)
        )
        p.closeSubpath()
        return p
    }
}

/// Crisp 4-point zenith star spark floating above the Blueski wings.
struct BlueskiSparkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX, cy = rect.midY
        let rx = rect.width * 0.5, ry = rect.height * 0.5
        let pinch = 0.26
        var p = Path()
        p.move(to: CGPoint(x: cx, y: cy - ry))
        p.addQuadCurve(to: CGPoint(x: cx + rx, y: cy), control: CGPoint(x: cx + rx * pinch, y: cy - ry * pinch))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy + ry), control: CGPoint(x: cx + rx * pinch, y: cy + ry * pinch))
        p.addQuadCurve(to: CGPoint(x: cx - rx, y: cy), control: CGPoint(x: cx - rx * pinch, y: cy + ry * pinch))
        p.addQuadCurve(to: CGPoint(x: cx, y: cy - ry), control: CGPoint(x: cx - rx * pinch, y: cy - ry * pinch))
        p.closeSubpath()
        return p
    }
}

enum OrbVisualState: Equatable {
    case idle, listening, thinking, acting, attention
}

/// Original Blueski Liquid-Sky Crystal Orb — a sleek circular sky lens housing the
/// soaring white twin-wing emblem and zenith AI spark.
struct BlueskiOrbView: View {
    let size: CGFloat
    let state: OrbVisualState
    let trusted: Bool
    var micLevel: Double = 0
    var submitPulseID: UUID = UUID()
    @State private var pulse = false
    @State private var spin = false
    @State private var inkProgress: CGFloat = 0
    @State private var inkOpacity: Double = 0

    private var glowColor: Color {
        switch state {
        case .listening: return Color(red: 0.24, green: 0.86, blue: 1.0)
        case .thinking:  return Color(red: 0.35, green: 0.64, blue: 1.0)
        case .acting:    return Color(red: 0.22, green: 0.96, blue: 0.88)
        case .attention: return Color(red: 1.0, green: 0.68, blue: 0.22)
        case .idle:      return Color(red: 0.18, green: 0.68, blue: 1.0)
        }
    }

    var body: some View {
        ZStack {
            // Submitted-ink confirmation ripple when a voice or text prompt fires
            Circle()
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.95), Color(red: 0.36, green: 0.90, blue: 1.0)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: max(2.0, size * 0.055)
                )
                .frame(width: size, height: size)
                .scaleEffect(1.0 + inkProgress * 0.56)
                .opacity(inkOpacity)

            // Subtle breathing sky-ring halo when active (modulates softly with real mic amplitude while listening)
            Circle()
                .stroke(glowColor.opacity(state == .listening ? (0.28 + micLevel * 0.52) : (pulse ? 0.55 : 0.18)), lineWidth: max(1.8, size * 0.045))
                .frame(width: size, height: size)
                .scaleEffect(state == .listening ? (1.06 + CGFloat(micLevel) * 0.24) : (pulse ? 1.22 : 1.04))
                .opacity((state == .listening || state == .thinking || state == .acting) ? 1 : 0)
                .blur(radius: size * 0.04)
                .animation(.easeOut(duration: 0.08), value: micLevel)

            // Main crystal sky-lens sphere (deep zenith → cerulean → sunlit horizon glow)
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.04, green: 0.16, blue: 0.44),
                            Color(red: 0.07, green: 0.46, blue: 0.94),
                            Color(red: 0.24, green: 0.84, blue: 0.99)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color(red: 0.68, green: 0.98, blue: 1.0).opacity(0.65), Color.clear],
                                center: UnitPoint(x: 0.5, y: 0.94),
                                startRadius: 0,
                                endRadius: size * 0.46
                            )
                        )
                        .frame(width: size, height: size)
                )
                .overlay(
                    Ellipse()
                        .fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.46), Color.white.opacity(0.0)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: size * 0.66, height: size * 0.30)
                        .offset(y: -size * 0.27)
                        .blur(radius: size * 0.015)
                )
                .overlay(
                    Circle()
                        .strokeBorder(
                            AngularGradient(
                                colors: state == .thinking
                                    ? [Color.white.opacity(0.95), Color(red: 0.35, green: 0.94, blue: 1.0), Color(red: 0.08, green: 0.36, blue: 0.95), Color.white.opacity(0.95)]
                                    : [Color.white.opacity(0.70), Color(red: 0.55, green: 0.94, blue: 1.0).opacity(0.50), Color.white.opacity(0.18), Color.white.opacity(0.70)],
                                center: .center
                            ),
                            lineWidth: max(1.3, size * 0.030)
                        )
                        .rotationEffect(.degrees(state == .thinking && spin ? 360 : 0))
                        .frame(width: size, height: size)
                )
                .shadow(color: glowColor.opacity(state == .idle ? 0.42 : 0.68), radius: size * 0.16, y: size * 0.06)

            // Original Blueski emblem: soaring luminous white twin-wings + zenith spark
            ZStack {
                BlueskiSparkShape()
                    .fill(
                        LinearGradient(
                            colors: [Color.white, Color(red: 0.78, green: 0.97, blue: 1.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: size * 0.19, height: size * 0.19)
                    .offset(y: -size * 0.18)
                    .shadow(color: Color.white.opacity(0.75), radius: size * 0.05)

                BlueskiWingsShape()
                    .fill(
                        LinearGradient(
                            colors: [Color.white, Color(red: 0.86, green: 0.97, blue: 1.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: size * 0.64, height: size * 0.64)
                    .offset(y: size * 0.04)
                    .shadow(color: Color(red: 0.02, green: 0.14, blue: 0.42).opacity(0.42), radius: size * 0.04, y: size * 0.03)
            }

            // Subtle amber indicator badge only if Accessibility permission is off
            if !trusted {
                Circle()
                    .fill(Color.orange)
                    .frame(width: max(9, size * 0.19), height: max(9, size * 0.19))
                    .overlay(Circle().stroke(Color.white.opacity(0.95), lineWidth: 1.5))
                    .offset(x: size * 0.34, y: -size * 0.33)
            }
        }
        .frame(width: size * 1.28, height: size * 1.28)
        .scaleEffect(pulse && (state == .listening || state == .acting) ? 1.04 : 1.0)
        .onAppear { syncAnimations(for: state) }
        .onChange(of: state) { _, next in syncAnimations(for: next) }
        .onChange(of: submitPulseID) { _, _ in
            var reset = Transaction()
            reset.disablesAnimations = true
            withTransaction(reset) {
                inkProgress = 0
                inkOpacity = 0.92
            }
            withAnimation(.easeOut(duration: 0.44)) {
                inkProgress = 1.0
                inkOpacity = 0.0
            }
        }
    }

    private func syncAnimations(for next: OrbVisualState) {
        let shouldPulse = next == .listening || next == .thinking || next == .acting
        let shouldSpin = next == .thinking
        if shouldPulse {
            pulse = false
            withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: true)) {
                pulse = true
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { pulse = false }
        }
        if shouldSpin {
            spin = false
            withAnimation(.linear(duration: 2.5).repeatForever(autoreverses: false)) {
                spin = true
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { spin = false }
        }
    }
}

/// Crisp template menu bar icon rendered from the original Blueski twin-wings + zenith spark mark.
enum BlueskiBrandAssets {
    @MainActor static func menuBarImage() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { rect in
            let w = rect.width, h = rect.height
            NSColor.labelColor.setFill()

            // Twin wings
            let wings = NSBezierPath()
            wings.move(to: NSPoint(x: w * 0.50, y: h * 0.82))
            wings.curve(to: NSPoint(x: w * 0.06, y: h * 0.40),
                        controlPoint1: NSPoint(x: w * 0.33, y: h * 0.77),
                        controlPoint2: NSPoint(x: w * 0.14, y: h * 0.64))
            wings.curve(to: NSPoint(x: w * 0.50, y: h * 0.60),
                        controlPoint1: NSPoint(x: w * 0.21, y: h * 0.42),
                        controlPoint2: NSPoint(x: w * 0.37, y: h * 0.51))
            wings.curve(to: NSPoint(x: w * 0.94, y: h * 0.40),
                        controlPoint1: NSPoint(x: w * 0.63, y: h * 0.51),
                        controlPoint2: NSPoint(x: w * 0.79, y: h * 0.42))
            wings.curve(to: NSPoint(x: w * 0.50, y: h * 0.82),
                        controlPoint1: NSPoint(x: w * 0.86, y: h * 0.64),
                        controlPoint2: NSPoint(x: w * 0.67, y: h * 0.77))
            wings.close()
            wings.fill()

            // 4-point zenith spark above the wings
            let cx = w * 0.50, cy = h * 0.27, r = w * 0.17, p = r * 0.25
            let spark = NSBezierPath()
            spark.move(to: NSPoint(x: cx, y: cy - r))
            spark.curve(to: NSPoint(x: cx + r, y: cy), controlPoint1: NSPoint(x: cx + p, y: cy - p), controlPoint2: NSPoint(x: cx + p, y: cy - p))
            spark.curve(to: NSPoint(x: cx, y: cy + r), controlPoint1: NSPoint(x: cx + p, y: cy + p), controlPoint2: NSPoint(x: cx + p, y: cy + p))
            spark.curve(to: NSPoint(x: cx - r, y: cy), controlPoint1: NSPoint(x: cx - p, y: cy + p), controlPoint2: NSPoint(x: cx - p, y: cy + p))
            spark.curve(to: NSPoint(x: cx, y: cy - r), controlPoint1: NSPoint(x: cx - p, y: cy - p), controlPoint2: NSPoint(x: cx - p, y: cy - p))
            spark.close()
            spark.fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}
