import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Telemetry snapshot for continuous background frame capture, change-only deduplication, and injection timing.
struct FrameFeedTelemetry: Equatable, Sendable {
    var framesReceived: Int = 0
    var changedFramesKept: Int = 0
    var staticFramesMerged: Int = 0
    var lastFrameReceivedMs: Int64 = 0
    var lastFrameEnqueuedMs: Int64 = 0
    var lastFrameInjectedMs: Int64 = 0
    var lastQuietWaitMs: Int = 0
    var lastActionDispatchMs: Int = 0
}

/// Immutable captured window frame accompanied by its 256×160 luma grid and monotonic capture timestamps.
struct CapturedFrame: @unchecked Sendable {
    let sequence: UInt64
    let pid: pid_t
    let windowID: CGWindowID
    let image: CGImage
    let grid: [UInt8]
    let change: FrameChange
    let receivedUptimeMs: Int64
    let enqueuedUptimeMs: Int64

    func jpegBase64(quality: CGFloat = 0.82) -> String? {
        WindowReader.jpegData(image, quality: quality)?.base64EncodedString()
    }
}

/// Pure, thread-agnostic state machine that keeps ONLY frames with visible luma changes,
/// merges consecutive static frames cleanly, enforces a post-click quiet period, and scrubs
/// buffered pixels immediately when privacy guards pause capture.
struct ChangedFrameBuffer: Sendable {
    private let threshold: Int
    private let minChangedFraction: Double
    private(set) var pausedForPrivacy = false
    private(set) var latest: CapturedFrame?
    private var ringFrames: [CapturedFrame] = []
    private(set) var speechOnset: CapturedFrame?
    private var lastGrid: [UInt8]?
    private var lastPID: pid_t = 0
    private var lastWindowID: CGWindowID = 0
    private(set) var sequence: UInt64 = 0
    private(set) var quietUntilMs: Int64 = 0
    private(set) var telemetry = FrameFeedTelemetry()

    init(threshold: Int = 10, minChangedFraction: Double = 0.002) {
        self.threshold = threshold
        self.minChangedFraction = minChangedFraction
    }

    static func uptimeMs() -> Int64 {
        Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
    }

    mutating func setPrivacyPaused(_ paused: Bool) {
        pausedForPrivacy = paused
        if paused {
            latest = nil
            ringFrames.removeAll(keepingCapacity: false)
            speechOnset = nil
            lastGrid = nil
        }
    }

    mutating func markActionDispatched(quietPeriodMs: Int64 = 85, nowMs: Int64 = uptimeMs()) {
        let clamped = max(0, min(quietPeriodMs, 1500))
        quietUntilMs = max(quietUntilMs, nowMs + clamped)
    }

    mutating func noteDispatchLatency(_ ms: Int) {
        telemetry.lastActionDispatchMs = max(0, ms)
    }

    mutating func noteQuietWait(_ ms: Int) {
        telemetry.lastQuietWaitMs = max(0, ms)
    }

    mutating func clear() {
        latest = nil
        ringFrames.removeAll(keepingCapacity: false)
        speechOnset = nil
        lastGrid = nil
        lastPID = 0
        lastWindowID = 0
        quietUntilMs = 0
    }

    mutating func pinSpeechOnset() -> CapturedFrame? {
        guard !pausedForPrivacy, let latest else { return nil }
        speechOnset = latest
        return latest
    }

    mutating func consumeSpeechOnset() -> CapturedFrame? {
        guard !pausedForPrivacy else {
            speechOnset = nil
            return nil
        }
        defer { speechOnset = nil }
        return speechOnset
    }

