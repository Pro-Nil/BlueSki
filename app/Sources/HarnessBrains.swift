import AppKit
import Foundation
import CoreGraphics
import Darwin

/// Read-only capabilities probed from each installed CLI's local `--help` output (zero network/auth).
struct CLICapabilities: Equatable, Sendable {
    var supportsACP: Bool = true
    var supportsACPStdio: Bool = true
    var supportsACPIncludeDefaultCustomizations: Bool = true
    var supportsACPDisableTelemetry: Bool = true
    var supportsStreamJSON: Bool = true
    var supportsIncludePartialMessages: Bool = true
    var supportsEffort: Bool = true
    var supportsDisableSlashCommands: Bool = true
    var supportsStrictMCPConfig: Bool = true
    var supportsNoSessionPersistence: Bool = true
    var supportsTools: Bool = true
    var supportsAppServer: Bool = true
    var supportsAppServerStdio: Bool = true
    var supportsExec: Bool = true
    var supportsExecIgnoreUserConfig: Bool = true
    var supportsExecEphemeral: Bool = true
    var supportsExecOutputSchema: Bool = true

    static func parse(backend: Backend, helpText: String, subcommandHelpText: String = "") -> CLICapabilities {
        var caps = CLICapabilities()
        let h = helpText.lowercased()
        let sub = subcommandHelpText.lowercased()
        func hasToken(_ text: String, _ token: String) -> Bool {
            text.contains(token.lowercased())
        }
        func hasSubcommand(_ text: String, _ name: String) -> Bool {
            let escaped = NSRegularExpression.escapedPattern(for: name)
            return text.range(of: "(?m)^\\s+\(escaped)\\b", options: .regularExpression) != nil
        }

        switch backend {
        case .antigravity:
            caps.supportsACP = hasSubcommand(h, "acp")
            caps.supportsACPStdio = caps.supportsACP && (sub.isEmpty || hasToken(sub, "--stdio"))
            caps.supportsACPIncludeDefaultCustomizations = caps.supportsACP && (sub.isEmpty || hasToken(sub, "--include-default-customizations"))
            caps.supportsACPDisableTelemetry = caps.supportsACP && (sub.isEmpty || hasToken(sub, "--disable-telemetry"))
            caps.supportsStreamJSON = hasToken(h, "--input-format") && hasToken(h, "--output-format") && hasToken(h, "stream-json")
            caps.supportsEffort = hasToken(h, "--effort")
            caps.supportsDisableSlashCommands = hasToken(h, "--disable-slash-commands")
        case .claudeCode:
            caps.supportsStreamJSON = hasToken(h, "--input-format") && hasToken(h, "--output-format") && hasToken(h, "stream-json")
            caps.supportsIncludePartialMessages = hasToken(h, "--include-partial-messages")
            caps.supportsEffort = hasToken(h, "--effort")
            caps.supportsDisableSlashCommands = hasToken(h, "--disable-slash-commands")
            caps.supportsStrictMCPConfig = hasToken(h, "--strict-mcp-config")
            caps.supportsNoSessionPersistence = hasToken(h, "--no-session-persistence")
            caps.supportsTools = hasToken(h, "--tools")
        case .codexCLI:
            caps.supportsAppServer = hasSubcommand(h, "app-server")
            caps.supportsAppServerStdio = caps.supportsAppServer && (sub.isEmpty || hasToken(sub, "--stdio"))
            caps.supportsExec = hasSubcommand(h, "exec")
            // `exec --help` may be passed in `subcommandHelpText` when probing exec specifically.
            let execText = sub.isEmpty ? h : sub
            caps.supportsExecIgnoreUserConfig = hasToken(execText, "--ignore-user-config")
            caps.supportsExecEphemeral = hasToken(execText, "--ephemeral")
            caps.supportsExecOutputSchema = hasToken(execText, "--output-schema")
        default:
            break
        }
        return caps
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: (mtime: Date?, caps: CLICapabilities)] = [:]

    static func invalidateCache() {
        cacheLock.withLock { cache.removeAll() }
    }

    /// Run a local read-only `--help` command with concurrent pipe draining and hard timeout (zero network/auth).
    static func probeText(executable: String, args: [String], timeout: TimeInterval = 2.5) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = HarnessRuntime.cleanSubprocessEnvironment(scrubAPIKeys: true)
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }
        guard (try? proc.run()) != nil else { return "" }

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var out = Data()
            var err = Data()
        }
        let box = Box()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = outPipe.fileHandleForReading.readDataToEndOfFile()
            box.lock.withLock { box.out = d }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = errPipe.fileHandleForReading.readDataToEndOfFile()
            box.lock.withLock { box.err = d }
            group.leave()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            let pid = proc.processIdentifier
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                if proc.isRunning && pid > 0 { kill(pid, SIGKILL) }
            }
            return ""
        }
        _ = group.wait(timeout: .now() + 0.5)
        let (outData, errData) = box.lock.withLock { (box.out, box.err) }
        let outStr = String(data: outData, encoding: .utf8) ?? ""
        let errStr = String(data: errData, encoding: .utf8) ?? ""
        return outStr.isEmpty ? errStr : (errStr.isEmpty ? outStr : outStr + "\n" + errStr)
    }

    static func resolve(executable: String, backend: Backend) -> CLICapabilities {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: executable)[.modificationDate]) as? Date
        let key = "\(backend.rawValue):\(executable)"
        if let hit = cacheLock.withLock({ cache[key] }), hit.mtime == mtime {
            return hit.caps
        }
        let topHelp = probeText(executable: executable, args: ["--help"])
        guard !topHelp.isEmpty else {
            // If `--help` failed to execute or timed out, return permissive defaults without caching failure.
            return CLICapabilities()
        }
        var caps: CLICapabilities
        switch backend {
        case .antigravity:
            let base = parse(backend: .antigravity, helpText: topHelp)
            let acpHelp = base.supportsACP ? probeText(executable: executable, args: ["acp", "--help"]) : ""
            caps = parse(backend: .antigravity, helpText: topHelp, subcommandHelpText: acpHelp)
        case .claudeCode:
            caps = parse(backend: .claudeCode, helpText: topHelp)
        case .codexCLI:
            let base = parse(backend: .codexCLI, helpText: topHelp)
            let appSrvHelp = base.supportsAppServer ? probeText(executable: executable, args: ["app-server", "--help"]) : ""
            let execHelp = base.supportsExec ? probeText(executable: executable, args: ["exec", "--help"]) : ""
            caps = parse(backend: .codexCLI, helpText: topHelp, subcommandHelpText: appSrvHelp)
            if base.supportsExec {
                let execCaps = parse(backend: .codexCLI, helpText: topHelp, subcommandHelpText: execHelp)
                caps.supportsExecIgnoreUserConfig = execCaps.supportsExecIgnoreUserConfig
                caps.supportsExecEphemeral = execCaps.supportsExecEphemeral
                caps.supportsExecOutputSchema = execCaps.supportsExecOutputSchema
            }
        default:
            caps = CLICapabilities()
        }
        cacheLock.withLock { cache[key] = (mtime, caps) }
        return caps
    }
}

/// Bounded, secret-redacted stderr tail buffer shared across persistent CLI workers.
final class StderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private let maxLines: Int

    init(maxLines: Int = 8) {
        self.maxLines = max(1, maxLines)
    }

    func clear() {
        lock.withLock { lines.removeAll() }
    }

    func append(_ chunk: Data) {
        guard let text = String(data: chunk, encoding: .utf8), !text.isEmpty else { return }
        let items = text.components(separatedBy: .newlines)
            .map { SecretRedactor.redact($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
            .map { String($0.prefix(180)) }
        guard !items.isEmpty else { return }
        lock.withLock {
            lines.append(contentsOf: items)
            if lines.count > maxLines {
                lines.removeFirst(lines.count - maxLines)
            }
        }
    }

    func lastDiagnostic() -> String {
        guard let last = lock.withLock({ lines.last }), !last.isEmpty else { return "" }
        return " (\(last))"
    }

    func drainAsync(handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                self?.append(chunk)
            }
        }
    }
}

enum CLILocator {
    private static let cacheLock = NSLock()
    private static var cachedShellDirs:[String]?
    private static var cachedShellDirsAt:TimeInterval = 0
    private static let shellPathTTL:TimeInterval = 60

    static func cliName(for backend:Backend) -> String? {
        switch backend {
        case .antigravity: return "agy"
        case .claudeCode: return "claude"
        case .codexCLI: return "codex"
        default: return nil
        }
    }

    private static func bundleIdentifiers(for backend:Backend) -> [String] {
        switch backend {
        case .antigravity: return ["com.google.antigravity"]
        case .codexCLI: return ["com.openai.codex", "com.openai.chat"]
        default: return []
        }
    }

    static func invalidateCache() {
        cacheLock.withLock {
            cachedShellDirs = nil
            cachedShellDirsAt = 0
        }
    }

