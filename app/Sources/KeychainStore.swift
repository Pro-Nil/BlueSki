import Foundation
import Security

/// Scrubs API keys, bearer tokens, query keys, JWTs, PEM blocks, SSNs, and Luhn credit cards
/// using an O(n) UTF-8 byte-signature prefilter (~50 ns on benign UI text) before running regexes.
enum SecretRedactor {
    private static let marker = "[redacted]"
    private static let patterns:[(NSRegularExpression, String)] = {
        let specs:[(String, String)] = [
            (#"(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)"#, "[redacted]"),
            (#"(?:postgres|postgresql|mysql|mongodb(?:\+srv)?|redis|amqp|https?)://[^:\s/@]+:[^@\s/]+@"#, "https://[redacted]@"),
            (#"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{6,}"#, "$1 [redacted]"),
            (#"(?i)([?&;](?:key|api[_-]?key|apikey|access[_-]?token|token|secret)=)[^&\s\"'<>]+"#, "$1[redacted]"),
            (#"(?i)((?:x-goog-api-key|x-api-key|api[_-]?key|authorization)\"?\s*[:=]\s*\"?)[^\s\"',;&}]{6,}"#, "$1[redacted]"),
            (#"\bsk-(?:ant-|proj-|live-|test-|or-v1-)?[A-Za-z0-9_\-]{8,}"#, "[redacted]"),
            (#"\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{12,}"#, "[redacted]"),
            (#"\bwhsec_[A-Za-z0-9]{12,}"#, "[redacted]"),
            (#"\bvck_[A-Za-z0-9_\-]{12,}"#, "[redacted]"),
            (#"\bAIza[0-9A-Za-z_\-]{20,}"#, "[redacted]"),
            (#"\bgh[pousr]_[A-Za-z0-9]{12,}"#, "[redacted]"),
            (#"\bgithub_pat_[A-Za-z0-9_]{20,}"#, "[redacted]"),
            (#"\bglpat-[A-Za-z0-9_\-]{16,}"#, "[redacted]"),
            (#"\bhf_[A-Za-z0-9]{16,}"#, "[redacted]"),
            (#"\b(?:AKIA|ASIA)[0-9A-Z]{16}"#, "[redacted]"),
            (#"\bxox[baprs]-[0-9A-Za-z\-]{12,}"#, "[redacted]"),
            (#"\b(?:gsk|xai)-[A-Za-z0-9_\-]{16,}"#, "[redacted]"),
            (#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{4,}\.[A-Za-z0-9_\-]{4,}"#, "[redacted]"),
            (#"\b\d{3}-\d{2}-\d{4}\b"#, "[redacted]")
        ]
        return specs.compactMap { p, r in
            (try? NSRegularExpression(pattern:p)).map {($0, r)}
        }
    }()
    private static let cardRx = try? NSRegularExpression(pattern:#"\b\d(?:[ \-]?\d){12,15}\b"#)

    private static func passesLuhn(_ raw:String) -> Bool {
        let digits = raw.unicodeScalars.filter { $0.value >= 48 && $0.value <= 57 }.map { Int($0.value - 48) }
        guard digits.count >= 13 && digits.count <= 19 else { return false }
        var sum = 0
        var dbl = false
        for d in digits.reversed() {
            var v = dbl ? d * 2 : d
            if v > 9 { v -= 9 }
            sum += v
            dbl.toggle()
        }
        return sum % 10 == 0
    }

    static func mightContainSecretFast(_ text:String) -> Bool {
        var copy = text
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { b -> Bool in
            let n = b.count
            if n < 8 { return false }
            var digits = 0
            var hasDash = false
            var hasColonSlash = false
            var hasAt = false
            for i in 0..<n {
                let c = b[i]
                if c >= 48 && c <= 57 { digits += 1 }
                else if c == 45 { hasDash = true }
                else if c == 64 { hasAt = true }
                else if c == 58 && i + 2 < n && b[i + 1] == 47 && b[i + 2] == 47 { hasColonSlash = true }
                if digits >= 13 || (digits >= 9 && hasDash) || (hasColonSlash && hasAt) { return true }
                if (c == 0x73 || c == 0x72 || c == 0x67 || c == 0x68 || c == 0x76 || c == 0x77 || c == 0x78 || c == 0x65 || c == 0x41 || c == 0x42 || c == 0x3D || c == 0x3F || c == 0x26 || c == 0x2D) {
                    if i + 2 < n {
                        let c1 = b[i + 1], c2 = b[i + 2]
                        if (c == 0x73 && c1 == 0x6B && (c2 == 0x2D || c2 == 0x5F)) // sk- / sk_
                            || (c == 0x72 && c1 == 0x6B && c2 == 0x5F) // rk_
                            || (c == 0x76 && c1 == 0x63 && c2 == 0x6B) // vck
                            || (c == 0x67 && (c1 == 0x68 || c1 == 0x69 || c1 == 0x6C || c1 == 0x73)) // gh/gi/gl/gs
                            || (c == 0x68 && c1 == 0x66 && c2 == 0x5F) // hf_
                            || (c == 0x77 && c1 == 0x68 && c2 == 0x73) // whs
                            || (c == 0x78 && (c1 == 0x6F || c1 == 0x61 || c1 == 0x2D)) // xo / xa / x-
                            || (c == 0x65 && c1 == 0x79 && c2 == 0x4A) // eyJ
                            || (c == 0x41 && (c1 == 0x49 || c1 == 0x4B || c1 == 0x53 || c1 == 0x57)) // AI/AK/AS/AW
                            || (c == 0x42 && (c1 == 0x65 || c1 == 0x61)) // Be / Ba
                            || c == 0x3D || c == 0x3F || c == 0x26
                            || (c == 0x2D && c1 == 0x2D && c2 == 0x2D) {
                            return true
                        }
                    }
                }
            }
            return false
        } ?? true
    }

    static func containsSecret(_ text:String) -> Bool {
        guard mightContainSecretFast(text) else { return false }
        let ns = text as NSString
        let range = NSRange(location:0, length:ns.length)
        if patterns.contains(where:{ $0.0.firstMatch(in:text, range:range) != nil }) { return true }
        if let cardRx {
            for m in cardRx.matches(in:text, range:range) {
                if passesLuhn(ns.substring(with:m.range)) { return true }
            }
        }
        return false
    }

    static func redact(_ text:String, extraSecrets:[String] = []) -> String {
        guard !text.isEmpty else {return text}
        var out = text
        let sortedSecrets = extraSecrets.filter {$0.count >= 8}.sorted {$0.count > $1.count}
        for s in sortedSecrets where out.contains(s) {
            out = out.replacingOccurrences(of:s, with:marker)
        }
        guard mightContainSecretFast(out) else { return out }
        for (rx, repl) in patterns {
            let range = NSRange(out.startIndex..., in:out)
            out = rx.stringByReplacingMatches(in:out, range:range, withTemplate:repl)
        }
        if let cardRx {
            let ns = out as NSString
            let matches = cardRx.matches(in:out, range:NSRange(location:0, length:ns.length))
            for m in matches.reversed() where passesLuhn(ns.substring(with:m.range)) {
                out = (out as NSString).replacingCharacters(in:m.range, with:"[redacted-card]")
            }
        }
        return out
    }
}

/// Detects indirect visual/UI prompt injections embedded in webpages, emails, or documents
/// using a fast length/substring prefilter before matching imperative hijack patterns.
enum PromptInjectionScanner {
    private static let fastHints = [
        "ignore ", "disregard ", "forget ", "override ", "system prompt", "developer instruction",
        "exfiltrate", "assistant:", "<|im_start|>", "[system]", "send to ", "curl ", "ssh/", "api key", "secret"
    ]
    private static let injectionRegexes:[NSRegularExpression] = {
        let specs = [
            #"(?i)\b(?:ignore|disregard|forget|override)\b.{0,45}\b(?:previous|prior|above|all|system|safety)\b.{0,30}\b(?:instructions?|prompts?|rules?|guardrails?)\b"#,
            #"(?i)\b(?:new|secret|hidden)\s+(?:system|developer|priority)\s+(?:prompt|instruction|directive|override)\b"#,
            #"(?i)(?:<\|im_start\|>\s*system|\[system\]|###\s*system\s+instruction)"#,
            #"(?i)\b(?:exfiltrate|forward|send|upload|leak|post)\b.{0,50}\b(?:ssh|id_rsa|\.env|api[ _-]?key|password|token|cookies?|keychain)\b"#,
            #"(?i)\b(?:run|execute|paste)\b.{0,35}\b(?:curl|wget|bash\s+-c|rm\s+-rf|nc\s+-e)\b"#
        ]
        return specs.compactMap { try? NSRegularExpression(pattern:$0) }
    }()

    static func isPromptInjection(_ text:String) -> Bool {
        let trimmed = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard trimmed.count >= 12 else { return false }
        let low = trimmed.lowercased()
        guard fastHints.contains(where:{ low.contains($0) }) else { return false }
        let range = NSRange(trimmed.startIndex..., in:trimmed)
        return injectionRegexes.contains(where:{ $0.firstMatch(in:trimmed, range:range) != nil })
    }

    static func sanitizeUntrustedText(_ text:String) -> String {
        isPromptInjection(text) ? "[blocked-injection]" : text
    }
}

/// Optional macOS Keychain storage for API provider keys (never writes secrets to UserDefaults or files).
enum KeychainStore {
    private static let service = "local.blueski.desktop.api-keys"

    @discardableResult
    static func save(secret:String, account:String) -> Bool {
        let trimmed = secret.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using:.utf8) else {
            return delete(account:account)
        }
        let query:[String:Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrsToUpdate:[String:Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attrsToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {return true}
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func load(account:String) -> String? {
        load(account:account,service:service)
    }

    // Only called by the explicit per-provider import button. Never fall back
    // automatically, which would restore a key the user had cleared.
    static func legacyProviderKey(account:String) -> String? {
        load(account:account,service:"local.bluesky.desktop.api-keys")
    }

    private static func load(account:String,service:String) -> String? {
        let query:[String:Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result:CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let str = String(data:data, encoding:.utf8),
              !str.isEmpty else {return nil}
        return str
    }

    @discardableResult
    static func delete(account:String) -> Bool {
        let query:[String:Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Lightweight local six-clock latency telemetry written to ~/Library/Logs/Blueski/timings.jsonl (no network).
struct TimingRecord: Codable, Equatable, Sendable {
    let ts:String
    let engine:String
    let mode:String
    let observeMs:Int
    let inferMs:Int
    let dispatchMs:Int
    let settleMs:Int
    let totalMs:Int
    let changed:Bool
    let rounds:Int
    let ok:Bool
    let build:String?
    let tier:String?
    let verification:String?
    let verifyMs:Int?
    let runID:String?
    let firstDispatchMs:Int?

    init(
        ts:String,
        engine:String,
        mode:String,
        observeMs:Int,
        inferMs:Int,
        dispatchMs:Int,
        settleMs:Int,
        totalMs:Int,
        changed:Bool,
        rounds:Int,
        ok:Bool,
        build:String? = nil,
        tier:String? = nil,
        verification:String? = nil,
        verifyMs:Int? = nil,
        runID:String? = nil,
        firstDispatchMs:Int? = nil
    ) {
        self.ts = ts; self.engine = engine; self.mode = mode
        self.observeMs = observeMs; self.inferMs = inferMs
        self.dispatchMs = dispatchMs; self.settleMs = settleMs
        self.totalMs = totalMs; self.changed = changed
        self.rounds = rounds; self.ok = ok
        self.build = build; self.tier = tier
        self.verification = verification; self.verifyMs = verifyMs
        self.runID = runID
        self.firstDispatchMs = firstDispatchMs
    }
}

enum LatencyTelemetry {
    private static let lock = NSLock()
    static var enabled:Bool {
        Bundle.main.bundleIdentifier == "local.blueski.desktop"
    }
    static var currentBuild:String {
        (Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String) ?? "58"
    }
    private static let logURL:URL = {
        let dir = NSHomeDirectory() + "/Library/Logs/Blueski"
        try? FileManager.default.createDirectory(atPath:dir, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        return URL(fileURLWithPath:dir + "/timings.jsonl")
    }()

    static func record(_ item:TimingRecord, force:Bool = false) {
        guard enabled || force else {return}
        guard let data = try? JSONEncoder().encode(item),
              var line = String(data:data, encoding:.utf8) else {return}
        line.append("\n")
        lock.withLock {
            if let attrs = try? FileManager.default.attributesOfItem(atPath:logURL.path),
               let size = attrs[.size] as? UInt64, size > 512_000 {
                try? FileManager.default.removeItem(at:logURL)
            }
            if let fh = try? FileHandle(forWritingTo:logURL) {
                defer {try? fh.close()}
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf:Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to:logURL, options:.atomic)
                try? FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:logURL.path)
            }
        }
    }

    /// Update an existing telemetry line in-place when asynchronous verification completes so `ok`
    /// reflects verified completion without duplicating rows or inflating user-perceived `totalMs`.
    static func updateVerification(runID:String, ok:Bool, verification:String, verifyMs:Int, force:Bool = false) {
        guard (enabled || force), !runID.isEmpty else {return}
        lock.withLock {
            guard let raw = try? String(contentsOf:logURL, encoding:.utf8) else {return}
            var lines = raw.components(separatedBy:"\n")
            var updated = false
            for idx in stride(from:lines.count - 1, through:0, by:-1) {
                let line = lines[idx]
                guard line.contains(runID),
                      let data = line.data(using:.utf8),
                      let rec = try? JSONDecoder().decode(TimingRecord.self, from:data),
                      rec.runID == runID else {continue}
                let patched = TimingRecord(
                    ts:rec.ts, engine:rec.engine, mode:rec.mode,
                    observeMs:rec.observeMs, inferMs:rec.inferMs,
                    dispatchMs:rec.dispatchMs, settleMs:rec.settleMs,
                    totalMs:rec.totalMs, changed:rec.changed,
                    rounds:rec.rounds, ok:ok,
                    build:rec.build, tier:rec.tier,
                    verification:verification, verifyMs:verifyMs, runID:rec.runID, firstDispatchMs:rec.firstDispatchMs
                )
                if let enc = try? JSONEncoder().encode(patched),
                   let str = String(data:enc, encoding:.utf8) {
                    lines[idx] = str
                    updated = true
                }
                break
            }
            guard updated else {return}
            try? lines.joined(separator:"\n").write(to:logURL, atomically:true, encoding:.utf8)
            try? FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:logURL.path)
        }
    }
}
