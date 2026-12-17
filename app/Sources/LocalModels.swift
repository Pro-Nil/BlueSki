import CoreGraphics
import Foundation

/// First-class local vision/LLM server presets (Ollama, LM Studio, vLLM) on IPv4 loopback.
enum LocalServerPreset: String, CaseIterable, Identifiable {
    case ollama = "Ollama"
    case lmStudio = "LM Studio"
    case vllm = "vLLM"

    var id: String { rawValue }

    var defaultPort: String {
        switch self {
        case .ollama: return "11434"
        case .lmStudio: return "1234"
        case .vllm: return "8000"
        }
    }

    var recommendedModel: String {
        switch self {
        case .ollama: return "qwen3-vl:2b-instruct"
        case .lmStudio: return "qwen3-vl-4b-instruct"
        case .vllm: return "Qwen/Qwen2.5-VL-7B-Instruct"
        }
    }
}

struct LocalServerProbe: Identifiable, Equatable {
    let preset: LocalServerPreset
    let port: String
    let reachable: Bool
    let models: [String]
    var id: String { "\(preset.rawValue):\(port)" }
}

enum LocalModelDiscovery {
    private static let fastSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.2
        cfg.timeoutIntervalForResource = 2.0
        return URLSession(configuration: cfg, delegate: LoopbackNoRedirect(), delegateQueue: nil)
    }()

    /// Probe Ollama (11434), LM Studio (1234), and vLLM (8000) concurrently on 127.0.0.1.
    static func probeAll() async -> [LocalServerProbe] {
        await withTaskGroup(of: LocalServerProbe.self) { group in
            for preset in LocalServerPreset.allCases {
                group.addTask {
                    await probe(preset: preset, port: preset.defaultPort)
                }
            }
            var out: [LocalServerProbe] = []
            for await item in group { out.append(item) }
            return LocalServerPreset.allCases.compactMap { p in out.first(where: { $0.preset == p }) }
        }
    }

    static func probe(preset: LocalServerPreset, port: String) async -> LocalServerProbe {
        guard let p = UInt16(port), p > 0 else {
            return LocalServerProbe(preset: preset, port: port, reachable: false, models: [])
        }
        // Try OpenAI-compatible /v1/models first; for Ollama also check /api/tags.
        if let models = await fetchOpenAIModels(port: p), !models.isEmpty {
            return LocalServerProbe(preset: preset, port: port, reachable: true, models: prioritizeVisionModels(models))
        }
        if preset == .ollama, let tags = await fetchOllamaTags(port: p) {
            return LocalServerProbe(preset: preset, port: port, reachable: true, models: prioritizeVisionModels(tags))
        }
        return LocalServerProbe(preset: preset, port: port, reachable: false, models: [])
    }

    static func prioritizeVisionModels(_ models: [String]) -> [String] {
        let visionHints = ["vl", "vision", "minicpm", "llava", "gemma3", "gemma-3", "qwen3-vl", "qwen4", "pixtral", "moondream"]
        return models.sorted { a, b in
            let al = a.lowercased(), bl = b.lowercased()
            let av = visionHints.contains(where: al.contains)
            let bv = visionHints.contains(where: bl.contains)
            if av != bv { return av }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
    }

    private static func fetchOpenAIModels(port: UInt16) async -> [String]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return nil }
        do {
            let (data, resp) = try await fastSession.data(from: url)
            guard let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = obj["data"] as? [[String: Any]] else { return nil }
            return items.compactMap { $0["id"] as? String }
        } catch {
            return nil
        }
    }

    private static func fetchOllamaTags(port: UInt16) async -> [String]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/tags") else { return nil }
        do {
            let (data, resp) = try await fastSession.data(from: url)
            guard let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = obj["models"] as? [[String: Any]] else { return nil }
            return items.compactMap { $0["name"] as? String }
        } catch {
            return nil
        }
    }
}

private final class LoopbackNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Optional Vision Pointer Lane (Dexter-compatible HTTP/WS server OR local Ollama/LM Studio vision model)
/// that resolves a natural target description like `"Click the Apply button"` into exact normalized `0..1000` coordinates.
enum PointerLaneClient {
    static let urlDefaultsKey = "pointerLaneURL"
    static let modelDefaultsKey = "pointerLaneModel"
    static let keychainAccount = "BlueskiPointerLane"

