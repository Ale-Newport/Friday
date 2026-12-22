import AppKit
import os
import Foundation
import FridayAudio
import FridayAssistant
import FridayBrowser
import FridayComputer
import FridayCore
import FridayIPC
import FridayIntegrations
import FridayIntelligence
import FridayInterpreter
import FridayMemory
import FridayPlatform
import FridaySidecar
import FridaySpeech
import PorcupineBackend
import NeuralWakeWordBackend
import PersonaPlexBackend
import SherpaOnnxBackend
import SherpaOnnxSpeech
import SmartTurnBackend
import WakeWordCore
import WakeWordKit

/// The composition root: the one place that knows which engines, providers, integrations and processes exist,
/// and wires them into the assistant. Everything else is engine-, provider- and tool-agnostic.
@MainActor
final class AppComposition {
    // Settings
    let defaults = UserDefaults.standard
    // The key is shared with the rain-check launch agent, which reads these settings from its own process.
    let engineSettings = UserDefaultsSettingsStore(key: ConditionService.settingsKey)
    let fridaySettings = FridaySettingsStore()
    let wakeSettingsStore: SettingsStore

    // Wake word (from the Speech project)
    let directories: AppDirectories
    let wakeRegistry: WakeWordEngineRegistry
    let resources: EngineResourceLocator
    let credentials: KeychainCredentialStore
    let capture: any AudioCaptureSource
    /// The microphone wrapper that lets `fridayctl --voice` play recordings into the pipeline (nil in synthetic mode).
    let injectable: InjectableCaptureSource?
    /// The plain microphone, or macOS voice processing during conversations (nil in synthetic mode).
    let switchableMicrophone: SwitchableCaptureSource?
    let devices: any AudioDeviceProviding
    let permission: any MicrophonePermissionProviding
    let loginItem: any LoginItemManaging
    let launch: LaunchOptions
    let wakeRuntime: WakeWordRuntime
    /// The settings the runtime was started with: the stored ones with a missing engine id replaced, the session
    /// length raised and the enabled flag taken from the voice settings. AppModel edits start from these, so the
    /// first slider change does not re-apply the stale stored values.
    let initialWakeSettings: RuntimeSettings

    // Intelligence
    let secrets = KeychainSecretStore(service: "com.alejandro.friday")
    let auth: ChatGPTAuthService
    let providers: ProviderRegistry
    let router = IntentRouter()
    let planner: FridayPlanner

    // Memory and tools
    let memoryStore: MemoryStore?
    let scheduleStore: FileScheduleStore
    private(set) var scheduler: CommandScheduler?
    let meta = FridayMetaIntegration()
    let web = WebAgentIntegration()
    let computer = ComputerIntegration()
    let integrations: [any AppIntegration]
    let registry: ToolRegistry
    let history = HistoryStore()
    let engine: ActionEngine
    let ipc: IPCController

    // Speech
    let recorder = MicrophoneRecorder(seconds: 30)
    let speechResources: SherpaOnnxSpeechResources
    let kokoro: KokoroTextToSpeech
    let neuralVoice: NeuralTextToSpeech
    let output: SpeechOutput
    let volumeGuard: OutputVolumeGuard
    let volumeRecord: URL
    let ducker = MediaDucker()
    /// Activations kept to improve recognition — only when the user turns it on (Settings ▸ Voice).
    let activationSamples = ActivationSamples(directory: JarvisPaths.applicationSupportDirectory().appendingPathComponent("Voice/Activations", isDirectory: true))
    let listener: VoiceListener
    /// App names, playlists and contacts' first names for the recogniser (see ``RecognitionVocabulary``).
    let vocabulary: RecognitionVocabulary
    /// Hands the vocabulary provider (app names, playlists, contacts) to the listener's recogniser sessions.
    private let installVocabularyProvider: @Sendable (@escaping @Sendable () async -> [String]) async -> Void

    // Sidecar (browser agent + Laya)
    let sidecar: SidecarProcess?
    private var sidecarObserver: UUID?

    let assistant: Assistant

