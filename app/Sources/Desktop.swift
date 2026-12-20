import AppKit
import ApplicationServices

func attr<T>(_ el: AXUIElement, _ key: String) -> T? {
    var value:CFTypeRef?
    guard AXUIElementCopyAttributeValue(el,key as CFString,&value) == .success else { return nil }
    return value as? T
}
func frameOf(_ el:AXUIElement) -> CGRect? {
    guard let p:AXValue = attr(el,"AXPosition"), let s:AXValue = attr(el,"AXSize") else { return nil }
    var origin = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(p,.cgPoint,&origin), AXValueGetValue(s,.cgSize,&size), size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: origin,size:size)
}
struct Control: @unchecked Sendable {
    let item:AXUIElement
    let label:String
    let frame:CGRect
    let normX:Int
    let normY:Int
    let normBox:CGRect
    let inWebArea:Bool
    init(item:AXUIElement, label:String, frame:CGRect, windowBounds:CGRect? = nil, inWebArea:Bool = false) {
        self.item = item
        self.label = label
        self.frame = frame
        self.inWebArea = inWebArea
        if let b = windowBounds, b.width > 0, b.height > 0 {
            self.normX = min(1000, max(0, Int(((frame.midX - b.minX) / b.width * 1000.0).rounded())))
            self.normY = min(1000, max(0, Int(((frame.midY - b.minY) / b.height * 1000.0).rounded())))
            let nx = min(1000, max(0, (frame.minX - b.minX) / b.width * 1000.0))
            let ny = min(1000, max(0, (frame.minY - b.minY) / b.height * 1000.0))
            let nw = min(1000 - nx, max(1, frame.width / b.width * 1000.0))
            let nh = min(1000 - ny, max(1, frame.height / b.height * 1000.0))
            self.normBox = CGRect(x:nx, y:ny, width:nw, height:nh)
        } else {
            self.normX = 500
            self.normY = 500
            self.normBox = CGRect(x:490, y:490, width:20, height:20)
        }
    }
}
func labelOf(_ el:AXUIElement) -> String? {
    for k in ["AXTitle","AXDescription","AXHelp","AXPlaceholderValue","AXValue","AXIdentifier"] {
        if k == "AXValue" {
            let role:String = attr(el,"AXRole") ?? ""
            if ["AXTextField","AXTextArea","AXSearchField","AXComboBox","AXStaticText"].contains(role) {continue}
        }
        if let value:String = attr(el,k) {
            let trimmed = value.trimmingCharacters(in:.whitespacesAndNewlines)
            if !trimmed.isEmpty {return String(trimmed.prefix(76))}
        }
    }
    return nil
}

/// Ask Chromium / Electron apps to expose full webpage / DOM accessibility trees.
func enableEnhancedAccessibility(_ root:AXUIElement, bundleID:String?) {
    let bid = (bundleID ?? "").lowercased()
    let targets = [
        "com.google.chrome","com.brave.browser","company.thebrowser.browser",
        "com.microsoft.edgemac","com.vivaldi.vivaldi","com.operasoftware.opera",
        "com.microsoft.vscode","com.tinyspeck.slackmacgap","com.hnc.discord",
        "notion.id","com.spotify.client","com.linear","md.obsidian"
    ]
    if targets.contains(bid) || bid.contains("electron") || bid.contains("chromium") || bid.contains("chrome") {
        _ = AXUIElementSetAttributeValue(root,"AXEnhancedUserInterface" as CFString,kCFBooleanTrue)
    }
}

private let interactiveRoles:Set<String> = [
    "AXButton","AXCheckBox","AXRadioButton","AXLink","AXPopUpButton",
    "AXMenuButton","AXDisclosureTriangle","AXSwitch","AXMenuItem",
    "AXTab","AXTextField","AXTextArea","AXComboBox","AXSearchField"
]

