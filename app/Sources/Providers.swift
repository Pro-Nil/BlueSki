import AppKit
import Foundation

enum Backend:String,CaseIterable {
    case antigravity = "Antigravity"
    case claudeCode = "Claude Code"
    case codexCLI = "Codex"
    case gemini = "Gemini"
    case openRouter = "OpenRouter"
    case openAI = "OpenAI"
    case local = "Local server"
    case apple = "Apple"

    var isSubscriptionCLI:Bool {
        self == .antigravity || self == .claudeCode || self == .codexCLI
    }
    var needsAPIKey:Bool {
        self == .gemini || self == .openRouter || self == .openAI
    }
    static var subscriptionBackends:[Backend] {[.antigravity,.claudeCode,.codexCLI]}
    static var directBackends:[Backend] {[.gemini,.openRouter,.openAI,.local,.apple]}
}

struct ModelFailure:LocalizedError {
    let description:String
    var errorDescription:String? {description}
}

final class NoRedirect:NSObject,URLSessionTaskDelegate {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void) {completionHandler(nil)}
}

struct SpeechLocaleOption: Identifiable, Hashable {
    let id:String
    let label:String
    static let all:[SpeechLocaleOption] = [
        SpeechLocaleOption(id:"en-IN", label:"English (India · en-IN)"),
        SpeechLocaleOption(id:"en-US", label:"English (US · en-US)"),
        SpeechLocaleOption(id:"en-GB", label:"English (UK · en-GB)"),
        SpeechLocaleOption(id:"en-AU", label:"English (Australia · en-AU)"),
        SpeechLocaleOption(id:"hi-IN", label:"Hindi (hi-IN)"),
        SpeechLocaleOption(id:"es-ES", label:"Spanish (es-ES)"),
        SpeechLocaleOption(id:"fr-FR", label:"French (fr-FR)"),
        SpeechLocaleOption(id:"de-DE", label:"German (de-DE)"),
        SpeechLocaleOption(id:"ja-JP", label:"Japanese (ja-JP)"),
        SpeechLocaleOption(id:"ko-KR", label:"Korean (ko-KR)"),
        SpeechLocaleOption(id:"zh-CN", label:"Chinese (zh-CN)")
    ]
}

enum LegacyPreferences {
    static func importMissing(_ old:[String:Any], into defaults:UserDefaults) {
        let flag = "importedBlueskyPreferences"
        guard !defaults.bool(forKey:flag), !old.isEmpty else {return}
        // Keep the provider and custom instructions together. Never merge an old
        // model, port or prompt into an already configured provider.
        if defaults.object(forKey:"selectedBackend") == nil,
           let name = old["selectedBackend"] as? String, Backend(rawValue:name) != nil {
            for key in ["selectedBackend","selectedModel","selectedPort","customPreferences"] {
                if defaults.object(forKey:key) == nil, let value = old[key] as? String {
                    defaults.set(value,forKey:key)
                }
            }
        }
        for key in ["speechLocale","speechPace"] where defaults.object(forKey:key) == nil {
            if let value = old[key] as? String {defaults.set(value,forKey:key)}
        }
        // Only carry restrictions forward. Do not inherit consent or automation grants.
        for key in ["agentsEnabled","autoRun","windowVision","reflexLearningEnabled","geminiLive","fastTier"]
            where defaults.object(forKey:key) == nil && old[key] as? Bool == false {
            defaults.set(false,forKey:key)
        }
        defaults.set(true,forKey:flag)
    }
}

struct ModelConfig {
    var backend:Backend = .apple
    var model = ""
    var secret = ""
    var port = "11434"
    var fastTier = true
    var geminiLive = true
    var customPreferences = ""
    var speechLocale = "en-US"

    var effectiveModel:String {
        model.isEmpty ? CLILocator.defaultModel(for:backend) : model
    }

