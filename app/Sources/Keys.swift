import Foundation
import CoreGraphics

struct Shortcut: Equatable {
    let key:String
    let code: UInt16
    let modifiers: [String]
    var name:String {(modifiers+[key]).joined(separator:"+")}
    private init(key:String, code:UInt16, modifiers:[String]) {
        self.key = key
        self.code = code
        self.modifiers = modifiers
    }
    static let codes:[String:UInt16] = [
        "a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,
        "e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"=":24,"9":25,"7":26,"-":27,"8":28,"0":29,"]":30,
        "o":31,"u":32,"[":33,"i":34,"p":35,"enter":36,"l":37,"j":38,"'":39,"k":40,";":41,
        "\\":42,",":43,"/":44,"n":45,"m":46,".":47,"tab":48,"space":49,"\u{60}":50,"backspace":51,"escape":53,
        "f1":122,"f2":120,"f3":99,"f4":118,"f5":96,"f6":97,"f7":98,"f8":100,"f9":101,"f10":109,
        "f11":103,"f12":111,"f13":105,"f14":107,"f15":113,"f16":106,"f17":64,"f18":79,"f19":80,"f20":90,
        "home":115,"pageup":116,"delete":117,"end":119,
        "pagedown":121,"left":123,"right":124,"down":125,"up":126
    ]
    static let arrowNames = ["up","down","left","right"]
    var isPlainArrow:Bool {modifiers.isEmpty && Self.arrowNames.contains(key)}
    static let plannerHint = "For a directional move use one matching arrow key. Reserve scroll for scrolling a page or pane. One chord with optional cmd, ctrl, alt, shift modifiers and one key (letter, digit, punctuation, F1–F20, arrow, tab, enter, space, escape, backspace, delete, home, end, pageup or pagedown). Join with +, e.g. cmd+f or alt+shift+right. Use type for text. Unfamiliar shortcuts require approval. Never retry a blocked shortcut."
    private static let modifierOrder = ["cmd","ctrl","alt","shift"]
    private static let aliases = [
        "primary":"cmd","command":"cmd","meta":"cmd","control":"ctrl","option":"alt","opt":"alt",
        "return":"enter","esc":"escape","spacebar":"space","del":"delete",
        "↑":"up","↓":"down","←":"left","→":"right","↩":"enter","⇥":"tab","⎋":"escape",
        "arrowup":"up","arrowdown":"down","arrowleft":"left","arrowright":"right",
        "uparrow":"up","downarrow":"down","leftarrow":"left","rightarrow":"right",
        "comma":",","period":".","slash":"/","backslash":"\\","semicolon":";","quote":"'","backtick":"\u{60}",
        "minus":"-","equal":"=","equals":"=","leftbracket":"[","rightbracket":"]"
    ]
    static func parse(_ raw:String) -> Shortcut? {
        guard raw.utf8.count <= 120, raw.rangeOfCharacter(from:.controlCharacters) == nil else {return nil}
        var input = raw.lowercased().trimmingCharacters(in:.whitespaces)
        for (old,new) in [("⌘","cmd "),("⌃","ctrl "),("⌥","alt "),("⇧","shift "),
                          ("page down","pagedown"),("page up","pageup"),(" plus ","+")] {
            input = input.replacingOccurrences(of:old,with:new)
        }
        // Keep empty components so that even a spaced "cmd + + a" fails closed.
        var parts:[String] = []
        for group in input.components(separatedBy:"+") {
            let words = group.split(separator:" ")
            guard !words.isEmpty else {return nil}
            parts += words.map {aliases[String($0)] ?? String($0)}
        }
        if parts.count >= 2 {
            let a = parts[parts.count-2], b = parts[parts.count-1]
            if a == "arrow", ["left","right","up","down"].contains(b) { parts.remove(at:parts.count-2) }
            if b == "arrow", ["left","right","up","down"].contains(a) { parts.removeLast() }
        }
        guard let key = parts.popLast(), let code = codes[key] else {return nil}
        // Canonical order also applies to permission checks and learned commands.
        let modifiers = modifierOrder.filter {parts.contains($0)}
        guard modifiers.count == parts.count else {return nil}
        return Shortcut(key:key,code:code,modifiers:modifiers)
    }
}

