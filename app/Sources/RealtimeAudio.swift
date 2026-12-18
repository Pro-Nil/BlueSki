import AVFoundation
import CoreGraphics
import Foundation

/// Shared tap-format negotiation & discrete multi-channel converter setup.
/// Fixes 48 kHz Bluetooth/external mics whose input bus format differs from output bus format,
/// and multi-channel interfaces whose discrete layout otherwise produces silent zero channels.
enum MicTapSupport {
    static func tapFormat(hardware: AVAudioFormat, node: AVAudioFormat) -> AVAudioFormat {
        hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : node
    }

    static func makeConverter(from input: AVAudioFormat, to output: AVAudioFormat) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: input, to: output) else { return nil }
        if input.channelCount > 1,
           input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount) {
            converter.channelMap = [0]
        }
        return converter
    }
}

/// Detects silent hardware/CoreAudio tap stalls when the input engine reports active capture
/// without delivering any PCM buffers within `timeout` seconds.
struct MicrophoneAudioWatch: Sendable {
    static let defaultTimeout: TimeInterval = 2.0

    let timeout: TimeInterval
    private(set) var startedAt: TimeInterval?
    private(set) var lastPCMAt: TimeInterval?
    private(set) var failed = false

    init(timeout: TimeInterval = defaultTimeout) {
        self.timeout = max(0.2, timeout)
    }

    mutating func start(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        startedAt = now
        lastPCMAt = nil
        failed = false
    }

    mutating func pcm(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastPCMAt = now
    }

    mutating func stop() {
        startedAt = nil
        lastPCMAt = nil
        failed = false
    }

    mutating func checkStall(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !failed, let startedAt else { return false }
        let since = now - (lastPCMAt ?? startedAt)
        if since >= timeout {
            failed = true
            return true
        }
        return false
    }
}

/// Thread-safe box around `MicrophoneAudioWatch` shared across audio tap & timer queues.
final class MicrophoneAudioWatchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var watch: MicrophoneAudioWatch

    init(timeout: TimeInterval = MicrophoneAudioWatch.defaultTimeout) {
        self.watch = MicrophoneAudioWatch(timeout: timeout)
    }

    func start(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock { watch.start(now: now) }
    }

    func pcm(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock { watch.pcm(now: now) }
    }

    func stop() {
        lock.withLock { watch.stop() }
    }

    func checkStall(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock { watch.checkStall(now: now) }
    }
}

/// Escapes steady background noise (fans, AC, hum) that rises after louder speech so VAD
/// closes cleanly instead of keeping `lastSound` pinned open for the full safety cap.
struct SteadyNoiseEscape: Sendable {
    static let defaultDuration: TimeInterval = 0.75
    static let defaultBelowPeakDb: Double = 10.0
    static let defaultSteadyBandDb: Double = 6.0

    let duration: TimeInterval
    let belowPeakDb: Double
    let steadyBandDb: Double

    private(set) var peakDb: Double = -120.0
    private(set) var bandCenterDb: Double?
    private(set) var bandStartedAt: TimeInterval?

    init(
        duration: TimeInterval = defaultDuration,
        belowPeakDb: Double = defaultBelowPeakDb,
        steadyBandDb: Double = defaultSteadyBandDb
    ) {
        self.duration = duration
        self.belowPeakDb = belowPeakDb
        self.steadyBandDb = steadyBandDb
    }

    static func dBFS(meanSquare: Double) -> Double {
        guard meanSquare > 1e-12 else { return -120.0 }
        return 10.0 * log10(meanSquare)
    }

    mutating func reset() {
        peakDb = -120.0
        bandCenterDb = nil
        bandStartedAt = nil
    }

    /// Feed a frame level (`db`) while VAD thinks speech might be continuing.
    /// Returns an elevated noise floor (in dBFS) when a steady quiet noise band persists
    /// `belowPeakDb` below the turn peak for at least `duration` seconds.
    mutating func update(db: Double, floorDb: Double, now: TimeInterval) -> Double? {
        peakDb = max(peakDb, db)
        guard peakDb - db >= belowPeakDb else {
            bandCenterDb = nil
            bandStartedAt = nil
            return nil
        }
        guard let center = bandCenterDb, abs(db - center) <= steadyBandDb else {
            bandCenterDb = db
            bandStartedAt = now
            return nil
        }
        guard let startedAt = bandStartedAt, now - startedAt >= duration else {
            return nil
        }
        bandCenterDb = nil
        bandStartedAt = nil
        peakDb = db
        return max(floorDb, db + 3.0)
    }
}

