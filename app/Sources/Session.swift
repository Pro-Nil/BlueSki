import AppKit
import AVFoundation
import SwiftUI

/// Three-state post-action verification transparency for asynchronous real-time turns.
enum VerificationBadge: String, Equatable, Sendable {
    case executed = "Executed"
    case verified = "Verified"
    case needsAttention = "Needs attention"
}

@MainActor final class Session: ObservableObject {
    @Published var provider = ModelConfig()
    @Published var agents = false
    @Published var settingsOpen = false
    @Published var channel:AgentConnection?
    let socket = AgentSocket()
    var showAgent:(()->Void)?
    var agentTimer:Task<Void,Never>?
    var agentAction:(() async throws -> (String,String?))?
    let speaker = AVSpeechSynthesizer()
    @Published var quietActions = UserDefaults.standard.object(forKey:"quietActions") as? Bool ?? true {
        didSet {UserDefaults.standard.set(quietActions,forKey:"quietActions")}
    }
    @Published var readReplies = false {
        didSet {
            if !readReplies {RealtimeAudio.shared.flushPlayback()}
        }
    }
    @Published var speaking = false
    @Published var text = ""
    @Published var goal:Goal?
    @Published var visionEnabled:Bool = {
        if UserDefaults.standard.object(forKey:"windowVision") != nil {
            return UserDefaults.standard.bool(forKey:"windowVision")
        }
        return CGPreflightScreenCaptureAccess()
    }() {
        didSet {prewarmTask?.cancel(); windowCache = nil; UserDefaults.standard.set(visionEnabled,forKey:"windowVision")}
    }
    @Published var autoRun:Bool = {
        if UserDefaults.standard.object(forKey:"autoRun") != nil {
            return UserDefaults.standard.bool(forKey:"autoRun")
        }
        return true
    }() {
        didSet {UserDefaults.standard.set(autoRun,forKey:"autoRun")}
    }
    @Published var privateSession = false {
        didSet {
            guard oldValue != privateSession else {return}
            if privateSession && liveAudioActive {stopNativeRealtimeVoice()}
            conversation = []
            taskContext.clear()
            prewarmTask?.cancel()
            windowCache = nil
            pendingCameraImage = nil
            capturedPointerAtRelease = nil
            liveBurstUntil = 0
            forget()
            HarnessRuntime.shared.reset()
            GeminiLiveClient.shared.reset()
        }
    }
    @Published var executionMode:ExecutionMode = .drive
    var demoRestoreMode:ExecutionMode? = nil
    @Published var pushToTalkActive = false
    @Published var activeHost = ""
    var conversation:[String] = []
    var taskContext = TaskContext()
    var recentSite = RecentSite()
    var lastSubmitted = ""
    var lastScroll:(direction:Int, amount:Int, at:TimeInterval)?
    var activeReflex:(id:String, intent:String, app:String, host:String)?
    var actionStartTime:TimeInterval = 0
    var firstDispatchMs:Int?
    struct CapturedPointer {
        let point:CGPoint
        let at:TimeInterval
    }
    var capturedPointerAtRelease:CapturedPointer?
    var liveBurstUntil:TimeInterval = 0

    func capturePointerForSpeechEnd(now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        capturedPointerAtRelease = CapturedPointer(point:CGEvent(source:nil)?.location ?? .zero, at:now)
    }

    func consumeEffectivePointer(
        fallback:CGPoint? = nil,
        now:TimeInterval = ProcessInfo.processInfo.systemUptime,
        maxAge:TimeInterval = 3.0
    ) -> CGPoint {
        defer {capturedPointerAtRelease = nil}
        if let cap = capturedPointerAtRelease, now - cap.at <= maxAge {
            return cap.point
        }
        return fallback ?? (CGEvent(source:nil)?.location ?? .zero)
    }

    func markLiveActionBurst(now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        liveBurstUntil = max(liveBurstUntil, now + 2.0)
    }
    struct WindowCache {
        let pid:pid_t
        let windowID:CGWindowID?
        let controls:[Control]
        let ocr:[ScreenText]
        let image:CGImage?
        let page:PageInfo
        let at:TimeInterval
    }
    var windowCache:WindowCache?
    var prewarmTask:Task<Void,Never>?
    var decide:((Goal,Observation) async throws -> Decision)?
    @Published var status = "Describe a task or ask about this window."
    @Published var target = NSWorkspace.shared.frontmostApplication
    @Published var controls:[Control] = []
    @Published var listening = false
    @Published var busy = false
    @Published var expanded = false
    @Published var toastVisible = false
    var toastTask:Task<Void,Never>?
    @Published var approval = ""
    @Published var help = false
    @Published var trusted = AXIsProcessTrusted()
    @Published var focus = UUID()
    @Published var output = ""
    @Published var outputTitle = ""
    @Published var needsScreen = false
    var snapshot = ""
    var snapshotID:CGWindowID?
    func forget() {output = "";snapshot = "";snapshotID = nil;needsScreen = false}
    func inspect(_ command:Command) async -> Bool {
        guard let app = target,app.isActive else {status = "Choose a window first.";return false}
        let pid = app.processIdentifier
        clear();output = "";needsScreen = false
        do {
            if command == .read || snapshot.isEmpty || WindowReader.firstWindow(pid) != snapshotID {
                forget()
                guard CGPreflightScreenCaptureAccess() else {needsScreen = true;throw ScreenIssue.permission}
                status = "Reading the front window of "+name+"…"
                let id = WindowReader.firstWindow(pid)
                let result = try await WindowReader.read(pid)
                try Task.checkCancellation()
                guard app.isActive, id != nil, WindowReader.firstWindow(pid) == id else {throw ScreenIssue.window}
                snapshot = result;snapshotID = id
            }
            outputTitle = "WINDOW TEXT"
            output = snapshot
            switch command {
            case .ask(let q):
                status = "Thinking on device…"
                let result = try await LocalBrain.answer(q,text:snapshot)
                try Task.checkCancellation()
                guard app.isActive, WindowReader.firstWindow(pid) == snapshotID else {forget();throw ScreenIssue.window}
                outputTitle = "LOCAL AI  ·  CHECK IMPORTANT DETAILS"
                output = result
            case .search(let q):
                outputTitle = "MATCHING LINES"
                let lines = snapshot.components(separatedBy:.newlines).filter{$0.localizedCaseInsensitiveContains(q)}
                output = lines.isEmpty ? "No matching text." : lines.joined(separator:"\n")
            default:break
            }
            status = "Using a snapshot of "+name+". Read again to refresh."
            return true
        } catch {
            if !Task.isCancelled {status = error.localizedDescription}
            return false
        }
    }
    let marks = Marks()
    let companion = CompanionOverlay()
    let confirmPill = ConfirmPillController()
    let camera = CameraController()
    var pendingCameraImage:CGImage?
    let voice:SpeechSource
    init(source:SpeechSource? = nil, loadSavedProvider:Bool = false) {
        voice = source ?? CompositeVoice()
        if loadSavedProvider {
            let saved = ModelConfig.loadSaved()
            provider = saved
            if UserDefaults.standard.string(forKey:"selectedBackend") == nil {
                let hasCodexAuth = FileManager.default.fileExists(atPath:NSHomeDirectory()+"/.codex/auth.json")
                if CLILocator.binary(for:.codexCLI) != nil && hasCodexAuth {
                    provider.backend = .codexCLI
                    provider.model = CLILocator.defaultModel(for:.codexCLI)
                } else if CLILocator.binary(for:.antigravity) != nil {
                    provider.backend = .antigravity
                    provider.model = CLILocator.defaultModel(for:.antigravity)
                }
            }
            let stt = STTEngineKind.selected
            if stt != .apple && LocalSTTConfig.isAvailable(stt) {
                WarmLocalSTTServer.shared.prewarm(engine:stt)
            }
        }
    }
    @Published var handsFree = false
    @Published var liveAudioActive = false
    @Published var verificationState:VerificationBadge?
    @Published var heard = ""
    var voiceTask:Task<Void,Never>?
    var liveVideoTask:Task<Void,Never>?
    var lastInterruptMs:Int = 0
    var turn = UUID()
    var liveTurnGeneration = UUID()
    var lastCompletedVerifyToken = UUID()

    static var nativeRealtimeVoice:Bool {
        if UserDefaults.standard.object(forKey:"nativeRealtimeVoice") != nil {
            return UserDefaults.standard.bool(forKey:"nativeRealtimeVoice")
        }
        return false
    }

