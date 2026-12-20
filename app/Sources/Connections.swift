import SwiftUI

@MainActor struct Connections: View {
    enum Tab: String, CaseIterable, Identifiable {
        case brain = "Brain"
        case voice = "Voice"
        case automation = "Automation"
        case privacy = "Privacy"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .brain: return "sparkles"
            case .voice: return "waveform"
            case .automation: return "slider.horizontal.below.rectangle"
            case .privacy: return "lock.shield"
            }
        }
    }

    @ObservedObject var s: Session
    @ObservedObject private var soundStore = SoundTriggerStore.shared
    @ObservedObject private var soundMonitor = SoundTriggerMonitor.shared
    @AppStorage("speechPace") private var speechPace = SpeechPace.quick.rawValue
    @State private var soundFilter = ""
    @State private var selectedSoundID = ""
    @State private var newTriggerAction = ""
    @State private var newTriggerConfidence = 0.65
    @AppStorage("sttEngine") private var sttEngine = STTEngineKind.apple.rawValue
    @AppStorage("semanticPauses") private var semanticPauses = true
    @AppStorage(VoiceCues.enabledKey) private var voiceCuesEnabled = true
    @AppStorage("windowWatch") private var windowWatch = false
    @AppStorage("nativeRealtimeVoice") private var nativeRealtimeVoice = false
    @AppStorage("liveMediaConsentAccepted") private var liveMediaConsentAccepted = false
    @AppStorage("strictBlockingVerify") private var strictBlockingVerify = false
    @AppStorage("continuousFastLoop") private var continuousFastLoop = true
    @AppStorage("continuousSpeechChunks") private var continuousSpeechChunks = true

    @State var config: ModelConfig
    @State private var tab: Tab = .brain
    @State var models: [String] = []
    @State var message = ""
    @State var fetching = false
    @State private var editingCustomModel = false
    @State var reflexLearning = ReflexEngine.shared.isEnabled
    @State var showMemory = false
    @State var savedReflexes: [LearnedReflex] = []
    @State var saveKeyToKeychain = true
    @State var localProbes: [LocalServerProbe] = []
    @State var probingLocal = false
    @State var showAdvanced = false
    @State var pointerURL = PointerLaneClient.configuredURLString
    @State var pointerModel = PointerLaneClient.configuredModel
    @State var showNotesAndRoutines = false
    @State var appNoteDraft = ""
    @State var savedAppNotes: [AppNote] = []
    @State var savedRoutines: [SavedRoutine] = []
    @State var routineNameDraft = ""
    @State var routineStepsDraft = ""
    @State var routineError = ""
    @AppStorage("flyingCompanion") private var flyingCompanionOn = true
    @State private var hasSavedKey = false
    @State private var onDeviceLocales: Set<String> = []
    @State private var pointerMessage = ""

    // MARK: - Shared Design Primitives

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.048), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.085), lineWidth: 0.75)
        )
    }

    private func hairline() -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.075))
            .frame(height: 0.75)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 9.5, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(.white.opacity(0.46))
    }

    private func toggleRow(_ title: String, subtitle: String? = nil, tint: Color = mint, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.50))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(tint)
        }
    }

    private func glassField(_ placeholder: String, text: Binding<String>, secure: Bool = false) -> some View {
        Group {
            if secure {
                SecureField(placeholder, text: text)
            } else {
                TextField(placeholder, text: text)
            }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
        )
    }

    private func segmentedPills<T: Hashable>(_ items: [(T, String)], selection: Binding<T>) -> some View {
        HStack(spacing: 3) {
            ForEach(items, id: \.0) { value, label in
                let active = selection.wrappedValue == value
                Button {
                    selection.wrappedValue = value
                } label: {
                    Text(label)
                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? Color.black : Color.white.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(active ? mint : Color.clear)
                        )
                }
            }
        }
        .padding(3)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func backendPill(_ b: Backend) -> some View {
        let selected = config.backend == b
        let available = b.isSubscriptionCLI ? (CLILocator.binary(for: b) != nil) : (b == .apple ? LocalBrain.available : true)
        return Button {
            guard !fetching else { return }
            config.backend = b
            let saved = b.needsAPIKey ? KeychainStore.load(account: b.rawValue) : nil
            hasSavedKey = saved != nil
            config.secret = saved ?? ""
            config.model = CLILocator.defaultModel(for: b)
            models = CLILocator.presetModels(for: b)
            editingCustomModel = false
            message = ""
            if b == .local && localProbes.isEmpty {
                Task { localProbes = await LocalModelDiscovery.probeAll() }
            }
        } label: {
            HStack(spacing: 5) {
                if b.isSubscriptionCLI {
                    Circle()
                        .fill(available ? Color.green : Color.white.opacity(0.25))
                        .frame(width: 5.5, height: 5.5)
                }
                Text(b.rawValue)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
            }
            .padding(.horizontal, 10)
            .frame(height: 27)
            .background(
                selected ? mint.opacity(0.20) : Color.white.opacity(0.055),
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(selected ? mint.opacity(0.85) : Color.white.opacity(0.09), lineWidth: selected ? 1.1 : 0.75)
            )
            .foregroundStyle(selected ? mint : .white.opacity(0.84))
        }
    }

    private var conciseProviderStatus: (ok: Bool, text: String) {
        switch config.backend {
        case .apple:
            return LocalBrain.available
                ? (true, "On-device Apple Intelligence · free & private")
                : (false, "Apple Intelligence unavailable on this Mac")
        case .antigravity:
            return CLILocator.binary(for: .antigravity) != nil
                ? (true, "Warm Antigravity CLI · no API key needed")
                : (false, CLILocator.missingStatusLabel(for: .antigravity, concise: true))
        case .claudeCode:
            return CLILocator.binary(for: .claudeCode) != nil
                ? (true, "Claude Code subscription · warm stream + vision")
                : (false, CLILocator.missingStatusLabel(for: .claudeCode, concise: true))
        case .codexCLI:
            return CLILocator.binary(for: .codexCLI) != nil
                ? (true, "Persistent Codex daemon · warm Set-of-Mark vision")
                : (false, CLILocator.missingStatusLabel(for: .codexCLI, concise: true))
        case .local:
            return (true, "Loopback-only OpenAI-compatible server (127.0.0.1)")
        case .gemini, .openRouter, .openAI:
            let hasKey = !config.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasKey
                ? (true, "API key ready · stored only in macOS Keychain")
                : (false, "Enter your \(config.backend.rawValue) API key below")
        }
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top segmented tab bar
            HStack(spacing: 4) {
                ForEach(Tab.allCases) { item in
                    let active = tab == item
                    Button {
                        tab = item
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: item.icon)
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(item.rawValue)
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .foregroundStyle(active ? .white : .white.opacity(0.58))
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(active ? Color.white.opacity(0.13) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(active ? Color.white.opacity(0.14) : Color.clear, lineWidth: 0.75)
                        )
                    }
                }
            }
            .padding(3)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 10.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
            )

            // Active Tab Content
            Group {
                switch tab {
                case .brain: brainTab
                case .voice: voiceTab
                case .automation: automationTab
                case .privacy: privacyTab
                }
            }

            // Clean Footer Action Bar
            HStack(spacing: 10) {
                Button {
                    s.settingsOpen = false
                    s.focus = UUID()
                } label: {
                    Text("Cancel")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.07), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
                }

                Spacer()

                Button {
                    applySettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("Use \(config.backend.rawValue)")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .frame(height: 30)
                    .background(
                        (fetching || !config.ready) ? mint.opacity(0.35) : mint,
                        in: Capsule()
                    )
                }
                .disabled(fetching || !config.ready)
            }
            .padding(.top, 2)
        }
        .onAppear {
            models = CLILocator.presetModels(for: config.backend)
            if config.model.isEmpty { config.model = CLILocator.defaultModel(for: config.backend) }
            reflexLearning = ReflexEngine.shared.isEnabled
            savedReflexes = ReflexEngine.shared.list()
            savedAppNotes = AppNotesStore.shared.allNotes()
            appNoteDraft = AppNotesStore.shared.note(forBundleID: s.target?.bundleIdentifier) ?? ""
            savedRoutines = RoutineStore.shared.allRoutines()
            hasSavedKey = config.backend.needsAPIKey && KeychainStore.load(account: config.backend.rawValue) != nil
            onDeviceLocales = Set(SpeechLocaleOption.all.map(\.id).filter { Voice.supportsOnDevice(localeID: $0) })
            pointerURL = PointerLaneClient.configuredURLString
            pointerModel = PointerLaneClient.configuredModel
            if config.backend == .local && localProbes.isEmpty {
                Task { localProbes = await LocalModelDiscovery.probeAll() }
            }
        }
        .onChange(of: config.speechLocale) { _, val in
            UserDefaults.standard.set(val, forKey: "speechLocale")
            s.provider.speechLocale = val
        }
        .onChange(of: config.customPreferences) { _, val in
            UserDefaults.standard.set(val, forKey: "customPreferences")
            s.provider.customPreferences = val
        }
    }

    // MARK: - Tab 1: Brain

    private var brainTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            card {
                VStack(alignment: .leading, spacing: 8) {
                    sectionLabel("Subscriptions · No API Key")
                    HStack(spacing: 6) {
                        ForEach(Backend.subscriptionBackends, id: \.self) { backendPill($0) }
                        Spacer(minLength: 0)
                    }
                }

                hairline()

                VStack(alignment: .leading, spacing: 8) {
                    sectionLabel("API & Local")
                    HStack(spacing: 6) {
                        ForEach(Backend.directBackends, id: \.self) { backendPill($0) }
                        Spacer(minLength: 0)
                    }
                }
            }

            card {
                let status = conciseProviderStatus
                HStack(spacing: 7) {
                    Circle()
                        .fill(status.ok ? Color.green : Color.orange)
                        .frame(width: 6.5, height: 6.5)
                    Text(status.text)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(status.ok ? .white.opacity(0.84) : Color.orange)
                        .lineLimit(2)
                    Spacer()
                }
                .help(config.backend.isSubscriptionCLI ? CLILocator.statusSummary(for: config.backend) : status.text)

                if config.backend != .apple {
                    hairline()

                    // Single unified Model Selector (dropdown + refresh + optional custom edit)
                    let choices = models.isEmpty ? CLILocator.presetModels(for: config.backend) : models
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Text("Model")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.70))
                                .frame(width: 44, alignment: .leading)

                            if editingCustomModel || choices.isEmpty {
                                glassField("Model ID", text: $config.model)
                                if !choices.isEmpty {
                                    Button {
                                        editingCustomModel = false
                                    } label: {
                                        Image(systemName: "list.bullet")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.75))
                                            .frame(width: 30, height: 30)
                                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                    .help("Pick from model list")
                                }
                            } else {
                                Menu {
                                    ForEach(choices, id: \.self) { id in
                                        Button {
                                            config.model = id
                                        } label: {
                                            if config.effectiveModel == id {
                                                Label(id, systemImage: "checkmark")
                                            } else {
                                                Text(id)
                                            }
                                        }
                                    }
                                    Divider()
                                    Button("Custom model ID…") {
                                        editingCustomModel = true
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(config.effectiveModel.isEmpty ? "Choose model" : config.effectiveModel)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.55))
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 30)
                                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
                                    )
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)

                                Button {
                                    editingCustomModel = true
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.70))
                                        .frame(width: 30, height: 30)
                                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .help("Type a custom model ID")
                            }

                            Button {
                                loadProviderModels()
                            } label: {
                                Image(systemName: fetching ? "hourglass" : "arrow.clockwise")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(mint)
                                    .frame(width: 30, height: 30)
                                    .background(mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .disabled(fetching)
                            .help("Fetch available models")
                        }

                        if !message.isEmpty {
                            Text(message)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.58))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // Provider-specific controls
                    if config.backend == .codexCLI {
                        hairline()
                        toggleRow("Fast 2× speed tier", subtitle: "Use Codex priority tier when available", isOn: $config.fastTier)
                    } else if config.backend.needsAPIKey {
                        hairline()
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                glassField("\(config.backend.rawValue) API key", text: $config.secret, secure: true)
                                    .disabled(fetching)
                                if hasSavedKey {
                                    Button("Clear") {
                                        guard KeychainStore.delete(account: config.backend.rawValue) else {
                                            message = "Couldn’t remove the key. Check Keychain access."
                                            return
                                        }
                                        hasSavedKey = false
                                        config.secret = ""
                                        message = "Removed \(config.backend.rawValue) key from Keychain."
                                    }
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 9)
                                    .frame(height: 30)
                                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                            if !hasSavedKey && config.secret.isEmpty {
                                Button("Import \(config.backend.rawValue) key from Bluesky") {
                                    if let previous = KeychainStore.legacyProviderKey(account:config.backend.rawValue) {
                                        config.secret = previous
                                        message = "Imported into this field. Click Use to apply."
                                    } else {
                                        message = "No accessible key found. Enter your API key here."
                                    }
                                }.font(.system(size:11)).foregroundStyle(mint)
                            }
                            toggleRow("Save in macOS Keychain", subtitle: "Never written to plaintext files or logs", isOn: $saveKeyToKeychain)

                            if config.backend == .gemini || config.backend == .openRouter {
                                hairline()
                                toggleRow("Gemini Live WebSocket", subtitle: "Low-latency streaming session", isOn: $config.geminiLive)
                                if config.geminiLive {
                                    toggleRow("Native realtime audio & vision", subtitle: "Streams mic audio + ~1 fps changed frames directly", isOn: $nativeRealtimeVoice)
                                    if nativeRealtimeVoice && liveMediaConsentAccepted {
                                        HStack {
                                            Text("Live media consent active")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.white.opacity(0.50))
                                            Spacer()
                                            Button("Reset consent") { liveMediaConsentAccepted = false }
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                }
                            }
                        }
                    } else if config.backend == .local {
                        hairline()
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                ForEach(LocalServerPreset.allCases) { preset in
                                    let matched = localProbes.first(where: { $0.preset == preset })
                                    let active = config.port == preset.defaultPort
                                    Button {
                                        config.port = preset.defaultPort
                                        if let first = matched?.models.first {
                                            config.model = first
                                            models = matched?.models ?? []
                                        } else if config.model.isEmpty {
                                            config.model = preset.recommendedModel
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Circle()
                                                .fill(matched?.reachable == true ? Color.green : Color.white.opacity(0.28))
                                                .frame(width: 5, height: 5)
                                            Text("\(preset.rawValue) :\(preset.defaultPort)")
                                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                        }
                                        .padding(.horizontal, 8)
                                        .frame(height: 24)
                                        .background(active ? mint.opacity(0.20) : Color.white.opacity(0.06), in: Capsule())
                                        .foregroundStyle(active ? mint : .white.opacity(0.82))
                                    }
                                }
                                Spacer()
                                Button(probingLocal ? "Scanning…" : "Scan") {
                                    scanLocalServers()
                                }
                                .disabled(probingLocal)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(mint)
                            }
                            HStack(spacing: 8) {
                                Text("127.0.0.1")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.60))
                                glassField("Port", text: $config.port)
                                    .frame(width: 90)
                                Spacer()
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Voice

    private var voiceTab: some View {
        let activeSTT = STTEngineKind(rawValue: sttEngine) ?? .apple
        let sttInfo = LocalSTTConfig.statusSummary(for: activeSTT)

        return VStack(alignment: .leading, spacing: 10) {
            card {
                VStack(alignment: .leading, spacing: 8) {
                    sectionLabel("Speech Recognition")
                    segmentedPills(
                        STTEngineKind.allCases.map { ($0.rawValue, $0.rawValue) },
                        selection: $sttEngine
                    )
                    .onChange(of: sttEngine) { _, val in
                        let chosen = STTEngineKind(rawValue: val) ?? .apple
                        if chosen == .apple {
                            WarmLocalSTTServer.shared.stop()
                        } else if LocalSTTConfig.isAvailable(chosen) {
                            WarmLocalSTTServer.shared.prewarm(engine: chosen)
                        }
                    }

                    HStack(spacing: 6) {
                        Circle()
                            .fill(sttInfo.ready ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(sttInfo.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(sttInfo.ready ? .white.opacity(0.58) : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                hairline()

                HStack {
                    Text("Voice language")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer()
                    Picker("", selection: $config.speechLocale) {
                        ForEach(SpeechLocaleOption.all) { opt in
                            Text(opt.label + (onDeviceLocales.contains(opt.id) ? " ✓" : "")).tag(opt.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 210)
                }
            }

            card {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        sectionLabel("Pause Cadence")
                        Spacer()
                        Text(speechPace == SpeechPace.quick.rawValue ? "Fast (~0.7s)" : (speechPace == SpeechPace.long.rawValue ? "Patient (~3s)" : "Balanced (~1.7s)"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.50))
                    }
                    segmentedPills(
                        SpeechPace.allCases.map { ($0.rawValue, $0.rawValue) },
                        selection: $speechPace
                    )
                }

                hairline()

                toggleRow(
                    "Smart pauses",
                    subtitle: "Wait automatically when a spoken sentence sounds unfinished",
                    isOn: $semanticPauses
                )
                hairline()
                toggleRow(
                    "Quiet actions",
                    subtitle: "Skip routine confirmations. Keep answers, approvals and errors visible.",
                    isOn: $s.quietActions
                )
                hairline()
                toggleRow(
                    "Voice cues",
                    subtitle: "Play subtle start, stop, done, and alert chimes for voice interactions.",
                    isOn: $voiceCuesEnabled
                )
            }

            soundTriggersCard
        }
    }

    private var soundTriggersCard: some View {
        let allSounds = SoundTriggerCatalog.allIdentifiers()
        let query = soundFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredSounds = query.isEmpty
            ? allSounds
            : allSounds.filter {
                $0.lowercased().contains(query) || SoundTriggerCatalog.displayName(for: $0).lowercased().contains(query)
            }
        let pickerSelection = filteredSounds.contains(selectedSoundID) ? selectedSoundID : (filteredSounds.first ?? "")

        return card {
            VStack(alignment: .leading, spacing: 8) {
                toggleRow(
                    "Sound triggers (on-device)",
                    subtitle: "Run any command when macOS hears a chosen sound (0 audio uploaded)",
                    isOn: Binding(
                        get: { soundStore.enabled },
                        set: { on in
                            soundStore.enabled = on
                            soundMonitor.attach(session: s)
                            if on { soundMonitor.start() } else { soundMonitor.stop() }
                        }
                    )
                )

                if soundMonitor.running || !soundMonitor.statusMessage.isEmpty {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(soundMonitor.running ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        if soundMonitor.running && !soundMonitor.lastHeardID.isEmpty {
                            Text("Heard: \(SoundTriggerCatalog.displayName(for: soundMonitor.lastHeardID)) (\(Int((soundMonitor.lastHeardConfidence * 100).rounded()))%)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.68))
                        } else {
                            Text(soundMonitor.statusMessage)
                                .font(.system(size: 10.5))
                                .foregroundStyle(soundMonitor.running ? .white.opacity(0.58) : Color.orange)
                        }
                        Spacer()
                    }
                }

                if !soundStore.rules.isEmpty {
                    hairline()
                    ForEach(soundStore.rules) { rule in
                        HStack(spacing: 6) {
                            Toggle("", isOn: Binding(
                                get: { rule.enabled },
                                set: { val in
                                    soundStore.setRuleEnabled(id: rule.id, enabled: val)
                                    soundMonitor.syncWithPreferences()
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(SoundTriggerCatalog.displayName(for: rule.soundIdentifier))
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                Text(rule.actionPrompt)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.white.opacity(0.58))
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                soundStore.remove(id: rule.id)
                                soundMonitor.syncWithPreferences()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                hairline()

                HStack(spacing: 6) {
                    glassField("Filter \(allSounds.count) sounds…", text: $soundFilter)
                        .frame(maxWidth: 140)
                    Picker("", selection: Binding(
                        get: { pickerSelection },
                        set: { selectedSoundID = $0 }
                    )) {
                        ForEach(filteredSounds.prefix(60), id: \.self) { id in
                            Text(SoundTriggerCatalog.displayName(for: id)).tag(id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity)
                }

                HStack(spacing: 6) {
                    glassField("Command to run when heard…", text: $newTriggerAction)
                    Button("Add") {
                        let chosen = pickerSelection
                        let action = newTriggerAction.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !chosen.isEmpty, !action.isEmpty else { return }
                        soundStore.add(soundIdentifier: chosen, actionPrompt: action, minConfidence: newTriggerConfidence)
                        soundStore.enabled = true
                        soundMonitor.attach(session: s)
                        soundMonitor.start()
                        newTriggerAction = ""
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(mint)
                    .disabled(pickerSelection.isEmpty || newTriggerAction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    // MARK: - Tab 3: Automation

    private var automationTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            card {
                toggleRow(
                    "Unleash mode (unrestricted)",
                    subtitle: "Bypass confirmations, shortcut/URL blocks, Incognito & terminal restrictions",
                    isOn: Binding(
                        get: { s.unleashed },
                        set: { s.setUnleashed($0) }
                    )
                )

                hairline()

                toggleRow(
                    "Flying companion",
                    subtitle: "Show the click-through halo gliding to targets during actions",
                    isOn: $flyingCompanionOn
                )
                .onChange(of: flyingCompanionOn) { _, val in
                    CompanionOverlay.enabled = val
                    if !val { s.companion.hide() }
                }

                hairline()

                toggleRow(
                    "Watch active window",
                    subtitle: "Detect layout changes locally while Drive planning runs",
                    isOn: $windowWatch
                )

                hairline()

                toggleRow(
                    "Continuous fast loop",
                    subtitle: "Stream changed-only frames + instant line commands over a warm socket",
                    isOn: $continuousFastLoop
                )

                hairline()

                toggleRow(
                    "Streaming speech chunks",
                    subtitle: "Send hands-free phrases mid-sentence to act faster before pauses finish",
                    isOn: $continuousSpeechChunks
                )

                hairline()

                toggleRow(
                    "Strict blocking verify",
                    subtitle: "Pause after every turn for an independent LLM completion check",
                    isOn: $strictBlockingVerify
                )
            }

            card {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("Custom Instructions")
                    glassField("e.g. Always use Chrome, save screenshots to Work", text: $config.customPreferences)
                }

                hairline()

                HStack(spacing: 10) {
                    Button {
                        showNotesAndRoutines.toggle()
                        if showNotesAndRoutines { showAdvanced = false }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: showNotesAndRoutines ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("App Notes (\(savedAppNotes.count)) · Routines (\(savedRoutines.count))")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(mint)
                    }

                    Spacer()

                    Button {
                        showAdvanced.toggle()
                        if showAdvanced { showNotesAndRoutines = false }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Pointer Lane\(PointerLaneClient.isConfigured ? " ✓" : "")")
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.62))
                    }
                }

                if showNotesAndRoutines {
                    notesAndRoutinesDrawer
                }

                if showAdvanced {
                    pointerLaneDrawer
                }
            }
        }
    }

    private var notesAndRoutinesDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            let activeBID = s.target?.bundleIdentifier ?? ""
            if !activeBID.isEmpty {
                HStack(spacing: 6) {
                    glassField("Note for \(s.name) (e.g. Press K to scale)", text: $appNoteDraft)
                    Button("Save") {
                        AppNotesStore.shared.save(bundleID: activeBID, appName: s.name, note: appNoteDraft)
                        savedAppNotes = AppNotesStore.shared.allNotes()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(mint)
                }
            }
            if !savedAppNotes.isEmpty {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(savedAppNotes) { item in
                            HStack(spacing: 6) {
                                Text("\(item.appName): \(item.note)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.white.opacity(0.70))
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    AppNotesStore.shared.remove(bundleID: item.bundleID)
                                    savedAppNotes = AppNotesStore.shared.allNotes()
                                    if item.bundleID == activeBID.lowercased() { appNoteDraft = "" }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.orange.opacity(0.85))
                                }
                            }
                        }
                    }
                }
                .frame(height: min(84, CGFloat(savedAppNotes.count) * 24))
            }
            hairline()
            HStack(spacing: 6) {
                glassField("Routine name", text: $routineNameDraft)
                    .frame(width: 115)
                glassField("Steps (; separated)", text: $routineStepsDraft)
                Button("Add") {
                    let parts = routineStepsDraft.split(separator: ";").map { String($0) }
                    do {
                        _ = try RoutineStore.shared.save(name: routineNameDraft, steps: parts)
                        savedRoutines = RoutineStore.shared.allRoutines()
                        routineNameDraft = ""; routineStepsDraft = ""; routineError = ""
                    } catch {
                        routineError = error.localizedDescription
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(mint)
            }
            if !routineError.isEmpty {
                Text(routineError).font(.system(size: 10.5)).foregroundStyle(.orange)
            }
            if !savedRoutines.isEmpty {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(savedRoutines) { rt in
                            HStack(spacing: 6) {
                                Text("\(rt.name) · \(rt.steps.count) steps")
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                Spacer()
                                if rt.placeholders.isEmpty {
                                    Button("Run") {
                                        s.settingsOpen = false
                                        s.submit("run routine \(rt.name)")
                                    }
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(mint)
                                }
                                Button {
                                    RoutineStore.shared.remove(id: rt.id)
                                    savedRoutines = RoutineStore.shared.allRoutines()
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
                .frame(height: min(100, CGFloat(savedRoutines.count) * 24))
            }
        }
        .padding(9)
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var pointerLaneDrawer: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Optional Pointer Lane (127.0.0.1 / https / wss)")
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.58))
            HStack(spacing: 6) {
                glassField("http://127.0.0.1:11434/v1 or ws://…", text: $pointerURL)
                glassField("Model (opt)", text: $pointerModel)
                    .frame(width: 115)
            }
            HStack {
                Button("Save Pointer Lane") {
                    if pointerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || PointerLaneClient.validateEndpoint(pointerURL) != nil {
                        PointerLaneClient.configuredURLString = pointerURL
                        PointerLaneClient.configuredModel = pointerModel
                        pointerMessage = pointerURL.isEmpty ? "Pointer lane disabled." : "Pointer lane saved."
                    } else {
                        pointerMessage = "Use 127.0.0.1/localhost or https:// / wss://."
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(mint)
                Spacer()
                Button("Clear") {
                    pointerURL = ""; pointerModel = ""
                    PointerLaneClient.configuredURLString = ""
                    PointerLaneClient.configuredModel = ""
                    pointerMessage = "Pointer lane cleared."
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
            }
            if !pointerMessage.isEmpty {
                Text(pointerMessage).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.58))
            }
        }
        .padding(9)
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Tab 4: Privacy & Memory

    private var privacyTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            card {
                toggleRow(
                    "Private session",
                    subtitle: "Disable history, app notes, and reflex learning for this session",
                    tint: .purple,
                    isOn: $s.privateSession
                )

                hairline()

                toggleRow(
                    "Allow agent requests via MCP",
                    subtitle: s.agents ? "Listening locally · each desktop request needs approval" : "Offline · turn on to connect Claude Code, Codex and Antigravity",
                    isOn: Binding(get: { s.agents }, set: { s.setAgents($0) })
                )
            }

            card {
                toggleRow(
                    "Learn reflexes",
                    subtitle: "\(savedReflexes.count) learned · 14d auto-expiry · never stores typed text",
                    isOn: $reflexLearning
                )
                .onChange(of: reflexLearning) { _, on in
                    ReflexEngine.shared.isEnabled = on
                }

                if !savedReflexes.isEmpty {
                    hairline()
                    HStack(spacing: 10) {
                        Button(showMemory ? "Hide saved reflexes" : "Manage reflexes (\(savedReflexes.count))") {
                            showMemory.toggle()
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(mint)

                        Spacer()

                        Button("Clear all") {
                            ReflexEngine.shared.clearAll()
                            savedReflexes = []
                            showMemory = false
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.orange)
                    }

                    if showMemory {
                        ScrollView {
                            VStack(spacing: 5) {
                                ForEach(savedReflexes) { r in
                                    HStack(spacing: 6) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(r.intent)
                                                .font(.system(size: 11.5, weight: .medium))
                                                .lineLimit(1)
                                            Text("\(r.app)\(r.host.isEmpty ? "" : " · \(r.host)") · \(r.steps.count) steps · \(r.hits)×")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.white.opacity(0.50))
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Button {
                                            ReflexEngine.shared.forget(id: r.id)
                                            savedReflexes = ReflexEngine.shared.list()
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.orange)
                                        }
                                        .help("Forget this reflex")
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                        }
                        .frame(height: min(116, CGFloat(savedReflexes.count) * 40))
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func loadProviderModels() {
        let requestedBackend = config.backend
        let snapshot = config
        fetching = true
        message = ""
        models = []
        Task {
            defer { fetching = false }
            do {
                let fetched = try await snapshot.list()
                guard config.backend == requestedBackend else { return }
                models = fetched
                message = "Loaded \(models.count) models."
            } catch {
                guard config.backend == requestedBackend else { return }
                models = CLILocator.presetModels(for: config.backend)
                message = SecretRedactor.redact(error.localizedDescription)
            }
        }
    }

    private func scanLocalServers() {
        probingLocal = true
        Task {
            let res = await LocalModelDiscovery.probeAll()
            localProbes = res
            probingLocal = false
            guard config.backend == .local else { return }
            if let live = res.first(where: { $0.reachable && !$0.models.isEmpty }) {
                config.port = live.port
                models = live.models
                if config.model.isEmpty { config.model = live.models[0] }
                message = "Found \(live.preset.rawValue) (\(live.models.count) models)."
            } else {
                message = "No local server found on 11434/1234/8000."
            }
        }
    }

    private func applySettings() {
        if config.backend.needsAPIKey {
            let account = config.backend.rawValue
            config.secret = config.secret.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !config.secret.isEmpty else {message = "Enter your API key."; return}
            let ok = saveKeyToKeychain ? KeychainStore.save(secret:config.secret,account:account)
                : KeychainStore.delete(account:account)
            guard ok else {message = "Couldn’t update Keychain. Check access and retry."; return}
            hasSavedKey = saveKeyToKeychain
        }
        HarnessRuntime.shared.reset()
        GeminiLiveClient.shared.reset()
        s.stop("Using \(config.backend.rawValue) (\(config.effectiveModel.isEmpty ? "on-device" : config.effectiveModel)).")
        s.provider = config
        ReflexEngine.shared.isEnabled = reflexLearning
        UserDefaults.standard.set(config.customPreferences, forKey: "customPreferences")
        UserDefaults.standard.set(config.speechLocale, forKey: "speechLocale")
        UserDefaults.standard.set(config.geminiLive, forKey: "geminiLive")
        if !config.backend.needsAPIKey || saveKeyToKeychain {
            config.savePreference()
        }
        HarnessRuntime.shared.prewarm(backend: config.backend, model: config.effectiveModel, preferences:config.customPreferences)
        s.settingsOpen = false
    }
}