/// Thread-safe box around `SteadyNoiseEscape` shared across audio tap & control threads.
final class SteadyNoiseEscapeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var escape = SteadyNoiseEscape()

    func reset() {
        lock.withLock { escape.reset() }
    }

    func update(db: Double, floorDb: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        lock.withLock { escape.update(db: db, floorDb: floorDb, now: now) }
    }
}

/// Pure PCM16 resampler & chunker for native speech-to-speech realtime WebSockets
/// (16 kHz mono Int16 PCM for Google Gemini Live; 24 kHz mono Int16 PCM for OpenRouter / OpenAI Realtime).
enum PCM16Codec {
    /// Convert arbitrary AVAudioPCMBuffer (Float32 hardware rate) to mono Int16 PCM Data at `targetRate`.
    static func convert(_ buffer:AVAudioPCMBuffer, converter:AVAudioConverter, targetFormat:AVAudioFormat) -> Data? {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(max(1, Int(ceil(Double(buffer.frameLength) * ratio)) + 16))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat:targetFormat, frameCapacity:outFrames) else {return nil}
        var provided = false
        var err:NSError?
        let status = converter.convert(to:outBuf, error:&err) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, err == nil, outBuf.frameLength > 0, let ptr = outBuf.int16ChannelData?[0] else {return nil}
        let byteCount = Int(outBuf.frameLength) * MemoryLayout<Int16>.size
        return Data(bytes:ptr, count:byteCount)
    }

    /// Quick RMS speech activity check on raw Int16 little-endian PCM.
    static func isVoiced(_ pcm16:Data, threshold:Float = 0.012) -> Bool {
        let sampleCount = pcm16.count / 2
        guard sampleCount >= 8 else {return false}
        var sumSq:Float = 0
        var n = 0
        pcm16.withUnsafeBytes { raw in
            for i in stride(from:0, to:sampleCount, by:4) {
                let sample = raw.loadUnaligned(fromByteOffset:i * 2, as:Int16.self)
                let v = Float(sample) / 32768.0
                sumSq += v * v
                n += 1
            }
        }
        guard n > 0 else {return false}
        return sqrt(sumSq / Float(n)) > threshold
    }

    /// Channel-safe Float32 mean-square energy sampler (handles non-interleaved & interleaved taps).
    static func meanSquareFloat(_ buffer: AVAudioPCMBuffer) -> Float? {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return nil }
        let chCount = max(1, Int(buffer.format.channelCount))
        let isInterleaved = buffer.format.isInterleaved
        let count = Int(buffer.frameLength) * (isInterleaved ? chCount : 1)
        let step = 4 * (isInterleaved ? chCount : 1)
        var total: Float = 0
        var sampled = 0
        for i in stride(from: 0, to: count, by: step) {
            let s = samples[i]
            total += s * s
            sampled += 1
        }
        return sampled > 0 ? total / Float(sampled) : 0
    }
}

/// Native low-latency microphone PCM16 streamer + 24 kHz PCM16 audio output player with instant barge-in flush.
final class RealtimeAudio: @unchecked Sendable {
    static let shared = RealtimeAudio()

    private let lock = NSLock()
    private let playQueue = DispatchQueue(label:"local.blueski.realtime.playback")
    private var captureEngine:AVAudioEngine?
    private var tapped = false
    private var playEngine:AVAudioEngine?
    private var playerNode:AVAudioPlayerNode?
    private var playFormat:AVAudioFormat?
    private var playbackGen:UInt64 = 0
    private var playingUntil:TimeInterval = -.infinity
    private var active = false
    private let watch = MicrophoneAudioWatchBox()
    private var stallTask:Task<Void, Never>?

    var isCapturing:Bool {
        lock.withLock {active}
    }

    /// True while scheduled agent audio is playing or within `slack` seconds of playback ending.
    func isAgentSpeaking(
        now:TimeInterval = ProcessInfo.processInfo.systemUptime,
        slack:TimeInterval = 1.0
    ) -> Bool {
        lock.withLock { now < playingUntil + slack }
    }

    /// Record duration of scheduled agent PCM playback for client-side barge-in gating.
    func notePlaybackChunk(
        byteCount:Int,
        sampleRate:Double = 24_000,
        now:TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard byteCount >= 2, sampleRate > 0 else {return}
        let duration = Double(byteCount / 2) / sampleRate
        lock.withLock {
            playingUntil = max(now, playingUntil) + duration
        }
    }

    func notePlaybackFlushed() {
        lock.withLock {
            playingUntil = -.infinity
        }
    }

