import CoreGraphics
import CoreMedia
import Foundation
import VideoToolbox
import WebKit

/// Hardware capability check for macOS VideoToolbox H.264 encoding (matching Skydive's live display stream).
enum VideoToolboxH264Probe {
    static func supportsHardwareH264(width:Int32 = 1280, height:Int32 = 720) -> Bool {
        var session:VTCompressionSession?
        let spec:[String:Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
        ]
        let status = VTCompressionSessionCreate(
            allocator:kCFAllocatorDefault,
            width:width,
            height:height,
            codecType:kCMVideoCodecType_H264,
            encoderSpecification:spec as CFDictionary,
            imageBufferAttributes:nil,
            compressedDataAllocator:nil,
            outputCallback:nil,
            refcon:nil,
            compressionSessionOut:&session
        )
        if let session {
            VTCompressionSessionInvalidate(session)
        }
        return status == noErr
    }
}

/// Pure Foundation SDP + Realtime WebRTC signaling & DataChannel wire builders.
/// Keeps OpenAI API credentials strictly inside Swift memory while exchanging SDP/DataChannel messages.
enum RealtimeWebRTCProtocol {
    static func callsEndpoint(model:String, customEndpoint:String? = nil) throws -> URL {
        let custom = (customEndpoint ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        if !custom.isEmpty {
            guard let u = URL(string:custom),
                  let scheme = u.scheme?.lowercased(),
                  scheme == "https" || (scheme == "http" && (u.host == "127.0.0.1" || u.host == "localhost")) else {
                throw ModelFailure(description:"Custom WebRTC endpoint must be https:// or http://localhost.")
            }
            return u
        }
        let cleanModel = model.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !cleanModel.isEmpty,
              let encoded = cleanModel.addingPercentEncoding(withAllowedCharacters:.urlQueryAllowed),
              let url = URL(string:"https://api.openai.com/v1/realtime/calls?model=\(encoded)") else {
            throw ModelFailure(description:"Enter a valid OpenAI Realtime model name.")
        }
        return url
    }

    static func sdpCallRequest(endpoint:URL, apiKey:String, offerSDP:String) throws -> URLRequest {
        let cleanKey = apiKey.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !cleanKey.isEmpty || endpoint.host == "127.0.0.1" || endpoint.host == "localhost" else {
            throw ModelFailure(description:"Enter your OpenAI API key.")
        }
        var req = URLRequest(url:endpoint, timeoutInterval:20)
        req.httpMethod = "POST"
        req.setValue("application/sdp", forHTTPHeaderField:"Content-Type")
        if !cleanKey.isEmpty {
            req.setValue("Bearer " + cleanKey, forHTTPHeaderField:"Authorization")
        }
        req.httpBody = Data(offerSDP.utf8)
        return req
    }

    /// Reorders `m=audio` to prefer Opus (48kHz FEC) and `m=video` to prefer H.264 (hardware VideoToolbox).
    static func preferH264AndOpus(sdp:String) -> String {
        let lineSep = sdp.contains("\r\n") ? "\r\n" : "\n"
        let lines = sdp.components(separatedBy:lineSep)
        var audioSections:[[String]] = []
        var current:[String] = []
        for line in lines {
            if line.hasPrefix("m=") && !current.isEmpty {
                audioSections.append(current)
                current = [line]
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { audioSections.append(current) }

        let rewritten = audioSections.map { sec -> [String] in
            guard let mLine = sec.first, mLine.hasPrefix("m=") else { return sec }
            let isAudio = mLine.hasPrefix("m=audio ")
            let isVideo = mLine.hasPrefix("m=video ")
            guard isAudio || isVideo else { return sec }
            let codecNeedle = isAudio ? "opus/48000" : "h264/"
            var preferredPTs:[String] = []
            for l in sec where l.hasPrefix("a=rtpmap:") {
                let low = l.lowercased()
                if low.contains(codecNeedle) {
                    let rest = l.dropFirst("a=rtpmap:".count)
                    if let sp = rest.firstIndex(of:" ") {
                        preferredPTs.append(String(rest[..<sp]))
                    }
                }
            }
            guard !preferredPTs.isEmpty else { return sec }
            let parts = mLine.split(separator:" ", omittingEmptySubsequences:true).map(String.init)
            guard parts.count > 3 else { return sec }
            let header = Array(parts[0..<3])
            let pts = Array(parts[3...])
            let front = pts.filter { preferredPTs.contains($0) }
            let rest = pts.filter { !preferredPTs.contains($0) }
            var out = sec
            out[0] = (header + front + rest).joined(separator:" ")
            return out
        }
        return rewritten.flatMap { $0 }.joined(separator:lineSep)
    }

    static func actionReceiptEvent(receipt:ActionExecutionReceipt, base64JPEG:String? = nil) -> [String:Any] {
        var content:[[String:Any]] = [
            ["type": "input_text", "text": "Action result: \(receipt.receiptLine)"]
        ]
        if let base64JPEG, !base64JPEG.isEmpty {
            content.append([
                "type": "input_image",
                "detail": "original",
                "image_url": "data:image/jpeg;base64," + base64JPEG
            ])
        }
        return [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": content
            ]
        ]
    }
}

/// Offscreen WebKit WebRTC bridge providing one DTLS-SRTP connection with:
/// - Opus audio upstream (fed from Swift `RealtimeAudio` PCM16 chunks, zero extra mic prompts)
/// - Hardware H.264 screen video upstream (fed from redacted `LiveScreenFeed` frames)
/// - `"oai-events"` DataChannel for commands down & immediate `results back` telemetry.
/// Automatically keeps API credentials exclusively in Swift URLSession SDP negotiation.
@MainActor final class RealtimeWebRTCClient: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = RealtimeWebRTCClient()

    private static let httpSession = URLSession(configuration:.ephemeral, delegate:NoRedirect(), delegateQueue:nil)
    private var webView:WKWebView?
    private var pageReady = false
    private var pageReadyCont:CheckedContinuation<Void, Error>?
    private var connectCont:CheckedContinuation<Void, Error>?
    private var isConnected = false

    private var onDataChannelEvent:(([String:Any]) -> Void)?
    private var onDisconnect:((String) -> Void)?

    private override init() { super.init() }

    private static let bridgeHTML:String = """
    <!doctype html><html><head><meta charset="utf-8"></head><body>
    <canvas id="scr" width="1280" height="720"></canvas>
    <script>
    (() => {
      let pc = null, dc = null, audioCtx = null, scriptNode = null, pcmQueue = [], remoteAudio = null;
      const canvas = document.getElementById('scr');
      const ctx = canvas.getContext('2d');
      ctx.fillStyle = '#111';
      ctx.fillRect(0, 0, canvas.width, canvas.height);

      function post(type, payload) {
        try { window.webkit.messageHandlers.blueskiRTC.postMessage({ type, payload }); } catch (_) {}
      }

      window.blueskiPushPCM16 = (b64) => {
        if (!b64) return;
        const bin = atob(b64);
        const bytes = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
        const view = new Int16Array(bytes.buffer);
        const floats = new Float32Array(view.length);
        for (let i = 0; i < view.length; i++) floats[i] = view[i] / 32768.0;
        pcmQueue.push(floats);
        if (pcmQueue.length > 40) pcmQueue.shift();
      };

      window.blueskiPushFrame = (b64) => {
        if (!b64) return;
        const img = new Image();
        img.onload = () => {
          const w = Math.min(1280, img.naturalWidth || 1280);
          const h = Math.min(720, img.naturalHeight || 720);
          if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
          ctx.drawImage(img, 0, 0, w, h);
        };
        img.src = 'data:image/jpeg;base64,' + b64;
      };

      window.blueskiSendJSON = (str) => {
        if (dc && dc.readyState === 'open') { dc.send(str); return true; }
        return false;
      };

      window.blueskiCreateOffer = async () => {
        window.blueskiClose();
        pc = new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] });
        audioCtx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate: 24000 });
        const dest = audioCtx.createMediaStreamDestination();
        scriptNode = audioCtx.createScriptProcessor(1024, 1, 1);
        let cur = null, idx = 0;
        scriptNode.onaudioprocess = (e) => {
          const out = e.outputBuffer.getChannelData(0);
          for (let i = 0; i < out.length; i++) {
            if (!cur || idx >= cur.length) { cur = pcmQueue.shift() || null; idx = 0; }
            out[i] = cur ? cur[idx++] : 0;
          }
        };
        scriptNode.connect(dest);
        dest.stream.getAudioTracks().forEach(t => pc.addTrack(t, dest.stream));

        const vStream = canvas.captureStream(15);
        vStream.getVideoTracks().forEach(t => pc.addTrack(t, vStream));

        pc.ontrack = (e) => {
          if (!remoteAudio) { remoteAudio = document.createElement('audio'); remoteAudio.autoplay = true; document.body.appendChild(remoteAudio); }
          remoteAudio.srcObject = e.streams[0];
        };

        dc = pc.createDataChannel('oai-events');
        dc.onopen = () => post('dc_open', {});
        dc.onclose = () => post('dc_close', {});
        dc.onmessage = (e) => post('dc_msg', { raw: e.data });
        pc.onconnectionstatechange = () => {
          if (pc && (pc.connectionState === 'failed' || pc.connectionState === 'closed')) {
            post('pc_state', { state: pc.connectionState });
          }
        };

        const offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        await new Promise((resolve) => {
          if (pc.iceGatheringState === 'complete') return resolve();
          const timer = setTimeout(resolve, 1400);
          pc.onicegatheringstatechange = () => {
            if (pc.iceGatheringState === 'complete') { clearTimeout(timer); resolve(); }
          };
        });
        return pc.localDescription.sdp;
      };

      window.blueskiSetAnswer = async (sdp) => {
        if (!pc) throw new Error('No peer connection');
        await pc.setRemoteDescription({ type: 'answer', sdp });
      };

      window.blueskiClose = () => {
        try { if (dc) dc.close(); } catch (_) {}
        try { if (pc) pc.close(); } catch (_) {}
        try { if (scriptNode) scriptNode.disconnect(); } catch (_) {}
        try { if (audioCtx) audioCtx.close(); } catch (_) {}
        pc = null; dc = null; scriptNode = null; audioCtx = null; pcmQueue = [];
      };

      post('page_ready', {});
    })();
    </script></body></html>
    """

    private func ensureWebView() async throws {
        if pageReady, webView != nil { return }
        if webView == nil {
            let cfg = WKWebViewConfiguration()
            cfg.mediaTypesRequiringUserActionForPlayback = []
            cfg.userContentController.add(self, name:"blueskiRTC")
            let wv = WKWebView(frame:CGRect(x:0, y:0, width:2, height:2), configuration:cfg)
            wv.navigationDelegate = self
            webView = wv
            wv.loadHTMLString(Self.bridgeHTML, baseURL:URL(string:"http://127.0.0.1/")!)
        }
        try await withCheckedThrowingContinuation { (cont:CheckedContinuation<Void, Error>) in
            if pageReady {
                cont.resume()
            } else {
                pageReadyCont = cont
            }
        }
    }

    func connect(
        config:ModelConfig,
        tools:[[String:Any]],
        voiceEnabled:Bool,
        onEvent:@escaping ([String:Any]) -> Void,
        onError:@escaping (String) -> Void
    ) async throws {
        disconnect()
        onDataChannelEvent = onEvent
        onDisconnect = onError
        try await ensureWebView()
        guard let wv = webView else { throw AgentError.invalid }

        guard let offerAny = try await wv.callAsyncJavaScript("return await window.blueskiCreateOffer();", in:nil, contentWorld:.page) as? String else {
            throw ModelFailure(description:"WebRTC SDP offer creation failed.")
        }
        let tunedOffer = RealtimeWebRTCProtocol.preferH264AndOpus(sdp:offerAny)
        let customEP = UserDefaults.standard.string(forKey:ModelConfig.customWebRTCEndpointKey)
        let endpoint = try RealtimeWebRTCProtocol.callsEndpoint(model:config.effectiveModel, customEndpoint:customEP)
        let req = try RealtimeWebRTCProtocol.sdpCallRequest(endpoint:endpoint, apiKey:config.secret, offerSDP:tunedOffer)
        let (data, resp) = try await Self.httpSession.data(for:req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code), let answerSDP = String(data:data, encoding:.utf8), answerSDP.contains("v=0") else {
            disconnect()
            throw ModelFailure(description:"WebRTC handshake unavailable (HTTP \(code)).")
        }

        _ = try await wv.callAsyncJavaScript("await window.blueskiSetAnswer(sdp);", arguments:["sdp": answerSDP], in:nil, contentWorld:.page)

        try await withCheckedThrowingContinuation { (cont:CheckedContinuation<Void, Error>) in
            if isConnected {
                cont.resume()
            } else {
                connectCont = cont
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for:.seconds(6))
                    if let pending = self?.connectCont {
                        self?.connectCont = nil
                        pending.resume(throwing:ModelFailure(description:"WebRTC data channel timed out."))
                    }
                }
            }
        }