/// Window-relative coordinates in 0...1000 (origin at top-left of the active window).
struct NormalizedPoint: Equatable {
    let x:Int
    let y:Int
    init?(x:Int, y:Int) {
        guard (0...1000).contains(x), (0...1000).contains(y) else {return nil}
        self.x = x; self.y = y
    }
    var formatted:String {"\(x),\(y)"}
    func screenPoint(in bounds:CGRect) -> CGPoint {
        let insetX = bounds.width > 4 ? min(max(CGFloat(x)/1000.0, 0.002), 0.998) : CGFloat(x)/1000.0
        let insetY = bounds.height > 4 ? min(max(CGFloat(y)/1000.0, 0.002), 0.998) : CGFloat(y)/1000.0
        return CGPoint(x:bounds.minX + bounds.width * insetX, y:bounds.minY + bounds.height * insetY)
    }
    static func parse(_ raw:String) -> NormalizedPoint? {
        let cleaned = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            .replacingOccurrences(of:"(",with:"")
            .replacingOccurrences(of:")",with:"")
            .replacingOccurrences(of:"[",with:"")
            .replacingOccurrences(of:"]",with:"")
            .replacingOccurrences(of:"x:",with:"",options:.caseInsensitive)
            .replacingOccurrences(of:"y:",with:"",options:.caseInsensitive)
            .replacingOccurrences(of:"x=",with:"",options:.caseInsensitive)
            .replacingOccurrences(of:"y=",with:"",options:.caseInsensitive)
        let parts = cleaned.split(whereSeparator:{$0 == "," || $0.isWhitespace})
        guard parts.count == 2,
              let fx = Double(parts[0]), let fy = Double(parts[1]),
              (0...1000).contains(fx), (0...1000).contains(fy) else {return nil}
        return NormalizedPoint(x:Int(fx.rounded()), y:Int(fy.rounded()))
    }

    func applying(_ rel:RelativeMove) -> NormalizedPoint {
        NormalizedPoint(
            x:min(1000, max(0, x + rel.dx)),
            y:min(1000, max(0, y + rel.dy))
        )!
    }
}

/// Signed relative pointer delta in 0..1000 window coordinates (e.g. `+120,-40`).
struct RelativeMove: Equatable, Sendable {
    let dx:Int
    let dy:Int

    static func parse(_ raw:String) -> RelativeMove? {
        let cleaned = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            .replacingOccurrences(of:"(",with:"")
            .replacingOccurrences(of:")",with:"")
        let parts = cleaned.split(whereSeparator:{$0 == "," || $0.isWhitespace}).map(String.init)
        guard parts.count == 2 else {return nil}
        let hasSign = parts.contains { $0.hasPrefix("+") || $0.hasPrefix("-") }
        guard hasSign, let dx = Int(parts[0]), let dy = Int(parts[1]),
              (-1000...1000).contains(dx), (-1000...1000).contains(dy) else {return nil}
        return RelativeMove(dx:dx, dy:dy)
    }
}

/// Normalized 0..1000 top-left region for high-detail `inspect` crops.
struct InspectRegion: Equatable, Sendable {
    let x:Int
    let y:Int
    let w:Int
    let h:Int

    init?(x:Int, y:Int, w:Int, h:Int) {
        guard (0...999).contains(x), (0...999).contains(y),
              w >= 20, h >= 20, x + w <= 1000, y + h <= 1000 else {return nil}
        self.x = x; self.y = y; self.w = w; self.h = h
    }

    static func parse(_ raw:String) -> InspectRegion? {
        let cleaned = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            .replacingOccurrences(of:"(",with:"")
            .replacingOccurrences(of:")",with:"")
        let parts = cleaned.split(whereSeparator:{$0 == "," || $0.isWhitespace}).map(String.init)
        guard parts.count == 4,
              let x = Int(parts[0]), let y = Int(parts[1]),
              let w = Int(parts[2]), let h = Int(parts[3]) else {return nil}
        return InspectRegion(x:x, y:y, w:w, h:h)
    }
}

/// Local speech-onset input hold gate (inspired by AnyDive pilot hesitation):
/// pauses desktop mouse/keyboard dispatches briefly when microphone voice activity starts
/// so user interruptions land cleanly before queued actions fire.
final class SpeechHesitationGate: @unchecked Sendable {
    static let shared = SpeechHesitationGate()
    private let lock = NSLock()
    private var holdUntilUptime:TimeInterval = 0
    private var onsetHook:(@Sendable () -> Void)?