    /// Dynamically query the user's non-interactive login shell `$PATH` once per TTL
    /// so GUI-launched `.app` bundles see Homebrew, nvm, bun, XDG, and custom CLI dirs
    /// without hardcoding filesystem paths.
    static func loginShellPathDirectories(timeout:TimeInterval = 2.0) -> [String] {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = cacheLock.withLock({ (now - cachedShellDirsAt < shellPathTTL) ? cachedShellDirs : nil }) {
            return cached
        }
        let shell:String
        if let pw = getpwuid(getuid()), let raw = pw.pointee.pw_shell {
            shell = String(cString:raw)
        } else {
            shell = "/bin/zsh"
        }
        var dirs:[String] = []
        if FileManager.default.isExecutableFile(atPath:shell) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath:shell)
            p.arguments = ["-l", "-c", "printf '%s' \"$PATH\""]
            var env:[String:String] = [:]
            for key in ["HOME","USER","LOGNAME","SHELL","LANG","TERM"] {
                if let val = ProcessInfo.processInfo.environment[key] { env[key] = val }
            }
            p.environment = env
            let outPipe = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            let sem = DispatchSemaphore(value:0)
            p.terminationHandler = { _ in sem.signal() }
            if (try? p.run()) != nil {
                var outData = Data()
                let ioGroup = DispatchGroup()
                ioGroup.enter()
                DispatchQueue.global(qos:.utility).async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                if sem.wait(timeout:.now() + timeout) == .timedOut {
                    p.terminate()
                } else {
                    _ = ioGroup.wait(timeout:.now() + 0.5)
                    let rawPath = String(data:outData, encoding:.utf8) ?? ""
                    dirs = rawPath.split(separator:":").map(String.init).filter { !$0.isEmpty }
                }
            }
        }
        cacheLock.withLock {
            cachedShellDirs = dirs
            cachedShellDirsAt = now
        }
        return dirs
    }

    static func installedAppURL(
        for backend:Backend,
        bundleLookup:(String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier:$0) },
        appDirs:[URL] = FileManager.default.urls(for:.applicationDirectory, in:.allDomainsMask)
    ) -> URL? {
        for bid in bundleIdentifiers(for:backend) {
            if let url = bundleLookup(bid), FileManager.default.fileExists(atPath:url.path) {
                return url
            }
        }
        let targetName = backend.rawValue.lowercased()
        let fm = FileManager.default
        for dir in appDirs {
            guard let items = try? fm.contentsOfDirectory(at:dir, includingPropertiesForKeys:nil, options:[.skipsHiddenFiles]) else {
                continue
            }
            for item in items where item.pathExtension.lowercased() == "app" {
                if item.deletingPathExtension().lastPathComponent.lowercased() == targetName {
                    return item
                }
            }
        }
        return nil
    }

    static func findExecutable(
        named name:String,
        insideApp appURL:URL,
        maxDepth:Int = 4,
        isExecutable:(String) -> Bool = { FileManager.default.isExecutableFile(atPath:$0) }
    ) -> String? {
        let fm = FileManager.default
        let resolvedApp = appURL.resolvingSymlinksInPath()
        for sub in ["Contents/Resources", "Contents/MacOS"] {
            let root = resolvedApp.appendingPathComponent(sub, isDirectory:true)
            let baseDepth = root.pathComponents.count
            guard let enumerator = fm.enumerator(
                at:root,
                includingPropertiesForKeys:[.isDirectoryKey, .isRegularFileKey],
                options:[.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator {
                let depth = url.resolvingSymlinksInPath().pathComponents.count - baseDepth
                if depth > maxDepth {
                    enumerator.skipDescendants()
                    continue
                }
                if url.lastPathComponent == name && isExecutable(url.path) {
                    return url.path
                }
            }
        }
        return nil
    }

    static func binary(
        for backend:Backend,
        envPath:String? = ProcessInfo.processInfo.environment["PATH"],
        extraDirs:[String]? = nil,
        appURL:URL? = nil,
        useAppScan:Bool = true,
        isExecutable:(String) -> Bool = { FileManager.default.isExecutableFile(atPath:$0) }
    ) -> String? {
        guard let name = cliName(for:backend) else { return nil }
        var seen = Set<String>()
        var dirs:[String] = []
        func addDirs(_ list:[String]) {
            for d in list where !d.isEmpty && seen.insert(d).inserted {
                dirs.append(d)
            }
        }
        if let envPath {
            addDirs(envPath.split(separator:":").map(String.init))
        }
        addDirs(extraDirs ?? loginShellPathDirectories())
        for dir in dirs {
            let candidate = URL(fileURLWithPath:dir, isDirectory:true).appendingPathComponent(name).path
            if isExecutable(candidate) { return candidate }
        }
        if useAppScan, let resolvedApp = appURL ?? installedAppURL(for:backend) {
            if let bundled = findExecutable(named:name, insideApp:resolvedApp, isExecutable:isExecutable) {
                return bundled
            }
        }
        return nil
    }

    static func installedAppPath(for backend:Backend) -> String? {
        installedAppURL(for:backend)?.path
    }

    static func missingStatusLabel(for backend:Backend, concise:Bool = false) -> String {
        guard let cli = cliName(for:backend) else { return "Not installed" }
        if let appURL = installedAppURL(for:backend) {
            let appName = appURL.deletingPathExtension().lastPathComponent
            return concise ? "\(appName) found · install \(cli) CLI" : "App found · needs \(cli) CLI"
        }
        return concise ? "\(backend.rawValue) CLI (\(cli)) not found in PATH" : "Not installed"
    }

    static func defaultModel(for backend:Backend) -> String {
        switch backend {
        case .antigravity:return "gemini-4-hydrogen-low"
        case .claudeCode:return "sonnet"
        case .codexCLI:return "gpt-6.2-sol"
        case .gemini:return "gemini-2.5-flash"
        case .openRouter:return "google/gemini-2.5-flash"
        case .openAI:return "gpt-4.1-mini"
        case .local,.apple:return ""
        }
    }

    static func presetModels(for backend:Backend) -> [String] {
        switch backend {
        case .antigravity:
            return ["gemini-4-hydrogen-low","gemini-4-neon-low","gemini-4-carbon-low","claude-sonnet-5-5-low","claude-opus-5-5-low"]
        case .claudeCode:
            return ["sonnet","haiku","opus","fable"]
        case .codexCLI:
            let cached = cachedCodexModels()
            return cached.isEmpty ? ["gpt-6.2-sol","gpt-6.3-astra","gpt-6.1-terra"] : cached
        case .gemini:
            return ["gemini-live-duplex-1","gemini-live-1","gemini-4-live","gemini-2.5-flash-live","gemini-2.5-flash","gemini-2.5-pro","gemini-2.0-flash-live-001"]
        case .openRouter:
            return ["google/gemini-2.5-flash","google/gemini-3.8-live","anthropic/claude-sonnet-4","openai/gpt-4.1-mini"]
        case .openAI:
            return ["gpt-realtime","gpt-4.1-mini","gpt-4.1","gpt-4o-mini"]
        case .local,.apple:
            return []
        }
    }

    static func cachedCodexModels() -> [String] {
        let path = NSHomeDirectory()+"/.codex/models_cache.json"
        guard let data = try? Data(contentsOf:URL(fileURLWithPath:path)),
              let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let list = obj["models"] as? [[String:Any]] else {return []}
        return list.compactMap{$0["slug"] as? String ?? $0["id"] as? String}.filter{!$0.contains("auto-review")}
    }

    static func statusSummary(for backend:Backend) -> String {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        switch backend {
        case .antigravity:
            guard let bin = binary(for:.antigravity) else {
                if let appURL = installedAppURL(for:.antigravity) {
                    let appName = appURL.lastPathComponent
                    let cli = cliName(for:.antigravity) ?? "agy"
                    return "\(appName) is installed, but the \(cli) CLI wasn’t found on your shell PATH. Install \(cli) or add it to PATH."
                }
                return "Antigravity CLI (agy) not found."
            }
            let caps = CLICapabilities.resolve(executable:bin, backend:.antigravity)
            if caps.supportsACP && caps.supportsACPStdio {
                return "Persistent Antigravity ACP server (warm session, inline Set-of-Mark vision, streaming actions — zero API key)."
            }
            return "Antigravity CLI stream-json fallback (file-based vision — upgrade agy for persistent ACP streaming)."
        case .claudeCode:
            guard let bin = binary(for:.claudeCode) else {return "Claude Code CLI (claude) not found."}
            let caps = CLICapabilities.resolve(executable:bin, backend:.claudeCode)
            if caps.supportsIncludePartialMessages {
                return "Uses your Claude Code subscription (warm partial stream-json + inline screenshots). Run 'claude auth login' in Terminal if not yet signed in."
            }
            return "Uses your Claude Code subscription (stream-json result mode + inline screenshots). Run 'claude auth login' in Terminal if not yet signed in."
        case .codexCLI:
            guard let bin = binary(for:.codexCLI) else {
                if let appURL = installedAppURL(for:.codexCLI) {
                    let appName = appURL.lastPathComponent
                    let cli = cliName(for:.codexCLI) ?? "codex"
                    return "\(appName) is installed, but the \(cli) CLI wasn’t found. Install \(cli) or update the app."
                }
                return "Codex CLI not found."
            }
            let hasAuth = fm.fileExists(atPath:home+"/.codex/auth.json")
            let caps = CLICapabilities.resolve(executable:bin, backend:.codexCLI)
            guard hasAuth else { return "Codex CLI found. Sign in to ChatGPT / Codex first." }
            if caps.supportsAppServer && caps.supportsAppServerStdio {
                return "Persistent codex app-server (warm thread, Set-of-Mark vision, live tool calls, optional fast tier — zero API key)."
            }
            return "Codex CLI exec fallback (one-shot schema + image mode — upgrade codex for persistent app-server)."
        default:
            return ""
        }
    }

    static func listCLIModels(for backend:Backend) async throws -> [String] {
        switch backend {
        case .claudeCode:
            return presetModels(for:.claudeCode)
        case .codexCLI:
            if let live = try? await CodexAppServer.shared.listVisionModels(), !live.isEmpty {
                return live.map{$0.id}
            }
            let cached = cachedCodexModels()
            return cached.isEmpty ? presetModels(for:.codexCLI) : cached
        case .antigravity:
            guard let bin = binary(for:.antigravity) else {throw ModelFailure(description:"Antigravity CLI (agy) not found.")}
            let out = try await runOneShot(executable:bin, args:["models"], stdin:nil, timeout:15)
            let slugs = out.components(separatedBy:.newlines).compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in:.whitespaces)
                guard !trimmed.isEmpty, !trimmed.lowercased().hasPrefix("fetching"), let first = trimmed.split(whereSeparator:{$0 == "\t" || $0 == " "}).first else {return nil}
                let slug = String(first)
                return slug.contains("-") ? slug : nil
            }
            return slugs.isEmpty ? presetModels(for:.antigravity) : slugs
        default:
            return []
        }
    }

    static func runOneShot(executable:String, args:[String], stdin:Data?, timeout:TimeInterval, scrubAPIKeys:Bool = false) async throws -> String {
        final class ProcBox: @unchecked Sendable {
            let lock = NSLock()
            var proc:Process?
            var cancelled = false
            func set(_ p:Process) -> Bool {
                lock.lock(); defer {lock.unlock()}
                if cancelled {return false}
                proc = p
                return true
            }
            func cancel() {
                let p:Process? = lock.withLock { cancelled = true; let cur = proc; proc = nil; return cur }
                if let p, p.isRunning {p.terminate()}
            }
        }
        let box = ProcBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos:.userInitiated).async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath:executable)
                    proc.arguments = args
                    proc.environment = HarnessRuntime.cleanSubprocessEnvironment(scrubAPIKeys:scrubAPIKeys)
                    let outPipe = Pipe(), errPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    var inPipe:Pipe?
                    if stdin != nil {
                        let p = Pipe()
                        _ = fcntl(p.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                        proc.standardInput = p
                        inPipe = p
                    }
                    guard box.set(proc) else {
                        cont.resume(throwing:CancellationError())
                        return
                    }
                    do {
                        try proc.run()
                    } catch {
                        cont.resume(throwing:ModelFailure(description:"Couldn’t start CLI: \(error.localizedDescription)"))
                        return
                    }
                    if box.lock.withLock({box.cancelled}) {
                        if proc.isRunning {proc.terminate()}
                        cont.resume(throwing:CancellationError())
                        return
                    }
                    // Drain stdout & stderr concurrently BEFORE waiting for exit to prevent 64 KB POSIX pipe deadlock!
                    final class DataBox: @unchecked Sendable {
                        let lock = NSLock()
                        var out = Data()
                        var err = Data()
                    }
                    let io = DataBox()
                    let ioGroup = DispatchGroup()
                    ioGroup.enter()
                    DispatchQueue.global(qos:.utility).async {
                        let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                        io.lock.withLock {io.out = d}
                        ioGroup.leave()
                    }
                    ioGroup.enter()
                    DispatchQueue.global(qos:.utility).async {
                        let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                        io.lock.withLock {io.err = d}
                        ioGroup.leave()
                    }
                    if let data = stdin, let inPipe {
                        DispatchQueue.global(qos:.utility).async {
                            try? inPipe.fileHandleForWriting.write(contentsOf:data)
                            try? inPipe.fileHandleForWriting.close()
                        }
                    }
                    let deadline = DispatchTime.now() + timeout
                    let sem = DispatchSemaphore(value:0)
                    proc.terminationHandler = { _ in sem.signal() }
                    if sem.wait(timeout:deadline) == .timedOut {
                        let pid = proc.processIdentifier
                        proc.terminate()
                        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now() + 0.4) {
                            if proc.isRunning && pid > 0 { kill(pid, SIGKILL) }
                        }
                        cont.resume(throwing:ModelFailure(description:"CLI request timed out after \(Int(timeout))s."))
                        return
                    }
                    if box.lock.withLock({box.cancelled}) {
                        cont.resume(throwing:CancellationError())
                        return
                    }
                    _ = ioGroup.wait(timeout:.now() + 2.0)
                    let (outData, errData) = io.lock.withLock {(io.out, io.err)}
                    let outStr = String(data:outData, encoding:.utf8) ?? ""
                    let errStr = String(data:errData, encoding:.utf8) ?? ""
                    if proc.terminationStatus != 0 {
                        let msg = Self.friendlyCLIError(errStr.isEmpty ? outStr : errStr)
                        cont.resume(throwing:ModelFailure(description:msg))
                        return
                    }
                    cont.resume(returning:outStr)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    static func friendlyCLIError(_ raw:String) -> String {
        let lower = raw.lowercased()
        if lower.contains("usage limit") || lower.contains("rate limit") || lower.contains("quota") {
            if lower.contains("switch to gemini") {
                return "Third-party model quota reached in Antigravity. Switch to a Gemini model (e.g. gemini-4-hydrogen-low) in Settings."
            }
            return "Usage or rate limit reached for this CLI provider. Switch models or providers in Settings."
        }
        if lower.contains("not logged in") || lower.contains("authentication required") || lower.contains("auth login") || lower.contains("invalid api key") {
            return "This CLI isn’t signed in. Authenticate it in Terminal or choose another provider."
        }
        let firstLine = raw.components(separatedBy:.newlines).map{$0.trimmingCharacters(in:.whitespaces)}.first{!$0.isEmpty} ?? "CLI model request failed."
        return String(SecretRedactor.redact(firstLine).prefix(180))
    }
}