    var ready:Bool {
        switch backend {
        case .apple:return LocalBrain.available
        case .antigravity,.claudeCode,.codexCLI:return CLILocator.binary(for:backend) != nil
        case .gemini,.openRouter,.openAI:return !effectiveModel.isEmpty && !secret.isEmpty
        case .local:return !model.isEmpty && (UInt16(port) ?? 0) > 0
        }
    }

    var usesGeminiLive:Bool {
        guard geminiLive, !secret.isEmpty else {return false}
        return backend == .gemini || (backend == .openRouter && effectiveModel.lowercased().contains("gemini"))
    }

    static let customWebRTCEndpointKey = "customWebRTCEndpoint"

    var usesOpenAIRealtime:Bool {
        guard geminiLive, backend == .openAI else {return false}
        let hasCustomRTC = !(UserDefaults.standard.string(forKey:Self.customWebRTCEndpointKey) ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        guard !secret.isEmpty || hasCustomRTC else {return false}
        let low = effectiveModel.lowercased()
        return low.contains("realtime") || low.contains("terra") || hasCustomRTC
    }

    var usesLiveMultimodal:Bool {
        usesGeminiLive || usesOpenAIRealtime
    }

    /// Persist only non-secret preferences. Never persist API keys.
    func savePreference() {
        UserDefaults.standard.set(backend.rawValue, forKey:"selectedBackend")
        UserDefaults.standard.set(model, forKey:"selectedModel")
        UserDefaults.standard.set(port, forKey:"selectedPort")
        UserDefaults.standard.set(fastTier, forKey:"fastTier")
        UserDefaults.standard.set(geminiLive, forKey:"geminiLive")
        UserDefaults.standard.set(customPreferences, forKey:"customPreferences")
        UserDefaults.standard.set(speechLocale, forKey:"speechLocale")
    }

    static func loadSaved() -> ModelConfig {
        let savedFast = UserDefaults.standard.object(forKey:"fastTier") as? Bool ?? true
        let savedLive = UserDefaults.standard.object(forKey:"geminiLive") as? Bool ?? true
        let savedPrefs = UserDefaults.standard.string(forKey:"customPreferences") ?? ""
        let savedLocale = UserDefaults.standard.string(forKey:"speechLocale") ?? "en-US"
        if let raw = UserDefaults.standard.string(forKey:"selectedBackend"),
           let saved = Backend(rawValue:raw) {
            let savedKey = saved.needsAPIKey ? (KeychainStore.load(account:saved.rawValue) ?? "") : ""
            var c = ModelConfig(
                backend:saved,
                model:UserDefaults.standard.string(forKey:"selectedModel") ?? CLILocator.defaultModel(for:saved),
                secret:savedKey,
                port:UserDefaults.standard.string(forKey:"selectedPort") ?? "11434",
                fastTier:savedFast,
                geminiLive:savedLive,
                customPreferences:savedPrefs,
                speechLocale:savedLocale
            )
            if c.ready {return c}
            c.backend = .apple; c.model = ""; c.secret = ""
            return c
        }
        return ModelConfig(fastTier:savedFast, geminiLive:savedLive, customPreferences:savedPrefs, speechLocale:savedLocale)
    }

    static let http = URLSession(configuration:.ephemeral,delegate:NoRedirect(),delegateQueue:nil)

    static func batchSchema(actions:[String]) -> [String:Any] {
        [
            "type":"object",
            "properties":[
                "note":["type":"string"],
                "steps":[
                    "type":"array",
                    "minItems":1,
                    "maxItems":4,
                    "items":[
                        "type":"object",
                        "properties":[
                            "action":["type":"string","enum":actions],
                            "argument":["type":"string"]
                        ],
                        "required":["action","argument"],
                        "additionalProperties":false
                    ]
                ]
            ],
            "required":["note","steps"],
            "additionalProperties":false
        ]
    }

    func request(_ route:String) throws -> URLRequest {
        let base:String
        switch backend {
        case .openAI:
            guard !secret.isEmpty,!secret.contains(where:{$0.isWhitespace}) else {throw ModelFailure(description:"Enter your OpenAI API key.")}
            base = "https://api.openai.com/v1/"
        case .openRouter:
            guard !secret.isEmpty,!secret.contains(where:{$0.isWhitespace}) else {throw ModelFailure(description:"Enter your OpenRouter API key.")}
            base = "https://openrouter.ai/api/v1/"
        case .gemini:
            guard !secret.isEmpty,!secret.contains(where:{$0.isWhitespace}) else {throw ModelFailure(description:"Enter your Gemini API key.")}
            base = "https://generativelanguage.googleapis.com/v1beta/"
        case .local:
            guard let p = UInt16(port),p > 0 else {throw ModelFailure(description:"Use a valid local port.")}
            base = "http://127.0.0.1:\(p)/v1/"
        default:throw AgentError.invalid
        }
        guard let url = URL(string:base+route) else {throw AgentError.invalid}
        var req = URLRequest(url:url,timeoutInterval:45)
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        switch backend {
        case .openAI:
            req.setValue("Bearer "+secret,forHTTPHeaderField:"Authorization")
        case .openRouter:
            req.setValue("Bearer "+secret,forHTTPHeaderField:"Authorization")
            req.setValue("Blueski",forHTTPHeaderField:"X-Title")
        case .gemini:
            req.setValue(secret,forHTTPHeaderField:"x-goog-api-key")
        default:break
        }
        return req
    }

    func send(_ req:URLRequest) async throws -> [String:Any] {
        let (data,reply) = try await Self.http.data(for:req)
        let code = (reply as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let bodyPreview = String(data:data.prefix(240), encoding:.utf8) ?? ""
            let safeDetail = SecretRedactor.redact(bodyPreview, extraSecrets:[secret])
            switch code {
            case 401,403:throw ModelFailure(description:"Check the API key and model access.")
            case 429:throw ModelFailure(description:"Rate or usage limit reached. Check the provider account.")
            default:throw ModelFailure(description:"Model request failed (HTTP \(code)). \(safeDetail.isEmpty ? "Check model, image and JSON support." : safeDetail)")
            }
        }
        guard let obj = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw AgentError.invalid}
        return obj
    }