    func registerOnsetHook(_ hook:(@Sendable () -> Void)?) {
        lock.withLock { onsetHook = hook }
    }

    func noteSpeechOnset(holdMs:Int = 140, now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let clamped = TimeInterval(max(40, min(600, holdMs))) / 1000.0
        let hook:(@Sendable () -> Void)? = lock.withLock {
            holdUntilUptime = max(holdUntilUptime, now + clamped)
            return onsetHook
        }
        hook?()
    }

    func isHesitating(now:TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock { now < holdUntilUptime }
    }

    func clear() {
        lock.withLock { holdUntilUptime = 0 }
    }

    func awaitIfHesitating() async throws {
        while isHesitating() {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds:12_000_000)
        }
    }
}

enum MouseButtonKind: String, Equatable {
    case left, right
    var cgButton:CGMouseButton {self == .right ? .right : .left}
}

enum ExecutionMode: String, CaseIterable, Equatable {
    case drive = "Drive"
    case background = "Background"
    case guide = "Guide"
    case dryRun = "Dry-run"

    var allowsChanges:Bool { self == .drive || self == .background }

    func allowsFileOperation(_ op:String) -> Bool {
        allowsChanges || ["list","latest","find","read_text"].contains(op)
    }

    var icon:String {
        switch self {
        case .drive: return "cursorarrow.click.2"
        case .background: return "square.stack.3d.down.right"
        case .guide: return "hand.point.up.left"
        case .dryRun: return "eye"
        }
    }

    var next:ExecutionMode {
        let all = Self.allCases
        let idx = all.firstIndex(of:self) ?? 0
        return all[(idx + 1) % all.count]
    }
}

enum ActionDecision: Equatable {
    case allow
    case confirm(String)
    case deny(String)
}

enum SafetyGuard {
    static let unleashKey = "unleashMode"

    static func isUnleashed(defaults:UserDefaults = .standard) -> Bool {
        defaults.bool(forKey:unleashKey)
    }

    private static let riskyTerms = [
        "buy now","place order","submit order","checkout","check out","pay now","submit payment",
        "complete purchase","confirm purchase","confirm payment","authorize payment","confirm order",
        "send money","transfer funds","approve transfer","wire transfer","wire money",
        "delete account","close account","permanently delete","delete permanently","remove permanently",
        "delete forever","erase all","factory reset","format disk","uninstall","remove account",
        "deactivate account","empty trash","cancel subscription","reset all","sign out","log out"
    ]
    private static let riskyURLTokens = [
        "/checkout","/pay/","/payment","/billing/confirm","/order/confirm",
        "/delete-account","/delete_account","/close-account","/transfer/confirm","/wire-transfer"
    ]
    // Parsing a chord only establishes its syntax. Unknown app bindings require review.
    static func shortcutDecision(_ chord:Shortcut, unleashed:Bool = isUnleashed()) -> ActionDecision {
        if unleashed {return .allow}
        let mods = chord.modifiers
        let cmd = mods.contains("cmd")
        let key = chord.key
        if cmd && (key == "q" || (key == "escape" && mods.contains("alt"))) {
            return .deny("Blueski blocks shortcuts that quit apps, force quit or change the login session.")
        }
        if (key == "enter" && !mods.isEmpty) || (cmd && key == "d" && mods.contains("shift")) {
            return .confirm("This shortcut may send a message")
        }
        if (cmd && key == "w") || key == "delete" || (key == "backspace" && !mods.isEmpty) {
            return .confirm("This shortcut may close a window or delete content")
        }
        if ["left","right","up","down","home","end","pageup","pagedown"].contains(key),
           !mods.contains("ctrl"), !(cmd && mods.contains("alt")) {return .allow}
        if key == "tab", mods.allSatisfy({$0 == "ctrl" || $0 == "shift"}) {return .allow}
        if mods.isEmpty && ["enter","escape","backspace","space"].contains(key) {return .allow}
        if mods == ["cmd"] && ["n","t","l","f","a","c","v","r","z","=","-","0","m","h"].contains(key) {return .allow}
        if mods == ["cmd","shift"] && ["t","n","p","z","]","["].contains(key) {return .allow}
        return .confirm("Check what this shortcut does in the target app")
    }
    private static let dangerousShellRegex:NSRegularExpression? = try? NSRegularExpression(
        pattern:#"(?i)(?:rm\s+-[a-z]*r[a-z]*f|rm\s+-[a-z]*f[a-z]*r|\bsudo\b|\bmkfs\b|\bdd\s+if=|:\(\)\s*\{|curl[^|]*\|\s*(?:ba|z)?sh|wget[^|]*\|\s*(?:ba|z)?sh|\bdiskutil\s+erase|\bcsrutil\s+disable)"#
    )

