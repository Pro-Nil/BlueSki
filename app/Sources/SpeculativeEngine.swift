import Foundation
import AppKit

/// Execution latency tier chosen by `ModelRouter` before any inference starts (< 100 µs).
enum ExecutionTier: String, Equatable, Sendable {
    case tier0Local = "tier0-local"           // Direct command / verified ReflexEngine (<50 ms)
    case tier1FastLocal = "tier1-apple"       // On-device Apple Intelligence for simple native UI (~350-600 ms)
    case tier2RealtimeLive = "tier2-live"     // Native PCM16 audio + 1 fps vision WebSocket (~500-1200 ms)
    case tier3Frontier = "tier3-frontier"     // Warm Codex app-server / frontier vision model (~1.4-2.8 s)
}

/// Intelligent model router: sends trivial/local commands to Tier 0, straightforward single-app native UI
/// requests to fast on-device Apple Intelligence, realtime voice+vision to Gemini/OpenRouter Live,
/// and complex multi-step or web workflows to frontier brains.
enum ModelRouter {
    static func isSimpleSingleStep(request:String, isBrowser:Bool, hasControls:Bool) -> Bool {
        let low = request.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard !low.isEmpty, !isBrowser, hasControls else {return false}
        if Planner.isPureQuestion(low) || Planner.isLocateQuery(low) || Command.isGenerativeWrite(low) {return false}
        let multiMarkers = [" and ", " then ", ", ", " after ", " before ", " every ", " all ", " summarize ", " email ", " pdf ", " diary ", " camera ", " screenshot ", " folder "]
        if multiMarkers.contains(where:low.contains) {return false}
        let words = low.split(whereSeparator:{$0.isWhitespace})
        return words.count >= 2 && words.count <= 7
    }

    static func route(
        request:String,
        isDirectLocal:Bool,
        hasVerifiedReflex:Bool,
        isBrowser:Bool,
        hasControls:Bool,
        localBrainAvailable:Bool,
        provider:ModelConfig
    ) -> ExecutionTier {
        if isDirectLocal || hasVerifiedReflex {
            return .tier0Local
        }
        if provider.usesLiveMultimodal {
            return .tier2RealtimeLive
        }
        if localBrainAvailable && provider.backend != .apple && isSimpleSingleStep(request:request, isBrowser:isBrowser, hasControls:hasControls) {
            return .tier1FastLocal
        }
        return .tier3Frontier
    }
}

/// Read-only speculative preparation snapshot built while the user is still speaking.
/// Strictly NEVER executes any mouse, keyboard, or file side effect prior to final commit!
struct SpeculativeSnapshot: Equatable, Sendable {
    let partial:String
    let predictedTier:ExecutionTier
    let preparedAt:TimeInterval
}

/// Speculative speech-time pre-warmer:
/// While partial speech transcripts stream in, speculatively warms the target window's AX tree + ScreenCaptureKit
/// frame + fast Vision OCR + provider connection in the background so observation latency drops to ~0 ms the instant
/// the user finishes speaking. Cancels in <1 ms on revision or interruption.
struct SpeculativeDraft: @unchecked Sendable {
    let normalizedCommand:String
    let rawCommand:String
    let promptCacheKey:String
    let userPrompt:String
    let rawText:String
    let items:[FastStreamItem]
    let frame:CapturedFrame?
    let outgoingImage:CGImage?
    let blockedNormRects:[CGRect]
    let controls:[Control]
    let targetAppName:String
    let browserHost:String
    let appPID:pid_t?
    let createdAt:TimeInterval
    let completed:Bool
}

@MainActor final class SpeculativeEngine {
    static let shared = SpeculativeEngine()

    private var prepTask:Task<Void,Never>?
    private var draftTask:Task<Void,Never>?
    private var draftCommandNormalized = ""
    private var draftStartedNetworkRequest = false
    private(set) var completedDraft:SpeculativeDraft?
    private var lastPartial = ""
    private var lastWarmAt:TimeInterval = 0
    private(set) var snapshot:SpeculativeSnapshot?
    private(set) var cancelCount = 0

