import AVFoundation
import CoreMedia
import Foundation
import SoundAnalysis

struct SoundTriggerRule: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var soundIdentifier: String
    var actionPrompt: String
    var minConfidence: Double = 0.65
    var cooldownSeconds: Double = 4.0
    var enabled: Bool = true
}

/// Dynamic catalog backed directly by Apple's on-device SoundAnalysis classifier (`knownClassifications`, 303+ classes).
/// Zero hardcoded sound lists or action mappings.
enum SoundTriggerCatalog {
    private static let lock = NSLock()
    private static var cached: [String]?

    static func allIdentifiers() -> [String] {
        if let existing = lock.withLock({ cached }) { return existing }
        let loaded: [String] = (try? SNClassifySoundRequest(classifierIdentifier: .version1).knownClassifications.sorted()) ?? []
        lock.withLock { cached = loaded }
        return loaded
    }

    static func displayName(for identifier: String) -> String {
        identifier
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static let stopwords: Set<String> = [
        "a", "an", "the", "my", "your", "i", "me", "we", "you", "he", "she", "it",
        "make", "makes", "making", "do", "does", "give", "play", "sound", "sounds",
        "hear", "heard", "there", "is", "are", "of", "on", "in", "at", "to", "for", "with"
    ]

    /// Match a natural-language trigger phrase dynamically against any classifier label using token/stem overlap.
    static func matchIdentifier(in phrase: String, catalog: [String] = allIdentifiers()) -> String? {
        let userTokens = phrase.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { !$0.isEmpty && !stopwords.contains($0) }
        guard !userTokens.isEmpty else { return nil }

        var bestID: String?
        var bestScore: Double = 0
        var bestCoverage: Double = 0

        for id in catalog {
            let classTokens = id.lowercased().split(separator: "_").map(String.init)
            guard !classTokens.isEmpty else { continue }
            var matched = 0.0
            var matchedUserIndices = Set<Int>()
            for cTok in classTokens {
                var tokScore = 0.0
                var bestUserIdx: Int?
                for (uIdx, uTok) in userTokens.enumerated() {
                    let s: Double
                    if uTok == cTok {
                        s = 1.0
                    } else if min(uTok.count, cTok.count) >= 3 && (cTok.hasPrefix(uTok) || uTok.hasPrefix(cTok)) {
                        let ratio = Double(min(uTok.count, cTok.count)) / Double(max(uTok.count, cTok.count))
                        s = 0.72 + 0.23 * ratio
                    } else if min(uTok.count, cTok.count) >= 4 {
                        let common = zip(uTok, cTok).prefix(while: { $0 == $1 }).count
                        let shortLen = min(uTok.count, cTok.count)
                        if common >= 4 && Double(common) / Double(shortLen) >= 0.75 {
                            let ratio = Double(common) / Double(max(uTok.count, cTok.count))
                            s = 0.70 + 0.25 * ratio
                        } else {
                            s = 0.0
                        }
                    } else {
                        s = 0.0
                    }
                    if s > tokScore {
                        tokScore = s
                        bestUserIdx = uIdx
                    }
                }
                if tokScore > 0, let idx = bestUserIdx {
                    matchedUserIndices.insert(idx)
                }
                matched += tokScore
            }
            guard matched >= 0.80 else { continue }
            let coverage = matched / Double(classTokens.count)
            let userRatio = Double(matchedUserIndices.count) / Double(userTokens.count)
            guard coverage >= 0.55 && userRatio >= 0.50 else { continue }
            // Prioritize full-label coverage so "whistle" picks "whistling" (1/1) over "train_whistle" (1/2),
            // while "train whistle" picks "train_whistle" (2/2) cleanly.
            let score = matched * 0.5 + coverage * 1.5
            if score > bestScore || (abs(score - bestScore) < 0.001 && coverage > bestCoverage) {
                bestScore = score
                bestCoverage = coverage
                bestID = id
            }
        }
        return bestID
    }
}

/// Structural parser for natural-language sound-trigger rules ("Whenever I <sound>, <any instruction>").
enum SoundTriggerParser {
    enum Intent: Equatable {
        case add(soundIdentifier: String, actionPrompt: String)
        case disable
        case clear
    }

