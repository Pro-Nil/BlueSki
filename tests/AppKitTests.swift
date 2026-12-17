import AppKit

@MainActor final class Fixture:NSObject {
    var count = 0
    @objc func pressed(){count += 1}
}
@main struct AppKitChecks {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let fixture = Fixture()
        let window = NSWindow(contentRect:NSRect(x:100,y:100,width:420,height:160),styleMask:[.titled],backing:.buffered,defer:false)
        window.title = "Blueski • isolated input test"
        let entry = NSTextField(frame:NSRect(x:20,y:90,width:380,height:32))
        let button = NSButton(title:"Apply",target:fixture,action:#selector(Fixture.pressed))
        button.frame = NSRect(x:20,y:20,width:140,height:40)
        window.contentView!.addSubview(entry)
        window.contentView!.addSubview(button)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(entry)
        let sample = "Hello Blueski · नमस्ते 🌤️"
        guard let editor = entry.currentEditor() as? NSTextView else {fatalError("No field editor")}
        for chunk in Events.chunks(sample) {
            let pair = try Events.keys(code:0,flags:[],text:chunk)
            let key = NSEvent(cgEvent:pair[0])!
            editor.keyDown(with:key)
        }
        print("Field received: ",editor.string)
        guard editor.string == sample else {exit(2)}
        let select = Shortcut.parse("primary+a")!
        let keys = try Events.keys(code:select.code,flags:Events.flags(select))
        let menu = NSMenu(title:"Edit")
        let selectItem = menu.addItem(withTitle:"Select All",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        selectItem.target = editor
        let key = NSEvent(cgEvent:keys[0])!
        guard key.keyCode == 0 else {exit(3)}
        let translated = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:key.modifierFlags,timestamp:key.timestamp,windowNumber:window.windowNumber,context:nil,characters:"a",charactersIgnoringModifiers:"a",isARepeat:false,keyCode:key.keyCode)!
        guard menu.performKeyEquivalent(with:translated), editor.selectedRange().length == sample.utf16.count else {print("Menu test failed");exit(3)}
        print("Select All passed after local layout translation")
        // Exercise a composed shortcut in this isolated menu without posting system input.
        let chord = Shortcut.parse("⇧⌘K")!
        let item = menu.addItem(withTitle:"Test shortcut",action:#selector(Fixture.pressed),keyEquivalent:"K")
        item.keyEquivalentModifierMask = [.command,.shift]
        item.target = fixture
        let events = try Events.keys(code:chord.code,flags:Events.flags(chord))
        let rawKey = NSEvent(cgEvent:events[0])!
        let localKey = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:rawKey.modifierFlags,timestamp:rawKey.timestamp,windowNumber:window.windowNumber,context:nil,characters:"K",charactersIgnoringModifiers:"K",isARepeat:false,keyCode:rawKey.keyCode)!
        guard rawKey.keyCode == 40, menu.performKeyEquivalent(with:localKey), fixture.count == 1 else {fatalError("Composed shortcut failed")}
        fixture.count = 0
        print("Composed menu shortcut passed.")
        let local = CGPoint(x:button.frame.midX,y:button.frame.midY)
        let nativePoint = window.convertPoint(toScreen:local)
        let point = CGPoint(x:nativePoint.x,y:NSScreen.screens.first!.frame.maxY-nativePoint.y)
        let pair = try Events.click(point)
        func localEvent(_ original:CGEvent)->NSEvent {
            let raw = NSEvent(cgEvent:original)!
            return NSEvent.mouseEvent(with:raw.type,location:window.convertPoint(fromScreen:NSPoint(x:original.location.x,y:NSScreen.screens.first!.frame.maxY-original.location.y)),modifierFlags:[],timestamp:raw.timestamp,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
        }
        app.postEvent(localEvent(pair[1]),atStart:true)
        window.sendEvent(localEvent(pair[0]))
        guard fixture.count == 1 else {print("Click not delivered");exit(4)}
        print("AppKit field and button passed.")
        window.orderOut(nil)
    }
}