    func cancel() {
        if prepTask != nil || snapshot != nil || draftTask != nil || completedDraft != nil {
            cancelCount += 1
        }
        prepTask?.cancel()
        prepTask = nil
        draftTask?.cancel()
        draftTask = nil
        draftCommandNormalized = ""
        draftStartedNetworkRequest = false
        completedDraft = nil
        lastPartial = ""
        snapshot = nil
    }

    static func normalizeCommand(_ raw:String) -> String {
        let punct = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        return raw.lowercased()
            .split(whereSeparator:{ $0.isWhitespace })
            .map { $0.trimmingCharacters(in:punct) }
            .filter { !$0.isEmpty }
            .joined(separator:" ")
    }

    func seedDraftForTesting(_ draft:SpeculativeDraft) {
        completedDraft = draft
    }

    func consumeMatchingDraft(for request:String, appPID:pid_t? = nil, maxAge:TimeInterval = 8.0) -> SpeculativeDraft? {
        let key = Self.normalizeCommand(request)
        guard !key.isEmpty, let draft = completedDraft, draft.completed else { return nil }
        guard draft.normalizedCommand == key,
              ProcessInfo.processInfo.systemUptime - draft.createdAt <= maxAge else { return nil }
        if let dp = draft.appPID, let pid = appPID, dp != pid { return nil }
        completedDraft = nil
        return draft
    }

    func awaitOrConsumeDraft(for request:String, appPID:pid_t? = nil, maxAge:TimeInterval = 8.0) async -> SpeculativeDraft? {
        if let ready = consumeMatchingDraft(for:request, appPID:appPID, maxAge:maxAge) {
            return ready
        }
        let key = Self.normalizeCommand(request)
        guard !key.isEmpty,
              draftCommandNormalized == key,
              draftStartedNetworkRequest,
              let inFlight = draftTask else {
            return nil
        }
        await inFlight.value
        return consumeMatchingDraft(for:request, appPID:appPID, maxAge:maxAge)
    }

    /// Trigger read-only speculative preparation from a partial transcript (debounced, zero side effects).
    func onPartialSpeech(_ partial:String, session:Session) {
        let trimmed = partial.trimmingCharacters(in:.whitespacesAndNewlines)
        guard trimmed.count >= 4, trimmed != lastPartial else {return}
        guard !session.busy, session.pending == nil, session.channel == nil else {return}
        if VoiceTurn.independentGesture(trimmed) || LiveIntent.source(trimmed,previewOpen:session.camera.isOpen,activeApp:session.name) != nil {
            cancel()
            return
        }
        lastPartial = trimmed

        // Cancel outdated prep immediately when the user revises their sentence ("Actually, ...").
        if VoiceTurn.revision(trimmed) != nil {
            prepTask?.cancel()
            draftTask?.cancel()
            draftTask = nil
            draftCommandNormalized = ""
            draftStartedNetworkRequest = false
            completedDraft = nil
            snapshot = nil
        }

        let now = ProcessInfo.processInfo.systemUptime
        let shouldPrewarmWindow = (now - lastWarmAt) >= 0.45
        prepTask?.cancel()
        prepTask = Task { @MainActor [weak self, weak session] in
            try? await Task.sleep(nanoseconds:110_000_000)
            guard let self, let session, !Task.isCancelled, !session.busy else {return}

            if shouldPrewarmWindow {
                self.lastWarmAt = ProcessInfo.processInfo.systemUptime
                session.prewarmWindow()
            }
            if session.provider.backend == .codexCLI && shouldPrewarmWindow {
                CodexAppServer.shared.prewarm(model:session.provider.effectiveModel, preferences:session.provider.customPreferences)
            } else if session.provider.backend == .apple && shouldPrewarmWindow && LocalBrain.available {
                LocalBrain.prewarm()
            }

            let isBrowser = BrowserContext.isBrowser(bundleID:session.target?.bundleIdentifier, name:session.name)
            let cachedControls = session.windowCache?.controls.isEmpty == false
            let plan = Command.plan(trimmed, currentHost:session.activeHost.isEmpty ? nil : session.activeHost)
            let isDirect = !plan.isEmpty && !plan.contains { if case .unknown = $0 {return true}; if case .ask = $0 {return true}; return false }
            let hasReflex = !session.privateSession && ReflexEngine.shared.match(intent:trimmed, app:session.name, host:session.activeHost, recordHit:false) != nil
            let tier = ModelRouter.route(
                request:trimmed,
                isDirectLocal:isDirect,
                hasVerifiedReflex:hasReflex,
                isBrowser:isBrowser,
                hasControls:cachedControls,
                localBrainAvailable:LocalBrain.available,
                provider:session.provider
            )
            self.snapshot = SpeculativeSnapshot(partial:trimmed, predictedTier:tier, preparedAt:ProcessInfo.processInfo.systemUptime)

            let wordCount = trimmed.split(whereSeparator:{ $0.isWhitespace }).count
            if session.autoRun,
               session.executionMode == .drive,
               session.trusted,
               Session.continuousFastLoop,
               ContinuousLoopConfig.supportsLineLoop(session.provider),
               !isDirect,
               !hasReflex,
               !VoiceTurn.isGenerativeWrite(trimmed),
               !VoiceTurn.isPauseCommand(trimmed),
               !VoiceTurn.isStopCommand(trimmed),
               !VoiceTurn.isResumeCommand(trimmed),
               !VoiceTurn.isIncomplete(trimmed),
               wordCount >= 3 {
                self.scheduleBufferedTurn1Draft(trimmed:trimmed, session:session)
            }
        }
    }

