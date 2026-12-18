import AppKit
import AVFoundation
import CryptoKit
import Foundation
import SwiftUI
import Speech

private let accentSky = Color(red: 0.46, green: 0.86, blue: 1.0)

// MARK: - Signed Manifest Updater (Pure Swift CryptoKit Ed25519 + SHA-256)

struct UpdateManifest: Codable, Equatable {
    let version: String
    let build: Int
    let minMacOS: String
    let zipURL: String
    let sha256: String
    let notes: String
}

struct SignedUpdateEnvelope: Codable {
    let manifestBase64: String
    let signatureBase64: String
    let keyID: String?
}

enum UpdateCheckOutcome: Equatable {
    case upToDate(current: String)
    case available(UpdateManifest)
    case failed(String)
}

enum UpdateVerifyError: LocalizedError, Equatable {
    case invalidManifestURL
    case untrustedDownloadURL
    case missingPublicKey
    case invalidSignature
    case sha256Mismatch
    case unsupportedMacOS(String)
    case httpError(Int)

    var errorDescription: String? {
        switch self {
        case .invalidManifestURL: return "Update manifest URL must use HTTPS."
        case .untrustedDownloadURL: return "Release download URL must use HTTPS."
        case .missingPublicKey: return "Release signing public key is not configured for this local build."
        case .invalidSignature: return "Update manifest signature failed Ed25519 verification."
        case .sha256Mismatch: return "Downloaded update failed SHA-256 integrity verification."
        case .unsupportedMacOS(let req): return "Update requires macOS \(req) or newer."
        case .httpError(let code): return "Update check failed (HTTP \(code))."
        }
    }
}

private final class HTTPSRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowedHosts: Set<String>
    init(initialHost: String?) {
        var hosts: Set<String> = [
            "github.com",
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com"
        ]
        if let h = initialHost?.lowercased(), !h.isEmpty { hosts.insert(h) }
        self.allowedHosts = hosts
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedHosts.contains(host) else {
            completionHandler(nil)
            return
        }
        var clean = request
        clean.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(clean)
    }
}

