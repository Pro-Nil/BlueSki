import CoreGraphics
import Foundation

/// Parsed unit emitted line-by-line during ultra-fast streaming command execution.
enum FastStreamItem: Equatable {
    case command(Decision)
    case inspect(InspectRegion)
    case sleepMs(Int)
    case confirm(String)
    case say(String)
    case done(String)
    case noop
}

/// Skydive / Mainplane compact line-oriented action protocol + prompt + parser.
/// Enables models with reasoning disabled to stream 1 short command per line (`move X,Y`, `click`,
/// `type ...`, `scroll down 300`, `sleep 120`, `confirm ...`, `ink ...`, `done`) for immediate dispatch.
enum FastActionDSL {
    static let allLoopActions: [String] = [
        "move", "click", "click_xy", "click_pointer",
        "double_click_xy", "double_click_pointer",
        "right_click_xy", "right_click_pointer",
        "drag", "type", "key", "scroll",
        "open", "visit", "search", "wait", "inspect",
        "annotate_box", "annotate_circle", "annotate_line", "annotate_label",
        "done", "answer"
    ]

    static let systemPrompt: String = """
    You are Blueski, a low-latency macOS desktop control loop.
    You receive live changed window frames (0..1000 window coordinates, 0,0 top-left, with 0..1000 coordinate grid lines & cyan [ID] control badges when annotated) plus incremental user speech/text chunks and Numbered controls.
    Respond ONLY with ultra-short command lines (one command per line, NO markdown fences, NO explanations unless using `say` or `done`):
    - `move X,Y` (or `move +DX,-DY`) — move pointer smoothly in normalized window coordinates (0..1000)
    - `click` — left click at current pointer; or `click X,Y`; or `click <ID>`
    - `double X,Y` (or `double`) — double-click
    - `right X,Y` (or `right`) — right-click
    - `drag X1,Y1->X2,Y2` (optional `|shift`, `|alt`, `|cmd`)
    - `type <single line text>` (or `text <single line text>`) — type verbatim text
    - `key <chord>` — e.g. `key enter`, `key cmd+f`, `key tab`, `key escape`, `key down`
    - `scroll up` / `scroll down` / `scroll down 350`
    - `open <AppName>` / `visit <https://...>` / `search <query>`
    - `inspect X,Y,W,H` — zoom into an HD crop of normalized region X,Y,W,H when text/icons are small
    - `sleep <ms>` — brief settle pause in ms (e.g. `sleep 120`)
    - `confirm <question>` — ask the user before any irreversible, payment, delete, or message-send action
    - `ink box x,y,w,h|label` / `ink circle x,y,r|label` / `ink label x,y|text`
    - `say <short status>` — optional concise status/spoken note while working
    - `done <short completion summary>` — goal finished cleanly
    - `noop` — emit alone when monitoring partial speech/waiting for the screen with nothing to act on yet
    Act as soon as an intent is unambiguous. Never repeat a click endlessly if the screen already changed or failed safely. Never narrate before commands.
    """

