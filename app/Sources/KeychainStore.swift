import Foundation
import Security

/// Scrubs API keys, bearer tokens, query keys, and JWTs from error strings and logs before display.
enum SecretRedactor {
    private static let marker = "[redacted]"
    private static let patterns:[(NSRegularExpression, String)] = {
        let specs:[(String, String)] = [
            (#"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{6,}"#, "$1 [redacted]"),
            (#"(?i)([?&;](?:key|api[_-]?key|apikey|access[_-]?token|token|secret)=)[^&\s\"'<>]+"#, "$1[redacted]"),
            (#"(?i)((?:x-goog-api-key|x-api-key|api[_-]?key|authorization)\"?\s*[:=]\s*\"?)[^\s\"',;&}]{6,}"#, "$1[redacted]"),
            (#"\bsk-[A-Za-z0-9_\-]{8,}"#, "[redacted]"),
            (#"\bvck_[A-Za-z0-9_\-]{12,}"#, "[redacted]"),
            (#"\bAIza[0-9A-Za-z_\-]{20,}"#, "[redacted]"),
            (#"\bghp_[A-Za-z0-9]{12,}"#, "[redacted]"),
            (#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{4,}\.[A-Za-z0-9_\-]{4,}"#, "[redacted]")
        ]
        return specs.compactMap { p, r in
            (try? NSRegularExpression(pattern:p)).map {($0, r)}
        }
    }()

    static func redact(_ text:String, extraSecrets:[String] = []) -> String {
        guard !text.isEmpty else {return text}
        var out = text
        let sortedSecrets = extraSecrets.filter {$0.count >= 8}.sorted {$0.count > $1.count}
        for s in sortedSecrets where out.contains(s) {
            out = out.replacingOccurrences(of:s, with:marker)
        }
        for (rx, repl) in patterns {
            let range = NSRange(out.startIndex..., in:out)
            out = rx.stringByReplacingMatches(in:out, range:range, withTemplate:repl)
        }
        return out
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