    func list() async throws -> [String] {
        if backend.isSubscriptionCLI {
            return try await CLILocator.listCLIModels(for:backend)
        }
        if backend == .gemini {
            let result = try await send(request("models"))
            let models = (result["models"] as? [[String:Any]] ?? [])
                .compactMap { m -> String? in
                    guard let name = m["name"] as? String else {return nil}
                    let methods = m["supportedGenerationMethods"] as? [String] ?? []
                    guard methods.contains("generateContent") else {return nil}
                    return name.replacingOccurrences(of:"models/",with:"")
                }
                .sorted()
            return models.isEmpty ? CLILocator.presetModels(for:.gemini) : models
        }
        let result = try await send(request("models"))
        return (result["data"] as? [[String:Any]] ?? []).compactMap{$0["id"] as? String}.sorted()
    }

    struct LoopMessage {
        let role:String
        let text:String
        let image:CGImage?
        init(role:String = "user", text:String, image:CGImage? = nil) {
            self.role = role; self.text = text; self.image = image
        }
    }

    func payload(
        system:String,
        context:String,
        actions:[String],
        image:CGImage?,
        fastLoop:Bool = false,
        promptCacheKey:String? = nil,
        structuredJSON:Bool = true
    ) throws -> URLRequest {
        try conversationPayload(
            system:system,
            messages:[LoopMessage(role:"user", text:context, image:image)],
            actions:actions,
            fastLoop:fastLoop,
            promptCacheKey:promptCacheKey,
            structuredJSON:structuredJSON
        )
    }

