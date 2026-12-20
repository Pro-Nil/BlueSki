import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Telemetry snapshot for continuous background frame capture, change-only deduplication,
/// bounded backpressure drops, stale-frame rejections, waiter wakes, and injection timing.
struct FrameFeedTelemetry: Equatable, Sendable {
    var framesReceived: Int = 0
    var changedFramesKept: Int = 0
    var staticFramesMerged: Int = 0
    var staleFramesDropped: Int = 0
    var framesDroppedBackpressure: Int = 0
    var waitersRejected: Int = 0
    var waiterWakes: Int = 0
    var lastFrameReceivedMs: Int64 = 0
    var lastFrameEnqueuedMs: Int64 = 0
    var lastFrameInjectedMs: Int64 = 0
    var lastQuietWaitMs: Int = 0
    var lastActionDispatchMs: Int = 0
    var lastError: String? = nil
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

/// Pure, thread-agnostic state machine that keeps ONLY the newest changed frame (bounded O(1):
/// at most 1 `latest` + 1 optional `speechOnset`), merges static frames, rejects stale out-of-order
/// frames, counts backpressure overwrites, enforces post-action quiet periods, and scrubs buffered
/// pixels immediately when privacy guards pause capture.
struct ChangedFrameBuffer: Sendable {
    private let threshold: Int
    private let minChangedFraction: Double
    private(set) var pausedForPrivacy = false
    private(set) var latest: CapturedFrame?
    private(set) var speechOnset: CapturedFrame?
    private var lastGrid: [UInt8]?
    private var lastPID: pid_t = 0
    private var lastWindowID: CGWindowID = 0
    private var lastInjectedSequence: UInt64 = 0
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
            speechOnset = nil
            lastGrid = nil
            lastInjectedSequence = 0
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

    mutating func noteWaiterWake() {
        telemetry.waiterWakes += 1
    }

    mutating func noteWaiterRejected() {
        telemetry.waitersRejected += 1
    }