    /// Start capturing microphone audio, resampling into `sampleRate` Hz mono Int16 PCM (~100 ms chunks),
    /// and emitting raw base64 chunks directly to the live WebSocket.
    func startCapture(
        sampleRate:Double,
        onStall:(@Sendable () -> Void)? = nil,
        onChunk:@escaping @Sendable (_ base64PCM:String, _ voiced:Bool) -> Void
    ) throws {
        stopCapture()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hwFormat = MicTapSupport.tapFormat(
            hardware: input.inputFormat(forBus: 0),
            node: input.outputFormat(forBus: 0)
        )
        guard hwFormat.channelCount > 0 && hwFormat.sampleRate > 0 else {
            throw ModelFailure(description:"No microphone available for realtime audio.")
        }
        guard let targetFormat = AVAudioFormat(commonFormat:.pcmFormatInt16, sampleRate:sampleRate, channels:1, interleaved:true),
              let converter = MicTapSupport.makeConverter(from: hwFormat, to: targetFormat) else {
            throw ModelFailure(description:"Could not initialize PCM16 audio converter.")
        }

        // Accumulate ~100 ms chunks (e.g. 3200 bytes @ 16kHz, 4800 bytes @ 24kHz) for low latency + tiny WS overhead.
        let chunkBytes = max(1600, Int(sampleRate * 0.10) * 2)
        final class Accumulator: @unchecked Sendable {
            let lock = NSLock()
            var buf = Data()
        }
        let acc = Accumulator()
        watch.start()

        input.installTap(onBus:0, bufferSize:2048, format:hwFormat) { [weak self] buffer, _ in
            guard let pcm = PCM16Codec.convert(buffer, converter:converter, targetFormat:targetFormat), !pcm.isEmpty else {return}
            self?.watch.pcm()
            var ready:[Data] = []
            acc.lock.withLock {
                acc.buf.append(pcm)
                while acc.buf.count >= chunkBytes {
                    ready.append(acc.buf.prefix(chunkBytes))
                    acc.buf.removeFirst(chunkBytes)
                }
            }
            for chunk in ready {
                onChunk(chunk.base64EncodedString(), PCM16Codec.isVoiced(chunk))
            }
        }
        do {
            try engine.start()
        } catch {
            watch.stop()
            input.removeTap(onBus:0)
            engine.stop()
            throw error
        }
        let stallMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.lock.withLock({ self.active }) else { return }
                if self.watch.checkStall() {
                    self.stopCapture()
                    onStall?()
                    return
                }
            }
        }
        lock.withLock {
            captureEngine = engine
            tapped = true
            active = true
            stallTask = stallMonitor
        }
    }

    func stopCapture() {
        let (eng, hadTap, task) = lock.withLock { () -> (AVAudioEngine?, Bool, Task<Void, Never>?) in
            let e = captureEngine; let t = tapped; let st = stallTask
            captureEngine = nil; tapped = false; active = false; stallTask = nil
            return (e, t, st)
        }
        task?.cancel()
        watch.stop()
        if let eng {
            if hadTap {eng.inputNode.removeTap(onBus:0)}
            eng.stop()
            eng.reset()
        }
    }

    /// Play raw base64-encoded 24 kHz mono Int16 PCM returned by Gemini Live / OpenRouter Realtime.
    func playPCM24k(base64:String) {
        guard let data = Data(base64Encoded:base64), data.count >= 2 else {return}
        notePlaybackChunk(byteCount: data.count, sampleRate: 24_000)
        let gen = lock.withLock {playbackGen}
        playQueue.async { [weak self] in
            guard let self, self.lock.withLock({self.playbackGen == gen}) else {return}
            let frameCount = AVAudioFrameCount(data.count / 2)
            if self.playEngine == nil {
                let eng = AVAudioEngine()
                let node = AVAudioPlayerNode()
                guard let fmt = AVAudioFormat(commonFormat:.pcmFormatFloat32, sampleRate:24_000, channels:1, interleaved:false) else {return}
                eng.attach(node)
                eng.connect(node, to:eng.mainMixerNode, format:fmt)
                guard (try? eng.start()) != nil, eng.isRunning else {return}
                node.play()
                self.playEngine = eng
                self.playerNode = node
                self.playFormat = fmt
            }
            guard let node = self.playerNode, let fmt = self.playFormat, let eng = self.playEngine else {return}
            if !eng.isRunning {
                guard (try? eng.start()) != nil, eng.isRunning else {return}
            }
            if !node.isPlaying {node.play()}
            guard let pcmBuf = AVAudioPCMBuffer(pcmFormat:fmt, frameCapacity:frameCount),
                  let dst = pcmBuf.floatChannelData?[0] else {return}
            pcmBuf.frameLength = frameCount
            data.withUnsafeBytes { raw in
                for i in 0..<Int(frameCount) {
                    let sample = raw.loadUnaligned(fromByteOffset:i * 2, as:Int16.self)
                    dst[i] = Float(sample) / 32768.0
                }
            }
            node.scheduleBuffer(pcmBuf, completionHandler:nil)
        }
    }

    /// Instant barge-in flush (< 10 ms): immediately silences queued realtime audio output when the user speaks or stops.
    func flushPlayback() {
        lock.withLock {
            playbackGen &+= 1
            playingUntil = -.infinity
        }
        playQueue.async { [weak self] in
            guard let self, let node = self.playerNode, let eng = self.playEngine else {return}
            node.stop()
            if eng.isRunning {node.play()}
        }
    }

    func stopAll() {
        stopCapture()
        lock.withLock {
            playbackGen &+= 1
            playingUntil = -.infinity
        }
        playQueue.async { [weak self] in
            guard let self else {return}
            self.playerNode?.stop()
            self.playEngine?.stop()
            self.playEngine?.reset()
            self.playerNode = nil
            self.playEngine = nil
            self.playFormat = nil
        }
    }
}

