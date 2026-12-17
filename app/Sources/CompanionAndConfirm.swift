import AppKit
import CoreGraphics
import SwiftUI

/// Visual patch cropper and pre-click movement detector (prevents clicking a target that shifted under the confirmation pill).
enum VisualPatchGuard {
    static let patchWidth = 240
    static let patchHeight = 108

    /// Crop a `240×108` region centered on a normalized `0..1000` coordinate inside `image`, returning the cropped image and marker point inside the crop.
    static func crop(image: CGImage, normPoint: NormalizedPoint) -> (crop: CGImage, marker: CGPoint)? {
        let iw = image.width, ih = image.height
        guard iw > 4, ih > 4 else { return nil }
        let cw = min(patchWidth, iw)
        let ch = min(patchHeight, ih)
        let px = Int((Double(normPoint.x) / 1000.0 * Double(iw)).rounded())
        let py = Int((Double(normPoint.y) / 1000.0 * Double(ih)).rounded())
        let ox = min(max(0, px - cw / 2), iw - cw)
        let oy = min(max(0, py - ch / 2), ih - ch)
        guard let sub = image.cropping(to: CGRect(x: ox, y: oy, width: cw, height: ch)) else { return nil }
        let mx = CGFloat(min(cw - 1, max(0, px - ox)))
        let my = CGFloat(min(ch - 1, max(0, py - oy)))
        return (sub, CGPoint(x: mx, y: my))
    }

    /// Compare two same-sized target patches in RGBA space. Allows minor JPEG noise / blinking carets (<0.4% pixels shifted by >84 L1 RGB),
    /// but rejects shifted buttons, new popups, or page navigation underneath an approved click.
    static func matches(before: CGImage, after: CGImage) -> Bool {
        let w = before.width, h = before.height
        guard w > 0, h > 0, after.width == w, after.height == h else { return false }
        let bytesPerRow = w * 4
        let count = bytesPerRow * h
        guard let a = rgbaBytes(before, width: w, height: h),
              let b = rgbaBytes(after, width: w, height: h),
              a.count == count, b.count == count else { return false }
        let limit = max(12, min(360, Int(ceil(Double(w * h) * 0.004))))
        var diff = 0
        var i = 0
        while i < count {
            let dr = abs(Int(a[i]) - Int(b[i]))
            let dg = abs(Int(a[i + 1]) - Int(b[i + 1]))
            let db = abs(Int(a[i + 2]) - Int(b[i + 2]))
            if dr + dg + db > 84 {
                diff += 1
                if diff > limit { return false }
            }
            i += 4
        }
        return true
    }

    private static func rgbaBytes(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: info) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? buf : nil
    }
}

/// Visual state for the click-through flying companion overlay.
enum CompanionMood: String, Equatable {
    case idle
    case listening
    case thinking
    case working
    case hovering
    case paused
    case done
    case error

    var tint: NSColor {
        switch self {
        case .idle: return NSColor(red: 0.42, green: 0.84, blue: 1.0, alpha: 0.85)
        case .listening: return NSColor(red: 0.28, green: 0.88, blue: 0.72, alpha: 0.95)
        case .thinking: return NSColor(red: 0.62, green: 0.68, blue: 1.0, alpha: 0.95)
        case .working: return NSColor(red: 0.25, green: 0.80, blue: 1.0, alpha: 0.98)
        case .hovering: return NSColor(red: 1.0, green: 0.74, blue: 0.26, alpha: 0.98)
        case .paused: return NSColor(red: 1.0, green: 0.66, blue: 0.24, alpha: 0.96)
        case .done: return NSColor(red: 0.30, green: 0.92, blue: 0.62, alpha: 0.98)
        case .error: return NSColor(red: 1.0, green: 0.38, blue: 0.38, alpha: 0.98)
        }
    }
}