/// Manages persistent warm streaming sessions for Antigravity (`agy`) and Claude Code (`claude`),
/// plus fast ephemeral vision turns for Codex CLI (`codex exec -i`).
final class HarnessRuntime: @unchecked Sendable {
    static let shared = HarnessRuntime()

    private let lock = NSLock()
    private let binaryResolver: (Backend) -> String?
    private let acpRPCSemaphore = DispatchSemaphore(value:1)
    private let agyStreamSemaphore = DispatchSemaphore(value:1)
    private let claudeRPCSemaphore = DispatchSemaphore(value:1)
    private let acpWriteLock = NSLock()
    private var agyProc:Process?
    private var agyIn:FileHandle?
    private var agyOut:FileHandle?
    private var agyBuffer = Data()
    private var agyModel = ""
    private var agyTurnCount = 0
    private var agyStreamCancelled = false
    private let agyStderr = StderrTail()
    private var agyACPProc:Process?
    private var agyACPIn:FileHandle?
    private var agyACPOut:FileHandle?
    private var agyACPBuffer = Data()
    private var agyACPModel = ""
    private var agyACPSessionID = ""
    private var agyACPTurnCount = 0
    private var agyACPNextReqID = 1
    private var agyACPActiveSessionID:String?
    private var agyACPCancelledAt:Date?
    private var agyACPFailedUnavailable = false
    private var agyACPSupportsImage = true
    private var agyACPPrewarming = false
    private let agyACPStderr = StderrTail()
    private var claudeProc:Process?
    private var claudeIn:FileHandle?
    private var claudeOut:FileHandle?
    private var claudeBuffer = Data()
    private var claudeModel = ""
    private var claudeTurnCount = 0
    private var claudeCancelRequested = false
    private var claudeActiveProc:Process?
    private let claudeStderr = StderrTail()
    private static let maxClaudeTurns = 4
    private var activeProcess:Process?

    private let visionDir:URL

    init(binaryResolver: ((Backend) -> String?)? = nil) {
        self.binaryResolver = binaryResolver ?? { CLILocator.binary(for: $0) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("blueski-vision-\(getuid())", isDirectory:true)
        try? FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        _ = chmod(dir.path, 0o700)
        self.visionDir = dir
    }

    var isACPSessionWarm:Bool {
        lock.withLock { agyACPProc?.isRunning == true && !agyACPSessionID.isEmpty && agyACPTurnCount > 0 }
    }

    func reset() {
        if self === HarnessRuntime.shared {CodexAppServer.shared.reset()}
        closeWorkers()
    }

    func closeWorkers() {
        lock.lock()
        let procs = [agyProc, agyACPProc, claudeProc, activeProcess].compactMap{$0}
        let activeSID = agyACPActiveSessionID
        let acpIn = agyACPIn
        agyProc = nil; agyIn = nil; agyOut = nil; agyBuffer = Data(); agyModel = ""; agyTurnCount = 0; agyStreamCancelled = false
        agyACPProc = nil; agyACPIn = nil; agyACPOut = nil; agyACPBuffer = Data()
        agyACPModel = ""; agyACPSessionID = ""; agyACPTurnCount = 0; agyACPNextReqID = 1
        agyACPActiveSessionID = nil; agyACPCancelledAt = nil; agyACPPrewarming = false
        agyACPFailedUnavailable = false; agyACPSupportsImage = true
        claudeProc = nil; claudeIn = nil; claudeOut = nil; claudeBuffer = Data(); claudeModel = ""
        claudeTurnCount = 0; claudeCancelRequested = false; claudeActiveProc = nil
        activeProcess = nil
        lock.unlock()
        agyStderr.clear(); agyACPStderr.clear(); claudeStderr.clear()
        if let acpIn, let activeSID, !activeSID.isEmpty {
            sendACPCancel(sessionID:activeSID, via:acpIn)
        }
        for p in procs where p.isRunning {p.terminate()}
    }

    /// Silently start the warm CLI worker ahead of time so the first user command has zero cold-start delay.
    func prewarm(backend:Backend, model:String, preferences:String = "") {
        if backend == .codexCLI {
            CodexAppServer.shared.prewarm(model:model.isEmpty ? CLILocator.defaultModel(for:.codexCLI) : model,preferences:preferences)
            return
        }
        guard backend == .antigravity || backend == .claudeCode,
              let bin = binaryResolver(backend) else {return}
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:backend) : model
        let caps = CLICapabilities.resolve(executable:bin, backend:backend)
        DispatchQueue.global(qos:.utility).async {
            if backend == .antigravity {
                let useACP:Bool = caps.supportsACP && caps.supportsACPStdio && self.lock.withLock { !self.agyACPFailedUnavailable }
                if useACP {
                    let alreadyPrewarming:Bool = self.lock.withLock {
                        if self.agyACPPrewarming {return true}
                        if let p = self.agyACPProc, p.isRunning, !self.agyACPSessionID.isEmpty, self.agyACPModel == chosen {
                            return true
                        }
                        self.agyACPPrewarming = true
                        return false
                    }
                    if alreadyPrewarming {return}
                    self.acpRPCSemaphore.wait()
                    defer {
                        self.lock.withLock { self.agyACPPrewarming = false }
                        self.acpRPCSemaphore.signal()
                    }
                    _ = try? self.ensureACPSession(bin:bin, model:chosen, capabilities:caps, isolateNewSession:false)
                } else {
                    _ = try? self.ensureAgy(bin:bin, model:chosen, capabilities:caps)
                }
            } else if backend == .claudeCode {
                _ = try? self.ensureClaude(bin:bin, model:chosen, capabilities:caps)
            }
        }
    }

    func cancelActive() {
        CodexAppServer.shared.cancelActiveTurn()
        lock.lock()
        let p = activeProcess
        let acpProc = agyACPProc
        let acpIn = agyACPIn
        let sid = agyACPActiveSessionID
        if sid != nil { agyACPCancelledAt = Date() }
        activeProcess = nil
        lock.unlock()
        if let acpIn, let sid, !sid.isEmpty, acpProc?.isRunning == true {
            sendACPCancel(sessionID:sid, via:acpIn)
        }
        if let p, p !== acpProc, p.isRunning {p.terminate()}
    }

    /// Build `agy acp` stdio launch arguments, omitting flags not advertised by the local binary.
    static func agyACPArguments(capabilities: CLICapabilities? = nil) -> [String] {
        var args = ["acp"]
        if capabilities?.supportsACPStdio ?? true {
            args.append("--stdio")
        }
        if capabilities?.supportsACPIncludeDefaultCustomizations ?? true {
            args.append("--include-default-customizations=false")
        }
        if capabilities?.supportsACPDisableTelemetry ?? true {
            args.append("--disable-telemetry")
        }
        return args
    }

    /// Infer ACP `thought_level` from a model slug, defaulting to `"low"` for interactive UI latency.
    static func acpThoughtLevel(for model:String) -> String {
        let lower = model.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if lower.hasSuffix("-xhigh") {return "xhigh"}
        if lower.hasSuffix("-high") {return "high"}
        if lower.hasSuffix("-medium") {return "medium"}
        return "low"
    }

    /// Build JSON-RPC `session/prompt` parameters with optional inline multimodal image before the text block.
    static func agyACPPromptParams(sessionID:String, text:String, imageData:Data?, mimeType:String = "image/jpeg") -> [String:Any] {
        var blocks:[[String:Any]] = []
        if let imageData, !imageData.isEmpty {
            blocks.append([
                "type":"image",
                "mimeType":mimeType,
                "data":imageData.base64EncodedString()
            ])
        }
        blocks.append(["type":"text","text":text])
        return ["sessionId":sessionID, "prompt":blocks]
    }

    struct ACPStreamEvent {
        let delta: String?
        let finished: Bool
        let cancelled: Bool
        let error: String?
        let serverRequestID: Any?
        let serverMethod: String?
    }

