import Foundation
import AppKit
import ApplicationServices

enum VisualIntent {
    static func copyPrompt(_ raw:String) -> Bool {
        let request = raw.lowercased().trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(.init(charactersIn:".!?,")))
        let pattern = #"(?:^|,\s*|\s+(?:and(?: then)?|then)\s+)(?:(?:can you|could you|please)\s+)?(?:(?:start|begin|continue)\s+typing|(?:start typing|type|transcribe)\s+(?:(?:the|these|those)\s+)?(?:visible (?:text|words|passage|prompt)|(?:text|words|passage|prompt) (?:shown|displayed|on (?:the )?screen|you see)|what you see))$"#
        guard let match = request.range(of:pattern,options:.regularExpression) else {return false}
        let lead = request[..<match.lowerBound]
        return lead.isEmpty || ["open ","launch ","navigate ","visit ","go to ","in ","click ","please open ","can you open ","could you open "].contains(where:lead.hasPrefix)
    }

    static func needsDetail(_ raw:String) -> Bool {
        let lower = raw.lowercased()
        return copyPrompt(raw) || ["transcribe","read the text","read this","read what's","read what’s","small print","extract text","copy the text","read the screen"].contains(where:lower.contains)
    }

    static func sameSite(_ lhs:String,_ rhs:String) -> Bool {
        func canonical(_ name:String) -> String {
            let host = name.lowercased()
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return !lhs.isEmpty && !rhs.isEmpty && canonical(lhs) == canonical(rhs)
    }
}

/// Live browser page details read via Accessibility (no AppleEvents permission popups).
struct PageInfo: Equatable {
    let url:URL?
    let host:String?
    let title:String
}

enum BrowserContext {
    private static func ax<T>(_ el:AXUIElement, _ key:String) -> T? {
        var value:CFTypeRef?
        guard AXUIElementCopyAttributeValue(el,key as CFString,&value) == .success else {return nil}
        return value as? T
    }
    private static let browserBundleIDs:Set<String> = [
        "com.google.chrome","com.apple.safari","org.mozilla.firefox",
        "com.microsoft.edgemac","com.brave.browser","company.thebrowser.browser",
        "com.vivaldi.vivaldi","com.operasoftware.opera"
    ]
    static func isBrowser(bundleID:String?, name:String) -> Bool {
        if let bid = bundleID?.lowercased(), browserBundleIDs.contains(bid) {return true}
        return Visit.browserName(name) != nil
    }
    static func inspect(app:NSRunningApplication?, window:AXUIElement?) -> PageInfo {
        let title:String = window.flatMap{ax($0,"AXTitle")} ?? ""
        guard let app, let window, isBrowser(bundleID:app.bundleIdentifier, name:app.localizedName ?? "") else {
            return PageInfo(url:nil, host:nil, title:title)
        }
        // 1. Check AXDocument directly on the window (fast).
        if let doc:String = ax(window,"AXDocument"), let u = normalizeWebURL(doc) {
            return PageInfo(url:u, host:u.host?.lowercased(), title:title)
        }
        // 2. Quick BFS for AXWebArea AXURL or address bar AXTextField value.
        var queue = [window]
        var cursor = 0
        var addressFallback:URL? = nil
        let deadline = Date().addingTimeInterval(0.10)
        while cursor < queue.count && cursor < 160 && Date() < deadline {
            let el = queue[cursor]; cursor += 1
            let role:String = ax(el,"AXRole") ?? ""
            if role == "AXWebArea" {
                if let u:URL = ax(el,"AXURL"), let valid = normalizeWebURL(u.absoluteString) {
                    return PageInfo(url:valid, host:valid.host?.lowercased(), title:title)
                }
                if let s:String = ax(el,"AXURL"), let valid = normalizeWebURL(s) {
                    return PageInfo(url:valid, host:valid.host?.lowercased(), title:title)
                }
            }
            if addressFallback == nil && (role == "AXTextField" || role == "AXComboBox") {
                let desc = ((ax(el,"AXDescription") as String?) ?? (ax(el,"AXTitle") as String?) ?? "").lowercased()
                if desc.contains("address") || desc.contains("location") || desc.contains("url") || desc.contains("search bar") {
                    if let val:String = ax(el,"AXValue"), let valid = normalizeWebURL(val) {
                        addressFallback = valid
                    }
                }
            }
            if queue.count < 160 {
                let kids:[AXUIElement] = ax(el,"AXChildren") ?? []
                queue.append(contentsOf:kids.prefix(160 - queue.count))
            }
        }
        return PageInfo(url:addressFallback, host:addressFallback?.host?.lowercased(), title:title)
    }
    static func normalizeWebURL(_ raw:String) -> URL? {
        let trimmed = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048, !trimmed.contains(where:{$0.isWhitespace || $0.isNewline}) else {return nil}
        let candidate = trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") ? trimmed : "https://"+trimmed
        guard let c = URLComponents(string:candidate),
              let scheme = c.scheme?.lowercased(), (scheme == "https" || scheme == "http"),
              let host = c.host, host.contains("."), !host.isEmpty else {return nil}
        return c.url
    }
}

