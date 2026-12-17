import AppKit
import CoreGraphics

// Generates Blueski.icns with the original Blueski Liquid-Sky Horizon emblem:
// a deep zenith-to-horizon sky squircle, luminous sky-arc halo, sweeping white twin-wings, and 4-point zenith spark.
func renderIcon(px: Int, to url: URL) {
    let s = CGFloat(px)
    let space = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: 1, y: -1)

    // 1. macOS squircle card with atmospheric zenith-to-sunlit-horizon sky gradient
    let inset = s * 0.08
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = s * 0.22
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.04, color: CGColor(red: 0.01, green: 0.06, blue: 0.20, alpha: 0.45))
    ctx.addPath(cardPath)
    ctx.setFillColor(CGColor(red: 0.04, green: 0.16, blue: 0.44, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    // Vertical true sky gradient: deep zenith -> electric azure -> sunlit horizon cyan
    let skyGrad = CGGradient(
        colorsSpace: space,
        colors: [
            CGColor(red: 0.03, green: 0.12, blue: 0.36, alpha: 1),
            CGColor(red: 0.06, green: 0.42, blue: 0.92, alpha: 1),
            CGColor(red: 0.24, green: 0.84, blue: 0.99, alpha: 1)
        ] as CFArray,
        locations: [0.0, 0.56, 1.0]
    )!
    ctx.drawLinearGradient(skyGrad, start: CGPoint(x: s * 0.5, y: inset), end: CGPoint(x: s * 0.5, y: s - inset), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // Luminous horizon sun-glow rising from the lower center
    let horizon = CGGradient(
        colorsSpace: space,
        colors: [
            CGColor(red: 0.78, green: 0.99, blue: 1.0, alpha: 0.72),
            CGColor(red: 0.32, green: 0.86, blue: 1.0, alpha: 0.20),
            CGColor(red: 0.10, green: 0.50, blue: 0.95, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.drawRadialGradient(horizon, startCenter: CGPoint(x: s * 0.5, y: s * 0.86), startRadius: 0, endCenter: CGPoint(x: s * 0.5, y: s * 0.82), endRadius: s * 0.48, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // Subtle delicate atmospheric arc ring behind the wings
    ctx.saveGState()
    let arcRect = CGRect(x: s * 0.18, y: s * 0.18, width: s * 0.64, height: s * 0.64)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1, s * 0.008))
    ctx.strokeEllipse(in: arcRect)
    ctx.restoreGState()

    // Upper crystal glass specular highlight
    let gloss = CGGradient(
        colorsSpace: space,
        colors: [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.28),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(gloss, start: CGPoint(x: s * 0.5, y: inset), end: CGPoint(x: s * 0.5, y: s * 0.44), options: [])
    ctx.restoreGState()

    // Hairline glass bezel on squircle
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.setStrokeColor(CGColor(red: 0.80, green: 0.97, blue: 1.0, alpha: 0.45))
    ctx.setLineWidth(max(1, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    // 2. Original Blueski Emblem: Sweeping pure-white twin sky-wings
    let boxW = s * 0.62, boxH = s * 0.62
    let ox = (s - boxW) * 0.5
    let oy = (s - boxH) * 0.5 + s * 0.045
    let wings = CGMutablePath()
    wings.move(to: CGPoint(x: ox + boxW * 0.50, y: oy + boxH * 0.72))
    wings.addCurve(
        to: CGPoint(x: ox + boxW * 0.08, y: oy + boxH * 0.34),
        control1: CGPoint(x: ox + boxW * 0.34, y: oy + boxH * 0.68),
        control2: CGPoint(x: ox + boxW * 0.16, y: oy + boxH * 0.56)
    )
    wings.addCurve(
        to: CGPoint(x: ox + boxW * 0.50, y: oy + boxH * 0.53),
        control1: CGPoint(x: ox + boxW * 0.22, y: oy + boxH * 0.36),
        control2: CGPoint(x: ox + boxW * 0.38, y: oy + boxH * 0.44)
    )
    wings.addCurve(
        to: CGPoint(x: ox + boxW * 0.92, y: oy + boxH * 0.34),
        control1: CGPoint(x: ox + boxW * 0.62, y: oy + boxH * 0.44),
        control2: CGPoint(x: ox + boxW * 0.78, y: oy + boxH * 0.36)
    )
    wings.addCurve(
        to: CGPoint(x: ox + boxW * 0.50, y: oy + boxH * 0.72),
        control1: CGPoint(x: ox + boxW * 0.84, y: oy + boxH * 0.56),
        control2: CGPoint(x: ox + boxW * 0.66, y: oy + boxH * 0.68)
    )
    wings.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.022), blur: s * 0.05, color: CGColor(red: 0.01, green: 0.10, blue: 0.32, alpha: 0.45))
    ctx.addPath(wings)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(wings)
    ctx.clip()
    let wingGrad = CGGradient(
        colorsSpace: space,
        colors: [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
            CGColor(red: 0.84, green: 0.96, blue: 1.0, alpha: 1.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(wingGrad, start: CGPoint(x: s * 0.5, y: oy + boxH * 0.32), end: CGPoint(x: s * 0.5, y: oy + boxH * 0.74), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()

    // 3. Radiant 4-point zenith AI spark floating cleanly above the wing valley
    let scx = s * 0.50, scy = s * 0.34
    let sr = s * 0.095, sp = sr * 0.25
    let spark = CGMutablePath()
    spark.move(to: CGPoint(x: scx, y: scy - sr))
    spark.addQuadCurve(to: CGPoint(x: scx + sr, y: scy), control: CGPoint(x: scx + sp, y: scy - sp))
    spark.addQuadCurve(to: CGPoint(x: scx, y: scy + sr), control: CGPoint(x: scx + sp, y: scy + sp))
    spark.addQuadCurve(to: CGPoint(x: scx - sr, y: scy), control: CGPoint(x: scx - sp, y: scy + sp))
    spark.addQuadCurve(to: CGPoint(x: scx, y: scy - sr), control: CGPoint(x: scx - sp, y: scy - sp))
    spark.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.055, color: CGColor(red: 0.85, green: 0.98, blue: 1.0, alpha: 0.95))
    ctx.addPath(spark)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    let img = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: img)
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: url)
}

let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/Blueski.iconset"
let fm = FileManager.default
try? fm.removeItem(atPath: dir)
try! fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")
]
for (px, name) in sizes {
    renderIcon(px: px, to: URL(fileURLWithPath: dir + "/" + name))
}
print("Generated original Blueski wings+spark iconset at \(dir)")