    init(arguments: [String] = CommandLine.arguments) {
        launch = LaunchOptions(arguments)
        directories = AppDirectories(appName: "Friday")
        directories.ensureUserModelsExists()
        let bundle = Bundle.main
        resources = EngineResourceLocator(
            searchDirectories: [bundle.resourceURL?.appendingPathComponent("Engines"), directories.userModels].compactMap { $0 },
            libraryDirectories: [bundle.privateFrameworksURL].compactMap { $0 })
        wakeRegistry = WakeWordEngineRegistry([
            // First = default: the neural engine trained for how Spanish and English speakers say "Jarvis"
            // (docs/WAKE_WORD_BENCHMARK.md); sherpa-onnx stays available in Settings.
            NeuralWakeWordBackend.descriptor(profileDirectory: directories.userModels),
            SherpaOnnxBackend.descriptor(profileDirectory: directories.userModels, referenceSpeechCache: directories.referenceSpeech),
            PorcupineBackend.descriptor,
            MockWakeWordEngine.descriptor(),
        ])
        if launch.syntheticAudio {
            let synthetic = SyntheticAudioSource(sampleRate: 48_000)
            synthetic.setSignal(.whiteNoise(amplitude: 0.002))
            capture = SyntheticRealTimeSource(synthetic)
            injectable = nil
            switchableMicrophone = nil
            permission = AlwaysAuthorizedPermission()
        } else {
            let switchable = SwitchableCaptureSource(wrapping: AVAudioEngineCaptureSource())
            let microphone = InjectableCaptureSource(wrapping: switchable)
            capture = microphone
            injectable = microphone
            switchableMicrophone = switchable
            permission = SystemMicrophonePermission()
        }
        devices = CoreAudioDeviceCatalog()
        credentials = KeychainCredentialStore(service: bundle.bundleIdentifier ?? "com.alejandro.friday")
        loginItem = MainAppLoginItem()
        wakeSettingsStore = SettingsStore(defaults: defaults)

        // Intelligence
        let settingsStore = fridaySettings
        auth = ChatGPTAuthService(secrets: secrets, defaults: .standard, appName: "Friday")
        providers = ProviderRegistry(auth: auth, secrets: secrets) { settingsStore.intelligenceSettings }

        // Memory
        let memoryURL = JarvisPaths.applicationSupportDirectory().appendingPathComponent("memory.sqlite")
        JarvisPaths.ensurePrivateDirectory(JarvisPaths.applicationSupportDirectory())
        memoryStore = try? MemoryStore(databaseURL: memoryURL)
        scheduleStore = FileScheduleStore(url: JarvisPaths.applicationSupportDirectory().appendingPathComponent("schedule.json"))

        // Tools: everything from Apple-Integrations plus Friday's new integrations.
        var all: [any AppIntegration] = IntegrationCatalog.makeDefault(settings: engineSettings)
        all.append(meta)
        all.append(web)
        all.append(computer)
        if let memoryStore { all.append(MemoryIntegration(store: memoryStore)) }
        all.append(ScheduleIntegration(store: scheduleStore))
        integrations = all
        registry = ToolRegistry(integrations: all)
        meta.setCatalog(registry.descriptors)

        let memoryAdapter: any PlannerMemory = memoryStore.map { PlannerMemoryAdapter(store: $0) } ?? NoPlannerMemory()
        planner = FridayPlanner(
            providers: providers, router: router, memory: memoryAdapter, context: ScreenContextProvider(computer: computer),
            settings: { settingsStore.intelligenceSettings })
        engine = ActionEngine(
            registry: registry, interpreter: planner,
            settings: EngineSettingsProvider(base: engineSettings, intelligence: { settingsStore.intelligenceSettings }),
            history: history, fallbackLanguage: Self.systemLanguage)

        // Speech
        neuralVoice = NeuralTextToSpeech(streamingEnabled: { settingsStore.voiceSettings.streamOnlineVoice })
        speechResources = SherpaOnnxSpeechResources.locate(bundle: bundle) ?? SherpaOnnxSpeechResources.developmentDefault(repositoryRoot: Self.repositoryRoot)
        kokoro = KokoroTextToSpeech(resources: speechResources)
        // The temporary volume floor keeps its record next to Friday's other data, so a crash mid-sentence is undone at launch.
        volumeRecord = JarvisPaths.applicationSupportDirectory().appendingPathComponent("volume-restore.json")
        volumeGuard = OutputVolumeGuard(recordURL: volumeRecord) { settingsStore.voiceSettings.audibility }
        OutputVolumeGuard.restore(fromRecordAt: volumeRecord)
        output = SpeechOutput(
            engines: [neuralVoice, PiperTextToSpeech(resources: speechResources), kokoro, AppleTextToSpeech()],
            volumeGuard: volumeGuard, ducker: ducker) { settingsStore.voiceSettings }
        // One detector (one loaded Silero model), reset per utterance, rather than a new ONNX session per listen.
        let detectors = VoiceActivityDetectorCache(resources: speechResources)
        // The stop-command watcher (next to the main listener) uses the energy detector: Silero does not report a lone
        // short word ("¡para!") as speech at all, and the watcher's false alarms cost only a recognition that finds no
        // stop word.
        // The end-of-turn model sits next to the other speech models and runs on the ONNX Runtime that ships with them.
        let turnDetector = SmartTurnDetector(
            runtime: speechResources.libraryURL.deletingLastPathComponent().appendingPathComponent("libonnxruntime.dylib"),
            model: speechResources.sileroModelURL.deletingLastPathComponent()
                .appendingPathComponent(SmartTurnDetector.modelDirectoryName, isDirectory: true)
                .appendingPathComponent(SmartTurnDetector.modelFileName))
        listener = VoiceListener(
            recorder: recorder, recognizers: [AppleSpeechRecognizer()],
            detector: { detectors.detector(minimumSilence: Float(settingsStore.voiceSettings.endpointSilenceSeconds)) },
            turnDetector: turnDetector,
            settings: { settingsStore.voiceSettings })

        vocabulary = RecognitionVocabulary(engine: engine, integrations: all)
        // One line connects the recogniser once `VoiceListener.setVocabularyProvider(_:)` exists:
        let listenerForVocabulary = listener
        installVocabularyProvider = { provider in await listenerForVocabulary.setVocabularyProvider(provider) }

        // Sidecar
        let dataDirectory = JarvisPaths.applicationSupportDirectory().appendingPathComponent("sidecar", isDirectory: true)
        if !launch.noSidecar, let launchMode = SidecarLaunchConfiguration.locate(bundle: bundle, repositoryRoot: Self.repositoryRoot) {
            sidecar = SidecarProcess(configuration: SidecarLaunchConfiguration(
                launch: launchMode, dataDirectory: dataDirectory,
                downloadsDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/Friday"),
                browserEngine: SidecarLaunchConfiguration.locateBrowserEngine(bundle: bundle, repositoryRoot: Self.repositoryRoot)))
        } else {
            sidecar = nil
        }

        let memoryStore = self.memoryStore
        let engineSettings = self.engineSettings
        assistant = Assistant(
            engine: engine, registry: registry, planner: planner, listener: listener, output: output, web: web,
            settings: { settingsStore.voiceSettings },
            onTurn: { user, reply, language in
                guard let memoryStore else { return }
                // Conversations are stored only when the user opted in (Settings ▸ Privacy); the store itself also
                // refuses them while memory is off.
                let privacy = engineSettings.snapshot()
                guard privacy.saveHistory, privacy.saveConversations else { return }
                try? await memoryStore.appendTurn(session: "friday", role: "user", text: user, language: language?.rawValue, toolSummary: nil)
                try? await memoryStore.appendTurn(session: "friday", role: "assistant", text: reply, language: language?.rawValue, toolSummary: nil)
            })
        web.setInteractionHandler(assistant)
        web.setPageOpener { url in await MainActor.run { NSWorkspace.shared.open(url) } }

        // Wake word runtime: the assistant is its activation handler; the recorder is its audio tap.
        var loaded = wakeSettingsStore.load(defaultEngineID: wakeRegistry.defaultEngineID ?? "")
        if let override = launch.engineOverride, wakeRegistry[override] != nil { loaded.engineID = override; loaded.developerMode = true }
        if wakeRegistry[loaded.engineID] == nil { loaded.engineID = wakeRegistry.defaultEngineID ?? loaded.engineID }
        loaded.maxSessionDuration = max(loaded.maxSessionDuration, 600)  // conversations and browser tasks take a while
        loaded.isEnabled = settingsStore.voiceSettings.wakeWordEnabled
        initialWakeSettings = loaded
        wakeRuntime = WakeWordRuntime(
            settings: loaded,
            dependencies: RuntimeDependencies(
                registry: wakeRegistry, credentials: credentials, resources: resources, capture: capture, devices: devices,
                permission: permission, systemEvents: WorkspaceSystemEvents(), network: NWPathNetworkMonitor(),
                assistant: AssistantActivationBridge(assistant: assistant)))
        let recorder = self.recorder
        wakeRuntime.setAudioTap { samples, rate, hostTime in recorder.tap(samples, sampleRate: rate, hostTime: hostTime) }

        // Control channel (fridayctl): engine requests plus the assistant-level ones.
        ipc = IPCController(
            engine: engine, integrations: all, appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1",
            assistantExtension: AssistantIPCExtension(assistant: assistant, output: output, injectable: injectable, wakeRuntime: wakeRuntime))
    }