    private func scheduleBufferedTurn1Draft(trimmed:String, session:Session) {
        let normalized = Self.normalizeCommand(trimmed)
        guard !normalized.isEmpty else { return }
        if normalized == draftCommandNormalized, draftTask != nil { return }
        if let done = completedDraft, done.normalizedCommand == normalized { return }

        draftTask?.cancel()
        draftCommandNormalized = normalized
        draftStartedNetworkRequest = false
        completedDraft = nil

        draftTask = Task { @MainActor [weak self, weak session] in
            // Wait slightly past 110 ms + 130 ms = 240 ms pause before sending a speculative network draft.
            try? await Task.sleep(nanoseconds:130_000_000)
            guard let self, let session, !Task.isCancelled, !session.busy, session.pending == nil else { return }
            guard session.autoRun, session.executionMode == .drive, session.trusted else { return }
            guard ContinuousLoopConfig.supportsLineLoop(session.provider) else { return }

            let app = session.target ?? NSWorkspace.shared.frontmostApplication
            guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier, app.isActive else { return }
            let pid = app.processIdentifier
            let unleashed = session.unleashed
            guard unleashed || !WindowReader.excluded(app.bundleIdentifier) else { return }

            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.2)
            let window:AXUIElement? = attr(root, "AXFocusedWindow")
            let focused:AXUIElement? = attr(root, "AXFocusedUIElement")
            let focusRole = focused.flatMap { attr($0, "AXRole") as String? } ?? ""
            let secure = !unleashed && (focusRole == "AXSecureTextField" || focused.flatMap { attr($0, "AXSubrole") as String? } == "AXSecureTextField")
            guard !secure else { return }

            let winID = WindowReader.firstWindow(pid)
            let canSee = session.visionEnabled && winID != nil && CGPreflightScreenCaptureAccess() && (unleashed || !VisualIntent.copyPrompt(trimmed) || session.canShareWindow(app))

            let scanTask = Task.detached(priority:.userInitiated) { window.map(scan) ?? [] }
            let pageTask = Task.detached(priority:.userInitiated) { BrowserContext.inspect(app:app, window:window) }
            defer { scanTask.cancel(); pageTask.cancel() }

            var capturedFrame:CapturedFrame? = nil
            var rawImg:CGImage? = nil
            if canSee, let wid = winID {
                capturedFrame = LiveScreenFeed.shared.latestFrame(for:pid, windowID:wid, allowSame:true)
                rawImg = capturedFrame?.image
                if rawImg == nil {
                    rawImg = try? await WindowReader.capture(pid, maxEdge:800)
                }
            }
            guard !Task.isCancelled else { return }
            let foundControls = await scanTask.value
            let pageInfo = await pageTask.value
            guard !Task.isCancelled else { return }

            var blockedRects:[CGRect] = []
            if !unleashed, let rawImg {
                let ocr = await Task.detached(priority:.userInitiated) {
                    WindowReader.recognizeWithCoords(rawImg, detailed:false)
                }.value
                blockedRects = ocr.filter { $0.redactedSecret || $0.flaggedInjection }.map(\.normBox)
            }
            guard !Task.isCancelled else { return }

            let outgoingImage:CGImage? = rawImg.map { img in
                let marks = foundControls.prefix(45).enumerated().map { idx, c in
                    MarkBox(index:idx + 1, minX:c.normBox.minX, minY:c.normBox.minY, width:c.normBox.width, height:c.normBox.height)
                }
                return WindowReader.annotate(img, marks:marks, showGrid:true, blockedNormRects:blockedRects)
            }

            let appName = app.localizedName ?? session.name
            let host = pageInfo.url?.host ?? session.activeHost
            let numbered = foundControls.prefix(45).enumerated().map { idx, c in
                "[\(idx + 1)] \(c.label) @(\(c.normX),\(c.normY))"
            }.joined(separator:"; ")
            var userPrompt = "User request: \(trimmed)\nApp: \(appName)"
            if !host.isEmpty { userPrompt += " · Site: \(host)" }
            if !numbered.isEmpty { userPrompt += "\nNumbered controls (use ID in `click <ID>` or coordinates 0..1000): \(numbered)" }
            if outgoingImage == nil { userPrompt += "\n(No screenshot attached for this screen; use AX controls or focus.)" }

            let systemPrompt = unleashed
                ? FastActionDSL.systemPrompt + "\nUNLEASHED MODE: User explicitly granted full unrestricted access. Execute all actions immediately; NEVER pause with `confirm` or refuse shortcuts/tabs/incognito/apps."
                : FastActionDSL.systemPrompt
            let cacheKey = "blueski-fast-\(UUID().uuidString.prefix(8))"
            let configSnapshot = session.provider

            self.draftStartedNetworkRequest = true
            var buffered:[FastStreamItem] = []
            do {
                let res = try await StreamPlanner.streamFastLoop(
                    config:configSnapshot,
                    system:systemPrompt,
                    messages:[ModelConfig.LoopMessage(role:"user", text:userPrompt, image:outgoingImage)],
                    promptCacheKey:cacheKey,
                    allowedActions:FastActionDSL.allLoopActions
                ) { item in
                    guard !Task.isCancelled else { return false }
                    // Buffer ONLY; zero execution or side effects until the final transcript matches!
                    buffered.append(item)
                    if case .done = item { return false }
                    if case .confirm = item { return false }
                    return buffered.count < 6
                }
                guard !Task.isCancelled, !buffered.isEmpty else { return }
                self.completedDraft = SpeculativeDraft(
                    normalizedCommand:normalized,
                    rawCommand:trimmed,
                    promptCacheKey:cacheKey,
                    userPrompt:userPrompt,
                    rawText:res.rawText,
                    items:buffered,
                    frame:capturedFrame,
                    outgoingImage:outgoingImage,
                    blockedNormRects:blockedRects,
                    controls:foundControls,
                    targetAppName:appName,
                    browserHost:host,
                    appPID:pid,
                    createdAt:ProcessInfo.processInfo.systemUptime,
                    completed:true
                )
            } catch {
                // Speculative misses/cancellations stay completely silent.
            }
        }
    }
}