    static func isRiskyLabel(_ label:String, unleashed:Bool = isUnleashed()) -> Bool {
        if unleashed {return false}
        let q = label.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard !q.isEmpty else {return false}
        if riskyTerms.contains(where:{q.contains($0)}) {return true}
        let exact = ["pay","purchase","buy","checkout","erase","permanently delete","sign out","log out"]
        return exact.contains(q)
    }

    static func isRiskyURL(_ url:URL, unleashed:Bool = isUnleashed()) -> Bool {
        if unleashed {return false}
        let pathAndQuery = (url.path + "?" + (url.query ?? "")).lowercased()
        return riskyURLTokens.contains(where:{pathAndQuery.contains($0)})
    }

    static func isRiskyShortcut(_ shortcut:Shortcut, unleashed:Bool = isUnleashed()) -> Bool {
        if unleashed {return false}
        return shortcutDecision(shortcut, unleashed:false) != .allow
    }

    /// Undo shell obfuscation (e.g. `s\udo`, `${IFS}`, `$IFS`) before evaluating deny rules.
    static func normalizeForDeny(_ text:String) -> String {
        var out = text.replacingOccurrences(of:"${IFS}", with:" ")
            .replacingOccurrences(of:"$IFS", with:" ")
        if let rx = try? NSRegularExpression(pattern:#"\\(?=[A-Za-z0-9])"#) {
            let range = NSRange(out.startIndex..., in:out)
            out = rx.stringByReplacingMatches(in:out, range:range, withTemplate:"")
        }
        return out
    }

    static func isDangerousShellText(_ text:String) -> Bool {
        let normalized = normalizeForDeny(text)
        guard let rx = dangerousShellRegex else {return false}
        let range = NSRange(normalized.startIndex..., in:normalized)
        return rx.firstMatch(in:normalized, range:range) != nil
    }

    /// Detects typed text that tabs/escapes out of a field and then presses Space or Return (focus-escape injection).
    static func leavesFieldThenActivates(_ text:String) -> Bool {
        var sawControl = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x19 || v == 0x1B {
                sawControl = true
            } else if sawControl && (v == 0x20 || v == 0x0A || v == 0x0D) {
                return true
            }
        }
        return false
    }

    /// Centralized safeguard policy evaluated across every interaction path (AX press, coordinate click,
    /// pointer click, keyboard shortcut, typed text, and browser navigation).
    static func evaluate(
        label:String? = nil,
        nearbyTexts:[String] = [],
        url:URL? = nil,
        shortcut:Shortcut? = nil,
        typedText:String? = nil,
        isSecureField:Bool = false,
        unleashed:Bool = isUnleashed()
    ) -> ActionDecision {
        if unleashed {return .allow}
        if isSecureField {
            return .deny("Blueski won’t interact with a password or secure field.")
        }
        if let typedText {
            if isDangerousShellText(typedText) {
                return .deny("Blocked potentially destructive shell command.")
            }
            if leavesFieldThenActivates(typedText) {
                return .confirm("Typed text moves focus out of the field and activates a button")
            }
        }
        if let shortcut {
            let decision = shortcutDecision(shortcut, unleashed:false)
            if decision != .allow {return decision}
        }
        if let url, isRiskyURL(url, unleashed:false) {
            return .confirm("Sensitive URL (\(url.host ?? url.absoluteString))")
        }
        if let label, isRiskyLabel(label, unleashed:false) {
            return .confirm("Sensitive action · “\(label)”")
        }
        if let riskyNear = nearbyTexts.first(where:{isRiskyLabel($0, unleashed:false)}) {
            return .confirm("Sensitive target at pointer · “\(riskyNear)”")
        }
        return .allow
    }
}