func scan(_ window:AXUIElement) -> [Control] {
    guard let bounds = frameOf(window) else {return []}
    var chromeFound:[Control] = []
    var webFound:[Control] = []
    var seen = Set<String>()
    var queue:[(AXUIElement, Bool)] = [(window, false)]
    var webQueue:[AXUIElement] = []
    var cursor = 0
    var visited = 0
    let maxNodes = 900
    let maxChrome = 20
    let maxWeb = 45
    let maxTotal = 60
    let deadline = Date().addingTimeInterval(0.35)

    func record(_ el:AXUIElement, role:String, inWeb:Bool) {
        guard interactiveRoles.contains(role),
              let rect = frameOf(el),
              bounds.contains(CGPoint(x:rect.midX,y:rect.midY)),
              let name = labelOf(el) ?? (role == "AXSearchField" ? "Search" : nil),
              attr(el,"AXEnabled") as Bool? != false else {return}
        let control = Control(item:el,label:name,frame:rect,windowBounds:bounds,inWebArea:inWeb)
        let dedupKey = "\(name.lowercased())|\(control.normX/12)|\(control.normY/12)"
        guard seen.insert(dedupKey).inserted else {return}
        if inWeb {
            if webFound.count < maxWeb {webFound.append(control)}
        } else {
            if chromeFound.count < maxChrome {chromeFound.append(control)}
        }
    }

    // Pass 1: Walk window chrome & locate any AXWebArea roots immediately.
    while !Task.isCancelled && cursor < queue.count && visited < 420 && Date() < deadline {
        let (el, inWeb) = queue[cursor]; cursor += 1; visited += 1
        let role:String = attr(el,"AXRole") ?? ""
        if (attr(el,"AXSubrole") as String?) == "AXSecureTextField" || role == "AXSecureTextField" || (attr(el,"AXHidden") as Bool? == true) {continue}
        if role == "AXWebArea" {
            webQueue.append(el)
            continue
        }
        record(el, role:role, inWeb:inWeb)
        if !inWeb && chromeFound.count >= maxChrome && !webQueue.isEmpty {continue}
        if queue.count < 420 {
            let kids:[AXUIElement] = attr(el,"AXChildren") ?? []
            for kid in kids.prefix(420 - queue.count) {
                queue.append((kid, inWeb))
            }
        }
    }

    // Pass 2: Prioritize scanning visible in-viewport webpage DOM controls inside AXWebArea.
    var wCursor = 0
    while !Task.isCancelled && wCursor < webQueue.count && visited < maxNodes && webFound.count < maxWeb && Date() < deadline {
        let el = webQueue[wCursor]; wCursor += 1; visited += 1
        let role:String = attr(el,"AXRole") ?? ""
        if (attr(el,"AXSubrole") as String?) == "AXSecureTextField" || role == "AXSecureTextField" || (attr(el,"AXHidden") as Bool? == true) {continue}
        record(el, role:role, inWeb:true)
        if webQueue.count < (maxNodes - cursor) {
            let kids:[AXUIElement] = attr(el,"AXChildren") ?? []
            if !kids.isEmpty {
                let remaining = max(0, (maxNodes - cursor) - webQueue.count)
                for kid in kids.prefix(remaining) {
                    webQueue.append(kid)
                }
            }
        }
    }

    // Combine webpage controls first when present so web app UI (e.g. Reddit chat, Gmail) is front and center.
    if !webFound.isEmpty {
        let combined = webFound + chromeFound
        return Array(combined.prefix(maxTotal))
    }
    return Array(chromeFound.prefix(maxTotal))
}

/// Ultra-fast (<25 ms typical) early-exit AX search: returns immediately on first exact match.
func findControlFast(_ window:AXUIElement, matching query:String) -> Control? {
    guard let bounds = frameOf(window) else {return nil}
    let q = query.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
    guard !q.isEmpty else {return nil}
    var queue = [window]
    var cursor = 0
    let deadline = Date().addingTimeInterval(0.09)
    var partial:Control? = nil
    while !Task.isCancelled && cursor < queue.count && cursor < 500 && Date() < deadline {
        let el = queue[cursor]; cursor += 1
        let role:String = attr(el,"AXRole") ?? ""
        if (attr(el,"AXSubrole") as String?) == "AXSecureTextField" || role == "AXSecureTextField" || (attr(el,"AXHidden") as Bool? == true) {continue}
        if interactiveRoles.contains(role),
           let rect = frameOf(el),
           bounds.contains(CGPoint(x:rect.midX,y:rect.midY)),
           let name = labelOf(el),
           attr(el,"AXEnabled") as Bool? != false {
            let low = name.lowercased()
            if low == q {
                return Control(item:el,label:name,frame:rect,windowBounds:bounds,inWebArea:false)
            }
            if partial == nil && low.contains(q) {
                partial = Control(item:el,label:name,frame:rect,windowBounds:bounds,inWebArea:false)
            }
        }
        if queue.count < 500 {
            let kids:[AXUIElement] = attr(el,"AXChildren") ?? []
            queue.append(contentsOf:kids.prefix(500 - queue.count))
        }
    }
    return partial
}