    func conversationPayload(
        system:String,
        messages:[LoopMessage],
        actions:[String],
        fastLoop:Bool = true,
        promptCacheKey:String? = nil,
        structuredJSON:Bool = false,
        disableReasoningParam:Bool = false
    ) throws -> URLRequest {
        guard ready, !backend.isSubscriptionCLI, backend != .apple, !messages.isEmpty else {throw AgentError.invalid}
        let schema = Self.batchSchema(actions:actions)

        if backend == .gemini {
            let m = effectiveModel.replacingOccurrences(of:"models/",with:"")
            let allowed = CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
            guard !m.isEmpty, m != ".", m != "..", !m.contains(".."),
                  m.unicodeScalars.allSatisfy({allowed.contains($0)}) else {throw AgentError.invalid}
            var req = try request("models/\(m):generateContent")
            req.httpMethod = "POST"
            var contents:[[String:Any]] = []
            for msg in messages {
                var parts:[[String:Any]] = [["text":msg.text]]
                if let image = msg.image, let bytes = WindowReader.jpegData(image, quality:fastLoop ? 0.82 : 0.80) {
                    parts.append(["inline_data":["mime_type":"image/jpeg","data":bytes.base64EncodedString()]])
                }
                let gemRole = msg.role == "assistant" ? "model" : "user"
                contents.append(["role":gemRole, "parts":parts])
            }
            var genConfig:[String:Any] = ["temperature":0.1]
            if fastLoop && !disableReasoningParam {
                if m.lowercased().contains("gemini-3") {
                    genConfig["thinkingConfig"] = ["thinkingLevel":"minimal"]
                } else {
                    genConfig["thinkingConfig"] = ["thinkingBudget":0]
                }
            }
            if structuredJSON {
                let geminiSchema:[String:Any] = [
                    "type":"OBJECT",
                    "properties":[
                        "note":["type":"STRING"],
                        "steps":[
                            "type":"ARRAY",
                            "items":[
                                "type":"OBJECT",
                                "properties":[
                                    "action":["type":"STRING","enum":actions],
                                    "argument":["type":"STRING"]
                                ],
                                "required":["action","argument"]
                            ]
                        ]
                    ],
                    "required":["note","steps"]
                ]
                genConfig["responseMimeType"] = "application/json"
                genConfig["responseSchema"] = geminiSchema
            }
            let body:[String:Any] = [
                "system_instruction":["parts":[["text":system]]],
                "contents":contents,
                "generationConfig":genConfig
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject:body)
            return req
        }

        let isResponses = backend == .openAI
        var req = try request(isResponses ? "responses" : "chat/completions")
        req.httpMethod = "POST"
        let constraint:[String:Any] = ["name":"desktop_plan","strict":true,"schema":schema]
        var body:[String:Any] = ["model":effectiveModel]
        if isResponses {
            body["store"] = false
            body["instructions"] = system
            var inputItems:[[String:Any]] = []
            for msg in messages {
                let isAssistant = msg.role == "assistant"
                var content:[[String:Any]] = [["type":isAssistant ? "output_text" : "input_text","text":msg.text]]
                if !isAssistant, let image = msg.image {
                    guard let bytes = WindowReader.jpegData(image, quality:fastLoop ? 0.82 : 0.80) else {throw AgentError.invalid}
                    let url = "data:image/jpeg;base64,"+bytes.base64EncodedString()
                    content.append(["type":"input_image","image_url":url])
                }
                inputItems.append(["role":isAssistant ? "assistant" : "user","content":content])
            }
            body["input"] = inputItems
            if let cacheKey = promptCacheKey, !cacheKey.isEmpty {
                body["prompt_cache_key"] = cacheKey
            }
            if fastLoop && !disableReasoningParam {
                body["reasoning"] = ["effort":"none"]
            }
            if structuredJSON {
                body["text"] = ["format":constraint.merging(["type":"json_schema"]){a,_ in a}]
            }
        } else {
            var chatMsgs:[[String:Any]] = [["role":"system","content":system]]
            for msg in messages {
                let isAssistant = msg.role == "assistant"
                if isAssistant {
                    chatMsgs.append(["role":"assistant","content":msg.text])
                } else {
                    var content:[[String:Any]] = [["type":"text","text":msg.text]]
                    if let image = msg.image {
                        guard let bytes = WindowReader.jpegData(image, quality:fastLoop ? 0.82 : 0.80) else {throw AgentError.invalid}
                        let url = "data:image/jpeg;base64,"+bytes.base64EncodedString()
                        content.append(["type":"image_url","image_url":["url":url]])
                    }
                    chatMsgs.append(["role":"user","content":content])
                }
            }
            body["messages"] = chatMsgs
            if fastLoop && backend == .openRouter && !disableReasoningParam {
                body["reasoning"] = ["effort":"none","exclude":true]
            }
            if structuredJSON {
                body["response_format"] = ["type":"json_schema","json_schema":constraint]
            }
        }
        req.httpBody = try JSONSerialization.data(withJSONObject:body)
        return req
    }

