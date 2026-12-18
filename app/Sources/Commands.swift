import Foundation

enum Command: Equatable {
    case siteSearch(String,String), visit(Visit), pointer, pointerDouble, pointerRight, moveXY(NormalizedPoint), moveRel(RelativeMove), clickXY(NormalizedPoint), doubleClickXY(NormalizedPoint), rightClickXY(NormalizedPoint), dragXY(from:NormalizedPoint, to:NormalizedPoint, modifiers:[String] = []), wait(Int), key(Shortcut), mediaKey(keyType:Int32, repeatCount:Int, label:String), tileWindow(WindowTileLayout), copyLink, rewind, pixels(Int), pageScroll(Double), scrollMore, scrollMoreScaled(Double), read, ask(String), search(String), open(String), show, point(String), press(String), type(String), scroll(Int), screenshot(windowOnly:Bool, destination:String?), copyLatestScreenshot(String), moveLatestScreenshot(String), createFolder(name:String, parent:String?), openFolder(String), recordScreen(Int), openScreenRecorder, annotateBox(x:Int, y:Int, w:Int, h:Int, text:String?), annotateCircle(x:Int, y:Int, r:Int, text:String?), annotateLine(x1:Int, y1:Int, x2:Int, y2:Int, text:String?), annotateLabel(x:Int, y:Int, text:String), cameraOpen, cameraTask(String), stop, unknown(String)

