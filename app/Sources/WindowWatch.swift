import AppKit
import ApplicationServices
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

/// Pure helpers for event-driven Accessibility focus/security detection.
enum AXFocusCheck {
    static let watchedNotifications: [String] = [
        kAXFocusedUIElementChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification
    ]

    static func isSecureField(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }
}

/// Clean-room event-driven focus & secure-field monitor using `NSWorkspace` + `AXObserver`.
/// Fires immediately on app switch, window change, or focus moving into a secure field
/// instead of waiting for the next 450 ms polling tick.
@MainActor final class AXFocusObserver {
    private var workspaceToken: NSObjectProtocol?
    private var axObserver: AXObserver?
    private var observedAppElement: AXUIElement?
    private var observedRunLoopSource: CFRunLoopSource?
    private var onFocusLost: (() -> Void)?
    private var activePID: pid_t = 0
    private var activeWindowID: CGWindowID = 0

    func start(pid: pid_t, windowID: CGWindowID, onFocusLost: @escaping () -> Void) {
        stop()
        self.activePID = pid
        self.activeWindowID = windowID
        self.onFocusLost = onFocusLost

        workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let app, app.processIdentifier != self.activePID {
                    self.triggerLost()
                }
            }
        }

        guard AXIsProcessTrusted() else { return }
        var created: AXObserver?
        let cb: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let box = Unmanaged<AXFocusObserver>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            let isElementEvent = (notifName == kAXFocusedUIElementChangedNotification)
            var role: String?
            var subrole: String?
            if isElementEvent {
                AXUIElementSetMessagingTimeout(element, 0.05)
                role = attr(element, "AXRole")
                subrole = attr(element, "AXSubrole")
            }
            Task { @MainActor [weak box] in
                guard let box else { return }
                if isElementEvent {
                    if AXFocusCheck.isSecureField(role: role, subrole: subrole) {
                        box.triggerLost()
                    }
                } else if WindowReader.firstWindow(box.activePID) != box.activeWindowID {
                    box.triggerLost()
                }
            }
        }
        guard AXObserverCreate(pid, cb, &created) == .success, let observer = created else { return }
        let appElem = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var attachedAny = false
        for notif in AXFocusCheck.watchedNotifications {
            if AXObserverAddNotification(observer, appElem, notif as CFString, refcon) == .success {
                attachedAny = true
            }
        }
        guard attachedAny else { return }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        axObserver = observer
        observedAppElement = appElem
        observedRunLoopSource = source
    }

    private func triggerLost() {
        let handler = onFocusLost
        stop()
        handler?()
    }

    func stop() {
        if let token = workspaceToken {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            workspaceToken = nil
        }
        if let observer = axObserver, let appElem = observedAppElement {
            for notif in AXFocusCheck.watchedNotifications {
                _ = AXObserverRemoveNotification(observer, appElem, notif as CFString)
            }
        }
        if let source = observedRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            observedRunLoopSource = nil
        }
        axObserver = nil
        observedAppElement = nil
        onFocusLost = nil
        activePID = 0
        activeWindowID = 0
    }
}

/// Owned by one reasoning turn. No frame history or uploads from the sampler.
/// Combines instant event-driven `AXFocusObserver` invalidation with periodic pixel-drift checks.
@MainActor final class WindowWatch {
    static var enabled:Bool {UserDefaults.standard.object(forKey:"windowWatch") as? Bool ?? false}
    private var worker:Task<Void,Never>?
    private let focusObserver = AXFocusObserver()
    private var scope = UUID()
    private var drift:WindowDrift?
    private(set) var lostFocus = false
    var stale:Bool {lostFocus || drift?.stale == true}

    func stop() {
        scope = UUID()
        focusObserver.stop()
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
        focusObserver.start(pid:pid, windowID:window) { [weak self, weak session] in
            guard let self, self.scope == epoch, let session, session.generation == token else { return }
            self.lostFocus = true
            self.worker?.cancel()
            self.worker = nil
        }
        worker = Task { [weak self, weak session] in
            while !Task.isCancelled {
                do {try await Task.sleep(nanoseconds:450_000_000)} catch {return}
                guard let self, let session, self.scope == epoch, session.generation == token,
                      session.busy, session.goal != nil, session.pending == nil,
                      session.visionEnabled, session.executionMode == .drive, Self.enabled else {return}
                guard session.target?.processIdentifier == pid, session.target?.isActive == true,
                      WindowReader.firstWindow(pid) == window, CGPreflightScreenCaptureAccess() else {
                    self.lostFocus = true
                    self.focusObserver.stop()
                    return
                }
                let root = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(root,0.05)
                if let field:AXUIElement = attr(root,"AXFocusedUIElement") {
                    AXUIElementSetMessagingTimeout(field,0.05)
                    if AXFocusCheck.isSecureField(role:attr(field,"AXRole"), subrole:attr(field,"AXSubrole")) {
                        self.lostFocus = true
                        self.focusObserver.stop()
                        return
                    }
                }
                guard let image = try? await WindowReader.capture(pid,maxEdge:800),
                      !Task.isCancelled, self.scope == epoch, session.generation == token,
                      session.target?.isActive == true, WindowReader.firstWindow(pid) == window,
                      let sample = FrameGate.sample(image) else {
                    // Only flag lostFocus when the app actually lost focus; ignore transient ScreenCaptureKit frame drops.
                    if self.scope == epoch, session.target?.isActive != true {
                        self.lostFocus = true
                        self.focusObserver.stop()
                    }
                    continue
                }
                self.drift?.observe(sample)
            }
        }
    }
}