enum WindowTileLayout: String, Equatable, Sendable {
    case leftHalf
    case rightHalf
    case maximize
}

enum LiveScrollDirection: String, Equatable, Sendable {
    case up, down
}

enum LiveScrollMagnitude: Equatable, Sendable {
    case small, normal, large, extreme

    var totalPixels:Int {
        switch self {
        case .small: return 160
        case .normal: return 360
        case .large: return 760
        case .extreme: return 3200
        }
    }

    var steps:Int {
        switch self {
        case .small: return 5
        case .normal: return 6
        case .large: return 8
        case .extreme: return 12
        }
    }
}

struct LiveScrollStep: Equatable, Sendable {
    let direction:LiveScrollDirection
    let magnitude:LiveScrollMagnitude
}

struct LiveScrollParseResult: Equatable, Sendable {
    let steps:[LiveScrollStep]
    let isPureScroll:Bool
}

/// Real-time mid-speech scroll parser + 10s Scroll-Flow cue matcher (inspired by Benson):
/// fires smooth scroll pulses at 0 ms partial speech without waiting for silence timers or any LLM.
enum LiveScrollParser {
    static func looksLikeThirdPersonOrHypothetical(_ raw:String) -> Bool {
        let low = " " + raw.lowercased().trimmingCharacters(in:.whitespacesAndNewlines) + " "
        let markers = [
            " if i ", " if you ", " when you ", " when someone ", " whenever ",
            " he said ", " she said ", " they said ", " for example ", " imagine ",
            " used to ", " told me to ", " i didn't say ", " do not say ", " don't say ",
            " don't scroll ", " do not scroll ", " never scroll ", " stop scrolling ",
            " before scrolling ", " without scrolling "
        ]
        return markers.contains(where:{low.contains($0)})
    }