/// Click-through floating companion halo that smoothly flies to target coordinates/controls during Working, Guide, Dry-run, and Confirm states.
@MainActor final class CompanionOverlay {
    static var enabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "flyingCompanion") != nil {
                return UserDefaults.standard.bool(forKey: "flyingCompanion")
            }
            return true
        }
        set { UserDefaults.standard.set(newValue, forKey: "flyingCompanion") }
    }

    private var panel: NSPanel?
    private var badgeField: NSTextField?
    private var orbLayer: CALayer?
    private var ringLayer: CALayer?
    private var trailPanels: [NSPanel] = []
    private var hideTask: Task<Void, Never>?
    private(set) var lastPoint: CGPoint?
    private(set) var mood: CompanionMood = .idle

    private var canPresentUI: Bool {
        Self.enabled && NSApp != nil && NSApp.delegate != nil && NSScreen.screens.first != nil
    }

    /// Smoothly glide the flying companion to a top-left CG screen point with a subtle motion trail and optional short label.
    func fly(to cgPoint: CGPoint, mood: CompanionMood, label: String? = nil, autoHideAfter: TimeInterval? = nil) {
        self.mood = mood
        let prev = lastPoint
        lastPoint = cgPoint
        hideTask?.cancel()
        hideTask = nil
        guard canPresentUI, let top = NSScreen.screens.first?.frame.maxY else { return }

        if let prev, hypot(cgPoint.x - prev.x, cgPoint.y - prev.y) > 48 {
            spawnTrail(from: prev, to: cgPoint, tint: mood.tint, screenTop: top)
        }

        let trimmed = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let badgeText = trimmed.isEmpty ? "" : String(trimmed.prefix(34))
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let textW = badgeText.isEmpty ? 0 : ceil((badgeText as NSString).size(withAttributes: [.font: font]).width) + 18
        let orbD: CGFloat = 28
        let totalW = max(orbD + 8, orbD + (textW > 0 ? textW + 8 : 8))
        let totalH: CGFloat = 34
        let appKitY = top - cgPoint.y - totalH / 2
        let frame = NSRect(x: cgPoint.x - orbD / 2 - 4, y: appKitY, width: totalW, height: totalH)

        let p = ensurePanel(frame: frame)
        orbLayer?.backgroundColor = mood.tint.withAlphaComponent(0.24).cgColor
        orbLayer?.borderColor = mood.tint.cgColor
        ringLayer?.borderColor = mood.tint.withAlphaComponent(0.55).cgColor

        if let bf = badgeField {
            if badgeText.isEmpty {
                bf.isHidden = true
            } else {
                bf.stringValue = badgeText
                bf.isHidden = false
                bf.frame = NSRect(x: orbD + 10, y: 6, width: textW, height: 22)
                bf.layer?.borderColor = mood.tint.withAlphaComponent(0.75).cgColor
            }
        }

        if p.isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                p.animator().setFrame(frame, display: true)
            }
        } else {
            p.setFrame(frame, display: true)
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                p.animator().alphaValue = 1
            }
        }

        if let autoHideAfter {
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(autoHideAfter * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.hide()
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        panel?.orderOut(nil)
        trailPanels.forEach { $0.orderOut(nil) }
        trailPanels.removeAll()
        mood = .idle
    }

    private func ensurePanel(frame: NSRect) -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.backgroundColor = .clear
        p.isOpaque = false
        p.level = .floating
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]

        let outer = CALayer()
        outer.frame = CGRect(x: 1, y: 0, width: 34, height: 34)
        outer.cornerRadius = 17
        outer.borderWidth = 1.5
        root.layer?.addSublayer(outer)
        ringLayer = outer

        let orb = CALayer()
        orb.frame = CGRect(x: 4, y: 3, width: 28, height: 28)
        orb.cornerRadius = 14
        orb.borderWidth = 2.2
        orb.shadowColor = NSColor.black.cgColor
        orb.shadowOpacity = 0.35
        orb.shadowRadius = 6
        root.layer?.addSublayer(orb)
        orbLayer = orb

        let dot = CALayer()
        dot.frame = CGRect(x: 10, y: 10, width: 8, height: 8)
        dot.cornerRadius = 4
        dot.backgroundColor = NSColor.white.cgColor
        orb.addSublayer(dot)

        let badge = NSTextField(labelWithString: "")
        badge.alignment = .center
        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        badge.textColor = .white
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 11
        badge.layer?.backgroundColor = NSColor(red: 0.04, green: 0.09, blue: 0.17, alpha: 0.90).cgColor
        badge.layer?.borderWidth = 1.0
        badge.isHidden = true
        root.addSubview(badge)
        badgeField = badge

        p.contentView = root
        panel = p
        return p
    }

    private func spawnTrail(from a: CGPoint, to b: CGPoint, tint: NSColor, screenTop: CGFloat) {
        let steps = 4
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps + 1)
            let x = a.x + (b.x - a.x) * t
            let y = a.y + (b.y - a.y) * t
            let sz: CGFloat = 6 + t * 5
            let f = NSRect(x: x - sz / 2, y: screenTop - y - sz / 2, width: sz, height: sz)
            let dotPanel = NSPanel(contentRect: f, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            dotPanel.backgroundColor = .clear
            dotPanel.isOpaque = false
            dotPanel.level = .floating
            dotPanel.ignoresMouseEvents = true
            dotPanel.hidesOnDeactivate = false
            dotPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let v = NSView(frame: NSRect(origin: .zero, size: f.size))
            v.wantsLayer = true
            v.layer?.cornerRadius = sz / 2
            v.layer?.backgroundColor = tint.withAlphaComponent(0.32 * t).cgColor
            dotPanel.contentView = v
            dotPanel.orderFrontRegardless()
            trailPanels.append(dotPanel)
            Task { @MainActor [weak self, weak dotPanel] in
                try? await Task.sleep(nanoseconds: UInt64((140 + i * 45)) * 1_000_000)
                if let dotPanel {
                    dotPanel.orderOut(nil)
                    self?.trailPanels.removeAll { $0 === dotPanel }
                }
            }
        }
    }
}

