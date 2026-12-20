import Speech
import AVFoundation

enum VoiceResult {
    case words(String), idle, error(String)
}
@MainActor protocol SpeechSource: AnyObject {
    var manualEndOfSpeech:Bool {get set}
    var onLevel:((Double)->Void)? {get set}
    func stop()
    func finishNow()
    func start(update:@escaping (String)->Void, finished:@escaping (VoiceResult)->Void) async
}
extension SpeechSource {
    var manualEndOfSpeech:Bool {get {false} set {}}
    var onLevel:((Double)->Void)? {get {nil} set {}}
    func finishNow() {}
}

private final class NoiseTracker: @unchecked Sendable {
    var floor:Float = 0.00003
}

// The audio tap stays installed across recognition segments.
private final class AudioRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var destination:SFSpeechAudioBufferRecognitionRequest?
    func set(_ request:SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock { destination = request }
    }
    func append(_ buffer:AVAudioPCMBuffer) {
        let request = lock.withLock {destination}
        request?.append(buffer)
    }
}

struct SpeechTranscript {
    private var prefix = ""
    private(set) var text = ""
    mutating func revise(_ segment:String) {
        let words = segment.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !words.isEmpty else {return}
        text = prefix.isEmpty ? words : prefix + " " + words
    }
    mutating func seal() {prefix = text}
}

enum SpeechPace:String, CaseIterable {
    case quick = "Quick", relaxed = "Relaxed", long = "Long"
    static var selected:Self {
        Self(rawValue:UserDefaults.standard.string(forKey:"speechPace") ?? "") ?? .quick
    }
}


@MainActor final class Voice: SpeechSource {
    private let engine = AVAudioEngine()
    private var task:SFSpeechRecognitionTask?
    private var request:SFSpeechAudioBufferRecognitionRequest?
    private var id = UUID()
    private var tapped = false
    private var timer:Task<Void,Never>?
    private var lastSound = Date.distantPast
    private var lastChange = Date.distantPast
    private var intent = SpeechIntent()
    private var checkTask:Task<Void,Never>?
    private var transcript = SpeechTranscript()
    private let route = AudioRoute()
    private var draining = false
    private var finishTimer:Task<Void,Never>?
    private func closeMic() {
        route.set(nil)
        if tapped {
            engine.stop()
            engine.inputNode.removeTap(onBus:0)
            engine.reset()
            tapped = false
        }
    }
    private var activeFinished:((VoiceResult)->Void)?
    var manualEndOfSpeech = false
    var onLevel:((Double)->Void)?

    static func activeLocaleIdentifier() -> String {
        UserDefaults.standard.string(forKey:"speechLocale") ?? "en-US"
    }

    static func supportsOnDevice(localeID:String) -> Bool {
        SFSpeechRecognizer(locale:Locale(identifier:localeID))?.supportsOnDeviceRecognition == true
    }

    private func currentRecognizer() -> SFSpeechRecognizer? {
        let chosen = Self.activeLocaleIdentifier()
        if let r = SFSpeechRecognizer(locale:Locale(identifier:chosen)), r.isAvailable {return r}
        return SFSpeechRecognizer(locale:Locale(identifier:"en-US"))
    }
    func stop() {
        id = UUID()
        checkTask?.cancel();checkTask = nil
        intent = SpeechIntent()
        timer?.cancel();timer = nil
        finishTimer?.cancel(); finishTimer = nil
        closeMic()
        if !draining {request?.endAudio()}
        task?.cancel(); request = nil; task = nil
        activeFinished = nil
        transcript = SpeechTranscript()
        draining = false
        onLevel?(0)
    }

    private func deliver(_ result:VoiceResult? = nil) {
        guard let done = activeFinished else {return}
        let text = transcript.text
        stop()
        done(result ?? (text.isEmpty ? .idle : .words(text)))
    }

