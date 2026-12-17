import Foundation

/// Per-application user note keyed by macOS bundle identifier.
/// Automatically injected into planner context ONLY when that bundle is active (and omitted in Private Session).
struct AppNote: Codable, Identifiable, Equatable {
    var bundleID: String
    var appName: String
    var note: String
    var updatedAt: TimeInterval
    var id: String { bundleID }
}

final class AppNotesStore: @unchecked Sendable {
    static let shared = AppNotesStore()

    private let lock = NSLock()
    private let fileURL: URL
    private var entries: [String: AppNote] = [:]

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.fileURL = support.appendingPathComponent("Blueski/app-notes.json")
        }
        load()
    }

    func allNotes() -> [AppNote] {
        lock.lock(); defer { lock.unlock() }
        return entries.values.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
    }

    func note(forBundleID bundleID: String?) -> String? {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        lock.lock(); defer { lock.unlock() }
        guard let item = entries[raw], !item.note.isEmpty else { return nil }
        return item.note
    }

    func save(bundleID: String, appName: String, note: String) {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        let cleaned = SecretRedactor.redact(note.trimmingCharacters(in: .whitespacesAndNewlines))
        let clipped = String(cleaned.prefix(500))
        lock.lock()
        if clipped.isEmpty {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = AppNote(
                bundleID: key,
                appName: appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? key : appName,
                note: clipped,
                updatedAt: Date().timeIntervalSince1970
            )
        }
        saveLocked()
        lock.unlock()
    }

    func remove(bundleID: String) {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        entries.removeValue(forKey: key)
        saveLocked()
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        entries.removeAll()
        saveLocked()
        lock.unlock()
    }

    /// Format a bounded prompt block for the active app's note. Returns empty string if none exists or in Private Session.
    func promptBlock(forBundleID bundleID: String?, privateSession: Bool) -> String {
        guard !privateSession, let text = note(forBundleID: bundleID) else { return "" }
        return "\nUser note for this app: \(text.prefix(400))"
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([AppNote].self, from: data) else { return }
        lock.lock()
        entries = Dictionary(list.map { ($0.bundleID.lowercased(), $0) }, uniquingKeysWith: { _, latest in latest })
        lock.unlock()
    }

    private func saveLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let list = entries.values.sorted { $0.bundleID < $1.bundleID }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

/// User-authored reusable workflow with optional `{param}` placeholders supplied at replay time (never persisted).
struct SavedRoutine: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var steps: [String]
    var createdAt: TimeInterval
    var runCount: Int

    /// Extract unique placeholder parameter names like `{query}` or `{folder}` in declaration order.
    var placeholders: [String] {
        var out: [String] = []
        guard let regex = try? NSRegularExpression(pattern: #"\{([a-zA-Z0-9_]+)\}"#) else { return [] }
        for step in steps {
            let ns = step as NSString
            for match in regex.matches(in: step, range: NSRange(location: 0, length: ns.length)) {
                let key = ns.substring(with: match.range(at: 1))
                if !out.contains(key) { out.append(key) }
            }
        }
        return out
    }
}

enum RoutineError: LocalizedError, Equatable {
    case emptyName
    case emptySteps
    case tooManySteps
    case missingParameter(String)
    case invalidStep(String)

    var errorDescription: String? {
        switch self {
        case .emptyName: return "Routine name is required."
        case .emptySteps: return "Routine has no steps."
        case .tooManySteps: return "Routines support at most 6 steps."
        case .missingParameter(let p): return "Routine requires value for {\(p)} (example: \(p)=value)."
        case .invalidStep(let s): return "Routine step couldn't be parsed safely: “\(s)”."
        }
    }
}

struct RoutineMatch {
    let routine: SavedRoutine
    let commands: [Command]
    let resolvedSteps: [String]
}

final class RoutineStore: @unchecked Sendable {
    static let shared = RoutineStore()