/// App-targeted AX hit test (works even when the app is unfocused in Background Mode, inspired by Freefall AX.swift).
func elementOrDeepest(at point:CGPoint, in root:AXUIElement) -> AXUIElement? {
    var direct:AXUIElement?
    if AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &direct) == .success, let el = direct {
        let role:String = attr(el, "AXRole") ?? ""
        let containers:Set<String> = ["AXApplication","AXWindow","AXGroup","AXScrollArea","AXSplitGroup","AXLayoutArea"]
        if !containers.contains(role), frameOf(el)?.contains(point) == true {return el}
    }
    var roots:[AXUIElement] = []
    if let wins:[AXUIElement] = attr(root, "AXWindows") {roots.append(contentsOf:wins)}
    if let fw:AXUIElement = attr(root, "AXFocusedWindow"), !roots.contains(where:{CFEqual($0, fw)}) {roots.append(fw)}
    var stack = roots.filter {frameOf($0)?.contains(point) == true}
    var best:(AXUIElement, CGFloat)? = nil
    var seen = 0
    let deadline = Date().addingTimeInterval(0.12)
    while let node = stack.popLast(), seen < 1200 && Date() < deadline {
        seen += 1
        guard let f = frameOf(node), f.contains(point) else {continue}
        let area = f.width * f.height
        if best == nil || area <= best!.1 {best = (node, area)}
        if let kids:[AXUIElement] = attr(node, "AXChildren") {stack.append(contentsOf:kids)}
    }
    return best?.0 ?? direct
}

struct LiveOverlayBadge: Equatable {
    let x:Int
    let y:Int
    let text:String

    var quantized:LiveOverlayBadge {
        LiveOverlayBadge(x:(x / 12) * 12, y:(y / 12) * 12, text:text)
    }
}

@MainActor final class Marks {
    var panels:[NSPanel] = []
    var flashPanels:[NSPanel] = []
    private var lastLiveBounds:CGRect?
    private var lastLiveBadges:[LiveOverlayBadge] = []
    func clear() {
        panels.forEach{$0.orderOut(nil)}
        panels.removeAll()
        lastLiveBounds = nil
        lastLiveBadges = []
    }
    func updateLiveBadges(_ items:[LiveOverlayBadge], in bounds:CGRect) {
        let q = items.map(\.quantized)
        if let lastBounds = lastLiveBounds, lastBounds == bounds, lastLiveBadges == q {
            return
        }
        clear()
        lastLiveBounds = bounds
        lastLiveBadges = q
        for item in items {
            drawLabel(normX:item.x, normY:item.y, text:item.text, in:bounds)
        }
    }
    func draw(_ controls:[Control]) {
        clear()
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        for (i,c) in controls.enumerated() {
            let f = NSRect(x:c.frame.minX-5,y:top-c.frame.minY-15,width:26,height:20)
            let panel = makeOverlayPanel(f)
            let label = NSTextField(labelWithString:String(i+1))
            label.alignment = .center; label.textColor = .black
            label.font = .monospacedDigitSystemFont(ofSize:14,weight:.bold)
            label.wantsLayer = true; label.layer?.backgroundColor = NSColor(red:0.47,green:1,blue:0.79,alpha:1).cgColor
            label.layer?.cornerRadius = 6
            panel.contentView = label; panel.orderFrontRegardless(); panels.append(panel)
        }
    }
    /// Show a brief animated click-ripple ring at the screen point (CG top-left coordinates) where Blueski acted.
    func flash(at point:CGPoint) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let size:CGFloat = 46
        let f = NSRect(x:point.x - size/2, y:top - point.y - size/2, width:size, height:size)
        let panel = makeOverlayPanel(f)
        let view = NSView(frame:NSRect(x:0,y:0,width:size,height:size))
        view.wantsLayer = true

        let inner:CGFloat = 24
        let inset = (size - inner) / 2
        let ring = CAShapeLayer()
        ring.frame = CGRect(x:inset, y:inset, width:inner, height:inner)
        ring.path = CGPath(ellipseIn:CGRect(x:0, y:0, width:inner, height:inner), transform:nil)
        ring.fillColor = NSColor(red:0.42,green:0.86,blue:1.0,alpha:0.22).cgColor
        ring.strokeColor = NSColor(red:0.46,green:0.88,blue:1.0,alpha:0.96).cgColor
        ring.lineWidth = 2.5
        ring.opacity = 0
        view.layer?.addSublayer(ring)