/// Payload for the floating non-activating confirmation countdown pill (with optional visual target crop & crosshair).
struct ConfirmPillRequest {
    let title: String
    let detail: String
    let targetPoint: CGPoint?
    let previewCrop: CGImage?
    let previewMarker: CGPoint?
    let countdownSeconds: Int
    let isSensitive: Bool
}

@MainActor final class ConfirmPillState: ObservableObject {
    @Published var title: String = ""
    @Published var detail: String = ""
    @Published var previewImage: NSImage? = nil
    @Published var previewMarker: CGPoint? = nil
    @Published var previewSize: CGSize = .zero
    @Published var remaining: Int = 20
    @Published var total: Int = 20
    @Published var isSensitive: Bool = false
}

private struct ConfirmPillView: View {
    @ObservedObject var state: ConfirmPillState
    let onApprove: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: state.isSensitive ? "exclamationmark.shield.fill" : "hand.raised.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(state.isSensitive ? Color.orange : Color(red: 0.46, green: 0.86, blue: 1.0))
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if !state.detail.isEmpty {
                        Text(state.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                Text("\(state.remaining)s")
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundStyle(state.remaining <= 5 ? Color.orange : Color.white.opacity(0.78))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.white.opacity(0.10), in: Capsule())
            }

            if let img = state.previewImage {
                ZStack(alignment: .topLeading) {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 240, height: 108)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 1))
                    if let m = state.previewMarker, state.previewSize.width > 0, state.previewSize.height > 0 {
                        let sx = m.x / state.previewSize.width * 240.0
                        let sy = m.y / state.previewSize.height * 108.0
                        ZStack {
                            Circle()
                                .stroke(Color(red: 0.46, green: 0.86, blue: 1.0), lineWidth: 2)
                                .frame(width: 22, height: 22)
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 5, height: 5)
                        }
                        .position(x: min(232, max(8, sx)), y: min(100, max(8, sy)))
                    }
                }
            }

            // Progress bar showing time left before fail-safe auto-cancel.
            GeometryReader { geo in
                let frac = state.total > 0 ? max(0, min(1, CGFloat(state.remaining) / CGFloat(state.total))) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule()
                        .fill(state.isSensitive ? Color.orange : Color(red: 0.46, green: 0.86, blue: 1.0))
                        .frame(width: geo.size.width * frac)
                        .animation(.linear(duration: 0.9), value: state.remaining)
                }
            }
            .frame(height: 3)

            HStack(spacing: 8) {
                Text("Auto-cancels in \(state.remaining)s")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.58))
                Spacer()
                Button("Cancel") { onCancel() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                    .padding(.horizontal, 11).padding(.vertical, 5)
                    .background(.white.opacity(0.10), in: Capsule())
                Button("Now") { onApprove() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 13).padding(.vertical, 5)
                    .background(state.isSensitive ? Color.orange : Color(red: 0.46, green: 0.86, blue: 1.0), in: Capsule())
            }
        }
        .padding(12)
        .frame(width: 316)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(red: 0.04, green: 0.08, blue: 0.15).opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder((state.isSensitive ? Color.orange : Color(red: 0.46, green: 0.86, blue: 1.0)).opacity(0.55), lineWidth: 1.2)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .padding(18)
        .preferredColorScheme(.dark)
    }
}

/// Manages a floating non-activating confirmation countdown pill right near the proposed target.
/// Countdown is strictly fail-safe: reaching 0 automatically cancels the action (never clicks blindly).
@MainActor final class ConfirmPillController {
    private var panel: NSPanel?
    private let state = ConfirmPillState()
    private var timerTask: Task<Void, Never>?
    private var onApprove: (() -> Void)?
    private var onCancel: (() -> Void)?

    var isVisible: Bool { panel?.isVisible == true }

