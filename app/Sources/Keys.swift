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
    static func shortcutDecision(_ chord:Shortcut) -> ActionDecision {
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
        if mods == ["cmd","shift"] && ["t","z","]","["].contains(key) {return .allow}
        return .confirm("Check what this shortcut does in the target app")
    }
    private static let dangerousShellRegex:NSRegularExpression? = try? NSRegularExpression(
        pattern:#"(?i)(?:rm\s+-[a-z]*r[a-z]*f|rm\s+-[a-z]*f[a-z]*r|\bsudo\b|\bmkfs\b|\bdd\s+if=|:\(\)\s*\{|curl[^|]*\|\s*(?:ba|z)?sh|wget[^|]*\|\s*(?:ba|z)?sh|\bdiskutil\s+erase|\bcsrutil\s+disable)"#
    )

    static func isRiskyLabel(_ label:String) -> Bool {
        let q = label.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard !q.isEmpty else {return false}
        if riskyTerms.contains(where:{q.contains($0)}) {return true}
        let exact = ["pay","purchase","buy","checkout","erase","permanently delete","sign out","log out"]
        return exact.contains(q)
    }

    static func isRiskyURL(_ url:URL) -> Bool {
        let pathAndQuery = (url.path + "?" + (url.query ?? "")).lowercased()
        return riskyURLTokens.contains(where:{pathAndQuery.contains($0)})
    }

    static func isRiskyShortcut(_ shortcut:Shortcut) -> Bool {
        shortcutDecision(shortcut) != .allow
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
        isSecureField:Bool = false
    ) -> ActionDecision {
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
            let decision = shortcutDecision(shortcut)
            if decision != .allow {return decision}
        }
        if let url, isRiskyURL(url) {
            return .confirm("Sensitive URL (\(url.host ?? url.absoluteString))")
        }
        if let label, isRiskyLabel(label) {
            return .confirm("Sensitive action · “\(label)”")
        }
        if let riskyNear = nearbyTexts.first(where:{isRiskyLabel($0)}) {
            return .confirm("Sensitive target at pointer · “\(riskyNear)”")
        }
        return .allow
    }
}