    static var configuredURLString: String {
        get {
            let saved = (UserDefaults.standard.string(forKey: urlDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !saved.isEmpty { return saved }
            return (ProcessInfo.processInfo.environment["BLUESKI_POINTER_URL"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: urlDefaultsKey)
        }
    }

    static var configuredModel: String {
        get {
            (UserDefaults.standard.string(forKey: modelDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: modelDefaultsKey)
        }
    }

    static var isConfigured: Bool {
        validateEndpoint(configuredURLString) != nil
    }

    /// Strict endpoint validation: allows loopback `http://`/`ws://` (`127.0.0.1`, `localhost`, `[::1]`) or TLS `https://`/`wss://`.
    /// Rejects cleartext remote URLs, embedded credentials, query strings, and fragments unless `BLUESKI_POINTER_ALLOW_CLEARTEXT=1`.
    static func validateEndpoint(_ raw: String, allowCleartext: Bool = ProcessInfo.processInfo.environment["BLUESKI_POINTER_ALLOW_CLEARTEXT"] == "1") -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(), !host.isEmpty else { return nil }
        guard comps.user == nil, comps.password == nil, comps.query == nil, comps.fragment == nil else { return nil }
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        switch scheme {
        case "https", "wss":
            return comps.url
        case "http", "ws":
            return (isLoopback || allowCleartext) ? comps.url : nil
        default:
            return nil
        }
    }

    /// Parse a normalized `0..1000` coordinate from either Dexter-style `{x, y}` JSON or vision text `{"x":420,"y":610}`.
    static func parsePoint(from obj: [String: Any], imageWidth: Int = 1000, imageHeight: Int = 1000) -> NormalizedPoint? {
        func extractInt(_ val: Any?) -> Double? {
            if let d = val as? Double { return d }
            if let i = val as? Int { return Double(i) }
            if let s = val as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return d }
            return nil
        }
        let xVal = extractInt(obj["x"]) ?? (obj["point"] as? [Any]).flatMap { $0.count >= 2 ? extractInt($0[0]) : nil }
        let yVal = extractInt(obj["y"]) ?? (obj["point"] as? [Any]).flatMap { $0.count >= 2 ? extractInt($0[1]) : nil }
        guard let rawX = xVal, let rawY = yVal, rawX.isFinite, rawY.isFinite,
              rawX >= 0, rawY >= 0 else { return nil }
        let isNormalized = (obj["normalized"] as? Bool) ?? (rawX <= 1000 && rawY <= 1000 && (rawX > 1 || rawY > 1))
        let nx: Int
        let ny: Int
        if rawX >= 0 && rawX <= 1 && rawY >= 0 && rawY <= 1 {
            nx = Int((rawX * 1000.0).rounded())
            ny = Int((rawY * 1000.0).rounded())
        } else if isNormalized {
            guard rawX <= 1000, rawY <= 1000 else {return nil}
            nx = Int(rawX.rounded())
            ny = Int(rawY.rounded())
        } else {
            guard rawX <= Double(imageWidth), rawY <= Double(imageHeight) else {return nil}
            nx = Int((rawX / Double(max(1, imageWidth)) * 1000.0).rounded())
            ny = Int((rawY / Double(max(1, imageHeight)) * 1000.0).rounded())
        }
        return NormalizedPoint(x: min(1000, max(0, nx)), y: min(1000, max(0, ny)))
    }

    static func originKey(for endpoint: URL) -> String {
        let scheme = endpoint.scheme?.lowercased() ?? "https"
        let host = endpoint.host?.lowercased() ?? ""
        let port = endpoint.port.map { ":\($0)" } ?? ""
        return "\(keychainAccount):\(scheme)://\(host)\(port)"
    }

    private static func bearerToken(for endpoint: URL) -> String {
        let scheme = endpoint.scheme?.lowercased() ?? ""
        let host = endpoint.host?.lowercased() ?? ""
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        if (scheme == "http" || scheme == "ws") && !isLoopback {
            // Never transmit Bearer tokens over cleartext non-loopback connections.
            return ""
        }
        return KeychainStore.load(account: originKey(for:endpoint))
            ?? environmentToken(for:endpoint,environment:ProcessInfo.processInfo.environment)
    }

    static func environmentToken(for endpoint:URL,environment:[String:String]) -> String {
        guard let raw = environment["BLUESKI_POINTER_URL"],
              let original = validateEndpoint(raw,allowCleartext:false),
              originKey(for:original) == originKey(for:endpoint) else {return ""}
        return environment["BLUESKI_POINTER_KEY"] ?? ""
    }

    static func locate(instruction: String, image: CGImage) async throws -> NormalizedPoint {
        guard let endpoint = validateEndpoint(configuredURLString) else {
            throw ModelFailure(description: "Pointer lane URL is not configured or rejected (use 127.0.0.1 or https/wss).")
        }
        guard let jpeg = WindowReader.jpegData(image, quality: 0.80) else {
            throw AgentError.invalid
        }
        let b64 = jpeg.base64EncodedString()
        let token = bearerToken(for: endpoint)

        // Path 1: WebSocket pointer lane (Dexter-compatible ws:// or wss://)
        if endpoint.scheme?.lowercased() == "ws" || endpoint.scheme?.lowercased() == "wss" {
            var req = URLRequest(url: endpoint, timeoutInterval: 10)
            if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let ws = ModelConfig.http.webSocketTask(with: req)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }
            let payload: [String: Any] = [
                "instruction": instruction,
                "image_base64": b64,
                "width": image.width,
                "height": image.height
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            try await ws.send(.string(String(data: data, encoding: .utf8) ?? "{}"))
            let msg: URLSessionWebSocketTask.Message = try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
                group.addTask { try await ws.receive() }
                group.addTask {
                    try await Task.sleep(nanoseconds: 12_000_000_000)
                    ws.cancel(with: .goingAway, reason: nil)
                    throw ModelFailure(description: "Pointer lane WebSocket timed out.")
                }
                guard let first = try await group.next() else { throw AgentError.badTarget }
                group.cancelAll()
                return first
            }
            let text: String
            switch msg {
            case .string(let s): text = s
            case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
            @unknown default: text = ""
            }
            if let obj = ModelConfig.extractJSONObject(from: text),
               let pt = parsePoint(from: obj, imageWidth: image.width, imageHeight: image.height) {
                return pt
            }
            throw AgentError.badTarget
        }

        // Path 2: OpenAI-compatible local vision server (/v1/chat/completions) e.g. Ollama qwen3-vl:2b-instruct
        if endpoint.path.contains("/v1") || !configuredModel.isEmpty {
            let base = endpoint.absoluteString.hasSuffix("/chat/completions")
                ? endpoint
                : URL(string: endpoint.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + (endpoint.path.contains("/v1") ? "/chat/completions" : "/v1/chat/completions")) ?? endpoint
            var req = URLRequest(url: base, timeoutInterval: 12)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let modelID = configuredModel.isEmpty ? "qwen3-vl:2b-instruct" : configuredModel
            let body: [String: Any] = [
                "model": modelID,
                "temperature": 0.0,
                "messages": [
                    ["role": "system", "content": "Return ONLY a JSON object {\"x\":int,\"y\":int} in 0..1000 normalized coordinates pointing to the center of the requested UI element."],
                    ["role": "user", "content": [
                        ["type": "text", "text": instruction],
                        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]]
                    ]]
                ]
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await ModelConfig.http.data(for: req)
            guard let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choice = (raw["choices"] as? [[String: Any]])?.first,
                  let content = (choice["message"] as? [String: Any])?["content"] as? String,
                  let obj = ModelConfig.extractJSONObject(from: content),
                  let pt = parsePoint(from: obj, imageWidth: image.width, imageHeight: image.height) else {
                throw AgentError.badTarget
            }
            return pt
        }

        // Path 3: Direct HTTP Dexter-style /point endpoint
        var req = URLRequest(url: endpoint, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = [
            "instruction": instruction,
            "image_base64": b64,
            "width": image.width,
            "height": image.height
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await ModelConfig.http.data(for: req)
        guard let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pt = parsePoint(from: obj, imageWidth: image.width, imageHeight: image.height) else {
            throw AgentError.badTarget
        }
        return pt
    }
}
