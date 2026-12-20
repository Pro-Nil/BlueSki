import AppKit
import CoreGraphics
import Foundation

/// Configuration & provider routing for BlueSki's Skydive / Mainplane continuous fast loop.
enum ContinuousLoopConfig {
    static let defaultKey = "continuousFastLoop"
    static let speechChunksKey = "continuousSpeechChunks"
    static let maxTicksPerGoal = 24
    static let defaultQuietPeriodMs: Int64 = 55
    static let liveFrameMaxEdge: CGFloat = 1024
    static let liveFrameFPS: Int = 10

    /// Bound conversation history and strip stale images so HTTP/SSE loops never re-upload old frames.
    static func compactImageHistory(
        _ history: [ModelConfig.LoopMessage],
        maxMessages: Int = 12,
        keepImages: Int = 2
    ) -> [ModelConfig.LoopMessage] {
        var bounded = history
        if bounded.count > maxMessages, let first = bounded.first {
            bounded = [first] + bounded.suffix(max(1, maxMessages - 3))
        }
        var kept = 0
        for idx in bounded.indices.reversed() where bounded[idx].image != nil {
            if kept < keepImages {
                kept += 1
            } else {
                let m = bounded[idx]
                bounded[idx] = ModelConfig.LoopMessage(role: m.role, text: m.text, image: nil)
            }
        }
        return bounded
    }

