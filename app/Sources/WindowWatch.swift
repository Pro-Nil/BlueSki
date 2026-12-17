import AppKit
import Foundation

/// Compare to the frame the model actually saw. Ignore isolated cursor/caret flicker.
struct WindowDrift {
    let reference:[UInt8]
    private var consecutive = 0
    private(set) var stale = false

    init(reference:[UInt8]) {
        self.reference = reference
    }

    mutating func observe(_ frame:[UInt8]) {
        let fraction = FrameGate.diff(before:reference,after:frame,threshold:18)?.changedFraction ?? 0
        consecutive = fraction >= 0.12 ? consecutive + 1 : 0
        stale = fraction >= 0.35 || consecutive >= 3
    }
}

/// Owned by one reasoning turn. No frame history or uploads from the sampler.
@MainActor final class WindowWatch {
    static var enabled:Bool {UserDefaults.standard.object(forKey:"windowWatch") as? Bool ?? false}
    private var worker:Task<Void,Never>?
    private var scope = UUID()
    private var drift:WindowDrift?
    private(set) var lostFocus = false
    var stale:Bool {lostFocus || drift?.stale == true}

    func stop() {
        scope = UUID()
        worker?.cancel()
        worker = nil
        drift = nil
        lostFocus = false
    }

    func start(_ session:Session, view:Observation) {
        stop()
        guard session.visionEnabled, session.trusted, session.executionMode == .drive,
              Self.enabled,
              view.focus != "secure", let grid = view.rawGrid, let window = view.captureID,
              let pid = session.target?.processIdentifier else {return}
        let epoch = scope
        let token = session.generation
        drift = WindowDrift(reference:grid)
        worker = Task { [weak self, weak session] in
            while !Task.isCancelled {
                do {try await Task.sleep(nanoseconds:450_000_000)} catch {return}
                guard let self, let session, self.scope == epoch, session.generation == token,
                      session.busy, session.goal != nil, session.pending == nil,
                      session.visionEnabled, session.executionMode == .drive, Self.enabled else {return}
                guard session.target?.processIdentifier == pid, session.target?.isActive == true,
                      WindowReader.firstWindow(pid) == window, CGPreflightScreenCaptureAccess() else {
                    self.lostFocus = true
                    return
                }
                let root = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(root,0.05)
                if let field:AXUIElement = attr(root,"AXFocusedUIElement") {
                    AXUIElementSetMessagingTimeout(field,0.05)
                    let role:String? = attr(field,"AXRole")
                    let subrole:String? = attr(field,"AXSubrole")
                    if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                        self.lostFocus = true
                        return
                    }
                }
                guard let image = try? await WindowReader.capture(pid,maxEdge:800),
                      !Task.isCancelled, self.scope == epoch, session.generation == token,
                      session.target?.isActive == true, WindowReader.firstWindow(pid) == window,
                      let sample = FrameGate.sample(image) else {
                    // Only flag lostFocus when the app actually lost focus; ignore transient ScreenCaptureKit frame drops.
                    if self.scope == epoch, session.target?.isActive != true {self.lostFocus = true}
                    continue
                }
                self.drift?.observe(sample)
            }
        }
    }
}