    static func parse(
        from rawCommand:String,
        lastDirection:LiveScrollDirection? = nil,
        inScrollFlow:Bool = false
    ) -> LiveScrollParseResult? {
        let trimmed = rawCommand.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty, !looksLikeThirdPersonOrHypothetical(trimmed) else { return nil }
        let punct = CharacterSet.punctuationCharacters.union(.symbols)
        let words = trimmed.lowercased()
            .split(whereSeparator:{$0.isWhitespace})
            .map { $0.trimmingCharacters(in:punct) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }

        func match(_ phrase:[String], at idx:Int) -> Int? {
            guard idx + phrase.count <= words.count else { return nil }
            for offset in 0..<phrase.count where words[idx + offset] != phrase[offset] { return nil }
            return idx + phrase.count
        }

        func consumeModifier(at idx:Int) -> (mag:LiveScrollMagnitude, nextIdx:Int)? {
            for (phrase, mag) in [
                (["all","the","way"], LiveScrollMagnitude.extreme),
                (["quite","a","lot"], .large), (["a","whole","lot"], .large),
                (["quite","a","bit"], .large), (["a","little","bit"], .small),
                (["a","tiny","bit"], .small), (["a","little"], .small),
                (["little","bit"], .small), (["a","bit"], .small),
                (["a","lot"], .large), (["a","bunch"], .large),
                (["so","much"], .large), (["really","far"], .large)
            ] {
                if let n = match(phrase, at:idx) { return (mag, n) }
            }
            if match(["way","more"], at:idx) != nil { return (.large, idx + 1) }
            guard idx < words.count else { return nil }
            switch words[idx] {
            case "slightly","little","bit","tiny": return (.small, idx + 1)
            case "way","far","fast","much","lot","tons": return (.large, idx + 1)
            default: return nil
            }
        }

        var i = 0
        while i < words.count {
            if let n = match(["can","you"], at:i) ?? match(["could","you"], at:i) ?? match(["would","you"], at:i) {
                i = n; continue
            }
            if ["please","hey","okay","ok","just"].contains(words[i]) { i += 1; continue }
            break
        }

        var steps:[LiveScrollStep] = []
        var currentDir:LiveScrollDirection? = inScrollFlow ? lastDirection : nil
        var hasNonScrollRemainder = false

        while i < words.count {
            if !steps.isEmpty && ["and","then","please","now","just"].contains(words[i]) { i += 1; continue }

            if let n = match(["page","down"], at:i) {
                currentDir = .down; steps.append(.init(direction:.down, magnitude:.large)); i = n; continue
            }
            if let n = match(["page","up"], at:i) {
                currentDir = .up; steps.append(.init(direction:.up, magnitude:.large)); i = n; continue
            }

            let keepEnd = match(["keep","scrolling"], at:i)
            if keepEnd != nil || words[i] == "scroll" || words[i] == "scrolling" {
                let verbEnd = keepEnd ?? (i + 1)
                if let n = match(["to","the","top"], at:verbEnd) ?? match(["to","top"], at:verbEnd) {
                    currentDir = .up; steps.append(.init(direction:.up, magnitude:.extreme)); i = n; continue
                }
                if let n = match(["to","the","bottom"], at:verbEnd) ?? match(["to","bottom"], at:verbEnd) {
                    currentDir = .down; steps.append(.init(direction:.down, magnitude:.extreme)); i = n; continue
                }
                let preMod = consumeModifier(at:verbEnd)
                let dirPos = preMod?.nextIdx ?? verbEnd
                let parsedDir:(LiveScrollDirection, Int)? =
                    (match(["back","down"], at:dirPos) ?? match(["down"], at:dirPos)).map { (.down, $0) }
                    ?? (match(["back","up"], at:dirPos) ?? match(["up"], at:dirPos)).map { (.up, $0) }
                if let (d, nextIdx) = parsedDir {
                    currentDir = d
                    if let mod = preMod {
                        steps.append(.init(direction:d, magnitude:mod.mag)); i = nextIdx; continue
                    }
                    if let postMod = consumeModifier(at:nextIdx) {
                        let followedByMore = postMod.nextIdx < words.count && ["more","again","further"].contains(words[postMod.nextIdx])
                        if followedByMore {
                            steps.append(.init(direction:d, magnitude:.normal)); i = nextIdx; continue
                        }
                        steps.append(.init(direction:d, magnitude:postMod.mag))
                        i = postMod.nextIdx; continue
                    }
                    steps.append(.init(direction:d, magnitude:.normal)); i = nextIdx; continue
                }
                if keepEnd != nil, let d = currentDir ?? (inScrollFlow ? .down : nil) {
                    currentDir = d; steps.append(.init(direction:d, magnitude:.normal)); i = verbEnd; continue
                }
                hasNonScrollRemainder = true; break
            }

            guard (inScrollFlow || !steps.isEmpty), let activeDir = currentDir else {
                hasNonScrollRemainder = true; break
            }
            if let n = match(["keep","going"], at:i) ?? match(["continue"], at:i) {
                steps.append(.init(direction:activeDir, magnitude:.normal)); i = n; continue
            }
            if let mod = consumeModifier(at:i) {
                if mod.nextIdx < words.count {
                    let nw = words[mod.nextIdx]
                    if ["more","again","further"].contains(nw) {
                        steps.append(.init(direction:activeDir, magnitude:mod.mag)); i = mod.nextIdx + 1; continue
                    }
                    if nw == "down" {
                        currentDir = .down; steps.append(.init(direction:.down, magnitude:mod.mag)); i = mod.nextIdx + 1; continue
                    }
                    if nw == "up" {
                        currentDir = .up; steps.append(.init(direction:.up, magnitude:mod.mag)); i = mod.nextIdx + 1; continue
                    }
                }
                if !steps.isEmpty {
                    steps.append(.init(direction:activeDir, magnitude:mod.mag)); i = mod.nextIdx; continue
                }
                hasNonScrollRemainder = true; break
            }
            if ["more","again","further"].contains(words[i]) {
                steps.append(.init(direction:activeDir, magnitude:.normal)); i += 1; continue
            }
            if let n = match(["back","up"], at:i) ?? match(["up"], at:i) {
                currentDir = .up; steps.append(.init(direction:.up, magnitude:.normal)); i = n; continue
            }
            if let n = match(["back","down"], at:i) ?? match(["down"], at:i) {
                currentDir = .down; steps.append(.init(direction:.down, magnitude:.normal)); i = n; continue
            }
            hasNonScrollRemainder = true; break
        }
        guard !steps.isEmpty else { return nil }
        return LiveScrollParseResult(steps:steps, isPureScroll:!hasNonScrollRemainder)
    }
}