    static var systemLanguage: Language {
        for identifier in Locale.preferredLanguages { if let language = Language(hint: identifier) { return language } }
        return .en
    }

    /// The checkout this binary was built from (development only; the packaged app ships everything inside).
    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: Lifecycle

    func startServices() async {
        ipc.apply(enabled: engineSettings.snapshot().ipcEnabled)
        await wakeRuntime.start()
        await installInterruptionEngine()
        await assistant.setActivationSamples(activationSamples)
        let assistant = self.assistant
        let scheduler = CommandScheduler(store: scheduleStore) { item in
            await assistant.submit(item.command, source: "schedule", session: "schedule", speak: true)
        }
        self.scheduler = scheduler
        await scheduler.start()
        // The sidecar's planning session uses Friday's model credentials; ChatGPT access tokens last an hour.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20 * 60))
                await self?.applyLLMSessionToSidecar()
            }
        }
        Task.detached(priority: .utility) { [output, listener] in
            await output.warmUp()
            await listener.warmUp()
        }
        // A restart (an update, a crash) does not lose the conversation of the last hour, when the user keeps
        // conversations (Settings ▸ Privacy). Only words are restored: tool data is never persisted.
        if let memoryStore, engineSettings.snapshot().saveHistory, engineSettings.snapshot().saveConversations {
            let turns = (try? await memoryStore.contextTurns(session: "friday", maxAge: 3_600)) ?? []
            if !turns.isEmpty {
                await engine.restoreConversation(turns, session: "voice")
                Logger(subsystem: "com.alejandro.friday", category: "memory").info("restored \(turns.count) turns of the last conversation")
            }
        }
        if let switchableMicrophone {
            await assistant.setEchoCanceller(VoiceProcessingEchoCanceller(capture: switchableMicrophone, player: output.player))
        }
        // PersonaPlex (experimental, English only): offered in Settings ▸ Voice when this copy of Friday has its helper
        // (`make personaplex`); its model is installed from there, on the person's click.
        let personaPlex = PersonaPlexInstallation.locate(repositoryRoot: Self.repositoryRoot, applicationSupport: JarvisPaths.applicationSupportDirectory())
        if personaPlex.helperIsComplete {
            await assistant.setConversationProviders([PersonaPlexProvider(installation: personaPlex)])
        }
        let vocabulary = self.vocabulary
        await installVocabularyProvider { await vocabulary.current() }
        Task.detached(priority: .utility) { await vocabulary.update() }
        startSidecar()
    }

    /// A second instance of the wake-word engine in use, run by the assistant only while a voice command works or Friday
    /// speaks, so that "Jarvis, para" / "Jarvis, espera" / a new command interrupts it (VoiceListener.waitForWakeWord).
    func installInterruptionEngine() async {
        let engineID = await wakeRuntime.snapshot().engine?.id ?? initialWakeSettings.engineID
        guard let descriptor = wakeRegistry[engineID] ?? wakeRegistry[initialWakeSettings.engineID] else { return }
        do {
            let engine = try descriptor.makeEngine(wakeEnvironment(sensitivity: VoiceListener.interruptionSensitivity))
            try await engine.initialize()
            await assistant.setInterruptionEngine(engine)
        } catch {
            JarvisLog.app.error("interruption detector unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The trainer of the wake-word engine in use (the free engine learns how the person says the word).
    func voiceTrainer(engineID: String) -> VoiceTrainer? { wakeRegistry[engineID]?.voiceTrainer }

    func wakeEnvironment(sensitivity: Float) -> EngineEnvironment {
        EngineEnvironment(sensitivity: sensitivity, credentials: credentials, resources: resources)
    }

    /// The neural detector's second check (a verifier over the last 1.5 s of sound), when this build has it.
    func wakeSecondStageThreshold(engineID: String, sensitivity: Float) -> Float? {
        guard engineID == NeuralWakeWordBackend.engineID else { return nil }
        return NeuralWakeWordBackend.locate(in: wakeEnvironment(sensitivity: sensitivity))?.secondStage?.threshold
    }

    /// `--probe-engines`: one line per wake-word engine saying whether it can run here and why not.
    func engineProbeReport() -> String {
        let environment = EngineEnvironment(sensitivity: initialWakeSettings.sensitivity, credentials: credentials, resources: resources)
        return wakeRegistry.all.map { engine in
            let status: String
            switch engine.preflight(environment) {
            case .ready: status = "ready"
            case .unavailable(let reason): status = "unavailable — \(reason)"
            }
            let keys = engine.credentials.map { "\($0.title): \(credentials.secret(for: $0.key) == nil ? "not set" : "set")" }
            return "\(engine.id): \(status)\(keys.isEmpty ? "" : "  [\(keys.joined(separator: ", "))]")"
        }.joined(separator: "\n")
    }

    func startSidecar() {
        guard let sidecar else { return }
        Task { [weak self] in
            // A crash drops the stale clients at once (web.* reports "sidecar not running", routing stops retrying a
            // dead port); the sidecar restarts itself with back-off and hands the new endpoint back here.
            await sidecar.setRestartHandler { [weak self] endpoint in
                await self?.adoptSidecar(endpoint)
            }
            if self?.sidecarObserver == nil {
                self?.sidecarObserver = await sidecar.observe { [weak self] state in
                    if case .failed = state {
                        self?.web.setClient(nil)
                        self?.neuralVoice.setTransport(fetch: nil, warm: nil)
                        if let listener = self?.listener { Task { await listener.setSecondOpinion(nil) } }
                        Task { await self?.router.setClient(nil) }
                    }
                }
            }
            do {
                let endpoint = try await sidecar.start()
                await self?.adoptSidecar(endpoint)
            } catch {
                JarvisLog.app.error("sidecar start failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Wires a (re)started sidecar in: clients, the LLM session override and the Laya model.
    private func adoptSidecar(_ endpoint: SidecarEndpoint) async {
        let client = SidecarClient(endpoint: endpoint)
        web.setClient(client)
        await router.setClient(client)
        neuralVoice.setTransport(
            fetch: { text, voice, rate in
                let response = try await client.post("api/tts/synthesize", .object(["text": .string(text), "voice": .string(voice), "rate": .int(rate)]), timeout: 6)
                guard let encoded = response["audio"]?.stringValue, let data = Data(base64Encoded: encoded) else {
                    throw SpeechError.synthesisFailed("the sidecar returned no audio")
                }
                return data
            },
            warm: { _ = try? await client.post("api/tts/warm", nil, timeout: 4) },
            // Streamed: playback starts after ~0.2 s instead of after the whole phrase (docs/VOICE_LATENCY.md).
            stream: { text, voice, rate in
                client.postStream("api/tts/stream", .object(["text": .string(text), "voice": .string(voice), "rate": .int(rate)]), timeout: 6)
            })
        // faster-whisper, asked only about the utterances Apple's recogniser is unsure of.
        await listener.setSecondOpinion { samples, language in
            var data = Data(capacity: samples.count * 4)
            for sample in samples { withUnsafeBytes(of: sample.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
            guard let response = try? await client.postBytes("api/stt/check", data: data, query: ["language": language], timeout: 3),
                  let text = response["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  (response["no_speech_prob"]?.doubleValue ?? 0) < 0.6
            else { return nil }
            return (text, Language(hint: response["language"]?.stringValue))
        }
        await applyLLMSessionToSidecar()
        _ = try? await client.loadLaya()
    }

    /// Points the browser planner at the same model Friday uses (ChatGPT plan token or API key), through the
    /// sidecar's in-memory session so the key is never persisted there.
    func applyLLMSessionToSidecar() async {
        guard let sidecar, let endpoint = await sidecar.endpoint else { return }
        let client = SidecarClient(endpoint: endpoint)
        if let resolved = await providers.resolve(.planning) {
            switch resolved.providerID {
            case "chatgpt":
                if let token = try? await auth.validAccessToken() {
                    _ = try? await client.put("api/llm/session", ["base_url": "https://api.openai.com/v1", "model": .string(resolved.model), "api": "responses", "api_key": .string(token)])
                    return
                }
            case "openai":
                if let key = try? secrets.secret(for: OpenAIKeyProvider.keychainAccount) {
                    _ = try? await client.put("api/llm/session", ["base_url": "https://api.openai.com/v1", "model": .string(resolved.model), "api": "responses", "api_key": .string(key)])
                    return
                }
            case "compatible":
                // The per-endpoint key Friday's own provider uses (OpenRouter, Groq, a secured LM Studio…) goes with it.
                let settings = fridaySettings.intelligenceSettings
                var body: JSONObject = ["base_url": .string(settings.compatibleEndpoint), "model": .string(resolved.model), "api": "chat"]
                let key = ((try? secrets.secret(for: CompatibleProviderKeyAccount.account(for: settings.compatibleEndpoint))) ?? nil)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let key, !key.isEmpty { body["api_key"] = .string(key) }
                _ = try? await client.put("api/llm/session", .object(body))
                return
            default: break
            }
        }
        _ = try? await client.delete("api/llm/session")
    }

    /// Closes the microphone, unloads the engine and stops the control channel synchronously (for quit paths that
    /// cannot wait). The sidecar is stopped separately by the delegate, which waits for `SidecarProcess.stop()`.
    func shutdownImmediately() {
        wakeRuntime.shutdownImmediately()
        ipc.stop()
        OutputVolumeGuard.restore(fromRecordAt: volumeRecord)   // quitting mid-sentence leaves the volume as it was
    }
}

// MARK: - Adapters

/// Memory for the planner: relevant facts and saved routines.
struct PlannerMemoryAdapter: PlannerMemory {
    let store: MemoryStore
    func relevantFacts(for text: String, limit: Int) async -> [String] {
        let items = (try? await store.recall(query: text, kinds: [.preference, .entity, .knowledge], limit: limit)) ?? []
        return items.map { item in (item.key.map { "\($0): " } ?? "") + item.content }
    }
    func routineSteps(matching text: String) async -> (name: String, steps: [ToolCall])? {
        guard let routine = try? await store.findRoutine(matching: text) else { return nil }
        try? await store.markRoutineRun(id: routine.id)
        return (routine.name, routine.steps)
    }
}

/// Screen context for reference resolution ("summarize this"): frontmost app, window title, selection.
struct ScreenContextProvider: ContextProviding {
    let computer: ComputerIntegration
    func currentContext() async -> RequestContext {
        var context = RequestContext()
        if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != Bundle.main.bundleIdentifier {
            context.frontmostApp = app.localizedName
        }
        if let info = try? await computer.accessibility.focusedWindow() { context.frontmostWindowTitle = info.title }
        if ComputerPermissions.accessibilityStatus() == .granted, let selection = try? await computer.accessibility.selectedText(), !selection.isEmpty {
            context.selectedText = String(selection.prefix(4000))
        }
        return context
    }
}

// Development switches, as in the wake-word project.
struct LaunchOptions {
    var syntheticAudio = false
    var engineOverride: String?
    var probeEngines = false
    var showWelcome = false
    var simulateAfter: Double?
    var noSidecar = false

    init(_ arguments: [String]) {
        var iterator = arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--synthetic-audio": syntheticAudio = true
            case "--probe-engines": probeEngines = true
            case "--show-welcome": showWelcome = true
            case "--no-sidecar": noSidecar = true
            case "--engine": engineOverride = iterator.next()
            case "--simulate-after": simulateAfter = iterator.next().flatMap(Double.init)
            default: break
            }
        }
    }
}

struct AlwaysAuthorizedPermission: MicrophonePermissionProviding {
    func status() -> MicrophoneAuthorization { .authorized }
    func request() async -> MicrophoneAuthorization { .authorized }
}

final class SyntheticRealTimeSource: AudioCaptureSource, @unchecked Sendable {
    private let source: SyntheticAudioSource
    init(_ source: SyntheticAudioSource) { self.source = source }
    var isRunning: Bool { source.isRunning }
    func events() -> AsyncStream<AudioCaptureEvent> { source.events() }
    func stop() { source.stop() }
    @discardableResult
    func start(input: AudioInputSelection, handler: @escaping AudioChunkHandler) throws(AudioCaptureError) -> AudioCaptureInfo {
        let info = try source.start(input: input, handler: handler)
        source.beginRealTimeGeneration(chunkDuration: 0.1)
        return info
    }
}

/// The engine's settings with Settings ▸ Intelligence ▸ "Max tool rounds per request" applied: the planner wraps a
/// workflow up at `maxToolRounds` batches, so the engine allows one extra round for that final, tool-free answer.
private struct EngineSettingsProvider: SettingsProviding {
    let base: UserDefaultsSettingsStore
    let intelligence: @Sendable () -> IntelligenceSettings

    func snapshot() -> JarvisSettings {
        var settings = base.snapshot()
        settings.model.maxRounds = min(max(intelligence().maxToolRounds, 1), 24) + 1
        return settings
    }
}
