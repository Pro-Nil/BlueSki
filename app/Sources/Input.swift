import AppKit
import ApplicationServices

/// Partial typing receipt returned or attached on interruption so the model knows
/// the exact prefix already sent on screen and never replays typed text.
struct PartialTypeResult: Equatable, Sendable {
    let fullText:String
    let typedCharacters:Int
    let completed:Bool

    var typedPrefix:String { String(fullText.prefix(typedCharacters)) }
    var remainingSuffix:String { String(fullText.dropFirst(typedCharacters)) }
}

struct InterruptedTypingError: LocalizedError, Sendable {
    let result:PartialTypeResult
    let detail:String

    var errorDescription:String? {
        "Interrupted after typing \(result.typedCharacters)/\(result.fullText.count) chars (\(detail))."
    }
}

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

/// User-takeover protection (combining OpenSky input-guard + AnyDive Smart bump settling):
/// ignores brief table bumps that settle within 225 ms while immediately yielding to large jumps (>= 120 px),
/// sustained pointer travel (>= 300 ms), physical clicks, or physical typing.
struct InputGuard: Sendable {
    enum MovementState: Equatable, Sendable {
        case clear
        case settlingBump
        case takeover
    }

    var expectedCursor:CGPoint
    var tolerance:CGFloat
    var lastOwnActionAt:TimeInterval
    var jumpLimit:CGFloat = 120
    var bumpSettleSeconds:TimeInterval = 0.225
    var sustainedMoveSeconds:TimeInterval = 0.30
    private var previousSample:CGPoint?
    private var moveStartedAt:TimeInterval?
    private var bumpStartedAt:TimeInterval?

    init(cursor:CGPoint = CGEvent(source:nil)?.location ?? .zero, tolerance:CGFloat = 14) {
        self.expectedCursor = cursor
        self.previousSample = cursor
        self.tolerance = tolerance
        self.lastOwnActionAt = ProcessInfo.processInfo.systemUptime
    }

    static func movedDuringAction(expected:CGPoint, current:CGPoint, tolerance:CGFloat = 14) -> Bool {
        hypot(current.x - expected.x, current.y - expected.y) > tolerance
    }

    mutating func noteOwnPointer(_ point:CGPoint) {
        expectedCursor = point
        previousSample = point
        moveStartedAt = nil
        bumpStartedAt = nil
        lastOwnActionAt = ProcessInfo.processInfo.systemUptime
    }

    mutating func noteOwnKeyboard() {
        lastOwnActionAt = ProcessInfo.processInfo.systemUptime
    }

    mutating func evaluateSmartMovement(current:CGPoint, now:TimeInterval = ProcessInfo.processInfo.systemUptime) -> MovementState {
        let offset = hypot(current.x - expectedCursor.x, current.y - expectedCursor.y)
        if offset >= jumpLimit { return .takeover }
        if offset <= tolerance {
            if let bumpAt = bumpStartedAt, now - bumpAt >= bumpSettleSeconds {
                bumpStartedAt = nil
                moveStartedAt = nil
                previousSample = expectedCursor
                return .clear
            }
            moveStartedAt = nil
            previousSample = expectedCursor
            return bumpStartedAt != nil ? .settlingBump : .clear
        }
        let prev = previousSample ?? expectedCursor
        if hypot(current.x - prev.x, current.y - prev.y) > 2 {
            previousSample = current
            moveStartedAt = moveStartedAt ?? now
            bumpStartedAt = now
            if let started = moveStartedAt, now - started >= sustainedMoveSeconds {
                return .takeover
            }
        } else if let bumpAt = bumpStartedAt, now - bumpAt >= bumpSettleSeconds {
            bumpStartedAt = nil
        }
        return .settlingBump
    }

    func checkTakeover() throws {
        let nowCursor = CGEvent(source:nil)?.location ?? expectedCursor
        if Self.movedDuringAction(expected:expectedCursor, current:nowCursor, tolerance:tolerance) {
            throw InputFailure.userTakeover
        }
        try checkPhysicalInputOnly()
    }

