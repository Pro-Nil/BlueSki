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
        if provider.usesGeminiLive {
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
@MainActor final class SpeculativeEngine {
    static let shared = SpeculativeEngine()

    private var prepTask:Task<Void,Never>?
    private var lastPartial = ""
    private var lastWarmAt:TimeInterval = 0
    private(set) var snapshot:SpeculativeSnapshot?
    private(set) var cancelCount = 0

    func cancel() {
        if prepTask != nil || snapshot != nil {
            cancelCount += 1
        }
        prepTask?.cancel()
        prepTask = nil
        lastPartial = ""
        snapshot = nil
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
        }
    }
}