        let scale = CABasicAnimation(keyPath:"transform.scale")
        scale.fromValue = 0.50
        scale.toValue = 1.75
        let fade = CABasicAnimation(keyPath:"opacity")
        fade.fromValue = 0.96
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.42
        group.timingFunction = CAMediaTimingFunction(name:.easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey:"ripple")

        if let glow = MetalInkSurface.shared.renderGlowImage(size:96) {
            let glowLayer = CALayer()
            glowLayer.frame = view.bounds
            glowLayer.contents = glow
            glowLayer.opacity = 0.0
            view.layer?.insertSublayer(glowLayer, below:ring)
            let gAnim = CABasicAnimation(keyPath:"opacity")
            gAnim.fromValue = 0.85
            gAnim.toValue = 0.0
            gAnim.duration = 0.38
            gAnim.timingFunction = CAMediaTimingFunction(name:.easeOut)
            gAnim.fillMode = .forwards
            gAnim.isRemovedOnCompletion = false
            glowLayer.add(gAnim, forKey:"glow")
        }

        panel.contentView = view
        panel.orderFrontRegardless()
        flashPanels.append(panel)
        Task { @MainActor [weak self, weak panel] in
            try? await Task.sleep(nanoseconds:460_000_000)
            if let panel {
                panel.orderOut(nil)
                self?.flashPanels.removeAll{$0 === panel}
            }
        }
    }

    private func presentAnimated(_ panel:NSPanel, autoClearAfter:TimeInterval?) {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panels.append(panel)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name:.easeOut)
            panel.animator().alphaValue = 1
        }
        guard let autoClearAfter else {return}
        Task { @MainActor [weak self, weak panel] in
            try? await Task.sleep(nanoseconds:UInt64(autoClearAfter * 1_000_000_000))
            guard let panel, let self, self.panels.contains(where:{$0 === panel}) else {return}
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self, weak panel] in
                Task { @MainActor in
                    guard let panel else {return}
                    panel.orderOut(nil)
                    self?.panels.removeAll{$0 === panel}
                }
            }
        }
    }

    private func makeOverlayPanel(_ rect:NSRect) -> NSPanel {
        let panel = NSPanel(contentRect:rect, styleMask:[.borderless,.nonactivatingPanel], backing:.buffered, defer:false)
        panel.backgroundColor = .clear; panel.isOpaque = false; panel.level = .floating
        panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }

    /// Draw a sleek floating highlight box over a normalized 0..1000 rectangle inside `bounds` (CG top-left coords).
    func drawBox(normX:Int, normY:Int, normW:Int, normH:Int, text:String? = nil, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let x = bounds.minX + bounds.width * CGFloat(min(1000, max(0, normX))) / 1000.0
        let y = bounds.minY + bounds.height * CGFloat(min(1000, max(0, normY))) / 1000.0
        let w = max(24, bounds.width * CGFloat(min(1000, max(10, normW))) / 1000.0)
        let h = max(20, bounds.height * CGFloat(min(1000, max(10, normH))) / 1000.0)
        let f = NSRect(x:x, y:top - (y + h), width:w, height:h)
        let panel = makeOverlayPanel(f)
        let box = NSView(frame:NSRect(origin:.zero, size:f.size))
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor(red:0.22, green:0.78, blue:1.0, alpha:0.12).cgColor
        box.layer?.borderColor = NSColor(red:0.35, green:0.86, blue:1.0, alpha:0.95).cgColor
        box.layer?.borderWidth = 3
        panel.contentView = box
        presentAnimated(panel, autoClearAfter:autoClearAfter)
        if let text, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            drawLabel(normX:normX, normY:max(0, normY - 28), text:text, in:bounds, autoClearAfter:autoClearAfter)
        }
    }

    /// Draw a floating cyan callout badge at a normalized 0..1000 coordinate inside `bounds`.
    func drawLabel(normX:Int, normY:Int, text:String, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let trimmed = String(text.trimmingCharacters(in:.whitespacesAndNewlines).prefix(96))
        guard !trimmed.isEmpty else {return}
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let px = bounds.minX + bounds.width * CGFloat(min(1000, max(0, normX))) / 1000.0
        let py = bounds.minY + bounds.height * CGFloat(min(1000, max(0, normY))) / 1000.0
        let font = NSFont.systemFont(ofSize:13, weight:.semibold)
        let sz = (trimmed as NSString).size(withAttributes:[.font:font])
        let w = min(360, ceil(sz.width) + 22)
        let h = ceil(sz.height) + 12
        let clampedX = min(max(bounds.minX + 6, px), max(bounds.minX + 6, bounds.maxX - w - 6))
        let clampedY = min(max(bounds.minY + h / 2 + 4, py), max(bounds.minY + h / 2 + 4, bounds.maxY - h / 2 - 4))
        let f = NSRect(x:clampedX, y:top - clampedY - h/2, width:w, height:h)
        let panel = makeOverlayPanel(f)
        let container = NSView(frame:NSRect(origin:.zero, size:f.size))
        container.wantsLayer = true
        container.layer?.cornerRadius = h / 2
        container.layer?.backgroundColor = NSColor(red:0.05, green:0.12, blue:0.22, alpha:0.92).cgColor
        container.layer?.borderColor = NSColor(red:0.42, green:0.86, blue:1.0, alpha:0.95).cgColor
        container.layer?.borderWidth = 1.5
        let lbl = NSTextField(labelWithString:trimmed)
        lbl.font = font
        lbl.textColor = .white
        lbl.alignment = .center
        lbl.frame = NSRect(x:10, y:(h - sz.height) / 2 - 1, width:w - 20, height:sz.height + 2)
        container.addSubview(lbl)
        panel.contentView = container
        presentAnimated(panel, autoClearAfter:autoClearAfter)
    }

    /// Draw a sleek cyan pointing arrow/line from (x1,y1) to (x2,y2) in normalized 0..1000 coordinates.
    func drawLine(x1:Int, y1:Int, x2:Int, y2:Int, text:String? = nil, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let p1 = CGPoint(x:bounds.minX + bounds.width * CGFloat(min(1000, max(0, x1))) / 1000.0,
                         y:bounds.minY + bounds.height * CGFloat(min(1000, max(0, y1))) / 1000.0)
        let p2 = CGPoint(x:bounds.minX + bounds.width * CGFloat(min(1000, max(0, x2))) / 1000.0,
                         y:bounds.minY + bounds.height * CGFloat(min(1000, max(0, y2))) / 1000.0)
        let minX = min(p1.x, p2.x) - 18
        let maxX = max(p1.x, p2.x) + 18
        let minY = min(p1.y, p2.y) - 18
        let maxY = max(p1.y, p2.y) + 18
        let f = NSRect(x:minX, y:top - maxY, width:max(36, maxX - minX), height:max(36, maxY - minY))
        let panel = makeOverlayPanel(f)
        let localStart = CGPoint(x:p1.x - minX, y:maxY - p1.y)
        let localEnd = CGPoint(x:p2.x - minX, y:maxY - p2.y)
        let view = ArrowOverlayView(frame:NSRect(origin:.zero, size:f.size), start:localStart, end:localEnd)
        panel.contentView = view
        presentAnimated(panel, autoClearAfter:autoClearAfter)
        if let text, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            drawLabel(normX:x1, normY:max(0, y1 - 24), text:text, in:bounds, autoClearAfter:autoClearAfter)
        }
    }

    /// Draw a sleek cyan circle annotation around a normalized 0..1000 center & radius (for Guide mode & ink).
    func drawCircle(normX:Int, normY:Int, normR:Int, text:String? = nil, in bounds:CGRect, autoClearAfter:TimeInterval? = nil) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let cx = bounds.minX + bounds.width * CGFloat(min(1000, max(0, normX))) / 1000.0
        let cy = bounds.minY + bounds.height * CGFloat(min(1000, max(0, normY))) / 1000.0
        let r = max(18, min(bounds.width, bounds.height) * CGFloat(min(400, max(15, normR))) / 1000.0)
        let d = r * 2
        let f = NSRect(x:cx - r, y:top - (cy + r), width:d, height:d)
        let panel = makeOverlayPanel(f)
        let ring = NSView(frame:NSRect(origin:.zero, size:f.size))
        ring.wantsLayer = true
        ring.layer?.cornerRadius = r
        ring.layer?.backgroundColor = NSColor(red:0.22, green:0.78, blue:1.0, alpha:0.10).cgColor
        ring.layer?.borderColor = NSColor(red:0.35, green:0.86, blue:1.0, alpha:0.96).cgColor
        ring.layer?.borderWidth = 3.5
        if let glow = MetalInkSurface.shared.renderGlowImage(size:96) {
            let halo = CALayer()
            halo.frame = ring.bounds
            halo.contents = glow
            halo.opacity = 0.65
            ring.layer?.addSublayer(halo)
        }
        panel.contentView = ring
        presentAnimated(panel, autoClearAfter:autoClearAfter)
        if let text, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            drawLabel(normX:normX, normY:max(0, normY - normR - 22), text:text, in:bounds, autoClearAfter:autoClearAfter)
        }
    }
}

