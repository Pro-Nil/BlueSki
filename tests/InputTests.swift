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
        print("Passed cancellation during plain and modified drags.")
        print("Passed keyboard, Unicode, pointer, coordinate, double/right-click, modifier-drag and scroll event checks.")
    }
}