    func show(_ req: ConfirmPillRequest, onApprove: @escaping () -> Void, onCancel: @escaping () -> Void) {
        dismiss()
        self.onApprove = onApprove
        self.onCancel = onCancel
        state.title = req.title
        state.detail = req.detail
        state.isSensitive = req.isSensitive
        state.total = max(5, req.countdownSeconds)
        state.remaining = state.total
        if let cg = req.previewCrop {
            state.previewImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            state.previewSize = CGSize(width: cg.width, height: cg.height)
            state.previewMarker = req.previewMarker
        } else {
            state.previewImage = nil
            state.previewMarker = nil
            state.previewSize = .zero
        }

        // Only mount real AppKit NSPanel when running inside a live GUI app (never block headless unit tests).
        guard NSApp != nil, NSApp.delegate != nil, let primary = NSScreen.screens.first else { return }
        let host = NSHostingView(rootView: ConfirmPillView(
            state: state,
            onApprove: { [weak self] in
                let cb = self?.onApprove
                self?.dismiss()
                cb?()
            },
            onCancel: { [weak self] in
                let cb = self?.onCancel
                self?.dismiss()
                cb?()
            }
        ))
        host.sizingOptions = []
        let fitted = host.fittingSize
        let pillW: CGFloat = max(352, ceil(fitted.width))
        let pillH: CGFloat = max(req.previewCrop != nil ? 268 : 156, ceil(fitted.height))
        let primaryTop = primary.frame.maxY
        let targetAppKitPt: CGPoint? = req.targetPoint.map { CGPoint(x: $0.x, y: primaryTop - $0.y) }
        let targetScreen = targetAppKitPt.flatMap { pt in NSScreen.screens.first { $0.frame.contains(pt) } } ?? primary
        let vis = targetScreen.visibleFrame
        let x: CGFloat
        let y: CGFloat
        if let pt = targetAppKitPt {
            let desiredX = pt.x + 20
            let desiredY = pt.y - pillH / 2
            x = (desiredX + pillW < vis.maxX - 8) ? max(vis.minX + 8, desiredX) : max(vis.minX + 8, pt.x - pillW - 20)
            y = min(max(vis.minY + 8, desiredY), vis.maxY - pillH - 8)
        } else {
            x = vis.midX - pillW / 2
            y = vis.maxY - pillH - 100
        }

        let p = NSPanel(contentRect: NSRect(x: x, y: y, width: pillW, height: pillH), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.backgroundColor = .clear
        p.isOpaque = false
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = host
        p.orderFrontRegardless()
        panel = p

        timerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.state.remaining > 0 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                self.state.remaining -= 1
            }
            guard !Task.isCancelled else { return }
            let cb = self.onCancel
            self.dismiss()
            cb?()
        }
    }

    func dismiss() {
        timerTask?.cancel()
        timerTask = nil
        panel?.orderOut(nil)
        panel = nil
        onApprove = nil
        onCancel = nil
    }
}

/// Pure top-centered panel geometry calculator.
/// Uses an immutable user anchor (`anchorCenterX`, `anchorTopY`) and even widths so repeated
/// hover/toast/drawer resizes never drift left from AppKit integral `origin.x` rounding.
enum PanelAnchorLayout {
    static func normalizedSize(for size: CGSize) -> CGSize {
        let rawW = max(92, ceil(size.width))
        let w = Int(rawW) % 2 == 0 ? rawW : rawW + 1
        let h = max(92, ceil(size.height))
        return CGSize(width: w, height: h)
    }

    static func frame(for size: CGSize, anchorCenterX: CGFloat, anchorTopY: CGFloat, in screen: NSRect) -> NSRect {
        let s = normalizedSize(for: size)
        let cx = round(anchorCenterX)
        let top = round(anchorTopY)
        let minX = ceil(screen.minX + 8)
        let maxX = max(minX, floor(screen.maxX - s.width - 8))
        let newX = min(max(minX, cx - s.width / 2), maxX)
        let minY = ceil(screen.minY + 8)
        let newY = max(minY, top - s.height)
        return NSRect(x: newX, y: newY, width: s.width, height: s.height)
    }

    /// Decide whether a mouse click in another application should auto-collapse the expanded drawer back to the orb.
    static func shouldCollapseOnOutsideClick(
        expanded: Bool,
        busy: Bool,
        returning: Bool,
        hasAgentChannel: Bool,
        hasPendingApproval: Bool,
        cameraActive: Bool,
        sinceExpanded: TimeInterval
    ) -> Bool {
        guard expanded, sinceExpanded >= 0.15 else { return false }
        guard !busy, !returning, !hasAgentChannel, !hasPendingApproval, !cameraActive else { return false }
        return true
    }
}