    /// Feed a newly captured frame; static frames are dropped & merged (returns `nil`),
    /// while changed frames replace `latest` immediately.
    @discardableResult
    mutating func ingest(
        pid: pid_t,
        windowID: CGWindowID,
        image: CGImage,
        grid: [UInt8],
        nowMs: Int64 = uptimeMs()
    ) -> CapturedFrame? {
        guard !pausedForPrivacy else { return nil }
        telemetry.framesReceived += 1
        telemetry.lastFrameReceivedMs = nowMs

        let sameTarget = (pid == lastPID && windowID == lastWindowID)
        let detectedChange: FrameChange
        if sameTarget, let prev = lastGrid {
            guard let diff = FrameGate.diff(before: prev, after: grid, threshold: threshold),
                  diff.changedFraction >= minChangedFraction else {
                telemetry.staticFramesMerged += 1
                return nil
            }
            detectedChange = diff
        } else {
            detectedChange = FrameChange(normX: 0, normY: 0, normW: 1000, normH: 1000, changedFraction: 1.0)
        }

        sequence &+= 1
        let enqueuedMs = Self.uptimeMs()
        let frame = CapturedFrame(
            sequence: sequence,
            pid: pid,
            windowID: windowID,
            image: image,
            grid: grid,
            change: detectedChange,
            receivedUptimeMs: nowMs,
            enqueuedUptimeMs: enqueuedMs
        )
        lastPID = pid
        lastWindowID = windowID
        lastGrid = grid
        latest = frame
        ringFrames.append(frame)
        if ringFrames.count > 2 {
            ringFrames.removeFirst(ringFrames.count - 2)
        }
        telemetry.changedFramesKept += 1
        telemetry.lastFrameEnqueuedMs = enqueuedMs
        return frame
    }

    /// Inject the newest changed frame if newer than `afterSequence` (or latest overall when `allowSame == true`),
    /// only after any active post-action quiet period expires.
    mutating func takeForInjection(
        afterSequence: UInt64 = 0,
        allowSame: Bool = false,
        nowMs: Int64 = uptimeMs()
    ) -> CapturedFrame? {
        guard !pausedForPrivacy, nowMs >= quietUntilMs, let latest else { return nil }
        guard allowSame || latest.sequence > afterSequence else { return nil }
        telemetry.lastFrameInjectedMs = nowMs
        return latest
    }
}