    /// Parse one NDJSON message emitted by `agy acp` while awaiting `requestID`.
    static func parseACPStreamEvent(_ obj:[String:Any], requestID:Int, expectedSessionID:String) -> ACPStreamEvent {
        if let method = obj["method"] as? String {
            if method == "session/update",
               let params = obj["params"] as? [String:Any],
               let sid = params["sessionId"] as? String, sid == expectedSessionID,
               let upd = params["update"] as? [String:Any],
               upd["sessionUpdate"] as? String == "agent_message_chunk",
               let content = upd["content"] as? [String:Any],
               let text = content["text"] as? String, !text.isEmpty {
                return ACPStreamEvent(delta:text, finished:false, cancelled:false, error:nil, serverRequestID:nil, serverMethod:nil)
            }
            if let reqID = obj["id"] {
                return ACPStreamEvent(delta:nil, finished:false, cancelled:false, error:nil, serverRequestID:reqID, serverMethod:method)
            }
            return ACPStreamEvent(delta:nil, finished:false, cancelled:false, error:nil, serverRequestID:nil, serverMethod:nil)
        }
        if let respID = obj["id"] as? Int, respID == requestID {
            if let err = obj["error"] as? [String:Any] {
                let base = err["message"] as? String ?? "Antigravity ACP error."
                let detail = (err["data"] as? [String:Any])?["details"] as? String
                let combined = (detail?.isEmpty == false) ? "\(base) \(detail!)" : base
                return ACPStreamEvent(delta:nil, finished:true, cancelled:false, error:CLILocator.friendlyCLIError(combined), serverRequestID:nil, serverMethod:nil)
            }
            let stopReason = (obj["result"] as? [String:Any])?["stopReason"] as? String
            if stopReason == "cancelled" {
                return ACPStreamEvent(delta:nil, finished:true, cancelled:true, error:nil, serverRequestID:nil, serverMethod:nil)
            }
            return ACPStreamEvent(delta:nil, finished:true, cancelled:false, error:nil, serverRequestID:nil, serverMethod:nil)
        }
        return ACPStreamEvent(delta:nil, finished:false, cancelled:false, error:nil, serverRequestID:nil, serverMethod:nil)
    }

    /// Build `agy` launch arguments cleanly, omitting `--effort=low` when the model slug already carries an effort tier
    /// (`-none`, `-low`, `-medium`, `-high`, `-xhigh`, `-max`), and honoring probed binary capabilities.
    static func agyArguments(model:String, visionDir:String, capabilities:CLICapabilities? = nil) -> [String] {
        let lower = model.lowercased()
        let hasBuiltInEffort = lower.hasSuffix("-none") || lower.hasSuffix("-low") || lower.hasSuffix("-medium") || lower.hasSuffix("-high") || lower.hasSuffix("-xhigh") || lower.hasSuffix("-max")
        var args = ["--model=" + model]
        if !hasBuiltInEffort && (capabilities?.supportsEffort ?? true) {
            args.append("--effort=low")
        }
        args += [
            "--mode=auto",
            "--add-dir=" + visionDir,
            "--input-format=stream-json",
            "--output-format=stream-json"
        ]
        if capabilities?.supportsDisableSlashCommands ?? true {
            args.append("--disable-slash-commands")
        }
        return args
    }

