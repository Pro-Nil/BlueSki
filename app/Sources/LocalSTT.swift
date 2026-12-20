import AVFoundation
import Darwin
import Foundation

/// Selectable on-device speech-to-text engines (zero cloud audio transmission).
enum STTEngineKind: String, CaseIterable, Equatable, Sendable {
    case apple = "Apple Speech"
    case whisper = "Local Whisper"

    static var selected:STTEngineKind {
        get {
            STTEngineKind(rawValue:UserDefaults.standard.string(forKey:"sttEngine") ?? "") ?? .apple
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey:"sttEngine")
        }
    }
}

/// Pure RIFF/WAVE encoder, multipart builder, and transcript artifact cleaner for Local Whisper servers.
enum WAVEncoder {
    /// Wrap raw 16-bit little-endian signed PCM bytes in a standard 44-byte RIFF/WAVE header (< 1 µs).
    static func encode(pcm16:Data, sampleRate:UInt32 = 16_000, channels:UInt16 = 1) -> Data {
        let bitsPerSample:UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(min(pcm16.count, Int(UInt32.max - 36)))
        let chunkSize = 36 + dataSize

        var out = Data(capacity:44 + pcm16.count)
        out.append(contentsOf:"RIFF".utf8)
        appendLE(&out, chunkSize)
        out.append(contentsOf:"WAVE".utf8)
        out.append(contentsOf:"fmt ".utf8)
        appendLE(&out, UInt32(16))
        appendLE(&out, UInt16(1)) // PCM
        appendLE(&out, channels)
        appendLE(&out, sampleRate)
        appendLE(&out, byteRate)
        appendLE(&out, blockAlign)
        appendLE(&out, bitsPerSample)
        out.append(contentsOf:"data".utf8)
        appendLE(&out, dataSize)
        out.append(pcm16)
        return out
    }

    private static func appendLE<T: FixedWidthInteger>(_ data:inout Data, _ value:T) {
        var le = value.littleEndian
        withUnsafeBytes(of:&le) { data.append(contentsOf:$0) }
    }