private final class ArrowOverlayView: NSView {
    let start:CGPoint
    let end:CGPoint
    init(frame:NSRect, start:CGPoint, end:CGPoint) {
        self.start = start; self.end = end
        super.init(frame:frame)
        wantsLayer = true
    }
    @available(*, unavailable)
    required init?(coder:NSCoder) {fatalError()}
    override func draw(_ dirtyRect:NSRect) {
        let color = NSColor(red:0.28, green:0.82, blue:1.0, alpha:0.96)
        color.setStroke(); color.setFill()
        let line = NSBezierPath()
        line.lineWidth = 4.0
        line.lineCapStyle = .round
        line.move(to:start)
        line.line(to:end)
        line.stroke()

        let angle = atan2(end.y - start.y, end.x - start.x)
        let headLen:CGFloat = 14
        let spread:CGFloat = .pi / 6.5
        let head = NSBezierPath()
        head.move(to:end)
        head.line(to:CGPoint(x:end.x - headLen * cos(angle - spread), y:end.y - headLen * sin(angle - spread)))
        head.line(to:CGPoint(x:end.x - headLen * cos(angle + spread), y:end.y - headLen * sin(angle + spread)))
        head.close()
        head.fill()
    }
}

@MainActor func appURL(_ name:String) -> URL? {
    if name.lowercased() == "browser",let url = NSWorkspace.shared.urlForApplication(toOpen:URL(string:"https://example.com")!) {return url}
    let keys = ["vs code":"Visual Studio Code","vscode":"Visual Studio Code","text edit":"TextEdit","system preferences":"System Settings","safari browser":"Safari","browser":"Safari","files":"Finder","settings":"System Settings","chrome":"Google Chrome"]
    let target = keys[name.lowercased()] ?? name
    if let app = NSWorkspace.shared.runningApplications.first(where:{$0.activationPolicy == .regular && $0.localizedName?.caseInsensitiveCompare(target) == .orderedSame}),let url = app.bundleURL {return url}
    for dir in ["/Applications","/Applications/Utilities","/System/Applications","/System/Applications/Utilities","/System/Library/CoreServices",NSHomeDirectory()+"/Applications"] {
        let root = URL(fileURLWithPath:dir)
        if let file = (try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil))?.first(where:{$0.lastPathComponent.caseInsensitiveCompare(target+".app") == .orderedSame}) {return file}
    }
    return nil
}

