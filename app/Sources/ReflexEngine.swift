import Foundation

/// A single replayable navigation/UI action distilled from a fully verified execution.
struct ReflexStep: Codable, Equatable {
    let kind:String   // open, visit, clickLabel, clickXY, doubleClickXY, rightClickXY, key, scroll
    let value:String
}

struct LearnedReflex: Codable, Equatable, Identifiable {
    let id:String
    let app:String
    let host:String
    let intent:String
    let canonical:[String]
    let steps:[ReflexStep]
    var hits:Int
    var createdAt:TimeInterval
    var lastUsed:TimeInterval

    init(id:String = UUID().uuidString, app:String, host:String, intent:String, canonical:[String], steps:[ReflexStep], hits:Int = 1, createdAt:TimeInterval = Date().timeIntervalSince1970, lastUsed:TimeInterval = Date().timeIntervalSince1970) {
        self.id = id; self.app = app; self.host = host; self.intent = intent
        self.canonical = canonical; self.steps = steps; self.hits = hits
        self.createdAt = createdAt; self.lastUsed = lastUsed
    }

    private enum CodingKeys: String, CodingKey {
        case id, app, host, intent, canonical, tokens, steps, hits, createdAt, lastUsed
    }

    init(from decoder:Decoder) throws {
        let c = try decoder.container(keyedBy:CodingKeys.self)
        app = try c.decode(String.self, forKey:.app)
        host = try c.decode(String.self, forKey:.host)
        intent = try c.decode(String.self, forKey:.intent)
        steps = try c.decode([ReflexStep].self, forKey:.steps)
        hits = try c.decodeIfPresent(Int.self, forKey:.hits) ?? 1
        lastUsed = try c.decodeIfPresent(TimeInterval.self, forKey:.lastUsed) ?? Date().timeIntervalSince1970
        createdAt = try c.decodeIfPresent(TimeInterval.self, forKey:.createdAt) ?? lastUsed
        id = try c.decodeIfPresent(String.self, forKey:.id) ?? UUID().uuidString
        if let canon = try c.decodeIfPresent([String].self, forKey:.canonical) {
            canonical = canon
        } else {
            canonical = ReflexEngine.canonicalTokens(intent)
        }
    }

    func encode(to encoder:Encoder) throws {
        var c = encoder.container(keyedBy:CodingKeys.self)
        try c.encode(id, forKey:.id)
        try c.encode(app, forKey:.app)
        try c.encode(host, forKey:.host)
        try c.encode(intent, forKey:.intent)
        try c.encode(canonical, forKey:.canonical)
        try c.encode(steps, forKey:.steps)
        try c.encode(hits, forKey:.hits)
        try c.encode(createdAt, forKey:.createdAt)
        try c.encode(lastUsed, forKey:.lastUsed)
    }
}

/// System-1 Reflex Cache (v1.7 hardened):
/// - Compiles ONLY fully verified, non-typing, non-sensitive UI navigation workflows.
/// - Matches by strict canonical token equality (stripping ONLY polite fillers) so differing
///   names, numbers, or destinations ("Alice" vs "Bob") can NEVER collide.
/// - Enforces automatic 14-day TTL expiration, sensitive-text filtering, ID-exact self-healing
///   eviction, Private Session / learning opt-out, and user memory inspection/clearing.
final class ReflexEngine: @unchecked Sendable {
    static let shared = ReflexEngine()

    private let lock = NSLock()
    private let fileURL:URL
    private let ttlSeconds:TimeInterval
    private var entries:[LearnedReflex] = []
    private var _enabledOverride:Bool? = nil
    private var lastHitPersistAt:TimeInterval = 0

    /// Only true polite/article fillers are stripped. Every noun, verb, preposition, name,
    /// number, and target entity is preserved verbatim so cross-entity collisions are impossible.
    private static let politeFillers:Set<String> = [
        "please","can","could","would","you","me","hey","blueski","just","the","a","an","my","now","really"
    ]

    private static let allowedStepKinds:Set<String> = [
        "open","visit","clickLabel","clickXY","doubleClickXY","rightClickXY","key","scroll"
    ]