enum BlueskiUpdater {
    static let manifestURLKey = "updateManifestURL"
    static let defaultManifestURL = "https://github.com/gvbytes/BlueSki/releases/latest/download/update-manifest.signed.json"
    /// Optional Base64-encoded 32-byte Curve25519 public key embedded in official signed builds via `Info.plist` (`BlueskiUpdatePublicKey`).
    static var pinnedPublicKeyBase64: String {
        (Bundle.main.object(forInfoDictionaryKey: "BlueskiUpdatePublicKey") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
    }

    static var currentBuild: Int {
        Int((Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "46") ?? 46
    }

    /// Strict Ed25519 verification of a manifest JSON payload against a Base64 32-byte raw Curve25519 public key.
    static func verifyManifest(
        manifestData: Data,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws -> UpdateManifest {
        guard !publicKeyBase64.isEmpty,
              let keyBytes = Data(base64Encoded: publicKeyBase64),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else {
            throw UpdateVerifyError.missingPublicKey
        }
        guard let sigBytes = Data(base64Encoded: signatureBase64),
              pubKey.isValidSignature(sigBytes, for: manifestData) else {
            throw UpdateVerifyError.invalidSignature
        }
        let manifest = try JSONDecoder().decode(UpdateManifest.self, from: manifestData)
        guard let dlURL = URL(string: manifest.zipURL), dlURL.scheme?.lowercased() == "https" else {
            throw UpdateVerifyError.untrustedDownloadURL
        }
        let hex = manifest.sha256.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else {
            throw UpdateVerifyError.sha256Mismatch
        }
        return manifest
    }

    /// Verify a signed envelope (`manifestBase64` + `signatureBase64`).
    static func verifyEnvelope(_ data: Data, publicKeyBase64: String) throws -> UpdateManifest {
        let env = try JSONDecoder().decode(SignedUpdateEnvelope.self, from: data)
        guard let payload = Data(base64Encoded: env.manifestBase64) else {
            throw UpdateVerifyError.invalidSignature
        }
        return try verifyManifest(manifestData: payload, signatureBase64: env.signatureBase64, publicKeyBase64: publicKeyBase64)
    }

    /// Verify downloaded bytes match expected lowercase hex SHA-256 digest.
    static func verifySHA256(data: Data, expectedHex: String) throws {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let normalized = expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, digest == normalized else {
            throw UpdateVerifyError.sha256Mismatch
        }
    }

    /// Semantic version + build comparison (handles optional `-prerelease` / `+meta` suffixes).
    static func isNewer(remoteVersion: String, remoteBuild: Int, currentVersion: String, currentBuild: Int) -> Bool {
        func parse(_ raw: String) -> (nums: [Int], prerelease: String?) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let noBuild = trimmed.split(separator: "+", maxSplits: 1).first.map(String.init) ?? trimmed
            let parts = noBuild.split(separator: "-", maxSplits: 1)
            let nums = (parts.first ?? "").split(separator: ".").compactMap { Int($0) }
            let pre = parts.count > 1 ? String(parts[1]) : nil
            return (nums, pre)
        }
        let r = parse(remoteVersion)
        let c = parse(currentVersion)
        let count = max(r.nums.count, c.nums.count)
        for i in 0..<count {
            let a = i < r.nums.count ? r.nums[i] : 0
            let b = i < c.nums.count ? c.nums[i] : 0
            if a != b { return a > b }
        }
        if (r.prerelease == nil) != (c.prerelease == nil) {
            return r.prerelease == nil
        }
        return remoteBuild > currentBuild
    }

    /// Check the configured HTTPS signed manifest endpoint. Sends zero commands, keys, screenshots, or telemetry.
    static func checkForUpdates(customManifestURL: String? = nil, publicKeyOverride: String? = nil) async -> UpdateCheckOutcome {
        let rawURL = (customManifestURL ?? UserDefaults.standard.string(forKey: manifestURLKey) ?? defaultManifestURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL), url.scheme?.lowercased() == "https" else {
            return .failed(UpdateVerifyError.invalidManifestURL.localizedDescription)
        }
        let pubKey = (publicKeyOverride ?? pinnedPublicKeyBase64).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pubKey.isEmpty else {
            return .failed("Local source build (v\(currentVersion) build \(currentBuild)): no release signing key embedded. Rebuild via ./scripts/build.sh or download a signed release.")
        }
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        let redirectDelegate = HTTPSRedirectDelegate(initialHost: url.host)
        let session = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue("Blueski/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                return .failed(UpdateVerifyError.httpError(code).localizedDescription)
            }
            let manifest = try verifyEnvelope(data, publicKeyBase64: pubKey)
            let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            let reqMajor = Int(manifest.minMacOS.split(separator: ".").first ?? "14") ?? 14
            if osMajor < reqMajor {
                return .failed(UpdateVerifyError.unsupportedMacOS(manifest.minMacOS).localizedDescription)
            }
            if isNewer(remoteVersion: manifest.version, remoteBuild: manifest.build, currentVersion: currentVersion, currentBuild: currentBuild) {
                return .available(manifest)
            }
            return .upToDate(current: "v\(currentVersion) (build \(currentBuild))")
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

// MARK: - Scripted Offline Dry-Run Demo Mode (Zero Keys, Zero Real Clicks)

@MainActor enum DemoPlanner {
    static let sampleSteps: [String] = [
        "1. Flying Companion glides to target",
        "2. Click-through cyan Marks highlight region",
        "3. Visual Confirm Pill asks before acting (zero clicks posted)"
    ]

    /// Run a 100% offline, zero-mutation interactive visual demo showcasing Flying Companion, Marks, and ConfirmPill.
    static func runDryDemo(on session: Session) {
        let savedMode = session.demoRestoreMode ?? session.executionMode
        session.stop("Starting safe dry-run demo…")
        session.demoRestoreMode = savedMode
        session.executionMode = .dryRun
        session.expanded = false
        session.toastVisible = true
        session.status = "Demo · Dry-run active (no clicks or API calls)"

        let bounds = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let cgBounds = CGRect(x: bounds.minX, y: 80, width: bounds.width, height: max(400, bounds.height - 80))
        let pt1 = CGPoint(x: cgBounds.midX - 140, y: cgBounds.minY + 180)
        let pt2 = CGPoint(x: cgBounds.midX + 90, y: cgBounds.minY + 260)

        session.companion.fly(to: pt1, mood: .thinking, label: "Demo · Inspecting")
        session.marks.drawLabel(normX: 380, normY: 160, text: "Blueski Scripted Demo · Dry-run only", in: cgBounds)

        let token = session.generation
        session.run = Task { @MainActor [weak session] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard let session, session.generation == token, !Task.isCancelled else { return }
            session.companion.fly(to: pt2, mood: .hovering, label: "Demo · Target")
            session.marks.drawCircle(normX: 560, normY: 320, normR: 48, text: "Sample target (no click)", in: cgBounds)
            session.status = "Demo · Review confirmation pill (Approve or Cancel)"
            _ = session.prepare(
                "Demo preview · Would click sample button here. Zero real clicks will be sent.",
                targetPoint: pt2,
                normPoint: nil,
                sensitive: false
            ) { [weak session] in
                await MainActor.run {
                    if let session, let restore = session.demoRestoreMode {
                        session.executionMode = restore
                        session.demoRestoreMode = nil
                    }
                }
                return "Demo complete! Restored \(savedMode.rawValue) mode."
            }
        }
    }
}

// MARK: - 3-Step Native Onboarding Sheet

@MainActor final class OnboardingController: NSObject, NSWindowDelegate {
    static let completedKey = "onboardingCompletedV26"
    private var window: NSWindow?

    static var shouldShowOnLaunch: Bool {
        !UserDefaults.standard.bool(forKey: completedKey)
            && UserDefaults.standard.string(forKey: "selectedBackend") == nil
            && !CommandLine.arguments.contains("--smoke-ui")
            && !CommandLine.arguments.contains("--check-control")
            && !CommandLine.arguments.contains("--doctor")
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }

    func present(session: Session) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let view = OnboardingView(session: session) { [weak self] in
            UserDefaults.standard.set(true, forKey: Self.completedKey)
            self?.window?.close()
            self?.window = nil
        }
        let host = NSHostingView(rootView: view)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 500),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.title = "Welcome to Blueski"
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        w.contentView = host
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window = w
    }
}

private struct OnboardingView: View {
    @ObservedObject var session: Session
    let onFinish: () -> Void
    @State private var step = 1
    @State private var acceptedDisclosure = false
    @State private var probes: [LocalServerProbe] = []
    @State private var axOK = AXIsProcessTrusted()
    @State private var screenOK = CGPreflightScreenCaptureAccess()
    @State private var micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var speechOK = SFSpeechRecognizer.authorizationStatus() == .authorized

    private func refreshPerms() {
        axOK = AXIsProcessTrusted()
        screenOK = CGPreflightScreenCaptureAccess()
        micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speechOK = SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                BlueskiOrbView(size: 38, state: .idle, trusted: axOK)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Blueski Setup · Step \(step) of 3")
                        .font(.system(size: 16, weight: .bold))
                    Text(step == 1 ? "Privacy & macOS Permissions" : step == 2 ? "Choose Your AI Brain" : "Try a Safe Scripted Demo")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 5) {
                    ForEach(1...3, id: \.self) { idx in
                        Capsule()
                            .fill(idx <= step ? accentSky : Color.white.opacity(0.18))
                            .frame(width: idx == step ? 22 : 8, height: 5)
                    }
                }
            }

            Divider()

            if step == 1 {
                ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("What leaves your Mac")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("• Built-in commands, Saved Routines, Apple Intelligence, Local Whisper, and loopback (127.0.0.1) Ollama/LM Studio/vLLM servers stay on your Mac. Apple Speech runs on-device when supported by your selected language, or may use Apple's speech servers otherwise.\n• Cloud providers (Codex, Claude Code, Antigravity, OpenAI, Gemini, OpenRouter) receive only the active window screenshot, accessibility labels, and your request when invoked.\n• Password fields (AXSecureTextField) and apps excluded via Vision right-click are never captured or sent.\n• Press Esc twice from any app to stop immediately and release all held keys.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("I understand what Blueski shares with my chosen provider.", isOn: $acceptedDisclosure)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12, weight: .medium))

                    Divider()

                    Text("macOS Permissions (grant what you need)")
                        .font(.system(size: 12.5, weight: .semibold))
                    permRow("Accessibility", granted: axOK, desc: "Click buttons, type, scroll, and detect when you move the mouse.", pane: "Privacy_Accessibility")
                    permRow("Screen Recording", granted: screenOK, desc: "See the active window, OCR text, and verify clicks.", pane: "Privacy_ScreenCapture")
                    permRow("Microphone", granted: micOK, desc: "Voice commands & push-to-talk (Hold ⌥ Space).", pane: "Privacy_Microphone")
                    permRow("Speech Recognition", granted: speechOK, desc: "Transcribe commands with Apple Speech.", pane: "Privacy_SpeechRecognition")
                    Button("Refresh permission status") { refreshPerms() }
                        .font(.system(size: 11))
                        .foregroundStyle(accentSky)
                }
                }
            } else if step == 2 {
                ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Detected on this Mac — pick one now or try the offline Demo first:")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    VStack(spacing: 6) {
                        ForEach([Backend.codexCLI, .claudeCode, .antigravity, .apple], id: \.self) { b in
                            let ready = b == .apple ? LocalBrain.available : (CLILocator.binary(for: b) != nil)
                            let selected = session.provider.backend == b
                            Button {
                                session.provider.backend = b
                                session.provider.model = CLILocator.defaultModel(for: b)
                                session.provider.secret = ""
                                session.provider.savePreference()
                            } label: {
                                HStack {
                                    Circle().fill(ready ? Color.green : Color.gray.opacity(0.45)).frame(width: 7, height: 7)
                                    Text(b.rawValue).font(.system(size: 12.5, weight: .semibold))
                                    Spacer()
                                    Text(ready ? (selected ? "Selected ✓" : "Ready") : CLILocator.missingStatusLabel(for: b))
                                        .font(.system(size: 11))
                                        .foregroundStyle(selected ? accentSky : .secondary)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .background(selected ? accentSky.opacity(0.18) : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.plain)
                            .disabled(!ready)
                            .opacity(ready ? 1.0 : 0.55)
                        }
                    }

                    if !probes.isEmpty {
                        Text("Local Vision Servers (Ollama / LM Studio / vLLM)")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            ForEach(probes) { p in
                                Button {
                                    session.provider.backend = .local
                                    session.provider.model = p.models.first ?? p.preset.recommendedModel
                                    session.provider.port = p.port
                                    session.provider.secret = ""
                                    session.provider.savePreference()
                                } label: {
                                    HStack(spacing: 5) {
                                        Circle().fill(p.reachable ? Color.green : Color.gray.opacity(0.4)).frame(width: 6, height: 6)
                                        Text("\(p.preset.rawValue) :\(p.port)")
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background(Color.white.opacity(0.07), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    Text("You can also configure Gemini, OpenRouter, or OpenAI API keys anytime in Settings.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                }
                .task {
                    probes = await LocalModelDiscovery.probeAll()
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("See Blueski work safely before touching a single real app.")
                        .font(.system(size: 12.5, weight: .medium))
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(DemoPlanner.sampleSteps, id: \.self) { line in
                            Text(line).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

                    Button {
                        onFinish()
                        DemoPlanner.runDryDemo(on: session)
                    } label: {
                        Label("Run Safe Scripted Demo (No Key Needed)", systemImage: "play.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(accentSky, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)

                    Text("Shortcuts: Hold ⌥ Space to speak · Tap ⌥ Space to open drawer · Press Esc twice anywhere for emergency stop.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            Spacer()

            HStack {
                if step > 1 {
                    Button("Back") { step -= 1 }
                }
                Spacer()
                if step < 3 {
                    Button("Continue") { step += 1 }
                        .buttonStyle(.borderedProminent)
                        .disabled(step == 1 && !acceptedDisclosure)
                } else {
                    Button("Finish Setup") { onFinish() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(20)
        .frame(width: 520, height: 500)
        .preferredColorScheme(.dark)
        .onAppear { refreshPerms() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in refreshPerms() }
    }

    private func permRow(_ name: String, granted: Bool, desc: String, pane: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12, weight: .semibold))
                Text(desc).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button("Allow…") {
                    if pane == "Privacy_Accessibility" { session.requestPermission(); return }
                    if pane == "Privacy_Microphone", AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
                        AVCaptureDevice.requestAccess(for:.audio) { _ in
                            Task { @MainActor in refreshPerms() }
                        }
                        return
                    }
                    if pane == "Privacy_SpeechRecognition", SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                        SFSpeechRecognizer.requestAuthorization { _ in
                            Task { @MainActor in refreshPerms() }
                        }
                        return
                    }
                    if pane == "Privacy_ScreenCapture", CGRequestScreenCaptureAccess() { refreshPerms(); return }
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                        NSWorkspace.shared.open(url)
                    }
                }.font(.system(size: 11))
            }
        }
    }
}

// MARK: - Rich Menu Bar Popover

struct MenuBarPopoverView: View {
    @ObservedObject var s: Session
    let toggleOrbDrawer: () -> Void
    let openOnboarding: () -> Void
    let closePopover: () -> Void
    @State private var quickInput = ""
    @State private var updateMessage = ""
    @State private var availableUpdate: UpdateManifest?
    @State private var checkingUpdate = false
    @AppStorage("flyingCompanion") private var companionOn = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                BlueskiOrbView(size: 26, state: s.busy ? .acting : (s.handsFree ? .listening : .idle), trusted: s.trusted)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Blueski \(BlueskiUpdater.currentVersion)")
                        .font(.system(size: 13, weight: .bold))
                    Text("\(s.provider.backend.rawValue) · \(s.name)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if s.busy || s.handsFree {
                    Button("Stop") { s.stop() }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 6) {
                TextField("Ask, command, or run routine…", text: $quickInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit {
                        let cmd = quickInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cmd.isEmpty else { return }
                        quickInput = ""
                        closePopover()
                        // Allow macOS to finish dismissing the popover and returning focus to the target window.
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 120_000_000)
                            s.submit(cmd)
                        }
                    }
                Button {
                    closePopover()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        s.microphone()
                    }
                } label: {
                    Image(systemName: s.handsFree ? "mic.fill" : "mic")
                        .foregroundStyle(s.handsFree ? Color.orange : accentSky)
                }
                .help("Toggle voice")
            }

            Picker("Mode", selection: $s.executionMode) {
                ForEach(ExecutionMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(s.status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Flying companion overlay", isOn: $companionOn)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 11.5))
                    .onChange(of: companionOn) { _, val in
                        CompanionOverlay.enabled = val
                        if !val { s.companion.hide() }
                    }
                Toggle("Private session (zero memory)", isOn: $s.privateSession)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 11.5))
            }

            Divider()

            HStack(spacing: 8) {
                Button("Open Drawer") {
                    closePopover()
                    toggleOrbDrawer()
                }.font(.system(size: 11.5, weight: .medium))
                Button("Safe Demo") {
                    closePopover()
                    DemoPlanner.runDryDemo(on: s)
                }.font(.system(size: 11.5, weight: .medium)).foregroundStyle(accentSky)
                Spacer()
                Button("Setup…") {
                    closePopover()
                    openOnboarding()
                }.font(.system(size: 11.5))
            }

            HStack(spacing: 8) {
                Button(checkingUpdate ? "Checking…" : "Check for Updates") {
                    checkingUpdate = true
                    updateMessage = ""
                    availableUpdate = nil
                    Task {
                        let res = await BlueskiUpdater.checkForUpdates()
                        await MainActor.run {
                            checkingUpdate = false
                            switch res {
                            case .upToDate(let ver):
                                updateMessage = "Up to date (\(ver))."
                            case .available(let m):
                                availableUpdate = m
                                updateMessage = "Update v\(m.version) available: \(m.notes)"
                            case .failed(let msg):
                                updateMessage = msg
                            }
                        }
                    }
                }
                .disabled(checkingUpdate)
                .font(.system(size: 11))
                Spacer()
                Button("Quit") { s.stop(); NSApp.terminate(nil) }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            if !updateMessage.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(updateMessage)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let manifest = availableUpdate,
                       let url = URL(string: manifest.zipURL),
                       url.scheme?.lowercased() == "https" {
                        Button("Open Release (v\(manifest.version))") {
                            NSWorkspace.shared.open(url)
                            closePopover()
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accentSky)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 310)
        .preferredColorScheme(.dark)
    }
}
