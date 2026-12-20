import AppKit
import SwiftUI

@MainActor extension Session {
    static var strictBlockingVerify:Bool {
        UserDefaults.standard.bool(forKey:"strictBlockingVerify")
    }

    func canStreamWriteIntoActiveField() -> Bool {
        guard executionMode.allowsChanges else {return false}
        guard trusted, let app = target, app.isActive else {return false}
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.08)
        enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)
        guard let window:AXUIElement = attr(root, "AXFocusedWindow") else {return false}
        let allowWeb = InputTarget.prefersWebAreaTyping(bundleID:app.bundleIdentifier, name:name)
        return InputTarget(pid:app.processIdentifier, window:window).canTypeNow(allowWebArea:allowWeb)
    }

    /// Real-time streaming AI writer: streams tokens live straight into the focused text field
    /// (~450 ms TTFT via Apple Neural Engine for quick drafts; frontier Codex live token stream
    /// for screen-contextual replies, technical writing, or code).
    func beginLiveCompose(_ request:String) {
        guard executionMode.allowsChanges else {return}
        guard let app = target, app.isActive else {beginGoal(request); return}
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.12)
        enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)
        guard let window:AXUIElement = attr(root, "AXFocusedWindow") else {beginGoal(request); return}
        let allowWeb = InputTarget.prefersWebAreaTyping(bundleID:app.bundleIdentifier, name:name)
        let shiftReturn = InputTarget.usesShiftReturnForNewline(bundleID:app.bundleIdentifier, name:name)
        let targetInput = InputTarget(pid:app.processIdentifier, window:window)
        guard targetInput.canTypeNow(allowWebArea:allowWeb) else {beginGoal(request); return}

        help = false; clear(); forget(); text = ""; steps = []
        var newGoal = Goal(request:request, previous:privateSession ? [] : conversation)
        newGoal.enforceVisiblePassage = !unleashed
        newGoal.taskContextBlock = privateSession ? "" : taskContext.promptBlock()
        goal = newGoal
        busy = true
        let token = generation
        let appName = name
        if handsFree {resumeVoice(interrupt:true)}

        let low = request.lowercased()
        let needsScreenContext = ["this ","above","reply","respond","comment","thread","conversation","email above","message above","on screen","current "].contains(where:low.contains)
        let isTechnical = ["code","python","swift","javascript","typescript","sql","bash","regex","html","css","function","script","class","algorithm","program"].contains(where:low.contains)
        let useFastLocal = LocalBrain.available && !needsScreenContext && !isTechnical

        status = useFastLocal ? "Writing live…" : "Codex · writing live…"
        run = Task {
            do {
                if useFastLocal {
                    _ = try await LocalBrain.streamWrite(request, appName:appName) { [weak session = self] delta in
                        try await Task { @MainActor in
                            guard let session, session.generation == token else {throw CancellationError()}
                            session.status = "Writing live…"
                        }.value
                        try await targetInput.applyLiveDelta(backspaces:0, insert:delta, allowWebArea:allowWeb, useShiftReturn:shiftReturn)
                    }
                } else if provider.backend == .codexCLI {
                    var contextText = ""
                    var contextImage:CGImage? = nil
                    if needsScreenContext && visionEnabled && canShareWindow(app) && CGPreflightScreenCaptureAccess() {
                        if let cached = freshCache(pid:app.processIdentifier, maxAge:2.0) {
                            contextImage = cached.image
                            if !cached.ocr.isEmpty {
                                contextText = cached.ocr.prefix(40).map{$0.text}.joined(separator:" | ")
                            }
                        } else if let img = try? await WindowReader.capture(app.processIdentifier, maxEdge:800) {
                            contextImage = img
                        }
                    }
                    let prompt = contextText.isEmpty
                        ? "Active app: \(appName)\nRequest: \(request.prefix(650))"
                        : "Active app: \(appName)\nVisible context: \(contextText.prefix(1200))\nRequest: \(request.prefix(650))"

                    let (stream, continuation) = AsyncStream<String>.makeStream()
                    let typerTask = Task {
                        for await delta in stream {
                            try Task.checkCancellation()
                            try await targetInput.applyLiveDelta(backspaces:0, insert:delta, allowWebArea:allowWeb, useShiftReturn:shiftReturn)
                        }
                    }
                    defer {continuation.finish(); typerTask.cancel()}
                    _ = try await CodexAppServer.shared.streamCompose(
                        model:provider.effectiveModel,
                        fastTier:provider.fastTier,
                        prompt:prompt,
                        image:contextImage,
                        onTokenDelta:{ delta in
                            continuation.yield(delta)
                        }
                    )
                    continuation.finish()
                    try await typerTask.value
                } else {
                    // Other configured backends fall back cleanly to standard goal loop.
                    goal = nil; busy = false
                    beginGoal(request)
                    return
                }
                guard token == generation else {return}
                windowCache = nil
                let tag = elapsedTag()
                let label = useFastLocal ? "Wrote live\(tag)" : "Codex wrote live\(tag)"
                endGoal(label, response:nil, remember:true)
            } catch is CancellationError {
                return
            } catch is CodexAppServerUnavailableError {
                guard token == generation else {return}
                status = "Codex · switching to exec mode…"
                continueGoal()
            } catch {
                guard token == generation else {return}
                if useFastLocal && provider.ready {
                    goal = nil; busy = false
                    beginGoal(request)
                } else {
                    endGoal(SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret]))
                }
            }
        }
    }

    /// Skydive-style Live Camera Vision workflow: opens the mirrored viewfinder HUD below the orb,
    /// snaps a crisp un-mirrored photo of the user's diary/notebook/object, closes the camera LED immediately,
    /// and hands the image to Blueski's multimodal agent to read & autonomously execute all safe tasks.
    func beginCameraGoal(_ request:String, existingImage:CGImage? = nil) {
        guard executionMode.allowsChanges else {status = "Camera disabled in preview mode."; return}
        guard provider.ready else {
            status = AgentError.unavailable.localizedDescription
            expanded = true
            return
        }
        help = false; clear(); forget(); text = ""; steps = []
        expanded = false; toastVisible = true
        var newGoal = Goal(request:request, previous:privateSession ? [] : conversation)
        newGoal.enforceVisiblePassage = !unleashed
        newGoal.taskContextBlock = privateSession ? "" : taskContext.promptBlock()
        goal = newGoal
        busy = true
        let token = generation
        status = existingImage == nil ? "Opening camera · hold steady…" : "Analyzing camera frame…"
        if handsFree {resumeVoice(interrupt:true)}

        run = Task {
            do {
                let frame:CGImage
                if let existingImage {
                    frame = existingImage
                } else {
                    frame = try await camera.captureWithPreview(countdownSeconds:2, hint:"Hold your diary or item steady")
                }
                guard token == generation, !Task.isCancelled else {return}
                if (provider.backend == .codexCLI || provider.usesLiveMultimodal) && decide == nil {
                    runCodexLiveGoal(cameraImage:frame, useGeminiLive:provider.usesLiveMultimodal)
                } else {
                    pendingCameraImage = frame
                    continueGoal()
                }
            } catch is CancellationError {
                return
            } catch {
                if token == generation {endGoal(SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret]))}
            }
        }
    }

    func beginGoal(_ request:String,launch:Command? = nil) {
        guard provider.ready else {status = AgentError.unavailable.localizedDescription;return}
        clearPausedGoal()
        help = false; clear();forget();text = "";steps = []
        ActionJournal.shared.beginTask(command:request, priorBundleID:target?.bundleIdentifier, priorAppName:name)
        var newGoal = Goal(request:request, previous:privateSession ? [] : conversationMemory.contextItems)
        newGoal.enforceVisiblePassage = !unleashed
        newGoal.taskContextBlock = privateSession ? "" : taskContext.promptBlock()
        newGoal.reflexApp = name
        newGoal.reflexHost = activeHost
        newGoal.reflexEligible = !privateSession && !VisualIntent.copyPrompt(request) && !Planner.isPureQuestion(request) && !Planner.isLocateQuery(request) && !Command.isGenerativeWrite(request) && !Command.isContextDependent(request)
        goal = newGoal
        if let launch, autoRun, executionMode == .drive {
            let token = generation
            busy = true
            goal?.launchInProgress = true
            goal?.reflexEligible = false
            prewarmTask?.cancel()
            windowCache = nil
            run = Task {
                guard token == generation, !Task.isCancelled else {return}
                let start = ProcessInfo.processInfo.systemUptime
                let ok = await perform(launch, autoExecute:true)
                guard token == generation, !Task.isCancelled else {return}
                goal?.launchInProgress = false
                if pending != nil {busy = false; resumeVoice(); return}
                guard ok, let app = target, app.isActive else {
                    endGoal(ok ? "The destination lost focus. Stopped before continuing." : status,badge:.needsAttention)
                    return
                }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime-start)*1000)
                goal?.localLaunchMs = elapsed
                goal?.totalDispatchMs += elapsed
                goal?.taskContextBlock += "\nThe first navigation step was already dispatched locally. Check the active destination, then complete the remaining request. Do not reopen a matching page or app."
                windowCache = nil
                startPlanner()
            }
            return
        }
        startPlanner()
    }

    func startPlanner() {
        if (provider.backend == .codexCLI || provider.usesLiveMultimodal) && decide == nil {
            if provider.usesGeminiLive && !liveAudioActive && ContinuousLoopConfig.supportsLineLoop(provider) && Self.continuousFastLoop {
                runContinuousGoal()
            } else {
                runCodexLiveGoal(useGeminiLive:provider.usesLiveMultimodal)
            }
        } else if decide == nil && Self.continuousFastLoop && ContinuousLoopConfig.supportsLineLoop(provider) {
            runContinuousGoal()
        } else {
            continueGoal()
        }
    }
    func endGoal(_ message:String,response:String? = nil,remember:Bool = false,badge:VerificationBadge? = nil,preservePausedGoal:Bool = false) {
        let wasPausedQuestion = preservePausedGoal || (goal?.pausedQuestionMode == true)
        let quiet = !wasPausedQuestion && quietActions && executionMode.allowsChanges && ReplyPolicy.quietCompletion(
            request:goal?.request ?? lastSubmitted,response:response ?? message,badge:badge)
        if remember && !privateSession, let goal {
            conversation.append(String(goal.request.prefix(250))+" → "+String((response ?? message).prefix(300)))
            conversation = Array(conversation.suffix(3))
            conversationMemory.append(request: goal.request, answer: response ?? message)
            if !wasPausedQuestion {
                taskContext.recordTurn(request:goal.request, outcome:response ?? message, app:name, host:activeHost)
            }
        }
        if !wasPausedQuestion {
            _ = ActionJournal.shared.finishTask()
        }
        pauseVoice()
        verificationState = badge
        goal = nil;busy = false;status = wasPausedQuestion && hasPausedGoal ? "\(message) · Paused task kept" : message;focus = UUID()
        if let response {
            outputTitle = wasPausedQuestion ? "BLUESKI  ·  PAUSED Q&A" : ("BLUESKI  ·  "+provider.backend.rawValue.uppercased())
            output = response
            if !quiet {
                let expandForReply = (badge == .needsAttention)
                    ? (response.count > 120 || response.contains("\n"))
                    : (response.count > 65)
                if expandForReply || wasPausedQuestion {expanded = true} else if !expanded {flashToast(duration:badge == .needsAttention ? 4.5 : 3.2)}
            }
        } else if !expanded {
            flashToast()
        }
        if quiet {toastTask?.cancel(); toastVisible = false; VoiceCues.shared.play(.done); resumeVoice()}
        else if let response {
            VoiceCues.shared.play(badge == .needsAttention ? .error : .done)
            speakReply(response)
        } else {
            if badge == .needsAttention { VoiceCues.shared.play(.error) }
            resumeVoice()
        }
    }

    /// Surface asynchronous verification results transparently without interrupting newer user commands:
    /// transitions `Executed` -> `Verified ✓` or `Needs attention · <reason>`.
    func applyAsyncVerificationResult(token:UUID, engineLabel:String, verdict:StepDoneVerdict) {
        guard !busy, goal == nil, lastCompletedVerifyToken == token else {return}
        switch verdict {
        case .verified:
            verificationState = .verified
            status = "\(engineLabel) · Verified ✓"
            if !expanded && !quietActions {flashToast(duration:2.0)}
        case .incomplete(let why):
            verificationState = .needsAttention
            status = "Needs attention · \(why)"
            if !expanded {flashToast(duration:4.5)}
        case .unavailable:
            verificationState = .executed
        }
    }

    /// Capture current app, AX controls, active browser URL, fast OCR, and optional Set-of-Mark screenshot
    /// with all 4 stages (AX scan, BrowserContext, Vision OCR, FrameGate luma sampling) running in parallel,
    /// and zero duplicate capture when `preCapturedImage` is already available from `FrameGate.waitForReaction`.
    func captureObservation(
        useCache:Bool,
        annotate:Bool,
        allowImage:Bool,
        preCapturedImage:CGImage? = nil
    ) async throws -> (view:Observation, found:[Control], window:AXUIElement?, windowID:CGWindowID?) {
        guard let app = self.target, app.isActive else {throw AgentError.noWindow}
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.22)
        if trusted {enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)}
        let window:AXUIElement? = trusted ? attr(root,"AXFocusedWindow") : nil
        let field:AXUIElement? = trusted ? attr(root,"AXFocusedUIElement") : nil
        let role:String = field.flatMap{attr($0,"AXRole")} ?? ""
        let secure = !unleashed && (role == "AXSecureTextField" || field.flatMap{attr($0,"AXSubrole") as String?} == "AXSecureTextField")
        var view = Observation(app:name, title:window.flatMap{attr($0,"AXTitle")} ?? "", focus:secure ? "secure" : role)

        let request = goal?.request ?? ""
        let detailed = VisualIntent.needsDetail(request)
        let reading = VisualIntent.copyPrompt(request)
        view.readingPrompt = reading
        let cached = useCache && !detailed ? freshCache(pid:pid, maxAge:1.5) : nil
        let scanTask:Task<[Control],Never>? = cached == nil ? Task.detached(priority:.userInitiated) {window.map(scan) ?? []} : nil
        let pageTask:Task<PageInfo,Never>? = cached == nil ? Task.detached(priority:.userInitiated) {BrowserContext.inspect(app:app, window:window)} : nil
        defer {scanTask?.cancel(); pageTask?.cancel()}
        try Task.checkCancellation()

        let id = WindowReader.firstWindow(pid)
        let canSee = visionEnabled && !WindowReader.excluded(app.bundleIdentifier) && !secure && id != nil && CGPreflightScreenCaptureAccess() && (unleashed || !reading || canShareWindow(app))
        if !canSee {
            LiveScreenFeed.shared.setPrivacyPaused(true)
        }
        var rawImage:CGImage? = canSee && !detailed ? (preCapturedImage ?? cached?.image) : nil
        var feedGrid:[UInt8]? = nil
        if canSee && !detailed && rawImage == nil && Session.continuousFastLoop, let wid = id,
           let feedFrame = LiveScreenFeed.shared.latestFrame(for: pid, windowID: wid, allowSame: true) {
            rawImage = feedFrame.image
            feedGrid = feedFrame.grid
        }
        var ocrItems:[ScreenText] = (canSee && preCapturedImage == nil) ? (cached?.ocr ?? []) : []
        if canSee && rawImage == nil && (allowImage || ocrItems.isEmpty) {
            rawImage = try? await WindowReader.capture(pid, maxEdge:detailed ? 1600 : 800)
        }
        let ocrTask:Task<[ScreenText],Never>? = (canSee && ocrItems.isEmpty && rawImage != nil)
            ? Task.detached(priority:.userInitiated) { [img = rawImage!] in WindowReader.recognizeWithCoords(img,detailed:detailed) }
            : nil
        let gridTask:Task<[UInt8]?,Never>? = (allowImage && rawImage != nil && feedGrid == nil)
            ? Task.detached(priority:.userInitiated) { [img = rawImage!] in FrameGate.sample(img) }
            : nil
        defer {ocrTask?.cancel(); gridTask?.cancel()}

        try Task.checkCancellation()
        guard app.isActive else {throw AgentError.changed}
        let found:[Control] = if let cached {cached.controls} else {await scanTask!.value}
        let page:PageInfo = if let cached {cached.page} else {await pageTask!.value}
        if let ocrTask {ocrItems = await ocrTask.value}
        let rawGrid:[UInt8]? = if let feedGrid {feedGrid} else if let gridTask {await gridTask.value} else {nil}
        try Task.checkCancellation()
        guard app.isActive else {throw AgentError.changed}

        if detailed && rawImage != nil {
            guard id == WindowReader.firstWindow(pid), !WindowReader.excluded(app.bundleIdentifier),
                  !secure, unleashed || !reading || canShareWindow(app) else {throw AgentError.changed}
            if let current:AXUIElement = attr(root,"AXFocusedUIElement"),
               (attr(current,"AXSubrole") as String? == "AXSecureTextField" || attr(current,"AXRole") as String? == "AXSecureTextField") {
                throw InputFailure.secure
            }
        }
        view.labels = found.map{$0.label}
        view.controlCoords = found.map{($0.normX,$0.normY)}
        view.screenTexts = ocrItems
        view.injectionSnippets = ocrItems.filter(\.flaggedInjection).map(\.text)
        if let rawImage, allowImage {
            view.rawImage = rawImage
            view.rawGrid = rawGrid
            view.captureID = id
            let blocked = self.unleashed ? [] : ocrItems.filter { $0.redactedSecret || $0.flaggedInjection }.map(\.normBox)
            if annotate && !detailed {
                let boxes = found.prefix(45).enumerated().map { idx, c in
                    MarkBox(index:idx+1, minX:c.normBox.minX, minY:c.normBox.minY, width:c.normBox.width, height:c.normBox.height)
                }
                view.image = WindowReader.annotate(rawImage, marks:boxes, showGrid:true, blockedNormRects:blocked)
                view.annotated = true
            } else {
                view.image = blocked.isEmpty ? rawImage : WindowReader.annotate(rawImage, marks:[], showGrid:false, blockedNormRects:blocked)
            }
        }
        if let pageURL = page.url {
            view.url = pageURL.absoluteString
            activeHost = page.host ?? ""
            recentSite.record(pageURL,pid:pid,now:ProcessInfo.processInfo.systemUptime)
        } else {
            activeHost = ""
        }
        return (view, found, window, id)
    }

    /// Ultra-fast persistent live tool-calling loop supporting BOTH `codex app-server` AND `Gemini Live WebSocket`:
    /// streams narration deltas, enforces `InputGuard` user-takeover safety, executes `desktop` + `files` + `camera`,
    /// compiles System-1 reflexes, and feeds fresh screenshots straight back into the live turn.
    func runCodexLiveGoal(cameraImage:CGImage? = nil, useGeminiLive:Bool = false) {
        guard let task = goal else {return}
        busy = true
        let engineLabel = useGeminiLive ? "Gemini Live" : "Codex"
        let modeSnapshot = executionMode
        let tRunStart = ProcessInfo.processInfo.systemUptime
        status = cameraImage != nil ? "\(engineLabel) · reading your camera image…" : "\(engineLabel) · looking at "+name+"…"
        let token = generation
        if handsFree {resumeVoice(interrupt:true)}

        run = Task {
            do {
                if Self.continuousFastLoop {
                    self.refreshLiveScreenFeedIfAllowed()
                }
                let annotate = !Planner.isPureQuestion(task.request) && !task.pausedQuestionMode
                let initial = try? await captureObservation(useCache:true, annotate:annotate, allowImage:cameraImage == nil)
                guard token == generation, !Task.isCancelled else {return}
                let observeMs = Int(((ProcessInfo.processInfo.systemUptime - tRunStart) * 1000).rounded())

                let initView = initial?.view ?? Observation(app:name)
                let initFound = initial?.found ?? []
                let initWindow = initial?.window
                let speechOnsetRef = LiveScreenFeed.shared.consumeSpeechOnset(for:target?.processIdentifier, windowID:initView.captureID)
                let onsetNote = (speechOnsetRef != nil && speechOnsetRef?.image !== initView.rawImage)
                    ? "Note: User initiated speech slightly earlier while this window was active; resolve deictic terms against current evidence.\n"
                    : ""
                let partialNote = task.partialTypedPrefix.isEmpty
                    ? ""
                    : "Partial typing already committed on screen: \"\(task.partialTypedPrefix)\". Only send remaining delta if needed.\n"

                let modePrefix:String
                if task.pausedQuestionMode {
                    modePrefix = "PAUSED TASK READ-ONLY QUESTION MODE: Answer ONLY the user's question concisely using current screen/app evidence. Do NOT call desktop or files tools.\n"
                } else {
                    switch modeSnapshot {
                    case .guide:
                        modePrefix = "GUIDE MODE IS ACTIVE: Do NOT click, type, scroll, drag, open apps, or run mutating actions. ONLY answer concisely and optionally draw visual overlays using annotate_circle, annotate_box, annotate_line, annotate_label, or point.\n"
                    case .dryRun:
                        modePrefix = "DRY-RUN MODE IS ACTIVE: Plan the exact actions you would take; Blueski will preview them visually without modifying the Mac.\n"
                    case .background:
                        modePrefix = "BACKGROUND MODE IS ACTIVE: Prefer numbered Accessibility clicks (click ID) and typing without relying on cursor focus.\n"
                    case .drive:
                        modePrefix = ""
                    }
                }
                let cameraPrefix = cameraImage != nil
                    ? "The FIRST attached image is a live un-mirrored photo from the user's Mac camera showing what they are holding (e.g. a diary, notebook, whiteboard, or item). Carefully read EVERY handwritten or printed task/text in this camera photo and execute ALL safe tasks autonomously step-by-step using `desktop` and `files`.\n"
                    : ""
                let ctxPrefix = task.taskContextBlock.isEmpty ? "" : "Persistent task context:\n\(task.taskContextBlock)\n"
                let appNoteBlock = AppNotesStore.shared.promptBlock(forBundleID:target?.bundleIdentifier, privateSession:privateSession)
                let startPrompt = """
                \(modePrefix)\(cameraPrefix)\(onsetNote)\(partialNote)\(ctxPrefix)User request: \(task.request.prefix(650))\(appNoteBlock)
                \(initView.evidence(maxControls:45))
                """
                let modelID = provider.effectiveModel
                let useFast = provider.fastTier
                let prefs = provider.customPreferences
                let configSnapshot = provider
                status = cameraImage != nil
                    ? "\(engineLabel) · executing tasks from camera…"
                    : (useGeminiLive ? "Gemini Live · streaming…" : (useFast ? "Codex Fast · thinking…" : "Codex · thinking…"))

                @MainActor final class CodexTurnState {
                    var found:[Control]
                    var window:AXUIElement?
                    var view:Observation
                    var round = 0
                    var guardState = InputGuard()
                    var userTookOver = false
                    var compiledSteps:[ReflexStep] = []
                    var reflexEligible:Bool
                    var lastRawImage:CGImage?
                    var lastRawGrid:[UInt8]?
                    var lastSentWindowID:CGWindowID?
                    var lastSentHadImage:Bool
                    var totalDispatchMs = 0
                    var totalSettleMs = 0
                    var sawPixelChange = false
                    var hasUnfinishedTruncation = false
                    var hadFailures = false
                    var hadApprovalPause = false
                    var sawPostActionObservation = false
                    var lastActionWasDesktop = false
                    var fileOpsLog:[FileOpRecord] = []
                    var lastOpenedApp:String? = nil
                    init(found:[Control], window:AXUIElement?, view:Observation, reflexEligible:Bool, rawImage:CGImage?, rawGrid:[UInt8]?) {
                        self.found = found; self.window = window; self.view = view; self.reflexEligible = reflexEligible; self.lastRawImage = rawImage; self.lastRawGrid = rawGrid; self.lastSentWindowID = view.captureID; self.lastSentHadImage = view.image != nil
                    }
                }
                let canLearn = modeSnapshot == .drive && task.localLaunchMs == nil && cameraImage == nil && !privateSession && !VisualIntent.copyPrompt(task.request) && !Planner.isPureQuestion(task.request) && !Planner.isLocateQuery(task.request) && !Command.isGenerativeWrite(task.request) && !Command.isContextDependent(task.request)
                let state = CodexTurnState(found:initFound, window:initWindow, view:initView, reflexEligible:canLearn, rawImage:initView.rawImage ?? initView.image, rawGrid:initView.rawGrid)
                let watch = WindowWatch()
                defer {watch.stop()}
                if cameraImage == nil {watch.start(self,view:initView)}
                var refreshCount = 0
                let reflexApp = name
                let reflexHost = activeHost

                let quiet = quietActions
                let deltaHandler:@Sendable (String) -> Void = { [weak session = self] text in
                    guard !quiet else {return}
                    Task { @MainActor in
                        guard let session, session.generation == token, session.busy, session.goal != nil else {return}
                        let brief = String(text.prefix(120))
                        if !brief.isEmpty {session.status = brief}
                    }
                }

                let desktopHandler:@Sendable ([Decision], String, Bool) async -> CodexAppServer.ToolOutcome = { [weak session = self] steps, note, _ in
                    guard let session else {return CodexAppServer.ToolOutcome(success:false, text:"Session closed.", image:nil)}
                    let runOnMain:@MainActor () async -> CodexAppServer.ToolOutcome = {
                        guard session.generation == token, !Task.isCancelled else {
                            return CodexAppServer.ToolOutcome(success:false, text:"Cancelled by user.", image:nil)
                        }
                        guard !watch.lostFocus else {
                            state.hadFailures = true
                            state.reflexEligible = false
                            return CodexAppServer.ToolOutcome(success:false,text:"Window observation interrupted. Stopped before acting.",image:nil,done:true)
                        }
                        let stale = watch.stale
                        watch.stop()
                        if stale {
                            state.sawPostActionObservation = false
                            state.reflexEligible = false
                            refreshCount += 1
                            guard refreshCount <= 2,
                                  let fresh = try? await session.captureObservation(useCache:false,annotate:true,allowImage:true),
                                  session.generation == token, fresh.view.image != nil, fresh.view.focus != "secure" else {
                                state.hadFailures = true
                                return CodexAppServer.ToolOutcome(success:false,text:"Window kept changing or became unavailable. Paused safely before acting.",image:nil,done:true)
                            }
                            state.view = fresh.view
                            state.window = fresh.window
                            state.found = fresh.found
                            state.lastRawImage = fresh.view.rawImage ?? fresh.view.image
                            state.lastRawGrid = fresh.view.rawGrid
                            watch.start(session,view:fresh.view)
                            return CodexAppServer.ToolOutcome(success:false,text:"Screen changed while planning. No steps executed. Replan from the updated window.\n" + fresh.view.evidence, image:fresh.view.image)
                        }
                        state.sawPostActionObservation = false
                        if state.round > 0 && modeSnapshot == .drive {
                            do {
                                try state.guardState.checkTakeover()
                            } catch {
                                state.userTookOver = true
                                session.status = error.localizedDescription
                                return CodexAppServer.ToolOutcome(success:false, text:error.localizedDescription, image:nil, done:true)
                            }
                        } else {
                            state.guardState.noteOwnPointer(CGEvent(source:nil)?.location ?? .zero)
                        }
                        state.round += 1
                        if !note.isEmpty {session.goal?.note = note}
                        let batchSteps = Array(steps.prefix(6))
                        let beforeView = state.view
                        var results:[String] = []
                        var changedScreen = false
                        var allSucceeded = true
                        var executedCount = 0
                        var skippedSteps:[Decision] = []
                        var batchOpenedApp:String? = nil

                        for (idx, move) in batchSteps.enumerated() {
                            guard session.generation == token, !Task.isCancelled else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Cancelled.", image:nil)
                            }
                            if idx > 0 && modeSnapshot == .drive {
                                do {
                                    try state.guardState.checkTakeover()
                                } catch {
                                    state.userTookOver = true
                                    session.status = error.localizedDescription
                                    return CodexAppServer.ToolOutcome(success:false, text:error.localizedDescription, image:nil, done:true)
                                }
                            }
                            if move.action == "search" {
                                state.reflexEligible = false
                                guard modeSnapshot.allowsChanges, session.executionMode.allowsChanges else {
                                    return CodexAppServer.ToolOutcome(success:false, text:"Preview only. No browser opened.", image:nil)
                                }
                                var comps = URLComponents(string:"https://duckduckgo.com/")
                                comps?.queryItems = [URLQueryItem(name:"q", value:move.argument)]
                                session.ownLaunch = true
                                defer {session.ownLaunch = false}
                                if let url = comps?.url, NSWorkspace.shared.open(url) {
                                    results.append("Opened search for \(move.argument)")
                                    executedCount = idx + 1
                                    changedScreen = true
                                    skippedSteps = Array(batchSteps.dropFirst(idx + 1))
                                    break
                                }
                                state.hadFailures = true
                                state.reflexEligible = false
                                return CodexAppServer.ToolOutcome(success:false, text:"Invalid search query.", image:nil)
                            }
                            let command:Command
                            do {
                                command = try Planner.command(move, view:state.view)
                            } catch {
                                state.hadFailures = true
                                state.reflexEligible = false
                                return CodexAppServer.ToolOutcome(success:false, text:"Invalid step \(move.action) \(move.argument): \(error.localizedDescription)", image:nil)
                            }
                            if case .point = command, let win = state.window, let item = Int(move.argument), item > 0, item <= state.found.count {
                                if session.autoRun {session.expanded = false; session.toastVisible = true}
                                session.controls = [state.found[item-1]]; session.scannedWindow = win; session.marks.draw(session.controls)
                                results.append("Highlighted \(state.found[item-1].label)")
                                executedCount = idx + 1
                                skippedSteps = Array(batchSteps.dropFirst(idx + 1))
                                break
                            }
                            if case .press = command, let win = state.window {
                                session.controls = state.found; session.scannedWindow = win
                            }
                            _ = try? session.goal?.record(move, in:state.view)
                            let stepNum = session.goal?.history.count ?? state.round
                            session.status = "Step \(stepNum) · \(note.isEmpty ? move.action : note)"
                            let allowWebTyping = InputTarget.prefersWebAreaTyping(bundleID:session.target?.bundleIdentifier, name:session.name) || idx > 0
                            let stepGate = await session.performWithSafetyGate(
                                command,
                                move:move,
                                userRequest:task.request,
                                observed:state.view,
                                allowWebAreaTyping:allowWebTyping,
                                receiptSeq:stepNum
                            )
                            let ok = stepGate.ok
                            state.totalDispatchMs += stepGate.receipt.dispatchMs
                            state.guardState.noteOwnPointer(CGEvent(source:nil)?.location ?? state.guardState.expectedCursor)
                            state.guardState.noteOwnKeyboard()
                            guard session.generation == token else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Cancelled.", image:nil)
                            }
                            if session.pending != nil || stepGate.receipt.pausedForConfirm {
                                state.hadApprovalPause = true
                                state.reflexEligible = false
                                return CodexAppServer.ToolOutcome(success:false, text:"Paused for user confirmation on sensitive action.", image:nil, done:true)
                            }
                            executedCount = idx + 1
                            if stepGate.receipt.blockedBySafety {
                                allSucceeded = false
                                state.hadFailures = true
                                state.reflexEligible = false
                                results.append(stepGate.receipt.receiptLine)
                                skippedSteps = Array(batchSteps.dropFirst(idx + 1))
                                break
                            }
                            if !ok {
                                allSucceeded = false
                                state.hadFailures = true
                                state.reflexEligible = false
                                results.append("Failed: \(session.status)")
                                skippedSteps = Array(batchSteps.dropFirst(idx + 1))
                                break
                            }
                            results.append(stepGate.receipt.receiptLine)
                            if state.reflexEligible {
                                switch command {
                                case .open(let a): state.compiledSteps.append(ReflexStep(kind:"open", value:a))
                                case .visit(let v): state.compiledSteps.append(ReflexStep(kind:"visit", value:v.url.absoluteString))
                                case .press(let idStr):
                                    if let cIdx = Int(idStr), cIdx > 0, cIdx <= state.found.count {
                                        state.compiledSteps.append(ReflexStep(kind:"clickLabel", value:state.found[cIdx-1].label))
                                    } else {state.reflexEligible = false}
                                case .clickXY(let pt): state.compiledSteps.append(ReflexStep(kind:"clickXY", value:pt.formatted))
                                case .doubleClickXY(let pt): state.compiledSteps.append(ReflexStep(kind:"doubleClickXY", value:pt.formatted))
                                case .rightClickXY(let pt): state.compiledSteps.append(ReflexStep(kind:"rightClickXY", value:pt.formatted))
                                case .key(let k): state.compiledSteps.append(ReflexStep(kind:"key", value:k.name))
                                case .scroll(let d): state.compiledSteps.append(ReflexStep(kind:"scroll", value:d < 0 ? "up" : "down"))
                                default: state.reflexEligible = false
                                }
                                if state.compiledSteps.count > 4 {state.reflexEligible = false}
                            }
                            if case .open(let appName) = command {
                                batchOpenedApp = appName
                                state.lastOpenedApp = appName
                                changedScreen = true
                                skippedSteps = Array(batchSteps.dropFirst(idx + 1))
                                break
                            }
                            if case .visit = command {
                                changedScreen = true
                                skippedSteps = Array(batchSteps.dropFirst(idx + 1))
                                break
                            }
                            if case .wait = command {
                                skippedSteps = Array(batchSteps.dropFirst(idx+1))
                                break
                            }
                            if case .type = command, !session.unleashed, beforeView.readingPrompt {
                                skippedSteps = Array(batchSteps.dropFirst(idx+1))
                                break
                            }
                            if case .dragXY = command {
                                skippedSteps = Array(batchSteps.dropFirst(idx + 1))
                                break
                            }
                            if idx + 1 < batchSteps.count {
                                try? await Task.sleep(nanoseconds:18_000_000)
                            }
                        }

                        // OpenSky + Freefall observe-then-conclude loop:
                        // Wait on FrameGate using unannotated rawGrid, then pass reaction.image directly into
                        // captureObservation so we NEVER do a duplicate ScreenCaptureKit capture!
                        session.refresh()
                        var reaction:(image:CGImage?, change:FrameChange?, waitMs:Int)? = nil
                        let reactionPID = session.target?.processIdentifier
                        let hudActions:Set<String> = ["annotate_box","annotate_circle","annotate_line","annotate_label","point"]
                        let executedSlice = batchSteps.prefix(executedCount)
                        let onlyHUD = !executedSlice.isEmpty && executedSlice.allSatisfy { hudActions.contains($0.action) }
                        let alreadyWaited = (executedCount > 0 && batchSteps[executedCount-1].action == "wait") || onlyHUD
                        if !alreadyWaited, session.visionEnabled, let targetPID = reactionPID {
                            if Session.continuousFastLoop, LiveScreenFeed.shared.isStreaming, LiveScreenFeed.shared.latestSequence > 0, let curBID = session.target?.bundleIdentifier {
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: ContinuousLoopConfig.defaultQuietPeriodMs)
                                let seqBefore = LiveScreenFeed.shared.latestSequence
                                if let settled = await LiveScreenFeed.shared.awaitSettledFrame(pid:targetPID, bundleID:curBID, afterSequence:seqBefore, maxWaitMs:changedScreen ? 220 : 120, maxEdge:800) {
                                    let changed = settled.sequence > seqBefore
                                    reaction = (settled.image, changed ? settled.change : nil, LiveScreenFeed.shared.currentTelemetry.lastQuietWaitMs)
                                } else if changedScreen {
                                    reaction = await FrameGate.waitForReaction(pid:targetPID, beforeImage:state.lastRawImage, beforeGrid:state.lastRawGrid, maxWaitMs:240, maxEdge:800)
                                }
                            } else {
                                reaction = await FrameGate.waitForReaction(pid:targetPID, beforeImage:state.lastRawImage, beforeGrid:state.lastRawGrid, maxWaitMs:changedScreen ? 260 : 140, maxEdge:800)
                            }
                        }
                        if let reaction {
                            state.totalSettleMs += reaction.waitMs
                            if reaction.change != nil {state.sawPixelChange = true}
                        }
                        session.refresh()
                        let reusableImg:CGImage? = (reactionPID != nil && session.target?.processIdentifier == reactionPID) ? reaction?.image : nil
                        let updated = try? await session.captureObservation(useCache:false, annotate:true, allowImage:true, preCapturedImage:reusableImg)
                        if let updated {
                            var mergedView = updated.view
                            if !state.fileOpsLog.isEmpty {
                                mergedView.text = TaskVerifier.formatFileOpsEvidence(state.fileOpsLog)
                            }
                            state.found = updated.found
                            state.window = updated.window
                            state.view = mergedView
                            state.lastRawImage = updated.view.image
                            state.lastRawGrid = updated.view.rawGrid
                            state.sawPostActionObservation = true
                            state.lastActionWasDesktop = true
                            watch.start(session,view:updated.view)
                        }
                        state.hasUnfinishedTruncation = !skippedSteps.isEmpty

                        let batchSummary = BatchExecutionSummary(
                            requestedSteps:batchSteps,
                            executedCount:executedCount,
                            skippedSteps:skippedSteps,
                            allSucceeded:allSucceeded,
                            changedScreen:changedScreen,
                            openedApp:batchOpenedApp
                        )
                        let feedback = TaskVerifier.buildToolFeedback(
                            summary:batchSummary,
                            executedSummary:results.joined(separator:"; "),
                            before:beforeView,
                            after:updated?.view,
                            pixelChange:reaction?.change,
                            frontBundleID:session.target?.bundleIdentifier,
                            background:modeSnapshot == .background,
                            dryRun:modeSnapshot == .dryRun
                        )
                        let partialNote = (session.goal?.partialTypedPrefix.isEmpty == false)
                            ? "\nPartial typing receipt on screen: \"\(session.goal?.partialTypedPrefix ?? "")\"."
                            : ""
                        if let updated {
                            let visualInput = executedSlice.contains { ["type","key","click","click_xy","double_click_xy","right_click_xy"].contains($0.action) }
                            let gridsMatch:Bool = {
                                guard let b = beforeView.rawGrid, let a = updated.view.rawGrid,
                                      b.count == FrameGate.cols * FrameGate.rows, a.count == b.count else {return false}
                                return FrameGate.diff(before:b, after:a) == nil
                            }()
                            let unchangedFrame = !changedScreen && !visualInput && reaction?.change == nil && gridsMatch && state.lastSentHadImage && updated.view.captureID != nil && state.lastSentWindowID == updated.view.captureID && !onlyHUD
                            let text = "\(feedback)\(partialNote)\(unchangedFrame ? "\n(Screen unchanged since previous frame.)" : "")\n\(updated.view.evidence(maxControls:45))"
                            if !unchangedFrame {
                                state.lastSentWindowID = updated.view.captureID
                                state.lastSentHadImage = updated.view.image != nil
                            }
                            return CodexAppServer.ToolOutcome(success:allSucceeded, text:text, image:unchangedFrame ? nil : updated.view.image, done:false)
                        }
                        return CodexAppServer.ToolOutcome(success:allSucceeded, text:feedback + partialNote, image:nil, done:false)
                    }
                    return await runOnMain()
                }

                let filesHandler:@Sendable (CodexAppServer.FilesToolRequest) async -> CodexAppServer.ToolOutcome = { [weak session = self] req in
                    guard let session else {return CodexAppServer.ToolOutcome(success:false, text:"Session closed.", image:nil)}
                    let runOnMain:@MainActor () async -> CodexAppServer.ToolOutcome = {
                        guard session.generation == token, !Task.isCancelled else {
                            return CodexAppServer.ToolOutcome(success:false, text:"Cancelled by user.", image:nil)
                        }
                        state.round += 1
                        state.reflexEligible = false
                        watch.stop()
                        state.sawPostActionObservation = false
                        if !req.note.isEmpty {session.goal?.note = req.note}
                        session.status = req.note.isEmpty ? "Files · \(req.op)…" : req.note
                        let args:[String:Any] = [
                            "op":req.op,
                            "path":req.path,
                            "destination":req.destination,
                            "query":req.query,
                            "content":req.content,
                            "target":req.target,
                            "copy_to_clipboard":req.copyToClipboard,
                            "append":req.append,
                            "x":req.x,"y":req.y,"w":req.w,"h":req.h,
                            "seconds":req.seconds
                        ]
                        let opLower = req.op.lowercased()
                        let mutatingFileOps:Set<String> = ["write_text","copy","move","mkdir","open_file","record","clipboard_write"]
                        if !session.autoRun && !session.unleashed && mutatingFileOps.contains(opLower) {
                            state.hadApprovalPause = true
                            let targetDesc = req.path.isEmpty ? req.destination : req.path
                            let modeSnap = modeSnapshot.allowsChanges ? session.executionMode : modeSnapshot
                            let pidSnap = session.target?.processIdentifier
                            _ = session.prepare("Run file action \(req.op) on \(targetDesc.isEmpty ? "user folder" : targetDesc)?", sensitive:opLower == "open_file" || opLower == "write_text") {
                                let res = try await MacTools.runToolCall(args:args, targetPID:pidSnap, mode:modeSnap)
                                return res.summary
                            }
                            return CodexAppServer.ToolOutcome(success:false, text:"Paused for user confirmation on file action \(req.op).", image:nil, done:true)
                        }
                        let opensExternal = opLower == "open_file" || opLower == "reveal"
                        if opensExternal {session.ownLaunch = true}
                        defer {if opensExternal {session.ownLaunch = false}}
                        do {
                            let res = try await MacTools.runToolCall(args:args, targetPID:session.target?.processIdentifier, mode:modeSnapshot.allowsChanges ? session.executionMode : modeSnapshot)
                            guard session.generation == token else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Cancelled.", image:nil)
                            }
                            if !session.privateSession, let path = res.path {
                                session.taskContext.recordFile(path)
                            }
                            state.fileOpsLog.append(FileOpRecord(op:req.op, path:res.path, summary:res.summary))
                            state.view = Observation(app:session.name, text:TaskVerifier.formatFileOpsEvidence(state.fileOpsLog))
                            state.sawPostActionObservation = true
                            state.lastActionWasDesktop = false
                            state.found = []
                            state.window = nil
                            state.lastRawImage = nil
                            state.lastRawGrid = nil
                            session.status = res.summary
                            return CodexAppServer.ToolOutcome(success:true, text:res.summary, image:nil, done:false)
                        } catch {
                            let msg = SecretRedactor.redact(error.localizedDescription, extraSecrets:[configSnapshot.secret])
                            state.hadFailures = true
                            session.status = msg
                            return CodexAppServer.ToolOutcome(success:false, text:msg, image:nil)
                        }
                    }
                    return await runOnMain()
                }

                let cameraHandler:@Sendable (String) async -> CodexAppServer.ToolOutcome = { [weak session = self] reason in
                    guard let session else {return CodexAppServer.ToolOutcome(success:false, text:"Session closed.", image:nil)}
                    let runOnMain:@MainActor () async -> CodexAppServer.ToolOutcome = {
                        guard session.generation == token, !Task.isCancelled else {
                            return CodexAppServer.ToolOutcome(success:false, text:"Cancelled by user.", image:nil)
                        }
                        guard modeSnapshot.allowsChanges, session.executionMode.allowsChanges else {
                            return CodexAppServer.ToolOutcome(success:false, text:"Camera disabled in preview mode.", image:nil)
                        }
                        state.reflexEligible = false
                        state.sawPostActionObservation = false
                        watch.stop()
                        session.status = "Camera · \(reason)"
                        do {
                            let photo = try await session.camera.captureWithPreview(countdownSeconds:2, hint:reason)
                            guard session.generation == token else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Cancelled.", image:nil)
                            }
                            session.status = "Analyzing camera photo…"
                            return CodexAppServer.ToolOutcome(success:true, text:"Captured crisp un-mirrored camera photo of what the user is holding. Read all text/tasks carefully and execute them.", image:photo)
                        } catch {
                            return CodexAppServer.ToolOutcome(success:false, text:error.localizedDescription, image:nil)
                        }
                    }
                    return await runOnMain()
                }

                var (finalReply, rounds):(String, Int)
                if useGeminiLive {
                    (finalReply, rounds) = try await GeminiLiveClient.shared.runTurn(
                        config:configSnapshot,
                        prompt:startPrompt,
                        image:initView.image,
                        cameraImage:cameraImage,
                        onDelta:deltaHandler,
                        onDesktopCall:desktopHandler,
                        onFilesCall:filesHandler,
                        onCameraCall:cameraHandler
                    )
                } else {
                    (finalReply, rounds) = try await CodexAppServer.shared.runTurn(
                        model:modelID,
                        fastTier:useFast,
                        preferences:prefs,
                        prompt:startPrompt,
                        image:initView.image,
                        cameraImage:cameraImage,
                        onDelta:deltaHandler,
                        onToolCall:desktopHandler,
                        onFilesCall:filesHandler,
                        onCameraCall:cameraHandler
                    )
                }
                guard token == generation else {return}
                if state.userTookOver {endGoal(InputFailure.userTakeover.localizedDescription); return}
                if pending != nil {busy = false; resumeVoice(); return}

                @MainActor func ensureFreshForVerification() async throws {
                    guard !watch.lostFocus else {throw AgentError.changed}
                    let staleAfterTurn = watch.stale
                    watch.stop()
                    guard staleAfterTurn && state.lastActionWasDesktop else {return}
                    // Stale screen MUST be freshly recaptured (even in mixed file + desktop workflows);
                    // if recapture fails, invalidate post-action observation so stale evidence can NEVER be verified!
                    state.sawPostActionObservation = false
                    var recapturedOK = false
                    if let fresh = try? await captureObservation(useCache:false,annotate:true,allowImage:true),
                       fresh.view.image != nil, fresh.view.focus != "secure" {
                        var mergedView = fresh.view
                        if !state.fileOpsLog.isEmpty {
                            mergedView.text = TaskVerifier.formatFileOpsEvidence(state.fileOpsLog)
                        }
                        state.view = mergedView
                        state.window = fresh.window
                        state.found = fresh.found
                        state.lastRawImage = fresh.view.image
                        state.lastRawGrid = fresh.view.rawGrid
                        state.sawPostActionObservation = true
                        recapturedOK = true
                    }
                    if TaskVerifier.resolveFinalFreshness(staleAfterTurn:staleAfterTurn, lastActionWasDesktop:state.lastActionWasDesktop, recapturedOK:recapturedOK) == .staleRecaptureFailed {
                        state.hadFailures = true
                        state.reflexEligible = false
                    }
                }

                try await ensureFreshForVerification()
                guard token == generation else {return}

                // v2.3 Real-Time Verification Pipeline:
                // 1) ALWAYS run synchronous 0 ms OS `appCheck` (Freefall bundle-ID identity check).
                // 2) In default real-time mode (strictBlockingVerify == false), remote frontier models ALREADY inspected
                //    the fresh post-action screenshot before replying, so we NEVER stall the user for 8 seconds!
                //    Instead, LLM `verifyStepDone` runs asynchronously on an isolated thread strictly to gate ReflexEngine learning.
                // 3) If `strictBlockingVerify` is enabled in Settings (or Apple local ~250ms), run blocking verification + 1 recovery turn.
                var verdict:StepDoneVerdict = .unavailable
                let shouldVerify = rounds > 0
                    && (modeSnapshot == .drive || modeSnapshot == .background)
                    && !state.hasUnfinishedTruncation
                    && state.sawPostActionObservation
                    && !state.hadFailures
                    && !TaskVerifier.isIncompleteOrRefusalReply(finalReply)
                let strictVerify = Self.strictBlockingVerify || configSnapshot.backend == .apple
                if shouldVerify {
                    if let osFail = TaskVerifier.appCheck(
                        openedApp:state.lastOpenedApp,
                        frontmostApp:state.view.app,
                        frontBundleID:target?.bundleIdentifier,
                        background:modeSnapshot == .background,
                        dryRun:modeSnapshot == .dryRun
                    ) {
                        verdict = .incomplete(reason:osFail)
                    } else if let blocker = goal?.typingBlocker, goal?.typingUncertain == false {
                        verdict = .incomplete(reason:blocker)
                    } else if strictVerify {
                        status = "Verifying result…"
                        verdict = await TaskVerifier.verifyStepDone(
                            task:task.request,
                            summary:finalReply,
                            observation:state.view,
                            provider:configSnapshot,
                            openedApp:state.lastOpenedApp,
                            frontBundleID:target?.bundleIdentifier,
                            background:modeSnapshot == .background,
                            dryRun:modeSnapshot == .dryRun
                        )
                    }
                    guard token == generation else {return}
                    // If OS appCheck or strict verifier flags an incomplete goal, give 1 recovery turn with the real observation!
                    if case .incomplete(let why) = verdict {
                        let recoveryPrompt = """
                        Verification check: the goal "\(task.request.prefix(400))" does not look complete yet (\(why)).
                        Inspect the attached current state carefully. Finish any remaining steps using `desktop` or `files`, or explain honestly what is blocking completion.
                        \(state.view.evidence(maxControls:45))
                        """
                        status = "\(engineLabel) · recovering…"
                        let (recReply, recRounds):(String, Int)
                        if useGeminiLive {
                            (recReply, recRounds) = try await GeminiLiveClient.shared.runTurn(
                                config:configSnapshot,
                                prompt:recoveryPrompt,
                                image:state.view.image,
                                cameraImage:nil,
                                onDelta:deltaHandler,
                                onDesktopCall:desktopHandler,
                                onFilesCall:filesHandler,
                                onCameraCall:cameraHandler
                            )
                        } else {
                            (recReply, recRounds) = try await CodexAppServer.shared.runTurn(
                                model:modelID,
                                fastTier:useFast,
                                preferences:prefs,
                                prompt:recoveryPrompt,
                                image:state.view.image,
                                cameraImage:nil,
                                onDelta:deltaHandler,
                                onToolCall:desktopHandler,
                                onFilesCall:filesHandler,
                                onCameraCall:cameraHandler
                            )
                        }
                        guard token == generation else {return}
                        try await ensureFreshForVerification()
                        guard token == generation else {return}
                        if state.userTookOver {endGoal(InputFailure.userTakeover.localizedDescription); return}
                        if pending != nil {busy = false; resumeVoice(); return}
                        if !recReply.isEmpty {finalReply = recReply}
                        rounds += recRounds
                        if state.sawPostActionObservation && !state.hasUnfinishedTruncation && !state.hadFailures && !TaskVerifier.isIncompleteOrRefusalReply(finalReply) {
                            if let osFail2 = TaskVerifier.appCheck(
                                openedApp:state.lastOpenedApp,
                                frontmostApp:state.view.app,
                                frontBundleID:target?.bundleIdentifier,
                                background:modeSnapshot == .background,
                                dryRun:modeSnapshot == .dryRun
                            ) {
                                verdict = .incomplete(reason:osFail2)
                            } else if strictVerify {
                                verdict = await TaskVerifier.verifyStepDone(
                                    task:task.request,
                                    summary:finalReply,
                                    observation:state.view,
                                    provider:configSnapshot,
                                    openedApp:state.lastOpenedApp,
                                    frontBundleID:target?.bundleIdentifier,
                                    background:modeSnapshot == .background,
                                    dryRun:modeSnapshot == .dryRun
                                )
                            } else {
                                verdict = .unavailable
                            }
                        }
                    }
                }
                guard token == generation else {return}

                if modeSnapshot.allowsChanges, let blocker = goal?.typingBlocker {
                    verdict = .incomplete(reason:blocker)
                    if !TaskVerifier.isIncompleteOrRefusalReply(finalReply) {finalReply = blocker}
                }
                let launchMs = task.localLaunchMs ?? 0
                let totalMs = Int(((ProcessInfo.processInfo.systemUptime - tRunStart) * 1000).rounded()) + launchMs
                let mutatingTurn = rounds > 0 && modeSnapshot.allowsChanges
                let runID = UUID().uuidString
                let verifyToken = UUID()
                let willAsyncVerify = !strictVerify && shouldVerify && !verdict.isIncomplete
                if willAsyncVerify {
                    lastCompletedVerifyToken = verifyToken
                }
                let telemetry = TaskVerifier.telemetryOutcome(
                    mutating:mutatingTurn,
                    strictVerify:strictVerify,
                    hadFailures:state.hadFailures,
                    truncated:state.hasUnfinishedTruncation,
                    verdict:verdict
                )
                let recordedVerification = (!strictVerify && mutatingTurn && !willAsyncVerify && telemetry.verification == "pending")
                    ? "unverified"
                    : telemetry.verification
                let tierTag = (useGeminiLive ? ExecutionTier.tier2RealtimeLive : .tier3Frontier).rawValue
                // Record BEFORE spawning async verification so updateVerification never races ahead of record.
                LatencyTelemetry.record(TimingRecord(
                    ts:ISO8601DateFormatter().string(from:Date()),
                    engine:engineLabel,
                    mode:modeSnapshot.rawValue,
                    observeMs:observeMs,
                    inferMs:max(0, totalMs - observeMs - state.totalDispatchMs - state.totalSettleMs - launchMs),
                    dispatchMs:state.totalDispatchMs + launchMs,
                    settleMs:state.totalSettleMs,
                    totalMs:totalMs,
                    changed:state.sawPixelChange,
                    rounds:rounds,
                    ok:telemetry.ok,
                    build:LatencyTelemetry.currentBuild,
                    tier:tierTag,
                    verification:recordedVerification,
                    verifyMs:nil,
                    runID:runID, firstDispatchMs:firstDispatchMs
                ))

                // Learn reflex ONLY when independently verified by post-action observation + AI step_done + non-refusal reply!
                if strictVerify {
                    if state.reflexEligible && rounds > 0 && TaskVerifier.shouldLearnReflex(
                        steps:state.compiledSteps,
                        hasUnfinishedTruncation:state.hasUnfinishedTruncation,
                        hadFailures:state.hadFailures,
                        hadTakeover:state.userTookOver,
                        hadApprovalPause:state.hadApprovalPause,
                        sawPostActionObservation:state.sawPostActionObservation,
                        verdict:verdict,
                        finalReply:finalReply
                    ) {
                        ReflexEngine.shared.learn(intent:task.request, app:reflexApp, host:reflexHost, steps:state.compiledSteps, verified:true)
                    }
                } else if willAsyncVerify {
                    // Asynchronous zero-stall verification for EVERY mutating turn:
                    // updates 3-state HUD (`Executed` -> `Verified ✓` / `Needs attention`), updates telemetry, and gates ReflexEngine!
                    let reqCopy = task.request
                    let replyCopy = finalReply
                    let viewCopy = state.view
                    let stepsCopy = state.compiledSteps
                    let canLearnReflex = state.reflexEligible && !state.compiledSteps.isEmpty && !state.userTookOver && !state.hadApprovalPause
                    let openedCopy = state.lastOpenedApp
                    let frontBID = target?.bundleIdentifier
                    let isBg = modeSnapshot == .background
                    let isDry = modeSnapshot == .dryRun
                    let tVerifyStart = ProcessInfo.processInfo.systemUptime
                    Task.detached(priority:.utility) { [weak session = self] in
                        let bgVerdict = await TaskVerifier.verifyStepDone(
                            task:reqCopy,
                            summary:replyCopy,
                            observation:viewCopy,
                            provider:configSnapshot,
                            openedApp:openedCopy,
                            frontBundleID:frontBID,
                            background:isBg,
                            dryRun:isDry
                        )
                        let vMs = Int(((ProcessInfo.processInfo.systemUptime - tVerifyStart) * 1000).rounded())
                        let bgOutcome = TaskVerifier.telemetryOutcome(
                            mutating:true,
                            strictVerify:true,
                            hadFailures:false,
                            truncated:false,
                            verdict:bgVerdict
                        )
                        LatencyTelemetry.updateVerification(runID:runID, ok:bgOutcome.ok, verification:bgOutcome.verification, verifyMs:vMs)
                        if canLearnReflex && TaskVerifier.shouldLearnReflex(
                            steps:stepsCopy,
                            hasUnfinishedTruncation:false,
                            hadFailures:false,
                            hadTakeover:false,
                            hadApprovalPause:false,
                            sawPostActionObservation:true,
                            verdict:bgVerdict,
                            finalReply:replyCopy
                        ) {
                            ReflexEngine.shared.learn(intent:reqCopy, app:reflexApp, host:reflexHost, steps:stepsCopy, verified:true)
                        }
                        if let activeSession = session {
                            await MainActor.run {
                                activeSession.applyAsyncVerificationResult(token:verifyToken, engineLabel:engineLabel, verdict:bgVerdict)
                            }
                        }
                    }
                }
                let tag = elapsedTag()
                if (modeSnapshot.allowsChanges && goal?.typingBlocker != nil) || (mutatingTurn && (verdict.isIncomplete || state.hasUnfinishedTruncation || state.hadFailures || TaskVerifier.isIncompleteOrRefusalReply(finalReply))) {
                    let why = state.hasUnfinishedTruncation ? "steps skipped" : state.hadFailures ? "action failed" : (verdict.isIncomplete ? verdict.reason : "reported incomplete")
                    let reply = TaskVerifier.formatIncompleteReply(reason:why, finalReply:finalReply)
                    endGoal("Needs attention · \(engineLabel)\(tag)", response:reply, remember:false, badge:.needsAttention)
                } else {
                    let reply = finalReply.isEmpty ? (rounds > 0 ? "Done." : "Ready.") : finalReply
                    let badge:VerificationBadge?
                    let label:String
                    if !mutatingTurn {
                        badge = nil
                        label = "\(engineLabel)\(tag)"
                    } else if verdict.isVerified {
                        badge = .verified
                        label = "\(engineLabel) · Verified ✓\(tag)"
                    } else if !state.sawPostActionObservation || (strictVerify && verdict == .unavailable) {
                        badge = .executed
                        label = "\(engineLabel) · Executed (unverified)\(tag)"
                    } else {
                        badge = .executed
                        label = "\(engineLabel) · Executed\(tag)"
                    }
                    endGoal(label, response:reply, remember:true, badge:badge)
                }
            } catch is CancellationError {
                return
            } catch is CodexAppServerUnavailableError {
                guard token == generation else {return}
                if !useGeminiLive && (goal?.actionsCompleted ?? 0) == 0 {
                    status = "Codex · switching to exec mode…"
                    continueGoal()
                } else {
                    endGoal("Codex app-server is unavailable. Try again or upgrade Codex CLI.")
                }
            } catch {
                if token == generation {
                    let safe = SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret])
                    endGoal(safe)
                }
            }
        }
    }

    func continueGoal() {
        guard let task = goal else {return}
        busy = true
        status = task.history.isEmpty ? "Looking at "+name+"…" : "Checking the result in "+name+"…"
        let token = generation
        if handsFree {resumeVoice(interrupt:true)}
        run = Task {
            do {
                var reactionImage:CGImage? = nil
                var reactionPID:pid_t? = nil
                if !task.history.isEmpty && task.lastBatchExecuted.last?.action != "wait" {
                    let tSettle = ProcessInfo.processInfo.systemUptime
                    let wasVisit = task.history.last?.hasPrefix("visit ") == true || task.history.last?.hasPrefix("open ") == true
                    let wasDrag = task.history.last?.hasPrefix("drag ") == true
                    let arrow = task.lastBatchExecuted.last.map { $0.action == "key" && ["up","down","left","right"].contains($0.argument.lowercased()) } ?? false
                    if arrow {
                        // Allow the tile animation to settle before capturing the next decision frame.
                        try await Task.sleep(nanoseconds:220_000_000)
                    } else if visionEnabled, let pid = self.target?.processIdentifier, let prevImg = task.lastBeforeView?.image {
                        reactionPID = pid
                        let rx = await FrameGate.waitForReaction(pid:pid, beforeImage:prevImg, beforeGrid:task.lastBeforeView?.rawGrid, maxWaitMs:wasVisit ? 340 : (wasDrag ? 260 : 160), maxEdge:800)
                        reactionImage = rx.image
                        if rx.change != nil {goal?.sawPixelChange = true}
                    } else {
                        try await Task.sleep(nanoseconds: wasVisit ? 300_000_000 : 70_000_000)
                    }
                    goal?.totalSettleMs += Int(((ProcessInfo.processInfo.systemUptime - tSettle) * 1000).rounded())
                }
                try Task.checkCancellation()
                guard let app = self.target,app.isActive else {throw AgentError.noWindow}
                let pid = app.processIdentifier
                let root = AXUIElementCreateApplication(pid)

                let tObs = ProcessInfo.processInfo.systemUptime
                let annotate = provider.backend != .apple && !Planner.isPureQuestion(task.request)
                let preCaptured:CGImage? = (reactionPID == pid) ? reactionImage : nil
                let obs = try await captureObservation(useCache:task.history.isEmpty, annotate:annotate, allowImage:true, preCapturedImage:preCaptured)
                goal?.totalObserveMs += Int(((ProcessInfo.processInfo.systemUptime - tObs) * 1000).rounded())
                guard generation == token, app.isActive else {throw AgentError.changed}

                if !task.history.isEmpty {
                    goal?.verifiedPostAction = true
                    var hints:[String] = []
                    if let why = TaskVerifier.appCheck(openedApp:task.openedApp, frontmostApp:obs.view.app, frontBundleID:app.bundleIdentifier, background:executionMode == .background, dryRun:executionMode == .dryRun) {
                        hints.append("OS check: \(why)")
                    }
                    if task.hasUnfinishedTruncation || task.recoveryNudges > 0 {
                        hints.append(task.recoveryHint.components(separatedBy:"\n").first ?? "")
                    }
                    let hudActions:Set<String> = ["annotate_box","annotate_circle","annotate_line","annotate_label","point"]
                    let onlyHUD = !task.lastBatchExecuted.isEmpty && task.lastBatchExecuted.allSatisfy { hudActions.contains($0.action) }
                    if onlyHUD {
                        hints.append("HUD overlay note: Blueski drew floating HUD overlays above the target window; they intentionally sit outside the raw window screenshot.")
                    } else {
                        hints.append(TaskVerifier.visualFeedback(before:task.lastBeforeView, after:obs.view))
                    }
                    goal?.recoveryHint = hints.joined(separator:"\n")
                }
                let watch = WindowWatch()
                defer {watch.stop()}
                if pendingCameraImage == nil && decide == nil {watch.start(self,view:obs.view)}
                let currentTask = goal ?? task

                var view = obs.view
                if let camPhoto = pendingCameraImage {
                    pendingCameraImage = nil
                    view.image = camPhoto
                    view.annotated = false
                }
                let found = obs.found
                let window = obs.window
                let id = obs.windowID
                let field:AXUIElement? = trusted ? attr(root,"AXFocusedUIElement") : nil

                let sawPixels = view.image != nil || !view.screenTexts.isEmpty
                let brainLabel = provider.backend.rawValue
                let tInfer = ProcessInfo.processInfo.systemUptime

                enum StepRunOutcome { case continueBatch, replanNextRound, finished }

                var didValidatePreBatch = false
                var needsStaleReplan = false
                var roundFinished = false
                var streamedNote = ""

                @MainActor func validateWindowFreshnessBeforeActing() throws -> Bool {
                    if didValidatePreBatch { return true }
                    try Task.checkCancellation()
                    guard generation == token, app.isActive, id == WindowReader.firstWindow(pid) else { throw AgentError.changed }
                    if let window, !current(window) { throw AgentError.changed }
                    guard !watch.lostFocus else { throw AgentError.changed }
                    let stale = watch.stale
                    watch.stop()
                    didValidatePreBatch = true
                    if stale {
                        guard task.staleReplans < 2 else {
                            endGoal("Window keeps changing. Paused safely before acting.")
                            roundFinished = true
                            return false
                        }
                        goal?.staleReplans += 1
                        goal?.reflexEligible = false
                        windowCache = nil
                        status = "Window changed · checking again…"
                        needsStaleReplan = true
                        return false
                    }
        pauseVoice()
                    goal?.lastBeforeView = view
                    goal?.lastBatchExecuted = []
                    goal?.hasUnfinishedTruncation = false
                    return true
                }

                @MainActor func executeStep(_ move: Decision, stepIndex: Int, remainingSteps: [Decision], batchNote: String) async throws -> StepRunOutcome {
                    guard generation == token, !Task.isCancelled else { return .finished }
                    if !batchNote.isEmpty { goal?.note = batchNote }
                    switch move.action {
                    case "answer", "clarify", "done":
                        if move.action == "answer", executionMode.allowsChanges, let blocker = goal?.typingBlocker,
                           !TaskVerifier.isIncompleteOrRefusalReply(move.argument) {
                            endGoal("Needs attention",response:blocker,remember:false,badge:.needsAttention)
                            return .finished
                        }
                        let info = Planner.visualStatus(view, enabled: visionEnabled, authorized: CGPreflightScreenCaptureAccess())
                        if !sawPixels && !CGPreflightScreenCaptureAccess() && visionEnabled { needsScreen = true }
                        if move.action == "done", stepIndex > 0 {
                            return .replanNextRound
                        }
                        let strictVerify = Self.strictBlockingVerify || provider.backend == .apple
                        if move.action == "done", decide == nil, let g = goal {
                            var verdict: StepDoneVerdict = .unavailable
                            if let osFail = TaskVerifier.appCheck(
                                openedApp: g.openedApp,
                                frontmostApp: view.app,
                                frontBundleID: app.bundleIdentifier,
                                background: executionMode == .background,
                                dryRun: executionMode == .dryRun
                            ) {
                                verdict = .incomplete(reason: osFail)
                            } else if let blocker = g.typingBlocker, executionMode.allowsChanges {
                                verdict = .incomplete(reason:blocker)
                            } else if strictVerify {
                                verdict = await TaskVerifier.verifyStepDone(
                                    task: g.request,
                                    summary: move.argument,
                                    observation: view,
                                    provider: provider,
                                    openedApp: g.openedApp,
                                    frontBundleID: app.bundleIdentifier,
                                    background: executionMode == .background,
                                    dryRun: executionMode == .dryRun
                                )
                            }
                            guard generation == token else { return .finished }
                            goal?.lastVerdict = verdict
                            if strictVerify || verdict.isIncomplete {
                                switch TaskVerifier.resolvePlannerDone(verdict: verdict, recoveryNudges: g.recoveryNudges, maxNudges: 2) {
                                case .complete:
                                    break
                                case .retry(let nudge):
                                    goal?.recoveryNudges += 1
                                    goal?.recoveryHint = nudge
                                    return .replanNextRound
                                case .failIncomplete(let reason):
                                    let detail = move.argument.isEmpty
                                        ? "I couldn't verify completion (\(reason))."
                                        : "Unverified (\(reason)) · \(move.argument)"
                                    endGoal("Incomplete · \(reason)" + elapsedTag(), response: detail, remember: false)
                                    return .finished
                                }
                            }
                        }
                        let plannerRunID = UUID().uuidString
                        let plannerVerifyToken = UUID()
                        let plannerMutating = move.action == "done" && executionMode.allowsChanges && !(goal?.history.isEmpty ?? true)
                        let plannerWillAsync = !strictVerify && plannerMutating && decide == nil && goal?.verifiedPostAction == true && !(goal?.hadFailures ?? false) && !(goal?.hasUnfinishedTruncation ?? false) && !TaskVerifier.isIncompleteOrRefusalReply(move.argument)
                        if plannerWillAsync {
                            lastCompletedVerifyToken = plannerVerifyToken
                        }
                        let plannerTelemetry = TaskVerifier.telemetryOutcome(
                            mutating: plannerMutating,
                            strictVerify: strictVerify,
                            hadFailures: goal?.hadFailures ?? false,
                            truncated: goal?.hasUnfinishedTruncation ?? false,
                            verdict: goal?.lastVerdict ?? .unavailable
                        )
                        let plannerRecordedVerif = (!strictVerify && plannerMutating && !plannerWillAsync && plannerTelemetry.verification == "pending")
                            ? "unverified"
                            : plannerTelemetry.verification
                        if decide == nil, actionStartTime > 0 {
                            let totalMs = Int(((ProcessInfo.processInfo.systemUptime - actionStartTime) * 1000).rounded())
                            let obsMs = goal?.totalObserveMs ?? 0
                            let dispMs = goal?.totalDispatchMs ?? 0
                            let setlMs = goal?.totalSettleMs ?? 0
                            let infMs = goal?.totalInferMs ?? max(0, totalMs - obsMs - dispMs - setlMs)
                            LatencyTelemetry.record(TimingRecord(
                                ts: ISO8601DateFormatter().string(from: Date()),
                                engine: provider.backend.rawValue,
                                mode: executionMode.rawValue,
                                observeMs: obsMs,
                                inferMs: infMs,
                                dispatchMs: dispMs,
                                settleMs: setlMs,
                                totalMs: totalMs,
                                changed: goal?.sawPixelChange == true,
                                rounds: goal?.history.count ?? 0,
                                ok: plannerTelemetry.ok,
                                build: LatencyTelemetry.currentBuild,
                                tier: (provider.backend == .apple ? ExecutionTier.tier1FastLocal : .tier3Frontier).rawValue,
                                verification: plannerRecordedVerif,
                                verifyMs: nil,
                                runID: plannerRunID, firstDispatchMs:firstDispatchMs
                            ))
                        }
                        if move.action == "done", !privateSession, let g = goal {
                            if strictVerify {
                                if g.reflexEligible && TaskVerifier.shouldLearnReflex(
                                    steps: g.verifiedReflexSteps,
                                    hasUnfinishedTruncation: g.hasUnfinishedTruncation,
                                    hadFailures: g.hadFailures,
                                    hadTakeover: false,
                                    hadApprovalPause: g.hadApprovalPause,
                                    sawPostActionObservation: g.verifiedPostAction,
                                    verdict: g.lastVerdict,
                                    finalReply: move.argument
                                ) {
                                    ReflexEngine.shared.learn(intent: g.request, app: g.reflexApp, host: g.reflexHost, steps: g.verifiedReflexSteps, verified: true)
                                }
                            } else if plannerWillAsync {
                                let reqCopy = g.request
                                let replyCopy = move.argument
                                let viewCopy = view
                                let stepsCopy = g.verifiedReflexSteps
                                let canLearnReflex = g.reflexEligible && !g.verifiedReflexSteps.isEmpty && !g.hadApprovalPause
                                let openedCopy = g.openedApp
                                let frontBID = app.bundleIdentifier
                                let isBg = executionMode == .background
                                let isDry = executionMode == .dryRun
                                let provCopy = provider
                                let appCopy = g.reflexApp
                                let hostCopy = g.reflexHost
                                let engineName = provider.backend.rawValue
                                let tVerifyStart = ProcessInfo.processInfo.systemUptime
                                Task.detached(priority: .utility) { [weak session = self] in
                                    let bgVerdict = await TaskVerifier.verifyStepDone(
                                        task: reqCopy,
                                        summary: replyCopy,
                                        observation: viewCopy,
                                        provider: provCopy,
                                        openedApp: openedCopy,
                                        frontBundleID: frontBID,
                                        background: isBg,
                                        dryRun: isDry
                                    )
                                    let vMs = Int(((ProcessInfo.processInfo.systemUptime - tVerifyStart) * 1000).rounded())
                                    let bgOutcome = TaskVerifier.telemetryOutcome(mutating: true, strictVerify: true, hadFailures: false, truncated: false, verdict: bgVerdict)
                                    LatencyTelemetry.updateVerification(runID: plannerRunID, ok: bgOutcome.ok, verification: bgOutcome.verification, verifyMs: vMs)
                                    if canLearnReflex && TaskVerifier.shouldLearnReflex(
                                        steps: stepsCopy,
                                        hasUnfinishedTruncation: false,
                                        hadFailures: false,
                                        hadTakeover: false,
                                        hadApprovalPause: false,
                                        sawPostActionObservation: true,
                                        verdict: bgVerdict,
                                        finalReply: replyCopy
                                    ) {
                                        ReflexEngine.shared.learn(intent: reqCopy, app: appCopy, host: hostCopy, steps: stepsCopy, verified: true)
                                    }
                                    if let activeSession = session {
                                        await MainActor.run {
                                            activeSession.applyAsyncVerificationResult(token: plannerVerifyToken, engineLabel: engineName, verdict: bgVerdict)
                                        }
                                    }
                                }
                            }
                        }
                        if move.action == "done", (goal?.history.count ?? 0) == 1, goal?.history.first?.lowercased() == "open " + name.lowercased() {
                            endGoal("Verified the active app.", response: name + " is open.", remember: true, badge: .verified)
                            return .finished
                        }
                        let doneBadge: VerificationBadge? = !plannerMutating ? nil : (goal?.lastVerdict.isVerified == true ? .verified : .executed)
                        let prefix = move.action == "done" ? (doneBadge == .verified ? "Verified ✓ · " : "Executed · ") : ""
                        endGoal(prefix + info + elapsedTag(), response: move.argument, remember: true, badge: doneBadge)
                        return .finished
                    case "search":
                        guard executionMode.allowsChanges else {
                            endGoal("Preview only", response: "Search for “" + move.argument + "”. No browser opened.")
                            return .finished
                        }
                        guard move.argument.count <= 250 else { throw AgentError.invalid }
                        var parts = URLComponents(string: "https://duckduckgo.com/")
                        parts?.queryItems = [URLQueryItem(name: "q", value: move.argument)]
                        guard let url = parts?.url else { throw AgentError.invalid }
                        let amUnleashed = self.unleashed
                        if autoRun || amUnleashed {
                            guard NSWorkspace.shared.open(url) else { throw AgentError.invalid }
                            endGoal("Opened search for “" + move.argument + "”." + elapsedTag(), remember: true)
                            return .finished
                        }
                        goal = nil; busy = false
                        _ = prepare("Search DuckDuckGo in your browser for “" + move.argument + "”?") {
                            guard NSWorkspace.shared.open(url) else { throw AgentError.invalid }
                            return "Opened the search in your browser."
                        }
                        resumeVoice()
                        return .finished
                    default: break
                    }

                    // Support optional Pointer Lane (`point_target`) resolution before turning into a click_xy command!
                    let resolvedMove: Decision
                    if move.action == "point_target" {
                        guard PointerLaneClient.isConfigured, let img = view.image else { throw AgentError.badTarget }
                        status = "Pointer lane · locating “\(move.argument.prefix(28))”…"
                        let resolvedPt = try await PointerLaneClient.locate(instruction: move.argument, image: img)
                        resolvedMove = Decision(action: "click_xy", argument: resolvedPt.formatted)
                    } else {
                        resolvedMove = move
                    }

                    let command = try Planner.command(resolvedMove, view: view)
                    switch command {
                    case .open(let requested):
                        guard let url = appURL(requested) else { throw AgentError.invalid }
                        if app.bundleURL?.standardizedFileURL == url.standardizedFileURL {
                            endGoal(name + " is already in front. What should I do here?", remember: true)
                            return .finished
                        }
                        let bundleID = Bundle(url: url)?.bundleIdentifier
                        guard Planner.isAllowedAppLaunch(requested: requested, bundleID: bundleID, userRequest: task.request, unleashed: unleashed) else {
                            throw AgentError.invalid
                        }
                    case .visit, .wait:
                        break
                    default:
                        if !trusted { throw InputFailure.permission }
                    }

                    try goal?.record(resolvedMove, in: view)
                    if case .point = command {
                        guard let window, let item = Int(resolvedMove.argument) else { throw AgentError.badTarget }
                        if autoRun { expanded = false; toastVisible = true }
                        controls = [found[item - 1]]; scannedWindow = window; marks.draw(controls)
                        let c = found[item - 1]
                        companion.fly(to: CGPoint(x: c.frame.midX, y: c.frame.midY), mood: .hovering, label: c.label, autoHideAfter: 3.0)
                        endGoal("Highlighted " + c.label + ". Say “click it” to select it.", remember: true)
                        return .finished
                    }
                    if case .press = command {
                        guard let window else { throw AgentError.noWindow }
                        controls = found; scannedWindow = window
                    }
                    if stepIndex == 0 {
                        if case .type = command, let field {
                            guard let now: AXUIElement = attr(root, "AXFocusedUIElement"), CFEqual(field, now) else { throw AgentError.changed }
                        }
                        if case .key = command, let field {
                            guard let now: AXUIElement = attr(root, "AXFocusedUIElement"), CFEqual(field, now) else { throw AgentError.changed }
                        }
                    }

                    let stepNum = goal?.history.count ?? (task.history.count + stepIndex + 1)
                    let narration = batchNote.isEmpty ? resolvedMove.action : batchNote
                    status = "Step \(stepNum) · \(narration)"
                    let allowWebTyping = InputTarget.prefersWebAreaTyping(bundleID: app.bundleIdentifier, name: name)
                        || stepIndex > 0
                        || (task.history.last?.hasPrefix("click") == true)
                    goal?.verifiedPostAction = false
                    goal?.lastVerdict = .unavailable
                    let tDispatch = ProcessInfo.processInfo.systemUptime
                    let ok = await perform(command, autoExecute:autoRun || unleashed, allowWebAreaTyping:allowWebTyping, observed:view)
                    goal?.totalDispatchMs += Int(((ProcessInfo.processInfo.systemUptime - tDispatch) * 1000).rounded())
                    guard token == generation else { return .finished }
                    if pending != nil {
                        goal?.hadApprovalPause = true
                        goal?.reflexEligible = false
                        busy = false; resumeVoice()
                        return .finished
                    }
                    guard ok else {
                        goal?.hadFailures = true
                        goal?.reflexEligible = false
                        endGoal(status)
                        return .finished
                    }
                    goal?.lastBatchExecuted.append(resolvedMove)

                    if goal?.reflexEligible == true {
                        switch command {
                        case .open(let a): goal?.verifiedReflexSteps.append(ReflexStep(kind: "open", value: a))
                        case .visit(let v): goal?.verifiedReflexSteps.append(ReflexStep(kind: "visit", value: v.url.absoluteString))
                        case .press(let idStr):
                            if let idx = Int(idStr), idx > 0, idx <= found.count {
                                goal?.verifiedReflexSteps.append(ReflexStep(kind: "clickLabel", value: found[idx - 1].label))
                            } else { goal?.reflexEligible = false }
                        case .clickXY(let pt): goal?.verifiedReflexSteps.append(ReflexStep(kind: "clickXY", value: pt.formatted))
                        case .doubleClickXY(let pt): goal?.verifiedReflexSteps.append(ReflexStep(kind: "doubleClickXY", value: pt.formatted))
                        case .rightClickXY(let pt): goal?.verifiedReflexSteps.append(ReflexStep(kind: "rightClickXY", value: pt.formatted))
                        case .key(let k): goal?.verifiedReflexSteps.append(ReflexStep(kind: "key", value: k.name))
                        case .scroll(let d): goal?.verifiedReflexSteps.append(ReflexStep(kind: "scroll", value: d < 0 ? "up" : "down"))
                        default: goal?.reflexEligible = false
                        }
                        if (goal?.verifiedReflexSteps.count ?? 0) > 4 { goal?.reflexEligible = false }
                    }

                    if resolvedMove.action == "key", ["up", "down", "left", "right"].contains(resolvedMove.argument.lowercased()) {
                        goal?.reflexEligible = false
                        return .replanNextRound
                    }
                    if case .open(let appName) = command {
                        goal?.openedApp = appName
                        if !remainingSteps.isEmpty {
                            goal?.hasUnfinishedTruncation = true
                            let rem = remainingSteps.map { "\($0.action) \($0.argument)" }.joined(separator: "; ")
                            goal?.recoveryHint = "Stopped batch after opening app; continue remaining steps: \(rem)"
                        }
                        return .replanNextRound
                    }
                    if case .wait = command {return .replanNextRound}
                    if case .type = command, !unleashed, view.readingPrompt {
                        goal?.reflexEligible = false
                        return .replanNextRound
                    }
                    if case .visit = command {
                        if !remainingSteps.isEmpty {
                            goal?.hasUnfinishedTruncation = true
                            let rem = remainingSteps.map { "\($0.action) \($0.argument)" }.joined(separator: "; ")
                            goal?.recoveryHint = "Stopped batch after navigating; continue remaining steps: \(rem)"
                        }
                        return .replanNextRound
                    }
                    if case .dragXY = command {
                        goal?.reflexEligible = false
                        if !remainingSteps.isEmpty {
                            goal?.hasUnfinishedTruncation = true
                            let rem = remainingSteps.map { "\($0.action) \($0.argument)" }.joined(separator: "; ")
                            goal?.recoveryHint = "Stopped batch after drag to inspect canvas changes; continue remaining steps: \(rem)"
                        }
                        return .replanNextRound
                    }
                    return .continueBatch
                }

                // True streaming execution path: act on each validated step the millisecond it finishes streaming from the LLM!
                var shouldUseStreaming = false
                if decide == nil && (StreamPlanner.supportsStreaming(provider.backend) || provider.backend == .antigravity || provider.backend == .claudeCode) {
                    let routedTier = ModelRouter.route(
                        request: currentTask.request,
                        isDirectLocal: false,
                        hasVerifiedReflex: false,
                        isBrowser: BrowserContext.isBrowser(bundleID: app.bundleIdentifier, name: name),
                        hasControls: !found.isEmpty,
                        localBrainAvailable: LocalBrain.available,
                        provider: provider
                    )
                    shouldUseStreaming = !(currentTask.history.isEmpty && routedTier == .tier1FastLocal)
                }

                if shouldUseStreaming {
                    status = sawPixels
                        ? "\(brainLabel) · streaming actions…"
                        : "\(brainLabel) · streaming plan…"
                    let (sysPrompt, ctxPrompt, allowed) = Planner.buildPrompt(currentTask, view: view, provider: provider, bundleID: app.bundleIdentifier, privateSession: privateSession)
                    var recordedFirstInfer = false
                    let streamStepHandler:@MainActor (Decision, Int) async throws -> Bool = { [self] move, idx in
                        if !recordedFirstInfer {
                            recordedFirstInfer = true
                            self.goal?.totalInferMs += Int(((ProcessInfo.processInfo.systemUptime - tInfer) * 1000).rounded())
                        }
                        guard try validateWindowFreshnessBeforeActing() else { return false }
                        let outcome = try await executeStep(move, stepIndex: idx, remainingSteps: [], batchNote: streamedNote)
                        switch outcome {
                        case .continueBatch:
                            try await Task.sleep(nanoseconds: 20_000_000)
                            return true
                        case .replanNextRound:
                            return false
                        case .finished:
                            roundFinished = true
                            return false
                        }
                    }
                    let streamResult:(note:String, emitted:Int)
                    if provider.backend == .antigravity {
                        streamResult = try await StreamPlanner.streamAntigravity(
                            model: provider.effectiveModel,
                            system: sysPrompt,
                            context: ctxPrompt,
                            actions: allowed,
                            image: view.image,
                            onStep: streamStepHandler
                        )
                    } else if provider.backend == .claudeCode {
                        streamResult = try await StreamPlanner.streamClaude(
                            model: provider.effectiveModel,
                            system: sysPrompt,
                            context: ctxPrompt,
                            actions: allowed,
                            image: view.image,
                            onStep: streamStepHandler
                        )
                    } else {
                        streamResult = try await StreamPlanner.streamPlan(
                            config: provider,
                            system: sysPrompt,
                            context: ctxPrompt,
                            actions: allowed,
                            image: view.image,
                            onStep: streamStepHandler
                        )
                    }
                    streamedNote = streamResult.note
                    if !streamedNote.isEmpty { goal?.note = streamedNote }
                    if !recordedFirstInfer {
                        goal?.totalInferMs += Int(((ProcessInfo.processInfo.systemUptime - tInfer) * 1000).rounded())
                    }
                    if roundFinished { return }
                    if needsStaleReplan { continueGoal(); return }
                    if streamResult.emitted == 0 { throw AgentError.invalid }
                    continueGoal()
                    return
                }

                // Standard batch path (Apple on-device, subscription CLIs, or test hook)
                let batch: PlanBatch
                if let decide {
                    status = "\(brainLabel) · thinking…"
                    let single = try await decide(currentTask, view)
                    batch = PlanBatch(steps: [single], note: "")
                } else {
                    let routedTier = ModelRouter.route(
                        request: currentTask.request,
                        isDirectLocal: false,
                        hasVerifiedReflex: false,
                        isBrowser: BrowserContext.isBrowser(bundleID: app.bundleIdentifier, name: name),
                        hasControls: !found.isEmpty,
                        localBrainAvailable: LocalBrain.available,
                        provider: provider
                    )
                    var fastBatch: PlanBatch? = nil
                    if currentTask.history.isEmpty && routedTier == .tier1FastLocal {
                        status = "Fast local AI · thinking…"
                        var localView = view
                        localView.image = nil
                        if let candidate = try? await Planner.decideBatch(currentTask, view: localView, provider: ModelConfig(backend: .apple), bundleID: app.bundleIdentifier, privateSession: privateSession),
                           let first = candidate.steps.first,
                           ["open", "click", "key", "scroll", "point"].contains(first.action),
                           (try? Planner.command(first, view: localView)) != nil {
                            fastBatch = candidate
                        }
                    }
                    if let fastBatch {
                        batch = fastBatch
                    } else {
                        status = sawPixels
                            ? (view.annotated ? "\(brainLabel) · planning with Set-of-Mark vision…" : "\(brainLabel) · planning with fast spatial OCR…")
                            : "\(brainLabel) · thinking with app controls…"
                        batch = try await Planner.decideBatch(currentTask, view: view, provider: provider, bundleID: app.bundleIdentifier, privateSession: privateSession)
                    }
                }
                goal?.totalInferMs += Int(((ProcessInfo.processInfo.systemUptime - tInfer) * 1000).rounded())
                guard try validateWindowFreshnessBeforeActing() else {
                    if needsStaleReplan { continueGoal() }
                    return
                }
                if !batch.note.isEmpty { goal?.note = batch.note }

                for (stepIndex, move) in batch.steps.enumerated() {
                    let rem = Array(batch.steps.dropFirst(stepIndex + 1))
                    let outcome = try await executeStep(move, stepIndex: stepIndex, remainingSteps: rem, batchNote: batch.note)
                    switch outcome {
                    case .continueBatch:
                        if stepIndex + 1 < batch.steps.count {
                            try await Task.sleep(nanoseconds: 25_000_000)
                        }
                    case .replanNextRound:
                        continueGoal()
                        return
                    case .finished:
                        return
                    }
                }
                continueGoal()
            } catch {
                if token == generation {endGoal(SecretRedactor.redact(error.localizedDescription, extraSecrets:[provider.secret]))}
            }
        }
    }
}