    private let lock = NSLock()
    private let fileURL: URL
    private var items: [SavedRoutine] = []

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.fileURL = support.appendingPathComponent("Blueski/routines.json")
        }
        load()
    }

    func allRoutines() -> [SavedRoutine] {
        lock.lock(); defer { lock.unlock() }
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    func save(name: String, steps: [String], existingID: String? = nil) throws -> SavedRoutine {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw RoutineError.emptyName }
        let cleanSteps = steps
            .map { SecretRedactor.redact($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
        guard !cleanSteps.isEmpty else { throw RoutineError.emptySteps }
        guard cleanSteps.count <= 6 else { throw RoutineError.tooManySteps }
        // Validate every non-parameterized step parses into a recognized Command (or uses valid `{param}` placeholders).
        for step in cleanSteps {
            let sample = step.replacingOccurrences(of: #"\{[a-zA-Z0-9_]+\}"#, with: "sample", options: .regularExpression)
            let parsed = Command.plan(sample, strictInstant: false)
            if parsed.isEmpty || parsed.contains(where: { if case .unknown = $0 { return true } else { return false } }) {
                throw RoutineError.invalidStep(step)
            }
        }

        lock.lock(); defer { lock.unlock() }
        let id = existingID ?? UUID().uuidString
        let now = Date().timeIntervalSince1970
        let routine: SavedRoutine
        if let idx = items.firstIndex(where: { $0.id == id || $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) {
            routine = SavedRoutine(id: items[idx].id, name: cleanName, steps: cleanSteps, createdAt: items[idx].createdAt, runCount: items[idx].runCount)
            items[idx] = routine
        } else {
            routine = SavedRoutine(id: id, name: cleanName, steps: cleanSteps, createdAt: now, runCount: 0)
            items.append(routine)
        }
        saveLocked()
        return routine
    }

    func remove(id: String) {
        lock.lock()
        items.removeAll { $0.id == id }
        saveLocked()
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        items.removeAll()
        saveLocked()
        lock.unlock()
    }

    /// Match a user request against saved routines (either `"run routine <name> [k=v ...]"` or exact `<name> [k=v ...]`).
    /// Never persists runtime parameter values to disk. Fails cleanly if any placeholder is missing or resolves to an unknown command.
    func resolve(input: String, currentHost: @autoclosure () -> String? = nil) throws -> RoutineMatch? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let low = trimmed.lowercased()
        let stripped: String
        let explicitPrefix: Bool
        if low.hasPrefix("run routine ") {
            stripped = String(trimmed.dropFirst("run routine ".count)).trimmingCharacters(in: .whitespaces)
            explicitPrefix = true
        } else if low.hasPrefix("routine ") {
            stripped = String(trimmed.dropFirst("routine ".count)).trimmingCharacters(in: .whitespaces)
            explicitPrefix = true
        } else {
            stripped = trimmed
            explicitPrefix = false
        }

        lock.lock()
        let snapshot = items
        lock.unlock()

        // Match longest routine name first so `"morning setup work"` doesn't shadow `"morning setup"`.
        let sorted = snapshot.sorted { $0.name.count > $1.name.count }
        for routine in sorted {
            let rLow = routine.name.lowercased()
            let sLow = stripped.lowercased()
            guard sLow == rLow || sLow.hasPrefix(rLow + " ") else { continue }
            let remainder = String(stripped.dropFirst(routine.name.count)).trimmingCharacters(in: .whitespaces)
            // Without explicit "run routine" prefix, require exact match unless routine has placeholders.
            if !explicitPrefix && !remainder.isEmpty && routine.placeholders.isEmpty { continue }

            let params = Self.parseParams(remainder, expectedKeys: routine.placeholders)
            let resolved = try Self.expand(routine: routine, params: params, currentHost: currentHost())
            recordHit(id: routine.id)
            return resolved
        }
        return nil
    }

    private func recordHit(id: String) {
        lock.lock()
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].runCount += 1
            saveLocked()
        }
        lock.unlock()
    }

    static func parseParams(_ raw: String, expectedKeys: [String]) -> [String: String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }
        var map: [String: String] = [:]
        // Parse key=value tokens (supporting quoted values like query="hello world").
        let pattern = #"([a-zA-Z0-9_]+)=(?:"([^"]*)"|'([^']*)'|(\S+))"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = trimmed as NSString
            for m in regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
                let k = ns.substring(with: m.range(at: 1))
                for group in 2...4 where m.range(at: group).location != NSNotFound {
                    map[k] = ns.substring(with: m.range(at: group))
                    break
                }
            }
        }
        // Convenience: if routine takes exactly 1 placeholder and user wrote `"run routine lookup Swift concurrency"` without `key=`.
        if map.isEmpty && expectedKeys.count == 1 {
            map[expectedKeys[0]] = trimmed
        }
        return map
    }

    static func expand(routine: SavedRoutine, params: [String: String], currentHost: String? = nil) throws -> RoutineMatch {
        let paramMap = Dictionary(params.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, latest in latest })
        let placeholderRegex = try? NSRegularExpression(pattern: #"\{([a-zA-Z0-9_]+)\}"#)
        var resolvedSteps: [String] = []
        var commands: [Command] = []
        for rawStep in routine.steps {
            var step = ""
            if let regex = placeholderRegex {
                let ns = rawStep as NSString
                let matches = regex.matches(in: rawStep, range: NSRange(location: 0, length: ns.length))
                var cursor = 0
                for match in matches {
                    if match.range.location > cursor {
                        step += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    }
                    let key = ns.substring(with: match.range(at: 1))
                    guard let val = paramMap[key.lowercased()]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else {
                        throw RoutineError.missingParameter(key)
                    }
                    // Strip control newlines so parameters can't smuggle multi-line command injections.
                    // Single-pass substitution prevents recursive re-expansion if a value contains `{other}`.
                    let safeVal = val.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
                    step += safeVal
                    cursor = match.range.location + match.range.length
                }
                if cursor < ns.length {
                    step += ns.substring(from: cursor)
                }
            } else {
                step = rawStep
            }
            let parsed = Command.plan(step, currentHost: currentHost, strictInstant: false)
            guard !parsed.isEmpty, !parsed.contains(where: { if case .unknown = $0 { return true } else { return false } }) else {
                throw RoutineError.invalidStep(step)
            }
            resolvedSteps.append(step)
            commands.append(contentsOf: parsed)
        }
        guard commands.count <= 6 else { throw RoutineError.tooManySteps }
        return RoutineMatch(routine: routine, commands: commands, resolvedSteps: resolvedSteps)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([SavedRoutine].self, from: data) else { return }
        lock.lock()
        items = list
        lock.unlock()
    }

    private func saveLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