/// Change-gated continuous video frame filter for live multimodal sessions (~1 fps when active, 0 bytes when static).
struct LiveFrameFilter: Sendable {
    private var gate:FrameGate
    private var hasSentInitial = false
    let minChangedFraction:Double

    init(threshold:Int = 14, minChangedFraction:Double = 0.02) {
        self.gate = FrameGate(threshold:threshold)
        self.minChangedFraction = minChangedFraction
    }

    mutating func shouldSend(_ image:CGImage) -> Bool {
        if !hasSentInitial {
            gate.prime(with:image)
            hasSentInitial = true
            return true
        }
        guard let change = gate.feed(image) else {return false}
        return change.changedFraction >= minChangedFraction
    }

    mutating func reset() {
        gate = FrameGate(threshold:gate.threshold)
        hasSentInitial = false
    }
}

/// Fail-closed privacy gate for remote continuous live vision streaming (~1 fps frames).
/// Never transmits a frame unless Accessibility is trusted, the focused element is known and non-secure,
/// Private Session is off, and the frontmost app/window is not a password manager or sensitive view.
enum LiveVisionPrivacy {
    struct Decision: Equatable, Sendable {
        let allowed:Bool
        let reason:String
    }

    private static let sensitiveBundleSubstrings = [
        "1password", "bitwarden", "keepass", "lastpass", "dashlane",
        "keychainaccess", "com.apple.passwords", "securityagent", "authagent", "authenticator"
    ]
    private static let sensitiveAppNames = [
        "1password", "bitwarden", "keepassxc", "lastpass", "dashlane",
        "keychain access", "passwords", "securityagent"
    ]
    private static let sensitiveTitleTerms = [
        "password", "passcode", "keychain", "private browsing", "incognito",
        "inprivate", "secret key", "recovery phrase"
    ]

    static func evaluate(
        privateSession:Bool,
        accessibilityTrusted:Bool,
        focusedElementKnown:Bool,
        focusedRole:String,
        focusedSubrole:String,
        bundleID:String?,
        appName:String,
        windowTitle:String,
        unleashed:Bool = SafetyGuard.isUnleashed()
    ) -> Decision {
        if privateSession {
            return Decision(allowed:false, reason:"Private session active — live vision paused")
        }
        guard accessibilityTrusted else {
            return Decision(allowed:false, reason:"Accessibility unavailable — live vision paused")
        }
        if unleashed {
            return Decision(allowed:true, reason:"unleashed")
        }
        guard focusedElementKnown else {
            return Decision(allowed:false, reason:"Focused field unknown — live vision paused")
        }
        if focusedRole == "AXSecureTextField" || focusedSubrole == "AXSecureTextField" {
            return Decision(allowed:false, reason:"Secure password field focused — live vision paused")
        }
        let bid = (bundleID ?? "").lowercased()
        if sensitiveBundleSubstrings.contains(where:bid.contains) {
            return Decision(allowed:false, reason:"Sensitive app (\(appName)) — live vision paused")
        }
        let appLow = appName.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        if sensitiveAppNames.contains(appLow) {
            return Decision(allowed:false, reason:"Sensitive app (\(appName)) — live vision paused")
        }
        let titleLow = windowTitle.lowercased()
        if sensitiveTitleTerms.contains(where:titleLow.contains) {
            return Decision(allowed:false, reason:"Sensitive window — live vision paused")
        }
        return Decision(allowed:true, reason:"ok")
    }
}
