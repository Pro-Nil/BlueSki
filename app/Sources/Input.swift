import AppKit
import ApplicationServices

enum InputFailure: LocalizedError {
    case changed, permission, unsupported, outside, occluded, unavailable, secure, uncertain, userTakeover
    var errorDescription:String? {
        switch self {
        case .changed:return "The window or selection changed. Refocus it and retry."
        case .permission:return "Enable Accessibility for this copy of Blueski and retry."
        case .unsupported:return "Focus an editable field in the target app before typing."
        case .outside:return "Move the pointer over the target window and submit with Return."
        case .occluded:return "Blocked by another app’s window covering that spot."
        case .unavailable:return "macOS couldn’t create this input event."
        case .secure:return "Blueski won’t type into a password field."
        case .uncertain:return "The app didn’t acknowledge the action. Check it before retrying."
        case .userTakeover:return "Paused · You took control."
        }
    }
}

/// User-takeover protection (inspired by OpenSky input-guard.js): detects if the user physically
/// grabbed the mouse or started typing during an autonomous multi-step loop so Blueski immediately yields.
struct InputGuard: Sendable {
    var expectedCursor:CGPoint
    var tolerance:CGFloat
    var lastOwnActionAt:TimeInterval

    init(cursor:CGPoint = CGEvent(source:nil)?.location ?? .zero, tolerance:CGFloat = 14) {
        self.expectedCursor = cursor
        self.tolerance = tolerance
        self.lastOwnActionAt = ProcessInfo.processInfo.systemUptime
    }

    static func movedDuringAction(expected:CGPoint, current:CGPoint, tolerance:CGFloat = 14) -> Bool {
        hypot(current.x - expected.x, current.y - expected.y) > tolerance
    }

    mutating func noteOwnPointer(_ point:CGPoint) {
        expectedCursor = point
        lastOwnActionAt = ProcessInfo.processInfo.systemUptime
    }

    mutating func noteOwnKeyboard() {
        lastOwnActionAt = ProcessInfo.processInfo.systemUptime
    }

    func checkTakeover() throws {
        let nowCursor = CGEvent(source:nil)?.location ?? expectedCursor
        if Self.movedDuringAction(expected:expectedCursor, current:nowCursor, tolerance:tolerance) {
            throw InputFailure.userTakeover
        }
        if NSEvent.pressedMouseButtons != 0 {
            throw InputFailure.userTakeover
        }
        let elapsedSinceOwn = ProcessInfo.processInfo.systemUptime - lastOwnActionAt
        if elapsedSinceOwn > 0.35 {
            let sinceKey = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType:.keyDown)
            if sinceKey >= 0 && sinceKey < min(0.25, elapsedSinceOwn - 0.15) {
                throw InputFailure.userTakeover
            }
        }
    }
}