    /// Build `claude` launch arguments using verified public CLI flags (`--include-partial-messages` for real-time deltas).
    /// Never uses `--bare` because that disables OAuth/keychain subscription authentication.
    static func claudeArguments(model:String, capabilities:CLICapabilities? = nil) -> [String] {
        var args = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose"
        ]
        if capabilities?.supportsIncludePartialMessages ?? true {
            args.append("--include-partial-messages")
        }
        if capabilities?.supportsTools ?? true {
            args += ["--tools", ""]
        }
        if capabilities?.supportsStrictMCPConfig ?? true {
            args.append("--strict-mcp-config")
        }
        if capabilities?.supportsNoSessionPersistence ?? true {
            args.append("--no-session-persistence")
        }
        if capabilities?.supportsDisableSlashCommands ?? true {
            args.append("--disable-slash-commands")
        }
        if capabilities?.supportsEffort ?? true {
            args += ["--effort", "low"]
        }
        args += ["--model", model]
        return args
    }

    struct ClaudeStreamEvent: Equatable {
        let delta: String?
        let fallbackAssistantText: String?
        let resultText: String?
        let finished: Bool
        let error: String?
    }

    /// Parse one NDJSON line emitted by `claude -p --output-format stream-json --verbose [--include-partial-messages]`.
    static func parseClaudeStreamEvent(_ obj:[String:Any], sawPartialDelta:Bool) -> ClaudeStreamEvent {
        let type = obj["type"] as? String ?? ""
        if type == "stream_event",
           let event = obj["event"] as? [String:Any],
           event["type"] as? String == "content_block_delta",
           let delta = event["delta"] as? [String:Any],
           delta["type"] as? String == "text_delta",
           let text = delta["text"] as? String, !text.isEmpty {
            return ClaudeStreamEvent(delta:text, fallbackAssistantText:nil, resultText:nil, finished:false, error:nil)
        }
        if type == "assistant", !sawPartialDelta,
           let msg = obj["message"] as? [String:Any],
           let blocks = msg["content"] as? [[String:Any]] {
            let joined = blocks.compactMap { b -> String? in
                guard b["type"] as? String == "text" else { return nil }
                return b["text"] as? String
            }.joined()
            if !joined.isEmpty {
                return ClaudeStreamEvent(delta:nil, fallbackAssistantText:joined, resultText:nil, finished:false, error:nil)
            }
        }
        if type == "result" {
            let subtype = (obj["subtype"] as? String ?? "").lowercased()
            let isErr = (obj["is_error"] as? Bool == true) || subtype.hasPrefix("error")
            if isErr {
                let rawErr: String
                if let resStr = obj["result"] as? String, !resStr.isEmpty {
                    rawErr = resStr
                } else if let errors = obj["errors"] as? [String], let first = errors.first, !first.isEmpty {
                    rawErr = first
                } else {
                    rawErr = "Claude Code failed. Run 'claude auth login' in Terminal."
                }
                return ClaudeStreamEvent(delta:nil, fallbackAssistantText:nil, resultText:nil, finished:true, error:CLILocator.friendlyCLIError(rawErr))
            }
            let text = obj["result"] as? String ?? ""
            return ClaudeStreamEvent(delta:nil, fallbackAssistantText:nil, resultText:text, finished:true, error:nil)
        }
        return ClaudeStreamEvent(delta:nil, fallbackAssistantText:nil, resultText:nil, finished:false, error:nil)
    }

    /// Antigravity CLI (`agy`) cannot accept inline image blocks in `stream-json`; forcing `read_file` adds +10-12s per round.
    /// Only require `read_file` upfront when the frame is unannotated (e.g. camera capture) or AX controls + OCR are sparse;
    /// otherwise let the fallback model decide whether to inspect the screenshot path.
    static func shouldForceAgyReadFile(controlCount:Int, ocrCount:Int, annotated:Bool) -> Bool {
        !annotated || controlCount + ocrCount < 3
    }

    func ask(backend:Backend, model:String, system:String, context:String, actions:[String], image:CGImage?, requireImageRead:Bool = true) async throws -> String {
        switch backend {
        case .antigravity:
            return try await askAntigravity(model:model, system:system, context:context, actions:actions, image:image, requireImageRead:requireImageRead)
        case .claudeCode:
            return try await askClaude(model:model, system:system, context:context, actions:actions, image:image)
        case .codexCLI:
            return try await askCodex(model:model, system:system, context:context, actions:actions, image:image)
        default:
            throw AgentError.invalid
        }
    }

    private func writeTempJPEG(_ image:CGImage?) -> URL? {
        guard let image, let data = WindowReader.jpegData(image, quality:0.78) else {return nil}
        let file = visionDir.appendingPathComponent("frame-\(UUID().uuidString.prefix(8)).jpg")
        do {
            try data.write(to:file, options:.atomic)
            try? FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:file.path)
            return file
        } catch {
            return nil
        }
    }

    private static func readJSONLine(from handle:FileHandle, buffer:inout Data, timeout:TimeInterval) throws -> [String:Any] {
        let deadline = Date().addingTimeInterval(timeout)
        let fd = handle.fileDescriptor
        var tmp = [UInt8](repeating:0, count:65536)
        while true {
            if let nl = buffer.firstIndex(of:10) {
                let line = Data(buffer.prefix(upTo:nl))
                buffer.removeSubrange(...nl)
                if line.isEmpty {continue}
                if let obj = try? JSONSerialization.jsonObject(with:line) as? [String:Any] {
                    return obj
                }
                continue
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw ModelFailure(description:"CLI model timed out waiting for a response.")
            }
            var pfd = pollfd(fd:fd, events:Int16(POLLIN), revents:0)
            let waitMs = Int32(min(250.0, max(10.0, remaining * 1000.0)))
            let rc = Darwin.poll(&pfd, 1, waitMs)
            if rc == 0 {continue}
            if rc < 0 {
                if errno == EINTR {continue}
                throw ModelFailure(description:"CLI session closed unexpectedly.")
            }
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {continue}
                throw ModelFailure(description:"CLI session closed unexpectedly.")
            }
            if n == 0 {
                throw ModelFailure(description:"CLI session closed unexpectedly.")
            }
            buffer.append(contentsOf:tmp.prefix(n))
        }
    }

    private func batchInstruction(actions:[String]) -> String {
        let list = actions.joined(separator:", ")
        return """
        Reply ONLY with a single raw JSON object (no markdown fences, no commentary):
        {"note":"brief status phrase","steps":[{"action":"<one of: \(list)>","argument":"<raw value>"}]}
        Include 1 to 4 steps. Stop the batch after any open, visit, drag, answer, clarify, done, search, or point action.
        """
    }

    private func askAntigravity(model:String, system:String, context:String, actions:[String], image:CGImage?, requireImageRead:Bool = true) async throws -> String {
        guard let bin = binaryResolver(.antigravity) else {
            throw ModelFailure(description:"Antigravity CLI (agy) not found.")
        }
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:.antigravity) : model
        let caps = CLICapabilities.resolve(executable:bin, backend:.antigravity)
        let tryACP:Bool = caps.supportsACP && caps.supportsACPStdio && lock.withLock { !agyACPFailedUnavailable }
        if tryACP {
            do {
                return try await askAntigravityACP(
                    bin:bin,
                    model:chosen,
                    capabilities:caps,
                    system:system,
                    context:context,
                    actions:actions,
                    image:image,
                    isolateNewSession:false,
                    onDelta:nil
                )
            } catch is ACPImageUnsupportedError {
                // Fall back to stream-json for image prompts without disabling ACP for text-only turns.
            } catch is ACPUnavailableError {
                lock.withLock { agyACPFailedUnavailable = true }
            }
        }
        return try await askAntigravityStreamJSON(bin:bin, model:chosen, capabilities:caps, system:system, context:context, actions:actions, image:image, requireImageRead:requireImageRead)
    }

    /// Run isolated single-turn visual verification for Antigravity on a fresh ephemeral ACP `sessionId`
    /// reusing the already-warm `agy acp` process (zero process spawn, zero temp-image `read_file`).
    func verifyAntigravity(model:String, system:String, prompt:String, image:CGImage?) async throws -> String {
        guard let bin = binaryResolver(.antigravity) else {
            throw ModelFailure(description:"Antigravity CLI (agy) not found.")
        }
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:.antigravity) : model
        let caps = CLICapabilities.resolve(executable:bin, backend:.antigravity)
        let tryACP:Bool = caps.supportsACP && caps.supportsACPStdio && lock.withLock { !agyACPFailedUnavailable }
        if tryACP {
            do {
                return try await askAntigravityACP(
                    bin:bin,
                    model:chosen,
                    capabilities:caps,
                    system:system,
                    context:prompt,
                    actions:["yes","no"],
                    image:image,
                    isolateNewSession:true,
                    onDelta:nil
                )
            } catch is ACPImageUnsupportedError {
                // Fall back cleanly to stream-json for this image prompt.
            } catch is ACPUnavailableError {
                lock.withLock { agyACPFailedUnavailable = true }
            }
        }
        let worker = HarnessRuntime(binaryResolver:binaryResolver)
        defer {worker.closeWorkers()}
        return try await worker.askAntigravityStreamJSON(
            bin:bin,
            model:chosen,
            capabilities:caps,
            system:system,
            context:prompt,
            actions:["yes","no"],
            image:image,
            requireImageRead:true
        )
    }

    /// Open a live delta stream over prewarmed `agy acp` (falling back seamlessly to `stream-json` if ACP is unavailable).
    func startAntigravityStream(
        model:String,
        system:String,
        context:String,
        actions:[String],
        image:CGImage?,
        lineDSL:Bool = false
    ) throws -> (stream:AsyncThrowingStream<String, Error>, cancel:@Sendable () -> Void) {
        guard let bin = binaryResolver(.antigravity) else {
            throw ModelFailure(description:"Antigravity CLI (agy) not found.")
        }
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:.antigravity) : model
        let caps = CLICapabilities.resolve(executable:bin, backend:.antigravity)

        final class StreamBox: @unchecked Sendable {
            let continuation:AsyncThrowingStream<String, Error>.Continuation
            var acpSid:String?
            var cancelledEarly = false
            var emittedAny = false
            let lock = NSLock()
            init(continuation:AsyncThrowingStream<String, Error>.Continuation) {
                self.continuation = continuation
            }
        }
        var streamCont:AsyncThrowingStream<String, Error>.Continuation!
        let stream = AsyncThrowingStream<String, Error> { streamCont = $0 }
        let box = StreamBox(continuation:streamCont)

        let workerTask = Task.detached(priority:.userInitiated) { [self] in
            let tryACP:Bool = caps.supportsACP && caps.supportsACPStdio && self.lock.withLock { !self.agyACPFailedUnavailable }
            if tryACP {
                do {
                    _ = try await self.askAntigravityACP(
                        bin:bin,
                        model:chosen,
                        capabilities:caps,
                        system:system,
                        context:context,
                        actions:actions,
                        image:image,
                        isolateNewSession:false,
                        lineDSL:lineDSL,
                        onSessionReady: { sid in
                            box.lock.withLock { box.acpSid = sid }
                        },
                        onDelta: { delta in
                            box.lock.withLock { box.emittedAny = true }
                            box.continuation.yield(delta)
                        }
                    )
                    box.continuation.finish()
                    return
                } catch is ACPImageUnsupportedError {
                    let shouldFallback = box.lock.withLock { !box.cancelledEarly && !box.emittedAny }
                    if !shouldFallback {
                        box.continuation.finish()
                        return
                    }
                } catch is ACPUnavailableError {
                    let shouldFallback = box.lock.withLock { !box.cancelledEarly && !box.emittedAny }
                    self.lock.withLock { self.agyACPFailedUnavailable = true }
                    if !shouldFallback {
                        box.continuation.finish()
                        return
                    }
                } catch {
                    let halted = box.lock.withLock { box.cancelledEarly }
                    if halted {
                        box.continuation.finish()
                    } else {
                        box.continuation.finish(throwing:error)
                    }
                    return
                }
            }

            do {
                let reply = try await self.askAntigravityStreamJSON(
                    bin:bin,
                    model:chosen,
                    capabilities:caps,
                    system:system,
                    context:context,
                    actions:actions,
                    image:image,
                    requireImageRead:true,
                    lineDSL:lineDSL
                )
                let halted = box.lock.withLock { box.cancelledEarly }
                if !halted {
                    box.continuation.yield(reply)
                }
                box.continuation.finish()
            } catch {
                let halted = box.lock.withLock { box.cancelledEarly }
                if halted {
                    box.continuation.finish()
                } else {
                    box.continuation.finish(throwing:error)
                }
            }
        }

        let cancelFn:@Sendable () -> Void = { [self] in
            workerTask.cancel()
            let sid = box.lock.withLock {
                box.cancelledEarly = true
                return box.acpSid
            }
            if let sid { self.cancelACPSessionIfActive(sid) }
        }
        return (stream, cancelFn)
    }

    private struct ACPUnavailableError: Error {}
    private struct ACPImageUnsupportedError: Error {}

    private func sendACPJSON(_ obj:[String:Any], via inHandle:FileHandle) {
        guard var line = try? JSONSerialization.data(withJSONObject:obj) else {return}
        line.append(10)
        acpWriteLock.withLock {
            try? inHandle.write(contentsOf:line)
        }
    }

    private func sendACPCancel(sessionID:String, via inHandle:FileHandle) {
        sendACPJSON([
            "jsonrpc":"2.0",
            "method":"session/cancel",
            "params":["sessionId":sessionID]
        ], via:inHandle)
    }

    private func respondUnsupportedACPRequest(id:Any, method:String, via inHandle:FileHandle) {
        if method == "session/request_permission" {
            sendACPJSON([
                "jsonrpc":"2.0",
                "id":id,
                "result":["outcome":["outcome":"cancelled"]]
            ], via:inHandle)
        } else {
            sendACPJSON([
                "jsonrpc":"2.0",
                "id":id,
                "error":["code":-32601, "message":"Method not found"]
            ], via:inHandle)
        }
    }

    private func cancelACPSessionIfActive(_ sessionID:String) {
        lock.lock()
        let inH = agyACPIn
        let proc = agyACPProc
        let matches = (agyACPActiveSessionID == sessionID)
        if matches { agyACPCancelledAt = Date() }
        lock.unlock()
        if matches, let inH, proc?.isRunning == true {
            sendACPCancel(sessionID:sessionID, via:inH)
        }
    }

    private func acpTimeout(for model:String) -> TimeInterval {
        let low = model.lowercased()
        return (low.isEmpty || low.hasSuffix("-low")) ? 45 : 75
    }

    private func sendACPRequest(
        method:String,
        params:[String:Any],
        inHandle:FileHandle,
        outHandle:FileHandle,
        buffer:inout Data,
        expectedSessionID:String = "",
        timeout:TimeInterval = 30,
        onDelta:(@Sendable (String) -> Void)? = nil
    ) throws -> (result:[String:Any], collectedText:String) {
        let reqID:Int = lock.withLock {
            let n = agyACPNextReqID
            agyACPNextReqID += 1
            return n
        }
        let payload:[String:Any] = [
            "jsonrpc":"2.0",
            "id":reqID,
            "method":method,
            "params":params
        ]
        var line = try JSONSerialization.data(withJSONObject:payload)
        line.append(10)
        try acpWriteLock.withLock {
            try inHandle.write(contentsOf:line)
        }
        var chunks:[String] = []
        let hardDeadline = Date().addingTimeInterval(timeout)
        while true {
            let cancelCutoff:Date? = expectedSessionID.isEmpty ? nil : lock.withLock {
                agyACPActiveSessionID == expectedSessionID ? agyACPCancelledAt?.addingTimeInterval(1.5) : nil
            }
            let effectiveDeadline = cancelCutoff.map { min(hardDeadline, $0) } ?? hardDeadline
            let remaining = effectiveDeadline.timeIntervalSinceNow
            if remaining <= 0 {
                if cancelCutoff != nil { throw CancellationError() }
                throw ModelFailure(description:"CLI model timed out waiting for a response.")
            }
            let stepTimeout = min(0.5, max(0.05, remaining))
            let obj:[String:Any]
            do {
                obj = try Self.readJSONLine(from:outHandle, buffer:&buffer, timeout:stepTimeout)
            } catch let err as ModelFailure where err.description == "CLI model timed out waiting for a response." {
                continue
            }
            let parsed = Self.parseACPStreamEvent(obj, requestID:reqID, expectedSessionID:expectedSessionID)
            if let srvID = parsed.serverRequestID, let srvMethod = parsed.serverMethod {
                respondUnsupportedACPRequest(id:srvID, method:srvMethod, via:inHandle)
                continue
            }
            if let d = parsed.delta {
                chunks.append(d)
                onDelta?(d)
            }
            if parsed.finished {
                if parsed.cancelled {
                    throw CancellationError()
                }
                if let err = parsed.error {
                    throw ModelFailure(description:err)
                }
                let res = obj["result"] as? [String:Any] ?? [:]
                return (res, chunks.joined())
            }
        }
    }

    private func closeACP(ifMatches target:Process?) {
        let old:Process? = lock.withLock {
            guard target == nil || agyACPProc === target else {return nil}
            let p = agyACPProc
            agyACPProc = nil; agyACPIn = nil; agyACPOut = nil; agyACPBuffer = Data()
            agyACPModel = ""; agyACPSessionID = ""; agyACPTurnCount = 0; agyACPActiveSessionID = nil; agyACPCancelledAt = nil
            if activeProcess === p {activeProcess = nil}
            return p
        }
        if let old, old.isRunning {old.terminate()}
    }

    /// Ensure an initialized `agy acp` stdio process and a configured session exist (caller MUST hold `acpRPCSemaphore`).
    private func ensureACPSession(bin:String, model:String, capabilities:CLICapabilities?, isolateNewSession:Bool) throws -> (proc:Process, inHandle:FileHandle, outHandle:FileHandle, sessionID:String, turnNum:Int, buffer:Data, supportsImage:Bool) {
        let existing:(Process, FileHandle, FileHandle, String, Int, Data, Bool)? = lock.withLock {
            guard let p = agyACPProc, p.isRunning, let inH = agyACPIn, let outH = agyACPOut else {return nil}
            let buf = agyACPBuffer
            agyACPBuffer = Data()
            return (p, inH, outH, agyACPSessionID, agyACPTurnCount, buf, agyACPSupportsImage)
        }

        let proc:Process
        let inH:FileHandle
        let outH:FileHandle
        var localBuf:Data
        var currentSID:String
        var currentTurn:Int
        var supportsImage:Bool

        if let existing {
            (proc, inH, outH, currentSID, currentTurn, localBuf, supportsImage) = existing
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath:bin)
            p.currentDirectoryURL = visionDir
            p.environment = Self.cleanSubprocessEnvironment(scrubAPIKeys:true)
            p.arguments = Self.agyACPArguments(capabilities:capabilities)
            let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
            _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = errPipe
            agyACPStderr.clear()
            do {
                try p.run()
            } catch {
                throw ACPUnavailableError()
            }
            agyACPStderr.drainAsync(handle:errPipe.fileHandleForReading)
            let wH = inPipe.fileHandleForWriting
            let rH = outPipe.fileHandleForReading
            var initBuf = Data()
            lock.withLock {
                agyACPProc = p
                agyACPIn = wH
                agyACPOut = rH
                agyACPBuffer = Data()
                agyACPModel = ""
                agyACPSessionID = ""
                agyACPTurnCount = 0
                agyACPNextReqID = 1
                agyACPSupportsImage = true
            }
            do {
                let initRes = try sendACPRequest(
                    method:"initialize",
                    params:[
                        "protocolVersion":1,
                        "clientCapabilities":[:],
                        "clientInfo":["name":"blueski","version":"2.7"]
                    ],
                    inHandle:wH,
                    outHandle:rH,
                    buffer:&initBuf,
                    timeout:15
                ).result
                supportsImage = ((initRes["agentCapabilities"] as? [String:Any])?["promptCapabilities"] as? [String:Any])?["image"] as? Bool ?? false
                lock.withLock { agyACPSupportsImage = supportsImage }
            } catch let err as ACPUnavailableError {
                closeACP(ifMatches:p)
                throw err
            } catch {
                closeACP(ifMatches:p)
                throw ACPUnavailableError()
            }
            proc = p; inH = wH; outH = rH; localBuf = initBuf
            currentSID = ""; currentTurn = 0
        }

        let needsNewMainSession = !isolateNewSession && (currentSID.isEmpty || lock.withLock { agyACPModel != model })
        if isolateNewSession || needsNewMainSession {
            do {
                let created = try sendACPRequest(
                    method:"session/new",
                    params:["cwd":visionDir.path, "mcpServers":[]],
                    inHandle:inH,
                    outHandle:outH,
                    buffer:&localBuf,
                    timeout:25
                ).result
                guard let sid = created["sessionId"] as? String, !sid.isEmpty else {
                    throw ModelFailure(description:"Antigravity ACP returned an empty session id.")
                }
                _ = try? sendACPRequest(
                    method:"session/set_model",
                    params:["sessionId":sid, "modelId":model],
                    inHandle:inH,
                    outHandle:outH,
                    buffer:&localBuf,
                    timeout:15
                )
                _ = try? sendACPRequest(
                    method:"session/set_config_option",
                    params:["sessionId":sid, "configId":"thought_level", "value":Self.acpThoughtLevel(for:model)],
                    inHandle:inH,
                    outHandle:outH,
                    buffer:&localBuf,
                    timeout:15
                )
                _ = try? sendACPRequest(
                    method:"session/set_config_option",
                    params:["sessionId":sid, "configId":"mode", "value":"plan"],
                    inHandle:inH,
                    outHandle:outH,
                    buffer:&localBuf,
                    timeout:15
                )
                if isolateNewSession {
                    return (proc, inH, outH, sid, 0, localBuf, supportsImage)
                }
                lock.withLock {
                    agyACPModel = model
                    agyACPSessionID = sid
                    agyACPTurnCount = 0
                }
                currentSID = sid
                currentTurn = 0
            } catch {
                lock.withLock { agyACPBuffer = localBuf }
                closeACP(ifMatches:proc)
                throw error
            }
        }

        return (proc, inH, outH, currentSID, currentTurn, localBuf, supportsImage)
    }

    private func askAntigravityACP(
        bin:String,
        model:String,
        capabilities:CLICapabilities?,
        system:String,
        context:String,
        actions:[String],
        image:CGImage?,
        isolateNewSession:Bool,
        lineDSL:Bool = false,
        onSessionReady:(@Sendable (String) -> Void)? = nil,
        onDelta:(@Sendable (String) -> Void)?
    ) async throws -> String {
        let jpegQuality:CGFloat = lineDSL ? 0.62 : 0.70
        let jpegData:Data? = image.flatMap { WindowReader.jpegData($0, quality:jpegQuality) }
        if image != nil && jpegData == nil {
            throw ModelFailure(description:"Could not encode window image for Antigravity.")
        }

        final class CancelBox: @unchecked Sendable {
            let lock = NSLock()
            var sid:String?
            func set(_ s:String) { lock.withLock { sid = s } }
            func get() -> String? { lock.withLock { sid } }
        }
        let cancelBox = CancelBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos:.userInitiated).async {
                    self.acpRPCSemaphore.wait()
                    defer { self.acpRPCSemaphore.signal() }

                    if Task.isCancelled {
                        cont.resume(throwing:CancellationError())
                        return
                    }

                    var startedProc:Process?
                    var localBuf = Data()
                    var didUpdateBuf = false
                    defer {
                        self.lock.withLock {
                            if let p = startedProc, self.agyACPProc === p {
                                if didUpdateBuf { self.agyACPBuffer = localBuf }
                                if self.activeProcess === p { self.activeProcess = nil }
                            }
                            self.agyACPActiveSessionID = nil
                            self.agyACPCancelledAt = nil
                        }
                    }

                    do {
                        let setup = try self.ensureACPSession(bin:bin, model:model, capabilities:capabilities, isolateNewSession:isolateNewSession)
                        startedProc = setup.proc
                        localBuf = setup.buffer
                        didUpdateBuf = true
                        if jpegData != nil && !setup.supportsImage {
                            // Respect ACP promptCapabilities: never send disallowed image blocks.
                            throw ACPImageUnsupportedError()
                        }
                        let sid = setup.sessionID
                        let turnNum = setup.turnNum
                        cancelBox.set(sid)
                        onSessionReady?(sid)

                        self.lock.withLock {
                            self.activeProcess = setup.proc
                            self.agyACPActiveSessionID = sid
                            self.agyACPCancelledAt = nil
                            if !isolateNewSession { self.agyACPTurnCount += 1 }
                        }

                        let visionPrompt:String
                        if lineDSL {
                            visionPrompt = jpegData != nil
                                ? "\nThe live window frame is attached directly in this message (`image/jpeg`, 0..1000 grid + cyan numbered control badges [N] when shown). Do NOT call any tools or read_file. Inspect the attached frame and Numbered controls carefully, and reply IMMEDIATELY using short command lines (`move X,Y`, `click`, `click <ID>`, `click_xy X,Y`, `type ...`, `key ...`, `scroll ...`, `done ...`)."
                                : "\nDo NOT call any tools or read any files. Use the provided Numbered controls and context to reply immediately with short command lines."
                        } else if jpegData != nil {
                            visionPrompt = "\nThe current visual image is attached directly in this message (window screenshots include 0..1000 grid lines and cyan numbered badges when annotated). Do NOT call any tools or read_file. Inspect the attached image alongside Active URL, Numbered controls, and Visible screen text @(x,y), and reply IMMEDIATELY with ONLY the raw JSON object."
                        } else {
                            visionPrompt = "\nDo NOT call any tools or read any files. Use the provided Active URL, Numbered controls, and Visible screen text @(x,y) coordinates to reply immediately with ONLY the raw JSON object."
                        }

                        let fullPrompt:String
                        if lineDSL {
                            if turnNum == 0 {
                                fullPrompt = system + visionPrompt + "\n" + context
                            } else {
                                let deltaVision = jpegData != nil ? "Updated live frame attached. Reply immediately with short command lines." : "No new image. Reply immediately with short command lines."
                                fullPrompt = deltaVision + "\n" + context
                            }
                        } else {
                            let formatPrompt = turnNum == 0
                                ? "Mac agent. No tools or file reads. \(self.batchInstruction(actions:actions))\(visionPrompt)\n\(context)"
                                : "\(self.batchInstruction(actions:actions))\(visionPrompt)\n\(context)"
                            fullPrompt = system + "\nDo not perform desktop actions yourself. After each directional key, inspect the next frame before choosing a move. If an attached image is unreadable, report that limitation.\n" + formatPrompt
                        }

                        let params = Self.agyACPPromptParams(
                            sessionID:sid,
                            text:fullPrompt,
                            imageData:jpegData,
                            mimeType:"image/jpeg"
                        )
                        let (_, reply) = try self.sendACPRequest(
                            method:"session/prompt",
                            params:params,
                            inHandle:setup.inHandle,
                            outHandle:setup.outHandle,
                            buffer:&localBuf,
                            expectedSessionID:sid,
                            timeout:self.acpTimeout(for:model),
                            onDelta:onDelta
                        )

                        if !isolateNewSession {
                            let shouldRotate:Bool = self.lock.withLock {
                                guard self.agyACPProc === setup.proc else {return false}
                                return self.agyACPTurnCount >= 4
                            }
                            if shouldRotate {
                                self.lock.withLock {
                                    self.agyACPSessionID = ""
                                    self.agyACPTurnCount = 0
                                }
                            }
                        }

                        cont.resume(returning:reply)
                    } catch is ACPImageUnsupportedError {
                        cont.resume(throwing:ACPImageUnsupportedError())
                    } catch let err as ACPUnavailableError {
                        self.closeACP(ifMatches:startedProc)
                        didUpdateBuf = false
                        cont.resume(throwing:err)
                    } catch is CancellationError {
                        // If the server acknowledged stopReason="cancelled" cleanly, keep the warm ACP process alive.
                        let timedOutCancel = self.lock.withLock {
                            guard let at = self.agyACPCancelledAt else { return false }
                            return Date().timeIntervalSince(at) >= 1.4
                        }
                        if timedOutCancel, let p = startedProc {
                            self.closeACP(ifMatches:p)
                            didUpdateBuf = false
                        }
                        cont.resume(throwing:CancellationError())
                    } catch {
                        // On mid-turn timeout or stream desync, reset session state cleanly so next turn starts fresh.
                        if let p = startedProc {
                            self.closeACP(ifMatches:p)
                            didUpdateBuf = false
                        }
                        let diag = self.agyACPStderr.lastDiagnostic()
                        if let mf = error as? ModelFailure, !diag.isEmpty, mf.description == "CLI session closed unexpectedly." {
                            cont.resume(throwing:ModelFailure(description:"CLI session closed unexpectedly\(diag)."))
                        } else {
                            cont.resume(throwing:error)
                        }
                    }
                }
            }
        } onCancel: {
            if let sid = cancelBox.get() {
                self.cancelACPSessionIfActive(sid)
            } else {
                self.cancelActive()
            }
        }
    }

    private func cancelAgyStream(ifMatches target:Process?) {
        let old:Process? = lock.withLock {
            agyStreamCancelled = true
            guard let p = agyProc, target == nil || p === target else {return nil}
            agyProc = nil; agyIn = nil; agyOut = nil; agyBuffer = Data(); agyModel = ""; agyTurnCount = 0
            if activeProcess === p {activeProcess = nil}
            return p
        }
        if let old, old.isRunning {old.terminate()}
    }

    private func askAntigravityStreamJSON(bin:String, model:String, capabilities:CLICapabilities?, system:String, context:String, actions:[String], image:CGImage?, requireImageRead:Bool = true, lineDSL:Bool = false) async throws -> String {
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:.antigravity) : model
        let imgFile = writeTempJPEG(image)
        if image != nil && imgFile == nil {throw ModelFailure(description:"Could not prepare the window image for Antigravity.")}
        defer {if let imgFile {try? FileManager.default.removeItem(at:imgFile)}}

        let visionPrompt:String
        if let imgFile, requireImageRead {
            visionPrompt = "\nAn annotated screenshot of the active window (with 0..1000 grid lines and numbered badges) is at \(imgFile.path). Call read_file on that image first, then output ONLY the JSON object."
        } else if let imgFile {
            visionPrompt = "\nAn annotated screenshot (with 0..1000 grid lines and numbered badges) is at \(imgFile.path). Answer immediately with ONLY the raw JSON object if Active URL, Numbered controls, and Visible screen text @(x,y) are sufficient; if the task requires visual, spatial, layout, or color inspection, call read_file on \(imgFile.path) first."
        } else {
            visionPrompt = "\nDo NOT call any tools or read any files. Use the provided Active URL, Numbered controls, and Visible screen text @(x,y) coordinates to reply immediately with ONLY the raw JSON object."
        }

        final class AgyProcBox: @unchecked Sendable {
            let lock = NSLock()
            var proc:Process?
            var cancelled = false
            func set(_ p:Process) { lock.withLock { proc = p } }
            func markCancelled() -> Process? { lock.withLock { cancelled = true; return proc } }
            func wasCancelled() -> Bool { lock.withLock { cancelled } }
        }
        let procBox = AgyProcBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos:.userInitiated).async {
                    self.agyStreamSemaphore.wait()
                    defer { self.agyStreamSemaphore.signal() }
                    if Task.isCancelled || procBox.wasCancelled() {
                        cont.resume(throwing:CancellationError())
                        return
                    }
                    var startedProc:Process?
                    do {
                        let (proc, inHandle, outHandle, turnNum, initialBuf) = try self.checkoutAgy(bin:bin, model:chosen, capabilities:capabilities)
                        startedProc = proc
                        procBox.set(proc)
                        if Task.isCancelled || procBox.wasCancelled() {
                            self.cancelAgyStream(ifMatches:proc)
                            cont.resume(throwing:CancellationError())
                            return
                        }

                        let formatPrompt = lineDSL
                            ? "\(visionPrompt)\n\(context)"
                            : (turnNum == 0
                                ? "Mac agent. No tools unless image path given. \(self.batchInstruction(actions:actions))\(visionPrompt)\n\(context)"
                                : "Actions: \(actions.joined(separator:",")).\(visionPrompt)\n\(context)")

                        let fullPrompt = lineDSL
                            ? system + "\nUse the supplied image file when requested.\n" + formatPrompt
                            : system + "\nUse only the supplied screenshot file when requested. Do not perform desktop actions yourself. After each directional key, inspect the next frame before choosing a move. If an image cannot be read, report that limitation.\n" + formatPrompt
                        let payload:[String:Any] = ["event":"user","message":["content":fullPrompt]]
                        var line = try JSONSerialization.data(withJSONObject:payload)
                        line.append(10)
                        try inHandle.write(contentsOf:line)

                        var localBuf = initialBuf
                        defer {
                            let shouldRotate:Bool = self.lock.withLock {
                                guard self.agyProc === proc else {return false}
                                self.agyBuffer = localBuf
                                if self.activeProcess === proc {self.activeProcess = nil}
                                return self.agyTurnCount >= 10
                            }
                            // Rotate after 10 turns so warm session stays fast across multiple tasks without context bloat.
                            if shouldRotate {
                                self.closeAgy(ifMatches:proc)
                                self.prewarm(backend:.antigravity, model:chosen)
                            }
                        }

                        while true {
                            if Task.isCancelled || procBox.wasCancelled() {
                                throw CancellationError()
                            }
                            let ev = try Self.readJSONLine(from:outHandle, buffer:&localBuf, timeout:75)
                            if ev["event"] as? String == "result", let res = ev["result"] as? [String:Any] {
                                let status = res["status"] as? String ?? ""
                                if status != "SUCCESS" {
                                    let err = res["error"] as? String ?? "Antigravity CLI returned \(status)."
                                    throw ModelFailure(description:CLILocator.friendlyCLIError(err))
                                }
                                let text = res["response"] as? String ?? ""
                                cont.resume(returning:text)
                                return
                            }
                        }
                    } catch {
                        let cancelled = procBox.wasCancelled() || error is CancellationError
                        self.closeAgy(ifMatches:startedProc)
                        if cancelled {
                            cont.resume(throwing:CancellationError())
                        } else {
                            let diag = self.agyStderr.lastDiagnostic()
                            if let mf = error as? ModelFailure, !diag.isEmpty, mf.description == "CLI session closed unexpectedly." {
                                cont.resume(throwing:ModelFailure(description:"CLI session closed unexpectedly\(diag)."))
                            } else {
                                cont.resume(throwing:error)
                            }
                        }
                    }
                }
            }
        } onCancel: {
            let p = procBox.markCancelled()
            if let p { self.cancelAgyStream(ifMatches:p) }
        }
    }

    /// Scrub dead ephemeral proxy environment variables (e.g. if Blueski was launched from an IDE/sandbox shell
    /// whose temporary localhost proxy & CA cert file exited after launch), and optionally scrub provider API keys.
    static func cleanSubprocessEnvironment(from base:[String:String] = ProcessInfo.processInfo.environment, scrubAPIKeys:Bool = false) -> [String:String] {
        var env = base
        let caPath = env["SSL_CERT_FILE"] ?? env["CURL_CA_BUNDLE"] ?? env["REQUESTS_CA_BUNDLE"] ?? ""
        let proxyVal = (env["HTTPS_PROXY"] ?? env["https_proxy"] ?? env["HTTP_PROXY"] ?? env["http_proxy"] ?? "").lowercased()
        let deadTempProxy = (!caPath.isEmpty && !FileManager.default.fileExists(atPath:caPath))
            || (proxyVal.contains("127.0.0.1") && caPath.contains("proxy_cert_"))
        if deadTempProxy {
            for k in ["HTTP_PROXY","HTTPS_PROXY","http_proxy","https_proxy","ALL_PROXY","all_proxy",
                      "SSL_CERT_FILE","CURL_CA_BUNDLE","REQUESTS_CA_BUNDLE","AWS_CA_BUNDLE",
                      "NODE_EXTRA_CA_CERTS","PIP_CERT","GIT_SSL_CAINFO","GRPC_DEFAULT_SSL_ROOTS_FILE_PATH","npm_config_cafile"] {
                env.removeValue(forKey:k)
            }
        }
        if scrubAPIKeys {
            for k in ["OPENAI_API_KEY","CODEX_API_KEY","OPENROUTER_API_KEY","GEMINI_API_KEY","AI_GATEWAY_API_KEY","ANTHROPIC_API_KEY"] {
                env.removeValue(forKey:k)
            }
        }
        return env
    }

    private func closeAgy(ifMatches target:Process?) {
        let old:Process? = lock.withLock {
            guard target == nil || agyProc === target else {return nil}
            let p = agyProc
            agyProc = nil; agyIn = nil; agyOut = nil; agyBuffer = Data(); agyModel = ""; agyTurnCount = 0
            if activeProcess === p {activeProcess = nil}
            return p
        }
        if let old, old.isRunning {old.terminate()}
    }

    private func closeClaude(ifMatches target:Process?) {
        let old:Process? = lock.withLock {
            guard target == nil || claudeProc === target else {return nil}
            let p = claudeProc
            claudeProc = nil; claudeIn = nil; claudeOut = nil; claudeBuffer = Data(); claudeModel = ""; claudeTurnCount = 0
            if claudeActiveProc === p {claudeActiveProc = nil}
            if activeProcess === p {activeProcess = nil}
            return p
        }
        if let old, old.isRunning {old.terminate()}
    }

    private func ensureAgyLocked(bin:String, model:String, capabilities:CLICapabilities?) throws -> (Process, FileHandle, FileHandle) {
        if let p = agyProc, p.isRunning, agyModel == model, let inH = agyIn, let outH = agyOut {
            return (p, inH, outH)
        }
        if let old = agyProc, old.isRunning {old.terminate()}
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath:bin)
        proc.currentDirectoryURL = visionDir
        proc.environment = Self.cleanSubprocessEnvironment(scrubAPIKeys:true)
        proc.arguments = Self.agyArguments(model:model, visionDir:visionDir.path, capabilities:capabilities)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        agyStderr.clear()
        try proc.run()
        agyStderr.drainAsync(handle:errPipe.fileHandleForReading)
        agyProc = proc
        agyIn = inPipe.fileHandleForWriting
        agyOut = outPipe.fileHandleForReading
        agyBuffer = Data()
        agyModel = model
        agyTurnCount = 0
        agyStreamCancelled = false
        return (proc, inPipe.fileHandleForWriting, outPipe.fileHandleForReading)
    }

    private func ensureAgy(bin:String, model:String, capabilities:CLICapabilities?) throws -> Process {
        try lock.withLock { try ensureAgyLocked(bin:bin, model:model, capabilities:capabilities).0 }
    }

    private func checkoutAgy(bin:String, model:String, capabilities:CLICapabilities?) throws -> (Process, FileHandle, FileHandle, Int, Data) {
        try lock.withLock {
            let (proc, inH, outH) = try ensureAgyLocked(bin:bin, model:model, capabilities:capabilities)
            activeProcess = proc
            let turnNum = agyTurnCount
            agyTurnCount += 1
            let buf = agyBuffer
            agyBuffer = Data()
            return (proc, inH, outH, turnNum, buf)
        }
    }

    private func claudeTimeout(for model:String) -> TimeInterval {
        let low = model.lowercased()
        return (low.contains("haiku") || low.contains("sonnet")) ? 45 : 75
    }

    private func askClaude(model:String, system:String, context:String, actions:[String], image:CGImage?, onDelta:(@Sendable (String) -> Void)? = nil) async throws -> String {
        guard let bin = binaryResolver(.claudeCode) else {
            throw ModelFailure(description:"Claude Code CLI (claude) not found.")
        }
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:.claudeCode) : model
        let caps = CLICapabilities.resolve(executable:bin, backend:.claudeCode)
        let fullText = "\(system)\n\n\(batchInstruction(actions:actions))\n\n\(context)"
        var blocks:[[String:Any]] = []
        if let image, let jpeg = WindowReader.jpegData(image, quality:0.78) {
            blocks.append([
                "type":"image",
                "source":[
                    "type":"base64",
                    "media_type":"image/jpeg",
                    "data":jpeg.base64EncodedString()
                ]
            ])
        }
        blocks.append(["type":"text","text":fullText])
        let payload:[String:Any] = [
            "type":"user",
            "message":["role":"user","content":blocks]
        ]
        var encodedLine = try JSONSerialization.data(withJSONObject:payload)
        encodedLine.append(10)
        let lineData = encodedLine
        let timeoutSec = claudeTimeout(for:chosen)

        final class ClaudeProcBox: @unchecked Sendable {
            let lock = NSLock()
            var proc:Process?
            var cancelled = false
            func set(_ p:Process) { lock.withLock { proc = p } }
            func markCancelled() -> Process? { lock.withLock { cancelled = true; return proc } }
            func wasCancelled() -> Bool { lock.withLock { cancelled } }
        }
        let procBox = ClaudeProcBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos:.userInitiated).async {
                    self.claudeRPCSemaphore.wait()
                    defer { self.claudeRPCSemaphore.signal() }
                    if Task.isCancelled || procBox.wasCancelled() {
                        cont.resume(throwing:CancellationError())
                        return
                    }
                    var startedProc:Process?
                    do {
                        let (proc, inHandle, outHandle, initialBuf) = try self.checkoutClaude(bin:bin, model:chosen, capabilities:caps)
                        startedProc = proc
                        procBox.set(proc)
                        if Task.isCancelled || procBox.wasCancelled() {
                            self.closeClaude(ifMatches:proc)
                            cont.resume(throwing:CancellationError())
                            return
                        }
                        try inHandle.write(contentsOf:lineData)

                        var localBuf = initialBuf
                        var sawPartial = false
                        var streamedChunks:[String] = []
                        var assistantChunks:[String] = []
                        defer {
                            let shouldRotate:Bool = self.lock.withLock {
                                guard self.claudeProc === proc else {return false}
                                self.claudeBuffer = localBuf
                                if self.claudeActiveProc === proc {self.claudeActiveProc = nil}
                                if self.activeProcess === proc {self.activeProcess = nil}
                                return self.claudeTurnCount >= Self.maxClaudeTurns
                            }
                            if shouldRotate {
                                self.closeClaude(ifMatches:proc)
                            }
                        }

                        while true {
                            if Task.isCancelled || procBox.wasCancelled() {
                                throw CancellationError()
                            }
                            let ev = try Self.readJSONLine(from:outHandle, buffer:&localBuf, timeout:timeoutSec)
                            let parsed = Self.parseClaudeStreamEvent(ev, sawPartialDelta:sawPartial)
                            if let d = parsed.delta {
                                sawPartial = true
                                streamedChunks.append(d)
                                onDelta?(d)
                            } else if let a = parsed.fallbackAssistantText {
                                assistantChunks.append(a)
                                onDelta?(a)
                            }
                            if parsed.finished {
                                if let err = parsed.error {
                                    throw ModelFailure(description:err)
                                }
                                let final:String
                                if !streamedChunks.isEmpty {
                                    final = streamedChunks.joined()
                                } else if let res = parsed.resultText, !res.isEmpty {
                                    final = res
                                } else {
                                    final = assistantChunks.joined()
                                }
                                cont.resume(returning:final)
                                return
                            }
                        }
                    } catch {
                        let cancelled = procBox.wasCancelled() || error is CancellationError
                        self.closeClaude(ifMatches:startedProc)
                        if cancelled {
                            cont.resume(throwing:CancellationError())
                        } else {
                            let diag = self.claudeStderr.lastDiagnostic()
                            if let mf = error as? ModelFailure, !diag.isEmpty, mf.description == "CLI session closed unexpectedly." {
                                cont.resume(throwing:ModelFailure(description:"CLI session closed unexpectedly\(diag)."))
                            } else {
                                cont.resume(throwing:error)
                            }
                        }
                    }
                }
            }
        } onCancel: {
            if let p = procBox.markCancelled() {
                self.closeClaude(ifMatches:p)
            }
        }
    }

    /// Open a live delta stream over warm Claude Code (`--include-partial-messages` when supported, falling back to result text).
    func startClaudeStream(
        model:String,
        system:String,
        context:String,
        actions:[String],
        image:CGImage?
    ) throws -> (stream:AsyncThrowingStream<String, Error>, cancel:@Sendable () -> Void) {
        guard binaryResolver(.claudeCode) != nil else {
            throw ModelFailure(description:"Claude Code CLI (claude) not found.")
        }
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:.claudeCode) : model
        final class StreamBox: @unchecked Sendable {
            let continuation:AsyncThrowingStream<String, Error>.Continuation
            var cancelledEarly = false
            var emittedAny = false
            let lock = NSLock()
            init(continuation:AsyncThrowingStream<String, Error>.Continuation) {
                self.continuation = continuation
            }
        }
        var streamCont:AsyncThrowingStream<String, Error>.Continuation!
        let stream = AsyncThrowingStream<String, Error> { streamCont = $0 }
        let box = StreamBox(continuation:streamCont)

        let workerTask = Task.detached(priority:.userInitiated) { [self] in
            do {
                let final = try await self.askClaude(
                    model:chosen,
                    system:system,
                    context:context,
                    actions:actions,
                    image:image,
                    onDelta:{ delta in
                        let halted = box.lock.withLock { () -> Bool in
                            if box.cancelledEarly { return true }
                            box.emittedAny = true
                            return false
                        }
                        if !halted {
                            box.continuation.yield(delta)
                        }
                    }
                )
                let (halted, emitted) = box.lock.withLock { (box.cancelledEarly, box.emittedAny) }
                if !halted && !emitted && !final.isEmpty {
                    box.continuation.yield(final)
                }
                box.continuation.finish()
            } catch {
                let halted = box.lock.withLock { box.cancelledEarly }
                if halted || error is CancellationError {
                    box.continuation.finish()
                } else {
                    box.continuation.finish(throwing:error)
                }
            }
        }
        let cancelFn:@Sendable () -> Void = {
            box.lock.withLock { box.cancelledEarly = true }
            workerTask.cancel()
        }
        return (stream, cancelFn)
    }

    private func ensureClaudeLocked(bin:String, model:String, capabilities:CLICapabilities?) throws -> (Process, FileHandle, FileHandle) {
        if let p = claudeProc, p.isRunning, claudeModel == model, let inH = claudeIn, let outH = claudeOut {
            return (p, inH, outH)
        }
        if let old = claudeProc, old.isRunning {old.terminate()}
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath:bin)
        proc.currentDirectoryURL = visionDir
        proc.environment = Self.cleanSubprocessEnvironment(scrubAPIKeys:true)
        proc.arguments = Self.claudeArguments(model:model, capabilities:capabilities)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        claudeStderr.clear()
        try proc.run()
        claudeStderr.drainAsync(handle:errPipe.fileHandleForReading)
        claudeProc = proc
        claudeIn = inPipe.fileHandleForWriting
        claudeOut = outPipe.fileHandleForReading
        claudeBuffer = Data()
        claudeModel = model
        claudeTurnCount = 0
        claudeCancelRequested = false
        return (proc, inPipe.fileHandleForWriting, outPipe.fileHandleForReading)
    }

    private func ensureClaude(bin:String, model:String, capabilities:CLICapabilities?) throws -> Process {
        try lock.withLock { try ensureClaudeLocked(bin:bin, model:model, capabilities:capabilities).0 }
    }

    private func checkoutClaude(bin:String, model:String, capabilities:CLICapabilities?) throws -> (Process, FileHandle, FileHandle, Data) {
        try lock.withLock {
            let (proc, inH, outH) = try ensureClaudeLocked(bin:bin, model:model, capabilities:capabilities)
            activeProcess = proc
            claudeActiveProc = proc
            claudeTurnCount += 1
            let buf = claudeBuffer
            claudeBuffer = Data()
            return (proc, inH, outH, buf)
        }
    }

    static func codexExecArguments(model:String, schemaPath:String, outPath:String, imagePath:String?, capabilities:CLICapabilities? = nil) -> [String] {
        var args = ["exec"]
        if capabilities?.supportsExecEphemeral ?? true {
            args.append("--ephemeral")
        }
        args.append("--skip-git-repo-check")
        if capabilities?.supportsExecIgnoreUserConfig ?? true {
            args.append("--ignore-user-config")
        }
        args += [
            "-s","read-only",
            "-c","model_reasoning_effort=\"low\"",
            "-m",model
        ]
        if capabilities?.supportsExecOutputSchema ?? true {
            args += ["--output-schema",schemaPath]
        }
        args += ["-o",outPath]
        if let imagePath { args += ["-i",imagePath] }
        args.append("-")
        return args
    }

    private func askCodex(model:String, system:String, context:String, actions:[String], image:CGImage?) async throws -> String {
        guard let bin = binaryResolver(.codexCLI) else {
            throw ModelFailure(description:"Codex CLI not found.")
        }
        let chosen = model.isEmpty ? CLILocator.defaultModel(for:.codexCLI) : model
        let caps = CLICapabilities.resolve(executable:bin, backend:.codexCLI)
        let imgFile = writeTempJPEG(image)
        let schemaFile = visionDir.appendingPathComponent("schema-\(UUID().uuidString.prefix(8)).json")
        let outFile = visionDir.appendingPathComponent("out-\(UUID().uuidString.prefix(8)).json")
        defer {
            if let imgFile {try? FileManager.default.removeItem(at:imgFile)}
            try? FileManager.default.removeItem(at:schemaFile)
            try? FileManager.default.removeItem(at:outFile)
        }
        if caps.supportsExecOutputSchema {
            let schema = ModelConfig.batchSchema(actions:actions)
            let schemaData = try JSONSerialization.data(withJSONObject:schema)
            try schemaData.write(to:schemaFile, options:.atomic)
            try? FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:schemaFile.path)
        }
        let args = Self.codexExecArguments(
            model:chosen,
            schemaPath:schemaFile.path,
            outPath:outFile.path,
            imagePath:imgFile?.path,
            capabilities:caps
        )
        let prompt = "\(system)\n\n\(batchInstruction(actions:actions))\n\n\(context)"

        _ = try await CLILocator.runOneShot(executable:bin, args:args, stdin:Data(prompt.utf8), timeout:60, scrubAPIKeys:true)
        guard let resultData = try? Data(contentsOf:outFile),
              let resultText = String(data:resultData, encoding:.utf8),
              !resultText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw ModelFailure(description:"Codex CLI returned an empty response.")
        }
        return resultText
    }
}