    // Stop taking audio immediately, letting Apple Speech finalize buffered trailing words.
    // Push-to-Talk uses VoiceDrainPolicy so stalled `isFinal` stops costing 800 ms; hands-free keeps 250 ms.
    func finishNow() {
        finishNow(maxDrainMs:VoiceDrainPolicy.pttMaxDrainMs)
    }

    func finishNow(maxDrainMs:UInt64) {
        guard !draining, activeFinished != nil else {return}
        guard request != nil else {deliver(.idle); return}
        if maxDrainMs == 0 {
            deliver()
            return
        }
        draining = true
        checkTask?.cancel()
        timer?.cancel()
        closeMic()
        onLevel?(0)
        VoiceCues.shared.play(.end)
        request?.endAudio()
        let token = id
        let releasedAt = ProcessInfo.processInfo.systemUptime
        finishTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds:35_000_000)
                guard !Task.isCancelled, let self, self.id == token else {return}
                let now = ProcessInfo.processInfo.systemUptime
                let elapsedMs = UInt64(max(0, ((now - releasedAt) * 1000.0).rounded()))
                let quietMs = UInt64(max(0, (Date().timeIntervalSince(self.lastChange) * 1000.0).rounded()))
                if VoiceDrainPolicy.shouldDeliver(
                    elapsedMs: elapsedMs,
                    quietSinceLastPartialMs: quietMs,
                    maxDrainMs: maxDrainMs,
                    hasTranscript: !self.transcript.text.isEmpty
                ) {
                    self.deliver()
                    return
                }
            }
        }
    }

    func start(update:@escaping (String)->Void, finished:@escaping (VoiceResult)->Void) async {
        stop()
        activeFinished = finished
        let token = id
        guard let recognizer = currentRecognizer() else {
            deliver(.error("Speech recognition is unavailable for this language. Switch language in Settings."))
            return
        }
        let auth = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization {c.resume(returning:$0)} }
        guard token == id else {return}
        guard auth == .authorized, await AVCaptureDevice.requestAccess(for:.audio) else {
            if token == id {deliver(.error("Allow Speech Recognition and Microphone in System Settings."))}
            return
        }
        guard token == id else {return}
        let pace = SpeechPace.selected
        let useIntent = UserDefaults.standard.object(forKey:"semanticPauses") as? Bool ?? true
        let route = self.route
        engine.reset()
        let node = engine.inputNode
        let format = MicTapSupport.tapFormat(
            hardware: node.inputFormat(forBus: 0),
            node: node.outputFormat(forBus: 0)
        )
        guard format.channelCount > 0 && format.sampleRate > 0 else {deliver(.error("No microphone available."));return}
        let noise = NoiseTracker()
        let watch = MicrophoneAudioWatchBox()
        let escapeBox = SteadyNoiseEscapeBox()
        var lastOnsetTrigger:TimeInterval = 0
        var lastLevelEmit:TimeInterval = 0
        watch.start()
        node.installTap(onBus:0,bufferSize:1024,format:format) { [weak self] buf,_ in
            route.append(buf)
            if buf.frameLength > 0 { watch.pcm() }
            if let meanSq = PCM16Codec.meanSquareFloat(buf) {
                let nowLevel = ProcessInfo.processInfo.systemUptime
                if nowLevel - lastLevelEmit >= 0.048 {
                    lastLevelEmit = nowLevel
                    let lvl = AudioLevelNormalizer.normalized(meanSquare:meanSq)
                    DispatchQueue.main.async {
                        if self?.id == token { self?.onLevel?(lvl) }
                    }
                }
                let threshold = max(0.000035, noise.floor * 2.8)
                if meanSq > threshold {
                    let db = SteadyNoiseEscape.dBFS(meanSquare: Double(meanSq))
                    let floorDb = SteadyNoiseEscape.dBFS(meanSquare: Double(max(1e-7, noise.floor)))
                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    if let escapedDb = escapeBox.update(db: db, floorDb: floorDb, now: nowUptime) {
                        noise.floor = min(0.01, max(noise.floor, Float(pow(10.0, escapedDb / 10.0))))
                    } else {
                        if nowUptime - lastOnsetTrigger >= 0.35 {
                            lastOnsetTrigger = nowUptime
                            SpeechHesitationGate.shared.noteSpeechOnset(holdMs:140, now:nowUptime)
                        }
                        DispatchQueue.main.async {if self?.id == token {self?.lastSound = Date()}}
                    }
                } else {
                    noise.floor = min(0.0015, max(0.000010, noise.floor * 0.96 + meanSq * 0.04))
                }
            }
        }
        tapped = true
        beginSegment(recognizer,token:token,update:update)
        do {try engine.start()} catch {watch.stop(); deliver(.error(error.localizedDescription));return}
        let began = Date()
        lastChange = began;lastSound = began
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds:30_000_000)
                guard let self,self.id == token,!Task.isCancelled else {watch.stop(); return}
                if watch.checkStall() {
                    watch.stop()
                    self.deliver(.error("Microphone stopped responding. Check input device."))
                    return
                }
                let now = Date()
                let stable = now.timeIntervalSince(self.lastChange)
                let quiet = now.timeIntervalSince(self.lastSound)
                let text = self.transcript.text
                if !self.manualEndOfSpeech, useIntent,
                   let version = self.intent.beginCheck(text,stable:stable,quiet:quiet,pace:pace) {
                    self.checkTask?.cancel()
                    self.checkTask = Task { [weak self] in
                        let result = await SpeechIntent.classify(text)
                        guard !Task.isCancelled, let self, self.id == token, !self.draining else {return}
                        self.intent.resolve(result,for:version)
                    }
                }
                if !self.manualEndOfSpeech && self.intent.ready(text,stable:stable,quiet:quiet,pace:pace) {
                    self.finishNow(maxDrainMs:250)
                    return
                }
                if now.timeIntervalSince(began) > 55 {
                    self.finishNow(maxDrainMs:250)
                    return
                }
            }
        }
    }

    private func beginSegment(_ recognizer:SFSpeechRecognizer, token:UUID, update:@escaping(String)->Void) {
        let req = SFSpeechAudioBufferRecognitionRequest()
        request = req
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.contextualStrings = ["Blueski","Codex","Claude Code","Antigravity","new tab","next tab","previous tab","Reddit","Google Chrome","Wikipedia","in a new tab","Show controls","Scroll down","Scroll up","Click","Confirm","Cancel","Stop listening","Read window","Dictate","Write","New line","Press enter","Actually","Instead","Screenshot","Camera","Open camera","Diary","Downloads","Desktop","Documents","Folder","Copy it to"]
        route.set(req)
        task = recognizer.recognitionTask(with:req) { [weak self, weak req] result,error in
            DispatchQueue.main.async {
                guard let self, self.id == token, let req, self.request === req else {return}
                if let result {
                    let previous = self.transcript.text
                    self.transcript.revise(VoiceTurn.cleanTranscript(result.bestTranscription.formattedString))
                    if previous != self.transcript.text {
                        self.checkTask?.cancel()
                        let words = result.bestTranscription.segments
                        let gaps = zip(words,words.dropFirst()).map { $1.timestamp - ($0.timestamp + $0.duration) }
                        self.intent.revised(gaps:gaps)
                        self.lastChange = Date()
                        self.lastSound = self.lastChange
                        update(self.transcript.text)
                        guard self.id == token else {return}
                    }
                }
                if self.draining {
                    if result?.isFinal == true || error != nil {self.deliver()}
                    return
                }
                if result?.isFinal == true {
                    guard !self.transcript.text.isEmpty || self.manualEndOfSpeech else {self.deliver(.idle);return}
                    self.transcript.seal()
                    self.beginSegment(recognizer,token:token,update:update)
                } else if let error {
                    if (error as NSError).code == 1110 {
                        if self.manualEndOfSpeech {
                            self.beginSegment(recognizer,token:token,update:update)
                        } else if !self.transcript.text.isEmpty {
                            self.deliver()
                        } else {
                            self.deliver(.idle)
                        }
                    } else {
                        self.deliver(.error("Speech stopped. "+error.localizedDescription))
                    }
                }
            }
        }
    }
}