struct InputTarget: @unchecked Sendable {
    let pid:pid_t
    let root: AXUIElement
    let window: AXUIElement
    let field: AXUIElement?
    let background: Bool
    init(pid:pid_t, window:AXUIElement, background:Bool = false) {
        self.pid = pid
        self.background = background
        root = AXUIElementCreateApplication(pid)
        self.window = window
        field = attr(root,"AXFocusedUIElement")
    }
    func validate(fieldRequired:Bool = false) throws {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {throw InputFailure.permission}
        if !background {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let focused:AXUIElement = attr(root,"AXFocusedWindow"), CFEqual(window,focused) else {throw InputFailure.changed}
        }
        if fieldRequired {
            guard let field, let current:AXUIElement = attr(root,"AXFocusedUIElement"), CFEqual(field,current) else {throw InputFailure.changed}
            if isSecure(current) {throw InputFailure.secure}
        }
    }
    func isSecure(_ item:AXUIElement) -> Bool {
        (attr(item,"AXSubrole") as String?) == "AXSecureTextField" || (attr(item,"AXRole") as String?) == "AXSecureTextField"
    }
    func editable(allowWebArea:Bool = false) throws -> AXUIElement {
        guard let field else {throw InputFailure.unsupported}
        if isSecure(field) {throw InputFailure.secure}
        let role:String = attr(field,"AXRole") ?? ""
        let roleDesc:String = (attr(field,"AXRoleDescription") as String? ?? "").lowercased()
        let allowedRole = ["AXTextField","AXTextArea","AXComboBox","AXSearchField"].contains(role)
            || (allowWebArea && ["AXWebArea","AXGroup","AXStaticText","AXScrollArea","AXGenericElement","AXUnknown"].contains(role))
            || attr(field,"AXEditable") as Bool? == true
            || roleDesc.contains("text") || roleDesc.contains("search") || roleDesc.contains("edit") || roleDesc.contains("document")
        guard allowedRole else {throw InputFailure.unsupported}
        return field
    }
    func canTypeNow(allowWebArea:Bool = false) -> Bool {
        guard (try? validate(fieldRequired:true)) != nil else {return false}
        return (try? editable(allowWebArea:allowWebArea)) != nil
    }
    /// The address bar and browser UI are outside the document tree.
    func focusedDocument() throws -> AXUIElement {
        try validate(fieldRequired:true)
        var item:AXUIElement? = try editable(allowWebArea:true)
        for _ in 0..<24 {
            guard let node = item, !isSecure(node) else {break}
            let role:String = attr(node,"AXRole") ?? ""
            if role == "AXWebArea" {return node}
            if ["AXWindow","AXToolbar","AXMenu","AXMenuBar","AXDialog"].contains(role) {break}
            item = attr(node,"AXParent")
        }
        throw InputFailure.unsupported
    }

