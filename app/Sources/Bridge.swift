import AppKit
import Darwin

struct BridgeRequest:Codable {
    let client:String
    let tool:String
    let value:String

    static func parseClickXY(_ value:String) -> (NormalizedPoint, MouseButtonKind, Int)? {
        let parts = value.split(separator:",")
        guard parts.count == 4,
              let x = Int(parts[0]), let y = Int(parts[1]),
              let pt = NormalizedPoint(x:x, y:y),
              let btn = MouseButtonKind(rawValue:String(parts[2])),
              let clicks = Int(parts[3]), (1...2).contains(clicks) else {return nil}
        return (pt, btn, clicks)
    }

    static func parseVisit(_ value:String) -> (String?, URL)? {
        if let sep = value.firstIndex(of:"|") {
            let rawBrowser = String(value[..<sep]).trimmingCharacters(in:.whitespaces)
            let rawURL = String(value[value.index(after:sep)...])
            guard !rawBrowser.isEmpty, !rawBrowser.contains("/"), !rawBrowser.contains(":"),
                  let browser = Visit.browserName(rawBrowser),
                  let url = Visit.validateHTTPS(rawURL) else {return nil}
            return (browser, url)
        }
        guard let url = Visit.validateHTTPS(value) else {return nil}
        return (nil, url)
    }

    func allowed(in mode:ExecutionMode) -> Bool {
        switch tool {
        case "blueski_page", "blueski_controls", "blueski_snapshot", "blueski_read",
             "blueski_point", "blueski_wait_for_change": return true
        default: return mode.allowsChanges
        }
    }

    var description:String? {
        let maxLen = tool == "blueski_type" ? 1200 : (tool == "blueski_visit" ? 1096 : 120)
        guard client.count <= 48,client.allSatisfy({$0.isASCII && ($0.isLetter || $0.isNumber || " .-_".contains($0))}),
              value.count <= maxLen,
              value.unicodeScalars.allSatisfy({!CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) && !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)}) else {return nil}
        switch tool {
        case "blueski_point" where NormalizedPoint.parse(value) != nil:return "Circle "+value+" without clicking"
        case "blueski_wait_for_change" where value.isEmpty:return "Compare this window locally for up to two seconds and share only change bounds and timing"
        case "blueski_page" where value.isEmpty:return "Share the active app name, window title, focused role, and browser URL"
        case "blueski_controls" where value.isEmpty:return "Share the current app name and control labels with coordinates"
        case "blueski_read" where value.isEmpty:return "Share the recognized text of this window"
        case "blueski_snapshot" where value.isEmpty:return "Share a screenshot of this entire window, including obscured content"
        case "blueski_open" where !value.isEmpty && !value.contains("/") && !value.contains(":"):return "Open the app “"+value+"”"
        case "blueski_visit":
            guard let (browser, url) = Self.parseVisit(value) else {return nil}
            return "Open "+url.absoluteString+(browser.map{" in "+$0} ?? " in your browser")
        case "blueski_click" where !value.isEmpty:return "Press the control named “"+value+"”"
        case "blueski_click_xy":
            guard let (pt, btn, clicks) = Self.parseClickXY(value) else {return nil}
            let verb = btn == .right ? "Right-click" : (clicks == 2 ? "Double-click" : "Click")
            return "\(verb) at normalized coordinates (\(pt.formatted))"
        case "blueski_drag":
            guard let spec = Command.parseDragSpec(value) else {return nil}
            let modTag = spec.modifiers.isEmpty ? "" : " holding \(spec.modifiers.joined(separator:"+"))"
            return "Drag\(modTag) from (\(spec.from.formatted)) to (\(spec.to.formatted))"
        case "blueski_type" where !value.isEmpty:return "Insert this literal text in the focused field: "+value
        case "blueski_key":
            guard let key = Shortcut.parse(value) else {return nil}
            if case .deny = SafetyGuard.shortcutDecision(key) {return nil}
            return "Send the shortcut "+key.name
        case "blueski_scroll" where ["up","down"].contains(value):return "Scroll "+value
        default:return nil
        }
    }
}

final class AgentConnection: @unchecked Sendable {
    let fd:Int32
    let request:BridgeRequest
    init(_ fd:Int32,request:BridgeRequest){self.fd = fd;self.request = request}
    var connected:Bool {
        var b:UInt8 = 0
        let n = recv(fd,&b,1,MSG_PEEK | MSG_DONTWAIT)
        return n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
    }
    func finish(_ message:String,ok:Bool = false,image:String? = nil) {
        var result:[String:Any] = ["text":message,"ok":ok]
        if let image {result["image"] = image}
        guard var data = try? JSONSerialization.data(withJSONObject:result) else {return}
        data.append(10)
        let bytes = data
        DispatchQueue.global(qos:.userInitiated).async { [self] in
            bytes.withUnsafeBytes {buf in
                var offset = 0
                while offset < buf.count {
                    let n = Darwin.send(fd,buf.baseAddress!.advanced(by:offset),buf.count-offset,0)
                    if n <= 0 {break}
                    offset += n
                }
            }
            shutdown(fd,SHUT_RDWR)
        }
    }
    deinit {Darwin.close(fd)}
}