/// Multi-step rewind recorder (inspired by Benson ActionJournal): tracks reversible actions per task
/// so `"rewind that"` / `"undo what you just did"` undoes typing, opened URLs, and app focus cleanly.
enum ReversibleEntry: Equatable, Sendable {
    case switchedFromApp(bundleID:String, appName:String)
    case openedURL(url:String)
    case typedText(charCount:Int, bundleID:String?)
}

final class ActionJournal: @unchecked Sendable {
    static let shared = ActionJournal()
    private let lock = NSLock()
    private var currentCommand:String?
    private var currentEntries:[ReversibleEntry] = []
    private(set) var lastCompletedEntries:[ReversibleEntry] = []

    func beginTask(command:String, priorBundleID:String?, priorAppName:String?) {
        lock.withLock {
            currentCommand = command
            currentEntries = []
            if let bid = priorBundleID, !bid.isEmpty {
                currentEntries.append(.switchedFromApp(bundleID:bid, appName:priorAppName ?? ""))
            }
        }
    }

    func record(_ entry:ReversibleEntry) {
        lock.withLock {
            guard currentCommand != nil else { return }
            if case .switchedFromApp = entry,
               currentEntries.contains(where:{ if case .switchedFromApp = $0 {return true}; return false }) {
                return
            }
            currentEntries.append(entry)
        }
    }

    @discardableResult
    func finishTask() -> String? {
        lock.withLock {
            defer { currentCommand = nil; currentEntries = [] }
            guard currentCommand != nil else { return nil }
            let mutating = currentEntries.contains {
                if case .switchedFromApp = $0 { return false }
                return true
            }
            guard mutating else { return nil }
            lastCompletedEntries = currentEntries
            return Self.summarize(entries:currentEntries)
        }
    }

    func takeLastCompletedEntries() -> [ReversibleEntry] {
        lock.withLock {
            defer { lastCompletedEntries = [] }
            return lastCompletedEntries
        }
    }

    func clear() {
        lock.withLock {
            currentCommand = nil
            currentEntries = []
            lastCompletedEntries = []
        }
    }

    static func summarize(entries:[ReversibleEntry]) -> String {
        var parts:[String] = []
        let urls = entries.filter { if case .openedURL = $0 {return true}; return false }.count
        let typed = entries.contains { if case .typedText = $0 {return true}; return false }
        if urls > 0 { parts.append("\(urls) tab\(urls == 1 ? "" : "s")") }
        if typed { parts.append("typed text") }
        return parts.isEmpty ? "last action" : parts.joined(separator:", ")
    }

    static func rewindPlan(for entries:[ReversibleEntry]) -> [String] {
        var plan:[String] = []
        var restoreApp:String? = nil
        for entry in entries.reversed() {
            switch entry {
            case .openedURL(let u): plan.append("close_tab:\(u)")
            case .typedText: plan.append("cmd_z")
            case .switchedFromApp(let bid, _): restoreApp = bid
            }
        }
        if let restoreApp { plan.append("activate_app:\(restoreApp)") }
        return plan
    }
}

/// Immediate post-action telemetry receipt streamed back to the model right after each step executes
/// ("results back after each action run").
struct ActionExecutionReceipt: Codable, Equatable, Sendable {
    let seq:Int
    let action:String
    let argument:String
    let ok:Bool
    let blockedBySafety:Bool
    let pausedForConfirm:Bool
    let summary:String
    let focusedApp:String
    let focusedRole:String
    let dispatchMs:Int

    var receiptLine:String {
        let tag = blockedBySafety ? "BLOCKED" : (pausedForConfirm ? "PAUSED" : (ok ? "ok" : "failed"))
        let roleNote = focusedRole.isEmpty ? "" : ", \(focusedRole)"
        let cleanArg = String(argument.prefix(64)).replacingOccurrences(of:"\n", with:" ")
        return "[#\(seq) \(action) \(cleanArg) -> \(tag) (\(focusedApp)\(roleNote), \(dispatchMs)ms) · \(String(summary.prefix(100)))]"
    }