        let setup = GeminiLiveWire.setupFrame(
            mode:.openAIRealtime,
            model:config.effectiveModel,
            preferences:config.customPreferences,
            resumeHandle:nil,
            tools:tools,
            voiceEnabled:voiceEnabled
        )
        sendJSON(setup)
    }

    func sendJSON(_ obj:[String:Any]) {
        guard isConnected,
              let data = try? JSONSerialization.data(withJSONObject:obj),
              let str = String(data:data, encoding:.utf8),
              let wv = webView else { return }
        Task { @MainActor in
            _ = try? await wv.callAsyncJavaScript("return window.blueskiSendJSON(str);", arguments:["str": str], in:nil, contentWorld:.page)
        }
    }

    func pushAudioPCM16(base64:String) {
        guard isConnected, let wv = webView else { return }
        wv.evaluateJavaScript("window.blueskiPushPCM16('\(base64)');") { _, _ in }
    }

    func pushScreenFrame(_ image:CGImage) {
        guard isConnected,
              let wv = webView,
              let b64 = WindowReader.jpegData(image, quality:0.60)?.base64EncodedString() else { return }
        Task { @MainActor in
            _ = try? await wv.callAsyncJavaScript("window.blueskiPushFrame(b64);", arguments:["b64": b64], in:nil, contentWorld:.page)
        }
    }

    func disconnect() {
        isConnected = false
        let cont = connectCont
        connectCont = nil
        cont?.resume(throwing:CancellationError())
        webView?.evaluateJavaScript("window.blueskiClose && window.blueskiClose();") { _, _ in }
    }

    func userContentController(_ userContentController:WKUserContentController, didReceive message:WKScriptMessage) {
        guard message.name == "blueskiRTC",
              let body = message.body as? [String:Any],
              let type = body["type"] as? String else { return }
        let payload = body["payload"] as? [String:Any] ?? [:]
        switch type {
        case "page_ready":
            pageReady = true
            let cont = pageReadyCont
            pageReadyCont = nil
            cont?.resume()
        case "dc_open":
            isConnected = true
            let cont = connectCont
            connectCont = nil
            cont?.resume()
        case "dc_msg":
            if let raw = payload["raw"] as? String,
               let data = raw.data(using:.utf8),
               let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any] {
                onDataChannelEvent?(obj)
            }
        case "dc_close":
            if isConnected {
                isConnected = false
                onDisconnect?("WebRTC data channel closed.")
            }
        case "pc_state":
            if let state = payload["state"] as? String, state == "failed", isConnected {
                isConnected = false
                onDisconnect?("WebRTC peer connection failed.")
            }
        default:
            break
        }
    }
}