/// A destination and browser are one operation. Never issue Cmd+T followed by
/// synthetic keystrokes to navigate an explicitly named site.
struct Visit:Equatable {
    var browser:String?
    let url:URL

    private static let browsers = [
        "chrome":"Google Chrome", "google chrome":"Google Chrome", "google chrome browser":"Google Chrome",
        "chrome browser":"Google Chrome", "safari":"Safari", "firefox":"Firefox","mozilla firefox":"Firefox",
        "edge":"Microsoft Edge","microsoft edge":"Microsoft Edge","brave":"Brave Browser",
        "brave browser":"Brave Browser","arc":"Arc","browser":"browser","my browser":"browser","default browser":"browser"
    ]
    private static let sites = [
        "wikipedia":"www.wikipedia.org","wiki pedia":"www.wikipedia.org","english wikipedia":"en.wikipedia.org",
        "google":"www.google.com","google search":"www.google.com","google maps":"maps.google.com",
        "google docs":"docs.google.com","google drive":"drive.google.com","google sheets":"sheets.google.com",
        "google calendar":"calendar.google.com","gmail":"mail.google.com","g mail":"mail.google.com",
        "youtube":"www.youtube.com","you tube":"www.youtube.com","github":"github.com","git hub":"github.com",
        "reddit":"www.reddit.com","stack overflow":"stackoverflow.com","stackoverflow":"stackoverflow.com",
        "chatgpt":"chatgpt.com","chat gpt":"chatgpt.com","openai":"openai.com","open ai":"openai.com",
        "duckduckgo":"duckduckgo.com","duck duck go":"duckduckgo.com","wikipedia homepage":"www.wikipedia.org",
        "twitter":"x.com","x":"x.com","linkedin":"www.linkedin.com","instagram":"www.instagram.com",
        "hacker news":"news.ycombinator.com","claude":"claude.ai","perplexity":"www.perplexity.ai",
        "netflix":"www.netflix.com","amazon":"www.amazon.com","huggingface":"huggingface.co","hugging face":"huggingface.co"
    ]
    private static let names = browsers.keys.sorted{$0.count>$1.count}
    static func browserName(_ phrase:String)->String? {
        browsers[phrase.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)]
    }
    static func requestedBrowser(in request:String) -> String? {
        let words = request.lowercased().split(whereSeparator:{!$0.isLetter && !$0.isNumber}).joined(separator:" ")
        let padded = " " + words + " "
        for name in names where browsers[name] != "browser" {
            for prefix in ["in ","using ","with ","on ","open ","launch "] {
                if padded.contains(" "+prefix+name+" ") || padded.contains(" "+prefix+"my "+name+" ") {
                    return browsers[name]
                }
            }
        }
        return nil
    }
    private static let tabPhrases = [" in a new tab"," in another tab"," in new tab"," on a new tab"," on new tab"," in a fresh tab"," in its own tab"," in a separate tab"]
    private static let domain = try! NSRegularExpression(pattern:#"^(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$"#)
    private static let spokenDot = try! NSRegularExpression(pattern:#"(?i)\s+dot\s+(?=[a-z]{2,12}\b)"#)

    /// Strict HTTPS validator shared by direct commands, AI planner `visit`, and MCP `blueski_visit`.
    static func validateHTTPS(_ raw:String, allowAppTLD:Bool = false) -> URL? {
        let trimmed = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty,!trimmed.contains(where:{$0.isWhitespace || $0.isNewline}),!trimmed.contains("\\"),trimmed.count <= 2048 else {return nil}
        let full = trimmed.lowercased().hasPrefix("https://") ? trimmed : "https://"+trimmed
        guard let c = URLComponents(string:full),c.scheme?.lowercased()=="https",
              c.user == nil,c.password == nil,c.port == nil,
              let host = c.host,host.count <= 253,host == c.percentEncodedHost,
              domain.firstMatch(in:host,range:NSRange(host.startIndex...,in:host)) != nil,
              !host.lowercased().hasSuffix(".local"),!host.lowercased().hasSuffix(".localhost"),
              (!host.lowercased().hasSuffix(".app") || allowAppTLD),
              let url = c.url else {return nil}
        return url
    }

    private static func resolve(_ text:String,explicitBrowser:Bool)->URL? {
        let q = text.lowercased()
        if let site = sites[q], explicitBrowser || !["chatgpt","chat gpt","google drive","google calendar","claude"].contains(q) {
            return URL(string:"https://"+site+"/")
        }
        let raw = spokenDot.stringByReplacingMatches(in:text,range:NSRange(text.startIndex...,in:text),withTemplate:".")
        return validateHTTPS(raw, allowAppTLD:explicitBrowser)
    }

    static func parse(_ raw:String,afterReddit:Bool = false,currentHost:String? = nil)->Visit? {
        var rest = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !rest.isEmpty,rest.count <= 2200 else {return nil}
        let edge = CharacterSet(charactersIn:" .,!?")
        rest = rest.trimmingCharacters(in:edge)
        func consume(_ prefix:String)->Bool {
            guard rest.lowercased().hasPrefix(prefix) else {return false}
            rest = String(rest.dropFirst(prefix.count)).trimmingCharacters(in:.whitespaces)
            return true
        }
        for polite in ["could you please ","can you please ","would you please ","please ","could you ","can you ","would you "] where consume(polite) {break}
        var selected:String?
        var tab = false
        if let name = names.first(where:{rest.lowercased().hasPrefix("in "+$0+", ") || rest.lowercased().hasPrefix("in "+$0+" ")}) {
            selected = browsers[name]
            rest = String(rest.dropFirst(3+name.count)).trimmingCharacters(in:edge)
        }
        if let searchVisit = parseSearch(rest, browser:selected) {
            return searchVisit
        }
        guard ["open up ","open ","launch ","go to ","navigate to ","visit ","take me to ","pull up ","load "].contains(where:consume) else {return nil}
        if selected == nil, let browser = names.first(where:{rest.lowercased().hasPrefix($0+" and ")}) {
            selected = browsers[browser]
            rest = String(rest.dropFirst(browser.count+5))
            for verb in ["open up ","open ","go to ","navigate to ","visit ","load ","take me to "] where consume(verb) {break}
        }
        if consume("a new tab and go to ") || consume("a new tab and open ") || consume("a new tab for ") || consume("a new tab with ") || consume("a new tab to ") {tab = true}
        if rest.lowercased().hasSuffix(" please") {rest = String(rest.dropLast(7)).trimmingCharacters(in:edge)}
        for _ in 0..<2 {
            let lower = rest.lowercased()
            if !tab,let suffix = tabPhrases.first(where:lower.hasSuffix) {
                rest = String(rest.dropLast(suffix.count)).trimmingCharacters(in:edge)
                tab = true;continue
            }
            if selected == nil,let suffix = browserSuffixes.first(where:{lower.hasSuffix($0.0)}) {
                selected = suffix.1;rest = String(rest.dropLast(suffix.0.count)).trimmingCharacters(in:edge)
                continue
            }
            break
        }
        if rest.lowercased().hasPrefix("the ") && sites[String(rest.dropFirst(4)).lowercased()] != nil {rest = String(rest.dropFirst(4))}
        let effectiveHost = currentHost ?? (afterReddit ? "www.reddit.com" : nil)
        if (rest.lowercased() != "messages" || selected != nil), let sectionURL = siteSection(rest, currentHost:effectiveHost) {
            return Visit(browser:selected, url:sectionURL)
        }
        guard let url = resolve(rest,explicitBrowser:tab || selected != nil) else {return nil}
        return Visit(browser:selected,url:url)
    }
    private static let browserSuffixes:[(String,String)] = browsers.flatMap{ name,value in
        [" in "," on "," using "," with "," in my "," on my "," using my "].map{($0+name,value)}
    }.sorted{$0.0.count>$1.0.count}

    /// Tier-0 instant direct web searches (<50 ms, zero LLM round-trip).
    static func parseSearch(_ raw:String, browser:String?) -> Visit? {
        var text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        var selected = browser
        for suffix in browserSuffixes where text.lowercased().hasSuffix(suffix.0) {
            if selected == nil {selected = suffix.1}
            text = String(text.dropLast(suffix.0.count)).trimmingCharacters(in:.whitespacesAndNewlines)
            break
        }
        let lower = text.lowercased()
        let routes:[(prefix:String, base:String, param:String)] = [
            ("search youtube for ", "https://www.youtube.com/results", "search_query"),
            ("youtube search ", "https://www.youtube.com/results", "search_query"),
            ("search reddit for ", "https://www.reddit.com/search/", "q"),
            ("reddit search ", "https://www.reddit.com/search/", "q"),
            ("search wikipedia for ", "https://en.wikipedia.org/w/index.php", "search"),
            ("wikipedia search ", "https://en.wikipedia.org/w/index.php", "search"),
            ("search github for ", "https://github.com/search", "q"),
            ("github search ", "https://github.com/search", "q"),
            ("search google for ", "https://www.google.com/search", "q"),
            ("google search ", "https://www.google.com/search", "q"),
            ("google ", "https://www.google.com/search", "q")
        ]
        for r in routes where lower.hasPrefix(r.prefix) {
            let query = String(text.dropFirst(r.prefix.count)).trimmingCharacters(in:.whitespacesAndNewlines)
            guard !query.isEmpty, query.count <= 250,
                  var comps = URLComponents(string:r.base) else {return nil}
            comps.queryItems = [URLQueryItem(name:r.param, value:query)]
            if let url = comps.url {return Visit(browser:selected, url:url)}
        }
        return nil
    }
}

/// Retains a short-lived host navigation hint across consecutive utterances.
/// No account data, URLs with queries, screenshots, or chat contents are retained.
struct RecentSite {
    private var host:String?
    private var recordedAt:TimeInterval?
    private var browserPID:Int32?

    mutating func record(_ url:URL,pid:Int32,now:TimeInterval) {
        guard let h = url.host?.lowercased(), !h.isEmpty else {
            self = RecentSite()
            return
        }
        host = h; recordedAt = now; browserPID = pid
    }
    func activeHost(pid:Int32?, now:TimeInterval) -> String? {
        guard let last = recordedAt, let h = host, let pid, pid == browserPID else {return nil}
        guard now >= last && now - last <= 90 else {return nil}
        return h
    }
    func isReddit(pid:Int32?,now:TimeInterval)->Bool {
        guard let h = activeHost(pid:pid, now:now) else {return false}
        return Visit.isRedditHost(h)
    }
}

extension Visit {
    static func isRedditHost(_ host:String) -> Bool {
        ["reddit.com","www.reddit.com","old.reddit.com","chat.reddit.com"].contains(host.lowercased())
    }
    static func redditChat(_ destination:String,afterReddit:Bool)->Bool {
        siteSection(destination, currentHost:afterReddit ? "www.reddit.com" : nil)?.absoluteString == "https://www.reddit.com/chat/"
    }

    /// Resolve explicit or contextual sub-sections on popular web apps (Reddit, GitHub, YouTube, Gmail, X).
    static func siteSection(_ destination:String, currentHost:String?) -> URL? {
        var q = destination.lowercased().split(whereSeparator:{$0.isWhitespace}).joined(separator:" ")
        if q.hasPrefix("my ") {q = String(q.dropFirst(3))}
        if q.hasPrefix("the ") {q = String(q.dropFirst(4))}

        let siteAliases:[(site:String, suffixes:[String], prefixes:[String])] = [
            ("reddit", [" on reddit"," in reddit"," on reddit.com"," in reddit.com"], ["reddit ","reddit’s ","reddit's "]),
            ("github", [" on github"," in github"," on github.com"," in github.com"], ["github ","github’s ","github's "]),
            ("youtube", [" on youtube"," in youtube"," on youtube.com"," in youtube.com"], ["youtube ","youtube’s ","youtube's "]),
            ("gmail", [" on gmail"," in gmail"," in mail"," on mail.google.com"], ["gmail ","gmail’s ","gmail's "]),
            ("x", [" on x"," in x"," on twitter"," in twitter"," on x.com"], ["twitter ","x "])
        ]

        var matchedSite:String? = nil
        for entry in siteAliases {
            if let suffix = entry.suffixes.first(where:{q.hasSuffix($0)}) {
                q = String(q.dropLast(suffix.count))
                matchedSite = entry.site
                break
            }
            if let prefix = entry.prefixes.first(where:{q.hasPrefix($0)}) {
                q = String(q.dropFirst(prefix.count))
                matchedSite = entry.site
                break
            }
        }
        // Reject explicit references to another site like "on another site"
        if matchedSite == nil && (q.contains(" on ") || q.contains(" in ")) {return nil}

        if matchedSite == nil, let h = currentHost?.lowercased() {
            if isRedditHost(h) {matchedSite = "reddit"}
            else if h == "github.com" || h.hasSuffix(".github.com") {matchedSite = "github"}
            else if h == "youtube.com" || h.hasSuffix(".youtube.com") {matchedSite = "youtube"}
            else if h == "mail.google.com" {matchedSite = "gmail"}
            else if h == "x.com" || h == "twitter.com" || h == "www.twitter.com" {matchedSite = "x"}
        }
        guard let site = matchedSite else {return nil}

        switch site {
        case "reddit":
            if ["messages","chat","chats","direct messages","dms","private messages"].contains(q) {
                return URL(string:"https://www.reddit.com/chat/")
            }
            if ["inbox","notifications","alerts"].contains(q) {
                return URL(string:"https://www.reddit.com/notifications")
            }
            if ["settings","preferences"].contains(q) {
                return URL(string:"https://www.reddit.com/settings/")
            }
            if ["popular"].contains(q) {
                return URL(string:"https://www.reddit.com/r/popular/")
            }
        case "github":
            if ["notifications","inbox"].contains(q) {return URL(string:"https://github.com/notifications")}
            if ["pull requests","pulls","prs"].contains(q) {return URL(string:"https://github.com/pulls")}
            if ["issues"].contains(q) {return URL(string:"https://github.com/issues")}
            if ["settings"].contains(q) {return URL(string:"https://github.com/settings/profile")}
            if ["stars","starred","starred repos"].contains(q) {return URL(string:"https://github.com/stars")}
        case "youtube":
            if ["subscriptions","subs"].contains(q) {return URL(string:"https://www.youtube.com/feed/subscriptions")}
            if ["history","watch history"].contains(q) {return URL(string:"https://www.youtube.com/feed/history")}
            if ["watch later"].contains(q) {return URL(string:"https://www.youtube.com/playlist?list=WL")}
            if ["liked videos","likes"].contains(q) {return URL(string:"https://www.youtube.com/playlist?list=LL")}
            if ["library","you"].contains(q) {return URL(string:"https://www.youtube.com/feed/you")}
        case "gmail":
            if ["inbox"].contains(q) {return URL(string:"https://mail.google.com/mail/u/0/#inbox")}
            if ["sent","sent mail","sent messages"].contains(q) {return URL(string:"https://mail.google.com/mail/u/0/#sent")}
            if ["drafts"].contains(q) {return URL(string:"https://mail.google.com/mail/u/0/#drafts")}
            if ["starred"].contains(q) {return URL(string:"https://mail.google.com/mail/u/0/#starred")}
            if ["compose","new email","new message"].contains(q) {return URL(string:"https://mail.google.com/mail/u/0/#inbox?compose=new")}
        case "x":
            if ["messages","dms","direct messages","chat"].contains(q) {return URL(string:"https://x.com/messages")}
            if ["notifications"].contains(q) {return URL(string:"https://x.com/notifications")}
            if ["bookmarks"].contains(q) {return URL(string:"https://x.com/i/bookmarks")}
            if ["home","feed"].contains(q) {return URL(string:"https://x.com/home")}
        default:break
        }
        return nil
    }
}

enum PageInteraction {
    static func query(_ request:String) -> String? {
        let text = request.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let prefix = text.range(of:#"(?i)^(?:(?:can you|could you|please)\s+)*search\s+(?:for\s+)?"#,options:.regularExpression) else {return nil}
        let q = String(text[prefix.upperBound...])
        guard Visit.parseSearch(text,browser:nil) == nil, !q.isEmpty, q.count <= 250, q.rangeOfCharacter(from:.controlCharacters) == nil,
              q.range(of:#"(?i)^(?:(?:the )?(?:web|internet|page)|for)(?:\s|$)|\b(?:new|another|separate)\s+(?:tab|window)\b|\b(?:on|using)\s+\S+$"#,options:.regularExpression) == nil else {return nil}
        return q
    }

    static func unique<T>(_ candidates:[T]) -> T? {
        candidates.count == 1 ? candidates.first : nil
    }

    static func isSearchInput(web:Bool,role:String,subrole:String,label:String) -> Bool {
        guard web, ["AXSearchField","AXTextField","AXComboBox"].contains(role),subrole != "AXSecureTextField" else {return false}
        return role == "AXSearchField" || subrole == "AXSearchField" ||
            label.range(of:#"(?i)\bsearch\b"#,options:.regularExpression) != nil
    }

    static func scrollPoint(window:CGRect, pointer:CGPoint, browser:Bool, webBounds:CGRect?) -> CGPoint {
        if !browser {
            return window.contains(pointer) ? pointer : CGPoint(x:window.midX, y:window.midY)
        }
        let visible = window.intersection(webBounds ?? window)
        let rect = visible.isEmpty ? window : visible
        if let webBounds {
            let content = window.intersection(webBounds)
            if !content.isEmpty && content.contains(pointer) {
                return pointer
            }
        }
        return CGPoint(x:rect.midX, y:rect.midY)
    }
}
