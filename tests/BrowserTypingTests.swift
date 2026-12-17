import AppKit
import WebKit

// An offline page consumes keydown events and renders its own progress. No
// real browser session, clipboard, global key events or remote model required.
@main struct BrowserTypingTests {
    @MainActor static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let win = NSWindow(contentRect:NSRect(x:80,y:80,width:820,height:340),
                           styleMask:[.titled], backing:.buffered,defer:false)
        let web = WKWebView(frame:win.contentView!.bounds)
        win.contentView = web
        win.title = "Blueski • offline visual typing fixture"
        win.makeKeyAndOrderFront(nil)
        defer {win.orderOut(nil)}
        web.loadHTMLString("""
        <style>body {margin:120px 40px;background:white;color:#666;font:28px monospace}</style>
        <div id="passage">bright blue ocean waves</div>
        <script>
          window.received = "";
          window.onkeydown = e => {
            if (e.key.length !== 1) return;
            window.received += e.key;
            document.querySelector("#passage").style.color = "#101010";
            e.preventDefault();
          };
        </script>
        """,baseURL:nil)
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.getElementById('passage') !== null") as? Bool) == true {break}
            try await Task.sleep(for:.milliseconds(40))
        }
        win.makeFirstResponder(web)
        try await Task.sleep(for:.milliseconds(130))
        func snapshot() async throws -> CGImage {
            let image = try await web.takeSnapshot(configuration:nil)
            return image.cgImage(forProposedRect:nil,context:nil,hints:nil)!
        }
        let image = try await snapshot()
        let lines = WindowReader.recognizeWithCoords(image,detailed:true)
        guard let passage = VisiblePassage.match("bright blue",in:lines) else {
            print("Missing passage",lines); exit(1)
        }
        for ch in passage.value {
            for event in try Events.character(ch) {
                let key = NSEvent(cgEvent:event)!
                if key.type == .keyDown {web.keyDown(with:key)} else {web.keyUp(with:key)}
            }
            try await Task.sleep(for:.milliseconds(12))
        }
        try await Task.sleep(for:.milliseconds(120))
        let received = try await web.evaluateJavaScript("window.received") as? String
        guard received == passage.value else {print("Unexpected key stream",received ?? "nil");exit(2)}
        let after = try await snapshot()
        guard passage.reacted(before:FrameGate.sample(image)!,after:FrameGate.sample(after)!) else {exit(3)}
        // Only the fixture sets up the DOM. Use native keyboard and wheel events for interaction.
        _ = try await web.evaluateJavaScript("""
          window.onkeydown = null;
          document.body.innerHTML = '<form><input type="search" aria-label="Search catalog"></form><div style="height:2400px"></div>';
          document.querySelector('form').onsubmit = e => { e.preventDefault(); window.submitted = e.target.elements[0].value; };
          document.querySelector('input').focus(); true
        """)
        let query = PageInteraction.query("Search for blue sky")!
        for ch in query {
            for event in try Events.character(ch) {
                let key = NSEvent(cgEvent:event)!
                if key.type == .keyDown {web.keyDown(with:key)} else {web.keyUp(with:key)}
            }
        }
        for event in try Events.keys(code:36,flags:[],text:"\r") {
            let key = NSEvent(cgEvent:event)!
            if key.type == .keyDown {web.keyDown(with:key)} else {web.keyUp(with:key)}
        }
        try await Task.sleep(for:.milliseconds(250))
        let submitted = try await web.evaluateJavaScript("window.submitted || ''") as? String
        guard submitted == query else {print("Search submission failed",submitted ?? "nil");exit(4)}
        let content = win.convertToScreen(web.bounds)
        let center = PageInteraction.scrollPoint(window:win.frame,pointer:.zero,browser:true,webBounds:content)
        let event = try Events.scroll(420,at:CGPoint(x:center.x,y:NSScreen.screens[0].frame.maxY-center.y))
        web.scrollWheel(with:NSEvent(cgEvent:event)!)
        try await Task.sleep(for:.milliseconds(400))
        let y = try await web.evaluateJavaScript("window.scrollY") as? Double ?? 0
        guard y > 0 else {print("No browser scroll");exit(5)}
        print("Offline form received query and scrolled",y)
        // A keyboard-driven view inside a scrollable page consumes each arrow.
        _ = try await web.evaluateJavaScript("""
          document.querySelector("input").blur();
          window.directions = [];
          window.onkeydown = e => { if (e.key.startsWith("Arrow")) {
            e.preventDefault(); window.directions.push(e.key);
          }};
          true
        """)
        for direction in ["down","left","up","right"] {
            guard Command.plan("move "+direction).isEmpty else {exit(5)}
            guard case .key(let arrow) = Command.plan("press "+direction).first else {exit(6)}
            for event in try Events.keys(code:arrow.code,flags:Events.flags(arrow)) {
                let key = NSEvent(cgEvent:event)!
                if key.type == .keyDown {web.keyDown(with:key)} else {web.keyUp(with:key)}
            }
        }
        try await Task.sleep(for:.milliseconds(250))
        let directions = try await web.evaluateJavaScript("window.directions") as? [String]
        let scrollAfter = try await web.evaluateJavaScript("window.scrollY") as? Double
        guard directions == ["ArrowDown","ArrowLeft","ArrowUp","ArrowRight"], scrollAfter == y else {
            print("Unexpected arrow events or scrolling",directions ?? [],scrollAfter ?? -1);exit(7)
        }
        print("All four moves delivered once as arrow keys without scrolling.")
        print("Offline browser passed OCR, per-character keydown, word spacing and row change detection.")
    }
}