    private static let emailRegex = try! NSRegularExpression(pattern:#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
    private static let tokenRegex = try! NSRegularExpression(pattern:#"\b(?:sk-[A-Za-z0-9_-]{8,}|AIza[0-9A-Za-z_-]{12,}|ghp_[A-Za-z0-9]{12,}|xox[baprs]-[A-Za-z0-9-]{8,}|eyJ[A-Za-z0-9_-]{12,})"#)
    // Match `\p{N}{5,}` to preserve Foundation `String.range(of: #"\d{5,}"#, options: .regularExpression)` behavior
    // across Unicode decimal digits (e.g. Arabic-Indic, Devanagari, fullwidth) as well as Roman/superscript numerals.
    private static let digitsRegex = try! NSRegularExpression(pattern:#"\p{N}{5,}"#)
    private static let secretWords = [
        "password","passcode","otp","pin code","cvv","ssn","social security",
        "credit card","debit card","api key","secret key","bearer ","private key",
        "bank account","routing number"
    ]

    init(storagePath:String? = nil, ttlSeconds:TimeInterval = 14 * 24 * 3600) {
        self.ttlSeconds = ttlSeconds
        if let storagePath {
            fileURL = URL(fileURLWithPath:storagePath)
            _enabledOverride = true
        } else {
            let dir = NSHomeDirectory() + "/Library/Application Support/Blueski"
            try? FileManager.default.createDirectory(atPath:dir, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
            fileURL = URL(fileURLWithPath:dir + "/reflexes.json")
        }
        load()
    }

    var isEnabled:Bool {
        get {
            if let ov = lock.withLock({_enabledOverride}) {return ov}
            if UserDefaults.standard.object(forKey:"reflexLearningEnabled") == nil {return true}
            return UserDefaults.standard.bool(forKey:"reflexLearningEnabled")
        }
        set {
            if lock.withLock({_enabledOverride != nil}) {
                lock.withLock {_enabledOverride = newValue}
            } else {
                UserDefaults.standard.set(newValue, forKey:"reflexLearningEnabled")
            }
        }
    }

    static func normalize(_ raw:String) -> String {
        raw.lowercased()
            .trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator:{$0.isWhitespace})
            .joined(separator:" ")
    }

    /// Strict canonical representation preserving all content words, names, numbers, and targets.
    static func canonicalTokens(_ raw:String) -> [String] {
        let norm = normalize(raw)
        let parts = norm.split(separator:" ").map {
            String($0).trimmingCharacters(in:.punctuationCharacters)
        }.filter {!$0.isEmpty}
        let kept = parts.filter {!politeFillers.contains($0)}
        return kept.isEmpty ? parts : kept
    }

    /// Rejects personal/credential/secret patterns so sensitive text is never persisted to disk.
    /// Pre-checks avoid compiling or invoking regexes on ordinary commands (hot path for `ReflexEngine.match`).
    static func containsSensitiveText(_ raw:String) -> Bool {
        let low = raw.lowercased()
        if secretWords.contains(where:{low.contains($0)}) {return true}
        let hasAt = raw.utf8.contains(64)
        // Include non-ASCII bytes so Unicode digits/numerals never bypass the pre-check.
        let hasDigitCandidate = raw.utf8.contains(where:{($0 >= 48 && $0 <= 57) || $0 >= 0x80})
        let hasTokenLead = raw.contains("sk-") || raw.contains("AIza") || raw.contains("ghp_") || raw.contains("xox") || raw.contains("eyJ")
        guard hasAt || hasDigitCandidate || hasTokenLead else {return false}
        let range = NSRange(raw.startIndex..<raw.endIndex, in:raw)
        if hasAt && emailRegex.firstMatch(in:raw, range:range) != nil {return true}
        if hasTokenLead && tokenRegex.firstMatch(in:raw, range:range) != nil {return true}
        if hasDigitCandidate && digitsRegex.firstMatch(in:raw, range:range) != nil {return true}
        return false
    }

    private func pruneLocked(now:TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let before = entries.count
        entries.removeAll { entry in
            (now - entry.lastUsed) > ttlSeconds
                || entry.steps.contains(where:{!Self.allowedStepKinds.contains($0.kind)})
                || Self.containsSensitiveText(entry.intent)
        }
        return entries.count != before
    }

    private func load() {
        guard let data = try? Data(contentsOf:fileURL),
              let decoded = try? JSONDecoder().decode([LearnedReflex].self, from:data) else {return}
        lock.withLock {
            entries = decoded
            if pruneLocked() {persistLocked()}
        }
    }

    private func persistLocked() {
        if entries.isEmpty {
            try? FileManager.default.removeItem(at:fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else {return}
        try? data.write(to:fileURL, options:.atomic)
        try? FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:fileURL.path)
    }

    /// Match an intent against learned reflexes for the current app + website host (<0.2 ms).
    /// Requires exact normalized or exact canonical content-token equality — zero fuzzy entity collisions.
    func match(intent rawIntent:String, app:String, host:String, now:TimeInterval = Date().timeIntervalSince1970, recordHit:Bool = true) -> LearnedReflex? {
        guard isEnabled else {return nil}
        let norm = Self.normalize(rawIntent)
        guard norm.count >= 3, !Self.containsSensitiveText(rawIntent) else {return nil}
        let queryCanonical = Self.canonicalTokens(rawIntent)
        guard !queryCanonical.isEmpty else {return nil}
        let appLow = app.lowercased()
        let hostLow = host.lowercased()

        return lock.withLock {
            let pruned = recordHit ? pruneLocked(now:now) : false
            var foundIdx:Int? = nil
            for i in entries.indices {
                let e = entries[i]
                if now - e.lastUsed > ttlSeconds {continue}
                guard e.app == appLow, e.host == hostLow else {continue}
                if e.intent == norm || e.canonical == queryCanonical {
                    foundIdx = i
                    break
                }
            }
            guard let idx = foundIdx else {
                if pruned {persistLocked()}
                return nil
            }
            if recordHit {
                entries[idx].hits += 1
                entries[idx].lastUsed = now
                let hit = entries[idx]
                if pruned || (now - lastHitPersistAt) >= 2.0 {
                    lastHitPersistAt = now
                    persistLocked()
                }
                return hit
            }
            return entries[idx]
        }
    }

    /// Compile a FULLY VERIFIED, safe navigation sequence into a local reflex.
    /// Never caches typed text, generative writing, sensitive text, or risky buttons/shortcuts/URLs.
    func learn(intent rawIntent:String, app:String, host:String, steps:[ReflexStep], verified:Bool = true, now:TimeInterval = Date().timeIntervalSince1970) {
        guard isEnabled, verified else {return}
        let norm = Self.normalize(rawIntent)
        guard norm.count >= 3, !steps.isEmpty, steps.count <= 4 else {return}
        guard !Self.containsSensitiveText(rawIntent), !Command.isGenerativeWrite(rawIntent) else {return}
        let canon = Self.canonicalTokens(rawIntent)
        guard !canon.isEmpty else {return}

        // Strict step allowlist & safety filter: NEVER persist typed payloads or risky steps.
        for s in steps {
            guard Self.allowedStepKinds.contains(s.kind) else {return}
            if Self.containsSensitiveText(s.value) {return}
            if s.kind == "clickLabel" && SafetyGuard.isRiskyLabel(s.value) {return}
            if s.kind == "visit", let u = URL(string:s.value), SafetyGuard.isRiskyURL(u) {return}
            if s.kind == "key" {
                guard let sc = Shortcut.parse(s.value), !SafetyGuard.isRiskyShortcut(sc) else {return}
            }
        }

        let appLow = app.lowercased()
        let hostLow = host.lowercased()
        let entry = LearnedReflex(
            app:appLow,
            host:hostLow,
            intent:norm,
            canonical:canon,
            steps:steps,
            hits:1,
            createdAt:now,
            lastUsed:now
        )
        lock.withLock {
            _ = pruneLocked(now:now)
            if let idx = entries.firstIndex(where:{$0.app == appLow && $0.host == hostLow && ($0.intent == norm || $0.canonical == canon)}) {
                entries[idx] = entry
            } else {
                entries.append(entry)
                if entries.count > 200 {
                    entries.sort{$0.lastUsed > $1.lastUsed}
                    entries = Array(entries.prefix(200))
                }
            }
            persistLocked()
        }
    }

    /// Exact ID-based eviction (guarantees self-healing always removes the matched entry).
    func forget(id:String) {
        lock.withLock {
            entries.removeAll{$0.id == id}
            persistLocked()
        }
    }

    /// Evict by intent (matches both exact normalized intent AND canonical-equivalent intent).
    func forget(intent rawIntent:String, app:String, host:String) {
        let norm = Self.normalize(rawIntent)
        let canon = Self.canonicalTokens(rawIntent)
        let appLow = app.lowercased()
        let hostLow = host.lowercased()
        lock.withLock {
            entries.removeAll {
                $0.app == appLow && $0.host == hostLow && ($0.intent == norm || $0.canonical == canon)
            }
            persistLocked()
        }
    }

    func list(now:TimeInterval = Date().timeIntervalSince1970) -> [LearnedReflex] {
        lock.withLock {
            if pruneLocked(now:now) {persistLocked()}
            return entries.sorted {$0.lastUsed > $1.lastUsed}
        }
    }

    func count() -> Int {
        list().count
    }

    func clearAll() {
        lock.withLock {
            entries.removeAll()
            persistLocked()
        }
    }

    static func commands(from reflex:LearnedReflex) -> [Command]? {
        var result:[Command] = []
        for s in reflex.steps {
            switch s.kind {
            case "open": result.append(.open(s.value))
            case "visit":
                guard let url = Visit.validateHTTPS(s.value) else {return nil}
                result.append(.visit(Visit(browser:nil, url:url)))
            case "clickLabel": result.append(.press(s.value))
            case "clickXY":
                guard let pt = NormalizedPoint.parse(s.value) else {return nil}
                result.append(.clickXY(pt))
            case "doubleClickXY":
                guard let pt = NormalizedPoint.parse(s.value) else {return nil}
                result.append(.doubleClickXY(pt))
            case "rightClickXY":
                guard let pt = NormalizedPoint.parse(s.value) else {return nil}
                result.append(.rightClickXY(pt))
            case "key":
                guard let k = Shortcut.parse(s.value), !SafetyGuard.isRiskyShortcut(k) else {return nil}
                result.append(.key(k))
            case "scroll":
                result.append(.scroll(s.value == "up" ? -1 : 1))
            default: return nil
            }
        }
        return result.isEmpty ? nil : result
    }
}