    mutating func noteError(_ raw: String) {
        let scrubbed = SecretRedactor.redact(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        telemetry.lastError = scrubbed.isEmpty ? "Stream error." : String(scrubbed.prefix(160))
    }

    mutating func clearError() {
        telemetry.lastError = nil
    }

    mutating func clear() {
        latest = nil
        speechOnset = nil
        lastGrid = nil
        lastPID = 0
        lastWindowID = 0
        lastInjectedSequence = 0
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
        guard !pausedForPrivacy, grid.count == FrameGate.cols * FrameGate.rows else { return nil }
        telemetry.framesReceived += 1
        telemetry.lastFrameReceivedMs = nowMs

        let sameTarget = (pid == lastPID && windowID == lastWindowID)
        // Reject out-of-order stale frames (e.g. a slow fallback capture completing after a newer stream frame).
        if sameTarget, let current = latest, nowMs < current.receivedUptimeMs {
            telemetry.staleFramesDropped += 1
            return nil
        }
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

        // Count newest-frame-wins overwrite when a producer outpaces the consumer.
        if let current = latest, current.sequence > lastInjectedSequence {
            telemetry.framesDroppedBackpressure += 1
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
        telemetry.lastError = nil
        telemetry.changedFramesKept += 1
        telemetry.lastFrameEnqueuedMs = enqueuedMs
        return frame
    }

    mutating func markInjected(sequence: UInt64, nowMs: Int64 = uptimeMs()) {
        lastInjectedSequence = max(lastInjectedSequence, sequence)
        telemetry.lastFrameInjectedMs = nowMs
    }

    /// Inject the newest changed frame if newer than `afterSequence` (or latest overall when `allowSame == true`),
    /// matching optional `pid`/`windowID` filters and only after any active post-action quiet period expires.
    mutating func takeForInjection(
        afterSequence: UInt64 = 0,
        allowSame: Bool = false,
        pid: pid_t? = nil,
        windowID: CGWindowID? = nil,
        nowMs: Int64 = uptimeMs()
    ) -> CapturedFrame? {
        guard !pausedForPrivacy, nowMs >= quietUntilMs, let latest else { return nil }
        if let pid, latest.pid != pid { return nil }
        if let windowID, latest.windowID != windowID { return nil }
        guard allowSame || latest.sequence > afterSequence else { return nil }
        markInjected(sequence: latest.sequence, nowMs: nowMs)
        return latest
    }
}

/// Event-driven, bounded-waiter frame coordinator shared by `LiveScreenFeed` and synthetic concurrency tests.
/// Eliminates the 18 ms polling loop, wakes immediately on new frames / privacy pause / cancellation / stream error,
/// enforces newest-frame-wins backpressure and monotonic timestamps, and caps concurrent waiters (`maxWaiters`).
final class FrameFeedCoordinator: @unchecked Sendable {
    enum WaitOutcome: Sendable {
        case frame(CapturedFrame)
        case timeout
        case cancelled
        case privacyPaused
        case stopped
        case streamError(String)
        case backpressureLimited
    }

    private struct WaiterEntry {
        let pid: pid_t
        let windowID: CGWindowID
        let afterSequence: UInt64
        let continuation: CheckedContinuation<WaitOutcome, Never>
        let timer: DispatchWorkItem
    }

    private let lock = NSLock()
    private let timeoutQueue = DispatchQueue(label: "local.blueski.desktop.framewait", qos: .userInteractive)
    private let maxWaiters: Int
    private var buffer: ChangedFrameBuffer
    private var waiters: [UUID: WaiterEntry] = [:]

    init(threshold: Int = 10, minChangedFraction: Double = 0.002, maxWaiters: Int = 8) {
        self.buffer = ChangedFrameBuffer(threshold: threshold, minChangedFraction: minChangedFraction)
        self.maxWaiters = max(1, maxWaiters)
    }

    var telemetry: FrameFeedTelemetry { lock.withLock { buffer.telemetry } }
    var latestSequence: UInt64 { lock.withLock { buffer.sequence } }
    var quietUntilMs: Int64 { lock.withLock { buffer.quietUntilMs } }
    var isPrivacyPaused: Bool { lock.withLock { buffer.pausedForPrivacy } }
    var activeWaiterCount: Int { lock.withLock { waiters.count } }

    func withLock<T>(_ body: () -> T) -> T {
        lock.withLock(body)
    }

    func markActionDispatched(quietPeriodMs: Int64 = 85, nowMs: Int64 = ChangedFrameBuffer.uptimeMs()) {
        lock.withLock { buffer.markActionDispatched(quietPeriodMs: quietPeriodMs, nowMs: nowMs) }
    }

    func noteDispatchLatency(_ ms: Int) {
        lock.withLock { buffer.noteDispatchLatency(ms) }
    }

    func noteQuietWait(_ ms: Int) {
        lock.withLock { buffer.noteQuietWait(ms) }
    }

    func clearError() {
        lock.withLock { buffer.clearError() }
    }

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

    @discardableResult
    func ingest(
        pid: pid_t,
        windowID: CGWindowID,
        image: CGImage,
        grid: [UInt8],
        nowMs: Int64 = ChangedFrameBuffer.uptimeMs()
    ) -> CapturedFrame? {
        var toWake: [(CheckedContinuation<WaitOutcome, Never>, DispatchWorkItem, WaitOutcome)] = []
        let kept: CapturedFrame? = lock.withLock {
            guard let frame = buffer.ingest(pid: pid, windowID: windowID, image: image, grid: grid, nowMs: nowMs) else {
                return nil
            }
            let matching = waiters.filter { _, entry in
                entry.pid == frame.pid && entry.windowID == frame.windowID && frame.sequence > entry.afterSequence
            }
            if !matching.isEmpty {
                buffer.markInjected(sequence: frame.sequence, nowMs: ChangedFrameBuffer.uptimeMs())
            }
            for (id, entry) in matching {
                waiters.removeValue(forKey: id)
                buffer.noteWaiterWake()
                toWake.append((entry.continuation, entry.timer, .frame(frame)))
            }
            return frame
        }
        for (cont, timer, outcome) in toWake {
            timer.cancel()
            cont.resume(returning: outcome)
        }
        return kept
    }

    func takeLatest(
        for pid: pid_t,
        windowID: CGWindowID,
        allowSame: Bool = true,
        afterSequence: UInt64 = 0,
        nowMs: Int64 = ChangedFrameBuffer.uptimeMs()
    ) -> CapturedFrame? {
        lock.withLock {
            buffer.takeForInjection(afterSequence: afterSequence, allowSame: allowSame, pid: pid, windowID: windowID, nowMs: nowMs)
        }
    }

    func setPrivacyPaused(_ paused: Bool) {
        var toCancel: [(CheckedContinuation<WaitOutcome, Never>, DispatchWorkItem)] = []
        lock.withLock {
            buffer.setPrivacyPaused(paused)
            if paused {
                for (_, entry) in waiters {
                    toCancel.append((entry.continuation, entry.timer))
                }
                waiters.removeAll()
            }
        }
        for (cont, timer) in toCancel {
            timer.cancel()
            cont.resume(returning: .privacyPaused)
        }
    }

    func clear() {
        var toCancel: [(CheckedContinuation<WaitOutcome, Never>, DispatchWorkItem)] = []
        lock.withLock {
            buffer.clear()
            for (_, entry) in waiters {
                toCancel.append((entry.continuation, entry.timer))
            }
            waiters.removeAll()
        }
        for (cont, timer) in toCancel {
            timer.cancel()
            cont.resume(returning: .stopped)
        }
    }

    func noteError(_ raw: String) {
        var toCancel: [(CheckedContinuation<WaitOutcome, Never>, DispatchWorkItem)] = []
        let msg: String = lock.withLock {
            buffer.noteError(raw)
            let recorded = buffer.telemetry.lastError ?? "Stream error."
            for (_, entry) in waiters {
                toCancel.append((entry.continuation, entry.timer))
            }
            waiters.removeAll()
            return recorded
        }
        for (cont, timer) in toCancel {
            timer.cancel()
            cont.resume(returning: .streamError(msg))
        }
    }

    private func finishWaiter(id: UUID, outcome: WaitOutcome) {
        let entry = lock.withLock { waiters.removeValue(forKey: id) }
        guard let entry else { return }
        entry.timer.cancel()
        entry.continuation.resume(returning: outcome)
    }

    func awaitFrame(
        pid: pid_t,
        windowID: CGWindowID,
        afterSequence: UInt64,
        maxWaitMs: Int
    ) async -> WaitOutcome {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<WaitOutcome, Never>) in
                enum Immediate { case outcome(WaitOutcome), registered }
                let state: Immediate = lock.withLock {
                    if buffer.pausedForPrivacy { return .outcome(.privacyPaused) }
                    if let err = buffer.telemetry.lastError { return .outcome(.streamError(err)) }
                    if let ready = buffer.takeForInjection(afterSequence: afterSequence, allowSame: false, pid: pid, windowID: windowID) {
                        buffer.noteWaiterWake()
                        return .outcome(.frame(ready))
                    }
                    if maxWaitMs <= 0 { return .outcome(.timeout) }
                    if Task.isCancelled { return .outcome(.cancelled) }
                    if waiters.count >= maxWaiters {
                        buffer.noteWaiterRejected()
                        return .outcome(.backpressureLimited)
                    }
                    let timer = DispatchWorkItem { [weak self] in
                        self?.finishWaiter(id: id, outcome: .timeout)
                    }
                    waiters[id] = WaiterEntry(
                        pid: pid,
                        windowID: windowID,
                        afterSequence: afterSequence,
                        continuation: cont,
                        timer: timer
                    )
                    timeoutQueue.asyncAfter(deadline: .now() + .milliseconds(maxWaitMs), execute: timer)
                    return .registered
                }
                if case .outcome(let immediate) = state {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            self.finishWaiter(id: id, outcome: .cancelled)
        }
    }
}

/// Continuous ScreenCaptureKit (`SCStream`) changed-frame service.
/// Keeps a live OS frame stream running in the background during active/voice sessions
/// so the loop pulls the newest changed frame in ~0 ms instead of taking per-turn screenshots.
final class LiveScreenFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = LiveScreenFeed()

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "local.blueski.desktop.framefeed", qos: .userInitiated)
    private lazy var ciContext = CIContext()
    private let coordinator = FrameFeedCoordinator()
    private let videoEncoder = ScreenVideoEncoder(maxInFlight: 2)
    private var videoTransport: LiveVideoTransport?
    private var videoTransportNeedsKeyFrame = true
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
        coordinator.telemetry
    }

    var latestSequence: UInt64 {
        coordinator.latestSequence
    }

    var isStreaming: Bool {
        lock.withLock { stream != nil }
    }

    var videoEncoderStats: ScreenEncoderStats {
        videoEncoder.currentStats
    }

    /// Attach an optional clean-room `LiveVideoTransport` to receive hardware VideoToolbox H.264 Annex-B
    /// and RFC 6184 RTP payloads for changed frames. Pass `nil` to detach and release encoder resources.
    func attachVideoTransport(_ transport: LiveVideoTransport?) {
        lock.withLock {
            videoTransport = transport
            videoTransportNeedsKeyFrame = true
        }
        if transport == nil {
            videoEncoder.invalidate()
        }
    }

    func flushVideoEncoder() {
        videoEncoder.flush()
    }

    func setPrivacyPaused(_ paused: Bool) {
        coordinator.setPrivacyPaused(paused)
        if paused {
            lock.withLock { videoTransportNeedsKeyFrame = true }
            videoEncoder.invalidate()
        }
        let shouldStop = lock.withLock { paused && stream != nil }
        if shouldStop {
            stop()
        }
    }

    func markActionDispatched(quietPeriodMs: Int64 = 85) {
        coordinator.markActionDispatched(quietPeriodMs: quietPeriodMs)
    }

    func noteDispatchLatency(_ ms: Int) {
        coordinator.noteDispatchLatency(ms)
    }

    /// Push a raw `CGImage` captured externally (or by tests) into the changed-frame buffer.
    /// Pass `receivedAtMs` captured before slow async fallbacks so stale frames never overwrite newer ones.
    @discardableResult
    func ingestExternal(image: CGImage, pid: pid_t, windowID: CGWindowID, bundleID: String? = nil, receivedAtMs: Int64 = ChangedFrameBuffer.uptimeMs()) -> CapturedFrame? {
        guard !WindowReader.excluded(bundleID), let grid = FrameGate.sample(image) else { return nil }
        let kept = coordinator.ingest(pid: pid, windowID: windowID, image: image, grid: grid, nowMs: receivedAtMs)
        if kept != nil {
            encodeForAttachedTransport(pixelBuffer: nil, image: image, ptsMs: receivedAtMs)
        }
        return kept
    }

    private func encodeForAttachedTransport(pixelBuffer: CVPixelBuffer?, image: CGImage, ptsMs: Int64) {
        guard !coordinator.isPrivacyPaused else { return }
        let (transport, forceKey): (LiveVideoTransport?, Bool) = lock.withLock {
            guard let t = videoTransport, t.isReady else { return (nil, false) }
            let needsKey = videoTransportNeedsKeyFrame
            videoTransportNeedsKeyFrame = false
            return (t, needsKey)
        }
        guard transport != nil else { return }
        let w = Int32(pixelBuffer.map(CVPixelBufferGetWidth) ?? image.width)
        let h = Int32(pixelBuffer.map(CVPixelBufferGetHeight) ?? image.height)
        guard w >= 16, h >= 16,
              (try? videoEncoder.configure(width: w, height: h, fps: 15)) != nil else {
            return
        }
        let deliver: @Sendable (EncodedH264Sample) -> Void = { [weak self] sample in
            guard let self, !self.coordinator.isPrivacyPaused else { return }
            guard let activeTransport = self.lock.withLock({ self.videoTransport }), activeTransport.isReady else { return }
            activeTransport.sendAnnexBFrame(sample)
            let ts90k = UInt32(truncatingIfNeeded: sample.presentationTimestampMs &* 90)
            for pkt in H264RTPNALPacketizer.packetize(annexB: sample.annexB) {
                activeTransport.sendRTPPayload(pkt.payload, timestamp90kHz: ts90k, marker: pkt.marker)
            }
        }
        if let pixelBuffer {
            _ = videoEncoder.encode(pixelBuffer: pixelBuffer, ptsMs: ptsMs, forceKeyFrame: forceKey, onSample: deliver)
        } else {
            _ = videoEncoder.encode(image: image, ptsMs: ptsMs, forceKeyFrame: forceKey, onSample: deliver)
        }
    }

    func latestFrame(for pid: pid_t, windowID: CGWindowID, allowSame: Bool = true, afterSequence: UInt64 = 0) -> CapturedFrame? {
        coordinator.takeLatest(for: pid, windowID: windowID, allowSame: allowSame, afterSequence: afterSequence)
    }

    @discardableResult
    func captureSpeechOnset() -> CapturedFrame? {
        coordinator.captureSpeechOnset()
    }

    func consumeSpeechOnset(for pid: pid_t? = nil, windowID: CGWindowID? = nil) -> CapturedFrame? {
        coordinator.consumeSpeechOnset(for: pid, windowID: windowID)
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
            if coordinator.isPrivacyPaused { return true }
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
        coordinator.clearError()

        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let scWin = content.windows.first(where: { $0.windowID == winID && $0.owningApplication?.processID == pid }),
              scWin.frame.width > 40, scWin.frame.height > 40,
              !WindowReader.excluded(scWin.owningApplication?.bundleIdentifier ?? bundleID) else {
            return
        }

        guard !coordinator.isPrivacyPaused,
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
            coordinator.noteError("Stream start failed: \(error.localizedDescription)")
            return
        }

        let verifiedStillAllowed = !coordinator.isPrivacyPaused
            && !WindowReader.excluded(bundleID)
            && WindowReader.firstWindow(pid) == winID
        guard verifiedStillAllowed else {
            try? await scStream.stopCapture()
            return
        }

        let installed = lock.withLock { () -> Bool in
            guard !coordinator.isPrivacyPaused else { return false }
            stream = scStream
            activePID = pid
            activeWindowID = winID
            activeBundleID = scWin.owningApplication?.bundleIdentifier ?? bundleID
            activeMaxEdge = maxEdge
            return true
        }
        if !installed {
            try? await scStream.stopCapture()
        }
    }

    func stop() {
        let oldStream: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            activePID = 0
            activeWindowID = 0
            activeBundleID = nil
            videoTransportNeedsKeyFrame = true
            return s
        }
        videoEncoder.invalidate()
        coordinator.clear()
        if let oldStream {
            Task.detached(priority: .utility) {
                try? await oldStream.stopCapture()
            }
        }
    }

    /// Wait cleanly past any post-action quiet period for a changed frame from `SCStream` via event-driven
    /// `FrameFeedCoordinator` (no 18 ms polling lag; wakes immediately on new frame, privacy pause, cancel, or stream error).
    func awaitSettledFrame(
        pid: pid_t,
        bundleID: String?,
        afterSequence: UInt64,
        maxWaitMs: Int = 180,
        maxEdge: CGFloat = 1560
    ) async -> CapturedFrame? {
        guard CGPreflightScreenCaptureAccess(), !WindowReader.excluded(bundleID),
              !coordinator.isPrivacyPaused,
              let winID = WindowReader.firstWindow(pid) else { return nil }

        let startMs = ChangedFrameBuffer.uptimeMs()
        let quietUntil = coordinator.quietUntilMs
        let quietWait: Int
        if quietUntil > startMs {
            quietWait = min(600, Int(quietUntil - startMs))
            if quietWait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(quietWait) * 1_000_000)
            }
        } else {
            quietWait = 0
        }
        if Task.isCancelled || coordinator.isPrivacyPaused { return nil }

        // Treat `maxWaitMs` as the total wall-clock budget (with a 35 ms post-quiet poll floor)
        // so quiet settling doesn't stack on top of the full timeout on unchanged screens.
        let remainingWaitMs = max(35, maxWaitMs - quietWait)
        let outcome = await coordinator.awaitFrame(
            pid: pid,
            windowID: winID,
            afterSequence: afterSequence,
            maxWaitMs: remainingWaitMs
        )
        switch outcome {
        case .frame(let fresh):
            let waited = Int(ChangedFrameBuffer.uptimeMs() - startMs)
            coordinator.noteQuietWait(waited)
            return fresh
        case .cancelled, .privacyPaused, .stopped, .streamError:
            return nil
        case .timeout, .backpressureLimited:
            break
        }

        if Task.isCancelled || coordinator.isPrivacyPaused { return nil }
        // Fallback: if screen truly didn't change during wait or SCStream hasn't pushed yet, return current buffered
        // frame (or capture once using the pre-capture timestamp so a slow fallback can never overwrite a newer frame).
        if let cached = latestFrame(for: pid, windowID: winID, allowSame: true, afterSequence: 0) {
            let waited = Int(ChangedFrameBuffer.uptimeMs() - startMs)
            coordinator.noteQuietWait(waited)
            return cached
        }
        let fallbackStartedMs = ChangedFrameBuffer.uptimeMs()
        if let fallbackImg = try? await WindowReader.capture(pid, maxEdge: maxEdge) {
            guard !Task.isCancelled, !coordinator.isPrivacyPaused, !WindowReader.excluded(bundleID) else { return nil }
            _ = ingestExternal(image: fallbackImg, pid: pid, windowID: winID, bundleID: bundleID, receivedAtMs: fallbackStartedMs)
            let waited = Int(ChangedFrameBuffer.uptimeMs() - startMs)
            coordinator.noteQuietWait(waited)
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
            guard !coordinator.isPrivacyPaused, self.stream === stream else { return nil }
            return (activePID, activeWindowID, activeBundleID)
        }
        guard let target, !WindowReader.excluded(target.bundleID) else { return }
        let receivedMs = ChangedFrameBuffer.uptimeMs()
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w >= 64, h >= 64 else { return }

        let ciImg = CIImage(cvPixelBuffer: pb)
        guard let cgImg = ciContext.createCGImage(ciImg, from: CGRect(x: 0, y: 0, width: w, height: h)),
              let grid = FrameGate.sample(cgImg) else {
            return
        }

        let stillActive = lock.withLock { self.stream === stream && !coordinator.isPrivacyPaused }
        guard stillActive else { return }
        if coordinator.ingest(pid: target.pid, windowID: target.winID, image: cgImg, grid: grid, nowMs: receivedMs) != nil {
            encodeForAttachedTransport(pixelBuffer: pb, image: cgImg, ptsMs: receivedMs)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let matched: Bool = lock.withLock {
            guard self.stream === stream else { return false }
            self.stream = nil
            activePID = 0
            activeWindowID = 0
            activeBundleID = nil
            return true
        }
        if matched {
            coordinator.noteError(error.localizedDescription)
        }
    }
}
