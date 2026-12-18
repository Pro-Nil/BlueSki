import AppKit
@main struct InputTests {
    static func main() async throws {
        for c:Character in ["b","A"," ","4","é"] {
            let pair = try Events.character(c)
            precondition(pair.count == 2 && pair[0].type == .keyDown && pair[1].type == .keyUp)
            if c == " " {precondition(pair[0].getIntegerValueField(.keyboardEventKeycode) == 49)}
        }
        precondition((try? Events.character("\n")) == nil)
        let chord = Shortcut.parse("primary+a")!
        let keys = try Events.keys(code:chord.code,flags:Events.flags(chord))
        precondition(keys.map{$0.type} == [.keyDown,.keyUp])
        precondition(keys.allSatisfy{$0.flags == .maskCommand && $0.getIntegerValueField(.keyboardEventKeycode) == 0})
        let combined = Shortcut.parse("⇧⌘⌥⌃K")!
        let pair = try Events.keys(code:combined.code,flags:Events.flags(combined))
        precondition(pair.map{$0.type} == [.keyDown,.keyUp])
        precondition(pair.allSatisfy {
            $0.flags == [.maskCommand,.maskControl,.maskAlternate,.maskShift] && $0.getIntegerValueField(.keyboardEventKeycode) == 40
        })
        let string = "Blueski · नमस्ते 🌤️ test 👩‍💻 12345"
        var saved = ""
        for chunk in Events.chunks(string) {
            let pair = try Events.keys(code:0,flags:[],text:chunk)
            var units = [UniChar](repeating:0,count:64), count = 0
            pair[0].keyboardGetUnicodeString(maxStringLength:64,actualStringLength:&count,unicodeString:&units)
            saved += String(decoding:units.prefix(count),as:UTF16.self)
        }
        precondition(saved == string)
        let point = CGPoint(x:112,y:231)
        let moveEv = try Events.move(point)
        precondition(moveEv.type == .mouseMoved && moveEv.location == point)
        let click = try Events.click(point)
        precondition(click.map{$0.type} == [.leftMouseDown,.leftMouseUp])
        precondition(click.allSatisfy{$0.location == point && $0.getIntegerValueField(.mouseEventClickState) == 1})
        let dbl = try Events.click(point, button:.left, clicks:2)
        precondition(dbl.map{$0.type} == [.leftMouseDown,.leftMouseUp,.leftMouseDown,.leftMouseUp])
        precondition(dbl[0].getIntegerValueField(.mouseEventClickState) == 1 && dbl[2].getIntegerValueField(.mouseEventClickState) == 2)
        let rclick = try Events.click(point, button:.right, clicks:1)
        precondition(rclick.map{$0.type} == [.rightMouseDown,.rightMouseUp])
        let np = NormalizedPoint(x:500,y:250)!
        let projected = np.screenPoint(in:CGRect(x:100,y:200,width:1000,height:400))
        precondition(abs(projected.x - 600) < 0.01 && abs(projected.y - 300) < 0.01)
        let scroll = try Events.scroll(-400,at:point)
        precondition(scroll.location == point && scroll.type == .scrollWheel)
        precondition(scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 400)
        let plainDrag = try Events.drag(from:CGPoint(x:100,y:100), to:CGPoint(x:300,y:300), steps:4)
        precondition(plainDrag.count == 6 && plainDrag.first?.type == .leftMouseDown && plainDrag.last?.type == .leftMouseUp)
        let shiftDrag = try Events.drag(from:CGPoint(x:100,y:100), to:CGPoint(x:300,y:300), steps:4, modifiers:["shift"])
        precondition(shiftDrag.count == 8)
        precondition(shiftDrag[0].type == .flagsChanged && shiftDrag[0].getIntegerValueField(.keyboardEventKeycode) == 56 && shiftDrag[0].flags.contains(.maskShift))
        precondition(shiftDrag[1].type == .leftMouseDown && shiftDrag[1].flags.contains(.maskShift))
        precondition(shiftDrag[2].type == .leftMouseDragged && shiftDrag[2].flags.contains(.maskShift))
        precondition(shiftDrag[6].type == .leftMouseUp && shiftDrag[6].flags.contains(.maskShift))
        precondition(shiftDrag[7].type == .flagsChanged && shiftDrag[7].getIntegerValueField(.keyboardEventKeycode) == 56 && shiftDrag[7].flags.intersection([.maskShift,.maskAlternate,.maskCommand,.maskControl]).isEmpty)
        for modifiers in [[], ["shift"], ["shift","alt"]] as [[String]] {
            let task = Task {
                let gesture = try Events.drag(from:.zero, to:CGPoint(x:120,y:120), steps:4, modifiers:modifiers)
                var posted:[CGEvent] = []
                do {
                    try await Events.dispatchDrag(gesture) { event in
                        posted.append(event)
                        if event.type == .leftMouseDragged {withUnsafeCurrentTask { $0?.cancel() }}
                    }
                    preconditionFailure("Expected cancellation")
                } catch is CancellationError {}
                let releases = posted.filter{$0.type == .leftMouseUp}
                precondition(releases.count == 1 && releases[0].location == CGPoint(x:30,y:30))
                precondition(posted.filter{$0.type == .flagsChanged && $0.flags.isEmpty}.count == modifiers.count)
            }
            try await task.value
        }
        var smart = InputGuard(cursor:CGPoint(x:200, y:200), tolerance:14)
        precondition(smart.evaluateSmartMovement(current:CGPoint(x:205, y:205), now:1.0) == .clear)
        precondition(smart.evaluateSmartMovement(current:CGPoint(x:235, y:210), now:1.05) == .settlingBump)
        precondition(smart.evaluateSmartMovement(current:CGPoint(x:204, y:202), now:1.30) == .clear)
        precondition(smart.evaluateSmartMovement(current:CGPoint(x:240, y:210), now:2.0) == .settlingBump)
        precondition(smart.evaluateSmartMovement(current:CGPoint(x:260, y:215), now:2.35) == .takeover)
        precondition(smart.evaluateSmartMovement(current:CGPoint(x:340, y:200), now:3.0) == .takeover)

        var glidePoints:[CGPoint] = []
        try await Events.smoothMove(from:.zero, to:CGPoint(x:200, y:100), speed:.fast) { glidePoints.append($0.location) }
        precondition(glidePoints.count >= 2 && glidePoints.last == CGPoint(x:200, y:100))

        let partial = PartialTypeResult(fullText:"LOVE", typedCharacters:2, completed:false)
        precondition(partial.typedPrefix == "LO" && partial.remainingSuffix == "VE")

        // Benson ease-out smooth scroll & chrome-safe retargeting checks
        var scrollDeltas:[Int64] = []
        var sawCursorWarp = false
        try await Events.scrollSmooth(totalPixelsY:360, steps:6, stepDelayNs:100_000, at:point, preserveCursor:true, moveCursor:false) { ev in
            if ev.type == .mouseMoved { sawCursorWarp = true }
            if ev.type == .scrollWheel {
                scrollDeltas.append(ev.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            }
        }
        precondition(!sawCursorWarp && scrollDeltas.count == 6 && scrollDeltas.reduce(0, +) == -360)
        precondition(abs(scrollDeltas.first!) > abs(scrollDeltas.last!))

        let testScreen = (frame:CGRect(x:0, y:0, width:1440, height:900), visible:CGRect(x:0, y:25, width:1440, height:875))
        let browserWin = CGRect(x:100, y:60, width:1200, height:800)
        let toolbarHit = InputTarget.resolveFallbackScrollPoint(cursor:CGPoint(x:500, y:100), windowFrame:browserWin, isBrowser:true, screens:[testScreen])
        precondition(toolbarHit != nil && toolbarHit!.y >= browserWin.minY + 132)
        let bodyHit = InputTarget.resolveFallbackScrollPoint(cursor:CGPoint(x:500, y:450), windowFrame:browserWin, isBrowser:true, screens:[testScreen])
        precondition(bodyHit == nil)
        let menuBarHit = InputTarget.resolveFallbackScrollPoint(cursor:CGPoint(x:500, y:10), windowFrame:browserWin, isBrowser:false, screens:[testScreen])
        precondition(menuBarHit != nil)

        print("Passed cancellation during plain and modified drags.")
        print("Passed keyboard, Unicode, pointer, coordinate, double/right-click, modifier-drag and scroll event checks.")
    }
}