    static func enabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: defaultKey) != nil {
            return defaults.bool(forKey: defaultKey)
        }
        return true
    }

    static func speechChunkingEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: speechChunksKey) != nil {
            return defaults.bool(forKey: speechChunksKey)
        }
        return true
    }

    /// Backends capable of low-latency continuous line-DSL streaming with persistent sockets / prefix caching.
    static func supportsLineLoop(_ config: ModelConfig) -> Bool {
        guard config.ready else { return false }
        switch config.backend {
        case .openAI:
            return !config.usesOpenAIRealtime
        case .openRouter, .local, .antigravity:
            return true
        case .gemini:
            // Standard Gemini REST models run SSE with thinkingBudget=0 cleanly; Gemini Live WebSocket models
            // still use native Bidi/Interactions tool sessions unless live mode is turned off.
            return !config.usesGeminiLive || !GeminiLiveWire.isInteractionsModel(config.effectiveModel)
        case .codexCLI, .claudeCode, .apple:
            return false
        }
    }

    /// Format compact per-tick delta context containing ONLY changed state + timestamp + speech chunk.
    static func buildTickPrompt(
        tick: Int,
        appName: String,
        bundleID: String?,
        windowTitle: String,
        browserURL: String?,
        frame: CapturedFrame?,
        controlsEvidence: String?,
        userTextDelta: String?,
        executionFeedback: String?,
        pointerNorm: NormalizedPoint?
    ) -> String {
        var lines: [String] = []
        lines.append("[tick \(tick)] app=\(appName)\(windowTitle.isEmpty ? "" : " | title=\(windowTitle.prefix(90))")")
        if let browserURL, !browserURL.isEmpty {
            lines.append("url=\(browserURL.prefix(160))")
        }
        if let pointerNorm {
            lines.append("pointer=\(pointerNorm.formatted)")
        }
        if let frame {
            lines.append("frame_ts=\(frame.enqueuedUptimeMs) seq=\(frame.sequence) delta=\(frame.change.summary)")
        } else {
            lines.append("frame=none (privacy or capture unavailable)")
        }
        if let executionFeedback, !executionFeedback.isEmpty {
            lines.append("last_result: \(executionFeedback)")
        }
        if let controlsEvidence, !controlsEvidence.isEmpty {
            lines.append("controls:\n\(controlsEvidence)")
        }
        if let userTextDelta, !userTextDelta.isEmpty {
            lines.append("user_speech: \(userTextDelta)")
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor extension Session {
    static var continuousFastLoop: Bool {
        ContinuousLoopConfig.enabled()
    }

    static var continuousSpeechChunks: Bool {
        ContinuousLoopConfig.speechChunkingEnabled()
    }

    /// Ensure background ScreenCaptureKit `LiveScreenFeed` is streaming the current safe target window.
    func refreshLiveScreenFeedIfAllowed() {
        guard CGPreflightScreenCaptureAccess(), visionEnabled, let app = target, app.isActive || executionMode == .background else {
            LiveScreenFeed.shared.setPrivacyPaused(true)
            return
        }
        guard !privateSession, !WindowReader.excluded(app.bundleIdentifier) else {
            LiveScreenFeed.shared.setPrivacyPaused(true)
            return
        }
        if !trusted || !canShareWindow(app) {
            LiveScreenFeed.shared.setPrivacyPaused(true)
            return
        }
        LiveScreenFeed.shared.setPrivacyPaused(false)
        let pid = app.processIdentifier
        let bid = app.bundleIdentifier
        Task.detached(priority: .utility) {
            await LiveScreenFeed.shared.start(pid: pid, bundleID: bid, maxEdge: ContinuousLoopConfig.liveFrameMaxEdge, fps: ContinuousLoopConfig.liveFrameFPS)
        }
    }

    /// Skydive / Mainplane continuous fast loop:
    /// 1) Continuously captures changed-only frames via `SCStream` (`LiveScreenFeed`), merging static frames.
    /// 2) Sends ONLY newest frame + incremental delta over one persistent zero-reasoning cached connection.
    /// 3) Executes streamed short command lines (`move`, `click`, `type`, `scroll`, `sleep`, `confirm`, `ink`, `done`) the millisecond each `\n` arrives.
    func runContinuousGoal() {
        guard let task = goal else { return }
        let modeSnapshot = executionMode
        let configSnapshot = provider
        let token = generation
        let engineLabel = configSnapshot.backend.rawValue
        let tRunStart = ProcessInfo.processInfo.systemUptime
        var promptCacheKey = "blueski-loop-" + UUID().uuidString
        let actionDeadline = tRunStart + 120.0

        busy = true
        status = "\(engineLabel) · continuous loop…"
        if handsFree { resumeVoice(interrupt: true) }

        if configSnapshot.backend == .openAI {
            OpenAIResponsesSocket.shared.resetChain()
        }

        final class LoopRuntimeState: @unchecked Sendable {
            var guardState = InputGuard()
            var lastInjectedSeq: UInt64 = 0
            var lastSentFrameSeq: UInt64 = 0
            var lastClickPoint: NormalizedPoint? = nil
            var retryCrosshairPoint: NormalizedPoint? = nil
            var didClickThisTick = false
            var clickedBeforeFrameSeq: UInt64 = 0
            var totalObserveMs = 0
            var totalInferMs = 0
            var totalDispatchMs = 0
            var totalSettleMs = 0
            var totalActions = 0
            var actionSeq = 0
            var actionReceipts: [ActionExecutionReceipt] = []
            var rounds = 0
            var sawPixelChange = false
            var hadFailures = false
            var hadApprovalPause = false
            var userTookOver = false
            var lastOpenedApp: String? = nil
            var finalReply = ""
            var consecutiveNoops = 0
            var history: [ModelConfig.LoopMessage] = []
            var compiledSteps: [ReflexStep] = []
            var reflexEligible = false
        }

        let state = LoopRuntimeState()
        state.reflexEligible = task.reflexEligible

        run = Task {
            let initWatch = WindowWatch()
            defer { initWatch.stop() }

            do {
                guard let app = self.target, (modeSnapshot == .background || app.isActive) else {
                    throw AgentError.noWindow
                }
                let root = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(root, 0.12)
                enableEnhancedAccessibility(root, bundleID: app.bundleIdentifier)
                let win = attr(root, "AXFocusedWindow") as AXUIElement?
                let initialPage = win.map { BrowserContext.inspect(app: app, window: $0) } ?? PageInfo(url: nil, host: nil, title: "")
                let initialTitle = win.flatMap { attr($0, "AXTitle") as String? } ?? ""

                // Pre-start continuous ScreenCaptureKit stream cleanly if privacy gates allow it.
                self.refreshLiveScreenFeedIfAllowed()
                try? await Task.sleep(nanoseconds: 25_000_000)

                var pendingFeedback: String? = nil
                var latestViewForVerify = Observation(app: self.name, title: initialTitle, url: initialPage.url?.absoluteString ?? "")

                for tick in 0..<ContinuousLoopConfig.maxTicksPerGoal {
                    guard token == self.generation, !Task.isCancelled else { return }
                    guard ProcessInfo.processInfo.systemUptime < actionDeadline else {
                        self.endGoal("Loop timed out safely after 120s.", badge: .needsAttention)
                        return
                    }

                    self.refresh()
                    guard let curApp = self.target, (modeSnapshot == .background || curApp.isActive) else {
                        throw AgentError.noWindow
                    }
                    let curPID = curApp.processIdentifier
                    let curBID = curApp.bundleIdentifier
                    let curWinID = WindowReader.firstWindow(curPID)

                    // Shared FastStreamItem executor used by BOTH Turn-1 Speculative Draft promotion and live streaming ticks.
                    var stepResults: [String] = []
                    var shouldContinueLoop = true
                    var finishedGoal = false
                    var tickEmittedCommands = 0
                    var pendingInspectCrop: (region: InspectRegion, image: CGImage)? = nil
                    var curWinForTick: AXUIElement? = nil
                    var curFrameForTick: CapturedFrame? = nil

                    @MainActor
                    func executeLoopItem(_ item: FastStreamItem, isReadOnlyQuestion: Bool) async -> Bool {
                        if modeSnapshot == .drive && tickEmittedCommands > 0 {
                            do {
                                try await state.guardState.awaitTakeoverOrSettle()
                            } catch {
                                state.userTookOver = true
                                shouldContinueLoop = false
                                return false
                            }
                        }

                        switch item {
                        case .noop:
                            return true

                        case .say(let msg):
                            if !msg.isEmpty {
                                self.status = String(msg.prefix(120))
                            }
                            return true

                        case .done(let summary):
                            state.finalReply = summary
                            shouldContinueLoop = false
                            finishedGoal = true
                            return false

                        case .inspect(let region):
                            if !isReadOnlyQuestion || self.visionEnabled, let curWinID,
                               let cropImg = LiveScreenFeed.shared.cropRegion(region, pid: curPID, windowID: curWinID)
                                ?? curFrameForTick.flatMap({ LiveScreenFeed.crop(image: $0.image, region: region) }) {
                                pendingInspectCrop = (region, cropImg)
                                stepResults.append("Inspected HD region (\(region.x),\(region.y),\(region.w)x\(region.h))")
                            } else {
                                stepResults.append("HD region unavailable (Vision off or empty buffer)")
                            }
                            return false

                        case .sleepMs(let ms):
                            self.status = "Waiting \(ms) ms…"
                            LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: Int64(ms))
                            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                            state.totalSettleMs += ms
                            return false

                        case .confirm(let question):
                            if self.unleashed {
                                if !question.isEmpty { self.status = String(question.prefix(120)) }
                                return true
                            }
                            state.hadApprovalPause = true
                            state.reflexEligible = false
                            _ = self.prepare(question, sensitive: true) { "Confirmed." }
                            shouldContinueLoop = false
                            return false

                        case .command(let move):
                            tickEmittedCommands += 1
                            state.totalActions += 1

                            if move.action == "search" {
                                guard modeSnapshot.allowsChanges else {
                                    stepResults.append("Preview only; skipped search.")
                                    shouldContinueLoop = false
                                    return false
                                }
                                var comps = URLComponents(string: "https://duckduckgo.com/")
                                comps?.queryItems = [URLQueryItem(name: "q", value: move.argument)]
                                self.ownLaunch = true
                                defer { self.ownLaunch = false }
                                if let url = comps?.url, NSWorkspace.shared.open(url) {
                                    stepResults.append("Opened search for \(move.argument)")
                                    LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: 260)
                                    return false
                                }
                                state.hadFailures = true
                                stepResults.append("Search failed.")
                                return false
                            }

                            let cmd: Command
                            do {
                                cmd = try Planner.command(move, view: latestViewForVerify)
                            } catch {
                                state.hadFailures = true
                                state.reflexEligible = false
                                stepResults.append("Invalid \(move.action): \(error.localizedDescription)")
                                return false
                            }

                            _ = try? self.goal?.record(move, in: latestViewForVerify)
                            self.status = "\(engineLabel) · \(move.action)…"

                            let allowWebTyping = InputTarget.prefersWebAreaTyping(bundleID: self.target?.bundleIdentifier, name: self.name)
                                || tickEmittedCommands > 1
                            state.actionSeq += 1
                            let stepResult = await self.performWithSafetyGate(
                                cmd,
                                move: move,
                                userRequest: task.request,
                                observed: latestViewForVerify,
                                allowWebAreaTyping: allowWebTyping,
                                receiptSeq: state.actionSeq
                            )
                            let ok = stepResult.ok
                            let receipt = stepResult.receipt
                            state.actionReceipts.append(receipt)
                            state.totalDispatchMs += receipt.dispatchMs
                            LiveScreenFeed.shared.noteDispatchLatency(receipt.dispatchMs)
                            state.guardState.noteOwnPointer(CGEvent(source: nil)?.location ?? self.pointer)
                            state.guardState.noteOwnKeyboard()

                            guard token == self.generation, !Task.isCancelled else {
                                shouldContinueLoop = false
                                return false
                            }
                            if self.pending != nil || receipt.pausedForConfirm {
                                state.hadApprovalPause = true
                                state.reflexEligible = false
                                shouldContinueLoop = false
                                return false
                            }
                            if receipt.blockedBySafety {
                                state.hadFailures = true
                                state.reflexEligible = false
                                stepResults.append(receipt.receiptLine)
                                return false
                            }
                            if !ok {
                                state.hadFailures = true
                                state.reflexEligible = false
                                let partialHint = self.goal?.partialTypedPrefix.isEmpty == false
                                    ? " | Already typed on screen: \"\(self.goal?.partialTypedPrefix ?? "")\""
                                    : ""
                                stepResults.append("\(receipt.receiptLine)\(partialHint)")
                                return false
                            }
                            stepResults.append(receipt.receiptLine)

                            if case .open(let a) = cmd {
                                state.lastOpenedApp = a
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: 220)
                                return false
                            }
                            if case .visit = cmd {
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: 260)
                                return false
                            }
                            if case .dragXY = cmd {
                                LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: 140)
                                return false
                            }
                            if case .moveXY = cmd {
                                return true
                            }
                            LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: ContinuousLoopConfig.defaultQuietPeriodMs)
                            switch cmd {
                            case .clickXY(let pt), .doubleClickXY(let pt):
                                state.lastClickPoint = pt
                                state.didClickThisTick = true
                                state.clickedBeforeFrameSeq = state.lastSentFrameSeq
                            default:
                                break
                            }
                            if let winEl = curWinForTick {
                                _ = winEl
                            }
                            return true
                        }
                    }

                    // Turn-1 Speculative Draft promotion (0 ms infer when final speech matches buffered partial stream).
                    if tick == 0,
                       !task.pausedQuestionMode,
                       let draft = await SpeculativeEngine.shared.awaitOrConsumeDraft(for: task.request, appPID: curPID) {
                        promptCacheKey = draft.promptCacheKey
                        curFrameForTick = draft.frame
                        if let df = draft.frame {
                            state.lastInjectedSeq = df.sequence
                            state.lastSentFrameSeq = df.sequence
                        }
                        if !draft.controls.isEmpty {
                            self.controls = draft.controls
                        }
                        latestViewForVerify = Observation(
                            app: draft.targetAppName,
                            title: initialTitle,
                            url: initialPage.url?.absoluteString ?? "",
                            labels: draft.controls.map(\.label),
                            controlCoords: draft.controls.map { ($0.normX, $0.normY) },
                            image: draft.outgoingImage,
                            rawImage: draft.frame?.image,
                            text: "",
                            rawGrid: draft.frame?.grid
                        )
                        state.history.append(ModelConfig.LoopMessage(role: "user", text: draft.userPrompt, image: draft.outgoingImage))
                        for item in draft.items {
                            guard token == self.generation, !Task.isCancelled else { return }
                            let keepGoing = await executeLoopItem(item, isReadOnlyQuestion: false)
                            if !keepGoing { break }
                        }
                        if !draft.rawText.isEmpty {
                            state.history.append(ModelConfig.LoopMessage(role: "assistant", text: draft.rawText))
                        }
                        state.rounds += 1
                        if state.userTookOver {
                            self.endGoal(InputFailure.userTakeover.localizedDescription)
                            return
                        }
                        if self.pending != nil {
                            self.busy = false
                            self.resumeVoice()
                            return
                        }
                        if finishedGoal || !shouldContinueLoop {
                            break
                        }
                        if let crop = pendingInspectCrop {
                            state.history.append(ModelConfig.LoopMessage(
                                role: "user",
                                text: "HD crop region (\(crop.region.x),\(crop.region.y),\(crop.region.w)x\(crop.region.h)) — use full-display coordinates when clicking.",
                                image: crop.image
                            ))
                            pendingInspectCrop = nil
                            pendingFeedback = stepResults.joined(separator: "; ")
                        } else {
                            pendingFeedback = stepResults.joined(separator: "; ")
                        }
                        continue
                    }

                    let tObs = ProcessInfo.processInfo.systemUptime
                    let curRoot = AXUIElementCreateApplication(curPID)
                    AXUIElementSetMessagingTimeout(curRoot, 0.10)
                    enableEnhancedAccessibility(curRoot, bundleID: curBID)
                    let curWin = attr(curRoot, "AXFocusedWindow") as AXUIElement?
                    curWinForTick = curWin
                    let cachedControls: [Control]? = (tick == 0) ? self.freshCache(pid: curPID, maxAge: 1.5)?.controls : nil
                    let axScanTask: Task<[Control], Never>? = (cachedControls == nil && curWin != nil)
                        ? Task.detached(priority: .userInitiated) { [w = curWin!] in scan(w) }
                        : nil

                    var frame: CapturedFrame? = nil
                    if self.visionEnabled && self.canShareWindow(curApp), let curWinID {
                        LiveScreenFeed.shared.setPrivacyPaused(false)
                        if !LiveScreenFeed.shared.isStreaming {
                            await LiveScreenFeed.shared.start(pid: curPID, bundleID: curBID, maxEdge: ContinuousLoopConfig.liveFrameMaxEdge, fps: ContinuousLoopConfig.liveFrameFPS)
                        }
                        if tick == 0 {
                            frame = LiveScreenFeed.shared.latestFrame(for: curPID, windowID: curWinID, allowSame: true)
                            if frame == nil {
                                frame = await LiveScreenFeed.shared.awaitSettledFrame(pid: curPID, bundleID: curBID, afterSequence: 0, maxWaitMs: 120, maxEdge: ContinuousLoopConfig.liveFrameMaxEdge)
                            }
                        } else {
                            frame = await LiveScreenFeed.shared.awaitSettledFrame(
                                pid: curPID,
                                bundleID: curBID,
                                afterSequence: state.lastInjectedSeq,
                                maxWaitMs: 160,
                                maxEdge: ContinuousLoopConfig.liveFrameMaxEdge
                            )
                        }
                        if let frame {
                            if frame.sequence > state.lastInjectedSeq && tick > 0 {
                                state.sawPixelChange = true
                            }
                            state.lastInjectedSeq = frame.sequence
                        }
                    } else {
                        LiveScreenFeed.shared.setPrivacyPaused(true)
                    }
                    curFrameForTick = frame

                    // Missed-click red crosshair + Duplicate-Frame Elision (skipDuplicateImage on Turn 2+ when unchanged).
                    if state.didClickThisTick {
                        if let f = frame, f.sequence == state.clickedBeforeFrameSeq, let missedPt = state.lastClickPoint {
                            state.retryCrosshairPoint = missedPt
                            let hint = "Previous click at (\(missedPt.x),\(missedPt.y)) caused no visible pixel change (marked with red crosshair)."
                            pendingFeedback = pendingFeedback.map { hint + " " + $0 } ?? hint
                        } else if let f = frame, f.sequence > state.clickedBeforeFrameSeq {
                            state.retryCrosshairPoint = nil
                        }
                        state.didClickThisTick = false
                    }

                    let skipDuplicateImage = tick > 0
                        && frame != nil
                        && frame!.sequence == state.lastSentFrameSeq
                        && pendingInspectCrop == nil
                        && state.retryCrosshairPoint == nil

                    // Start fast Vision OCR in parallel with AX scanning + BrowserContext lookup so latency stays max(ax, ocr).
                    let earlyOCRTask: Task<[ScreenText], Never>? = {
                        guard let rawFrame = frame, !skipDuplicateImage else { return nil }
                        if cachedControls != nil && cachedControls!.count >= 4 && self.unleashed { return nil }
                        return Task.detached(priority: .userInitiated) {
                            WindowReader.recognizeWithCoords(rawFrame.image, detailed: false)
                        }
                    }()
                    defer { earlyOCRTask?.cancel() }

                    let foundControls: [Control] = if let cachedControls {
                        cachedControls
                    } else if let axScanTask {
                        await axScanTask.value
                    } else {
                        []
                    }
                    state.totalObserveMs += Int(((ProcessInfo.processInfo.systemUptime - tObs) * 1000).rounded())

                    let curTitle = curWin.flatMap { attr($0, "AXTitle") as String? } ?? initialTitle
                    let curPage = curWin.map { BrowserContext.inspect(app: curApp, window: $0) } ?? PageInfo(url: nil, host: nil, title: "")
                    let curBounds = curWin.flatMap { frameOf($0) }
                    let pointerNorm: NormalizedPoint? = curBounds.flatMap { b in
                        let nx = min(1000, max(0, Int(((self.pointer.x - b.minX) / max(1, b.width) * 1000.0).rounded())))
                        let ny = min(1000, max(0, Int(((self.pointer.y - b.minY) / max(1, b.height) * 1000.0).rounded())))
                        return NormalizedPoint(x: nx, y: ny)
                    }

                    var controlsEvidence: String? = nil
                    var ocrHits: [ScreenText] = []
                    if !foundControls.isEmpty {
                        let redactLabels = !self.unleashed
                        controlsEvidence = foundControls.prefix(45).enumerated()
                            .map { idx, item in
                                let label = redactLabels ? SecretRedactor.redact(item.label) : item.label
                                return "[\(idx + 1)] \(label)@(\(item.normX),\(item.normY))"
                            }
                            .joined(separator: " | ")
                    }
                    if let earlyOCRTask, (foundControls.count < 4 || !self.unleashed) {
                        ocrHits = await earlyOCRTask.value
                        if foundControls.count < 4 && !ocrHits.isEmpty {
                            let ocrStr = ocrHits.prefix(35).map { "\($0.text)@(\($0.normX),\($0.normY))" }.joined(separator: " | ")
                            controlsEvidence = (controlsEvidence.map { $0 + "\nocr: " } ?? "ocr: ") + ocrStr
                        }
                    }

                    let injectionSnippets = self.unleashed ? [] : ocrHits.filter(\.flaggedInjection).map(\.text)
                    let blockedNormRects: [CGRect] = self.unleashed ? [] : ocrHits.filter { $0.redactedSecret || $0.flaggedInjection }.map(\.normBox)
                    // Annotate a copy with 0..1000 grid, red retry crosshair if needed, opaque black secret/injection bars, and Set-of-Mark badges.
                    let outgoingImage: CGImage? = (skipDuplicateImage ? nil : frame).map { rawFrame in
                        let marks = foundControls.prefix(45).enumerated().map { idx, item in
                            MarkBox(index: idx + 1, minX: item.normBox.minX, minY: item.normBox.minY, width: item.normBox.width, height: item.normBox.height)
                        }
                        return WindowReader.annotate(
                            rawFrame.image,
                            marks: marks,
                            showGrid: true,
                            retryCrosshair: state.retryCrosshairPoint,
                            blockedNormRects: blockedNormRects
                        )
                    }
                    if outgoingImage != nil, let seq = frame?.sequence {
                        state.lastSentFrameSeq = seq
                    }

                    latestViewForVerify = Observation(
                        app: self.name,
                        title: curTitle,
                        url: curPage.url?.absoluteString ?? "",
                        labels: foundControls.map { $0.label },
                        controlCoords: foundControls.map { ($0.normX, $0.normY) },
                        screenTexts: ocrHits,
                        image: outgoingImage,
                        rawImage: frame?.image,
                        text: pendingFeedback ?? "",
                        rawGrid: frame?.grid,
                        injectionSnippets: injectionSnippets
                    )
                    if let curWin {
                        self.controls = foundControls
                        self.scannedWindow = curWin
                    }

                    let speechOnsetFrame:CapturedFrame? = (tick == 0)
                        ? LiveScreenFeed.shared.consumeSpeechOnset(for: curPID, windowID: curWinID)
                        : nil

                    var tickText = ContinuousLoopConfig.buildTickPrompt(
                        tick: tick + 1,
                        appName: self.name,
                        bundleID: curBID,
                        windowTitle: curTitle,
                        browserURL: curPage.url?.absoluteString,
                        frame: frame,
                        controlsEvidence: controlsEvidence,
                        userTextDelta: tick == 0 ? task.request : nil,
                        executionFeedback: pendingFeedback,
                        pointerNorm: pointerNorm
                    )
                    if skipDuplicateImage {
                        tickText += "\nframe: unchanged (screen pixels visually identical to previous turn)"
                    }
                    if let onset = speechOnsetFrame, frame == nil || onset.sequence != frame?.sequence {
                        state.history.append(ModelConfig.LoopMessage(
                            role: "user",
                            text: "Past screen near speech onset (resolve 'this'/'that'/pointer references here; act ONLY on the latest frame below).",
                            image: onset.image
                        ))
                    }
                    state.history.append(ModelConfig.LoopMessage(role: "user", text: tickText, image: outgoingImage))
                    state.history = ContinuousLoopConfig.compactImageHistory(state.history)

                    var tickFirstInferRecorded = false
                    let tInfer = ProcessInfo.processInfo.systemUptime

                    let isReadOnlyQuestion = task.pausedQuestionMode
                    let allowedActions = isReadOnlyQuestion ? ["done", "answer"] : FastActionDSL.allLoopActions
                    let loopSystemPrompt: String
                    if isReadOnlyQuestion {
                        loopSystemPrompt = FastActionDSL.systemPrompt + "\nPAUSED TASK READ-ONLY QUESTION MODE: Answer ONLY using `done <short clear answer>`. Do NOT perform mouse, keyboard, app, or URL actions. Keep paused task intact (\(task.pausedGoalSummary))."
                    } else if self.unleashed {
                        loopSystemPrompt = FastActionDSL.systemPrompt + "\nUNLEASHED MODE: User explicitly granted full unrestricted access. Execute all actions immediately; NEVER pause with `confirm` or refuse shortcuts/tabs/incognito/apps."
                    } else {
                        loopSystemPrompt = FastActionDSL.systemPrompt
                    }
                    let result = try await StreamPlanner.streamFastLoop(
                        config: configSnapshot,
                        system: loopSystemPrompt,
                        messages: state.history,
                        promptCacheKey: promptCacheKey,
                        allowedActions: allowedActions
                    ) { item in
                        guard token == self.generation, !Task.isCancelled else {
                            shouldContinueLoop = false
                            return false
                        }
                        if !tickFirstInferRecorded {
                            tickFirstInferRecorded = true
                            state.totalInferMs += Int(((ProcessInfo.processInfo.systemUptime - tInfer) * 1000).rounded())
                        }
                        return await executeLoopItem(item, isReadOnlyQuestion: isReadOnlyQuestion)
                    }

                    guard token == self.generation, !Task.isCancelled else { return }
                    if !tickFirstInferRecorded {
                        state.totalInferMs += Int(((ProcessInfo.processInfo.systemUptime - tInfer) * 1000).rounded())
                    }
                    state.rounds += 1
                    if !result.rawText.isEmpty {
                        state.history.append(ModelConfig.LoopMessage(role: "assistant", text: result.rawText))
                    }

                    if state.userTookOver {
                        self.endGoal(InputFailure.userTakeover.localizedDescription)
                        return
                    }
                    if self.pending != nil {
                        self.busy = false
                        self.resumeVoice()
                        return
                    }
                    if finishedGoal || !shouldContinueLoop {
                        break
                    }
                    if let crop = pendingInspectCrop {
                        state.history.append(ModelConfig.LoopMessage(
                            role: "user",
                            text: "HD crop region (\(crop.region.x),\(crop.region.y),\(crop.region.w)x\(crop.region.h)) — use full-display coordinates when clicking.",
                            image: crop.image
                        ))
                        pendingInspectCrop = nil
                        pendingFeedback = stepResults.joined(separator: "; ")
                    } else if tickEmittedCommands == 0 {
                        state.consecutiveNoops += 1
                        if state.consecutiveNoops >= 2 {
                            break
                        }
                        pendingFeedback = "No command executed yet. Emit exact commands or `done <summary>`."
                    } else {
                        state.consecutiveNoops = 0
                        pendingFeedback = stepResults.joined(separator: "; ")
                    }
                }

                guard token == self.generation, !Task.isCancelled else { return }
                let launchMs = task.localLaunchMs ?? 0
                let totalMs = Int(((ProcessInfo.processInfo.systemUptime - tRunStart) * 1000).rounded()) + launchMs
                let reply = state.finalReply.isEmpty ? (state.totalActions > 0 ? "Done." : "Ready.") : state.finalReply

                LatencyTelemetry.record(TimingRecord(
                    ts: ISO8601DateFormatter().string(from: Date()),
                    engine: "\(engineLabel)-stream",
                    mode: modeSnapshot.rawValue,
                    observeMs: state.totalObserveMs,
                    inferMs: state.totalInferMs,
                    dispatchMs: state.totalDispatchMs + launchMs,
                    settleMs: state.totalSettleMs,
                    totalMs: totalMs,
                    changed: state.sawPixelChange,
                    rounds: state.rounds,
                    ok: !state.hadFailures && !state.userTookOver,
                    build: LatencyTelemetry.currentBuild,
                    tier: ExecutionTier.tier2RealtimeLive.rawValue,
                    verification: state.totalActions > 0 ? "executed" : nil,
                    verifyMs: nil,
                    runID: UUID().uuidString,
                    firstDispatchMs: self.firstDispatchMs
                ))

                let badge: VerificationBadge? = (state.totalActions > 0 && modeSnapshot.allowsChanges)
                    ? (state.hadFailures ? .needsAttention : .executed)
                    : nil
                self.endGoal("\(engineLabel)\(self.elapsedTag())", response: reply, remember: true, badge: badge)
            } catch is CancellationError {
                return
            } catch {
                if token == self.generation {
                    self.endGoal(SecretRedactor.redact(error.localizedDescription, extraSecrets: [configSnapshot.secret]))
                }
            }
        }
    }

    /// Feed incremental partial speech chunks into the persistent fast loop *while the user is still speaking*,
    /// enabling mid-sentence execution ("Click A. No, wait, click B" -> clicks A immediately, then B).
    func handleContinuousSpeechChunk(_ words: String, token: UUID) {
        guard Self.continuousFastLoop, Self.continuousSpeechChunks,
              executionMode.allowsChanges, autoRun, trusted,
              handsFree, !liveAudioActive, !pushToTalkActive,
              !busy, pending == nil, channel == nil, !settingsOpen,
              turn == token,
              ContinuousLoopConfig.supportsLineLoop(provider) else { return }

        // Never intercept explicit live dictation or pure smooth live-scroll commands.
        if LiveDictation.extract(from: words, isFinal: false)?.isSafeToStream == true { return }
        if VoiceTurn.isStopCommand(VoiceTurn.cleanTranscript(words)) { return }
        if LiveScrollParser.parse(from: words, lastDirection: lastLiveScrollDirection, inScrollFlow: isInScrollFlow)?.isPureScroll == true { return }

        let previousConsumed = speechChunkDelta.consumedTranscript
        guard let delta = speechChunkDelta.nextChunk(from: words, forceFlush: false),
              !VoiceTurn.isIncomplete(delta) else { return }

        // If a chunk is already executing, revert consumed cursor so upcoming words stay grouped coherently.
        guard speechLoopTask == nil else {
            speechChunkDelta.markConsumed(previousConsumed)
            return
        }

        let gen = generation
        let configSnap = provider
        let deltaCopy = delta
        let consumedSnap = speechChunkDelta.consumedTranscript
        let cacheKey = "blueski-voice-" + sessionSpeechKey

        speechLoopTask = Task { @MainActor [weak self] in
            guard let self, self.generation == gen, self.turn == token, !Task.isCancelled else { return }
            defer { self.speechLoopTask = nil }

            self.refresh()
            self.refreshLiveScreenFeedIfAllowed()
            guard let app = self.target, app.isActive || self.executionMode == .background else {
                self.speechChunkDelta.markConsumed(previousConsumed)
                return
            }
            let curPID = app.processIdentifier
            let curWinID = WindowReader.firstWindow(curPID)
            var frame: CapturedFrame? = nil
            if self.visionEnabled && self.canShareWindow(app), let curWinID {
                frame = LiveScreenFeed.shared.latestFrame(for: curPID, windowID: curWinID, allowSame: true)
            }
            let curRoot = AXUIElementCreateApplication(curPID)
            AXUIElementSetMessagingTimeout(curRoot, 0.08)
            enableEnhancedAccessibility(curRoot, bundleID: app.bundleIdentifier)
            let curWin = attr(curRoot, "AXFocusedWindow") as AXUIElement?
            let cachedControls = self.freshCache(pid: curPID, maxAge: 1.5)?.controls ?? []
            let controlsEvidence: String? = cachedControls.isEmpty ? nil : cachedControls.prefix(40).enumerated()
                .map { "[\($0.offset + 1)] \($0.element.label)@(\($0.element.normX),\($0.element.normY))" }
                .joined(separator: " | ")
            var speechBlockedRects: [CGRect] = []
            var speechInjectionSnippets: [String] = []
            if !self.unleashed, let rawImg = frame?.image {
                let ocr = await Task.detached(priority: .userInitiated) {
                    WindowReader.recognizeWithCoords(rawImg, detailed: false)
                }.value
                speechBlockedRects = ocr.filter { $0.redactedSecret || $0.flaggedInjection }.map(\.normBox)
                speechInjectionSnippets = ocr.filter(\.flaggedInjection).map(\.text)
            }
            let outgoingImg: CGImage? = frame.map { rawFrame in
                let marks = cachedControls.prefix(45).enumerated().map { idx, item in
                    MarkBox(index: idx + 1, minX: item.normBox.minX, minY: item.normBox.minY, width: item.normBox.width, height: item.normBox.height)
                }
                return WindowReader.annotate(rawFrame.image, marks: marks, showGrid: true, blockedNormRects: speechBlockedRects)
            }
            let obs = Observation(
                app: self.name,
                labels: cachedControls.map { $0.label },
                controlCoords: cachedControls.map { ($0.normX, $0.normY) },
                image: outgoingImg,
                rawImage: frame?.image,
                rawGrid: frame?.grid,
                injectionSnippets: speechInjectionSnippets
            )
            let curBounds = curWin.flatMap { frameOf($0) }
            let pointerNorm: NormalizedPoint? = curBounds.flatMap { b in
                let nx = min(1000, max(0, Int(((self.pointer.x - b.minX) / max(1, b.width) * 1000.0).rounded())))
                let ny = min(1000, max(0, Int(((self.pointer.y - b.minY) / max(1, b.height) * 1000.0).rounded())))
                return NormalizedPoint(x: nx, y: ny)
            }

            let prompt = ContinuousLoopConfig.buildTickPrompt(
                tick: 1,
                appName: self.name,
                bundleID: app.bundleIdentifier,
                windowTitle: curWin.flatMap { attr($0, "AXTitle") as String? } ?? "",
                browserURL: nil,
                frame: frame,
                controlsEvidence: controlsEvidence,
                userTextDelta: deltaCopy + " (streaming live speech — act immediately ONLY if this chunk already specifies a clear action; emit `noop` if still incomplete)",
                executionFeedback: nil,
                pointerNorm: pointerNorm
            )

            var acted = false
            _ = try? await StreamPlanner.streamFastLoop(
                config: configSnap,
                system: FastActionDSL.systemPrompt,
                messages: [ModelConfig.LoopMessage(role: "user", text: prompt, image: outgoingImg)],
                promptCacheKey: cacheKey,
                allowedActions: FastActionDSL.allLoopActions
            ) { item in
                guard self.generation == gen, self.turn == token, !Task.isCancelled else { return false }
                switch item {
                case .noop:
                    return true
                case .inspect:
                    return true
                case .say(let msg):
                    if !msg.isEmpty { self.status = String(msg.prefix(120)) }
                    return true
                case .done(let msg):
                    if !msg.isEmpty { self.status = String(msg.prefix(120)) }
                    return false
                case .confirm(let q):
                    if self.unleashed {
                        if !q.isEmpty { self.status = String(q.prefix(120)) }
                        return true
                    }
                    acted = true
                    self.speechChunkDispatched = true
                    self.lastSpeechLoopHandledPrefix = consumedSnap
                    _ = self.prepare(q, sensitive: true) { "Confirmed." }
                    return false
                case .sleepMs(let ms):
                    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                    return true
                case .command(let move):
                    guard let cmd = try? Planner.command(move, view: obs) else { return false }
                    acted = true
                    self.speechChunkDispatched = true
                    self.lastSpeechLoopHandledPrefix = consumedSnap
                    let res = await self.performWithSafetyGate(
                        cmd,
                        move: move,
                        userRequest: deltaCopy,
                        observed: obs,
                        allowWebAreaTyping: true,
                        receiptSeq: 1
                    )
                    if res.ok {
                        LiveScreenFeed.shared.markActionDispatched(quietPeriodMs: ContinuousLoopConfig.defaultQuietPeriodMs)
                    }
                    return res.ok
                }
            }
            if !acted {
                self.speechChunkDelta.markConsumed(previousConsumed)
            }
        }
    }

    /// Evaluates Tier 1 / Tier 2 Safety Gate before dispatch, executes when permitted,
    /// and constructs an immediate `ActionExecutionReceipt` (`results back after each action run`).
    @MainActor
    func performWithSafetyGate(
        _ command: Command,
        move: Decision,
        userRequest: String,
        observed: Observation,
        allowWebAreaTyping: Bool,
        receiptSeq: Int
    ) async -> (ok: Bool, receipt: ActionExecutionReceipt) {
        let tStart = ProcessInfo.processInfo.systemUptime
        var checkURL: URL? = nil
        var checkShortcut: Shortcut? = nil
        var checkTyped: String? = nil
        var checkLabel: String? = nil
        var checkNear: [String] = []

        switch command {
        case .visit(let v):
            checkURL = v.url
        case .key(let sc):
            checkShortcut = sc
        case .type(let txt):
            checkTyped = txt
        case .press(let q):
            checkLabel = q
        case .clickXY(let pt), .doubleClickXY(let pt), .rightClickXY(let pt):
            for (idx, coords) in observed.controlCoords.enumerated() where idx < observed.labels.count {
                if abs(coords.0 - pt.x) <= 55 && abs(coords.1 - pt.y) <= 45 {
                    checkNear.append(observed.labels[idx])
                }
            }
            if checkNear.isEmpty {
                for st in observed.screenTexts where abs(st.normX - pt.x) <= 65 && abs(st.normY - pt.y) <= 45 {
                    checkNear.append(st.text)
                }
            }
        default:
            break
        }

        let tier1 = SemanticSafetyGate.tier1Probe(
            action: move.action,
            argument: move.argument,
            url: checkURL,
            targetLabel: checkLabel,
            nearbyTexts: checkNear,
            shortcut: checkShortcut,
            typedText: checkTyped,
            isSecureField: !self.unleashed && observed.focus == "secure",
            screenHasInjection: observed.hasUntrustedInjection,
            unleashed: self.unleashed
        )

        func makeReceipt(ok: Bool, blocked: Bool = false, paused: Bool = false, summary: String) -> ActionExecutionReceipt {
            let ms = Int(((ProcessInfo.processInfo.systemUptime - tStart) * 1000).rounded())
            return ActionExecutionReceipt(
                seq: receiptSeq,
                action: move.action,
                argument: move.argument,
                ok: ok,
                blockedBySafety: blocked,
                pausedForConfirm: paused,
                summary: summary,
                focusedApp: self.name,
                focusedRole: observed.focus,
                dispatchMs: ms
            )
        }

        switch tier1 {
        case .block(let reason):
            self.status = "Safety gate blocked: \(reason)"
            return (false, makeReceipt(ok: false, blocked: true, summary: reason))

        case .flagged(let reason, _):
            let tier2 = await Tier2SafetyChecker.evaluate(
                userRequest: userRequest,
                appName: self.name,
                action: move.action,
                argument: move.argument,
                flaggedReason: reason,
                screenHasInjection: observed.hasUntrustedInjection,
                injectionSnippets: observed.injectionSnippets
            )
            switch tier2 {
            case .block(let blockReason):
                self.status = "Safety gate blocked: \(blockReason)"
                return (false, makeReceipt(ok: false, blocked: true, summary: blockReason))

            case .pause(let pauseReason):
                let ok = await self.perform(command, autoExecute: false, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
                if self.pending == nil && !ok && observed.hasUntrustedInjection {
                    _ = self.prepare("\(pauseReason) · Run \(move.action)?", sensitive: true) { [weak self] in
                        guard let self else { return "Cancelled." }
                        let approved = await self.perform(command, autoExecute: true, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
                        return approved ? self.status : "Cancelled."
                    }
                }
                let isPaused = self.pending != nil
                return (ok, makeReceipt(ok: ok, paused: isPaused, summary: isPaused ? pauseReason : self.status))

            case .allow:
                let ok = await self.perform(command, autoExecute: self.autoRun || self.unleashed, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
                return (ok, makeReceipt(ok: ok, paused: self.pending != nil, summary: self.status))
            }

        case .clean:
            let ok = await self.perform(command, autoExecute: self.autoRun || self.unleashed, allowWebAreaTyping: allowWebAreaTyping, observed: observed)
            return (ok, makeReceipt(ok: ok, paused: self.pending != nil, summary: self.status))
        }
    }
}