enum VoiceTurn {
    enum Decision:Equatable {case run(String), confirm, cancel, stop, repeatPrompt}

    private static let artifactRegex = try! NSRegularExpression(pattern: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*"#)
    static func cleanTranscript(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: "♪", with: " ").replacingOccurrences(of: "♫", with: " ")
        let ns = stripped as NSString
        let noArtifacts = artifactRegex.stringByReplacingMatches(in: stripped, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        let cleaned = noArtifacts.split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return "" }
        return cleaned
    }
    private static func normalizedCommandPhrase(_ raw: String) -> String {
        var q = cleanTranscript(raw).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
        while q.hasPrefix("please ") { q = String(q.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        while q.hasSuffix(" please") { q = String(q.dropLast(7)).trimmingCharacters(in: .whitespaces) }
        return q
    }
    static func isStopCommand(_ raw: String) -> Bool {
        abortCommands.contains(normalizedCommandPhrase(raw))
    }

    static func isPauseCommand(_ raw: String) -> Bool {
        ["pause","pause it","pause task","hold on","wait","wait a second","wait a sec","one second","hang on"].contains(normalizedCommandPhrase(raw))
    }

    static func isResumeCommand(_ raw: String) -> Bool {
        ["resume","continue","resume task","keep going","go ahead","carry on"].contains(normalizedCommandPhrase(raw))
    }

    static func isStatusQuestion(_ raw: String) -> Bool {
        let q = cleanTranscript(raw).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
        return ["status","progress","what are you doing","how far","how's it going","how is it going","where are we"].contains(q)
    }

    static func isPausedReadOnlyQuestion(_ raw: String) -> Bool {
        let q = cleanTranscript(raw).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return false }
        let prefixes = [
            "why ", "what did you", "what is on", "what's on", "what do you see",
            "how far", "how long", "which ", "where is ", "where's ", "explain ", "summarize "
        ]
        return prefixes.contains(where: { q.hasPrefix($0) }) || (q.hasSuffix("?") && !isResumeCommand(q))
    }

    private static let abortCommands:Set<String> = [
        "stop","stop it","stop now","stop that","stop stop","stop listening","stop blueski","stop blue ski","stop blue sky","microphone off",
        "cancel","cancel it","cancel that","never mind","nevermind","abort","halt","freeze"
    ]
    static let moveGestures = Shortcut.arrowNames.map {"move "+$0}
    /// Pure single-shot UI gestures that practically never start a multi-clause sentence.
    private static let quickGestures:Set<String> = [
        "scroll down","scroll up","scroll down a little","scroll up a little","scroll down a bit","scroll up a bit",
        "page down","page up","scroll down a page","scroll up a page","scroll down a full page","scroll up a full page",
        "show controls","close tab","refresh","reload","next tab","previous tab","zoom in","zoom out",
        "go back","go forward","copy","paste","undo","redo","select all","press enter"
    ]
    static func independentGesture(_ raw:String) -> Bool {
        let q = cleanTranscript(raw).lowercased().trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
        return quickGestures.contains(q)
    }
    private static let atomicCommands:Set<String> = quickGestures.union([
        "read window","take a screenshot","screenshot","open downloads","open desktop","open documents","open camera"
    ])
    private static let standaloneWords:Set<String> = [
        "click","summarize","summarise","back","forward","refresh","reload",
        "copy","paste","undo","redo","save","scroll","up","down","confirm","stop","cancel","show"
    ]
    private static let trailingIncompleteWords:Set<String> = [
        "and","or","but","then","so","because","that","which","who","where","when","while","if",
        "to","for","in","on","at","of","with","from","by","about","into","onto","over","under","through","after","before","as","like",
        "saying","called","named","the","a","an","my","your","our","this","these","those","some","any",
        "uh","um","umm","uhh","erm","hmm","well","just","please","dot","slash","colon","comma","new",
        "open","launch","click","tap","press","hit","type","write","dictate","insert","enter",
        "search","google","find","go","visit","send","reply","compose","draft","ask","tell",
        "create","make","set","change","switch","move","drag","close","delete","add","put","select","highlight","show","read"
    ]
    private static let trailingIncompletePhrases:[String] = [
        "in a","in a new","go to","click on","tap on","point to","point at","search for",
        "look up","switch to","navigate to","write a","write an","send a","open a","open the",
        "in the","on the","to the","for the","at the","of the","with the","about the","saying that"
    ]
    private static let browserOrSiteStarters:Set<String> = [
        "open chrome","open google chrome","open safari","open firefox","open browser",
        "launch chrome","launch google chrome","open youtube","open reddit","open gmail"
    ]
    /// True when the utterance ends mid-thought (dangling conjunction, preposition, article, filler, or verb).
    static func isIncomplete(_ raw:String) -> Bool {
        let q = raw.lowercased().trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !q.isEmpty else {return true}
        let words = q.split(separator:" ").map(String.init)
        if words.count == 1 {
            return !standaloneWords.contains(words[0])
        }
        if ["press enter","hit enter","press return","hit return"].contains(where:{q == $0 || q.hasSuffix(" " + $0)}) {
            return false
        }
        if trailingIncompletePhrases.contains(where:{q == $0 || q.hasSuffix(" " + $0)}) {
            return true
        }
        if let last = words.last, trailingIncompleteWords.contains(last) {
            return true
        }
        return false
    }

    /// Distinguishes AI generative writing ("write an email to...", "draft a reply...") from literal typing ("write hello world").
    static func isGenerativeWrite(_ raw:String) -> Bool {
        Command.isGenerativeWrite(raw)
    }

    /// Human-natural adaptive End-of-Turn detector: stays responsive on aborts/shortcuts while
    /// never cutting off a user who pauses briefly mid-sentence or while dictating.
    static func ready(_ text:String,stable:TimeInterval,quiet:TimeInterval,pace:SpeechPace = .quick) -> Bool {
        guard !text.isEmpty else {return false}
        let q = text.lowercased().trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !q.isEmpty else {return false}

        if isStopCommand(text) {return stable >= 0.24 && quiet >= 0.18}
        // Keep explicit pause phrases responsive even in Relaxed/Long modes; exclude bare "wait" (and "please wait") so "wait 3 seconds..." isn't cut off.
        if isPauseCommand(text) && normalizedCommandPhrase(text) != "wait" {return stable >= 0.34 && quiet >= 0.24}
        if q == "confirm" {return stable >= 0.35 && quiet >= 0.25}
        // In Quick mode, all atomic commands are immediate (0.55s).
        // In Relaxed mode, ONLY pure single-shot gestures (scroll/refresh/tabs/copy/paste) fire early (0.85s),
        // while starters like "open downloads", "take a screenshot", and "open camera" preserve full 1.85s breathing room
        // so slow speakers saying "Open Downloads... and find my latest PDF" are NEVER cut off!
        if pace == .quick && atomicCommands.contains(q) {
            return stable >= 0.55 && quiet >= 0.45
        }
        if pace == .relaxed && quickGestures.contains(q) {
            return stable >= 0.85 && quiet >= 0.65
        }
        if pace != .quick {
            let minimum:TimeInterval = pace == .long ? 3.2 : 1.85
            let extra:TimeInterval = isIncomplete(q) ? 1.3 :
                (browserOrSiteStarters.contains(q) || ["type ","write ","dictate ","draft ","compose ","reply ","send ","insert "].contains(where:q.hasPrefix) ? 0.6 : 0)
            let wait = minimum + extra
            return stable >= wait && quiet >= wait - 0.25
        }

        // Never commit an obviously unfinished clause on a brief breath/pause.
        if isIncomplete(q) {
            return stable >= 2.25 && quiet >= 1.55
        }

        // Dictation, writing, messaging, or composing commands get a generous natural thinking window.
        let isWritingIntent = ["type ","dictate ","insert ","write ","draft ","compose ","reply ","send "].contains(where:q.hasPrefix)
            || [" type "," write "," insert "," dictate "].contains(where:q.contains)
        if isWritingIntent {
            if ["and press enter","and hit enter","and press return","and hit return","press enter","hit enter"].contains(where:q.hasSuffix) {
                return stable >= 0.75 && quiet >= 0.55
            }
            return stable >= 1.75 && quiet >= 1.25
        }

        // Standalone browser/site open often precedes "...and search for X" or "...and open my messages".
        if browserOrSiteStarters.contains(q) {
            return stable >= 1.25 && quiet >= 0.90
        }

        // Completed multi-clause command ending in an explicit destination phrase.
        if q.hasSuffix("new tab") || q.hasSuffix("another tab") {
            return stable >= 0.85 && quiet >= 0.65
        }

        let wordCount = q.split(separator:" ").count
        if wordCount >= 6 {
            return stable >= 1.35 && quiet >= 1.00
        }
        return stable >= 0.95 && quiet >= 0.75
    }

    static func revision(_ words:String) -> String? {
        for prefix in ["actually, ","actually ","instead, ","instead "] where words.lowercased().hasPrefix(prefix) {
            let value = String(words.dropFirst(prefix.count)).trimmingCharacters(in:.whitespacesAndNewlines)
            if !value.isEmpty {return value}
        }
        return nil
    }
    static func decide(_ text:String,waiting:Bool)->Decision {
        let cleaned = cleanTranscript(text)
        var q = cleaned.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:".!?,;:"))
        while q.hasPrefix("please ") { q = String(q.dropFirst(7)).trimmingCharacters(in:.whitespaces) }
        while q.hasSuffix(" please") { q = String(q.dropLast(7)).trimmingCharacters(in:.whitespaces) }
        if ["cancel","cancel it","cancel that","never mind","nevermind","abort"].contains(q) {return .cancel}
        if abortCommands.contains(q) {return .stop}
        if waiting {return q == "confirm" ? .confirm : .repeatPrompt}
        if q.isEmpty || q == "confirm" {return .repeatPrompt}
        return .run(cleaned)
    }
}