    private static let leadPrefixes = [
        "whenever you hear ", "when you hear ", "every time you hear ", "anytime you hear ",
        "whenever i ", "when i ", "every time i ", "anytime i ",
        "whenever there is ", "when there is ", "whenever someone ", "when someone "
    ]

    private static let actionSeparators = [
        " you've to ", " you’ve to ", " you have to ", " you should ", " you need to ", " you must ",
        " then ", " please ", " always ", ", ", ": ", " - ", " — "
    ]

    static func parse(_ raw: String, catalog: [String] = SoundTriggerCatalog.allIdentifiers()) -> Intent? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))

        if ["clear sound triggers", "delete all sound triggers", "remove all sound triggers"].contains(lower) {
            return .clear
        }
        if ["stop sound triggers", "disable sound triggers", "turn off sound triggers"].contains(lower) {
            return .disable
        }

        guard let prefix = leadPrefixes.first(where: { lower.hasPrefix($0) }) else { return nil }
        let remainderStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
        let remainder = String(trimmed[remainderStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let remLower = remainder.lowercased()

        var bestRange: Range<String.Index>?
        for sep in actionSeparators {
            if let r = remLower.range(of: sep) {
                if bestRange == nil || r.lowerBound < bestRange!.lowerBound {
                    bestRange = r
                }
            }
        }
        guard let splitRange = bestRange else { return nil }
        let soundClause = String(remainder[..<splitRange.lowerBound]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:")))
        var actionClause = String(remainder[splitRange.upperBound...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:")))
        if actionClause.lowercased().hasPrefix("to ") && actionClause.count > 3 {
            actionClause = String(actionClause.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !soundClause.isEmpty, actionClause.count >= 2 else { return nil }
        guard let matchedID = SoundTriggerCatalog.matchIdentifier(in: soundClause, catalog: catalog) else {
            return nil
        }
        return .add(soundIdentifier: matchedID, actionPrompt: actionClause)
    }
}

@MainActor final class SoundTriggerStore: ObservableObject {
    static let shared = SoundTriggerStore()
    static let enabledKey = "soundTriggersEnabled"

    @Published var rules: [SoundTriggerRule] = []
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        }
    }

    private let fileURL: URL

    init(storageURL: URL? = nil) {
        self.enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSup.appendingPathComponent("Blueski/sound_triggers.json")
        }
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([SoundTriggerRule].self, from: data) else {
            rules = []
            return
        }
        rules = decoded
    }

    private func save() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(rules) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    @discardableResult
    func add(soundIdentifier: String, actionPrompt: String, minConfidence: Double = 0.65, cooldownSeconds: Double = 4.0) -> SoundTriggerRule {
        let cleanAction = actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = SoundTriggerRule(
            soundIdentifier: soundIdentifier,
            actionPrompt: cleanAction,
            minConfidence: min(0.98, max(0.30, minConfidence)),
            cooldownSeconds: min(60.0, max(1.0, cooldownSeconds)),
            enabled: true
        )
        rules.append(rule)
        save()
        return rule
    }

    func remove(id: UUID) {
        rules.removeAll { $0.id == id }
        save()
    }

    func setRuleEnabled(id: UUID, enabled: Bool) {
        guard let idx = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[idx].enabled = enabled
        save()
    }

    func clearAll() {
        rules.removeAll()
        save()
    }
}

/// Low-latency on-device ambient sound trigger monitor powered by Apple's `SoundAnalysis` framework.
/// Runs 100% locally (zero audio uploaded while waiting for triggers) and coexists safely with push-to-talk.
@MainActor final class SoundTriggerMonitor: NSObject, ObservableObject {
    static let shared = SoundTriggerMonitor()

    @Published private(set) var running = false
    @Published private(set) var lastHeardID = ""
    @Published private(set) var lastHeardConfidence: Double = 0
    @Published private(set) var statusMessage = ""

    private let engine = AVAudioEngine()
    private var analyzer: SNAudioStreamAnalyzer?
    private let analysisQueue = DispatchQueue(label: "local.blueski.soundtriggers")
    private var tapped = false
    private var lastFiredAt: [UUID: TimeInterval] = [:]
    private weak var session: Session?
    private var observerProxy: ObserverProxy?

    private final class ObserverProxy: NSObject, SNResultsObserving, @unchecked Sendable {
        let onResult: ([(String, Double)]) -> Void
        let onError: (String) -> Void
        init(onResult: @escaping ([(String, Double)]) -> Void, onError: @escaping (String) -> Void) {
            self.onResult = onResult
            self.onError = onError
        }
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let res = result as? SNClassificationResult else { return }
            let top = res.classifications.prefix(8).map { ($0.identifier, $0.confidence) }
            onResult(top)
        }
        func request(_ request: SNRequest, didFailWithError error: Error) {
            onError(error.localizedDescription)
        }
    }

    func attach(session: Session) {
        self.session = session
    }

    func syncWithPreferences() {
        let store = SoundTriggerStore.shared
        if store.enabled && !store.rules.filter(\.enabled).isEmpty {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard !running else { return }
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        guard micStatus == .authorized else {
            if micStatus == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    Task { @MainActor [weak self] in
                        if granted {
                            self?.start()
                        } else {
                            self?.statusMessage = "Microphone permission needed for sound triggers."
                        }
                    }
                }
            } else {
                statusMessage = "Allow Microphone in System Settings → Privacy & Security."
            }
            return
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            statusMessage = "No microphone input available."
            return
        }

        do {
            let req = try SNClassifySoundRequest(classifierIdentifier: .version1)
            // Tight window + high overlap gives ~110 ms on-device classification cadence.
            req.windowDuration = CMTimeMakeWithSeconds(0.75, preferredTimescale: 48_000)
            req.overlapFactor = 0.85

            let streamAnalyzer = SNAudioStreamAnalyzer(format: format)
            let proxy = ObserverProxy(
                onResult: { [weak self] items in
                    guard let self else { return }
                    Task { @MainActor [weak self] in
                        self?.handleClassifications(items)
                    }
                },
                onError: { [weak self] errMsg in
                    Task { @MainActor [weak self] in
                        self?.statusMessage = "Sound analysis error: \(errMsg)"
                        self?.stop()
                    }
                }
            )
            try streamAnalyzer.add(req, withObserver: proxy)
            analyzer = streamAnalyzer
            observerProxy = proxy

            if tapped {
                input.removeTap(onBus: 0)
                tapped = false
            }
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, when in
                guard let self else { return }
                let samplePos = when.sampleTime
                self.analysisQueue.async {
                    streamAnalyzer.analyze(buffer, atAudioFramePosition: samplePos)
                }
            }
            tapped = true
            engine.prepare()
            try engine.start()
            running = true
            statusMessage = "Listening on-device for sound triggers."
        } catch {
            stop()
            statusMessage = "Couldn't start sound triggers: \(error.localizedDescription)"
        }
    }

    func stop() {
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
        if engine.isRunning {
            engine.stop()
        }
        analyzer?.removeAllRequests()
        analyzer = nil
        observerProxy = nil
        running = false
    }

    private func handleClassifications(_ items: [(String, Double)]) {
        guard running else { return }
        if let top = items.first, top.1 >= 0.25 {
            lastHeardID = top.0
            lastHeardConfidence = top.1
        }
        guard let session else { return }
        guard !session.busy, !session.handsFree, !session.speaking, !session.privateSession, session.pending == nil, !session.settingsOpen else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let activeRules = SoundTriggerStore.shared.rules.filter(\.enabled)
        guard !activeRules.isEmpty else { return }

        let scores = Dictionary(uniqueKeysWithValues: items)
        for rule in activeRules {
            guard let conf = scores[rule.soundIdentifier], conf >= rule.minConfidence else { continue }
            if let last = lastFiredAt[rule.id], now - last < rule.cooldownSeconds { continue }
            lastFiredAt[rule.id] = now
            let label = SoundTriggerCatalog.displayName(for: rule.soundIdentifier)
            statusMessage = "Triggered: \(label) (\(Int((conf * 100).rounded()))%)"
            session.status = "Sound trigger · \(label) → running…"
            session.toastVisible = true
            session.submit(rule.actionPrompt)
            break
        }
    }
}
