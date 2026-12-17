import CoreGraphics
import Foundation

/// Require a material change followed by two stable samples. A caret blink,
/// an unchanged page or a continuing transition does not qualify.
struct SceneSettle {
    let reference:[UInt8]
    private var previous:[UInt8]?
    private var quietFrames = 0
    init(reference:[UInt8]) {self.reference = reference}
    mutating func ready(_ frame:[UInt8]) -> Bool {
        defer {previous = frame}
        guard let previous,
              (FrameGate.diff(before:reference,after:frame,threshold:14)?.changedFraction ?? 0) >= 0.025,
              (FrameGate.diff(before:previous,after:frame,threshold:14)?.changedFraction ?? 0) < 0.003
        else {quietFrames = 0; return false}
        quietFrames += 1
        return quietFrames >= 2
    }
    static func userTimed(_ request:String) -> Bool {
        request.range(of:#"(?i)\b(?:wait|pause|delay|timer|seconds?|minutes?|after|until|slowly|hold)\b|\d\s*(?:s|ms|secs?|min)\b"#,options:.regularExpression) != nil
    }
}

/// Result of a 256×160 luma pixel-diff comparison (normalized 0..1000 window rect).
struct FrameChange: Equatable, Sendable {
    let normX:Int
    let normY:Int
    let normW:Int
    let normH:Int
    let changedFraction:Double

    var summary:String {
        "changed=(\(normX),\(normY),\(normW)x\(normH), \(Int((changedFraction * 100).rounded()))%)"
    }
}

/// Ultra-fast (< 1 ms) 256×160 grayscale luma diff detector (inspired by Freefall's FrameGate).
/// Replaces blind post-action sleeps with true visual change detection & no-op click detection.
struct FrameGate: Sendable {
    static let cols = 256
    static let rows = 160
    var threshold:Int
    private(set) var baseline:[UInt8]?

    init(threshold:Int = 8) {
        self.threshold = threshold
    }

    static func sample(_ image:CGImage) -> [UInt8]? {
        let count = cols * rows
        var buf = [UInt8](repeating:0, count:count)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data:base,
                    width:cols,
                    height:rows,
                    bitsPerComponent:8,
                    bytesPerRow:cols,
                    space:colorSpace,
                    bitmapInfo:CGImageAlphaInfo.none.rawValue
                  ) else {return false}
            ctx.interpolationQuality = .low
            ctx.draw(image, in:CGRect(x:0, y:0, width:cols, height:rows))
            return true
        }
        return ok ? buf : nil
    }

    static func diff(before:[UInt8], after:[UInt8], threshold:Int = 8) -> FrameChange? {
        guard before.count == after.count, before.count == cols * rows else {return nil}
        var minC = Int.max, minR = Int.max, maxC = -1, maxR = -1
        var changedCount = 0
        for i in 0..<before.count {
            if abs(Int(after[i]) - Int(before[i])) > threshold {
                changedCount += 1
                let r = i / cols
                let c = i % cols
                if c < minC {minC = c}
                if c > maxC {maxC = c}
                if r < minR {minR = r}
                if r > maxR {maxR = r}
            }
        }
        guard changedCount >= 4, maxC >= minC, maxR >= minR else {return nil}
        let nx = Int((Double(minC) / Double(cols) * 1000.0).rounded())
        let ny = Int((Double(minR) / Double(rows) * 1000.0).rounded())
        let nw = max(1, Int((Double(maxC - minC + 1) / Double(cols) * 1000.0).rounded()))
        let nh = max(1, Int((Double(maxR - minR + 1) / Double(rows) * 1000.0).rounded()))
        let frac = Double(changedCount) / Double(before.count)
        return FrameChange(normX:nx, normY:ny, normW:nw, normH:nh, changedFraction:frac)
    }

    mutating func prime(with image:CGImage) {
        baseline = Self.sample(image)
    }

    mutating func feed(_ image:CGImage) -> FrameChange? {
        guard let current = Self.sample(image) else {return nil}
        guard let prev = baseline else {
            baseline = current
            return FrameChange(normX:0, normY:0, normW:1000, normH:1000, changedFraction:1.0)
        }
        let delta = Self.diff(before:prev, after:current, threshold:threshold)
        if delta != nil {
            baseline = current
        }
        return delta
    }

    /// Poll ScreenCaptureKit briefly until pixels visibly react (often 25–65 ms instead of blind 240 ms waits!),
    /// or return (latestImage, nil) if the screen never changed (indicating a possible missed/no-op click).
    /// Pass `beforeGrid` (from `Observation.rawGrid`) to compare unannotated raw frames with zero re-sampling overhead.
    static func waitForReaction(
        pid:pid_t,
        beforeImage:CGImage?,
        beforeGrid:[UInt8]? = nil,
        maxWaitMs:Int = 280,
        maxEdge:CGFloat = 800
    ) async -> (image:CGImage?, change:FrameChange?, waitMs:Int) {
        let start = ProcessInfo.processInfo.systemUptime
        guard CGPreflightScreenCaptureAccess() else {
            try? await Task.sleep(nanoseconds:50_000_000)
            return (nil, nil, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
        }
        let baselineGrid = beforeGrid ?? beforeImage.flatMap {sample($0)}
        let deadline = start + Double(maxWaitMs) / 1000.0
        var latest:CGImage? = nil
        var attempt = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            if Task.isCancelled {break}
            let sleepNs:UInt64 = attempt == 0 ? 25_000_000 : 35_000_000
            try? await Task.sleep(nanoseconds:sleepNs)
            if Task.isCancelled {break}
            attempt += 1
            if let snap = try? await WindowReader.capture(pid, maxEdge:maxEdge) {
                latest = snap
                if let baselineGrid, let afterGrid = sample(snap),
                   let ch = diff(before:baselineGrid, after:afterGrid) {
                    let ms = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
                    return (snap, ch, ms)
                }
                if baselineGrid == nil {
                    let ms = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
                    return (snap, nil, ms)
                }
            }
        }
        let ms = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
        return (latest, nil, ms)
    }
}