/// Real-time incremental voice dictation parser & character-level diff patcher.
/// Streams literal speech straight into the focused field word-by-word (< 10 ms)
/// while automatically correcting Apple SpeechRecognizer partial-word revisions.
enum LiveDictation {
    struct Extraction: Equatable {
        let body:String
        let pressEnter:Bool
        let isSafeToStream:Bool
    }

    private static let literalArticleStarters:Set<String> = [
        "a","an","the","some","this","that","my","your","new"
    ]
    private static let taskyLiteralWords:Set<String> = [
        "and","then","in","into","on","onto","to","with","for","from","at",
        "about","after","before","until","so","that","which","if"
    ]
    private static let enterTails:[String] = [
        " and press enter"," and hit enter"," and press return"," and hit return",
        " press enter"," hit enter"," press return"," hit return"
    ]
    private static let trailingPartialEnter:[String] = [
        " and press"," and hit"," press"," hit"
    ]

    static func extract(from raw:String, isFinal:Bool = false) -> Extraction? {
        var input = VoiceTurn.cleanTranscript(raw)
        guard !input.isEmpty else {return nil}
        for prefix in ["could you please ","can you please ","would you ","could you ","can you ","please "] {
            if input.lowercased().hasPrefix(prefix) {
                input = String(input.dropFirst(prefix.count)).trimmingCharacters(in:.whitespaces)
                break
            }
        }
        let lower = input.lowercased()
        // Don't stream an unfinished reference to a visible passage or generative command as literal dictation.
        if VisualIntent.copyPrompt(input) {return nil}
        let matchedPrefix:String?
        let isVerbatimDictation:Bool
        if lower.hasPrefix("dictate ") {matchedPrefix = "dictate "; isVerbatimDictation = true}
        else if lower.hasPrefix("type ") {matchedPrefix = "type "; isVerbatimDictation = false}
        else if lower.hasPrefix("insert ") {matchedPrefix = "insert "; isVerbatimDictation = false}
        else {return nil}

        guard let prefix = matchedPrefix else {return nil}
        var body = String(input.dropFirst(prefix.count)).trimmingCharacters(in:.whitespaces)
        guard !body.isEmpty else {return nil}

        var pressEnter = false
        let trimmedNoPunct = body.trimmingCharacters(in:CharacterSet(charactersIn:".!?"))
        let lowNoPunct = trimmedNoPunct.lowercased()
        if let tail = enterTails.first(where:lowNoPunct.hasSuffix), trimmedNoPunct.count > tail.count {
            body = String(trimmedNoPunct.dropLast(tail.count)).trimmingCharacters(in:.whitespaces)
            pressEnter = true
        } else if !isFinal, let partial = trailingPartialEnter.first(where:lowNoPunct.hasSuffix), trimmedNoPunct.count > partial.count {
            // Don't stream a partial "and press..." tail while user is finishing "...and press enter".
            body = String(trimmedNoPunct.dropLast(partial.count)).trimmingCharacters(in:.whitespaces)
        }

        if !isVerbatimDictation {
            let unquoted = (body.hasPrefix("\"") && body.hasSuffix("\"")) || (body.hasPrefix("'") && body.hasSuffix("'"))
            if unquoted, body.count >= 2 {
                let inner = String(body.dropFirst().dropLast()).trimmingCharacters(in:.whitespaces)
                guard !inner.isEmpty else {return nil}
                body = inner
            } else {
                if body.rangeOfCharacter(from:CharacterSet(charactersIn:",;:!?")) != nil {return nil}
                let words = body.lowercased().split(whereSeparator:\.isWhitespace).map(String.init)
                guard let first = words.first else {return nil}
                if ["it","this","that","them"].contains(body.lowercased()) {return nil}
                if literalArticleStarters.contains(first) {return nil}
                if words.contains(where:{ taskyLiteralWords.contains($0) }) {return nil}
                if !isFinal && words.count < 2 && body.first != "\"" && body.first != "'" {
                    return Extraction(body:body, pressEnter:false, isSafeToStream:false)
                }
            }
        }

        // Convert spoken line breaks cleanly while preserving casing.
        if let regex = try? NSRegularExpression(pattern:#"(?i)\s*\b(?:new line|next line)\b\s*"#) {
            let range = NSRange(body.startIndex..., in:body)
            body = regex.stringByReplacingMatches(in:body, range:range, withTemplate:"\n")
        }

        return Extraction(body:body, pressEnter:pressEnter, isSafeToStream:true)
    }

    /// Minimal grapheme-cluster edit (backspaces + suffix) to transform `committed` into `target` live.
    static func diff(from committed:String, to target:String) -> (backspaces:Int, insert:String) {
        if committed == target {return (0, "")}
        let a = Array(committed)
        let b = Array(target)
        var common = 0
        let limit = min(a.count, b.count)
        while common < limit && a[common] == b[common] {
            common += 1
        }
        let backspaces = a.count - common
        let insert = String(b[common...])
        return (backspaces, insert)
    }
}