    static func parseLine(_ raw: String, allowedActions: Set<String> = Set(allLoopActions)) -> FastStreamItem? {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return .noop }
        if line.hasPrefix("```") { return .noop }
        if line.hasPrefix("- ") || line.hasPrefix("* ") {
            line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        if line.isEmpty { return .noop }
        let low = line.lowercased()
        if ["noop", "idle", "nothing", "wait_frame", ".", "..."].contains(low) {
            return .noop
        }

        // Split verb + rest at first whitespace
        let verb: String
        let argRaw: String
        if let spaceIdx = line.firstIndex(where: { $0.isWhitespace }) {
            verb = String(line[..<spaceIdx]).lowercased()
            argRaw = String(line[spaceIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            verb = low
            argRaw = ""
        }

        switch verb {
        case "move", "mv", "hover":
            guard allowedActions.contains("move") || allowedActions.contains("point") else { return nil }
            if let rel = RelativeMove.parse(argRaw) {
                return .command(Decision(action: "move", argument: "\(rel.dx >= 0 ? "+" : "")\(rel.dx),\(rel.dy >= 0 ? "+" : "")\(rel.dy)"))
            }
            guard let pt = NormalizedPoint.parse(argRaw) else { return nil }
            return .command(Decision(action: "move", argument: pt.formatted))

        case "inspect":
            guard allowedActions.contains("inspect"), let region = InspectRegion.parse(argRaw) else { return nil }
            return .inspect(region)

        case "click", "clk":
            if argRaw.isEmpty {
                guard allowedActions.contains("click_pointer") || allowedActions.contains("click") else { return nil }
                return .command(Decision(action: "click_pointer", argument: "here"))
            }
            if let id = Int(argRaw), id > 0 {
                guard allowedActions.contains("click") else { return nil }
                return .command(Decision(action: "click", argument: String(id)))
            }
            if let pt = NormalizedPoint.parse(argRaw) {
                guard allowedActions.contains("click_xy") || allowedActions.contains("click") else { return nil }
                return .command(Decision(action: "click_xy", argument: pt.formatted))
            }
            return nil

        case "double", "double_click", "double_click_xy", "dblclick":
            if argRaw.isEmpty {
                guard allowedActions.contains("double_click_pointer") || allowedActions.contains("double_click_xy") else { return nil }
                return .command(Decision(action: "double_click_pointer", argument: "here"))
            }
            guard let pt = NormalizedPoint.parse(argRaw) else { return nil }
            return .command(Decision(action: "double_click_xy", argument: pt.formatted))

        case "right", "right_click", "right_click_xy", "rclick":
            if argRaw.isEmpty {
                guard allowedActions.contains("right_click_pointer") || allowedActions.contains("right_click_xy") else { return nil }
                return .command(Decision(action: "right_click_pointer", argument: "here"))
            }
            guard let pt = NormalizedPoint.parse(argRaw) else { return nil }
            return .command(Decision(action: "right_click_xy", argument: pt.formatted))

        case "drag":
            guard allowedActions.contains("drag"), Command.parseDragSpec(argRaw) != nil else { return nil }
            return .command(Decision(action: "drag", argument: argRaw))

        case "type", "text":
            guard allowedActions.contains("type"), let clean = unquoteTextArg(argRaw),
                  !clean.isEmpty, clean.count <= 1200 else { return nil }
            return .command(Decision(action: "type", argument: clean))

        case "key", "press", "shortcut":
            guard allowedActions.contains("key"), let chord = Shortcut.parse(argRaw) else { return nil }
            return .command(Decision(action: "key", argument: chord.name))

        case "scroll":
            guard allowedActions.contains("scroll") else { return nil }
            let clean = parseScrollArg(argRaw)
            guard let clean else { return nil }
            return .command(Decision(action: "scroll", argument: clean))

        case "open":
            guard allowedActions.contains("open"), !argRaw.isEmpty, argRaw.count <= 80,
                  !argRaw.contains("/"), !argRaw.contains(":") else { return nil }
            return .command(Decision(action: "open", argument: argRaw))

        case "visit":
            guard allowedActions.contains("visit"), let url = Visit.validateHTTPS(argRaw) else { return nil }
            return .command(Decision(action: "visit", argument: url.absoluteString))

        case "search":
            guard allowedActions.contains("search"), !argRaw.isEmpty, argRaw.count <= 250 else { return nil }
            return .command(Decision(action: "search", argument: argRaw))

        case "sleep", "wait":
            if argRaw.isEmpty { return .sleepMs(200) }
            let trimmed = argRaw.lowercased().replacingOccurrences(of: "@", with: "")
            if trimmed.hasSuffix("ms"), let ms = Int(trimmed.dropLast(2).trimmingCharacters(in: .whitespaces)) {
                return .sleepMs(max(20, min(3000, ms)))
            }
            if trimmed.hasSuffix("s"), let secs = Double(trimmed.dropLast(1).trimmingCharacters(in: .whitespaces)) {
                return .sleepMs(max(20, min(3000, Int((secs * 1000.0).rounded()))))
            }
            if let num = Int(trimmed) {
                // Distinguish Skydive timestamps (>= 1_000_000_000), small second counts (1..3 for wait), or ms
                if num >= 1_000_000_000 {
                    return .noop
                }
                if verb == "wait" && (1...3).contains(num) {
                    return .sleepMs(num * 1000)
                }
                return .sleepMs(max(20, min(3000, num)))
            }
            return nil

        case "confirm":
            guard !argRaw.isEmpty else { return nil }
            return .confirm(argRaw)

        case "ink", "point", "annotate_box", "annotate_circle", "annotate_line", "annotate_label":
            return parseInkCommand(verb: verb, argRaw: argRaw, allowedActions: allowedActions)

        case "say", "reply", "status":
            guard !argRaw.isEmpty else { return .noop }
            return .say(unquoteTextArg(argRaw) ?? argRaw)

        case "done", "answer", "finish", "clarify":
            return .done(unquoteTextArg(argRaw) ?? argRaw)

        default:
            return nil
        }
    }

    private static func unquoteTextArg(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.count >= 2 && ((s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'"))) {
            s = String(s.dropFirst().dropLast())
            s = s.replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
                .replacingOccurrences(of: "\\\"", with: "\"")
        }
        return s
    }

    private static func parseScrollArg(_ raw: String) -> String? {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if lower == "up" || lower == "down" { return lower }
        let parts = lower.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        if parts.count == 2 && (parts[0] == "up" || parts[0] == "down"),
           let px = Int(parts[1]), (1...3000).contains(px) {
            return "\(parts[0]) \(px)"
        }
        // Optional dx,dy pixel scroll from Skydive style (`scroll 0,-240` or `scroll -300`)
        if parts.count == 1, let dy = Int(parts[0]), dy != 0 {
            let dir = dy < 0 ? "up" : "down"
            return "\(dir) \(min(3000, abs(dy)))"
        }
        if parts.count == 2, let _ = Int(parts[0]), let dy = Int(parts[1]), dy != 0 {
            let dir = dy < 0 ? "up" : "down"
            return "\(dir) \(min(3000, abs(dy)))"
        }
        // `scroll X,Y up|down [px]`
        if parts.count >= 3, ["up", "down"].contains(parts[2]) {
            if parts.count >= 4, let px = Int(parts[3]), (1...3000).contains(px) {
                return "\(parts[2]) \(px)"
            }
            return parts[2]
        }
        return nil
    }

    private static func parseInkCommand(verb: String, argRaw: String, allowedActions: Set<String>) -> FastStreamItem? {
        if verb == "point" {
            if let n = Int(argRaw), n > 0, allowedActions.contains("point") {
                return .command(Decision(action: "point", argument: String(n)))
            }
            if let pt = NormalizedPoint.parse(argRaw), allowedActions.contains("annotate_circle") {
                return .command(Decision(action: "annotate_circle", argument: "\(pt.x),\(pt.y),45|Target"))
            }
            return nil
        }
        if verb != "ink" {
            guard allowedActions.contains(verb), !argRaw.isEmpty else { return nil }
            return .command(Decision(action: verb, argument: argRaw))
        }
        guard let sp = argRaw.firstIndex(where: { $0.isWhitespace }) else { return nil }
        let kind = String(argRaw[..<sp]).lowercased()
        let spec = String(argRaw[sp...]).trimmingCharacters(in: .whitespaces)
        switch kind {
        case "box": return .command(Decision(action: "annotate_box", argument: spec))
        case "circle": return .command(Decision(action: "annotate_circle", argument: spec))
        case "line": return .command(Decision(action: "annotate_line", argument: spec))
        case "label": return .command(Decision(action: "annotate_label", argument: spec))
        default: return nil
        }
    }
}

/// Incremental streaming parser that emits each validated `FastStreamItem`
/// the exact millisecond its trailing `\n` arrives over an SSE or WebSocket token stream.
struct StreamingLineActionExtractor {
    enum Format {
        case undecided
        case lineDSL
        case jsonFallback
    }

    let allowedActions: Set<String>
    private var lineBuffer = ""
    private(set) var fullText = ""
    private(set) var format: Format = .undecided
    private(set) var emittedCount = 0

    init(allowedActions: [String] = FastActionDSL.allLoopActions) {
        self.allowedActions = Set(allowedActions)
    }

    /// Feed incremental delta tokens. Returns complete parsed items in arrival order.
    mutating func feed(_ delta: String) -> [FastStreamItem] {
        guard !delta.isEmpty else { return [] }
        fullText.append(delta)
        if format == .undecided {
            let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("```json") {
                format = .jsonFallback
                return []
            } else if !trimmed.isEmpty {
                format = .lineDSL
            }
        }
        guard format == .lineDSL else { return [] }

        lineBuffer.append(delta)
        var ready: [FastStreamItem] = []
        while let nl = lineBuffer.firstIndex(of: "\n") {
            let line = String(lineBuffer[..<nl])
            lineBuffer.removeSubrange(...nl)
            if let item = FastActionDSL.parseLine(line, allowedActions: allowedActions) {
                if item != .noop { emittedCount += 1 }
                ready.append(item)
            }
        }
        return ready
    }

    /// Flush trailing incomplete line at stream end, or fall back cleanly if JSON was returned.
    mutating func finish() -> [FastStreamItem] {
        if format == .jsonFallback {
            if let batch = try? ModelConfig.parseBatch(text: fullText, actions: Array(allowedActions)) {
                return batch.steps.map { step in
                    if step.action == "done" || step.action == "answer" || step.action == "clarify" {
                        return .done(step.argument)
                    }
                    return .command(step)
                }
            }
            return []
        }
        let remainder = lineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        lineBuffer = ""
        guard !remainder.isEmpty,
              let item = FastActionDSL.parseLine(remainder, allowedActions: allowedActions) else {
            return []
        }
        if item != .noop { emittedCount += 1 }
        return [item]
    }
}

/// Computes non-duplicated incremental speech chunks while live STT updates arrive,
/// letting the continuous loop act mid-sentence without re-sending already consumed prefixes.
struct SpeechChunkDelta: Equatable, Sendable {
    private(set) var consumedTranscript = ""

    mutating func reset() {
        consumedTranscript = ""
    }

    mutating func markConsumed(_ fullTranscript: String) {
        consumedTranscript = Self.normalize(fullTranscript)
    }

    /// Returns the unconsumed new delta if enough actionable text has stabilized, or `nil`.
    mutating func nextChunk(from currentRaw: String, forceFlush: Bool = false) -> String? {
        let current = Self.normalize(currentRaw)
        guard !current.isEmpty else { return nil }

        let prevWords = consumedTranscript.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let curWords = current.split(whereSeparator: { $0.isWhitespace }).map(String.init)

        // Find longest matching word prefix in case STT corrected an earlier trailing word.
        var matchCount = 0
        while matchCount < prevWords.count && matchCount < curWords.count &&
              prevWords[matchCount].lowercased() == curWords[matchCount].lowercased() {
            matchCount += 1
        }
        guard matchCount < curWords.count else { return nil }

        let deltaWords = curWords.dropFirst(matchCount)
        let deltaText = deltaWords.joined(separator: " ")

        if forceFlush {
            consumedTranscript = current
            return deltaText
        }

        // Emit mid-sentence once we have either punctuation ('.', '!', '?', ',') OR >= 3 new words
        // OR an unambiguous standalone abort / two-word scroll direction cue (never bare "click",
        // which would misfire on "Click the blue button"!).
        let hasBoundaryPunct = deltaText.contains(where: { ".!?,;".contains($0) })
        let lowerDelta = deltaText.lowercased()
        let isImmediateCue = ["stop", "cancel", "scroll up", "scroll down"].contains(lowerDelta)
        guard hasBoundaryPunct || deltaWords.count >= 3 || isImmediateCue else {
            return nil
        }

        consumedTranscript = current
        return deltaText
    }

    private static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}