// Only local processes belonging to this user can ask. Every operation still needs approval.
final class AgentSocket {
    var source:DispatchSourceRead?
    private let queue = DispatchQueue(label:"local.blueski.agent")
    let path:String
    init(home:String = NSHomeDirectory()){path = home+"/Library/Application Support/Blueski/agent.sock"}
    func stop() {if let source {source.cancel();self.source = nil;unlink(path)}}
    deinit {stop()}
    func start(onRequest:@escaping @MainActor(AgentConnection)->Void) throws {
        if source != nil {return}
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var statbuf = stat()
        guard lstat(dir,&statbuf) == 0,statbuf.st_uid == getuid(),(statbuf.st_mode & S_IFMT) == S_IFDIR,chmod(dir,0o700)==0 else {throw InputFailure.unavailable}
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        addr.sun_len = UInt8(size)
        guard path.utf8.count < MemoryLayout.size(ofValue:addr.sun_path) else {throw InputFailure.unavailable}
        withUnsafeMutableBytes(of:&addr.sun_path){$0.copyBytes(from:path.utf8)}
        let server = socket(AF_UNIX,SOCK_STREAM,0)
        guard server >= 0 else {throw InputFailure.unavailable}
        var bound = false
        defer {if !bound {Darwin.close(server)}}
        try withUnsafePointer(to:&addr){ raw in
            try raw.withMemoryRebound(to:sockaddr.self,capacity:1) {ptr in
                if lstat(path,&statbuf) == 0 {
                    guard (statbuf.st_mode & S_IFMT) == S_IFSOCK,statbuf.st_uid == getuid() else {throw InputFailure.unavailable}
                    let check = socket(AF_UNIX,SOCK_STREAM,0)
                    defer {Darwin.close(check)}
                    guard connect(check,ptr,size) < 0,errno == ECONNREFUSED else {throw InputFailure.unavailable}
                    unlink(path)
                }
                guard bind(server,ptr,size)==0, chmod(path,0o600)==0,listen(server,8)==0 else {throw InputFailure.unavailable}
            }
        }
        bound = true
        _ = fcntl(server,F_SETFL,O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor:server,queue:queue)
        src.setCancelHandler {Darwin.close(server)}
        src.setEventHandler {
            let client = accept(server,nil,nil)
            guard client >= 0 else {return}
            DispatchQueue.global(qos:.utility).async {
                var uid:uid_t = 0,gid:gid_t = 0
                guard getpeereid(client,&uid,&gid)==0,uid == getuid() else {Darwin.close(client);return}
                _ = fcntl(client,F_SETFL,0)
                var one:Int32 = 1,timeout = timeval(tv_sec:2,tv_usec:0)
                setsockopt(client,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout<Int32>.size))
                setsockopt(client,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
                setsockopt(client,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
                var buffer = [UInt8](repeating:0,count:2048),data = Data()
                while data.count <= 16384 {
                    let n = Darwin.read(client,&buffer,buffer.count)
                    if n <= 0 {break}
                    data.append(contentsOf:buffer.prefix(n))
                    if data.last == 10 {
                        guard let req = try? JSONDecoder().decode(BridgeRequest.self,from:data), req.description != nil else {break}
                        let channel = AgentConnection(client,request:req)
                        Task { @MainActor in onRequest(channel) }
                        return
                    }
                }
                Darwin.close(client)
            }
        }
        source = src;src.resume()
    }
}

@MainActor extension Session {
    func setAgents(_ enable:Bool) {
        if !enable {
            declineAgent();socket.stop();agents = false
        } else {
            do {
                try socket.start { [weak self] connection in self?.offer(connection) }
                agents = true
            } catch {
                // A second launch must not turn off the bridge on the next launch.
                agents = false
                status = "Couldn’t open the local bridge. Quit duplicate copies of Blueski and retry in Settings → Privacy."
                return
            }
        }
        UserDefaults.standard.set(enable,forKey:"agentsEnabled")
    }
    func offer(_ connection:AgentConnection) {
        guard connection.connected else {return}
        guard agents,!busy,!handsFree,pending == nil,channel == nil,!settingsOpen else {connection.finish("Blueski is busy or paused. Ask the user to retry.");return}
        refresh()
        guard let app = target,app.isActive else {connection.finish("No frontmost application.");return}
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        if trusted {enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)}
        let window:AXUIElement? = trusted ? attr(root,"AXFocusedWindow"):nil
        let expected = window.map{InputTarget(pid:pid,window:$0)}
        let windowID = WindowReader.firstWindow(pid)
        let request = connection.request
        guard request.allowed(in:executionMode) else {
            connection.finish("Guide and Dry-run block desktop changes. Use blueski_point to guide.")
            return
        }
        channel = connection
        agentAction = { [weak self,weak connection] in
            guard let self,let connection,connection.connected,app.isActive,app.processIdentifier == self.target?.processIdentifier else {throw InputFailure.changed}
            guard request.allowed(in:self.executionMode) else {throw AgentError.invalid}
            if request.tool == "blueski_open" {
                guard let url = appURL(request.value) else {throw AgentError.invalid}
                self.ownLaunch = true;defer {self.ownLaunch = false}
                let opened = try await NSWorkspace.shared.openApplication(at:url,configuration:.init())
                self.target = opened
                return ("Launched "+request.value,nil)
            }
            if request.tool == "blueski_visit" {
                guard let (browser, url) = BridgeRequest.parseVisit(request.value) else {throw AgentError.invalid}
                let requested = browser ?? Visit.browserName(self.name) ?? "browser"
                guard let application = appURL(requested) else {throw AgentError.invalid}
                self.ownLaunch = true;defer {self.ownLaunch = false}
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                config.createsNewApplicationInstance = false
                let opened = try await NSWorkspace.shared.open([url],withApplicationAt:application,configuration:config)
                self.target = opened
                self.activeHost = url.host ?? ""
                self.recentSite.record(url,pid:opened.processIdentifier,now:ProcessInfo.processInfo.systemUptime)
                return ("Opened \(url.absoluteString) in \(opened.localizedName ?? requested)",nil)
            }
            guard WindowReader.firstWindow(pid) == windowID else {throw InputFailure.changed}
            if ["blueski_read","blueski_snapshot"].contains(request.tool) {
                guard self.canShareWindow(app), windowID != nil else {throw AgentError.noWindow}
                let picture = try await WindowReader.capture(pid,maxEdge:1600)
                guard self.canShareWindow(app),windowID == WindowReader.firstWindow(pid) else {throw InputFailure.changed}
                if request.tool == "blueski_read" {
                    let text = try await Task.detached{try WindowReader.recognize(picture)}.value
                    guard self.canShareWindow(app),windowID == WindowReader.firstWindow(pid) else {throw InputFailure.changed}
                    return (String(text.prefix(16000)),nil)
                }
                guard let jpeg = NSBitmapImageRep(cgImage:picture).representation(using:.jpeg,properties:[.compressionFactor:0.78]),jpeg.count <= 4000000 else {throw InputFailure.unavailable}
                return ("Image",jpeg.base64EncodedString())
            }
            guard self.trusted else {throw InputFailure.permission}
            guard let expected,self.current(expected.window) else {throw InputFailure.changed}
            switch request.tool {
            case "blueski_point":
                guard let pt = NormalizedPoint.parse(request.value), let bounds = frameOf(expected.window) else {throw AgentError.invalid}
                self.marks.drawCircle(normX:pt.x, normY:pt.y, normR:38, text:nil, in:bounds)
                return ("Circled target without clicking.",nil)
            case "blueski_wait_for_change":
                @MainActor func permitted() -> Bool {
                    !Task.isCancelled && connection.connected && self.channel === connection &&
                    windowID != nil && WindowReader.firstWindow(pid) == windowID &&
                    self.current(expected.window) && self.canShareWindow(app)
                }
                guard permitted() else {throw InputFailure.unavailable}
                let first = try await WindowReader.capture(pid,maxEdge:640)
                guard permitted(), let grid = FrameGate.sample(first) else {throw InputFailure.changed}
                let result = await FrameGate.waitForReaction(pid:pid,beforeImage:nil,beforeGrid:grid,maxWaitMs:2000,maxEdge:640)
                guard permitted(), result.image != nil else {throw InputFailure.changed}
                return ((result.change?.summary ?? "No visible change detected") + " in \(result.waitMs) ms",nil)
            case "blueski_page":
                guard !self.privateSession else {throw InputFailure.unavailable}
                let page = await Task.detached {BrowserContext.inspect(app:app, window:expected.window)}.value
                let field:AXUIElement? = attr(root,"AXFocusedUIElement")
                let role:String = field.flatMap{attr($0,"AXRole")} ?? "none"
                let secure = role == "AXSecureTextField" || field.flatMap{attr($0,"AXSubrole") as String?} == "AXSecureTextField"
                let urlText = page.url?.absoluteString ?? "none"
                return ("App: \(self.name)\nTitle: \(page.title)\nURL: \(urlText)\nFocus: \(secure ? "secure" : role)", nil)
            case "blueski_controls","blueski_click":
                if request.tool == "blueski_controls" {
                    guard !self.privateSession else {throw InputFailure.unavailable}
                }
                let list = await Task.detached{scan(expected.window)}.value
                guard self.current(expected.window),connection.connected,!Task.isCancelled else {throw InputFailure.changed}
                if request.tool == "blueski_controls" {
                    let lines = list.enumerated().map{"\($0.offset+1) \($0.element.label) @(\($0.element.normX),\($0.element.normY))"}
                    return (self.name+"\n"+lines.joined(separator:"\n"),nil)
                }
                let hits = list.filter{$0.label.caseInsensitiveCompare(request.value) == .orderedSame}
                guard hits.count == 1 else {throw AgentError.badTarget}
                return (try expected.press(hits[0]),nil)
            case "blueski_click_xy":
                guard let (pt, btn, clicks) = BridgeRequest.parseClickXY(request.value) else {throw AgentError.invalid}
                if let rect = frameOf(expected.window) {
                    let screenPt = pt.screenPoint(in:rect)
                    if case .deny = self.inspectPointSafety(at:screenPt, normPt:pt, pid:pid) {
                        throw InputFailure.secure
                    }
                }
                let actual = try expected.clickNormalized(pt, button:btn, clicks:clicks)
                self.marks.flash(at:actual)
                return ("Clicked (\(pt.formatted))",nil)
            case "blueski_drag":
                guard let spec = Command.parseDragSpec(request.value) else {throw AgentError.invalid}
                if let rect = frameOf(expected.window) {
                    if case .deny = self.inspectPointSafety(at:spec.from.screenPoint(in:rect), normPt:spec.from, pid:pid) {
                        throw InputFailure.secure
                    }
                    if case .deny = self.inspectPointSafety(at:spec.to.screenPoint(in:rect), normPt:spec.to, pid:pid) {
                        throw InputFailure.secure
                    }
                }
                let beforeGrid:[UInt8]? = (self.visionEnabled && self.canShareWindow(app))
                    ? (try? await WindowReader.capture(pid, maxEdge:640)).flatMap {FrameGate.sample($0)}
                    : nil
                _ = try await expected.dragNormalized(from:spec.from, to:spec.to, modifiers:spec.modifiers)
                let modTag = spec.modifiers.isEmpty ? "" : " (\(spec.modifiers.joined(separator:"+")))"
                var detail = "Dragged\(modTag) (\(spec.from.formatted)) → (\(spec.to.formatted))"
                if let beforeGrid, self.canShareWindow(app) {
                    let rx = await FrameGate.waitForReaction(pid:pid, beforeImage:nil, beforeGrid:beforeGrid, maxWaitMs:260, maxEdge:640)
                    detail += " · " + (rx.change?.summary ?? "No visible canvas change detected")
                }
                return (detail, nil)
            case "blueski_type":
                return (try await expected.type(request.value, allowWebArea:BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:self.name)),nil)
            case "blueski_key":
                guard let key = Shortcut.parse(request.value) else {throw AgentError.invalid}
                if !self.unleashed, case .deny = SafetyGuard.evaluate(shortcut:key, unleashed:false) {
                    throw InputFailure.secure
                }
                try expected.shortcut(key);return ("Shortcut sent.",nil)
            case "blueski_scroll":
                guard let rect = frameOf(expected.window) else {throw AgentError.noWindow}
                try expected.scroll(request.value == "up" ? -420:420,at:CGPoint(x:rect.midX,y:rect.midY));return ("Scroll sent.",nil)
            default:throw AgentError.invalid
            }
        }
        showAgent?()
        agentTimer = Task { [weak connection] in
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds:500_000_000)
                guard !Task.isCancelled,let connection,channel === connection else {return}
                if !connection.connected {break}
            }
            if !Task.isCancelled {declineAgent()}
        }
    }
    func declineAgent(){
        agentTimer?.cancel();agentTimer = nil
        channel?.finish("Declined or expired.");channel = nil;agentAction = nil
    }
    func allowAgent(){
        guard let c = channel,let act = agentAction,!busy else {return}
        busy = true;agentTimer?.cancel();agentAction = nil
        returning = true;movePanel?(true)
        run = Task {
            defer {if channel === c {channel = nil;busy = false;restorePanel()}}
            do {
                try await Task.sleep(nanoseconds:90_000_000)
                let (message,image) = try await act()
                guard channel === c,!Task.isCancelled else {return}
                c.finish(message,ok:true,image:image)
                status = "Completed one approved agent request."
            } catch {
                if channel === c {status = SecretRedactor.redact(error.localizedDescription);c.finish(status)}
            }
        }
    }
}