    static var liveMediaConsentAccepted:Bool {
        get { UserDefaults.standard.bool(forKey:"liveMediaConsentAccepted") }
        set { UserDefaults.standard.set(newValue, forKey:"liveMediaConsentAccepted") }
    }
    var liveDictationActive = false
    var liveDictationCommitted = ""
    var liveDictationDesired = ""
    var liveDictationTask:Task<Void,Never>?
    var liveDictationTarget:InputTarget?
    var liveDictationAllowWeb = false
    var liveDictationShiftReturn = false
    var steps:[Command] = []
    var pending:(() async throws -> String)?
    var movePanel:((Bool)->Void)?
    var panelContains:((CGPoint)->Bool)?
    var pointer = CGPoint.zero
    var returning = false
    func restorePanel() {
        if returning {returning = false;movePanel?(false)}
    }
    func updatePermission() {
        let now = AXIsProcessTrusted()
        if now != trusted {
            trusted = now
            status = now ? "Accessibility enabled. Choose your target app." : "Accessibility is off. Enable access to control apps."
        }
    }
    func requestPermission() {
        let options = ["AXTrustedCheckOptionPrompt":true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }
    var run:Task<Void,Never>?
    var generation = UUID()
    var scannedWindow:AXUIElement?
    var ownLaunch = false
    var name:String {target?.localizedName ?? "Select an app"}
    func flashToast(duration:TimeInterval = 2.6) {
        toastTask?.cancel()
        toastVisible = true
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds:UInt64(duration * 1_000_000_000))
            guard let self, !Task.isCancelled else {return}
            if !self.busy && self.pending == nil && self.channel == nil {
                self.toastVisible = false
            }
        }
    }
    func clear(keepCompanion:Bool = false) {
        marks.clear()
        if !keepCompanion {companion.hide()}
        confirmPill.dismiss()
        controls = []
        scannedWindow = nil
    }
    func stop(_ message:String = "Stopped.") {
        let tCancel = ProcessInfo.processInfo.systemUptime
        let wasActive = busy || liveAudioActive || goal != nil || run != nil
        if let restore = demoRestoreMode {
            executionMode = restore
            demoRestoreMode = nil
        }
        SpeculativeEngine.shared.cancel()
        prewarmTask?.cancel(); prewarmTask = nil
        stopNativeRealtimeVoice()
        HarnessRuntime.shared.cancelActive()
        GeminiLiveClient.shared.cancelActiveTurn()
        confirmPill.dismiss()
        companion.hide()
        declineAgent();settingsOpen = false;camera.close();pendingCameraImage = nil
        if speaking {speaker.stopSpeaking(at:.immediate);speaking = false}
        recentSite = RecentSite()
        activeReflex = nil
        verificationState = nil
        lastCompletedVerifyToken = UUID()
        liveTurnGeneration = UUID()
        goal = nil;conversation = [];taskContext.clear();generation = UUID(); run?.cancel(); run = nil; steps = []; pending = nil; approval = ""
        busy = false; ownLaunch = false; handsFree = false; pushToTalkActive = false; voice.manualEndOfSpeech = false; pauseVoice(); clear(); forget(); restorePanel(); status = message; focus = UUID()
        if wasActive {
            lastInterruptMs = Int(((ProcessInfo.processInfo.systemUptime - tCancel) * 1000).rounded())
        }
        if !expanded {flashToast(duration:1.6)}
    }
    func emergencyStop() {
        Events.releaseAllModifiers()
        stop("Emergency stop · Esc ×2")
    }
    func elapsedTag() -> String {
        guard actionStartTime > 0 else {return ""}
        let ms = Int(((ProcessInfo.processInfo.systemUptime - actionStartTime) * 1000).rounded())
        return ms >= 0 && ms < 120_000 ? " · \(ms) ms" : ""
    }
    /// Background pre-scan when panel shows or target switches so controls + 26ms OCR are already in RAM (0 ms wait).
    func prewarmWindow() {
        prewarmTask?.cancel()
        guard trusted, let app = target, app.isActive, !busy else {return}
        let pid = app.processIdentifier
        let winID = WindowReader.firstWindow(pid)
        let now = ProcessInfo.processInfo.systemUptime
        if let c = windowCache, c.pid == pid, c.windowID == winID, now - c.at < 1.2 {return}
        let canCapture = visionEnabled && canShareWindow(app) && CGPreflightScreenCaptureAccess()
        prewarmTask = Task { [weak self] in
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root,0.12)
            enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)
            let window:AXUIElement? = attr(root,"AXFocusedWindow")
            guard !Task.isCancelled, let window else {return}
            let focused:AXUIElement? = attr(root,"AXFocusedUIElement")
            if let focused {
                AXUIElementSetMessagingTimeout(focused, 0.08)
                let fRole:String = attr(focused,"AXRole") ?? ""
                let fSub:String = attr(focused,"AXSubrole") ?? ""
                if fRole == "AXSecureTextField" || fSub == "AXSecureTextField" {return}
            }
            async let foundControls = Task.detached(priority:.utility) {scan(window)}.value
            async let foundPage = Task.detached(priority:.utility) {BrowserContext.inspect(app:app, window:window)}.value
            var foundOCR:[ScreenText] = []
            var foundImage:CGImage? = nil
            if canCapture, let img = try? await WindowReader.capture(pid, maxEdge:800) {
                foundImage = img
                foundOCR = await Task.detached(priority:.utility) {WindowReader.recognizeWithCoords(img)}.value
            }
            let cList = await foundControls
            let pInfo = await foundPage
            guard let self, !Task.isCancelled, !self.busy,
                  self.target?.processIdentifier == pid,
                  WindowReader.firstWindow(pid) == winID else {return}
            self.windowCache = WindowCache(pid:pid, windowID:winID, controls:cList, ocr:foundOCR, image:foundImage, page:pInfo, at:ProcessInfo.processInfo.systemUptime)
            if let host = pInfo.host {self.activeHost = host}
        }
    }
    func freshCache(pid:pid_t, maxAge:TimeInterval = 2.5) -> WindowCache? {
        guard !WindowReader.excluded(NSRunningApplication(processIdentifier:pid)?.bundleIdentifier), let c = windowCache, c.pid == pid,
              c.windowID == WindowReader.firstWindow(pid),
              ProcessInfo.processInfo.systemUptime - c.at <= maxAge else {return nil}
        return c
    }
    func refresh() {
        updatePermission()
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {return}
        if app.processIdentifier != target?.processIdentifier {
            prewarmTask?.cancel(); prewarmTask = nil
            if !ownLaunch {stop("Target changed. Ready for a new command.")}
            target = app
            windowCache = nil
            if !BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:app.localizedName ?? "") {
                activeHost = ""
            }
        }
    }
    func liveBrowserHost() -> String? {
        guard let app = target, BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:name) else {return nil}
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = freshCache(pid:app.processIdentifier), let host = cached.page.host {
            activeHost = host
            return host
        }
        if trusted {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root,0.08)
            if let window:AXUIElement = attr(root,"AXFocusedWindow") {
                let page = BrowserContext.inspect(app:app, window:window)
                if let u = page.url {
                    recentSite.record(u,pid:app.processIdentifier,now:now)
                    activeHost = page.host ?? ""
                    return page.host
                }
            }
        }
        return recentSite.activeHost(pid:app.processIdentifier, now:now)
    }
    func submit(_ value:String) {
        if handsFree {pauseVoice()}
        defer {resumeVoice()}
        guard !busy && pending == nil && channel == nil && !settingsOpen else {return}
        // An older verification must never announce itself over the next command.
        lastCompletedVerifyToken = UUID()
        toastTask?.cancel()
        toastVisible = false
        verificationState = nil
        firstDispatchMs = nil
        let live = handsFree
        refresh()
        if live && !handsFree {return}
        if let source = LiveIntent.source(value,previewOpen:camera.isOpen,activeApp:name) {
            startLiveTask(value, source:source)
            return
        }
        pointer = consumeEffectivePointer()
        actionStartTime = ProcessInfo.processInfo.systemUptime
        lastSubmitted = value
        // Check explicit user-authored Saved Routines BEFORE any LLM call (runtime params are never persisted or sent to providers).
        do {
            if let routineMatch = try RoutineStore.shared.resolve(input:value, currentHost:self.liveBrowserHost()) {
                let needsAX = routineMatch.commands.contains { step in
                    switch step {case .siteSearch,.show,.point,.press,.key,.pointer,.pointerDouble,.pointerRight,.clickXY,.doubleClickXY,.rightClickXY,.dragXY,.scroll,.pixels,.pageScroll,.scrollMore,.scrollMoreScaled,.type:return true;default:return false}
                }
                if needsAX && !trusted && executionMode.allowsChanges {
                    status = "Desktop access is off. Enable Blueski to run routine “\(routineMatch.routine.name)”."
                    expanded = true
                    return
                }
                help = false; text = ""; steps = routineMatch.commands
                status = "Routine · \(routineMatch.routine.name)"
                if autoRun {expanded = false; toastVisible = true}
                next()
                return
            }
        } catch {
            status = error.localizedDescription
            flashToast(duration:3.0)
            return
        }
        // Avoid a synchronous browser Accessibility scan for context-independent gestures.
        let direct = VoiceTurn.independentGesture(value)
        let currentHost = direct ? nil : liveBrowserHost()
        let hasRecentScroll = lastScroll.map { ProcessInfo.processInfo.systemUptime - $0.at <= 15 } ?? false
        let lastScrollDir = lastScroll?.direction ?? 1
        let hasNumbers = !controls.isEmpty
        let strictPlan = Command.plan(
            value,
            currentHost:currentHost,
            hasRecentScroll:hasRecentScroll,
            lastScrollDirection:lastScrollDir,
            numbersShown:hasNumbers,
            installed:{ appURL($0) != nil },
            strictInstant:true
        )
        let plan:[Command]
        if !strictPlan.isEmpty {
            plan = strictPlan
        } else if !provider.ready {
            plan = Command.plan(
                value,
                currentHost:currentHost,
                hasRecentScroll:hasRecentScroll,
                lastScrollDirection:lastScrollDir,
                numbersShown:hasNumbers,
                installed:{ appURL($0) != nil },
                strictInstant:false
            )
        } else {
            let trimmed = value.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !trimmed.isEmpty else {return}
            plan = [.unknown(trimmed)]
        }
        if !direct && currentHost == nil {recentSite = RecentSite()}
        guard !plan.isEmpty else {return}
        guard plan.count <= 6 else {status = "Use six steps or fewer.";return}
        let utterance = value.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        let natural = ["where is ","where's ","where’s ","show me ","can you find ","could you find "].contains(where:utterance.hasPrefix) || plan.contains { step in
            switch step {
            case .unknown:return true
            case .open(let n):return appURL(n) == nil && (n.contains(" ") || n.contains("."))
            case .point(let n),.press(let n):return n.contains(" and ") || n.split(separator:" ").count > 5
            case .ask:return true
            default:return false
            }
        }
        if natural {
            // Check System-1 Frontier-Compiled Reflex Cache FIRST (<50 ms replay, zero LLM!) unless Private Session or context-dependent.
            if !privateSession, !VisualIntent.copyPrompt(value), !Command.isContextDependent(value),
               let reflex = ReflexEngine.shared.match(intent:value, app:name, host:currentHost ?? ""),
               let replaySteps = ReflexEngine.commands(from:reflex) {
                let needsAX = replaySteps.contains { step in
                    switch step {case .siteSearch,.show,.point,.press,.key,.pointer,.pointerDouble,.pointerRight,.clickXY,.doubleClickXY,.rightClickXY,.scroll,.pixels,.pageScroll,.scrollMore,.scrollMoreScaled,.type:return true;default:return false}
                }
                if !needsAX || trusted {
                    help = false; text = ""; activeReflex = (reflex.id, value, name, currentHost ?? ""); steps = replaySteps
                    if autoRun {expanded = false; toastVisible = true}
                    next()
                    return
                }
            }
            if VoiceTurn.isGenerativeWrite(value) && autoRun && trusted && (provider.ready || LocalBrain.available) && canStreamWriteIntoActiveField() {
                expanded = false; toastVisible = true
                beginLiveCompose(value)
                return
            }
            if provider.ready {
                let question = value.lowercased().hasPrefix("ask ") ? String(value.dropFirst(4)) : value
                if autoRun && !Planner.isPureQuestion(question) {expanded = false; toastVisible = true}
                let lead = autoRun && executionMode == .drive && decide == nil && !utterance.hasPrefix("ask ")
                    ? Command.navigationLead(question,installed:{appURL($0) != nil},currentHost:currentHost) : nil
                beginGoal(question,launch:lead);return
            }
        }
        for step in plan {
            if case .unknown = step {status = AgentError.unavailable.localizedDescription;help = true;expanded = true;return}
            if case let .visit(v) = step,let browser = v.browser,appURL(browser) == nil {status = "Couldn’t locate "+browser+". No tab was opened.";flashToast();return}
            if case let .open(n) = step,appURL(n) == nil {status = "Couldn’t locate "+n+" in Applications.";flashToast();return}
        }
        if plan.contains(where:{ switch $0 { case .pointer,.pointerDouble,.pointerRight:return true; default:return false } }),
           let underPanel = panelContains, underPanel(pointer) {
            status = "Move the pointer over your target and say “click” or submit with Return."
            return
        }
        if plan.contains(where:{ step in
            switch step {case .siteSearch,.show,.point,.press,.key,.pointer,.pointerDouble,.pointerRight,.clickXY,.doubleClickXY,.rightClickXY,.dragXY,.scroll,.pixels,.pageScroll,.scrollMore,.scrollMoreScaled,.type:return true;default:return false}
        }) && !trusted {
            status = "Desktop access is off. Enable Blueski, switch back to your app and retry."
            expanded = true
            return
        }
        help = false; text = ""; steps = plan
        let showsDrawerOutput = plan.contains { step in
            switch step {case .show,.read,.ask,.search,.point:return true;default:return false}
        }
        if autoRun && !showsDrawerOutput {expanded = false; toastVisible = true}
        next()
    }
    func next() {
        guard !steps.isEmpty else {
            let wasReflex = activeReflex != nil
            if wasReflex {
                status = "⚡ Reflex · " + status
                activeReflex = nil
            }
            if actionStartTime > 0 && decide == nil {
                let totalMs = Int(((ProcessInfo.processInfo.systemUptime - actionStartTime) * 1000).rounded())
                if totalMs >= 0 && totalMs < 60_000 {
                    LatencyTelemetry.record(TimingRecord(
                        ts:ISO8601DateFormatter().string(from:Date()),
                        engine:wasReflex ? "Reflex" : "Local",
                        mode:executionMode.rawValue,
                        observeMs:0,
                        inferMs:0,
                        dispatchMs:totalMs,
                        settleMs:0,
                        totalMs:totalMs,
                        changed:true,
                        rounds:0,
                        ok:true,
                        build:LatencyTelemetry.currentBuild,
                        tier:ExecutionTier.tier0Local.rawValue,
                        firstDispatchMs:firstDispatchMs
                    ))
                }
            }
            busy = false;focus = UUID()
            if !expanded {
                if quietActions && executionMode.allowsChanges && output.isEmpty {toastVisible = false}
                else {flashToast()}
            }
            resumeVoice();return
        }
        busy = true
        let command = steps.removeFirst(), token = generation
        run = Task {
            guard token == generation else {return}
            let ok = await perform(command, autoExecute:autoRun, allowWebAreaTyping:InputTarget.prefersWebAreaTyping(bundleID:target?.bundleIdentifier, name:name))
            guard token == generation else {return}
            busy = false
            if !ok {
                if goal != nil {return}
                // Self-healing reflex: if a cached reflex fails (e.g. UI changed), evict the exact matched ID and escalate to the frontier brain!
                // Never evict when paused for Ask-mode approval (pending != nil).
                if pending == nil, let failed = activeReflex {
                    ReflexEngine.shared.forget(id:failed.id)
                    activeReflex = nil
                    steps = []
                    if provider.ready {
                        beginGoal(failed.intent)
                        return
                    }
                }
                if pending == nil {steps = [];focus = UUID()}
                resumeVoice();return
            }
            if !steps.isEmpty {
                busy = true
                // Browser dispatches and launches don't need a fixed animation delay.
                let wait:UInt64
                switch steps.first {
                case .visit,.open:wait = 0
                default:
                    if case .visit = command {wait = 320_000_000} else {wait = 20_000_000}
                }
                if wait > 0 {try? await Task.sleep(nanoseconds:wait)}
                guard token == generation else {return}
            }
            next()
        }
    }
    func confirm() {
        if handsFree {pauseVoice()}
        guard !busy,let action = pending else {return}
        let token = generation
        confirmPill.dismiss()
        pending = nil; approval = ""; busy = true
        clear(); returning = true; movePanel?(true)
        run = Task {
            do {
                try await Task.sleep(nanoseconds:40_000_000)
                try Task.checkCancellation()
                let result = try await action()
                try await Task.sleep(nanoseconds:35_000_000)
                guard generation == token else {return}
                status = result; restorePanel()
                if goal != nil {
                    if (provider.backend == .codexCLI || provider.usesGeminiLive) && decide == nil {
                        runCodexLiveGoal(useGeminiLive:provider.usesGeminiLive)
                    } else {
                        continueGoal()
                    }
                } else {
                    next()
                }
            } catch {
                if generation == token {stop(SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret]))}
            }
        }
    }
    func prepare(_ message:String, targetPoint:CGPoint? = nil, normPoint:NormalizedPoint? = nil, sensitive:Bool = false, action:@escaping () async throws -> String) -> Bool {
        let pid = target?.processIdentifier
        // ALWAYS use an UNANNOTATED raw window capture for VisualPatchGuard — comparing an annotated Set-of-Mark image
        // against a fresh raw capture would falsely detect the cyan badges/grid lines as a target shift!
        let previewFrame:CGImage? = {
            guard let pid, !WindowReader.excluded(target?.bundleIdentifier) else {return nil}
            if let cached = freshCache(pid:pid, maxAge:4.0)?.image {return cached}
            if let raw = goal?.lastBeforeView?.rawImage {return raw}
            if goal?.lastBeforeView?.annotated == false {return goal?.lastBeforeView?.image}
            return nil
        }()
        let cropped = (normPoint != nil && previewFrame != nil)
            ? VisualPatchGuard.crop(image:previewFrame!, normPoint:normPoint!)
            : nil

        // If we captured a visual target patch, re-verify the exact pixels right before clicking so shifted UIs never mis-click (fail-closed).
        let guardedAction:() async throws -> String = { [weak self] in
            if let beforeCrop = cropped?.crop, let pt = normPoint, let pid,
               let self, self.visionEnabled, CGPreflightScreenCaptureAccess(),
               !WindowReader.excluded(self.target?.bundleIdentifier) {
                guard let freshImg = try? await WindowReader.capture(pid, maxEdge:CGFloat(max(previewFrame?.width ?? 800, previewFrame?.height ?? 800))),
                      let afterCrop = VisualPatchGuard.crop(image:freshImg, normPoint:pt)?.crop,
                      VisualPatchGuard.matches(before:beforeCrop, after:afterCrop) else {
                    throw ModelFailure(description:"Target changed or could not be re-verified on screen before click. Cancelled safely.")
                }
            }
            return try await action()
        }

        approval = message; pending = guardedAction
        if let pt = targetPoint {
            companion.fly(to:pt, mood:.hovering, label:sensitive ? "Confirm?" : "Review")
        }
        confirmPill.show(
            ConfirmPillRequest(
                title:sensitive ? "Confirm sensitive action" : "Approve action",
                detail:message,
                targetPoint:targetPoint,
                previewCrop:cropped?.crop,
                previewMarker:cropped?.marker,
                countdownSeconds:25,
                isSensitive:sensitive
            ),
            onApprove:{ [weak self] in self?.confirm() },
            onCancel:{ [weak self] in self?.stop("Cancelled.") }
        )
        if !confirmPill.isVisible {expanded = true}
        return false
    }
    private func executeNow(needsHide:Bool = false, keepCompanion:Bool = false, _ action:() async throws -> String) async -> Bool {
        clear(keepCompanion:keepCompanion)
        if needsHide {
            returning = true; movePanel?(true)
        }
        defer {if needsHide && !Task.isCancelled {restorePanel()}}
        do {
            if needsHide {
                try await Task.sleep(nanoseconds:15_000_000)
                try Task.checkCancellation()
            }
            let result = try await action()
            if needsHide {
                try await Task.sleep(nanoseconds:15_000_000)
            }
            guard !Task.isCancelled else {return false}
            windowCache = nil
            status = result + elapsedTag()
            return true
        } catch {
            if !Task.isCancelled {status = SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret])}
            return false
        }
    }
    /// Inspect the Accessibility element + nearby controls/OCR text at a coordinate click target
    /// so coordinate-based clicks enforce the exact same SafetyGuard protections as named button clicks.
    func inspectPointSafety(at screenPt:CGPoint, normPt:NormalizedPoint?, pid:pid_t) -> ActionDecision {
        var nearby:[String] = []
        var isSecure = false
        var hit:AXUIElement?
        if executionMode == .background {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.12)
            hit = elementOrDeepest(at:screenPt, in:root)
        } else {
            _ = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(screenPt.x), Float(screenPt.y), &hit)
        }
        if let hit {
            let role:String = attr(hit, "AXRole") ?? ""
            let sub:String = attr(hit, "AXSubrole") ?? ""
            if role == "AXSecureTextField" || sub == "AXSecureTextField" {isSecure = true}
            if let lbl = labelOf(hit) {nearby.append(lbl)}
            if let parent:AXUIElement = attr(hit, "AXParent") {
                let pRole:String = attr(parent, "AXRole") ?? ""
                let pSub:String = attr(parent, "AXSubrole") ?? ""
                if pRole == "AXSecureTextField" || pSub == "AXSecureTextField" {isSecure = true}
                if let pLbl = labelOf(parent) {nearby.append(pLbl)}
            }
        }
        if let cached = freshCache(pid:pid, maxAge:3.0) {
            for c in cached.controls where c.frame.insetBy(dx:-8, dy:-8).contains(screenPt) {
                nearby.append(c.label)
            }
            if let normPt {
                for t in cached.ocr where abs(t.normX - normPt.x) <= 65 && abs(t.normY - normPt.y) <= 35 {
                    nearby.append(t.text)
                }
            }
        }
        return SafetyGuard.evaluate(nearbyTexts:nearby, isSecureField:isSecure)
    }

    func current(_ window:AXUIElement) -> Bool {
        guard let app = target, app.isActive, let now:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier),"AXFocusedWindow") else {return false}
        return CFEqual(now,window)
    }
    func isMutatingCommand(_ command:Command) -> Bool {
        switch command {
        case .read,.ask,.search,.show,.point,.wait,.stop,.annotateBox,.annotateCircle,.annotateLine,.annotateLabel,.unknown:
            return false
        default:
            return true
        }
    }

    /// Re-read the current document locally before sending any model-selected
    /// passage. Never retry uncertain input or rely on a stale tab screenshot.
    private func typeVisible(_ proposed:String, targetInput input:InputTarget, app:NSRunningApplication) async throws -> String {
        let token = generation
        let pid = app.processIdentifier
        guard executionMode == .drive, visionEnabled, canShareWindow(app),
              BrowserContext.isBrowser(bundleID:app.bundleIdentifier,name:name),
              let id = WindowReader.firstWindow(pid), let task = goal, !task.typingUncertain else {
            throw ModelFailure(description:"Visible typing needs Drive, Vision and a focused browser page. Check any previous input before continuing.")
        }
        let document = try input.focusedDocument()
        let expected = Visit.requestedBrowser(in:task.request)
        if let expected, Visit.browserName(name) != expected {throw AgentError.changed}
        let page = BrowserContext.inspect(app:app,window:input.window)
        guard let url = page.url, let host = page.host, task.visualHost.map({VisualIntent.sameSite($0,host)}) ?? true else {
            throw ModelFailure(description:"The requested page is not active yet. Wait and inspect the page again.")
        }
        func validate() throws {
            try Task.checkCancellation()
            guard token == generation, executionMode == .drive, visionEnabled, canShareWindow(app),
                  id == WindowReader.firstWindow(pid), CFEqual(try input.focusedDocument(),document),
                  BrowserContext.inspect(app:app,window:input.window).url == url else {throw AgentError.changed}
        }
        let fresh = try await WindowReader.capture(pid,maxEdge:1600)
        let lines = await Task.detached(priority:.userInitiated) {
            WindowReader.recognizeWithCoords(fresh,detailed:true)
        }.value
        try validate()
        guard let passage = VisiblePassage.match(proposed,in:lines), let grid = FrameGate.sample(fresh) else {
            throw ModelFailure(description:"Could not match the text to one current line. Inspect the visible passage and choose 2–6 exact words.")
        }
        let key = passage.value.trimmingCharacters(in:.whitespaces)
        guard !task.sentPassages.contains(key) else {throw AgentError.repeated}
        goal?.sentPassages.insert(key)
        goal?.typingUncertain = true
        let oldValue:String? = input.field.flatMap {attr($0,"AXValue")}
        try await input.typeCharacters(passage.value,document:document)
        for delay in [45,95,180] {
            try await Task.sleep(nanoseconds:UInt64(delay)*1_000_000)
            try validate()
            let current:String? = input.field.flatMap {attr($0,"AXValue")}
            if let current, current != oldValue, current.contains(key) {
                goal?.typingUncertain = false
                return "The field contains the typed words. Inspect the next prompt before continuing."
            }
            let frame = try await WindowReader.capture(pid,maxEdge:1600)
            try validate()
            if let after = FrameGate.sample(frame), passage.reacted(before:grid,after:after) {
                goal?.typingUncertain = false
                return "The prompt row changed after typing. Inspect it for accuracy before continuing."
            }
        }
        throw InputFailure.uncertain
    }

    private func waitForPlanner(seconds:Int, view:Observation?) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
        let token = generation
        if let task = goal, !SceneSettle.userTimed(task.request), let grid = view?.rawGrid,
           let window = view?.captureID, let app = target, visionEnabled, canShareWindow(app) {
            var settle = SceneSettle(reference:grid)
            while ProcessInfo.processInfo.systemUptime + 0.08 < deadline {
                do {try await Task.sleep(for:.milliseconds(60))} catch {return false}
                guard generation == token, app.isActive, window == WindowReader.firstWindow(app.processIdentifier)
                else {status = "Window changed during the wait."; return false}
                guard visionEnabled, canShareWindow(app),
                      let img = try? await WindowReader.capture(app.processIdentifier,maxEdge:800),
                      let sample = FrameGate.sample(img) else {break}
                guard generation == token, !Task.isCancelled, app.isActive, canShareWindow(app) else {return false}
                if settle.ready(sample) {
                    status = "The view changed and settled. Inspect it before acting."
                    return true
                }
            }
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining > 0 {try? await Task.sleep(for:.seconds(remaining))}
        return generation == token && !Task.isCancelled
    }

    func perform(_ command:Command, autoExecute:Bool = false, allowWebAreaTyping:Bool = false, observed:Observation? = nil) async -> Bool {
        if command == .stop {stop();return false}
        // Submission to first desktop dispatch, independent of final provider latency.
        // This marks an attempt, not OS acceptance or completed execution.
        if firstDispatchMs == nil, actionStartTime > 0, executionMode.allowsChanges, isMutatingCommand(command) {
            firstDispatchMs = Int((ProcessInfo.processInfo.systemUptime-actionStartTime)*1000)
        }
        if goal?.typingUncertain == true, isMutatingCommand(command) {
            status = InputFailure.uncertain.localizedDescription
            return false
        }
        if executionMode == .guide && isMutatingCommand(command) {
            status = "Guide mode only explains & annotates (never clicks or types). Switch mode to act."
            return false
        }
        if executionMode == .dryRun && isMutatingCommand(command) {
            status = "Dry-run · would perform \(command) in \(name)." + elapsedTag()
            if case .clickXY(let pt) = command, let app = target,
               let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
               let bounds = frameOf(win) {
                marks.drawCircle(normX:pt.x, normY:pt.y, normR:32, text:"Dry-run click", in:bounds)
                companion.fly(to:pt.screenPoint(in:bounds), mood:.hovering, label:"Dry-run click", autoHideAfter:3.0)
            } else if case .dragXY(let p1, let p2, _) = command, let app = target,
                      let win:AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), "AXFocusedWindow"),
                      let bounds = frameOf(win) {
                marks.drawLine(x1:p1.x, y1:p1.y, x2:p2.x, y2:p2.y, text:"Dry-run drag", in:bounds)
                companion.fly(to:p2.screenPoint(in:bounds), mood:.hovering, label:"Dry-run drag", autoHideAfter:3.0)
            }
            return true
        }
        switch command {
        case .read,.ask,.search:return await inspect(command)
        case let .screenshot(windowOnly, destination):
            clear()
            status = windowOnly ? "Capturing active window…" : "Taking screenshot…"
            do {
                let res = try await MacTools.takeScreenshot(windowOnly:windowOnly, targetPID:target?.processIdentifier, destination:destination, copyToClipboard:true)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {
                if case MacToolError.screenPermission = error {needsScreen = true}
                status = error.localizedDescription
                return false
            }
        case let .copyLatestScreenshot(dest):
            clear()
            do {
                let res = try MacTools.copyOrMove(move:false, source:"latest_screenshot", destination:dest)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case let .moveLatestScreenshot(dest):
            clear()
            do {
                let res = try MacTools.copyOrMove(move:true, source:"latest_screenshot", destination:dest)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case let .createFolder(folderName, parent):
            clear()
            let base = (parent?.isEmpty == false) ? parent! : "Desktop"
            let full = base.hasSuffix("/") ? base + folderName : base + "/" + folderName
            do {
                let res = try MacTools.makeDirectory(full)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case let .openFolder(dir):
            clear()
            ownLaunch = true
            defer {ownLaunch = false}
            do {
                let res = try MacTools.openOrReveal(dir, reveal:false)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {status = error.localizedDescription; return false}
        case .cameraOpen:
            clear()
            expanded = false
            do {
                try await camera.openPreviewOnly()
                status = "Camera open · Hold up notes or click Capture."
                return true
            } catch {
                status = error.localizedDescription
                if !expanded {flashToast(duration:3.0)}
                return false
            }
        case .cameraTask(let request):
            clear()
            beginCameraGoal(request)
            return false
        case .recordScreen(let seconds):
            clear()
            status = "Recording screen (\(seconds)s)…"
            do {
                let res = try await MacTools.recordScreen(seconds:seconds)
                if !privateSession, let p = res.path {taskContext.recordFile(p)}
                status = res.summary + elapsedTag()
                return true
            } catch {
                if case MacToolError.screenPermission = error {needsScreen = true}
                status = error.localizedDescription
                return false
            }
        case .scrollMore:
            guard let prev = lastScroll, ProcessInfo.processInfo.systemUptime - prev.at <= 15 else {
                status = "Scroll up or down first, then say “a little more”."
                return false
            }
            return await perform(.pixels(prev.direction * 200), autoExecute:autoExecute, allowWebAreaTyping:allowWebAreaTyping)
        case .scrollMoreScaled(let scale):
            guard let prev = lastScroll, ProcessInfo.processInfo.systemUptime - prev.at <= 15 else {
                status = "Scroll up or down first."
                return false
            }
            let base = max(120, abs(prev.amount))
            let dist = max(40, Int((Double(base) * scale).rounded()))
            return await perform(.pixels(prev.direction * dist), autoExecute:autoExecute, allowWebAreaTyping:allowWebAreaTyping)
        default:forget()
        }
        if case let .wait(seconds) = command {
            status = "Waiting \(seconds)s…"
            return await waitForPlanner(seconds:seconds,view:observed)
        }
        if case let .visit(visit) = command {
            clear()
            let urlPolicy = SafetyGuard.evaluate(url:visit.url)
            let performVisit:@MainActor () async throws -> String = { [weak self] in
                guard let self else {throw CancellationError()}
                let requested = visit.browser ?? self.goal.flatMap { Visit.requestedBrowser(in:$0.request) } ?? Visit.browserName(self.name) ?? "browser"
                guard let application = appURL(requested) else {
                    throw ModelFailure(description:"Couldn’t find "+requested+".")
                }
                self.ownLaunch = true
                defer {self.ownLaunch = false}
                let host = visit.url.host ?? "website"
                self.status = "Opening "+host+"…"
                try Task.checkCancellation()
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                config.createsNewApplicationInstance = false
                let app = try await NSWorkspace.shared.open([visit.url],withApplicationAt:application,configuration:config)
                guard !Task.isCancelled else {throw CancellationError()}
                self.target = app
                self.activeHost = host
                self.windowCache = nil
                self.goal?.visualHost = host.lowercased()
                self.recentSite.record(visit.url,pid:app.processIdentifier,now:ProcessInfo.processInfo.systemUptime)
                if self.goal == nil && !self.privateSession {
                    self.conversation.append("Opened \(visit.url.absoluteString) in \(self.name)")
                    self.conversation = Array(self.conversation.suffix(3))
                }
                if !self.steps.isEmpty || self.goal != nil {
                    for _ in 0..<40 where !app.isActive {try await Task.sleep(nanoseconds:50_000_000)}
                    guard app.isActive else {throw ModelFailure(description:"The browser didn’t come forward. Stopped the next step.")}
                    if let task = self.goal, VisualIntent.needsDetail(task.request) || task.launchInProgress {
                        let root = AXUIElementCreateApplication(app.processIdentifier)
                        enableEnhancedAccessibility(root,bundleID:app.bundleIdentifier)
                        for _ in 0..<12 {
                            try Task.checkCancellation()
                            guard app.isActive else {throw AgentError.changed}
                            let win:AXUIElement? = attr(root,"AXFocusedWindow")
                            let page = BrowserContext.inspect(app:app,window:win)
                            if let observed = page.host, VisualIntent.sameSite(observed,host) {break}
                            try await Task.sleep(nanoseconds:80_000_000)
                        }
                    }
                }
                return "Sent "+host+" to "+self.name+"." + self.elapsedTag()
            }
            if case .confirm(let reason) = urlPolicy {
                return prepare("\(reason) · Open \(visit.url.absoluteString)?", sensitive:true) {
                    try await performVisit()
                }
            }
            if !autoExecute {
                return prepare("Open \(visit.url.absoluteString)?", sensitive:false) {
                    try await performVisit()
                }
            }
            do {
                status = try await performVisit()
                return true
            } catch {
                if !Task.isCancelled {status = error.localizedDescription}
                return false
            }
        }
        if case let .open(n) = command, let url = appURL(n) {
            clear(); ownLaunch = true; defer {ownLaunch = false}
            do {
                let app = try await NSWorkspace.shared.openApplication(at:url,configuration:.init())
                for _ in 0..<20 where !app.isActive {try await Task.sleep(nanoseconds:100_000_000)}
                guard !Task.isCancelled else {return false}
                guard app.isActive else {status = "Opened the app but it did not come forward.";return false}
                target = app
                windowCache = nil
                if !BrowserContext.isBrowser(bundleID:app.bundleIdentifier, name:name) {activeHost = ""}
                if goal == nil && !privateSession {
                    conversation.append("Opened "+name)
                    conversation = Array(conversation.suffix(3))
                }
                status = "Opened "+name+"." + elapsedTag();return true
            } catch {if !Task.isCancelled {status = error.localizedDescription};return false}
        }
        trusted = AXIsProcessTrusted()
        guard trusted else {status = "Allow Accessibility to control other apps.";return false}
        let isBg = executionMode == .background
        guard let app = target, (isBg || app.isActive) else {status = "Switch to the app you want to control.";return false}
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.3)
        enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)
        var discovered:AXUIElement? = attr(root,"AXFocusedWindow")
        if discovered == nil && isBg {
            if let wins:[AXUIElement] = attr(root, "AXWindows") {discovered = wins.first}
        }
        for _ in 0..<12 where discovered == nil {
            try? await Task.sleep(nanoseconds:100_000_000)
            guard !Task.isCancelled, (isBg || app.isActive) else {return false}
            discovered = attr(root,"AXFocusedWindow") ?? (isBg ? (attr(root,"AXWindows") as [AXUIElement]?)?.first : nil)
        }
        guard let window = discovered else {status = "No focused window in "+name+". Select a window and retry.";return false}
        let targetInput = InputTarget(pid:app.processIdentifier, window:window, background:isBg)
        if let task = goal, VisualIntent.copyPrompt(task.request) {
            if case .key(let key) = command, !["tab","shift+tab","escape","up","down"].contains(key.name) {
                status = "Use the visible words with type. Shortcuts and submission are disabled for this request."
                return false
            }
        }
        let origin = pointer
        switch command {
        case .show,.point,.press:
            let query:String?
            switch command {case let .point(q), let .press(q):query = q;default:query = nil}
            let numbered = query.map { Int($0) != nil || ["it","that","that one","one","two","three","four","five","six","seven","eight","nine","ten"].contains($0.lowercased()) } ?? false
            // Ultra-fast path (<25 ms): early-exit AX search or pre-scanned cache for direct press queries.
            if let q = query, !numbered, case .press = command {
                if let cached = freshCache(pid:app.processIdentifier), !cached.controls.isEmpty {
                    let cachedIDs = matches(q, in:cached.controls.map{$0.label})
                    if cachedIDs.count == 1 {
                        let c = cached.controls[cachedIDs[0]]
                        if autoExecute && !SafetyGuard.isRiskyLabel(c.label) {
                            let pt = CGPoint(x:c.frame.midX,y:c.frame.midY)
                            let hide = panelContains?(pt) ?? false
                            let ok = await executeNow(needsHide:hide) {try targetInput.press(c)}
                            if ok {
                                marks.flash(at:pt)
                                companion.fly(to:pt, mood:.working, label:c.label, autoHideAfter:1.2)
                            }
                            return ok
                        }
                    }
                } else {
                    let fastHit = await Task.detached(priority:.userInitiated) {findControlFast(window, matching:q)}.value
                    if let fastHit {
                        guard !Task.isCancelled, current(window) else {return false}
                        if autoExecute && !SafetyGuard.isRiskyLabel(fastHit.label) {
                            marks.flash(at:CGPoint(x:fastHit.frame.midX,y:fastHit.frame.midY))
                            let hide = panelContains?(CGPoint(x:fastHit.frame.midX,y:fastHit.frame.midY)) ?? false
                            return await executeNow(needsHide:hide) {try targetInput.press(fastHit)}
                        }
                    }
                }
            }
            let reuse = numbered && !controls.isEmpty && scannedWindow.map{CFEqual($0,window)} == true
            if !reuse {
                clear()
                if numbered {status = "Show controls first.";return false}
                if let cached = freshCache(pid:app.processIdentifier), !cached.controls.isEmpty {
                    controls = cached.controls; scannedWindow = window
                } else {
                    status = "Reading controls in "+name+"…"
                    let found = await Task.detached {scan(window)}.value
                    guard !Task.isCancelled, current(window) else {if !Task.isCancelled {status = "Window changed. Try again."};return false}
                    controls = found; scannedWindow = window
                }
            }
            if controls.isEmpty {
                if let q = query, goal == nil, !numbered, case .press = command, canShareWindow(app), CGPreflightScreenCaptureAccess() {
                    let ocrHits:[ScreenText]
                    if let cached = freshCache(pid:app.processIdentifier), !cached.ocr.isEmpty {
                        ocrHits = cached.ocr
                    } else if let captured = try? await WindowReader.capture(app.processIdentifier, maxEdge:960) {
                        ocrHits = await Task.detached {WindowReader.recognizeWithCoords(captured)}.value
                    } else {ocrHits = []}
                    guard !Task.isCancelled, current(window) else {return false}
                    let ocrMatches = matches(q, in:ocrHits.map{$0.text})
                    if ocrMatches.count == 1, let hit = ocrHits[safe:ocrMatches[0]],
                       let pt = NormalizedPoint(x:hit.normX, y:hit.normY),
                       let bounds = frameOf(window) {
                        let screenPt = pt.screenPoint(in:bounds)
                        let policy = inspectPointSafety(at:screenPt, normPt:pt, pid:app.processIdentifier)
                        if case .deny(let reason) = policy {status = reason; return false}
                        let risky = SafetyGuard.isRiskyLabel(hit.text) || policy != .allow
                        let action:() async throws -> String = { [weak self] in
                            let actual = try targetInput.clickNormalized(pt)
                            await MainActor.run {self?.marks.flash(at:actual)}
                            return "Clicked “\(hit.text)” (OCR)"
                        }
                        if autoExecute && !risky {
                            return await executeNow(needsHide:panelContains?(screenPt) ?? false, action)
                        }
                        marks.flash(at:screenPt)
                        let prefix = risky ? "Sensitive action · Click “" : "Click “"
                        return prepare("\(prefix)\(hit.text)” in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:risky, action:action)
                    }
                }
                if goal == nil && query != nil && !numbered && provider.ready && visionEnabled {
                    beginGoal(lastSubmitted)
                    return false
                }
                status = "No named controls. Try “click” with the pointer over your target.";return false
            }
            if let q = query {
                let ids = matches(q,in:controls.map{$0.label})
                if ids.isEmpty {
                    // Fast (<120 ms) on-device OCR click fallback when AX doesn't list a visible text label.
                    if goal == nil, !numbered, case .press = command, canShareWindow(app), CGPreflightScreenCaptureAccess() {
                        let ocrHits:[ScreenText]
                        if let cached = freshCache(pid:app.processIdentifier), !cached.ocr.isEmpty {
                            ocrHits = cached.ocr
                        } else if let captured = try? await WindowReader.capture(app.processIdentifier, maxEdge:960) {
                            ocrHits = await Task.detached {WindowReader.recognizeWithCoords(captured)}.value
                        } else {ocrHits = []}
                        guard !Task.isCancelled, current(window) else {return false}
                        let ocrMatches = matches(q, in:ocrHits.map{$0.text})
                        if ocrMatches.count == 1, let hit = ocrHits[safe:ocrMatches[0]],
                           let pt = NormalizedPoint(x:hit.normX, y:hit.normY),
                           let bounds = frameOf(window) {
                            let screenPt = pt.screenPoint(in:bounds)
                            let policy = inspectPointSafety(at:screenPt, normPt:pt, pid:app.processIdentifier)
                            if case .deny(let reason) = policy {status = reason; return false}
                            let risky = SafetyGuard.isRiskyLabel(hit.text) || policy != .allow
                            let action:() async throws -> String = { [weak self] in
                                let actual = try targetInput.clickNormalized(pt)
                                await MainActor.run {self?.marks.flash(at:actual)}
                                return "Clicked “\(hit.text)” (OCR)"
                            }
                            if autoExecute && !risky {
                                return await executeNow(needsHide:panelContains?(screenPt) ?? false, action)
                            }
                            marks.flash(at:screenPt)
                            let prefix = risky ? "Sensitive action · Click “" : "Click “"
                            return prepare("\(prefix)\(hit.text)” in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:risky, action:action)
                        }
                    }
                    if goal == nil && !numbered && provider.ready && visionEnabled {
                        beginGoal(lastSubmitted)
                        return false
                    }
                    status = "No match. Choose a number or use “click” at the pointer.";return false
                }
                controls = ids.map{controls[$0]}
                if controls.count == 1, case .press = command {
                    let c = controls[0]
                    if autoExecute && !SafetyGuard.isRiskyLabel(c.label) {
                        let center = CGPoint(x:c.frame.midX,y:c.frame.midY)
                        let ok = await executeNow(needsHide:panelContains?(center) ?? false) {try targetInput.press(c)}
                        if ok {
                            marks.flash(at:center)
                            companion.fly(to:center, mood:.working, label:c.label, autoHideAfter:1.2)
                        }
                        return ok
                    }
                    marks.draw(controls)
                    let center = CGPoint(x:c.frame.midX, y:c.frame.midY)
                    let risky = SafetyGuard.isRiskyLabel(c.label)
                    let prefix = risky ? "Sensitive action · Press “" : "Press “"
                    return prepare(prefix+c.label+"” in "+name+"?", targetPoint:center, normPoint:NormalizedPoint(x:c.normX, y:c.normY), sensitive:risky) {try targetInput.press(c)}
                }
            }
            marks.draw(controls)
            status = controls.count == 1 ? "Found it. Say “click it” or select below." : "\(controls.count) controls · choose a number"
            return query == nil || controls.count == 1
        case .clickXY(let pt), .doubleClickXY(let pt), .rightClickXY(let pt):
            clear()
            let button:MouseButtonKind
            let clicks:Int
            let verb:String
            switch command {
            case .doubleClickXY:button = .left; clicks = 2; verb = "Double-click"
            case .rightClickXY:button = .right; clicks = 1; verb = "Right-click"
            default:button = .left; clicks = 1; verb = "Click"
            }
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription;return false}
            let screenPt = pt.screenPoint(in:bounds)
            guard bounds.contains(screenPt) else {status = InputFailure.outside.localizedDescription;return false}
            let policy = inspectPointSafety(at:screenPt, normPt:pt, pid:app.processIdentifier)
            if case .deny(let reason) = policy {status = reason; return false}
            let action:() async throws -> String = { [weak self] in
                let actual = try targetInput.clickNormalized(pt, button:button, clicks:clicks)
                await MainActor.run {
                    self?.companion.fly(to:actual, mood:.working, label:verb, autoHideAfter:1.1)
                    self?.marks.flash(at:actual)
                }
                return "\(verb)ed (\(pt.formatted)) in \(self?.name ?? "app")."
            }
            if case .confirm(let reason) = policy {
                marks.flash(at:screenPt)
                return prepare("\(reason) · \(verb) at (\(pt.formatted)) in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:true, action:action)
            }
            if autoExecute {
                return await executeNow(needsHide:panelContains?(screenPt) ?? false, action)
            }
            marks.flash(at:screenPt)
            return prepare("\(verb) at (\(pt.formatted)) in \(name)?", targetPoint:screenPt, normPoint:pt, sensitive:false, action:action)
        case .pointer,.pointerDouble,.pointerRight:
            clear()
            guard let bounds = frameOf(window), bounds.contains(origin) else {status = InputFailure.outside.localizedDescription;return false}
            let button:MouseButtonKind = command == .pointerRight ? .right : .left
            let clicks:Int = command == .pointerDouble ? 2 : 1
            let verb:String = command == .pointerRight ? "Right-click" : (command == .pointerDouble ? "Double-click" : "Click")
            let normX = min(1000, max(0, Int(((origin.x - bounds.minX) / max(1, bounds.width) * 1000.0).rounded())))
            let normY = min(1000, max(0, Int(((origin.y - bounds.minY) / max(1, bounds.height) * 1000.0).rounded())))
            let normPt = NormalizedPoint(x:normX, y:normY)
            let policy = inspectPointSafety(at:origin, normPt:normPt, pid:app.processIdentifier)
            if case .deny(let reason) = policy {status = reason; return false}
            let action:() async throws -> String = { [weak self] in
                try targetInput.click(origin, button:button, clicks:clicks)
                await MainActor.run {self?.marks.flash(at:origin)}
                return "\(verb)ed."
            }
            if case .confirm(let reason) = policy {
                marks.flash(at:origin)
                return prepare("\(reason) · \(verb) at (\(Int(origin.x)), \(Int(origin.y))) in \(name)?", targetPoint:origin, normPoint:normPt, sensitive:true, action:action)
            }
            if autoExecute {return await executeNow(needsHide:panelContains?(origin) ?? false, action)}
            return prepare("\(verb) the saved pointer position in "+name+" at (\(Int(origin.x)), \(Int(origin.y)))?", targetPoint:origin, normPoint:normPt, sensitive:false, action:action)
        case let .dragXY(fromPt, toPt, mods):
            clear()
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            let p1 = fromPt.screenPoint(in:bounds), p2 = toPt.screenPoint(in:bounds)
            guard bounds.contains(p1), bounds.contains(p2) else {status = InputFailure.outside.localizedDescription; return false}
            let p1Policy = inspectPointSafety(at:p1, normPt:fromPt, pid:app.processIdentifier)
            let p2Policy = inspectPointSafety(at:p2, normPt:toPt, pid:app.processIdentifier)
            if case .deny(let reason) = p1Policy {status = reason; return false}
            if case .deny(let reason) = p2Policy {status = reason; return false}
            let modTag = mods.isEmpty ? "" : " (\(mods.joined(separator:"+")))"
            let action:() async throws -> String = { [weak self] in
                _ = try await targetInput.dragNormalized(from:fromPt, to:toPt, modifiers:mods)
                await MainActor.run {
                    self?.companion.fly(to:p2, mood:.done, label:"Dragged\(modTag)", autoHideAfter:1.2)
                    self?.marks.flash(at:p2)
                }
                return "Dragged\(modTag) (\(fromPt.formatted)) → (\(toPt.formatted)) in \(self?.name ?? "app")."
            }
            if case .confirm(let reason) = p1Policy {
                marks.drawLine(x1:fromPt.x, y1:fromPt.y, x2:toPt.x, y2:toPt.y, text:"Drag\(modTag)", in:bounds)
                return prepare("\(reason) · Drag\(modTag) from (\(fromPt.formatted)) to (\(toPt.formatted)) in \(name)?", targetPoint:p1, normPoint:fromPt, sensitive:true, action:action)
            }
            if case .confirm(let reason) = p2Policy {
                marks.drawLine(x1:fromPt.x, y1:fromPt.y, x2:toPt.x, y2:toPt.y, text:"Drag\(modTag)", in:bounds)
                return prepare("\(reason) · Drag\(modTag) from (\(fromPt.formatted)) to (\(toPt.formatted)) in \(name)?", targetPoint:p1, normPoint:fromPt, sensitive:true, action:action)
            }
            if autoExecute {return await executeNow(needsHide:panelContains?(p1) ?? false, action)}
            marks.drawLine(x1:fromPt.x, y1:fromPt.y, x2:toPt.x, y2:toPt.y, text:"Drag\(modTag)", in:bounds)
            return prepare("Drag\(modTag) from (\(fromPt.formatted)) to (\(toPt.formatted)) in \(name)?", targetPoint:p1, normPoint:fromPt, sensitive:false, action:action)
        case .key(let key):
            clear()
            let focusedLbl = targetInput.field.flatMap {labelOf($0)}
            let policy = SafetyGuard.evaluate(label:focusedLbl, shortcut:key,
                isSecureField:targetInput.field.map(targetInput.isSecure) ?? false)
            if case .deny(let reason) = policy {status = reason; return false}
            let action:() async throws -> String = {
                try targetInput.shortcut(key)
                if key.isPlainArrow {
                    self.lastScroll = nil
                    return "Sent "+key.name.capitalized+" Arrow."
                }
                return "Sent "+key.name+"."
            }
            if case .confirm(let reason) = policy {
                return prepare("\(reason) · Press \(key.name) in \(name)?", sensitive:true, action:action)
            }
            if autoExecute {return await executeNow(needsHide:false, action)}
            return prepare("Press "+key.name+" in "+name+"?", action:action)
        case let .type(value):
            clear()
            let policy = SafetyGuard.evaluate(typedText:value)
            if case .deny(let reason) = policy {status = reason; return false}
            let shiftReturn = InputTarget.usesShiftReturnForNewline(bundleID:app.bundleIdentifier, name:name)
            do {_ = try targetInput.editable(allowWebArea:allowWebAreaTyping)} catch {status = error.localizedDescription;return false}
            let readPrompt = goal.map { VisualIntent.copyPrompt($0.request) } ?? false
            let action:() async throws -> String = { [weak self] in
                if readPrompt {
                    guard let self else {throw CancellationError()}
                    return try await self.typeVisible(value,targetInput:targetInput,app:app)
                }
                return try await targetInput.type(value, allowWebArea:allowWebAreaTyping, useShiftReturn:shiftReturn)
            }
            if case .confirm(let reason) = policy {
                return prepare("\(reason) · Insert text in \(name)?", action:action)
            }
            if autoExecute {return await executeNow(needsHide:false, action)}
            return prepare("Insert “"+value+"” at the selection in "+name+"?", action:action)
        case let .annotateBox(x, y, w, h, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawBox(normX:x, normY:y, normW:w, normH:h, text:text, in:bounds)
            status = "Highlighted region." + elapsedTag()
            return true
        case let .annotateCircle(x, y, r, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawCircle(normX:x, normY:y, normR:r, text:text, in:bounds)
            if let pt = NormalizedPoint(x:x, y:y) {companion.fly(to:pt.screenPoint(in:bounds), mood:.hovering, label:text ?? "Look here", autoHideAfter:2.6)}
            status = "Circled target." + elapsedTag()
            return true
        case let .annotateLine(x1, y1, x2, y2, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawLine(x1:x1, y1:y1, x2:x2, y2:y2, text:text, in:bounds)
            status = "Drew arrow annotation." + elapsedTag()
            return true
        case let .annotateLabel(x, y, text):
            guard let bounds = frameOf(window) else {status = InputFailure.changed.localizedDescription; return false}
            if autoExecute {expanded = false; toastVisible = true}
            marks.drawLabel(normX:x, normY:y, text:text, in:bounds)
            status = "Added label “\(text)”." + elapsedTag()
            return true
        case .siteSearch(let query,let host):
            clear()
            guard BrowserContext.isBrowser(bundleID:app.bundleIdentifier,name:name),
                  SafetyGuard.evaluate(typedText:query) == .allow else {
                status = "Cannot safely search this page."; return false
            }
            let action:() async throws -> String = {
                try await targetInput.searchPage(query,host:host,app:app)
                return "Submitted search on \(host)."
            }
            if autoExecute {return await executeNow(action)}
            return prepare("Search \(host) for “\(query)” in this tab?",action:action)
        case .scroll,.pixels,.pageScroll:
            clear()
            do {
                let browser = BrowserContext.isBrowser(bundleID:app.bundleIdentifier,name:name)
                guard let bounds = frameOf(window) else {throw InputFailure.changed}
                let webBounds = browser ? targetInput.webViewport() : nil
                let refRect = (webBounds.map { bounds.intersection($0) }.flatMap { $0.isEmpty ? nil : $0 }) ?? bounds
                let viewportHeight = max(120.0, Double(refRect.height))
                let amount:Int
                switch command {
                case .pixels(let n): amount = n
                case .scroll(let dir): amount = 360 * dir
                case .pageScroll(let pages): amount = Int((viewportHeight * 0.85 * pages).rounded())
                default: return false
                }
                let point = PageInteraction.scrollPoint(window:bounds,pointer:origin,browser:browser,
                    webBounds:webBounds)
                try targetInput.scroll(amount,at:point)
                lastScroll = (amount >= 0 ? 1 : -1, abs(amount), ProcessInfo.processInfo.systemUptime)
                windowCache = nil
                status = "Sent scroll to "+name+"." + elapsedTag()
                return true
            } catch {if !Task.isCancelled {status = error.localizedDescription};return false}
        default:return false
        }
    }
}

private extension Array {
    subscript(safe index:Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}


extension InputTarget {
    func webViewport() -> CGRect? {
        var node = field
        for _ in 0..<24 {
            guard let item = node else {break}
            if attr(item,"AXRole") as String? == "AXWebArea" {return frameOf(item)}
            node = attr(item,"AXParent")
        }
        return nil
    }

    @MainActor func searchPage(_ query:String,host:String,app:NSRunningApplication) async throws {
        func validatePage() throws {
            try Task.checkCancellation()
            try validate()
            guard let active:AXUIElement = attr(root,"AXFocusedWindow"), CFEqual(window,active),
                  let live = BrowserContext.inspect(app:app,window:window).host,
                  VisualIntent.sameSite(live,host) else {throw InputFailure.changed}
        }
        try validatePage()
        var matches:[Control] = []
        for attempt in 0..<3 {
            matches = scan(window).filter { c in
                guard c.inWebArea else {return false}
                return PageInteraction.isSearchInput(web:c.inWebArea,role:attr(c.item,"AXRole") ?? "",
                    subrole:attr(c.item,"AXSubrole") ?? "",label:c.label)
            }
            if !matches.isEmpty || attempt == 2 {break}
            try await Task.sleep(for:.milliseconds(100))
        }
        guard let match = PageInteraction.unique(matches) else {
            throw ModelFailure(description:"I couldn’t identify one visible search field on this page. No search was sent.")
        }
        let input = match.item
        try validatePage()
        guard !isSecure(input), !SafetyGuard.isRiskyLabel(match.label) else {throw InputFailure.secure}
        if AXUIElementSetAttributeValue(input,"AXFocused" as CFString,kCFBooleanTrue) != .success {
            let current:AXUIElement? = attr(root,"AXFocusedUIElement")
            if current.map({CFEqual($0,input)}) != true {
                guard AXUIElementPerformAction(input,"AXPress" as CFString) == .success else {throw InputFailure.changed}
            }
        }
        for _ in 0..<10 {
            if let active:AXUIElement = attr(root,"AXFocusedUIElement"), CFEqual(active,input) {break}
            try await Task.sleep(for:.milliseconds(25))
        }
        let focused = InputTarget(pid:pid,window:window,background:background)
        guard let field = focused.field, CFEqual(input,field) else {throw InputFailure.changed}
        try validatePage()
        if let old:String = attr(input,"AXValue"), !old.isEmpty {
            try focused.shortcut(Shortcut.parse("cmd+a")!)
            try await Task.sleep(for:.milliseconds(45))
            guard let selected:String = attr(input,"AXSelectedText"), selected == old else {throw InputFailure.uncertain}
        }
        _ = try await focused.type(query)
        for _ in 0..<12 {
            try Task.checkCancellation()
            if attr(input,"AXValue") as String? == query {break}
            try await Task.sleep(for:.milliseconds(25))
        }
        try validatePage()
        guard attr(input,"AXValue") as String? == query else {throw InputFailure.uncertain}
        try focused.shortcut(Shortcut.parse("enter")!)
    }
}