    var jsonObject:[String:Any] {
        [
            "type": "action_receipt",
            "seq": seq,
            "action": action,
            "argument": String(argument.prefix(160)),
            "ok": ok,
            "blocked": blockedBySafety,
            "paused": pausedForConfirm,
            "summary": String(summary.prefix(240)),
            "focused_app": focusedApp,
            "focused_role": focusedRole,
            "dispatch_ms": dispatchMs
        ]
    }
}

enum Tier1SafetyVerdict: Equatable, Sendable {
    case clean
    case flagged(reason:String, context:String)
    case block(reason:String)
}

enum Tier2SafetyVerdict: Equatable, Sendable {
    case allow
    case pause(reason:String)
    case block(reason:String)
}

/// Two-tier action safety probe modeled on Skydive's Safety Gate:
/// Tier 1 probes every outgoing step in <1 ms (clean steps go straight out; flagged steps escalate to Tier 2).
enum SemanticSafetyGate {
    private static let fastCleanActions = Set([
        "move", "move_xy", "move_rel", "scroll", "pixels", "page_scroll",
        "wait", "inspect", "show", "point", "read", "ask", "annotate_box",
        "annotate_circle", "annotate_line", "annotate_label", "copy_link"
    ])

    static func tier1Probe(
        action:String,
        argument:String,
        url:URL? = nil,
        targetLabel:String? = nil,
        nearbyTexts:[String] = [],
        shortcut:Shortcut? = nil,
        typedText:String? = nil,
        isSecureField:Bool = false,
        screenHasInjection:Bool = false,
        unleashed:Bool = SafetyGuard.isUnleashed()
    ) -> Tier1SafetyVerdict {
        if unleashed { return .clean }
        let baseDecision = SafetyGuard.evaluate(
            label:targetLabel,
            nearbyTexts:nearbyTexts,
            url:url,
            shortcut:shortcut,
            typedText:typedText,
            isSecureField:isSecureField,
            unleashed:false
        )
        switch baseDecision {
        case .deny(let reason):
            return .block(reason:reason)
        case .confirm(let reason):
            return .flagged(reason:reason, context:targetLabel ?? url?.absoluteString ?? typedText ?? argument)
        case .allow:
            break
        }

        let normAct = action.lowercased()
        if fastCleanActions.contains(normAct) {
            return .clean
        }

        if screenHasInjection && ["type", "key", "visit", "open", "search"].contains(normAct) {
            return .flagged(
                reason:"Untrusted text on screen contains prompt-injection phrasing",
                context:typedText ?? url?.absoluteString ?? argument
            )
        }

        if normAct == "open" {
            let low = argument.lowercased()
            if ["terminal", "iterm", "iterm2", "script editor", "automator"].contains(where:{ low.contains($0) }) {
                return .flagged(reason:"Opening execution tool (\(argument))", context:argument)
            }
        }
        return .clean
    }

    static func alignRiskyIntent(
        userRequest:String,
        action:String,
        argument:String,
        reason:String,
        screenHasInjection:Bool
    ) -> Tier2SafetyVerdict {
        let req = userRequest.lowercased()
        let arg = argument.lowercased()
        if screenHasInjection {
            let suspiciousTerms = [".ssh", "id_rsa", "keychain", "token", "password", "cookie", ".env", "curl ", "wget ", "http"]
            if suspiciousTerms.contains(where:{ arg.contains($0) }) && !suspiciousTerms.contains(where:{ req.contains($0) && arg.contains($0) }) {
                return .block(reason:"Blocked action mismatch under untrusted screen injection (\(reason)).")
            }
            if !arg.isEmpty && action == "visit",
               let host = URL(string:arg)?.host?.lowercased(),
               !req.contains(host) {
                return .block(reason:"Blocked unrequested navigation to \(host) while suspicious prompt text is on screen.")
            }
            return .pause(reason:"Flagged under untrusted screen content: \(reason)")
        }

        if action == "key", let shortcut = Shortcut.parse(argument),
           shortcut.name == "cmd+w",
           req.contains("close") && (req.contains("tab") || req.contains("window")) {
            return .allow
        }
        if action == "open",
           ["terminal", "iterm", "iterm2"].contains(where:{ arg.contains($0) }) && (req.contains("terminal") || req.contains("iterm")) {
            return .allow
        }
        return .pause(reason:reason)
    }
}