/// Arrange/snap the frontmost app window (Benson-style Tier-0 tiling) cleanly without browser animation lag.
func arrangeFrontmostWindow(_ layout:WindowTileLayout, visibleBoundsTopLeft:CGRect, app:NSRunningApplication? = NSWorkspace.shared.frontmostApplication) -> Bool {
    guard let app, let appBundle = app.bundleIdentifier?.lowercased(),
          appBundle != Bundle.main.bundleIdentifier?.lowercased() else { return false }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(appEl, 0.25)
    guard let win:AXUIElement = attr(appEl, kAXFocusedWindowAttribute as String) else { return false }
    AXUIElementSetMessagingTimeout(win, 0.25)

    let target:CGRect
    switch layout {
    case .leftHalf:
        target = CGRect(x:visibleBoundsTopLeft.minX, y:visibleBoundsTopLeft.minY, width:floor(visibleBoundsTopLeft.width / 2.0), height:visibleBoundsTopLeft.height)
    case .rightHalf:
        let halfW = floor(visibleBoundsTopLeft.width / 2.0)
        target = CGRect(x:visibleBoundsTopLeft.minX + halfW, y:visibleBoundsTopLeft.minY, width:visibleBoundsTopLeft.width - halfW, height:visibleBoundsTopLeft.height)
    case .maximize:
        target = visibleBoundsTopLeft
    }

    var origin = target.origin
    var size = target.size
    guard let posVal = AXValueCreate(.cgPoint, &origin), let sizeVal = AXValueCreate(.cgSize, &size) else { return false }
    let wasEnhanced = (attr(appEl, "AXEnhancedUserInterface") as Bool?) == true
    if wasEnhanced { _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
    defer {
        if wasEnhanced { _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    }
    let r1 = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
    let r2 = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
    _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
    return r1 == .success || r2 == .success
}