    /// Event-driven editors need individual keyDown/keyUp pairs, even if their
    /// hidden input accepts an Accessibility value assignment.
    @MainActor func typeCharacters(_ text:String, document:AXUIElement) async throws {
        var takeover = InputGuard()
        for character in text {
            try Task.checkCancellation()
            try takeover.checkTakeover()
            guard NSEvent.modifierFlags.intersection([.command,.control,.option]).isEmpty,
                  CFEqual(try focusedDocument(),document) else {throw InputFailure.changed}
            for event in try Events.character(character) { event.postToPid(pid) }
            takeover.noteOwnKeyboard()
            try await Task.sleep(nanoseconds:12_000_000)
        }
    }
    static func prefersWebAreaTyping(bundleID:String?, name:String) -> Bool {
        let bid = (bundleID ?? "").lowercased()
        let low = name.lowercased()
        let tokens = [
            "chrome","safari","firefox","brave","arc","edge","opera","vivaldi","chromium","zen","dia","comet","browser",
            "electron","vscode","visual studio code","cursor","antigravity","slack","discord","notion","whatsapp","telegram","obsidian","chatgpt","claude","figma","linear","zed","terminal","iterm","warp","ghostty","sublime","messenger"
        ]
        return tokens.contains {bid.contains($0) || low.contains($0)}
    }
    static func usesShiftReturnForNewline(bundleID:String?, name:String) -> Bool {
        let bid = (bundleID ?? "").lowercased()
        let low = name.lowercased()
        let chatTokens = ["whatsapp","messages","mobilesms","slack","discord","telegram","signal","chatgpt","messenger","teams"]
        return chatTokens.contains {bid.contains($0) || low.contains($0)}
    }
    /// Front-to-back window stack occlusion check:
    /// refuses HID clicks when another interactive app dialog/window sits on top of the target point,
    /// while ignoring non-interactive system overlays (e.g. Window Server, Screenshot, MenuBarAgent).
    func isOccluded(at point:CGPoint) -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let maxInteractiveLayer = Int(CGWindowLevelForKey(.floatingWindow))
        let ignoredOwners:Set<String> = ["Window Server","Screenshot","MenuBarAgent","Dock","ControlCenter","Wallpaper","Notification Center"]
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] else {
            return false
        }
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? pid_t,
                  let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let bDict = w[kCGWindowBounds as String] as? [String:CGFloat] else {continue}
            if owner == ownPID {continue}
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            if layer < 0 || layer > maxInteractiveLayer {continue}
            if let ownerName = w[kCGWindowOwnerName as String] as? String, ignoredOwners.contains(ownerName) {continue}
            let rect = CGRect(x:bDict["X"] ?? 0, y:bDict["Y"] ?? 0, width:bDict["Width"] ?? 0, height:bDict["Height"] ?? 0)
            guard rect.contains(point) else {continue}
            return owner != pid
        }
        return false
    }
    func contains(_ point:CGPoint) -> Bool {
        guard let bounds = frameOf(window),bounds.contains(point) else {return false}
        if background {return true}
        if isOccluded(at:point) {return false}
        var el:AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&el) == .success, let el else {return false}
        var owner:pid_t = 0
        guard AXUIElementGetPid(el,&owner) == .success,owner == pid else {return false}
        if let parent:AXUIElement = attr(el,"AXWindow") {return CFEqual(window,parent)}
        return CFEqual(el,window)
    }
    func click(_ point:CGPoint, button:MouseButtonKind = .left, clicks:Int = 1) throws {
        try validate()
        if background {
            // Background mode: act via app-targeted AX without moving the real mouse cursor or stealing focus!
            if let el = elementOrDeepest(at:point, in:root) {
                if isSecure(el) {throw InputFailure.secure}
                if button == .left && clicks == 1 {
                    let role:String = attr(el,"AXRole") ?? ""
                    if ["AXTextArea","AXTextField","AXComboBox","AXSearchField"].contains(role) {
                        if AXUIElementSetAttributeValue(el,"AXFocused" as CFString, kCFBooleanTrue) == .success {return}
                    }
                    if AXUIElementPerformAction(el,"AXPress" as CFString) == .success {return}
                }
            }
            let events = try Events.click(point, button:button.cgButton, clicks:clicks)
            for event in events {event.postToPid(pid)}
            return
        }
        if isOccluded(at:point) {throw InputFailure.occluded}
        guard contains(point) else {throw InputFailure.outside}
        var hitEl:AXUIElement?
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hitEl) == .success,
           let hitEl, isSecure(hitEl) {
            throw InputFailure.secure
        }
        let events = try Events.click(point, button:button.cgButton, clicks:clicks)
        for event in events {
            event.post(tap:.cghidEventTap)
        }
    }
    func clickNormalized(_ np:NormalizedPoint, button:MouseButtonKind = .left, clicks:Int = 1) throws -> CGPoint {
        try validate()
        guard let bounds = frameOf(window) else {throw InputFailure.changed}
        let point = np.screenPoint(in:bounds)
        try click(point, button:button, clicks:clicks)
        return point
    }
    func dragNormalized(from startNP:NormalizedPoint, to endNP:NormalizedPoint, modifiers:[String] = []) async throws -> (CGPoint, CGPoint) {
        try validate()
        guard let bounds = frameOf(window) else {throw InputFailure.changed}
        let p1 = startNP.screenPoint(in:bounds)
        let p2 = endNP.screenPoint(in:bounds)
        if !background {
            if isOccluded(at:p1) {throw InputFailure.occluded}
            guard contains(p1), bounds.contains(p2) else {throw InputFailure.outside}
            var hit1:AXUIElement?, hit2:AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p1.x), Float(p1.y), &hit1) == .success, let hit1, isSecure(hit1) {
                throw InputFailure.secure
            }
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p2.x), Float(p2.y), &hit2) == .success, let hit2, isSecure(hit2) {
                throw InputFailure.secure
            }
        } else {
            if let el1 = elementOrDeepest(at:p1, in:root), isSecure(el1) {throw InputFailure.secure}
            if let el2 = elementOrDeepest(at:p2, in:root), isSecure(el2) {throw InputFailure.secure}
        }
        let events = try Events.drag(from:p1, to:p2, steps:14, modifiers:modifiers)
        try await Events.dispatchDrag(events) { event in
            if background {event.postToPid(pid)} else {event.post(tap:.cghidEventTap)}
        }
        return (p1, p2)
    }
    func press(_ control:Control) throws -> String {
        try validate()
        guard labelOf(control.item) == control.label,let rect = frameOf(control.item),
              abs(rect.midX-control.frame.midX)<6,abs(rect.midY-control.frame.midY)<6 else {throw InputFailure.changed}
        if let owner:AXUIElement = attr(control.item,"AXWindow"),!CFEqual(owner,window) {throw InputFailure.changed}
        let role:String = attr(control.item,"AXRole") ?? ""
        if ["AXTextArea","AXTextField","AXComboBox","AXSearchField"].contains(role) {
            guard !isSecure(control.item) else {throw InputFailure.secure}
            if AXUIElementSetAttributeValue(control.item,"AXFocused" as CFString,kCFBooleanTrue) == .success {
                return "Focused "+control.label+"."
            }
        }
        let result = AXUIElementPerformAction(control.item,"AXPress" as CFString)
        if result == .success {return "Pressed "+control.label+"."}
        guard result == .actionUnsupported || result == .notImplemented else {throw InputFailure.uncertain}
        let point = CGPoint(x:rect.midX,y:rect.midY)
        try click(point)
        return "Sent a click to "+control.label+"."
    }
    func type(_ value:String, allowWebArea:Bool = false, useShiftReturn:Bool = false) async throws -> String {
        try validate(fieldRequired:true)
        let el = try editable(allowWebArea:allowWebArea)
        var writable:DarwinBoolean = false
        let role:String = attr(el,"AXRole") ?? ""
        if role != "AXWebArea", !value.contains(where:{$0.isNewline || $0 == "\t"}),
           AXUIElementIsAttributeSettable(el,"AXSelectedText" as CFString,&writable) == .success && writable.boolValue {
            let beforeVal:String? = attr(el,"AXValue")
            let result = AXUIElementSetAttributeValue(el,"AXSelectedText" as CFString,value as CFString)
            if result == .success {
                // Async settle wait (prevents duplicate insertion on Electron/Chromium contenteditable fields).
                if beforeVal != nil {
                    for _ in 0..<4 {
                        if let afterVal:String = attr(el,"AXValue"), afterVal != beforeVal {break}
                        try? await Task.sleep(nanoseconds:12_000_000)
                    }
                }
                return "Inserted text."
            }
            guard [.attributeUnsupported,.notImplemented,.illegalArgument].contains(result) else {throw InputFailure.uncertain}
        }
        try await postStreamingText(value, useShiftReturn:useShiftReturn)
        return "Typed text."
    }
    /// Real-time incremental diff patcher (< 3 ms per word) for live voice dictation & AI token streaming.
    func applyLiveDelta(backspaces:Int, insert:String, allowWebArea:Bool = true, useShiftReturn:Bool = false) async throws {
        guard backspaces > 0 || !insert.isEmpty else {return}
        try validate(fieldRequired:true)
        _ = try editable(allowWebArea:allowWebArea)
        let deletes = min(max(0, backspaces), 64)
        if deletes > 0 {
            for i in 0..<deletes {
                try Task.checkCancellation()
                try Events.keys(code:51,flags:[]).forEach{$0.postToPid(pid)}
                if i + 1 < deletes {
                    try await Task.sleep(nanoseconds:1_200_000)
                }
            }
            if !insert.isEmpty {
                try await Task.sleep(nanoseconds:2_000_000)
            }
        }
        if !insert.isEmpty {
            try await postStreamingText(insert, useShiftReturn:useShiftReturn)
        }
    }
    private func postStreamingText(_ value:String, useShiftReturn:Bool) async throws {
        var buffer = ""
        var chunkCount = 0
        func flushBuffer() async throws {
            guard !buffer.isEmpty else {return}
            for chunk in Events.chunks(buffer) {
                try Task.checkCancellation()
                if chunkCount > 0 && chunkCount % 12 == 0 {
                    try validate(fieldRequired:true)
                }
                try Events.keys(code:0,flags:[],text:chunk).forEach{$0.postToPid(pid)}
                chunkCount += 1
                if chunkCount > 1 {
                    try await Task.sleep(nanoseconds:1_500_000)
                }
            }
            buffer = ""
        }
        for char in value {
            if char == "\r" {continue}
            if char == "\n" {
                try await flushBuffer()
                try Task.checkCancellation()
                try Events.keys(code:36,flags:useShiftReturn ? .maskShift : []).forEach{$0.postToPid(pid)}
                try await Task.sleep(nanoseconds:3_000_000)
            } else if char == "\t" {
                try await flushBuffer()
                try Task.checkCancellation()
                try Events.keys(code:48,flags:[]).forEach{$0.postToPid(pid)}
                try await Task.sleep(nanoseconds:2_000_000)
            } else {
                buffer.append(char)
            }
        }
        try await flushBuffer()
    }
    func shortcut(_ shortcut:Shortcut) throws {
        try validate(fieldRequired:field != nil)
        // A review may stay open while focus changes. Never send a previously
        // unfocused shortcut into a newly focused field or another background window.
        if field == nil, let current:AXUIElement = attr(root,"AXFocusedUIElement") {
            throw isSecure(current) ? InputFailure.secure : InputFailure.changed
        }
        if background {
            guard let focused:AXUIElement = attr(root,"AXFocusedWindow"), CFEqual(window,focused) else {throw InputFailure.changed}
        }
        try Events.keys(code:shortcut.code,flags:Events.flags(shortcut)).forEach{$0.postToPid(pid)}
    }
    func scroll(_ amount:Int, at pointer:CGPoint) throws {
        try validate()
        guard let rect = frameOf(window) else {throw InputFailure.changed}
        // The assistant panel can cover the middle of a browser. Pick an exposed
        // point in the same window without sending multiple scroll events.
        let candidates = [pointer, CGPoint(x:rect.midX,y:rect.midY),
            CGPoint(x:rect.midX,y:rect.minY+rect.height*0.75),
            CGPoint(x:rect.minX+rect.width*0.72,y:rect.midY)]
        guard let location = candidates.first(where:contains) else {throw InputFailure.outside}
        let event = try Events.scroll(amount,at:location)
        event.postToPid(pid)
    }
}