    func checkPhysicalInputOnly() throws {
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

    /// Wait cleanly past speech hesitation or brief accidental pointer bumps (< 120 px settling within 225 ms),
    /// while aborting immediately on real user takeover.
    mutating func awaitTakeoverOrSettle() async throws {
        while true {
            try Task.checkCancellation()
            try await SpeechHesitationGate.shared.awaitIfHesitating()
            try checkPhysicalInputOnly()
            let nowCursor = CGEvent(source:nil)?.location ?? expectedCursor
            switch evaluateSmartMovement(current:nowCursor) {
            case .clear:
                return
            case .takeover:
                throw InputFailure.userTakeover
            case .settlingBump:
                try await Task.sleep(nanoseconds:18_000_000)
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
    func editable(allowWebArea:Bool = false, unleashed:Bool = SafetyGuard.isUnleashed()) throws -> AXUIElement {
        guard let field else {throw InputFailure.unsupported}
        if !unleashed && isSecure(field) {throw InputFailure.secure}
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
            guard let node = item, (SafetyGuard.isUnleashed() || !isSecure(node)) else {break}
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
                if !SafetyGuard.isUnleashed() && isSecure(el) {throw InputFailure.secure}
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
        let unrestricted = SafetyGuard.isUnleashed()
        if !unrestricted && isOccluded(at:point) {throw InputFailure.occluded}
        if !unrestricted {
            guard contains(point) else {throw InputFailure.outside}
            var hitEl:AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hitEl) == .success,
               let hitEl, isSecure(hitEl) {
                throw InputFailure.secure
            }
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
    func moveNormalized(_ np:NormalizedPoint) throws -> CGPoint {
        try validate()
        guard let bounds = frameOf(window) else {throw InputFailure.changed}
        let point = np.screenPoint(in:bounds)
        if !background {
            if isOccluded(at:point) {throw InputFailure.occluded}
            guard contains(point) else {throw InputFailure.outside}
            let event = try Events.move(point)
            event.post(tap:.cghidEventTap)
        } else {
            let event = try Events.move(point)
            event.postToPid(pid)
        }
        return point
    }
    func moveNormalizedSmooth(_ np:NormalizedPoint, from currentPointer:CGPoint? = nil, speed:Events.PointerSpeed = .fast) async throws -> CGPoint {
        try validate()
        guard let bounds = frameOf(window) else {throw InputFailure.changed}
        let point = np.screenPoint(in:bounds)
        if !background && !SafetyGuard.isUnleashed() {
            if isOccluded(at:point) {throw InputFailure.occluded}
            guard contains(point) else {throw InputFailure.outside}
        }
        let start = currentPointer ?? (CGEvent(source:nil)?.location ?? point)
        try await Events.smoothMove(from:start, to:point, speed:speed) { event in
            if background { event.postToPid(pid) } else { event.post(tap:.cghidEventTap) }
        }
        return point
    }

    func dragNormalized(from startNP:NormalizedPoint, to endNP:NormalizedPoint, modifiers:[String] = []) async throws -> (CGPoint, CGPoint) {
        try await SpeechHesitationGate.shared.awaitIfHesitating()
        try validate()
        guard let bounds = frameOf(window) else {throw InputFailure.changed}
        let p1 = startNP.screenPoint(in:bounds)
        let p2 = endNP.screenPoint(in:bounds)
        let unrestricted = SafetyGuard.isUnleashed()
        if !background {
            if !unrestricted {
                if isOccluded(at:p1) {throw InputFailure.occluded}
                guard contains(p1), bounds.contains(p2) else {throw InputFailure.outside}
                var hit1:AXUIElement?, hit2:AXUIElement?
                if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p1.x), Float(p1.y), &hit1) == .success, let hit1, isSecure(hit1) {
                    throw InputFailure.secure
                }
                if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p2.x), Float(p2.y), &hit2) == .success, let hit2, isSecure(hit2) {
                    throw InputFailure.secure
                }
            }
        } else if !unrestricted {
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
            guard SafetyGuard.isUnleashed() || !isSecure(control.item) else {throw InputFailure.secure}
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
        if role != "AXWebArea", !value.contains(where:{$0.isNewline || $0 == "\t"}), value.count <= 48,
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
        _ = try await postStreamingText(value, useShiftReturn:useShiftReturn)
        return "Typed text."
    }

    /// Monitored chunked typing that pauses cleanly on speech onset and reports exact partial characters
    /// sent (`InterruptedTypingError`) if interrupted mid-string.
    @discardableResult
    func typeWithProgress(_ value:String, allowWebArea:Bool = false, useShiftReturn:Bool = false) async throws -> PartialTypeResult {
        try validate(fieldRequired:true)
        _ = try editable(allowWebArea:allowWebArea)
        return try await postStreamingText(value, useShiftReturn:useShiftReturn)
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
            _ = try await postStreamingText(insert, useShiftReturn:useShiftReturn)
        }
    }
    @discardableResult
    private func postStreamingText(_ value:String, useShiftReturn:Bool) async throws -> PartialTypeResult {
        var buffer = ""
        var chunkCount = 0
        var typedCharacters = 0
        var guardState = InputGuard()

        func wrapInterrupt(_ error:Error) -> Error {
            guard typedCharacters > 0, typedCharacters < value.count else { return error }
            return InterruptedTypingError(
                result: PartialTypeResult(fullText:value, typedCharacters:typedCharacters, completed:false),
                detail: error.localizedDescription
            )
        }

        func flushBuffer() async throws {
            guard !buffer.isEmpty else {return}
            for chunk in Events.chunks(buffer) {
                do {
                    try await guardState.awaitTakeoverOrSettle()
                    if chunkCount > 0 && chunkCount % 6 == 0 {
                        try validate(fieldRequired:true)
                    }
                    try Events.keys(code:0,flags:[],text:chunk).forEach{$0.postToPid(pid)}
                    guardState.noteOwnKeyboard()
                    typedCharacters += chunk.count
                    chunkCount += 1
                    try await Task.sleep(nanoseconds:chunkCount > 1 ? 6_000_000 : 1_500_000)
                } catch {
                    throw wrapInterrupt(error)
                }
            }
            buffer = ""
        }
        for char in value {
            if char == "\r" {continue}
            if char == "\n" {
                try await flushBuffer()
                do {
                    try await guardState.awaitTakeoverOrSettle()
                    try Events.keys(code:36,flags:useShiftReturn ? .maskShift : []).forEach{$0.postToPid(pid)}
                    guardState.noteOwnKeyboard()
                    typedCharacters += 1
                    try await Task.sleep(nanoseconds:3_000_000)
                } catch {
                    throw wrapInterrupt(error)
                }
            } else if char == "\t" {
                try await flushBuffer()
                do {
                    try await guardState.awaitTakeoverOrSettle()
                    try Events.keys(code:48,flags:[]).forEach{$0.postToPid(pid)}
                    guardState.noteOwnKeyboard()
                    typedCharacters += 1
                    try await Task.sleep(nanoseconds:2_000_000)
                } catch {
                    throw wrapInterrupt(error)
                }
            } else {
                buffer.append(char)
            }
        }
        try await flushBuffer()
        return PartialTypeResult(fullText:value, typedCharacters:typedCharacters, completed:true)
    }
    func shortcut(_ shortcut:Shortcut) throws {
        try validate(fieldRequired:field != nil)
        // A review may stay open while focus changes. Never send a previously
        // unfocused shortcut into a newly focused field or another background window.
        if !SafetyGuard.isUnleashed(), field == nil, let current:AXUIElement = attr(root,"AXFocusedUIElement") {
            throw isSecure(current) ? InputFailure.secure : InputFailure.changed
        }
        if background {
            guard let focused:AXUIElement = attr(root,"AXFocusedWindow"), CFEqual(window,focused) else {throw InputFailure.changed}
        }
        try Events.keys(code:shortcut.code,flags:Events.flags(shortcut)).forEach{$0.postToPid(pid)}
    }
    static func resolveFallbackScrollPoint(
        cursor:CGPoint,
        windowFrame:CGRect?,
        isBrowser:Bool,
        screens:[(frame:CGRect, visible:CGRect)] = screenFramesTopLeft()
    ) -> CGPoint? {
        let headerGuard:CGFloat = isBrowser ? 108 : 42
        let cursorScreen = screens.first(where:{ $0.frame.contains(cursor) }) ?? screens.first
        let fallbackTarget:CGPoint? = {
            if let wf = windowFrame, wf.width >= 80, wf.height >= 80 {
                let y = wf.height > 160 ? max(wf.minY + headerGuard + 24, wf.midY) : wf.midY
                return CGPoint(x:wf.midX, y:y)
            }
            return cursorScreen.map { CGPoint(x:$0.visible.midX, y:$0.visible.midY) }
        }()
        guard let fallbackTarget else { return nil }
        if let cs = cursorScreen, (!cs.visible.contains(cursor) || cursor.y < cs.frame.minY + 26) {
            return fallbackTarget
        }
        if let wf = windowFrame, wf.height > 140, wf.contains(cursor) {
            if cursor.y < wf.minY + headerGuard { return fallbackTarget }
            var el:AXUIElement?
            if !isBrowser && cursor.y < wf.minY + 108,
               AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(cursor.x), Float(cursor.y), &el) == .success,
               let el, let role:String = attr(el, "AXRole"),
               role == "AXToolbar" || role == "AXTabGroup" {
                return fallbackTarget
            }
            return nil
        }
        if let wf = windowFrame, !wf.contains(cursor) {
            var el:AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(cursor.x), Float(cursor.y), &el) == .success,
               let el {
                var owner:pid_t = 0
                if AXUIElementGetPid(el, &owner) == .success, owner == ProcessInfo.processInfo.processIdentifier {
                    return fallbackTarget
                }
                return nil
            }
            return fallbackTarget
        }
        return nil
    }

    static func screenFramesTopLeft() -> [(frame:CGRect, visible:CGRect)] {
        let screens = NSScreen.screens
        guard let primaryH = screens.first?.frame.height else { return [] }
        return screens.map { s in
            let full = CGRect(x:s.frame.origin.x, y:primaryH - s.frame.origin.y - s.frame.height, width:s.frame.width, height:s.frame.height)
            let vis = CGRect(x:s.visibleFrame.origin.x, y:primaryH - s.visibleFrame.origin.y - s.visibleFrame.height, width:s.visibleFrame.width, height:s.visibleFrame.height)
            return (full, vis)
        }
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

    func scrollSmooth(
        totalPixelsY:Int,
        steps:Int = 6,
        at pointer:CGPoint,
        browser:Bool = false
    ) async throws {
        try validate()
        guard let rect = frameOf(window) else {throw InputFailure.changed}
        let retarget = Self.resolveFallbackScrollPoint(cursor:pointer, windowFrame:rect, isBrowser:browser)
        let location = retarget ?? ([pointer, CGPoint(x:rect.midX,y:rect.midY), CGPoint(x:rect.midX,y:rect.minY+rect.height*0.75)].first(where:contains))
        guard let location else {throw InputFailure.outside}
        let preserve = (retarget != nil)
        let moveCursor = (retarget != nil)
        try await Events.scrollSmooth(totalPixelsY:totalPixelsY, steps:steps, at:location, preserveCursor:preserve, moveCursor:moveCursor) { ev in
            if background || !moveCursor { ev.postToPid(pid) } else { ev.post(tap:.cghidEventTap) }
        }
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
    enum PointerSpeed: String, Sendable {
        case fast, balanced, deliberate
    }

    static func glideDurationMs(distance:CGFloat, speed:PointerSpeed = .balanced) -> Int {
        guard distance >= 4 else { return 0 }
        let base:Double
        switch speed {
        case .fast: base = 75
        case .balanced: base = 150
        case .deliberate: base = 280
        }
        let scaled = (base * log2(1.0 + Double(distance) / 32.0)) / log2(1.0 + 600.0 / 32.0)
        return min(420, max(12, Int(scaled.rounded())))
    }

    static func smoothMove(
        from start:CGPoint,
        to end:CGPoint,
        speed:PointerSpeed = .balanced,
        post:(CGEvent) -> Void
    ) async throws {
        let dist = hypot(end.x - start.x, end.y - start.y)
        let ms = glideDurationMs(distance:dist, speed:speed)
        let frames = max(1, min(20, ms / 10))
        let stepNs = UInt64(max(4, ms / frames)) * 1_000_000
        for i in 1...frames {
            try Task.checkCancellation()
            try await SpeechHesitationGate.shared.awaitIfHesitating()
            let u = CGFloat(i) / CGFloat(frames)
            let t = u * u * (3 - 2 * u)
            let pt = CGPoint(x:start.x + (end.x - start.x) * t, y:start.y + (end.y - start.y) * t)
            post(try move(pt))
            if i < frames { try await Task.sleep(nanoseconds:stepNs) }
        }
    }

    static func move(_ point:CGPoint) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource:nil, mouseType:.mouseMoved, mouseCursorPosition:point, mouseButton:.left) else {
            throw InputFailure.unavailable
        }
        event.flags = []
        return event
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
    /// Trackpad-style ease-out pixel scroll burst (inspired by Benson `scrollSmooth`):
    /// front-loads motion at millisecond 0 and optionally restores the physical pointer afterwards.
    static func scrollSmooth(
        totalPixelsY:Int,
        steps:Int = 6,
        stepDelayNs:UInt64 = 10_000_000,
        at point:CGPoint? = nil,
        preserveCursor:Bool = true,
        moveCursor:Bool = true,
        post:(CGEvent) -> Void
    ) async throws {
        guard totalPixelsY != 0 else { return }
        let savedCursor:CGPoint? = (point != nil && moveCursor && preserveCursor) ? (CGEvent(source:nil)?.location) : nil
        if let point, moveCursor {
            post(try move(point))
            try await Task.sleep(nanoseconds:6_000_000)
        }
        defer {
            if let savedCursor, let restoreEv = try? move(savedCursor) {
                post(restoreEv)
            }
        }
        let count = max(1, min(14, steps))
        let denom = Double(count * (count + 1)) / 2.0
        var remaining = totalPixelsY
        let targetPt = point ?? (CGEvent(source:nil)?.location ?? .zero)
        for i in 0..<count {
            try Task.checkCancellation()
            let chunk:Int
            if i == count - 1 {
                chunk = remaining
            } else {
                let weight = Double(count - i) / denom
                chunk = Int((Double(totalPixelsY) * weight).rounded())
                remaining -= chunk
            }
            if chunk != 0 {
                // Note `Events.scroll(amount, at:)` negates amount for wheel1; pass negative `chunk` when scrolling down (`chunk > 0`) or raw wheel delta:
                post(try scroll(chunk, at:targetPt))
            }
            if i < count - 1 {
                try await Task.sleep(nanoseconds:stepDelayNs)
            }
        }
    }

    /// Native macOS hardware/media key event (volume, brightness, play/pause, next/prev) with zero subprocesses.
    static func postMediaKey(_ keyType:Int32, repeatCount:Int = 1) {
        let count = max(1, min(repeatCount, 6))
        for i in 0..<count {
            let downData1 = (Int(keyType) << 16) | (0xa << 8)
            let upData1 = (Int(keyType) << 16) | (0xb << 8)
            if let down = NSEvent.otherEvent(
                with:.systemDefined,
                location:.zero,
                modifierFlags:NSEvent.ModifierFlags(rawValue:0xa00),
                timestamp:0,
                windowNumber:0,
                context:nil,
                subtype:8,
                data1:downData1,
                data2:-1
            )?.cgEvent {
                down.post(tap:.cghidEventTap)
            }
            usleep(10_000)
            if let up = NSEvent.otherEvent(
                with:.systemDefined,
                location:.zero,
                modifierFlags:NSEvent.ModifierFlags(rawValue:0xb00),
                timestamp:0,
                windowNumber:0,
                context:nil,
                subtype:8,
                data1:upData1,
                data2:-1
            )?.cgEvent {
                up.post(tap:.cghidEventTap)
            }
            if i + 1 < count { usleep(14_000) }
        }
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