    /// Parse drag coordinates with optional modifier keys (`"350,300->550,500"`, `"350,300->550,500|shift"`, `"350,300 to 550,500|shift+alt"`).
    static func parseDragSpec(_ raw:String) -> (from:NormalizedPoint, to:NormalizedPoint, modifiers:[String])? {
        let trimmed = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty else {return nil}
        let segments = trimmed.split(separator:"|", maxSplits:1, omittingEmptySubsequences:false).map {String($0).trimmingCharacters(in:.whitespaces)}
        let coordPart = segments[0]
        var mods:[String] = []
        if segments.count == 2 && !segments[1].isEmpty {
            let alias:[String:String] = ["shift":"shift","alt":"alt","option":"alt","opt":"alt","cmd":"cmd","command":"cmd","ctrl":"ctrl","control":"ctrl"]
            let rawMods = segments[1].lowercased().split(whereSeparator:{$0 == "+" || $0 == "," || $0.isWhitespace}).map(String.init)
            guard !rawMods.isEmpty, rawMods.count <= 2 else {return nil}
            for m in rawMods {
                guard let norm = alias[m] else {return nil}
                if !mods.contains(norm) {mods.append(norm)}
            }
        }
        let normalizedCoords = coordPart.replacingOccurrences(of:"->", with:"|").replacingOccurrences(of:" to ", with:"|", options:.caseInsensitive)
        let pts = normalizedCoords.split(separator:"|", maxSplits:1).map {String($0).trimmingCharacters(in:.whitespaces)}
        guard pts.count == 2, let p1 = NormalizedPoint.parse(pts[0]), let p2 = NormalizedPoint.parse(pts[1]) else {return nil}
        return (p1, p2, mods)
    }
    private static let numberWords:[String:Int] = [
        "one":1,"two":2,"three":3,"four":4,"five":5,"six":6,"seven":7,"eight":8,"nine":9,"ten":10
    ]
    private static let openArticles:Set<String> = ["a","an","the","some","this","that","my","your","new"]
    private static let typeLeadingArticles:Set<String> = ["a","an","the","some","this","that","my","your","new"]
    private static let taskyWords:Set<String> = [
        "and","then","in","into","on","onto","to","with","for","from","at",
        "about","after","before","until","so","that","which","if"
    ]
    private static let ambiguousOpenTargets:Set<String> = [
        "tab","window","it","this","that","up","settings","preferences","profile",
        "account","notifications","inbox","menu","sidebar","history","bookmarks","extensions"
    ]
    private static let contextDependentPhrases:Set<String> = [
        "move up","move down","move left","move right","move north","move south","move east","move west",
        "up","down","left","right","again","once more","keep going","keep scrolling","scroll more",
        "scroll again","more","a little more","a bit more","scroll a little more","scroll a bit more",
        "another","another one","scroll","next","back","do it again","repeat"
    ]
    private static let enterTails = [" and press enter"," and hit enter"," and press return"," and hit return"]
    private static let pageScrollRegex = try! NSRegularExpression(
        pattern: #"^(?:scroll|go|move)\s+(up|down)\s+(?:(half\s+(?:a|an)\s+)|(?:(?:a|an|the)\s+|([0-9]+|one|two|three|four|five|six|seven|eight|nine|ten)\s+))?(?:full\s+)?(?:pages?|screens?)$"#
    )
    private static let strictScrollRegex = try! NSRegularExpression(
        pattern: #"^scroll\s+(up|down)(?:\s+(?:by\s+)?(?:([0-9]+|one|two|three|four|five|six|seven|eight|nine|ten)(?:\s*(notches?|times?|steps?|lines?|x|px|pixels?))?|(a\s+bit|a\s+little|slightly|a\s+lot|far|more)))?$"#
    )
    private static let badgeNumberRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:click|tap|press|push|select)\s+(?:number\s+)?)?([0-9]+)$"#
    )

    static func isContextDependent(_ raw: String) -> Bool {
        var q = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        q = q.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        for prefix in ["could you please ","can you please ","would you ","could you ","can you ","please "] where q.hasPrefix(prefix) {
            q = String(q.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return contextDependentPhrases.contains(q)
    }

    private static func unquoteStrictLiteral(_ raw: String) -> String? {
        guard raw.count >= 2 else {return nil}
        let dq = raw.hasPrefix("\"") && raw.hasSuffix("\"")
        let sq = raw.hasPrefix("'") && raw.hasSuffix("'")
        guard dq || sq else {return nil}
        let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        return inner.isEmpty ? nil : inner
    }

    private static func isStrictLiteralType(_ raw: String) -> Bool {
        if raw.rangeOfCharacter(from: CharacterSet(charactersIn: ",;:!?")) != nil {return false}
        let words = raw.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else {return false}
        if ["it","this","that","them"].contains(raw.lowercased().trimmingCharacters(in: .whitespaces)) {return false}
        if typeLeadingArticles.contains(first) {return false}
        if words.contains(where: { taskyWords.contains($0) }) {return false}
        return true
    }

    private static func splitTypeAndEnter(_ rawPayload: String) -> (body: String, tail: String?) {
        let lower = rawPayload.lowercased()
        for tail in enterTails where lower.hasSuffix(tail) && rawPayload.count > tail.count {
            let body = String(rawPayload.dropLast(tail.count)).trimmingCharacters(in: .whitespaces)
            if !body.isEmpty {return (body, String(rawPayload.suffix(tail.count)))}
        }
        return (rawPayload, nil)
    }

    private static func parseLiteralType(_ rest: String, strictInstant: Bool, verbatim: Bool = false) -> Command? {
        let (body, tail) = splitTypeAndEnter(rest)
        if let unquoted = unquoteStrictLiteral(body) {
            return .type(unquoted + (tail ?? ""))
        }
        if verbatim || !strictInstant {
            return .type(rest)
        }
        guard isStrictLiteralType(body) else {return nil}
        return .type(tail == nil ? body : body + tail!)
    }

    private static func strictOpenTarget(_ rawAfterVerb: String, installed: ((String) -> Bool)? = nil) -> String? {
        var name = rawAfterVerb.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ".!?")).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.rangeOfCharacter(from: CharacterSet(charactersIn: ",;:!?")) == nil else {return nil}
        var lower = name.lowercased()
        for suffix in [" application"," app"] where lower.hasSuffix(suffix) && name.count > suffix.count {
            name = String(name.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            lower = name.lowercased()
            break
        }
        guard !name.isEmpty, name.count <= 60 else {return nil}
        let words = lower.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= 4 else {return nil}
        if openArticles.contains(words[0]) {return nil}
        if words.contains(where: { taskyWords.contains($0) }) {return nil}
        if ambiguousOpenTargets.contains(lower) {return nil}
        if let installed, !installed(name) {return nil}
        return name
    }

    private static func parsePageScroll(_ s: String) -> Command? {
        if s == "page up" {return .pageScroll(-1.0)}
        if s == "page down" {return .pageScroll(1.0)}
        let ns = s as NSString
        guard let m = pageScrollRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else {return nil}
        let dirStr = ns.substring(with: m.range(at: 1))
        let dir = dirStr == "up" ? -1.0 : 1.0
        if m.range(at: 2).location != NSNotFound {return .pageScroll(dir * 0.5)}
        if m.range(at: 3).location != NSNotFound {
            let token = ns.substring(with: m.range(at: 3))
            guard let n = Int(token) ?? numberWords[token], (1...10).contains(n) else {return nil}
            return .pageScroll(dir * Double(n))
        }
        return .pageScroll(dir)
    }

    private static func parseStrictScroll(_ s: String) -> Command? {
        let ns = s as NSString
        guard let m = strictScrollRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else {return nil}
        let dir = ns.substring(with: m.range(at: 1)) == "up" ? -1 : 1
        if m.range(at: 4).location != NSNotFound {
            let mod = ns.substring(with: m.range(at: 4)).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if ["a bit","a little","slightly"].contains(mod) {return .pixels(dir * 120)}
            return .pixels(dir * 960)
        }
        if m.range(at: 2).location != NSNotFound {
            let token = ns.substring(with: m.range(at: 2))
            guard let num = Int(token) ?? numberWords[token] else {return nil}
            let unit = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : ""
            if unit == "px" || unit == "pixel" || unit == "pixels" {
                return (1...3000).contains(num) ? .pixels(dir * num) : nil
            }
            if (1...30).contains(num) {
                return .pixels(dir * num * 120)
            }
            if unit.isEmpty && (31...3000).contains(num) {
                return .pixels(dir * num)
            }
            if !unit.isEmpty && (31...100).contains(num) {
                return .pixels(dir * 30 * 120)
            }
            return nil
        }
        return .scroll(dir)
    }

    private static func parseRepeatScroll(_ s: String, hasRecentScroll: Bool, lastScrollDirection: Int) -> Command? {
        if s == "another page" || s == "one more page" {
            let dir = hasRecentScroll ? (lastScrollDirection >= 0 ? 1.0 : -1.0) : 1.0
            return .pageScroll(dir)
        }
        if ["a little more","a bit more","scroll a little more","scroll a bit more"].contains(s) {
            return hasRecentScroll ? .scrollMoreScaled(0.5) : nil
        }
        if ["again","once more","keep going","keep scrolling","scroll more","scroll again","more","another","another one"].contains(s) {
            return hasRecentScroll ? .scrollMoreScaled(1.0) : nil
        }
        return nil
    }

    static func parse(
        _ raw: String,
        hasRecentScroll: Bool = false,
        lastScrollDirection: Int = 1,
        numbersShown: Bool = false,
        installed: ((String) -> Bool)? = nil,
        strictInstant: Bool = true
    ) -> Command {
        var input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = input.first, first == "." || first == "!" || first == "?" {
            input.removeFirst()
        }
        input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = input.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        for prefix in ["could you please ","can you please ","would you ","could you ","can you ","please "] where s.hasPrefix(prefix) {
            let sub = parse(String(input.dropFirst(prefix.count)), hasRecentScroll: hasRecentScroll, lastScrollDirection: lastScrollDirection, numbersShown: numbersShown, installed: installed, strictInstant: strictInstant)
            if case .unknown = sub {return .unknown(input)}
            return sub
        }
        // Keep literal dictation strictly literal before checking camera/screenshot/folder keywords.
        if s.hasPrefix("dictate ") {
            let rest = String(input.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty {return .type(rest)}
        }
        for prefix in ["type ","insert "] where s.hasPrefix(prefix) {
            let rest = String(input.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty {
                return parseLiteralType(rest, strictInstant: strictInstant) ?? .unknown(input)
            }
        }
        if s.hasPrefix("ask ") {return .ask(String(input.dropFirst(4)))}
        if s.hasPrefix("find text ") {return .search(String(input.dropFirst(10)))}
        if let cam = parseCamera(input, lower:s) {return cam}
        if let shot = parseScreenshotOrFile(input, lower:s) {return shot}
        if ["read screen","read window","read this window","read my screen","what's on screen","what is on my screen","read the screen"].contains(s) {return .read}
        if ["summarize","summarise","summarize this","summarize window","summarize screen","summarize this window"].contains(s) {return .ask("Summarize this window in three short bullet points.")}
        if ["double click","double-click","double click here","double click there","double click it","double click that"].contains(s) {return .pointerDouble}
        if ["right click","right-click","right click here","right click there","right click it","right click that"].contains(s) {return .pointerRight}
        if ["click","click here","click there","click it","click that","click at pointer","click mouse"].contains(s) {return .pointer}
        for (prefix, builder) in [
            ("double click at ", Command.doubleClickXY),
            ("double-click at ", Command.doubleClickXY),
            ("right click at ", Command.rightClickXY),
            ("right-click at ", Command.rightClickXY),
            ("click at ", Command.clickXY),
            ("move at ", Command.moveXY),
            ("move ", Command.moveXY)
        ] where s.hasPrefix(prefix) {
            let coords = String(s.dropFirst(prefix.count))
            if (prefix == "move at " || prefix == "move "), let rel = RelativeMove.parse(coords) {
                return .moveRel(rel)
            }
            if let pt = NormalizedPoint.parse(coords) {return builder(pt)}
        }
        if let rx = try? NSRegularExpression(pattern:#"(?i)^(?:(shift|alt|option|cmd|ctrl)\+)?drag(?:\s+from)?\s+(\d+\s*,\s*\d+)\s+(?:to|->)\s+(\d+\s*,\s*\d+)(?:\s*\|\s*([a-z+, ]+))?$"#),
           let m = rx.firstMatch(in:s, range:NSRange(s.startIndex..., in:s)),
           let r1 = Range(m.range(at:2), in:s), let r2 = Range(m.range(at:3), in:s) {
            let prefixMod = Range(m.range(at:1), in:s).map {String(s[$0])} ?? ""
            let suffixMod = Range(m.range(at:4), in:s).map {String(s[$0])} ?? ""
            let modTail = [prefixMod, suffixMod].filter {!$0.isEmpty}.joined(separator:"+")
            let specStr = "\(s[r1])->\(s[r2])" + (modTail.isEmpty ? "" : "|\(modTail)")
            if let spec = parseDragSpec(specStr) {
                return .dragXY(from:spec.from, to:spec.to, modifiers:spec.modifiers)
            }
        }
        if let rx = try? NSRegularExpression(pattern:#"(?i)^circle(?:\s+at)?\s+(\d+)\s*,\s*(\d+)(?:\s*,\s*(\d+))?(?:\s+(.+))?$"#),
           let m = rx.firstMatch(in:input, range:NSRange(input.startIndex..., in:input)),
           let rx1 = Range(m.range(at:1), in:input), let ry1 = Range(m.range(at:2), in:input),
           let cx = Int(input[rx1]), let cy = Int(input[ry1]), (0...1000).contains(cx), (0...1000).contains(cy) {
            let rad = Range(m.range(at:3), in:input).flatMap {Int(input[$0])} ?? 60
            let txt = Range(m.range(at:4), in:input).map {String(input[$0]).trimmingCharacters(in:.whitespacesAndNewlines)}
            return .annotateCircle(x:cx, y:cy, r:min(400, max(15, rad)), text:txt)
        }
        if s.hasPrefix("wait ") {
            let rest = String(s.dropFirst(5)).replacingOccurrences(of:"seconds",with:"").replacingOccurrences(of:"second",with:"").replacingOccurrences(of:"sec",with:"").replacingOccurrences(of:"s",with:"").trimmingCharacters(in:.whitespaces)
            if let secs = Int(rest), (1...3).contains(secs) {return .wait(secs)}
        }
        if s.hasPrefix("press ") || s.hasPrefix("hit ") {
            // A literal period can itself be the main key, e.g. "press cmd+.".
            let shortcutText = input.hasSuffix("+.") ? input.lowercased() : s
            let suffix = String(shortcutText.dropFirst(s.hasPrefix("hit ") ? 4 : 6))
            if let key = Shortcut.parse(suffix) {return .key(key)}
            if strictInstant {
                let ns = s as NSString
                if numbersShown,
                   let m = badgeNumberRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
                    return .press(ns.substring(with: m.range(at: 1)))
                }
                return .unknown(input)
            }
            if suffix.contains("+") {return .unknown(input)}
        }
        if let pageCmd = parsePageScroll(s) {return pageCmd}
        if let scrollCmd = parseStrictScroll(s) {return scrollCmd}
        if let repeatCmd = parseRepeatScroll(s, hasRecentScroll: hasRecentScroll, lastScrollDirection: lastScrollDirection) {
            return repeatCmd
        }
        if strictInstant {
            let ns = s as NSString
            if numbersShown,
               let m = badgeNumberRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
                return .press(ns.substring(with: m.range(at: 1)))
            }
            if contextDependentPhrases.contains(s) || s.hasPrefix("move ") || s.hasPrefix("scroll ") {
                return .unknown(input)
            }
        } else {
            let parts = s.split(separator:" ")
            if parts.count == 3, parts[0] == "scroll", ["up","down"].contains(parts[1]),
               let distance = Int(parts[2]), (1...3000).contains(distance) {
                return .pixels(parts[1] == "up" ? -distance : distance)
            }
        }
        for prefix in ["click on ","click ","tap on ","tap ","select ","push ","point to ","point at ","show me ","where is ","where’s ","where's "] where s.hasPrefix(prefix) {
            var name = String(s.dropFirst(prefix.count))
            if name.hasPrefix("the ") {name = String(name.dropFirst(4))}
            if name.hasPrefix("my ") {name = String(name.dropFirst(3))}
            for tail in [" button"," icon"," tab"," link"] where name.hasSuffix(tail) {
                name = String(name.dropLast(tail.count))
                break
            }
            if name.hasPrefix("number ") {name = String(name.dropFirst(7))}
            if !name.isEmpty {
                if strictInstant {return .unknown(input)}
                let preserved = String(input.trimmingCharacters(in:CharacterSet(charactersIn:".!?")).dropFirst(prefix.count))
                if preserved.lowercased() == name {name = preserved}
                let isClick = ["click on ","click ","tap on ","tap ","select ","push "].contains(prefix)
                return isClick ? .press(name) : .point(name)
            }
        }
        if ["stop","stop it","stop now","stop that","stop stop","stop listening","stop blueski","stop blue ski","stop blue sky","microphone off","cancel","cancel it","cancel that","never mind","nevermind","abort","halt","freeze","hide labels","clear labels","clear annotations"].contains(s) { return .stop }
        if ["show","show controls","show numbers","what can i click","scan","show buttons"].contains(s) { return .show }
        if ["undo all of that","rewind that","undo what you just did","undo everything","rewind last task","undo that task"].contains(s) {
            return .rewind
        }
        if ["copy link","copy url","copy the link","copy the url","copy page url"].contains(s) {
            return .copyLink
        }
        if ["tile left","tile window left","snap left","snap window left","move window left","tile left half","window left half"].contains(s) {
            return .tileWindow(.leftHalf)
        }
        if ["tile right","tile window right","snap right","snap window right","move window right","tile right half","window right half"].contains(s) {
            return .tileWindow(.rightHalf)
        }
        if ["maximize window","maximize this window","fill screen"].contains(s) {
            return .tileWindow(.maximize)
        }
        if ["volume up","turn it up","louder","increase volume"].contains(s) {
            return .mediaKey(keyType:0, repeatCount:2, label:"Volume up")
        }
        if ["volume down","turn it down","quieter","decrease volume"].contains(s) {
            return .mediaKey(keyType:1, repeatCount:2, label:"Volume down")
        }
        if ["mute","mute audio","mute sound","unmute","unmute audio"].contains(s) {
            return .mediaKey(keyType:7, repeatCount:1, label:"Muted/unmuted audio")
        }
        if ["brightness up","brighter","increase brightness","screen brighter"].contains(s) {
            return .mediaKey(keyType:2, repeatCount:2, label:"Brightness up")
        }
        if ["brightness down","dimmer","decrease brightness","dim screen","screen dimmer"].contains(s) {
            return .mediaKey(keyType:3, repeatCount:2, label:"Brightness down")
        }
        if ["pause video","resume video","play video","unpause video","pause music","resume music","play music","pause playback","resume playback","play or pause","play pause"].contains(s) {
            return .mediaKey(keyType:16, repeatCount:1, label:"Toggled playback")
        }
        if ["next track","next song","skip track","skip song"].contains(s) {
            return .mediaKey(keyType:17, repeatCount:1, label:"Next track")
        }
        if ["previous track","previous song","last track","last song"].contains(s) {
            return .mediaKey(keyType:18, repeatCount:1, label:"Previous track")
        }
        if s.hasPrefix("label ") {
            let text = String(input.dropFirst(6)).trimmingCharacters(in:.whitespacesAndNewlines)
            if !text.isEmpty { return .annotateLabel(x:500, y:400, text:text) }
        }
        let instantShortcuts:[String:String] = [
            "new tab":"cmd+t","open new tab":"cmd+t","open a new tab":"cmd+t",
            "close tab":"cmd+w","close this tab":"cmd+w","close the tab":"cmd+w","close window":"cmd+w","close this window":"cmd+w",
            "open incognito":"cmd+shift+n","open incognito window":"cmd+shift+n","open incognito tab":"cmd+shift+n",
            "new incognito":"cmd+shift+n","new incognito window":"cmd+shift+n","incognito":"cmd+shift+n","incognito mode":"cmd+shift+n",
            "open private window":"cmd+shift+n","new private window":"cmd+shift+n",
            "reopen tab":"cmd+shift+t","reopen closed tab":"cmd+shift+t","reopen last tab":"cmd+shift+t","undo close tab":"cmd+shift+t",
            "scroll to top":"cmd+up","top of page":"cmd+up","scroll to bottom":"cmd+down","bottom of page":"cmd+down",
            "next window":"cmd+`","switch window":"cmd+`","switch app":"cmd+tab","next app":"cmd+tab",
            "hard refresh":"cmd+shift+r","hard reload":"cmd+shift+r",
            "refresh":"cmd+r","reload":"cmd+r","reload page":"cmd+r","refresh page":"cmd+r","reload this page":"cmd+r","refresh this page":"cmd+r",
            "go back":"cmd+left","navigate back":"cmd+left","previous page":"cmd+left",
            "go forward":"cmd+right","navigate forward":"cmd+right","next page":"cmd+right",
            "copy":"cmd+c","copy that":"cmd+c","copy selection":"cmd+c",
            "paste":"cmd+v","paste it":"cmd+v","paste here":"cmd+v",
            "undo":"cmd+z","undo that":"cmd+z",
            "redo":"cmd+shift+z","redo that":"cmd+shift+z",
            "select all":"cmd+a",
            "save file":"cmd+s","save document":"cmd+s",
            "new window":"cmd+n","open new window":"cmd+n","new note":"cmd+n","new document":"cmd+n","create a new note":"cmd+n","create new note":"cmd+n",
            "address bar":"cmd+l","focus address bar":"cmd+l","location bar":"cmd+l",
            "find on page":"cmd+f","search page":"cmd+f",
            "find next":"cmd+g","find previous":"cmd+shift+g",
            "next tab":"cmd+shift+]","switch tab":"cmd+shift+]","previous tab":"cmd+shift+[","prev tab":"cmd+shift+[",
            "zoom in":"cmd+=","make it bigger":"cmd+=","zoom out":"cmd+-","make it smaller":"cmd+-","reset zoom":"cmd+0","actual size":"cmd+0",
            "minimize":"cmd+m","minimize window":"cmd+m","minimize this window":"cmd+m","hide app":"cmd+h","hide window":"cmd+h",
            "press enter":"enter","hit enter":"enter","press escape":"escape",
            "skip forward":"l","skip 10 seconds":"l","forward 10 seconds":"l",
            "rewind 10 seconds":"j","back 10 seconds":"j","go back 10 seconds":"j",
            "toggle captions":"c","captions on":"c","captions off":"c"
        ]
        if let chord = instantShortcuts[s], let key = Shortcut.parse(chord) { return .key(key) }
        if strictInstant {
            for prefix in ["open ","launch ","switch to "] where s.hasPrefix(prefix) {
                let rawTarget = String(input.dropFirst(prefix.count))
                if let target = strictOpenTarget(rawTarget, installed: installed) {
                    return .open(target)
                }
                return .unknown(input)
            }
            return .unknown(input)
        }
        if ["a little more","a bit more","scroll a little more","scroll a bit more"].contains(s) { return .scrollMore }
        if ["down","scroll","scroll again"].contains(s) { return .scroll(1) }
        if s == "up" { return .scroll(-1) }
        for (prefix, action) in [("open ", Command.open),("launch ",Command.open),("switch to ",Command.open),("point to ",Command.point),("find ",Command.point),("highlight ",Command.point),("click ",Command.press),("press ",Command.press),("choose ",Command.press),("type ",Command.type),("insert ",Command.type),("dictate ",Command.type)] where s.hasPrefix(prefix) {
            var rest = String(input.dropFirst(prefix.count)).trimmingCharacters(in:.whitespaces)
            if prefix != "type " && prefix != "insert " && prefix != "dictate " {
                rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            }
            if !rest.isEmpty { return action(rest) }
        }
        if s.hasPrefix("write ") && !Command.isGenerativeWrite(input) {
            let rest = String(input.dropFirst(6)).trimmingCharacters(in:.whitespaces)
            if !rest.isEmpty { return .type(rest) }
        }
        if Int(s) != nil { return .press(s) }
        return .unknown(input)
    }
    private static let generativeNouns:[String] = [
        "email","e-mail","mail","message","reply","response","letter","essay","paragraph",
        "summary","post","tweet","caption","bio","script","code","function","program","class",
        "poem","story","note","list","cover letter","resume","proposal","report","draft",
        "comment","review","readme","speech","introduction","apology","explanation","plan",
        "outline","agenda","blog","article","regex","query","sql","python","swift","javascript","html","css","bash","test"
    ]

    /// Distinguishes AI generative writing ("write an email to...", "draft a reply...") from literal typing ("write hello world").
    static func isGenerativeWrite(_ raw:String) -> Bool {
        var q = raw.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        for prefix in ["could you please ","can you please ","would you ","could you ","can you ","please "] where q.hasPrefix(prefix) {
            q = String(q.dropFirst(prefix.count))
        }
        if ["draft ","compose ","reply saying ","reply with ","respond with ","respond saying "].contains(where:q.hasPrefix) {
            return true
        }
        guard q.hasPrefix("write ") else {return false}
        let rest = String(q.dropFirst(6)).trimmingCharacters(in:.whitespaces)
        if ["code ","python ","swift ","javascript ","sql ","bash ","me a ","me an ","me some ","me the "].contains(where:rest.hasPrefix) {
            return true
        }
        let startsWithQuantifier = ["a ","an ","the ","some ","my ","me "].contains(where:rest.hasPrefix)
        if startsWithQuantifier && generativeNouns.contains(where:{rest.contains($0)}) {
            return true
        }
        if rest.hasPrefix("a ") || rest.hasPrefix("an ") || rest.hasPrefix("me ") {
            if rest.contains(" about ") || rest.contains(" asking ") || rest.contains(" saying ") || rest.contains(" thanking ") || rest.contains(" explaining ") || rest.contains(" to ") {
                return true
            }
        }
        return false
    }

    static func parseCamera(_ input:String, lower s:String) -> Command? {
        if ["open camera","open the camera","start camera","turn on camera","show camera","launch camera","camera"].contains(s) {
            return .cameraOpen
        }
        let cameraTriggers = [
            "open camera ","open the camera ","start camera ","turn on camera ","use camera ","use the camera ",
            "with camera ","with the camera ","look through camera","look through the camera",
            "look at what i'm holding","look at what im holding","look at what i am holding",
            "read what i'm holding","read what im holding","read what i am holding",
            "see what i'm holding","see what im holding","check what i'm holding",
            "look at my diary","read my diary","scan my diary","read my notebook","scan my notebook",
            "look at my notebook","scan my whiteboard","read my whiteboard","look at my whiteboard"
        ]
        if cameraTriggers.contains(where:{s.hasPrefix($0) || s.contains($0)}) {
            return .cameraTask(input)
        }
        if (s.contains("holding") || s.contains("holdin"))
            && (s.contains("diary") || s.contains("notebook") || s.contains("paper") || s.contains("hand") || s.contains("whiteboard") || s.contains("task") || s.contains("read") || s.contains("execute") || s.contains("solve") || s.contains("look")) {
            return .cameraTask(input)
        }
        if s.contains("camera") && (s.contains("diary") || s.contains("notebook") || s.contains("whiteboard") || s.contains("holding") || s.contains("holdin")) {
            return .cameraTask(input)
        }
        return nil
    }

    /// Structural screen-recording intent parser (no brittle full-phrase regex table).
    static func parseScreenRecording(lower s:String) -> Command? {
        let tokens = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !tokens.isEmpty, tokens.count <= 8 else { return nil }
        let blockedPreps:Set<String> = ["in","on","with","from","into","using","via","to","of","at","about","and","then"]
        if tokens.contains(where: blockedPreps.contains) { return nil }

        let articles:Set<String> = ["a","an","the","my"]
        let verbs:Set<String> = ["start","begin","open","launch","show","take","make","do"]
        let units:Set<String> = ["s","sec","secs","second","seconds"]
        func isRecordToken(_ t:String) -> Bool { t == "rec" || t == "record" || t == "recording" || t == "recorder" }

        var hasRecord = false
        var hasScreen = false
        var hasVerb = false
        var duration:Int?
        for tok in tokens {
            if isRecordToken(tok) { hasRecord = true; continue }
            if tok == "screen" { hasScreen = true; continue }
            if tok == "for" || articles.contains(tok) || units.contains(tok) { continue }
            if verbs.contains(tok) { hasVerb = true; continue }
            if let n = Int(tok) {
                if duration != nil { return nil }
                duration = n
                continue
            }
            // Match compact duration tokens like "12s" or "8secs".
            let digits = tok.prefix(while: \.isNumber)
            let suffix = String(tok.dropFirst(digits.count))
            if !digits.isEmpty, units.contains(suffix), let n = Int(digits) {
                if duration != nil { return nil }
                duration = n
                continue
            }
            return nil
        }

        guard hasRecord else { return nil }
        if let secs = duration {
            return (1...15).contains(secs) ? .recordScreen(secs) : nil
        }
        guard hasScreen || (hasVerb && tokens.contains(where: { $0 == "rec" || $0 == "recording" || $0 == "recorder" })) else {
            return nil
        }
        return .openScreenRecorder
    }

    static func parseScreenshotOrFile(_ input:String, lower s:String) -> Command? {
        let folderMap:[String:String] = [
            "open downloads":"Downloads","open my downloads":"Downloads","open downloads folder":"Downloads","open the downloads folder":"Downloads",
            "open desktop":"Desktop","open my desktop":"Desktop","open desktop folder":"Desktop",
            "open documents":"Documents","open my documents":"Documents","open documents folder":"Documents",
            "open pictures":"Pictures","open my pictures":"Pictures","open pictures folder":"Pictures",
            "open movies":"Movies","open music":"Music","open home folder":"~"
        ]
        if let dir = folderMap[s] {return .openFolder(dir)}

        // Create folder: "create a folder called Physics on Desktop" / "make folder Demo in Downloads"
        if let rx = try? NSRegularExpression(pattern:#"(?i)^(?:create|make|new)\s+(?:a\s+)?(?:new\s+)?(?:folder|directory)(?:\s+(?:called|named))?\s+["“]?([^"”]+?)["”]?(?:\s+(?:in|on|inside|under)\s+(.+))?$"#),
           let m = rx.firstMatch(in:input, range:NSRange(input.startIndex..., in:input)),
           let nameRange = Range(m.range(at:1), in:input) {
            let folderName = String(input[nameRange]).trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:".!?")))
            let parent:String? = Range(m.range(at:2), in:input).map {
                String(input[$0]).trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:".!?")))
            }
            if !folderName.isEmpty {
                return .createFolder(name:folderName, parent:parent)
            }
        }

        // Screenshot (+ optional save/copy/move destination)
        let isShotPhrase = s == "screenshot" || s == "take a screenshot" || s == "take screenshot" || s == "capture screen" || s == "take a full screenshot"
            || s.hasPrefix("take a screenshot") || s.hasPrefix("take screenshot") || s.hasPrefix("screenshot ") || s.hasPrefix("capture screen") || s.hasPrefix("capture a screenshot")
            || s == "window screenshot" || s == "screenshot this window"
        if isShotPhrase {
            let windowOnly = s.contains("this window") || s.contains("window screenshot") || s.contains("active window") || s.contains("current window")
            if let rx = try? NSRegularExpression(pattern:#"(?i)(?:and\s+)?(?:save|copy|move|put|store)(?:\s+it)?\s+(?:to|into|in|on)\s+(.+)$"#),
               let m = rx.firstMatch(in:input, range:NSRange(input.startIndex..., in:input)),
               let destRange = Range(m.range(at:1), in:input) {
                let dest = String(input[destRange]).trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:".!?")))
                if !dest.isEmpty {return .screenshot(windowOnly:windowOnly, destination:dest)}
            }
            if let rx = try? NSRegularExpression(pattern:#"(?i)(?:screenshot|capture screen)\s+(?:to|into|in)\s+(.+)$"#),
               let m = rx.firstMatch(in:input, range:NSRange(input.startIndex..., in:input)),
               let destRange = Range(m.range(at:1), in:input) {
                let dest = String(input[destRange]).trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:".!?")))
                if !dest.isEmpty {return .screenshot(windowOnly:windowOnly, destination:dest)}
            }
            if !s.contains(" and ") && !s.contains(" then ") {
                return .screenshot(windowOnly:windowOnly, destination:nil)
            }
        }

        if let rec = parseScreenRecording(lower:s) { return rec }

        // Copy / move latest screenshot to folder
        if let rx = try? NSRegularExpression(pattern:#"(?i)^(copy|move)\s+(?:the\s+|my\s+)?(?:latest\s+|last\s+|that\s+)?(?:screenshot|it)\s+(?:to|into|in|on)\s+(.+)$"#),
           let m = rx.firstMatch(in:input, range:NSRange(input.startIndex..., in:input)),
           let verbRange = Range(m.range(at:1), in:input),
           let destRange = Range(m.range(at:2), in:input) {
            let verb = String(input[verbRange]).lowercased()
            let dest = String(input[destRange]).trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:".!?")))
            if !dest.isEmpty {
                return verb == "move" ? .moveLatestScreenshot(dest) : .copyLatestScreenshot(dest)
            }
        }
        return nil
    }

    // Split only at action boundaries; do not split names or dictated text on "and".
    private static let boundary = try! NSRegularExpression(pattern:#"(?i)(?:,?\s+(?:and\s+)?then\s+|(?:,?\s+and\s+|,\s+)(?=(?:open|launch|visit|go to|navigate to|switch to|show controls|show numbers|press|click|double click|right click|type|insert|dictate|write|read window|scroll up|scroll down|wait|take a screenshot|take screenshot|screenshot|copy|move|create a folder|create folder|make folder)\b))"#)
    /// A finalized compound request can have a fully local first step even
    /// when the remaining work requires the selected planner.
    static func navigationLead(_ input:String, installed:(String)->Bool, currentHost:String? = nil) -> Command? {
        let request = input.trimmingCharacters(in:.whitespacesAndNewlines)
        guard request.count <= 650,
              let separator = request.range(of:#"(?i)(?:,?\s+(?:and(?:\s+then)?|then)\s+|,\s+)(?=(?:find|look|search|read|show|summarize|summarise|explain|extract|check|tell|start|begin|type|write|create|draw|locate|play|go|open|click|select|scroll|navigate|compare)\b)"#,options:.regularExpression)
        else {return nil}
        let lead = String(request[..<separator.lowerBound])
        guard lead.range(of:#"(?i)^(?:please )?(?:open|launch|visit|go to|navigate to|switch to) "#,options:.regularExpression) != nil,
              !lead.contains("?"), !lead.lowercased().contains(" if ") else {return nil}
        if var visit = Visit.parse(lead) {
            guard SafetyGuard.evaluate(url:visit.url) == .allow else {return nil}
            if !lead.lowercased().contains("new tab"),
               let cur = currentHost?.lowercased(), !cur.isEmpty,
               let dest = visit.url.host?.lowercased(),
               VisualIntent.sameSite(dest, cur),
               visit.url.path.isEmpty || visit.url.path == "/" {
                return nil
            }
            if visit.browser == nil {visit.browser = Visit.requestedBrowser(in:lead)}
            return .visit(visit)
        }
        guard case .open(let app) = withoutActuallyEscaping(installed, do: { esc in
            parse(lead, installed: esc, strictInstant: true)
        }), !app.contains("/"), !app.contains(":"), installed(app) else {return nil}
        return .open(app)
    }

    static func plan(
        _ input:String,
        afterReddit:Bool = false,
        currentHost:String? = nil,
        hasRecentScroll:Bool = false,
        lastScrollDirection:Int = 1,
        numbersShown:Bool = false,
        installed:((String) -> Bool)? = nil,
        strictInstant:Bool = true
    ) -> [Command] {
        var rest = input.trimmingCharacters(in:.whitespacesAndNewlines)
        // Keep navigation and its visual task in one goal until the page is visible.
        if VisualIntent.copyPrompt(rest) {return [.ask(rest)]}
        var steps:[Command] = []
        let initialHost = currentHost ?? (afterReddit ? "www.reddit.com" : nil)
        func parseOne(_ text: String) -> Command {
            parse(
                text,
                hasRecentScroll: hasRecentScroll,
                lastScrollDirection: lastScrollDirection,
                numbersShown: numbersShown,
                installed: installed,
                strictInstant: strictInstant
            )
        }
        func activeHost() -> String? {
            if steps.isEmpty {return initialHost}
            if case .visit(let previous) = steps.last {
                return previous.url.host?.lowercased()
            }
            return nil
        }
        func append(_ clause:String,_ destination:Visit?) {
            if !strictInstant, let host = activeHost(), let query = PageInteraction.query(clause) {
                steps.append(.siteSearch(query,host))
            } else if var visit = destination {
                if visit.browser == nil,case .open(let name) = steps.last,let browser = Visit.browserName(name) {
                    steps.removeLast()
                    visit.browser = browser
                } else if visit.browser == nil,case .visit(let previous) = steps.last {
                    visit.browser = previous.browser
                }
                steps.append(.visit(visit))
            } else {steps.append(parseOne(clause))}
        }
        while !rest.isEmpty {
            let parsed = parseOne(rest)
            if case .cameraOpen = parsed {steps.append(parsed); break}
            if case .cameraTask = parsed {steps.append(parsed); break}
            if case .screenshot = parsed {steps.append(parsed); break}
            if case .copyLatestScreenshot = parsed {steps.append(parsed); break}
            if case .moveLatestScreenshot = parsed {steps.append(parsed); break}
            if case .createFolder = parsed {steps.append(parsed); break}
            if case .openFolder = parsed {steps.append(parsed); break}
            if case .recordScreen = parsed {steps.append(parsed); break}
            if case .openScreenRecorder = parsed {steps.append(parsed); break}
            if case .annotateLabel = parsed {steps.append(parsed); break}
            if case .type(let payload) = parsed {
                let lower = payload.lowercased()
                if let tail = enterTails.first(where:lower.hasSuffix), payload.count > tail.count,
                   let enterKey = Shortcut.parse("enter") {
                    let body = String(payload.dropLast(tail.count)).trimmingCharacters(in:.whitespaces)
                    if !body.isEmpty {
                        steps.append(.type(body))
                        steps.append(.key(enterKey))
                        break
                    }
                }
                steps.append(parsed);break
            }
            if case .ask = parsed {steps.append(parsed);break}
            if !strictInstant, let host = activeHost(), let query = PageInteraction.query(rest),
               boundary.firstMatch(in:rest,range:NSRange(rest.startIndex...,in:rest)) == nil {
                steps.append(.siteSearch(query,host))
                break
            }
            if let visit = Visit.parse(rest,currentHost:activeHost()) {
                append(rest,visit)
                break
            }
            guard let m = boundary.firstMatch(in:rest,range:NSRange(rest.startIndex...,in:rest)),let sep = Range(m.range,in:rest) else {append(rest,nil);break}
            let clause = String(rest[..<sep.lowerBound]).trimmingCharacters(in:CharacterSet(charactersIn:","))
            append(clause,Visit.parse(clause,currentHost:activeHost()))
            rest = String(rest[sep.upperBound...])
            if steps.count > 6 {break}
        }
        if strictInstant, steps.contains(where: { if case .unknown = $0 {return true}; return false }) {
            return []
        }
        return steps
    }
}
func matches(_ query:String, in labels:[String]) -> [Int] {
    let q = query.lowercased().trimmingCharacters(in:.whitespaces)
    let numbers = ["zero","one","two","three","four","five","six","seven","eight","nine","ten"]
    if let n = Int(q) ?? numbers.firstIndex(of:q) { return n > 0 && n <= labels.count ? [n-1] : [] }
    if ["it","that","that one"].contains(q) { return labels.count == 1 ? [0] : [] }
    let exact = labels.indices.filter { labels[$0].lowercased() == q }
    if !exact.isEmpty {return exact}
    let contains = labels.indices.filter { labels[$0].localizedCaseInsensitiveContains(query) }
    if !contains.isEmpty {return contains}
    // Synonym fallback for common UI intents (<1 ms, zero LLM).
    let synonyms:[String:[String]] = [
        "messages":["chat","open chat","direct messages","dm","dms","inbox"],
        "message":["chat","open chat","direct message","dm","inbox"],
        "chat":["messages","open chat","direct messages","dm"],
        "dms":["chat","open chat","messages","direct messages"],
        "notifications":["alerts","bell","inbox","activity"],
        "bell":["notifications","alerts"],
        "settings":["preferences","gear","options","account settings"],
        "preferences":["settings","options"],
        "search":["find","search bar","address and search bar","query"],
        "compose":["new message","new email","new post","create","write"],
        "profile":["account","avatar","user menu"],
        "close":["dismiss","cancel","exit"]
    ]
    if let alts = synonyms[q] {
        for alt in alts {
            let hits = labels.indices.filter { labels[$0].lowercased() == alt || labels[$0].localizedCaseInsensitiveContains(alt) }
            if !hits.isEmpty {return hits}
        }
    }
    return []
}

func allowedSuggestion(_ value:String) -> Bool {
    let steps = Command.plan(value)
    guard value.count < 300, !value.contains("\n"), steps.count == 1, let step = steps.first else {return false}
    switch step {
    case .open,.visit,.press,.point,.pointer,.pointerDouble,.pointerRight,.moveXY,.moveRel,.clickXY,.doubleClickXY,.rightClickXY,.type,.scroll,.pixels,.pageScroll,.key,.mediaKey,.tileWindow,.copyLink,.rewind,.show,.read,.wait:return true
    default:return false
    }
}