enum Events {
    static func flags(_ shortcut:Shortcut) -> CGEventFlags {
        let map:[String:CGEventFlags] = ["cmd":.maskCommand,"shift":.maskShift,"alt":.maskAlternate,"ctrl":.maskControl]
        return shortcut.modifiers.reduce(CGEventFlags()){$0.union(map[$1] ?? [])}
    }
    static func keys(code:CGKeyCode,flags:CGEventFlags,text:String? = nil) throws -> [CGEvent] {
        try [true,false].map{ down in
            guard let e = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down) else {throw InputFailure.unavailable}
            e.flags = flags
            if let text {
                let units = Array(text.utf16)
                e.keyboardSetUnicodeString(stringLength:units.count,unicodeString:units)
            }
            return e
        }
    }
    static func character(_ ch:Character) throws -> [CGEvent] {
        let text = String(ch)
        guard text.utf16.count <= 16, !text.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains),
              !ch.isNewline else {throw InputFailure.unsupported}
        let lower = text.lowercased()
        let code = Shortcut.codes[ch == " " ? "space" : lower] ?? 0
        return try keys(code:code, flags:ch.isUppercase ? .maskShift : [], text:text)
    }

    static func chunks(_ value:String) -> [String] {
        var result:[String] = [], chunk = ""
        for char in value {
            if !chunk.isEmpty && chunk.utf16.count + String(char).utf16.count > 16 {result.append(chunk);chunk = ""}
            chunk.append(char)
        }
        if !chunk.isEmpty {result.append(chunk)}
        return result
    }
    static func click(_ point:CGPoint, button:CGMouseButton = .left, clicks:Int = 1) throws -> [CGEvent] {
        let count = max(1, min(clicks, 2))
        let downType:CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let upType:CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        var result:[CGEvent] = []
        for n in 1...count {
            for kind in [downType, upType] {
                guard let event = CGEvent(mouseEventSource:nil,mouseType:kind,mouseCursorPosition:point,mouseButton:button) else {throw InputFailure.unavailable}
                event.flags = []
                event.setIntegerValueField(.mouseEventClickState,value:Int64(n))
                result.append(event)
            }
        }
        return result
    }
    static func scroll(_ amount:Int,at point:CGPoint) throws -> CGEvent {
        guard let event = CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:1,wheel1:Int32(-amount),wheel2:0,wheel3:0) else {throw InputFailure.unavailable}
        event.location = point;event.flags = []
        return event
    }
    static let modifierKeyCodes:[String:CGKeyCode] = ["shift":56,"alt":58,"cmd":55,"ctrl":59]

    static func modifierFlags(_ names:[String]) -> CGEventFlags {
        let map:[String:CGEventFlags] = ["cmd":.maskCommand,"shift":.maskShift,"alt":.maskAlternate,"ctrl":.maskControl]
        return names.reduce(CGEventFlags()) {$0.union(map[$1] ?? [])}
    }

    /// Replay only the matching releases on cancellation, at the last point actually sent.
    static func dispatchDrag(_ events:[CGEvent], post:(CGEvent)->Void) async throws {
        guard let mouseUp = events.first(where:{$0.type == .leftMouseUp}) else {throw InputFailure.unavailable}
        var held = Set<Int64>()
        var lastPoint:CGPoint?
        defer {
            if let lastPoint {
                mouseUp.location = lastPoint
                post(mouseUp)
            }
            if !held.isEmpty {
                for release in events where release.type == .flagsChanged && release.flags.isEmpty {
                    if held.remove(release.getIntegerValueField(.keyboardEventKeycode)) != nil {post(release)}
                }
            }
        }
        for (index,event) in events.enumerated() {
            try Task.checkCancellation()
            switch event.type {
            case .leftMouseDown, .leftMouseDragged: lastPoint = event.location
            case .leftMouseUp: lastPoint = nil
            case .flagsChanged:
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                if event.flags.isEmpty {held.remove(code)} else {held.insert(code)}
            default: break
            }
            post(event)
            if index + 1 < events.count {try await Task.sleep(nanoseconds:10_000_000)}
        }
    }

    static func drag(from p1:CGPoint, to p2:CGPoint, steps:Int = 12, modifiers:[String] = []) throws -> [CGEvent] {
        let n = max(2, min(steps, 30))
        let flags = modifierFlags(modifiers)
        let modCodes = modifiers.compactMap {modifierKeyCodes[$0]}
        var out:[CGEvent] = []
        for code in modCodes {
            guard let kDown = CGEvent(keyboardEventSource:nil, virtualKey:code, keyDown:true) else {throw InputFailure.unavailable}
            kDown.flags = flags
            out.append(kDown)
        }
        guard let down = CGEvent(mouseEventSource:nil, mouseType:.leftMouseDown, mouseCursorPosition:p1, mouseButton:.left) else {throw InputFailure.unavailable}
        down.flags = flags
        out.append(down)
        for i in 1...n {
            let t = CGFloat(i) / CGFloat(n)
            let pt = CGPoint(x:p1.x + (p2.x - p1.x) * t, y:p1.y + (p2.y - p1.y) * t)
            guard let move = CGEvent(mouseEventSource:nil, mouseType:.leftMouseDragged, mouseCursorPosition:pt, mouseButton:.left) else {throw InputFailure.unavailable}
            move.flags = flags
            out.append(move)
        }
        guard let up = CGEvent(mouseEventSource:nil, mouseType:.leftMouseUp, mouseCursorPosition:p2, mouseButton:.left) else {throw InputFailure.unavailable}
        up.flags = flags
        out.append(up)
        for code in modCodes.reversed() {
            guard let kUp = CGEvent(keyboardEventSource:nil, virtualKey:code, keyDown:false) else {throw InputFailure.unavailable}
            kUp.flags = []
            out.append(kUp)
        }
        return out
    }
    /// Release all modifier keys cleanly on emergency Double-Esc stop so no modifier stays stuck.
    static func releaseAllModifiers() {
        for code:CGKeyCode in [55, 54, 56, 60, 58, 61, 59, 62] {
            if let up = CGEvent(keyboardEventSource:nil, virtualKey:code, keyDown:false) {
                up.flags = []
                up.post(tap:.cghidEventTap)
            }
        }
    }
}
