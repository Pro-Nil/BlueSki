import AppKit
import AVFoundation
import Foundation

/// Subtle synthesized earcon cues for voice start/stop, completion, and errors.
/// Pure in-memory PCM16 WAV generation keeps the bundle asset-free and zero-dependency.
enum VoiceCue: String, CaseIterable, Sendable {
    case start
    case end
    case done
    case error
}

/// Pure normalized mic loudness mapper (`meanSquare` -> `0.0...1.0`) for live orb & pill reactivity.
enum AudioLevelNormalizer {
    static func normalized(meanSquare: Float, minDB: Double = -56.0, maxDB: Double = -14.0) -> Double {
        guard meanSquare.isFinite, meanSquare > 1e-8 else { return 0.0 }
        let db = 10.0 * log10(Double(meanSquare))
        let span = max(1.0, maxDB - minDB)
        return min(1.0, max(0.0, (db - minDB) / span))
    }

    static func smoothed(current: Double, target: Double, attack: Double = 0.55, release: Double = 0.25) -> Double {
        let clamped = min(1.0, max(0.0, target))
        let factor = clamped > current ? attack : release
        return min(1.0, max(0.0, current + (clamped - current) * factor))
    }
}

/// Pure trailing-drain policy so Push-to-Talk delivers quickly once speech stops instead of
/// unconditionally stalling for the full 800 ms ceiling when Apple Speech delays `isFinal`.
enum VoiceDrainPolicy {
    static let pttMaxDrainMs: UInt64 = 620
    static let handsFreeMaxDrainMs: UInt64 = 250

    static func shouldDeliver(
        elapsedMs: UInt64,
        quietSinceLastPartialMs: UInt64,
        maxDrainMs: UInt64,
        hasTranscript: Bool
    ) -> Bool {
        if maxDrainMs == 0 || elapsedMs >= maxDrainMs { return true }
        if maxDrainMs <= 300 { return false }
        if hasTranscript {
            return elapsedMs >= 200 && quietSinceLastPartialMs >= 260
        }
        return elapsedMs >= 320
    }
}

/// Non-blocking, toggleable local earcon player (matches Skydive's subtle start/end voice cues).
final class VoiceCues: @unchecked Sendable {
    static let shared = VoiceCues()
    static let enabledKey = "voiceCuesEnabled"

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "local.blueski.voicecues", qos: .userInteractive)
    private var players: [VoiceCue: AVAudioPlayer] = [:]

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) != nil {
                return UserDefaults.standard.bool(forKey: enabledKey)
            }
            return true
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// Synthesize a soft, non-clipping 24 kHz mono PCM16 WAV tone envelope in memory.
    static func synthesizeWAV(cue: VoiceCue, sampleRate: Int = 24_000) -> Data {
        let tones: [(freq: Double, durationMs: Double, gain: Double)]
        switch cue {
        case .start:
            tones = [(523.25, 42, 0.14), (783.99, 52, 0.12)]
        case .end:
            tones = [(659.25, 38, 0.12), (493.88, 52, 0.11)]
        case .done:
            tones = [(880.0, 56, 0.09)]
        case .error:
            tones = [(311.13, 52, 0.13), (261.63, 72, 0.12)]
        }

        let sr = Double(sampleRate)
        var samples: [Int16] = []
        let gapFrames = max(0, Int((sr * 0.014).rounded()))
        for (idx, tone) in tones.enumerated() {
            if idx > 0 {
                samples.append(contentsOf: repeatElement(Int16(0), count: gapFrames))
            }
            let count = max(1, Int((sr * tone.durationMs / 1000.0).rounded()))
            let fadeFrames = max(1, min(count / 3, Int((sr * 0.008).rounded())))
            for i in 0..<count {
                let t = Double(i) / sr
                let attack = i < fadeFrames ? Double(i) / Double(fadeFrames) : 1.0
                let release = (count - 1 - i) < fadeFrames ? Double(count - 1 - i) / Double(fadeFrames) : 1.0
                let env = min(attack, release)
                let wave = sin(2.0 * .pi * tone.freq * t)
                let scaled = max(-1.0, min(1.0, wave * env * tone.gain))
                samples.append(Int16((scaled * 32767.0).rounded()))
            }
        }

        let dataSize = samples.count * 2
        var wav = Data(capacity: 44 + dataSize)
        func appendASCII(_ s: String) { wav.append(contentsOf: s.utf8) }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }

        appendASCII("RIFF")
        appendU32(UInt32(36 + dataSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // mono
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2) // block align
        appendU16(16) // bits per sample
        appendASCII("data")
        appendU32(UInt32(dataSize))
        samples.withUnsafeBufferPointer { buf in
            wav.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(buf.baseAddress)?.assumingMemoryBound(to: UInt8.self),
                count: dataSize
            ))
        }
        return wav
    }

    func play(_ cue: VoiceCue) {
        guard Self.isEnabled else { return }
        guard ProcessInfo.processInfo.environment["BLUESKI_HEADLESS_TEST"] != "1",
              ProcessInfo.processInfo.environment["CI"] == nil else { return }
        // Only emit audible feedback inside an actual running GUI app bundle.
        guard Thread.isMainThread ? (NSApp != nil && NSApp.delegate != nil) : true else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let player: AVAudioPlayer? = self.lock.withLock {
                if let existing = self.players[cue] { return existing }
                let data = Self.synthesizeWAV(cue: cue)
                guard let created = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue) else {
                    return nil
                }
                created.volume = 0.75
                created.prepareToPlay()
                self.players[cue] = created
                return created
            }
            guard let player else { return }
            player.currentTime = 0
            player.play()
        }
    }
}
