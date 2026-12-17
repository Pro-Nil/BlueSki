import AppKit
import Foundation

@MainActor extension Session {
    // Check the actual foreground app both before capture and before returning pixels.
    // Fails closed on missing Accessibility, unknown focused element, secure fields, excluded bundles,
    // password managers, and sensitive titles — while allowing normal untitled/canvas windows.
    func canShareWindow(_ app:NSRunningApplication) -> Bool {
        guard app.isActive, app.processIdentifier == target?.processIdentifier,
              !privateSession, !WindowReader.excluded(app.bundleIdentifier), AXIsProcessTrusted() else {return false}
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.08)
        guard let field:AXUIElement = attr(root,"AXFocusedUIElement"),
              let role:String = attr(field,"AXRole"), !role.isEmpty,
              let window:AXUIElement = attr(root,"AXFocusedWindow") else {return false}
        let title:String = attr(window,"AXTitle") ?? ""
        return LiveVisionPrivacy.evaluate(privateSession:privateSession, accessibilityTrusted:true,
            focusedElementKnown:true, focusedRole:role, focusedSubrole:attr(field,"AXSubrole") ?? "",
            bundleID:app.bundleIdentifier, appName:app.localizedName ?? name, windowTitle:title).allowed
    }

    static func liveContinuation(after command:Command, remaining:Int) -> String? {
        guard remaining > 0 else {return nil}
        switch command {
        case .open, .visit:
            return "Context changed. \(remaining) steps remain unexecuted. Inspect the new window and replan only those steps."
        case .dragXY:
            return "Canvas drag finished. \(remaining) steps remain unexecuted. Inspect the updated canvas before continuing."
        default:return nil
        }
    }

    func microphone() {
        if handsFree || liveAudioActive {stop("Microphone off.");return}
        guard !busy else {return}
        refresh()
        prewarmWindow()
        pushToTalkActive = false
        voice.manualEndOfSpeech = false
        if provider.usesGeminiLive && Self.nativeRealtimeVoice && !privateSession {
            if !Self.liveMediaConsentAccepted {
                let backendName = provider.backend.rawValue
                let modelName = provider.effectiveModel
                help = false
                _ = prepare("Live Audio & Vision streams microphone audio and ~1 fps changed window frames to \(backendName) (\(modelName)). Window sharing pauses on sensitive screens or missing Accessibility. Microphone audio continues until you stop listening. Allow live streaming?") { [weak self] in
                    guard let self else {return "Cancelled."}
                    Self.liveMediaConsentAccepted = true
                    self.handsFree = true
                    self.expanded = false
                    self.toastVisible = true
                    self.startNativeRealtimeVoice()
                    return "Live Audio enabled."
                }
                return
            }
            handsFree = true;help = false;expanded = false;toastVisible = true
            startNativeRealtimeVoice()
            return
        }
        handsFree = true;help = false;expanded = false;toastVisible = true
        status = "Listening"
        resumeVoice()
    }

    /// True native PCM16 speech-to-speech + 1 fps change-gated live vision session for Gemini Live / OpenRouter Realtime.
    /// Enforces per-turn cancellation tokens across desktop, files, and camera handlers + fail-closed LiveVisionPrivacy.
    func startNativeRealtimeVoice() {
        stopNativeRealtimeVoice()
        guard provider.usesGeminiLive, !privateSession else {resumeVoice(); return}
        let token = generation
        liveTurnGeneration = UUID()
        let configSnapshot = provider
        liveAudioActive = true
        listening = true
        status = "Live Audio · connecting…"

        Task { @MainActor [weak self] in
            guard let self, self.generation == token, self.liveAudioActive else {return}
            do {
                let wireMode = try await GeminiLiveClient.shared.startLiveAudioSession(
                    config:configSnapshot,
                    onAudio:{ [weak self] pcm in
                        Task { @MainActor in
                            guard let self, self.readReplies, self.liveAudioActive, self.generation == token else {return}
                            RealtimeAudio.shared.playPCM24k(base64:pcm)
                        }
                    },
                    onInputTranscript:{ [weak self] transcript in
                        Task { @MainActor in
                            guard let self, self.liveAudioActive, self.generation == token else {return}
                            let clean = VoiceTurn.cleanTranscript(transcript)
                            if !clean.isEmpty {
                                self.heard = clean
                                if VoiceTurn.isStopCommand(clean) {
                                    self.liveTurnGeneration = UUID()
                                    self.status = "Stopped."
                                }
                                if VoiceTurn.decide(clean, waiting:false) == .stop {
                                    self.stop("Microphone off.")
                                }
                            }
                        }
                    },
                    onOutputDelta:{ [weak self] reply in
                        Task { @MainActor in
                            guard let self, self.liveAudioActive, self.generation == token else {return}
                            let brief = String(reply.trimmingCharacters(in:.whitespacesAndNewlines).prefix(120))
                            if !brief.isEmpty {self.status = brief}
                        }
                    },
                    onInterrupted:{ [weak self] in
                        Task { @MainActor in
                            guard let self, self.liveAudioActive, self.generation == token else {return}
                            self.liveTurnGeneration = UUID()
                            self.camera.close()
                            SpeculativeEngine.shared.cancel()
                            self.status = "Live Audio · listening…"
                        }
                    },
                    onError:{ [weak self] err in
                        Task { @MainActor in
                            guard let self, self.liveAudioActive, self.generation == token else {return}
                            self.stopNativeRealtimeVoice()
                            self.handsFree = false
                            self.status = SecretRedactor.redact(err, extraSecrets:[configSnapshot.secret])
                            if !self.expanded {self.flashToast(duration:3.0)}
                        }
                    },
                    onDesktopCall:{ [weak self] steps, note, _ in
                        guard let self else {return CodexAppServer.ToolOutcome(success:false, text:"Session closed.", image:nil)}
                        return await Task { @MainActor in
                            let turnToken = self.liveTurnGeneration
                            guard self.liveAudioActive, self.generation == token, !Task.isCancelled else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Cancelled.", image:nil)
                            }
                            self.refresh()
                            let obs = try? await self.captureObservation(useCache:false, annotate:true, allowImage:false)
                            guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                            }
                            let view = obs?.view ?? Observation(app:self.name)
                            if let win = obs?.window {self.controls = obs?.found ?? []; self.scannedWindow = win}
                            var results:[String] = []
                            var allOK = true
                            for (idx, move) in steps.prefix(6).enumerated() {
                                guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                    return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                                }
                                do {
                                    let cmd = try Planner.command(move, view:view)
                                    self.status = note.isEmpty ? "Live · \(move.action)…" : note
                                    let allowWeb = InputTarget.prefersWebAreaTyping(bundleID:self.target?.bundleIdentifier, name:self.name) || idx > 0
                                    let ok = await self.perform(cmd, autoExecute:self.autoRun, allowWebAreaTyping:allowWeb)
                                    guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                        return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                                    }
                                    if self.pending != nil {
                                        GeminiLiveClient.shared.noteToolDenial()
                                        return CodexAppServer.ToolOutcome(success:false, text:"Paused for user confirmation on sensitive action.", image:nil)
                                    }
                                    if !ok {
                                        if self.status.localizedCaseInsensitiveContains("denied") ||
                                           self.status.localizedCaseInsensitiveContains("blocked") ||
                                           self.status.localizedCaseInsensitiveContains("off") {
                                            GeminiLiveClient.shared.noteToolDenial()
                                        }
                                        allOK = false; results.append("Failed: \(self.status)"); break
                                    }
                                    results.append(self.status)
                                    if let hint = Self.liveContinuation(after:cmd, remaining:steps.count - idx - 1) {
                                        allOK = false
                                        results.append(hint)
                                        break
                                    }
                                } catch {
                                    allOK = false
                                    results.append("Invalid step: \(error.localizedDescription)")
                                    break
                                }
                            }
                            self.refresh()
                            self.markLiveActionBurst()
                            let summary = results.joined(separator:" · ")
                            let redacted = CodexAppServer.ToolOutcome(success:allOK, text:summary, image:nil)
                            guard let app = self.target, self.canShareWindow(app),
                                  let windowID = WindowReader.firstWindow(app.processIdentifier) else {return redacted}
                            let reactionPID = app.processIdentifier
                            let rx = self.visionEnabled
                                ? await FrameGate.waitForReaction(pid:reactionPID, beforeImage:nil, beforeGrid:view.rawGrid, maxWaitMs:240, maxEdge:800)
                                : nil
                            guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                            }
                            self.refresh()
                            guard let settledApp = self.target, settledApp.processIdentifier == reactionPID,
                                  self.canShareWindow(settledApp), windowID == WindowReader.firstWindow(reactionPID) else {return redacted}
                            let reusable = self.visionEnabled ? rx?.image : nil
                            let after = try? await self.captureObservation(useCache:false, annotate:true, allowImage:self.visionEnabled, preCapturedImage:reusable)
                            guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                            }
                            guard self.canShareWindow(settledApp), windowID == WindowReader.firstWindow(reactionPID) else {return redacted}
                            let changeNote = rx?.change.map {" · " + $0.summary} ?? ""
                            let text = summary + changeNote + (after.map {"\n" + $0.view.evidence(maxControls:45)} ?? "")
                            return CodexAppServer.ToolOutcome(success:allOK, text:text, image:self.visionEnabled ? after?.view.image : nil)
                        }.value
                    },
                    onFilesCall:{ [weak self] req in
                        guard let self else {return CodexAppServer.ToolOutcome(success:false, text:"Session closed.", image:nil)}
                        return await Task { @MainActor in
                            let turnToken = self.liveTurnGeneration
                            guard self.liveAudioActive, self.generation == token, !Task.isCancelled else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                            }
                            let args:[String:Any] = [
                                "op":req.op, "path":req.path, "destination":req.destination, "query":req.query,
                                "content":req.content, "target":req.target, "copy_to_clipboard":req.copyToClipboard,
                                "append":req.append, "x":req.x, "y":req.y, "w":req.w, "h":req.h, "seconds":req.seconds
                            ]
                            do {
                                let res = try await MacTools.runToolCall(args:args, targetPID:self.target?.processIdentifier, mode:self.executionMode)
                                guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                    return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                                }
                                self.status = res.summary
                                self.markLiveActionBurst()
                                return CodexAppServer.ToolOutcome(success:true, text:res.summary, image:nil)
                            } catch {
                                guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                    return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                                }
                                self.status = error.localizedDescription
                                return CodexAppServer.ToolOutcome(success:false, text:error.localizedDescription, image:nil)
                            }
                        }.value
                    },
                    onCameraCall:{ [weak self] reason in
                        guard let self else {return CodexAppServer.ToolOutcome(success:false, text:"Session closed.", image:nil)}
                        return await Task { @MainActor in
                            let turnToken = self.liveTurnGeneration
                            guard self.liveAudioActive, self.generation == token, !Task.isCancelled else {
                                return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                            }
                                guard self.executionMode.allowsChanges else {
                                GeminiLiveClient.shared.noteToolDenial()
                                return CodexAppServer.ToolOutcome(success:false, text:"Camera disabled in preview mode.", image:nil)
                            }
                            do {
                                let photo = try await self.camera.captureWithPreview(countdownSeconds:2, hint:reason)
                                guard self.liveAudioActive, self.generation == token, self.liveTurnGeneration == turnToken, !Task.isCancelled else {
                                    self.camera.close()
                                    return CodexAppServer.ToolOutcome(success:false, text:"Interrupted.", image:nil)
                                }
                                self.markLiveActionBurst()
                                return CodexAppServer.ToolOutcome(success:true, text:"Captured camera photo.", image:photo)
                            } catch {
                                return CodexAppServer.ToolOutcome(success:false, text:error.localizedDescription, image:nil)
                            }
                        }.value
                    }
                )
                guard self.generation == token, self.liveAudioActive else {
                    GeminiLiveClient.shared.stopLiveAudioSession()
                    return
                }

                // Stream raw 16 kHz (Google / Interactions) or 24 kHz (OpenRouter) PCM16 microphone audio straight to the WebSocket!
                let sampleRate:Double = wireMode == .openRouter ? 24_000 : 16_000
                try RealtimeAudio.shared.startCapture(
                    sampleRate:sampleRate,
                    onStall:{ [weak self] in
                        Task { @MainActor in
                            guard let self, self.liveAudioActive, self.generation == token else {return}
                            self.stopNativeRealtimeVoice()
                            self.handsFree = false
                            self.status = "Microphone stopped responding. Check input device."
                            if !self.expanded {self.flashToast(duration:3.0)}
                        }
                    }
                ) { b64, voiced in
                    if voiced && (wireMode == .openRouter || wireMode == .interactions || RealtimeAudio.shared.isAgentSpeaking()) {
                        GeminiLiveClient.shared.bargeIn()
                    }
                    GeminiLiveClient.shared.sendLiveAudioChunk(mode:wireMode, base64PCM:b64)
                }
                self.status = "Live Audio · listening…"

                // Continuous change-gated ~1 fps vision loop with FAIL-CLOSED LiveVisionPrivacy:
                // Pauses frame transmission whenever Private Session is on, Accessibility is unavailable,
                // AXFocusedUIElement is unknown/nil, a secure field is focused, or a sensitive app/window is in front.
                self.liveVideoTask?.cancel()
                self.liveVideoTask = Task { @MainActor [weak self] in
                    var filter = LiveFrameFilter(threshold:14, minChangedFraction:0.025)
                    var pausedForPrivacy = false
                    while let self, !Task.isCancelled, self.liveAudioActive, self.generation == token {
                        if self.visionEnabled && CGPreflightScreenCaptureAccess(),
                           let app = self.target, app.isActive {
                            let windowID = WindowReader.firstWindow(app.processIdentifier)
                            if windowID != nil && self.canShareWindow(app) {
                                if pausedForPrivacy {
                                    pausedForPrivacy = false
                                    filter.reset()
                                }
                                if let img = try? await WindowReader.capture(app.processIdentifier, maxEdge:720),
                                   !Task.isCancelled, self.liveAudioActive, self.generation == token,
                                   self.visionEnabled, self.canShareWindow(app),
                                   WindowReader.firstWindow(app.processIdentifier) == windowID,
                                   filter.shouldSend(img) {
                                    GeminiLiveClient.shared.sendLiveVideoFrame(mode:wireMode, image:img)
                                }
                            } else {
                                if !pausedForPrivacy {
                                    pausedForPrivacy = true
                                    filter.reset()
                                    if self.status.hasPrefix("Live Audio") {
                                        self.status = "Live Audio · window sharing paused"
                                    }
                                }
                            }
                        }
                        let inBurst = ProcessInfo.processInfo.systemUptime < self.liveBurstUntil
                        try? await Task.sleep(nanoseconds:inBurst ? 250_000_000 : 1_000_000_000)
                    }
                }
            } catch {
                guard self.generation == token else {return}
                self.stopNativeRealtimeVoice()
                self.status = "Listening (fallback)"
                self.resumeVoice()
            }
        }
    }

    func stopNativeRealtimeVoice() {
        liveTurnGeneration = UUID()
        liveVideoTask?.cancel()
        liveVideoTask = nil
        if liveAudioActive {
            liveAudioActive = false
            listening = false
            GeminiLiveClient.shared.stopLiveAudioSession()
        } else {
            RealtimeAudio.shared.stopAll()
        }
    }
    /// Push-to-Talk (hold ⌥ Space): release ends audio and allows final recognition updates.
    func startPushToTalk() {
        guard !busy, !handsFree else {return}
        capturedPointerAtRelease = nil
        refresh()
        prewarmWindow()
        pushToTalkActive = true
        voice.manualEndOfSpeech = true
        handsFree = true; help = false; expanded = false; toastVisible = true
        status = "Hold to talk…"
        resumeVoice()
    }
    func releasePushToTalk() {
        guard pushToTalkActive else {return}
        pushToTalkActive = false
        voice.manualEndOfSpeech = false
        capturePointerForSpeechEnd()
        guard listening else {pauseVoice(); handsFree = false; status = "Ready."; return}
        voice.finishNow()
    }
    func resetLiveDictation() {
        liveDictationTask?.cancel()
        liveDictationTask = nil
        liveDictationActive = false
        liveDictationCommitted = ""
        liveDictationDesired = ""
        liveDictationTarget = nil
        liveDictationAllowWeb = false
        liveDictationShiftReturn = false
    }
    func pauseVoice() {
        turn = UUID()
        SpeculativeEngine.shared.cancel()
        voiceTask?.cancel();voiceTask = nil
        resetLiveDictation()
        voice.stop(); listening = false; heard = ""
    }
    private func handleLiveDictationUpdate(_ words:String, token:UUID) {
        guard executionMode.allowsChanges, handsFree, !busy, pending == nil, channel == nil, !settingsOpen, autoRun, trusted else {return}
        guard let extracted = LiveDictation.extract(from:words, isFinal:false),
              extracted.isSafeToStream else {return}

        if !liveDictationActive {
            guard !extracted.body.isEmpty else {return}
            guard let app = target, app.isActive else {return}
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.08)
            enableEnhancedAccessibility(root, bundleID:app.bundleIdentifier)
            guard let window:AXUIElement = attr(root, "AXFocusedWindow") else {return}
            let allowWeb = InputTarget.prefersWebAreaTyping(bundleID:app.bundleIdentifier, name:name)
            let targetInput = InputTarget(pid:app.processIdentifier, window:window)
            guard targetInput.canTypeNow(allowWebArea:allowWeb) else {return}
            liveDictationActive = true
            liveDictationTarget = targetInput
            liveDictationAllowWeb = allowWeb
            liveDictationShiftReturn = InputTarget.usesShiftReturnForNewline(bundleID:app.bundleIdentifier, name:name)
            liveDictationCommitted = ""
            status = "Typing live…"
        }

        liveDictationDesired = extracted.body
        pumpLiveDictation(token:token)
    }
    private func pumpLiveDictation(token:UUID) {
        guard liveDictationTask == nil else {return}
        liveDictationTask = Task { @MainActor [weak self] in
            defer {self?.liveDictationTask = nil}
            while let self, !Task.isCancelled, self.turn == token, self.executionMode.allowsChanges, self.liveDictationActive,
                  let targetInput = self.liveDictationTarget {
                let desired = self.liveDictationDesired
                let current = self.liveDictationCommitted
                if current == desired {break}
                let delta = LiveDictation.diff(from:current, to:desired)
                if delta.backspaces == 0 && delta.insert.isEmpty {break}
                do {
                    try await targetInput.applyLiveDelta(
                        backspaces:delta.backspaces,
                        insert:delta.insert,
                        allowWebArea:self.liveDictationAllowWeb,
                        useShiftReturn:self.liveDictationShiftReturn
                    )
                    guard self.turn == token, self.executionMode.allowsChanges, self.liveDictationActive else {break}
                    self.liveDictationCommitted = desired
                } catch {
                    self.resetLiveDictation()
                    break
                }
            }
        }
    }
    private func finalizeLiveDictation(_ words:String) async -> Bool {
        guard liveDictationActive, let targetInput = liveDictationTarget else {return false}
        if let pendingPump = liveDictationTask {
            await pendingPump.value
        }
        guard executionMode.allowsChanges, liveDictationActive else {return false}
        let committed = liveDictationCommitted
        let allowWeb = liveDictationAllowWeb
        let shiftReturn = liveDictationShiftReturn
        resetLiveDictation()

        guard let finalExt = LiveDictation.extract(from:words, isFinal:true) else {
            return !committed.isEmpty
        }
        do {
            let delta = LiveDictation.diff(from:committed, to:finalExt.body)
            if delta.backspaces > 0 || !delta.insert.isEmpty {
                try await targetInput.applyLiveDelta(
                    backspaces:delta.backspaces,
                    insert:delta.insert,
                    allowWebArea:allowWeb,
                    useShiftReturn:shiftReturn
                )
            }
            if finalExt.pressEnter, let enterKey = Shortcut.parse("enter") {
                try targetInput.shortcut(enterKey)
            }
            windowCache = nil
            status = finalExt.pressEnter ? "Typed live & sent." : "Typed live."
            if !expanded && !quietActions {flashToast(duration:1.8)}
            return true
        } catch {
            status = error.localizedDescription
            if !expanded {flashToast(duration:2.2)}
            return true
        }
    }
    func resumeVoice(interrupt:Bool = false) {
        guard handsFree, !liveAudioActive, (!busy || interrupt), !listening, voiceTask == nil else {return}
        let token = UUID()
        let wasPTT = pushToTalkActive
        turn = token
        voiceTask = Task { [weak self] in
            if !wasPTT {try? await Task.sleep(nanoseconds:25_000_000)}
            guard let self, !Task.isCancelled, self.turn == token, self.handsFree, !self.liveAudioActive, (!self.busy || interrupt) else {
                if let self, self.turn == token {self.voiceTask = nil}
                return
            }
            listening = true
            await voice.start(update:{ [weak self] words in
                guard let self,self.turn == token else {return}
                self.heard = words
                if !interrupt {
                    SpeculativeEngine.shared.onPartialSpeech(words, session:self)
                    self.handleLiveDictationUpdate(words, token:token)
                }
            },finished:{ [weak self] result in
                guard let self,self.turn == token else {return}
                if wasPTT {
                    self.pushToTalkActive = false
                    self.voice.manualEndOfSpeech = false
                    self.handsFree = false
                }
                let wasStreaming = !interrupt && self.liveDictationActive
                if wasStreaming, case .words(let words) = result {

                    let action = VoiceTurn.decide(words, waiting:false)
                    if action == .stop {self.pauseVoice(); self.stop("Microphone off."); return}
                    if action == .cancel {self.pauseVoice(); self.status = "Cancelled."; if !wasPTT {self.resumeVoice()}; return}
                    let gen = self.generation
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == gen else {return}
                        let handled = await self.finalizeLiveDictation(words)
                        guard self.generation == gen else {return}
                        self.pauseVoice()
                        if wasPTT {self.handsFree = false}
                        if !handled {
                            self.receive(.words(words), keepListening:!wasPTT)
                        } else if !wasPTT {
                            self.resumeVoice()
                        }
                    }
                    return
                }
                let pttFinish = wasPTT
                self.pauseVoice()
                if interrupt {
                    guard self.busy,self.goal != nil else {return}
                    switch result {
                    case .words(let words):
                        let action = VoiceTurn.decide(words,waiting:false)
                        if action == .stop || action == .cancel {self.stop("Stopped.");return}
                        if let revised = VoiceTurn.revision(words) {
                            self.stop("Changing the request…")
                            self.handsFree = true
                            self.submit(revised)
                            return
                        }
                    case .error: self.handsFree = false;return
                    default:break
                    }
                    self.resumeVoice(interrupt:true)
                } else {
                    if pttFinish {self.handsFree = false}
                    self.receive(result, keepListening:!pttFinish)
                }
            })
        }
    }
    func receive(_ result:VoiceResult, keepListening:Bool = true) {
        if case .words = result {} else {
            capturedPointerAtRelease = nil
        }
        if keepListening {guard handsFree else {return}}
        defer {if keepListening && handsFree {resumeVoice()}}
        switch result {
        case .idle:
            if !keepListening {status = "Ready."; if !expanded {flashToast(duration:1.2)}}
            return
        case .error(let message):stop(message)
        case .words(let words):
            let waiting = pending != nil
            if quietActions && keepListening && !waiting && ReplyPolicy.isFiller(words) {return}
            switch VoiceTurn.decide(words,waiting:waiting) {
            case .stop:stop("Microphone off.")
            case .cancel:
                pending = nil;approval = "";steps = [];goal = nil;clear()
                status = "Cancelled. Ready for another command."
            case .repeatPrompt:status = waiting ? "Say just “confirm” or “cancel”." : "Ready for another command."
            case .confirm:
                confirm()
            case .run(let value):submit(value)
            }
        }
    }
}