/// Continuous ScreenCaptureKit (`SCStream`) changed-frame service.
/// Keeps a live OS frame stream running in the background during active/voice sessions
/// so the loop pulls the newest changed frame in ~0 ms instead of taking per-turn screenshots.
final class LiveScreenFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = LiveScreenFeed()

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "local.blueski.desktop.framefeed", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var buffer = ChangedFrameBuffer()
    private var stream: SCStream?
    private var activePID: pid_t = 0
    private var activeWindowID: CGWindowID = 0
    private var activeBundleID: String?
    private var activeMaxEdge: CGFloat = 1560
    private var starting = false

    private override init() {
        super.init()
    }

    var currentTelemetry: FrameFeedTelemetry {
        lock.withLock { buffer.telemetry }
    }

    var latestSequence: UInt64 {
        lock.withLock { buffer.sequence }
    }

    var isStreaming: Bool {
        lock.withLock { stream != nil }
    }

    func setPrivacyPaused(_ paused: Bool) {
        let shouldStop: Bool = lock.withLock {
            buffer.setPrivacyPaused(paused)
            return paused && stream != nil
        }
        if shouldStop {
            stop()
        }
    }

    func markActionDispatched(quietPeriodMs: Int64 = 85) {
        lock.withLock {
            buffer.markActionDispatched(quietPeriodMs: quietPeriodMs)
        }
    }

    func noteDispatchLatency(_ ms: Int) {
        lock.withLock {
            buffer.noteDispatchLatency(ms)
        }
    }

    /// Push a raw `CGImage` captured externally (or by tests) into the changed-frame buffer.
    @discardableResult
    func ingestExternal(image: CGImage, pid: pid_t, windowID: CGWindowID, bundleID: String? = nil) -> CapturedFrame? {
        guard !WindowReader.excluded(bundleID), let grid = FrameGate.sample(image) else { return nil }
        return lock.withLock {
            buffer.ingest(pid: pid, windowID: windowID, image: image, grid: grid)
        }
    }

    func latestFrame(for pid: pid_t, windowID: CGWindowID, allowSame: Bool = true, afterSequence: UInt64 = 0) -> CapturedFrame? {
        lock.withLock {
            guard let f = buffer.takeForInjection(afterSequence: afterSequence, allowSame: allowSame) else { return nil }
            guard f.pid == pid, f.windowID == windowID else { return nil }
            return f
        }
    }

    @discardableResult
    func captureSpeechOnset() -> CapturedFrame? {
        lock.withLock { buffer.pinSpeechOnset() }
    }

    func consumeSpeechOnset(for pid: pid_t? = nil, windowID: CGWindowID? = nil) -> CapturedFrame? {
        lock.withLock {
            guard let onset = buffer.consumeSpeechOnset() else { return nil }
            if let pid, onset.pid != pid { return nil }
            if let windowID, onset.windowID != windowID { return nil }
            return onset
        }
    }

    /// Extract a high-resolution crop straight from the latest buffered `SCStream` frame (zero extra capture cost).
    func cropRegion(_ region: InspectRegion, pid: pid_t, windowID: CGWindowID) -> CGImage? {
        guard let frame = latestFrame(for: pid, windowID: windowID, allowSame: true) else { return nil }
        return Self.crop(image: frame.image, region: region)
    }

    static func crop(image: CGImage, region: InspectRegion) -> CGImage? {
        let fw = CGFloat(image.width)
        let fh = CGFloat(image.height)
        guard fw >= 20, fh >= 20 else { return nil }
        let rect = CGRect(
            x: (fw * CGFloat(region.x) / 1000.0).rounded(.down),
            y: (fh * CGFloat(region.y) / 1000.0).rounded(.down),
            width: max(8.0, (fw * CGFloat(region.w) / 1000.0).rounded(.up)),
            height: max(8.0, (fh * CGFloat(region.h) / 1000.0).rounded(.up))
        ).intersection(CGRect(x: 0, y: 0, width: fw, height: fh))
        guard !rect.isNull, rect.width >= 8, rect.height >= 8 else { return nil }
        return image.cropping(to: rect)
    }

    /// Start or reuse a continuous `SCStream` for `pid`'s front window. Never runs for excluded apps.
    func start(pid: pid_t, bundleID: String?, maxEdge: CGFloat = 1560, fps: Int = 12) async {
        guard CGPreflightScreenCaptureAccess(), !WindowReader.excluded(bundleID),
              let winID = WindowReader.firstWindow(pid) else { return }

        let alreadyRunning: Bool = lock.withLock {
            if buffer.pausedForPrivacy { return true }
            if stream != nil, activePID == pid, activeWindowID == winID, abs(activeMaxEdge - maxEdge) < 32 {
                return true
            }
            if starting { return true }
            starting = true
            return false
        }
        if alreadyRunning { return }
        defer { lock.withLock { starting = false } }

        stop()

        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let scWin = content.windows.first(where: { $0.windowID == winID && $0.owningApplication?.processID == pid }),
              scWin.frame.width > 40, scWin.frame.height > 40,
              !WindowReader.excluded(scWin.owningApplication?.bundleIdentifier ?? bundleID) else {
            return
        }

        let cfg = SCStreamConfiguration()
        let ratio = min(2.0, maxEdge / max(scWin.frame.width, scWin.frame.height))
        cfg.width = max(64, Int((scWin.frame.width * ratio).rounded()))
        cfg.height = max(64, Int((scWin.frame.height * ratio).rounded()))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        cfg.queueDepth = 3
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let clampedFPS = Int32(max(1, min(15, fps)))
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: clampedFPS)

        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            try await scStream.startCapture()
        } catch {
            return
        }

        let verifiedStillSame = !WindowReader.excluded(bundleID) && WindowReader.firstWindow(pid) == winID
        guard verifiedStillSame else {
            try? await scStream.stopCapture()
            return
        }

        lock.withLock {
            stream = scStream
            activePID = pid
            activeWindowID = winID
            activeBundleID = scWin.owningApplication?.bundleIdentifier ?? bundleID
            activeMaxEdge = maxEdge
        }
    }

    func stop() {
        let oldStream: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            activePID = 0
            activeWindowID = 0
            activeBundleID = nil
            buffer.clear()
            return s
        }
        if let oldStream {
            Task.detached(priority: .utility) {
                try? await oldStream.stopCapture()
            }
        }
    }

    /// Wait cleanly past any post-action quiet period for a changed frame from `SCStream`
    /// (falling back to one quick `WindowReader.capture` only if `SCStream` has not yet yielded a frame).
    func awaitSettledFrame(
        pid: pid_t,
        bundleID: String?,
        afterSequence: UInt64,
        maxWaitMs: Int = 180,
        maxEdge: CGFloat = 1560
    ) async -> CapturedFrame? {
        guard CGPreflightScreenCaptureAccess(), !WindowReader.excluded(bundleID),
              let winID = WindowReader.firstWindow(pid) else { return nil }

        let startMs = ChangedFrameBuffer.uptimeMs()
        let quietUntil = lock.withLock { buffer.quietUntilMs }
        if quietUntil > startMs {
            let quietWait = min(600, Int(quietUntil - startMs))
            if quietWait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(quietWait) * 1_000_000)
            }
        }
        if Task.isCancelled { return nil }

        let deadlineMs = ChangedFrameBuffer.uptimeMs() + Int64(max(0, maxWaitMs))
        while ChangedFrameBuffer.uptimeMs() <= deadlineMs {
            if let fresh = latestFrame(for: pid, windowID: winID, allowSame: false, afterSequence: afterSequence) {
                let waited = Int(ChangedFrameBuffer.uptimeMs() - startMs)
                lock.withLock { buffer.noteQuietWait(waited) }
                return fresh
            }
            if Task.isCancelled { return nil }
            try? await Task.sleep(nanoseconds: 18_000_000)
        }

        // Fallback: if screen truly didn't change during wait or SCStream hasn't pushed yet, return current buffered
        // frame (or capture once if buffer is still empty).
        if let cached = latestFrame(for: pid, windowID: winID, allowSame: true, afterSequence: 0) {
            let waited = Int(ChangedFrameBuffer.uptimeMs() - startMs)
            lock.withLock { buffer.noteQuietWait(waited) }
            return cached
        }
        if let fallbackImg = try? await WindowReader.capture(pid, maxEdge: maxEdge) {
            _ = ingestExternal(image: fallbackImg, pid: pid, windowID: winID, bundleID: bundleID)
            let waited = Int(ChangedFrameBuffer.uptimeMs() - startMs)
            lock.withLock { buffer.noteQuietWait(waited) }
            return latestFrame(for: pid, windowID: winID, allowSame: true, afterSequence: 0)
        }
        return nil
    }

    // MARK: - SCStreamOutput & SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[SCStreamFrameInfo.status] as? Int,
           let frameStatus = SCFrameStatus(rawValue: statusRaw),
           frameStatus != .complete {
            return
        }

        let target: (pid: pid_t, winID: CGWindowID, bundleID: String?)? = lock.withLock {
            guard !buffer.pausedForPrivacy, self.stream === stream else { return nil }
            return (activePID, activeWindowID, activeBundleID)
        }
        guard let target, !WindowReader.excluded(target.bundleID) else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w >= 64, h >= 64 else { return }

        let ciImg = CIImage(cvPixelBuffer: pb)
        guard let cgImg = ciContext.createCGImage(ciImg, from: CGRect(x: 0, y: 0, width: w, height: h)),
              let grid = FrameGate.sample(cgImg) else {
            return
        }

        lock.withLock {
            guard self.stream === stream, !buffer.pausedForPrivacy else { return }
            _ = buffer.ingest(pid: target.pid, windowID: target.winID, image: cgImg, grid: grid)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = error
        lock.withLock {
            if self.stream === stream {
                self.stream = nil
                buffer.clear()
            }
        }
    }
}