    func extractText(from raw:[String:Any]) -> String? {
        switch backend {
        case .openAI:
            for item in raw["output"] as? [[String:Any]] ?? [] where item["type"] as? String == "message" {
                for part in item["content"] as? [[String:Any]] ?? [] where part["type"] as? String == "output_text" {
                    if let t = part["text"] as? String {return t}
                }
            }
            return nil
        case .gemini:
            let cand = (raw["candidates"] as? [[String:Any]])?.first
            let parts = (cand?["content"] as? [String:Any])?["parts"] as? [[String:Any]]
            return parts?.compactMap{$0["text"] as? String}.joined()
        default:
            let item = (raw["choices"] as? [[String:Any]])?.first
            return (item?["message"] as? [String:Any])?["content"] as? String
        }
    }

    static func extractJSONObject(from rawText:String) -> [String:Any]? {
        var cleaned = rawText.trimmingCharacters(in:.whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.components(separatedBy:.newlines)
            if lines.count >= 3 {
                cleaned = lines.dropFirst().dropLast().joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
            }
        }
        if let data = cleaned.data(using:.utf8),
           let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any] {
            return obj
        }
        if let start = cleaned.firstIndex(of:"{"), let end = cleaned.lastIndex(of:"}"), start < end {
            let slice = String(cleaned[start...end])
            if let data = slice.data(using:.utf8),
               let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any] {
                return obj
            }
        }
        return nil
    }

    static func parseBatch(text:String, actions:[String]) throws -> PlanBatch {
        guard let obj = extractJSONObject(from:text) else {throw AgentError.invalid}
        // 1. Multi-step batch format: {"note": "...", "steps": [{"action": "...", "argument": "..."}]}
        if let rawSteps = obj["steps"] as? [[String:Any]], !rawSteps.isEmpty {
            let note = (obj["note"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            var parsed:[Decision] = []
            for item in rawSteps.prefix(4) {
                guard let action = item["action"] as? String, actions.contains(action),
                      let arg = (item["argument"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines),
                      !arg.isEmpty, arg.count <= 4000 else {throw AgentError.invalid}
                parsed.append(Decision(action:action, argument:arg))
            }
            guard !parsed.isEmpty else {throw AgentError.invalid}
            return PlanBatch(steps:parsed, note:String(note.prefix(120)))
        }
        // 2. Single-action format: {"action": "...", "argument": "..."}
        if let action = obj["action"] as? String, actions.contains(action),
           let arg = (obj["argument"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines),
           !arg.isEmpty, arg.count <= 4000 {
            return PlanBatch(steps:[Decision(action:action, argument:arg)], note:"")
        }
        throw AgentError.invalid
    }

    func parseBatch(_ raw:[String:Any], actions:[String]) throws -> PlanBatch {
        guard let text = extractText(from:raw) else {throw AgentError.invalid}
        return try Self.parseBatch(text:text, actions:actions)
    }

    func parse(_ raw:[String:Any], actions:[String]) throws -> Decision {
        let batch = try parseBatch(raw, actions:actions)
        return batch.steps[0]
    }
}