    /// Build an RFC-7578 multipart/form-data payload for `whisper-server` `/inference`.
    static func multipartBody(wavData:Data, boundary:String, fields:[(String, String)] = []) -> Data {
        var body = Data(capacity:wavData.count + 512)
        for (name, val) in fields {
            body.append(contentsOf:"--\(boundary)\r\n".utf8)
            body.append(contentsOf:"Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8)
            body.append(contentsOf:"\(val)\r\n".utf8)
        }
        body.append(contentsOf:"--\(boundary)\r\n".utf8)
        body.append(contentsOf:"Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8)
        body.append(contentsOf:"Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(wavData)
        body.append(contentsOf:"\r\n--\(boundary)--\r\n".utf8)
        return body
    }

    private static let artifactTokens:[String] = [
        "[BLANK_AUDIO]", "[SILENCE]", "[MUSIC]", "[APPLAUSE]", "[LAUGHTER]",
        "(blank audio)", "(silence)", "(music)", "(applause)", "(laughter)",
        "[inaudible]", "(inaudible)"
    ]
    private static let artifactRegex = try! NSRegularExpression(pattern: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*"#)

    /// Strip Whisper hallucination/bracketed markers, musical symbols, and noise-only punctuation.
    static func cleanTranscript(_ raw:String) -> String {
        var s = raw.replacingOccurrences(of: "♪", with: " ").replacingOccurrences(of: "♫", with: " ")
        for tok in artifactTokens {
            s = s.replacingOccurrences(of:tok, with:" ", options:.caseInsensitive)
        }
        let ns = s as NSString
        s = artifactRegex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        let cleaned = s.split(whereSeparator:{$0.isWhitespace || $0.isNewline}).joined(separator:" ").trimmingCharacters(in:.whitespacesAndNewlines)
        guard cleaned.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return "" }
        return cleaned
    }

    /// Extract and clean `"text"` from a Local Whisper server JSON response.
    static func parseTranscriptionJSON(_ data:Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let text = obj["text"] as? String else {return nil}
        return cleanTranscript(text)
    }
}

/// Fast (< 1 ms) local discovery for Apple MLX Whisper and optional whisper.cpp binaries.
enum LocalSTTConfig {
    static let defaultWhisperMLXModel = "mlx-community/whisper-base.en-mlx"

    static var appSupportDir:URL {
        URL(fileURLWithPath:NSHomeDirectory() + "/Library/Application Support/Blueski", isDirectory:true)
    }
    static var sttDirectory:URL {
        appSupportDir.appendingPathComponent("stt", isDirectory:true)
    }
    static var modelsDirectory:URL {
        appSupportDir.appendingPathComponent("models", isDirectory:true)
    }

    static var whisperModel:String {
        let custom = (UserDefaults.standard.string(forKey:"whisperMLXModel") ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        return custom.isEmpty ? defaultWhisperMLXModel : custom
    }

    static func mlxPythonBinary() -> String? {
        let candidates = [
            sttDirectory.appendingPathComponent("whisper-venv/bin/python").path,
            sttDirectory.appendingPathComponent("mlx-venv/bin/python").path
        ]
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath:$0) }
    }

    /// Instant filesystem site-packages check (< 1 ms, zero subprocess spawn on MainActor).
    static func hasSitePackage(_ packageName:String, pythonPath:String? = nil) -> Bool {
        guard let py = pythonPath ?? mlxPythonBinary() else {return false}
        let venvRoot = URL(fileURLWithPath:py).deletingLastPathComponent().deletingLastPathComponent()
        let libDir = venvRoot.appendingPathComponent("lib", isDirectory:true)
        let fm = FileManager.default
        guard let pyDirs = try? fm.contentsOfDirectory(atPath:libDir.path) else {return false}
        for d in pyDirs where d.hasPrefix("python") {
            let pkgDir = libDir.appendingPathComponent("\(d)/site-packages/\(packageName)").path
            if fm.fileExists(atPath:pkgDir) {return true}
        }
        return false
    }

    static func whisperServerBinary() -> String? {
        let paths = ["/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"]
        return paths.first { FileManager.default.isExecutableFile(atPath:$0) }
    }

    static func whisperCLIBinary() -> String? {
        let paths = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli", "/opt/homebrew/bin/whisper-cpp"]
        return paths.first { FileManager.default.isExecutableFile(atPath:$0) }
    }

    static func whisperGGMLModelPath() -> String? {
        let dirs = [
            modelsDirectory.path,
            NSHomeDirectory() + "/.cache/whisper",
            "/opt/homebrew/share/whisper-cpp"
        ]
        let preferred = [
            "ggml-large-v3-turbo-q5_0.bin", "ggml-small.en.bin", "ggml-base.en.bin",
            "ggml-base.bin", "ggml-tiny.en.bin", "ggml-tiny.bin"
        ]
        let fm = FileManager.default
        for dir in dirs {
            for name in preferred {
                let p = dir + "/" + name
                if fm.fileExists(atPath:p) {return p}
            }
            if let items = try? fm.contentsOfDirectory(atPath:dir),
               let anyBin = items.first(where:{$0.hasPrefix("ggml-") && $0.hasSuffix(".bin")}) {
                return dir + "/" + anyBin
            }
        }
        return nil
    }

    static func isAvailable(_ engine:STTEngineKind) -> Bool {
        switch engine {
        case .apple:
            return true
        case .whisper:
            if hasSitePackage("mlx_whisper") {return true}
            return whisperServerBinary() != nil && whisperGGMLModelPath() != nil
        }
    }

    static func statusSummary(for engine:STTEngineKind) -> (ready:Bool, detail:String) {
        switch engine {
        case .apple:
            return (true, "Built-in speech recognition. Uses on-device recognition where supported.")
        case .whisper:
            if hasSitePackage("mlx_whisper") {
                return (true, "MLX Whisper installed. Apple Speech is the fallback.")
            }
            if let model = whisperGGMLModelPath(), whisperServerBinary() != nil {
                let name = URL(fileURLWithPath:model).lastPathComponent
                return (true, "whisper.cpp ready (\(name)).")
            }
            return (false, "Not installed. Run scripts/setup-stt.sh to install Local Whisper.")
        }
    }

    /// Reserve an available ephemeral loopback port on 127.0.0.1.
    static func freeLoopbackPort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {return 18_765}
        defer {close(fd)}
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr:inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to:&addr) {
            $0.withMemoryRebound(to:sockaddr.self, capacity:1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {return 18_765}
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to:&addr) {
            $0.withMemoryRebound(to:sockaddr.self, capacity:1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {return 18_765}
        return UInt16(bigEndian:addr.sin_port)
    }
}

/// Persistent RAM-warm loopback HTTP daemon hosting Apple Silicon MLX Whisper
/// (plus automatic `whisper-server` support when `whisper.cpp` is installed).
/// Binds strictly to 127.0.0.1 with a random per-launch `X-Blueski-Token` header and zero disk temp files.
final class WarmLocalSTTServer: @unchecked Sendable {
    static let shared = WarmLocalSTTServer()

    private let lock = NSLock()
    private let session:URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 20
        return URLSession(configuration:cfg, delegate:NoRedirect(), delegateQueue:nil)
    }()
    private var proc:Process?
    private var activeModel = ""
    private var port:UInt16 = 0
    private var authToken = ""
    private var isWhisperCpp = false
    private var ready = false
    private var startingTask:Task<Void, Error>?

    var isWarm:Bool {
        lock.withLock {ready && proc?.isRunning == true}
    }

    func stop() {
        let (p, st) = lock.withLock { () -> (Process?, Task<Void, Error>?) in
            let old = proc; let oldStart = startingTask
            proc = nil; activeModel = ""
            port = 0; authToken = ""; isWhisperCpp = false; ready = false; startingTask = nil
            return (old, oldStart)
        }
        st?.cancel()
        if let p, p.isRunning {p.terminate()}
    }

    func prewarm(engine:STTEngineKind) {
        guard engine == .whisper, LocalSTTConfig.isAvailable(.whisper) else {return}
        Task.detached(priority:.utility) {
            _ = try? await self.ensureRunning(engine:.whisper)
        }
    }

    /// Loopback-only Python MLX Whisper server written to `~/Library/Application Support/Blueski/stt/whisper_server.py`.
    private static let whisperMLXScript = #"""
import hmac, io, json, os, sys, time, wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import numpy as np
import mlx_whisper

MODEL_ID = sys.argv[1]
PORT = int(sys.argv[2])
TOKEN = os.environ.get("BLUESKI_STT_TOKEN", "")
if not TOKEN:
    raise RuntimeError("BLUESKI_STT_TOKEN is required")

# Pre-load model weights & compile Metal shaders on startup so the first spoken command is instant.
try:
    _ = mlx_whisper.transcribe(
        np.zeros(8000, dtype=np.float32),
        path_or_hf_repo=MODEL_ID,
        temperature=0.0,
        condition_on_previous_text=False,
    )
except Exception:
    raise

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _authorized(self):
        supplied = self.headers.get("X-Blueski-Token", "")
        return bool(TOKEN) and hmac.compare_digest(supplied, TOKEN)

    def _send_json(self, code, obj):
        payload = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        if self.path == "/health":
            if not self._authorized():
                self._send_json(403, {"error": "forbidden"})
                return
            self._send_json(200, {"ok": True, "engine": "whisper", "model": MODEL_ID})
            return
        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/inference":
            self._send_json(404, {"error": "not found"})
            return
        if not self._authorized():
            self._send_json(403, {"error": "forbidden"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 44 or length > 25_000_000:
                self._send_json(400, {"error": "invalid audio size"})
                return
            wav_bytes = self.rfile.read(length)
            lang = self.headers.get("X-Blueski-Lang", "").strip()
            t0 = time.perf_counter()
            with wave.open(io.BytesIO(wav_bytes), "rb") as w:
                raw = w.readframes(w.getnframes())
            audio_f32 = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
            kwargs = {
                "path_or_hf_repo": MODEL_ID,
                "temperature": 0.0,
                "condition_on_previous_text": False,
            }
            if lang and not MODEL_ID.endswith(".en-mlx") and not MODEL_ID.endswith(".en"):
                kwargs["language"] = lang
            out = mlx_whisper.transcribe(audio_f32, **kwargs)
            text = (out.get("text", "") or "").strip()
            ms = int(round((time.perf_counter() - t0) * 1000))
            self._send_json(200, {"text": text, "ms": ms})
        except Exception as e:
            self._send_json(500, {"error": str(e)})

server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
bound_port = server.server_address[1]
sys.stdout.write(f"READY {bound_port}\n")
sys.stdout.flush()
server.serve_forever()
"""#

    private func desiredModel() -> String {
        LocalSTTConfig.hasSitePackage("mlx_whisper")
            ? LocalSTTConfig.whisperModel
            : (LocalSTTConfig.whisperGGMLModelPath() ?? "")
    }

    func ensureRunning(engine:STTEngineKind = .whisper) async throws -> (port:UInt16, token:String, whisperCpp:Bool) {
        guard engine == .whisper else {throw ModelFailure(description:"Apple Speech does not use local server.")}
        let targetModel = desiredModel()

        let existing:(Bool, UInt16, String, Bool, Task<Void, Error>?) = lock.withLock {
            if ready && proc?.isRunning == true && activeModel == targetModel {
                return (true, port, authToken, isWhisperCpp, nil)
            }
            if activeModel == targetModel, let st = startingTask {
                return (false, port, authToken, isWhisperCpp, st)
            }
            return (false, 0, "", false, nil)
        }
        if existing.0 {return (existing.1, existing.2, existing.3)}
        if let waitTask = existing.4 {
            try await waitTask.value
            return lock.withLock {(port, authToken, isWhisperCpp)}
        }

        stop()
        let launchPort = LocalSTTConfig.freeLoopbackPort()
        let launchToken = UUID().uuidString.replacingOccurrences(of:"-", with:"") + UUID().uuidString.replacingOccurrences(of:"-", with:"")

        let bootTask = Task<Void, Error> {
            let p = Process()
            let useWhisperCpp:Bool
            var outPipe:Pipe?
            var resolvedPort:UInt16 = launchPort
            if !LocalSTTConfig.hasSitePackage("mlx_whisper"),
               let bin = LocalSTTConfig.whisperServerBinary(),
               let ggml = LocalSTTConfig.whisperGGMLModelPath() {
                useWhisperCpp = true
                p.executableURL = URL(fileURLWithPath:bin)
                p.arguments = ["-m", ggml, "--host", "127.0.0.1", "--port", String(launchPort), "--no-timestamps", "-t", "4"]
                p.environment = HarnessRuntime.cleanSubprocessEnvironment(scrubAPIKeys:true)
                p.standardOutput = FileHandle.nullDevice
            } else {
                useWhisperCpp = false
                guard let py = LocalSTTConfig.mlxPythonBinary(),
                      LocalSTTConfig.hasSitePackage("mlx_whisper", pythonPath:py) else {
                    throw ModelFailure(description:"Local Whisper is not installed yet. Run scripts/setup-stt.sh.")
                }
                let dir = LocalSTTConfig.sttDirectory
                try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
                let scriptURL = dir.appendingPathComponent("whisper_server.py")
                try Self.whisperMLXScript.write(to:scriptURL, atomically:true, encoding:.utf8)
                try? FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:scriptURL.path)
                p.executableURL = URL(fileURLWithPath:py)
                // Bind port 0 after model warmup so no local process can hijack the port during startup.
                p.arguments = [scriptURL.path, targetModel, "0"]
                var env = HarnessRuntime.cleanSubprocessEnvironment(scrubAPIKeys:true)
                env["BLUESKI_STT_TOKEN"] = launchToken
                env["TOKENIZERS_PARALLELISM"] = "false"
                env["HF_HUB_DISABLE_XET"] = "1"
                p.environment = env
                let pipe = Pipe()
                p.standardOutput = pipe
                outPipe = pipe
            }
            p.standardInput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()

            if let pipe = outPipe {
                let fh = pipe.fileHandleForReading
                let readyPort:UInt16 = try await Task.detached(priority:.userInitiated) {
                    var buf = Data()
                    let fd = fh.fileDescriptor
                    let end = Date().addingTimeInterval(45)
                    while Date() < end {
                        var pfd = pollfd(fd:fd, events:Int16(POLLIN), revents:0)
                        let ms = max(10, Int32(min(500, end.timeIntervalSinceNow * 1000)))
                        let rc = Darwin.poll(&pfd, 1, ms)
                        if rc > 0 {
                            let chunk = fh.availableData
                            if chunk.isEmpty {break}
                            buf.append(chunk)
                            if let nl = buf.firstIndex(of:10),
                               let line = String(data:buf.prefix(upTo:nl), encoding:.utf8)?.trimmingCharacters(in:.whitespacesAndNewlines),
                               line.hasPrefix("READY "),
                               let parsed = UInt16(line.dropFirst(6)), parsed > 0 {
                                try? fh.close()
                                return parsed
                            }
                        } else if rc < 0 && errno != EINTR {
                            break
                        }
                    }
                    try? fh.close()
                    throw ModelFailure(description:"Local Whisper server exited or timed out during startup.")
                }.value
                resolvedPort = readyPort
            }

            self.lock.withLock {
                self.proc = p
                self.activeModel = targetModel
                self.port = resolvedPort
                self.authToken = launchToken
                self.isWhisperCpp = useWhisperCpp
            }

            let healthURL = URL(string:"http://127.0.0.1:\(resolvedPort)/health")!
            let deadline = ProcessInfo.processInfo.systemUptime + 45.0
            while ProcessInfo.processInfo.systemUptime < deadline {
                try Task.checkCancellation()
                guard p.isRunning else {
                    throw ModelFailure(description:"Local Whisper server exited during startup.")
                }
                var hReq = URLRequest(url:healthURL, timeoutInterval:2)
                if !useWhisperCpp {
                    hReq.setValue(launchToken, forHTTPHeaderField:"X-Blueski-Token")
                }
                if let (data, resp) = try? await self.session.data(for:hReq),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    let verified:Bool
                    if useWhisperCpp {
                        verified = true
                    } else if let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                              obj["ok"] as? Bool == true, obj["engine"] as? String == "whisper" {
                        verified = true
                    } else {
                        verified = false
                    }
                    if verified {
                        self.lock.withLock {
                            self.ready = true
                            self.startingTask = nil
                        }
                        return
                    }
                }
                try await Task.sleep(nanoseconds:120_000_000)
            }
            self.stop()
            throw ModelFailure(description:"Local Whisper server timed out while warming up.")
        }

        lock.withLock {
            activeModel = targetModel
            startingTask = bootTask
        }
        do {
            try await bootTask.value
            return lock.withLock {(port, authToken, isWhisperCpp)}
        } catch {
            lock.withLock { self.startingTask = nil }
            throw error
        }
    }

    /// Transcribe 16 kHz mono WAV audio against the warm Local Whisper daemon (~40–60 ms on Apple Silicon).
    func transcribe(wavData:Data, engine:STTEngineKind = .whisper, languageCode:String? = nil) async throws -> String {
        let (serverPort, token, useCpp) = try await ensureRunning(engine:engine)
        guard let url = URL(string:"http://127.0.0.1:\(serverPort)/inference") else {
            throw ModelFailure(description:"Invalid Local Whisper endpoint.")
        }
        var req = URLRequest(url:url, timeoutInterval:12)
        req.httpMethod = "POST"
        if useCpp {
            let boundary = "BlueskiWAV-\(UUID().uuidString)"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField:"Content-Type")
            req.httpBody = WAVEncoder.multipartBody(wavData:wavData, boundary:boundary, fields:[
                ("response_format", "json"),
                ("temperature", "0.0")
            ])
        } else {
            req.setValue("audio/wav", forHTTPHeaderField:"Content-Type")
            req.setValue(token, forHTTPHeaderField:"X-Blueski-Token")
            if let lang = languageCode, !lang.isEmpty {
                req.setValue(lang, forHTTPHeaderField:"X-Blueski-Lang")
            }
            req.httpBody = wavData
        }
        let (data, resp) = try await session.data(for:req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let msg = String(data:data, encoding:.utf8) ?? "Local Whisper request failed."
            throw ModelFailure(description:String(msg.prefix(160)))
        }
        return WAVEncoder.parseTranscriptionJSON(data) ?? ""
    }
}

/// Early push-to-talk Whisper gate (mirrors Freefall `EarlyTranscriber`):
/// while the PTT key is still held down, once a `250 ms` quiet pause occurs after speech,
/// Whisper starts final-quality transcription early, cancelling only if soft post-snapshot speech follows.
enum EarlySpeechGate {
    static let pauseDelay: TimeInterval = 0.25
    static let afterMarginDb: Double = 6.0
    static let minDbAfter: Double = -45.0

    static func shouldStart(
        manualEndOfSpeech: Bool,
        heardSpeech: Bool,
        quietSeconds: TimeInterval,
        pcmBytes: Int,
        lastSnapshotBytes: Int,
        hasActiveOrReadyTask: Bool
    ) -> Bool {
        manualEndOfSpeech &&
        heardSpeech &&
        quietSeconds >= pauseDelay &&
        pcmBytes >= 1_600 &&
        pcmBytes != lastSnapshotBytes &&
        !hasActiveOrReadyTask
    }

    static func hasPostSnapshotSpeech(voiced: Bool, db: Double, floorDb: Double) -> Bool {
        voiced || db > max(minDbAfter, floorDb + afterMarginDb)
    }
}

/// On-device `SpeechSource` powered by RAM-warm Local Whisper with live partial streaming,
/// 300 ms pre-roll ring buffer (zero clipped first syllables), adaptive VAD, steady-noise escape,
/// push-to-talk early Whisper pre-transcription, and SpeechIntent smart pauses.
@MainActor final class LocalSTTVoice: SpeechSource {
    private let engine = AVAudioEngine()
    private var id = UUID()
    private var tapped = false
    private var timer:Task<Void, Never>?
    private var partialTask:Task<Void, Never>?
    private var earlyTask:Task<String, Error>?
    private var finalTask:Task<Void, Never>?
    private var activeFinished:((VoiceResult) -> Void)?
    private var intent = SpeechIntent()
    private var checkTask:Task<Void, Never>?
    private var lastSound = Date.distantPast
    private var lastChange = Date.distantPast
    private var lastPartialAt = Date.distantPast
    private var lastPartialBytes = 0
    private var earlySnapshotBytes = 0
    private var earlyValid = false
    private var transcriptText = ""
    private var draining = false
    var manualEndOfSpeech = false
    var onLevel:((Double)->Void)?

    private final class AudioBufferState: @unchecked Sendable {
        let lock = NSLock()
        var floor:Float = 0.00003
        var preRoll = Data()
        var pcm = Data()
        var heardSpeech = false
        var escape = SteadyNoiseEscape()
        var earlyArmBytes:Int?
        var postSnapshotVoice = false
        let maxPreRollBytes = 9_600      // 300 ms @ 16 kHz mono Int16
        let maxTotalBytes = 1_920_000    // 60 s cap

        func evaluateEnergy(_ meanSq:Float?, now:TimeInterval) -> (voiced:Bool, db:Double, floorDb:Double) {
            let db = SteadyNoiseEscape.dBFS(meanSquare: Double(meanSq ?? 0))
            return lock.withLock {
                let floorDb = SteadyNoiseEscape.dBFS(meanSquare: Double(max(1e-7, floor)))
                guard let meanSq else {
                    return (false, db, floorDb)
                }
                let t = max(0.000035, floor * 2.8)
                if meanSq > t {
                    if let escapedDb = escape.update(db: db, floorDb: floorDb, now: now) {
                        floor = min(0.01, max(floor, Float(pow(10.0, escapedDb / 10.0))))
                        return (false, db, floorDb)
                    }
                    return (true, db, floorDb)
                } else {
                    floor = min(0.0015, max(0.000010, floor * 0.96 + meanSq * 0.04))
                    return (false, db, floorDb)
                }
            }
        }

        func append(_ chunk:Data, voiced:Bool, db:Double, floorDb:Double) -> Bool {
            lock.withLock {
                if !heardSpeech {
                    if voiced {
                        heardSpeech = true
                        pcm.append(preRoll)
                        preRoll.removeAll(keepingCapacity:false)
                        pcm.append(chunk)
                        return true
                    }
                    preRoll.append(chunk)
                    if preRoll.count > maxPreRollBytes {
                        preRoll.removeFirst(preRoll.count - maxPreRollBytes)
                    }
                    return false
                }
                if pcm.count + chunk.count <= maxTotalBytes {
                    pcm.append(chunk)
                }
                if earlyArmBytes != nil,
                   EarlySpeechGate.hasPostSnapshotSpeech(voiced: voiced, db: db, floorDb: floorDb) {
                    postSnapshotVoice = true
                }
                return voiced
            }
        }

        func armEarly(snapshotBytes:Int) {
            lock.withLock {
                earlyArmBytes = snapshotBytes
                postSnapshotVoice = false
            }
        }

        func clearEarly() {
            lock.withLock {
                earlyArmBytes = nil
                postSnapshotVoice = false
            }
        }

        func snapshot() -> (pcm:Data, heardSpeech:Bool, postSnapshotVoice:Bool) {
            lock.withLock {(pcm, heardSpeech, postSnapshotVoice)}
        }

        func reset() {
            lock.withLock {
                floor = 0.00003
                preRoll.removeAll(keepingCapacity:false)
                pcm.removeAll(keepingCapacity:false)
                heardSpeech = false
                escape.reset()
                earlyArmBytes = nil
                postSnapshotVoice = false
            }
        }
    }

    private let audioState = AudioBufferState()

    private func closeMic() {
        if tapped {
            engine.stop()
            engine.inputNode.removeTap(onBus:0)
            tapped = false
        }
    }

    func stop() {
        id = UUID()
        checkTask?.cancel(); checkTask = nil
        timer?.cancel(); timer = nil
        partialTask?.cancel(); partialTask = nil
        earlyTask?.cancel(); earlyTask = nil
        finalTask?.cancel(); finalTask = nil
        intent = SpeechIntent()
        closeMic()
        audioState.reset()
        activeFinished = nil
        transcriptText = ""
        lastPartialBytes = 0
        earlySnapshotBytes = 0
        earlyValid = false
        draining = false
        onLevel?(0)
    }

    private func deliver(_ result:VoiceResult) {
        guard let done = activeFinished else {return}
        stop()
        done(result)
    }

    func finishNow() {
        guard !draining, activeFinished != nil else {return}
        draining = true
        let token = id
        checkTask?.cancel(); checkTask = nil
        timer?.cancel(); timer = nil
        partialTask?.cancel(); partialTask = nil
        let speculativeTask = earlyValid ? earlyTask : nil
        earlyTask = nil
        earlyValid = false
        closeMic()
        onLevel?(0)
        VoiceCues.shared.play(.end)

        let snap = audioState.snapshot()
        audioState.clearEarly()
        guard snap.heardSpeech, snap.pcm.count >= 1_600 else {
            speculativeTask?.cancel()
            let cleaned = VoiceTurn.cleanTranscript(transcriptText)
            deliver(cleaned.isEmpty ? .idle : .words(cleaned))
            return
        }
        let useSpeculative = speculativeTask != nil && !snap.postSnapshotVoice
        if !useSpeculative {
            speculativeTask?.cancel()
        }
        let lang = Voice.activeLocaleIdentifier().split(separator:"-").first.map(String.init)
        finalTask = Task { [weak self] in
            do {
                let rawText:String
                if useSpeculative, let speculativeTask {
                    rawText = try await speculativeTask.value
                } else {
                    let wav = WAVEncoder.encode(pcm16:snap.pcm, sampleRate:16_000, channels:1)
                    rawText = try await WarmLocalSTTServer.shared.transcribe(wavData:wav, engine:.whisper, languageCode:lang)
                }
                guard !Task.isCancelled, let self, self.id == token else {return}
                let text = VoiceTurn.cleanTranscript(rawText)
                self.deliver(text.isEmpty ? .idle : .words(text))
            } catch {
                guard !Task.isCancelled, let self, self.id == token else {return}
                self.deliver(.error(error.localizedDescription))
            }
        }
    }

    func start(update:@escaping (String)->Void, finished:@escaping (VoiceResult)->Void) async {
        stop()
        activeFinished = finished
        let token = id

        guard await AVCaptureDevice.requestAccess(for:.audio) else {
            if token == id {deliver(.error("Allow Microphone in System Settings."))}
            return
        }
        guard token == id else {return}

        if !WarmLocalSTTServer.shared.isWarm {
            update("Warming Local Whisper…")
            do {
                _ = try await WarmLocalSTTServer.shared.ensureRunning(engine:.whisper)
            } catch {
                if token == id {deliver(.error(error.localizedDescription))}
                return
            }
            guard token == id else {return}
            update("")
        }

        engine.reset()
        let input = engine.inputNode
        let hwFormat = MicTapSupport.tapFormat(
            hardware: input.inputFormat(forBus: 0),
            node: input.outputFormat(forBus: 0)
        )
        guard hwFormat.channelCount > 0 && hwFormat.sampleRate > 0,
              let targetFormat = AVAudioFormat(commonFormat:.pcmFormatInt16, sampleRate:16_000, channels:1, interleaved:true),
              let converter = MicTapSupport.makeConverter(from: hwFormat, to: targetFormat) else {
            deliver(.error("No microphone available for Local Whisper."))
            return
        }

        let bufState = self.audioState
        bufState.reset()
        let watch = MicrophoneAudioWatchBox()
        var lastOnsetTrigger:TimeInterval = 0
        var lastLevelEmit:TimeInterval = 0
        watch.start()
        input.installTap(onBus:0, bufferSize:1024, format:hwFormat) { [weak self] buf, _ in
            guard let pcm = PCM16Codec.convert(buf, converter:converter, targetFormat:targetFormat), !pcm.isEmpty else {return}
            watch.pcm()
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let energy = PCM16Codec.meanSquareFloat(buf)
            if let energy, nowUptime - lastLevelEmit >= 0.048 {
                lastLevelEmit = nowUptime
                let lvl = AudioLevelNormalizer.normalized(meanSquare:energy)
                DispatchQueue.main.async {
                    if self?.id == token { self?.onLevel?(lvl) }
                }
            }
            let (voiced, db, floorDb) = bufState.evaluateEnergy(energy, now: nowUptime)
            let activeSpeech = bufState.append(pcm, voiced:voiced, db:db, floorDb:floorDb)
            if activeSpeech {
                if nowUptime - lastOnsetTrigger >= 0.35 {
                    lastOnsetTrigger = nowUptime
                    SpeechHesitationGate.shared.noteSpeechOnset(holdMs:140, now:nowUptime)
                }
                DispatchQueue.main.async {
                    if self?.id == token {self?.lastSound = Date()}
                }
            }
        }
        tapped = true
        do {try engine.start()} catch {watch.stop(); deliver(.error(error.localizedDescription)); return}

        let began = Date()
        lastChange = began; lastSound = began; lastPartialAt = began
        let pace = SpeechPace.selected
        let useIntent = UserDefaults.standard.object(forKey:"semanticPauses") as? Bool ?? true
        let lang = Voice.activeLocaleIdentifier().split(separator:"-").first.map(String.init)

        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds:40_000_000)
                guard let self, self.id == token, !Task.isCancelled, !self.draining else {watch.stop(); return}
                if watch.checkStall() {
                    watch.stop()
                    self.deliver(.error("Microphone stopped responding. Check input device."))
                    return
                }
                let now = Date()
                let snap = self.audioState.snapshot()

                if snap.postSnapshotVoice && self.earlyValid {
                    self.earlyValid = false
                    self.earlyTask?.cancel()
                    self.earlyTask = nil
                    self.audioState.clearEarly()
                }

                let quiet = now.timeIntervalSince(self.lastSound)
                if EarlySpeechGate.shouldStart(
                    manualEndOfSpeech: self.manualEndOfSpeech,
                    heardSpeech: snap.heardSpeech,
                    quietSeconds: quiet,
                    pcmBytes: snap.pcm.count,
                    lastSnapshotBytes: self.earlySnapshotBytes,
                    hasActiveOrReadyTask: self.earlyValid || self.earlyTask != nil
                ) {
                    self.partialTask?.cancel(); self.partialTask = nil
                    let snapCount = snap.pcm.count
                    self.earlySnapshotBytes = snapCount
                    self.earlyValid = true
                    self.audioState.armEarly(snapshotBytes: snapCount)
                    let wav = WAVEncoder.encode(pcm16: snap.pcm, sampleRate: 16_000, channels: 1)
                    self.earlyTask = Task {
                        try await WarmLocalSTTServer.shared.transcribe(wavData: wav, engine: .whisper, languageCode: lang)
                    }
                }

                if snap.heardSpeech && !self.earlyValid && self.partialTask == nil && snap.pcm.count >= 4_800 &&
                   snap.pcm.count != self.lastPartialBytes && now.timeIntervalSince(self.lastPartialAt) >= 0.36 {
                    self.lastPartialAt = now
                    self.lastPartialBytes = snap.pcm.count
                    let wav = WAVEncoder.encode(pcm16:snap.pcm, sampleRate:16_000, channels:1)
                    self.partialTask = Task { [weak self] in
                        defer { Task { @MainActor in self?.partialTask = nil } }
                        guard let rawText = try? await WarmLocalSTTServer.shared.transcribe(wavData:wav, engine:.whisper, languageCode:lang),
                              !Task.isCancelled else {return}
                        let text = VoiceTurn.cleanTranscript(rawText)
                        await MainActor.run {
                            guard let self, self.id == token, !self.draining else {return}
                            if !text.isEmpty && text != self.transcriptText {
                                self.transcriptText = text
                                self.checkTask?.cancel()
                                self.intent.revised(gaps:[])
                                self.lastChange = Date()
                                update(text)
                            }
                        }
                    }
                }

                let stable = now.timeIntervalSince(self.lastChange)
                let text = self.transcriptText

                if !self.manualEndOfSpeech, !text.isEmpty, useIntent,
                   let version = self.intent.beginCheck(text, stable:stable, quiet:quiet, pace:pace) {
                    self.checkTask?.cancel()
                    self.checkTask = Task { [weak self] in
                        let result = await SpeechIntent.classify(text)
                        guard !Task.isCancelled, let self, self.id == token, !self.draining else {return}
                        self.intent.resolve(result, for:version)
                    }
                }

                if !self.manualEndOfSpeech {
                    if !text.isEmpty && self.intent.ready(text, stable:stable, quiet:quiet, pace:pace) {
                        self.finishNow()
                        return
                    }
                    if snap.heardSpeech && text.isEmpty && quiet >= 1.2 && snap.pcm.count >= 6_400 {
                        self.finishNow()
                        return
                    }
                    if !snap.heardSpeech && now.timeIntervalSince(began) >= 12.0 {
                        self.deliver(.idle)
                        return
                    }
                }
                if now.timeIntervalSince(began) > 55 {
                    self.finishNow()
                    return
                }
            }
        }
    }
}

/// Seamless router between built-in Apple Speech and warm Local Whisper with automatic fallback.
@MainActor final class CompositeVoice: SpeechSource {
    private let apple = Voice()
    private let local = LocalSTTVoice()
    private var active:SpeechSource?

    var manualEndOfSpeech:Bool = false {
        didSet {
            apple.manualEndOfSpeech = manualEndOfSpeech
            local.manualEndOfSpeech = manualEndOfSpeech
        }
    }

    var onLevel:((Double)->Void)? = nil {
        didSet {
            apple.onLevel = onLevel
            local.onLevel = onLevel
        }
    }

    func stop() {
        apple.stop()
        local.stop()
        active = nil
    }

    func finishNow() {
        active?.finishNow()
    }

    func start(update:@escaping (String)->Void, finished:@escaping (VoiceResult)->Void) async {
        stop()
        let selected = STTEngineKind.selected
        let useLocal = selected == .whisper && LocalSTTConfig.isAvailable(.whisper)
        let target:SpeechSource = useLocal ? local : apple
        target.manualEndOfSpeech = manualEndOfSpeech
        active = target

        if useLocal {
            await local.start(update:update) { [weak self] result in
                if case .error = result, let self {
                    self.active = self.apple
                    self.apple.manualEndOfSpeech = self.manualEndOfSpeech
                    Task { @MainActor in
                        await self.apple.start(update:update, finished:finished)
                    }
                    return
                }
                finished(result)
            }
        } else {
            await apple.start(update:update, finished:finished)
        }
    }
}
