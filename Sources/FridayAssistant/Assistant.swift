import Foundation
import FridayCore
import FridayIntelligence
import FridaySpeech
import FridayBrowser
import WakeWordKit
import WakeWordCore
import os

// MARK: - The assistant: one pipeline for voice and chat
//
//   wake word ─► listen (ring buffer → VAD + STT) ─► Action Engine (planner → tools) ─► speak ─► follow-ups
//   typed text ──────────────────────────────────────┘                                   └─► UI transcript

public actor Assistant {
    static let logger = Logger(subsystem: "com.alejandro.friday", category: "assistant")

    public let engine: ActionEngine
    public let registry: ToolRegistry
    public let planner: FridayPlanner
    public let listener: VoiceListener
    public let output: SpeechOutput
    public let web: WebAgentIntegration?
    let settings: @Sendable () -> VoiceSettings
    private let onTurn: (@Sendable (String, String, Language?) async -> Void)?

    var snapshot = AssistantSnapshot()
    private var observers: [UUID: @Sendable (AssistantSnapshot) -> Void] = [:]
    /// Commands in flight, by command id. They run one at a time (`queueTail`); a newer command of the same
    /// session supersedes the running one, a command of another session (scheduler, chat while a voice command
    /// runs) waits its turn.
    private struct RunningCommand {
        let session: String
        let task: Task<EngineResponse, Never>
        var text = ""
        var startedAt = Date()
        var itemID: UUID?
        /// A web task (or anything planned with the web agent): new requests run next to it (full duplex).
        var isLong = false
        var step: String?
    }
    private var running: [UUID: RunningCommand] = [:]
    private var queueTail: Task<Void, Never>?
    private var activeSession: ActivationSession?
    private var approvalContinuation: CheckedContinuation<Bool, Never>?
    private var approvalPrompt: PendingPrompt?
    /// A UI answer that arrived while `approve()` was still speaking or listening.
    private var approvalAnswer: Bool?
    private var manualContinuation: CheckedContinuation<Bool, Never>?
    private var manualPrompt: PendingPrompt?
    private var manualAnswer: Bool?
    /// What Friday last said aloud: a conversation-mode capture that repeats it is the speakers heard by the microphone.
    var lastSpokenReply = ""
    /// The voice reply being spoken while the model is still writing it (see `process`).
    private var voiceReply: VoiceReplyStream?
    /// A second instance of the wake-word engine, run only while a voice command works or Friday speaks, so "Jarvis…"
    /// interrupts (set by the composition root; nil: interruptions by the wake word are off).
    private var interruptionEngine: (any WakeWordEngine)?
    /// When the current voice turn's first audio reached the output (for the latency report).
    private var turnFirstAudioAt: Double?

    public func setInterruptionEngine(_ engine: (any WakeWordEngine)?) { interruptionEngine = engine }

    /// Removes Friday's voice from the microphone during conversations (set by the composition root; nil: none).
    private var echoCanceller: (any EchoCanceller)?
    private var echoCancellationStart: Task<EchoCancellationState, Never>?
    public func setEchoCanceller(_ canceller: (any EchoCanceller)?) { echoCanceller = canceller }

    /// Starts echo cancellation for the conversation, in the background: the switch takes about 0.4 s, which the
    /// person spends waiting for the reply anyway.
    private func beginEchoCancellation() {
        guard let echoCanceller, settings().echoCancellation, echoCancellationStart == nil else { return }
        echoCancellationStart = Task.detached(priority: .userInitiated) { await echoCanceller.begin() }
    }

    /// Whether Friday's output is kept out of the microphone now — echo cancellation running, or headphones —
    /// waiting for the switch when it is under way.
    func echoFreeOutput() async -> Bool {
        beginEchoCancellation()
        guard let start = echoCancellationStart else { return false }
        let state = await start.value
        return state == .active || state == .notNeeded
    }

    private func endEchoCancellation() {
        guard let echoCanceller, let start = echoCancellationStart else { return }
        echoCancellationStart = nil
        Task.detached(priority: .utility) {
            _ = await start.value
            await echoCanceller.end()
        }
    }

    /// Where activations are kept when the user allows it (`VoiceSettings.keepActivationSamples`).
    private var activationSamples: ActivationSamples?
    /// The clip of the current session's activation, labelled once we know what it was.
    private var sessionSampleID: Task<String?, Never>?

    public func setActivationSamples(_ store: ActivationSamples?) { activationSamples = store }

    /// Keeps the audio around the wake word (1.8 s before the detector's end of keyword, 0.4 s after), once that much
    /// has been recorded.
    private func keepActivationSample(endingAt endPosition: Int, label: ActivationSamples.Label) {
        guard settings().keepActivationSamples, let store = activationSamples else { return }
        let recorder = listener.recorder
        let rate = MicrophoneRecorder.sampleRate
        sessionSampleID = Task {
            try? await Task.sleep(for: .milliseconds(450))
            let samples = recorder.samples(from: max(0, endPosition - rate * 18 / 10), to: endPosition + rate * 4 / 10)
            return await store.add(samples, label: label)
        }
    }

    /// "It didn't hear me": the person said the wake word and nothing happened, and asks Friday to keep the last
    /// `seconds` of microphone audio (already in the recorder's ring buffer) as a missed activation for the next
    /// calibration. Only on that explicit request; never automatically.
    public func keepMissedActivation(seconds: Double = 4) async -> Bool {
        guard let store = activationSamples else { return false }
        let recorder = listener.recorder
        let end = recorder.position
        let samples = recorder.samples(from: max(0, end - Int(seconds * Double(MicrophoneRecorder.sampleRate))), to: end)
        return await store.add(samples, label: .missed) != nil
    }

    private func labelSessionSample(_ label: ActivationSamples.Label) {
        guard let pending = sessionSampleID, let store = activationSamples else { return }
        sessionSampleID = nil
        Task { if let id = await pending.value { await store.setLabel(label, for: id) } }
    }

    /// "That wasn't for you": the activation was a mistake (kept as such when samples are on), and the session ends.
    static let notForYouPhrases: Set<String> = [
        "no era para ti", "no te he llamado", "no te llamaba", "no hablaba contigo", "no estaba hablando contigo", "no era a ti",
        "that wasnt for you", "that was not for you", "i wasnt talking to you", "not you", "i didnt call you", "wrong person",
    ]

    public init(
        engine: ActionEngine, registry: ToolRegistry, planner: FridayPlanner, listener: VoiceListener, output: SpeechOutput,
        web: WebAgentIntegration?, settings: @escaping @Sendable () -> VoiceSettings,
        onTurn: (@Sendable (String, String, Language?) async -> Void)? = nil
    ) {
        self.engine = engine
        self.registry = registry
        self.planner = planner
        self.listener = listener
        self.output = output
        self.web = web
        self.settings = settings
        self.onTurn = onTurn
    }

    // MARK: Observation

    public func observe(_ handler: @escaping @Sendable (AssistantSnapshot) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        handler(snapshot)
        return id
    }

    public func stopObserving(_ id: UUID) { observers[id] = nil }

    public var current: AssistantSnapshot { snapshot }

    private func publish(_ change: (inout AssistantSnapshot) -> Void) {
        change(&snapshot)
        snapshot.revision += 1
        if snapshot.transcript.count > 400 { snapshot.transcript.removeFirst(snapshot.transcript.count - 400) }
        for handler in observers.values { handler(snapshot) }
    }

    func setPhase(_ phase: AssistantPhase) {
        publish { $0.phase = phase }
        if case .speaking = phase { lastTalkAt = Date() }
        if let session = activeSession {
            switch phase {
            case .listening: session.setPhase(.listening)
            case .thinking: session.setPhase(.thinking)
            case .acting, .waiting: session.setPhase(.acting)
            case .speaking: session.setPhase(.speaking)
            default: break
            }
        }
    }

    /// Back to idle unless another command is still running (the HUD must not show idle while it works). An error
    /// stays until the next interaction replaces it, so the HUD can show it before hiding.
    func settle() {
        guard running.isEmpty else { return }
        switch snapshot.phase {
        case .error: return
        case .listening, .interrupted:
            // A conversation listening for its next turn (a command finished in the background) stays so.
            if !snapshot.inVoiceSession { setPhase(.idle) }
        default: setPhase(.idle)
        }
    }

    func append(_ item: TranscriptItem) { publish { $0.transcript.append(item) } }

    // MARK: Typed commands (chat, IPC, hotkey)

    /// Runs a typed command through the same pipeline as voice.
    @discardableResult
    public func submit(_ text: String, source: CommandSource = .app, session: String = "chat", speak: Bool? = nil) async -> EngineResponse {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        append(TranscriptItem(role: .user, text: trimmed, source: source.rawValue))
        let response = await run(CommandRequest(text: trimmed, language: nil, source: source, session: session))
        let shouldSpeak = speak ?? (settings().speakResponses && (source == .voice || settings().speakTypedResponses))
        if shouldSpeak, !response.message.isEmpty, response.status != .cancelled {
            setPhase(.speaking(response.message))
            await output.speak(response.message, language: response.language)
            settle()
        }
        return response
    }

    /// Runs one tool call directly — a Settings button, an option the UI already resolved — without interpretation:
    /// no model is involved, and the result lands in the transcript like any other command's. The user line shows
    /// the tool's title, so the transcript reads "Connect Chrome" rather than "web.connect". It queues like any
    /// other command of its session.
    @discardableResult
    public func execute(_ call: ToolCall, source: CommandSource = .app, session: String = "chat", speak: Bool? = nil) async -> EngineResponse {
        let title = registry.descriptor(for: call.tool)?.title ?? call.tool.rawValue
        append(TranscriptItem(role: .user, text: title, source: source.rawValue))
        let itemID = UUID()
        append(TranscriptItem(id: itemID, role: .assistant, text: "", source: source.rawValue, isStreaming: true))
        for command in running.values where command.session == session { command.task.cancel() }
        let engine = engine
        let registry = registry
        let me = self
        let previous = queueTail
        let commandID = UUID()
        let task = Task<EngineResponse, Never> {
            _ = await previous?.value
            if Task.isCancelled {
                return EngineResponse(input: title, language: .en, status: .cancelled, message: "Cancelled.")
            }
            await me.commandStarted()
            let (events, continuation) = AsyncStream<EngineEvent>.makeStream()
            @Sendable func consume() async {
                for await event in events { await me.handle(event, registry: registry, itemID: itemID) }
            }
            async let consumed: Void = consume()
            let response = await engine.execute(call, source: source, session: session) { continuation.yield($0) }
            continuation.finish()
            await consumed
            return response
        }
        queueTail = Task { _ = await task.value }
        running[commandID] = RunningCommand(session: session, task: task, text: title, itemID: itemID)
        let response = await task.value
        running[commandID] = nil
        publish { snapshot in
            if let index = snapshot.transcript.firstIndex(where: { $0.id == itemID }) {
                snapshot.transcript[index].text = response.message
                snapshot.transcript[index].response = response
                snapshot.transcript[index].isStreaming = false
            }
            snapshot.pending = Self.pendingPrompt(for: response)
            snapshot.currentSteps = []
        }
        settle()
        let shouldSpeak = speak ?? (settings().speakResponses && settings().speakTypedResponses)
        if shouldSpeak, !response.message.isEmpty, response.status != .cancelled {
            setPhase(.speaking(response.message))
            await output.speak(response.message, language: response.language)
            settle()
        }
        return response
    }

    /// Executes one command through the engine, streaming progress into the transcript.
    ///
    /// Commands run one after another. A new command from the same session cancels the one in flight (the user
    /// corrected themselves); one from another session waits, so a scheduled command or a typed message never
    /// aborts a voice command that is being executed.
    ///
    /// Full duplex, a voice request can instead run `alongside` what is in flight (a question while a web search
    /// works): it neither cancels nor waits for the other commands.
    func run(_ request: CommandRequest, voiceLatency: LatencyReport? = nil, alongside: Bool = false, long: Bool = false) async -> EngineResponse {
        let itemID = UUID()
        append(TranscriptItem(id: itemID, role: .assistant, text: "", source: request.source.rawValue, isStreaming: true))
        if request.source == .voice, voiceReply != nil, voiceReply?.itemID == nil { voiceReply?.itemID = itemID }
        if !alongside {
            for command in running.values where command.session == request.session { command.task.cancel() }
        }
        let engine = engine
        let registry = registry
        let me = self
        let previous = alongside ? nil : queueTail
        let commandID = UUID()
        let task = Task<EngineResponse, Never> {
            _ = await previous?.value
            if Task.isCancelled {
                let language = request.language ?? LanguageDetector.detect(request.text, fallback: .en)
                return EngineResponse(input: request.text, language: language, status: .cancelled, message: language.pick("Cancelled.", "Cancelado."))
            }
            await me.commandStarted()
            // Engine events are consumed in order by one task, so a late `responseText` can never land after the
            // final transcript text.
            let (events, continuation) = AsyncStream<EngineEvent>.makeStream()
            @Sendable func consume() async {
                for await event in events { await me.handle(event, registry: registry, itemID: itemID) }
            }
            async let consumed: Void = consume()
            let response = await engine.process(request) { continuation.yield($0) }
            continuation.finish()
            await consumed
            return response
        }
        if !alongside { queueTail = Task { _ = await task.value } }
        running[commandID] = RunningCommand(session: request.session, task: task, text: request.text, itemID: itemID, isLong: long)
        let response = await task.value
        running[commandID] = nil
        await onTurn?(request.text, response.message, response.language)
        // Computed before `publish`: the closure holds exclusive access to `snapshot`, and reading it again from
        // inside would be an exclusivity violation (it aborted the app on every voice command).
        var latency = latencyReport(response: response, base: voiceLatency)
        if voiceLatency != nil { latency.responseAt = Date().timeIntervalSince1970 }
        publish { snapshot in
            if let index = snapshot.transcript.firstIndex(where: { $0.id == itemID }) {
                snapshot.transcript[index].text = response.message
                snapshot.transcript[index].response = response
                snapshot.transcript[index].isStreaming = false
            }
            snapshot.pending = Self.pendingPrompt(for: response)
            snapshot.currentSteps = []
            snapshot.lastLatency = latency
        }
        settle()
        return response
    }

    private func commandStarted() {
        setPhase(.thinking)
        publish { $0.currentSteps = [] }
    }

    /// The timings of one command: the voice part (wake word → listening, speech end → transcript) comes from the
    /// caller, routing/model/tool timings from the planner and the response.
    private func latencyReport(response: EngineResponse, base: LatencyReport?) -> LatencyReport {
        var report = base ?? LatencyReport()
        if let diagnostics = planner.lastDiagnostics {
            report.routingMs = diagnostics.routing?.latencyMs
            report.planningMs = diagnostics.modelLatencyMs
            report.path = diagnostics.path
            report.provider = diagnostics.providerID
            report.model = diagnostics.model
        }
        report.toolsMs = response.results.reduce(0) { $0 + $1.durationMs }
        report.totalMs = response.durationMs
        return report
    }

    private func handle(_ event: EngineEvent, registry: ToolRegistry, itemID: UUID) {
        switch event {
        case .planned(_, let steps):
            let titles = steps.map { registry.descriptor(for: $0.tool)?.title ?? $0.tool.rawValue }
            publish { $0.currentSteps = titles }
            if let first = titles.first { setPhase(.acting(first)) }
            if let id = running.first(where: { $0.value.itemID == itemID })?.key {
                if steps.contains(where: { $0.tool.rawValue.hasPrefix("web.") }) { running[id]?.isLong = true }
                running[id]?.step = titles.first
            }
        case .stepStarted(_, let callID):
            _ = callID
        case .stepFinished(_, let result):
            let line = (result.success ? "✓ " : "• ") + (registry.descriptor(for: result.tool)?.title ?? result.tool.rawValue) + ": " + String(result.message.prefix(160))
            append(TranscriptItem(role: .step, text: line, source: "engine", response: nil))
        case .responseText(_, let text):
            publish { snapshot in
                if let index = snapshot.transcript.firstIndex(where: { $0.id == itemID }), snapshot.transcript[index].isStreaming {
                    snapshot.transcript[index].text = text
                }
            }
            if voiceReply?.itemID == itemID { voiceReply?.receive(text) }
        }
    }

    static func pendingPrompt(for response: EngineResponse) -> PendingPrompt? {
        for result in response.results {
            if let confirmation = result.confirmation, let token = confirmation.token {
                return PendingPrompt(kind: .confirmation(destructive: confirmation.destructive), question: confirmation.prompt, options: [], token: token)
            }
            if let clarification = result.clarification {
                return PendingPrompt(kind: .clarification, question: clarification.question, options: clarification.options.map(\.label), token: clarification.token)
            }
        }
        return nil
    }

    /// Answers a pending confirmation/clarification (buttons in the UI).
    @discardableResult
    public func resolve(token: String, decision: PendingDecision, label: String? = nil, source: CommandSource = .app) async -> EngineResponse {
        if let label { append(TranscriptItem(role: .user, text: label, source: source.rawValue)) }
        setPhase(.thinking)
        let engine = engine
        let registry = registry
        let itemID = UUID()
        append(TranscriptItem(id: itemID, role: .assistant, text: "", source: source.rawValue, isStreaming: true))
        let me = self
        let (events, continuation) = AsyncStream<EngineEvent>.makeStream()
        @Sendable func consume() async {
            for await event in events { await me.handle(event, registry: registry, itemID: itemID) }
        }
        async let consumed: Void = consume()
        let response = await engine.resolve(token: token, decision: decision, source: source) { continuation.yield($0) }
        continuation.finish()
        await consumed
        publish { snapshot in
            if let index = snapshot.transcript.firstIndex(where: { $0.id == itemID }) {
                snapshot.transcript[index].text = response.message
                snapshot.transcript[index].response = response
                snapshot.transcript[index].isStreaming = false
            }
            snapshot.pending = Self.pendingPrompt(for: response)
        }
        settle()
        return response
    }

    /// Stops speech, cancels the running commands and withdraws every open question — in the UI and in the engine,
    /// so a cancelled confirmation can never be run by a later "yes". Irreversible steps that already ran stay reported.
    public func interrupt() async {
        await output.stop()
        await listener.cancel()
        for command in running.values { command.task.cancel() }
        approvalPrompt = nil
        manualPrompt = nil
        if let continuation = approvalContinuation { approvalContinuation = nil; continuation.resume(returning: false) }
        if let continuation = manualContinuation { manualContinuation = nil; continuation.resume(returning: false) }
        if let pending = snapshot.pending, let token = pending.token {
            switch pending.kind {
            case .confirmation, .clarification: _ = await engine.resolve(token: token, decision: .cancel, source: .app)
            case .browserApproval, .browserManual: break
            }
        }
        publish { $0.pending = nil }
        setPhase(.idle)
    }

    public func clearConversation() async {
        await engine.clearSession("voice")
        await engine.clearSession("chat")
        web?.resetConversation()
        publish { $0.transcript = []; $0.pending = nil }
    }

    // MARK: Voice interaction (called by the wake-word bridge)

    /// Seconds of audio before the detector's end-of-keyword time that belong to the command capture.
    static let commandStartMargin = 0.6

    /// The margin for the engine that detected the word: as much as it typically reports the word late, plus a little.
    /// sherpa-onnx reports ≈ 0.4 s after the word (median); the neural engine needs three steps above its threshold, so the
    /// word ends ≈ 0.16 s before its detection (median 0.04 s after the word end in the benchmark); starting the
    /// capture inside the name makes the recogniser hear "Jarvis, que horas" instead of "¿qué hora es?"
    /// (docs/VOICE_LATENCY.md).
    static func commandStartMargin(engineID: String) -> Double {
        engineID == "neural-jarvis" ? 0.2 : commandStartMargin
    }

    /// Whole utterances that stop Friday (besides what `StopCommand` recognises word by word).
    static let stopPhrases: Set<String> = ["stop", "cancel", "cancel that", "never mind", "nevermind", "forget it", "forget what i just said", "para", "cancela", "cancela eso", "olvidalo", "dejalo", "nada", "deja de hablar", "para de hablar", "no sigas", "no hables mas", "ya basta", "es suficiente", "stop talking", "that's enough", "thats enough", "be quiet", "shut up", "no more"]
    static let endPhrases: Set<String> = ["that's all", "thats all", "that is all", "thanks that's all", "thanks thats all", "thank you", "thanks", "stop listening", "go to sleep", "eso es todo", "gracias", "gracias eso es todo", "deja de escuchar", "ya esta", "nada mas", "adios", "hasta luego"]
    /// "Wait": stop talking or acting and listen again, silently.
    static let holdPhrases: Set<String> = ["wait", "hold on", "one moment", "one second", "espera", "espera un momento", "un momento", "un segundo", "espera un segundo"]
    /// Words that can make up a stop command on their own ("para ya", "cállate, Jarvis", "ok stop").
    static let stopCoreWords: Set<String> = ["para", "parar", "pare", "paren", "detente", "deten", "alto", "basta", "calla", "callate", "callese", "callaos", "silencio", "cancela", "cancelar", "cancelalo", "dejalo", "olvidalo", "suficiente", "stop", "cancel", "quiet", "enough", "shut", "halt", "abort", "hush", "silence", "nevermind", "duermete", "sleep", "adios", "bye", "goodbye"]
    static let stopFillerWords: Set<String> = ["ya", "vale", "ok", "okay", "jarvis", "friday", "por", "favor", "porfa", "please", "hey", "oye", "eh", "ahora", "now", "de", "hablar", "talking", "it", "that", "eso", "up", "ya", "no", "sigas", "mas", "more", "ahi", "right", "there", "a", "dormir", "go", "to", "listening", "escuchar", "deja", "the", "si", "hombre", "tio", "anda", "venga", "ok", "bien", "vale", "gracias", "thanks"]
    /// Words the stop-command recogniser is told to expect.
    public static let stopVocabulary = ["para", "cállate", "basta", "detente", "silencio", "cancela", "stop", "shut up", "quiet", "enough", "déjalo", "olvídalo", "Jarvis"]

    enum StopKind { case stop, hold }

    /// Whether a (partial) transcript is already a whole short command, so the listener may stop waiting for more after a
    /// brief pause: a stop or "wait", a time/date question, opening or closing one app, a music or volume control.
    /// Anything longer, joined ("abre Chrome y busca…") or open-ended keeps the full endpoint silence.
    static func isCompleteShortCommand(_ text: String) -> Bool {
        let normalized = UtteranceNormalizer.normalize(text).text
        let key = phraseKey(normalized.isEmpty ? text : normalized)
        let words = key.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 5 else { return false }
        if stopKind(key) != nil { return true }
        let joiners: Set<String> = ["y", "and", "luego", "then", "despues", "after", "pero", "but", "que", "para", "con", "with", "en", "in", "de"]
        if completeQuestions.contains(key) { return true }
        if let first = words.first, ["abre", "abrir", "open", "cierra", "close", "quit", "lanza", "launch"].contains(first) {
            let rest = words.dropFirst().filter { !["el", "la", "the", "app", "aplicacion"].contains($0) }
            return (1...2).contains(rest.count) && !rest.contains(where: joiners.contains)
        }
        return completeControls.contains(key)
    }

    static let completeQuestions: Set<String> = [
        "que hora es", "what time is it", "whats the time", "que dia es hoy", "que dia es", "what day is it", "que fecha es hoy",
        "whats the date", "what's the date", "what is the date",
    ]
    static let completeControls: Set<String> = [
        "pon musica", "ponme musica", "pon la musica", "play music", "play some music", "para la musica", "pausa la musica",
        "pausa", "pause", "pause the music", "stop the music", "siguiente", "siguiente cancion", "next", "next song", "next track",
        "cancion anterior", "previous song", "sube el volumen", "baja el volumen", "turn up the volume", "turn down the volume",
        "volume up", "volume down", "silencia", "mute", "reanuda", "resume", "continua la musica",
    ]

    /// Whether an utterance is a stop ("para", "cállate ya", "stop talking"), a hold ("espera"), or neither.
    /// "Para" as a preposition never qualifies: every word must be a stop or filler word ("para mañana" is not a stop).
    static func stopKind(_ text: String) -> StopKind? {
        let normalized = UtteranceNormalizer.normalize(text).text
        let key = phraseKey(normalized.isEmpty ? text : normalized)
        if holdPhrases.contains(key) { return .hold }
        if stopPhrases.contains(key) || endPhrases.contains(key) { return .stop }
        let words = key.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return nil }
        guard words.contains(where: { stopCoreWords.contains($0) }) else { return nil }
        return words.allSatisfy({ stopCoreWords.contains($0) || stopFillerWords.contains($0) }) ? .stop : nil
    }

    /// The form end/stop phrases are matched in: folded, without punctuation anywhere, single spaces.
    static func phraseKey(_ text: String) -> String {
        KeywordRouter.fold(text)
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"[.,!?¡¿;:"«»]"#, with: "", options: .regularExpression)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    private enum TurnOutcome {
        /// The user ended the conversation; the session ends when the handler returns.
        case ended
        /// Listen again, from `from` (nil: from now). `required` is true when a spoken answer is awaited or the
        /// user just interrupted Friday, so it applies even with conversation mode off.
        case listenAgain(from: Int?, required: Bool)
        /// Full duplex: the next turn was already heard (said over Friday's reply) and is handled without listening.
        case handle(UtteranceCapture)
    }

    public func handleActivation(_ event: WakeWordEvent, session: ActivationSession) async {
        let activatedAt = ContinuousClock.now
        activeSession = session
        // While the user speaks the command: load the local model and open the online voice's connections.
        planner.prewarm()
        let output = output
        Task { await output.prepareForReply() }
        session.beginCommand()
        let endPosition = listener.recorder.position(at: event.audioEndTime)
        // The runtime cancels the handler task when detection is disabled or the session times out; the listener,
        // the speech and the voice command in flight do not see that on their own.
        await withTaskCancellationHandler {
            await runVoiceSession(wakeWordEndPosition: endPosition, activatedAt: activatedAt, confidence: event.confidence,
                                  startMargin: Self.commandStartMargin(engineID: event.engineID))
        } onCancel: {
            Task { await self.voiceSessionCancelled() }
        }
        activeSession = nil
    }

    private func voiceSessionCancelled() async {
        await listener.cancel()
        await output.stop()
        for command in running.values where command.session == "voice" { command.task.cancel() }
    }

    /// The voice session after a wake word: verify (optionally), acknowledge, listen, act, speak, follow up.
    /// Returning ends the wake-word session. `wakeWordEndPosition` is the recorder position of the detector's
    /// end-of-keyword time.
    func runVoiceSession(
        wakeWordEndPosition endPosition: Int, activatedAt: ContinuousClock.Instant = .now, confidence: Float? = nil,
        startMargin: Double = Assistant.commandStartMargin
    ) async {
        let clock = ContinuousClock()
        let settings = settings()
        publish { $0.inVoiceSession = true }
        defer { publish { $0.inConversation = false; $0.inVoiceSession = false }; settle(); endEchoCancellation() }
        var latency = LatencyReport()
        // A detector that reports a confident score needs no second opinion: the recognition of the audio around the
        // keyword (0.3–0.6 s) is spent only on the detections it is unsure of (or on engines that report no score).
        let confident = settings.verifyOnlyUncertain && (confidence.map { Double($0) >= settings.confidentWakeScore } ?? false)
        latency.wakeConfidence = confidence.map(Double.init)
        latency.activatedAt = Self.wall(activatedAt)
        if settings.verifyWakeWord, !confident {
            let verification = await listener.verifyWakeWord(endingAt: endPosition, wakeWord: settings.wakeWord, margin: startMargin)
            latency.wakeVerificationMs = verification.durationMs
            switch verification.outcome {
            case .rejected(let transcript):
                Self.logger.info("activation rejected after \(verification.durationMs) ms: heard \(transcript, privacy: .private)")
                publish { $0.lastLatency = latency }
                keepActivationSample(endingAt: endPosition, label: .falseActivation)
                return
            case .accepted(let transcript):
                Self.logger.debug("wake word verified in \(verification.durationMs) ms: \(transcript, privacy: .private)")
            case .skipped(let reason):
                Self.logger.info("wake word not verified (\(reason, privacy: .public)); continuing")
            }
        }
        // Where the wake word ended in the shared ring buffer: the command starts there. The detector fires a few
        // hundred milliseconds after the keyword's last sound (it needs right context), so the capture starts that
        // much earlier or the first word of a command spoken in one breath ("Jarvis what time is it") is lost; the
        // normaliser strips whatever tail of the wake word the recogniser hears.
        var startPosition = max(0, endPosition - Int(startMargin * Double(MicrophoneRecorder.sampleRate)))
        keepActivationSample(endingAt: endPosition, label: .unconfirmed)
        var language = settings.promptLanguage
        switch settings.acknowledgementStyle {
        case .chime: Task { await self.output.chime() }
        case .spoken: Task { [language] in await self.output.speak(language.pick("Yes?", "¿Sí?"), language: language) }
        case .silent: break
        }
        var waitForSpeech = settings.noSpeechTimeoutSeconds
        var reprompted = false
        var quietWhileWorking = 0.0
        /// While a follow-up window is open (conversation mode, nothing asked): when it closes. Speech in the room that
        /// is not addressed to Friday is ignored and does not extend it, so a conversation nearby never keeps the
        /// session — and the wake word — busy.
        var followUpDeadline: ContinuousClock.Instant?
        latency.wakeToListenMs = milliseconds(activatedAt.duration(to: clock.now))
        latency.listeningAt = Date().timeIntervalSince1970
        // Another conversation provider (Settings ▸ Voice): it runs the session; Friday's planner still does the work.
        // A speech-to-speech model that does not transcribe (PersonaPlex) instead joins Friday's own session: it hears
        // everything and may answer small talk in its voice, and Friday keeps every other turn.
        var companion: ProviderVoice?
        if let provider = await externalProvider(id: settings.conversationProvider) {
            if !provider.capabilities.transcribesUser {
                companion = await startProviderVoice(provider, from: startPosition)
            } else if await runProviderSession(provider, from: startPosition, language: nil) {
                return
            } else {
                Self.logger.info("conversation provider unavailable; using Friday's own pipeline")
            }
        }
        let voice = companion
        defer { if let voice { Task { await voice.end() } } }
        /// A turn heard while Friday was speaking (full duplex): handled next, without listening for it again.
        var heardOver: UtteranceCapture?
        while !Task.isCancelled {
            let me = self
            // A follow-up must begin within its window: continuous talk in the room must not hold the session open.
            let giveUp = followUpDeadline.map { Double(clock.now.duration(to: $0).components.seconds) + 10 }
            // Results of work that finished while the conversation went on are said between turns.
            if heardOver == nil, !announcements.isEmpty {
                switch await speakAnnouncements() {
                case .heard(let capture)?: heardOver = capture
                case .stop?: await interrupt(); return
                default: break
                }
                startPosition = listener.recorder.position
            }
            let outcome: ListenOutcome
            if let capture = heardOver {
                heardOver = nil
                outcome = .utterance(capture)
            } else {
                setPhase(.listening(partial: ""))
                outcome = await listener.listen(
                    from: startPosition, waitForSpeech: waitForSpeech, giveUpAfter: giveUp,
                    isComplete: { Assistant.isCompleteShortCommand($0) }
                ) { partial in
                    Task { await me.setPhase(.listening(partial: partial)) }
                    // The person talks: the model's voice stops at once (its turn is over).
                    if let voice { Task { await voice.personSpoke(partial) } }
                }
            }
            let turn: TurnOutcome
            switch outcome {
            case .silence:
                // The conversation model is still talking (a reply longer than the follow-up window): not silence.
                if let voice, await voice.isSpeaking {
                    startPosition = listener.recorder.position
                    continue
                }
                // Work still running for this conversation keeps it open (up to two minutes of quiet), so its result
                // is said when it arrives instead of after the next wake word.
                if !announcements.isEmpty || (adoptedJobs > 0 && quietWhileWorking < 120) {
                    quietWhileWorking += settings.conversationTimeoutSeconds
                    startPosition = listener.recorder.position
                    continue
                }
                // Nothing after the wake word: ask once. In a conversation, silence simply ends it.
                guard !snapshot.inConversation, !reprompted else { return }
                reprompted = true
                await output.speak(language.pick("Yes?", "¿Sí?"), language: language)
                startPosition = listener.recorder.position
                waitForSpeech = min(4, settings.noSpeechTimeoutSeconds)
                continue
            case .unintelligible:
                // Speech, but no words: ask again once rather than ending the session with an error.
                guard !reprompted else { return }
                reprompted = true
                await output.speak(language.pick("Sorry?", "¿Perdona?"), language: language)
                startPosition = listener.recorder.position
                waitForSpeech = min(4, settings.noSpeechTimeoutSeconds)
                continue
            case .cancelled:
                // A result to announce stopped a quiet wait for a follow-up: say it, then listen again.
                guard announcementPending else { return }
                announcementPending = false
                startPosition = listener.recorder.position
                continue
            case .failed(let reason):
                // A real recogniser problem (none available, the session could not start): say so, in the user's
                // language, and end the session.
                Self.logger.error("listening failed: \(reason.en, privacy: .public)")
                setPhase(.error(reason.resolved(language)))
                await output.speak(reason.resolved(language), language: language)
                return
            case .utterance(let capture):
                let modelSaid = await voice?.heardText ?? ""
                if snapshot.inConversation, Self.isEcho(capture.text, of: lastSpokenReply) || Self.isEcho(capture.text, of: modelSaid) {
                    Self.logger.info("ignored an echo of Friday's own speech")
                    startPosition = listener.recorder.position
                    continue
                }
                if let deadline = followUpDeadline, snapshot.pending == nil,
                   !Self.isAddressedToFriday(capture.text, wakeWord: settings.wakeWord, variants: settings.wakeWordVariants) {
                    Self.logger.info("ignored a follow-up that is not addressed to Friday")
                    let remaining = clock.now.duration(to: deadline)
                    guard remaining > .milliseconds(500) else { return }
                    startPosition = listener.recorder.position
                    waitForSpeech = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
                    continue
                }
                if let heard = capture.language { language = heard }
                // From the first reply on, Friday may be talked over: remove its own voice from the microphone.
                if settings.fullDuplex || settings.bargeInEnabled { beginEchoCancellation() }
                if let voice, await answeredByProviderVoice(voice, capture: capture) {
                    turn = .listenAgain(from: nil, required: true)
                } else {
                    turn = await process(capture, latency: &latency, clock: clock)
                }
            }
            reprompted = false
            switch turn {
            case .ended:
                Self.logger.info("voice session ended")
                return
            case .listenAgain(let resumeFrom, let required):
                guard required || settings.conversationMode, !Task.isCancelled else { return }
                publish { $0.inConversation = true }
                startPosition = resumeFrom ?? listener.recorder.position
                waitForSpeech = settings.conversationTimeoutSeconds
                // Every follow-up must be addressed to Friday — also the words that interrupted it, since people
                // talking near the Mac can trigger a barge-in — except an answer to a question Friday asked (the
                // filter skips those while `pending` is set).
                followUpDeadline = clock.now + .seconds(settings.conversationTimeoutSeconds)
                latency = LatencyReport()
            case .handle(let capture):
                guard !Task.isCancelled else { return }
                publish { $0.inConversation = true }
                heardOver = capture
                followUpDeadline = nil
                waitForSpeech = settings.conversationTimeoutSeconds
                latency = LatencyReport()
            }
        }
    }

    private func process(_ capture: UtteranceCapture, latency: inout LatencyReport, clock: ContinuousClock) async -> TurnOutcome {
        if let ended = capture.speechEndedAt { latency.speechEndToTranscriptMs = milliseconds(ended.duration(to: capture.transcriptReadyAt)) }
        latency.endpointMs = Int(capture.quietBeforeEndpoint * 1000)
        latency.quickEndpoint = capture.quickEndpoint
        if let ended = capture.speechEndedAt {
            latency.endpointAt = Self.wall(ended)
            latency.lastSpeechAt = Self.wall(ended) - capture.quietBeforeEndpoint
        }
        latency.transcriptAt = Self.wall(capture.transcriptReadyAt)
        let settings = settings()
        let language = capture.language ?? LanguageDetector.detect(capture.text, fallback: .en)
        if Self.notForYouPhrases.contains(Self.phraseKey(UtteranceNormalizer.normalize(capture.text).text)) {
            Self.logger.info("the user said the activation was not for Friday")
            labelSessionSample(.falseActivation)
            await interrupt()
            publish { $0.inConversation = false }
            return .ended
        }
        // Full duplex: a turn may be about the work already in flight — how it is going, cancelling one task,
        // correcting it — or a new request that runs next to a long one.
        var commandText = capture.text
        var alongside = false
        // A short, natural opening said at once ("De acuerdo, lo cambio"), when the turn calls for one.
        var opening: String?
        if settings.fullDuplex {
            let active = activeVoiceTasks()
            switch ConversationTasks.relation(of: capture.text, to: active) {
            case .status(let id):
                if let task = active.first(where: { $0.id == id }) {
                    append(TranscriptItem(role: .user, text: capture.text, source: "voice"))
                    return await sayInTurn(ConversationTasks.statusReply(for: task, language: language), language: language)
                }
            case .cancel(let id):
                append(TranscriptItem(role: .user, text: capture.text, source: "voice"))
                labelSessionSample(.confirmed)
                return await sayInTurn(await cancelVoiceTask(id, language: language), language: language)
            case .correction(let id):
                if let task = active.first(where: { $0.id == id }) {
                    commandText = ConversationTasks.merged(original: task.text, correction: capture.text, language: language)
                    let note = await cancelVoiceTask(id, language: language, quietlyIfNothingDone: true)
                    if !note.isEmpty { append(TranscriptItem(role: .system, text: note, source: "voice")) }
                    alongside = active.contains { $0.id != id && $0.isLong }
                    opening = language.pick("Okay, changing that.", "De acuerdo, lo cambio.")
                    Self.logger.info("turn corrects the running task")
                }
            case .independent:
                alongside = active.contains(where: \.isLong)
            }
            // "Busca hoteles en Zúrich; mientras, dime cuánto son 850 francos": the first runs in the background.
            if let split = ConversationTasks.splitConcurrent(commandText) {
                startBackgroundVoiceCommand(split.background, language: capture.language)
                commandText = split.now
                alongside = true
            }
        }
        // "Para", "cállate", "gracias, eso es todo": stop everything and go back to waiting for the wake word, without
        // a word. "Espera": stop, and listen again, also silently.
        switch Self.stopKind(capture.text) {
        case .stop?:
            Self.logger.info("utterance is a stop command: ending the session")
            await interrupt()
            publish { $0.inConversation = false }
            return .ended
        case .hold?:
            await interrupt()
            return .listenAgain(from: nil, required: true)
        case nil:
            break
        }
        // A request followed the wake word: it was meant for Friday.
        labelSessionSample(.confirmed)
        // Pending question? The engine resolves yes/no/option answers itself through the same session.
        append(TranscriptItem(role: .user, text: capture.text, source: "voice"))
        let started = clock.now
        let request = CommandRequest(text: commandText, language: capture.language, source: .voice, session: "voice")
        turnFirstAudioAt = nil
        let outcome = await runSpeakingAndWatching(request, latency: latency, language: language, speak: settings.speakResponses, alongside: alongside,
                                                   opening: opening)
        latency.totalMs = milliseconds(started.duration(to: clock.now))
        let total = latency.totalMs
        let done = Date().timeIntervalSince1970
        let firstAudio = turnFirstAudioAt
        let lastSpeech = latency.lastSpeechAt
        publish { snapshot in
            var merged = snapshot.lastLatency ?? LatencyReport()
            merged.totalMs = total
            merged.speechDoneAt = done
            merged.firstAudioAt = firstAudio
            if let firstAudio, let lastSpeech { merged.firstAudioMs = Int((firstAudio - lastSpeech) * 1000) }
            snapshot.lastLatency = merged
        }
        switch outcome {
        case .stopped(let heard):
            Self.logger.info("stopped by voice: \(heard, privacy: .private)")
            publish { $0.inConversation = false }
            return .ended
        case .interrupted(let position):
            // The words that interrupted Friday are already in the ring buffer: the next capture starts there.
            return .listenAgain(from: position, required: true)
        case .heard(let capture):
            return .handle(capture)
        case .abandoned:
            // "Espera" and then nothing: the reply is dropped and Friday listens, as after any answer.
            return .listenAgain(from: nil, required: true)
        case .finished:
            // A spoken question needs a spoken answer: listen again even with conversation mode off.
            return .listenAgain(from: nil, required: snapshot.pending != nil)
        }
    }

    enum VoiceTurnResult: Sendable {
        case finished
        /// Barge-in: the user started talking over the reply at this recorder position.
        case interrupted(Int)
        /// Full duplex: the user said this over the reply; the reply stopped and it is the next turn.
        case heard(UtteranceCapture)
        /// The user asked Friday to wait, then said nothing: the reply was dropped.
        case abandoned
        /// A stop command was heard while the command ran or the reply was spoken.
        case stopped(String)
    }

    private enum TurnEvent: Sendable {
        case response(EngineResponse)
        case speech(BargeIn?)
        /// Full duplex: the person spoke to Friday while the command worked and nothing was being said.
        case heardWhileWorking(UtteranceCapture)
        case stopHeard(String)
        case wakeWord(Int)
        case idle
    }

    /// Runs a voice command and speaks its reply, with three things alongside:
    ///  * the reply is spoken while the model is still writing it (phrase by phrase, see `VoiceReplyStream`);
    ///  * a stop command ("para", "cállate", "stop") cancels the command and the speech at any moment;
    ///  * a command still working after a few seconds gets a short "un momento", so silence never feels like a hang.
    private func runSpeakingAndWatching(_ request: CommandRequest, latency: LatencyReport, language: Language, speak: Bool, alongside: Bool = false,
                                        opening: String? = nil) async -> VoiceTurnResult {
        let (segments, continuation) = AsyncStream<String>.makeStream()
        let reply = VoiceReplyStream(continuation: continuation, language: language)
        if speak, let opening { reply.say(opening) }
        voiceReply = reply
        defer { voiceReply = nil }
        let listener = listener
        let me = self
        let watchFrom = listener.recorder.position
        let acknowledge = settings().acknowledgeLongTasks
        let watch = settings().stopWatcherEnabled
        let wakeEngine = settings().wakeWordDuringSpeech ? interruptionEngine : nil
        let wakeWord = settings().wakeWord
        let variants = settings().wakeWordVariants
        let fullDuplex = settings().fullDuplex
        // The command runs on its own: when the turn moves on without its answer (the person talked over Friday and
        // asked something else), it keeps working and its result is announced when it arrives.
        let job = Task { await me.run(request, voiceLatency: latency, alongside: alongside) }
        let result = await withTaskGroup(of: TurnEvent.self) { group in
            group.addTask { await Self.valueUnlessCancelled(of: job).map(TurnEvent.response) ?? .idle }
            if let wakeEngine {
                group.addTask {
                    // Friday saying the name itself (a reply that contains "Jarvis") must not interrupt it.
                    let heard = await listener.waitForWakeWord(engine: wakeEngine, from: watchFrom) {
                        WakeWordMatcher.matches(reply.spokenText, wakeWord: wakeWord, variants: variants)
                    }
                    return heard.map(TurnEvent.wakeWord) ?? .idle
                }
            }
            if watch {
                group.addTask {
                    // Full duplex, "olvídalo" / "cancela lo de…" is a cancel by reference, heard by the work listener.
                    let heard = await listener.watchForCommand(from: watchFrom, language: language) { text in
                        Assistant.stopKind(text) == .stop && !(fullDuplex && ConversationTasks.isCancelByReference(text))
                    }
                    return heard.map(TurnEvent.stopHeard) ?? .idle
                }
            }
            if fullDuplex {
                group.addTask { await me.listenWhileWorking(from: watchFrom).map(TurnEvent.heardWhileWorking) ?? .idle }
            }
            if speak {
                group.addTask { .speech(await me.speakWithBargeIn(segments: segments, language: language)) }
                if acknowledge {
                    group.addTask {
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { await me.acknowledgeIfStillWorking(language: language) }
                        return .idle
                    }
                }
            } else {
                continuation.finish()
            }
            var result: VoiceTurnResult = .finished
            var responded = false
            var spoke = !speak
            /// A reply that arrived after the streamed speech had already ended (a question Friday asked aloud
            /// mid-task — a browser approval — takes over the voice and ends that stream): spoken on its own.
            var unspoken: (text: String, language: Language)?
            while let event = await group.next() {
                switch event {
                case .response(let response):
                    Self.logger.info("turn: response (\(response.status.rawValue, privacy: .public))")
                    responded = true
                    lastSpokenReply = response.message
                    if response.status == .cancelled || response.message.isEmpty || !speak {
                        voiceReply?.finish(with: nil)
                    } else if spoke {
                        unspoken = (response.message, response.language)
                    } else {
                        setPhase(.speaking(response.message))
                        voiceReply?.finish(with: response.message)
                    }
                case .speech(let bargeIn):
                    Self.logger.info("turn: speech ended\(bargeIn == nil ? "" : " by a barge-in", privacy: .public)")
                    spoke = true
                    switch bargeIn {
                    case nil:
                        break
                    case .at(let interruptedAt):
                        result = .interrupted(interruptedAt)
                        // The user is talking over Friday: what is still running for this session yields to them.
                        for command in running.values where command.session == "voice" { command.task.cancel() }
                    case .heard(let capture):
                        // Full duplex: the reply stopped; the work goes on until the next turn decides about it (a
                        // new request replaces it, a question about it leaves it running).
                        voiceReply?.finish(with: nil)
                        result = .heard(capture)
                    case .stop(let text):
                        await interrupt()
                        voiceReply?.finish(with: nil)
                        result = .stopped(text)
                    case .abandoned:
                        voiceReply?.finish(with: nil)
                        result = .abandoned
                    }
                case .heardWhileWorking(let capture):
                    Self.logger.info("turn: the person spoke while the command worked")
                    voiceReply?.finish(with: nil)
                    await output.stop()
                    result = .heard(capture)
                case .stopHeard(let text):
                    Self.logger.info("turn: stop command heard")
                    await interrupt()
                    voiceReply?.finish(with: nil)
                    result = .stopped(text)
                case .wakeWord(let position):
                    // "Jarvis…" over Friday: stop talking and working, and listen from the name on (the words after it
                    // decide: "para" ends the session, "espera" waits, anything else is the new command).
                    Self.logger.info("turn: interrupted by the wake word")
                    await output.stop()
                    for command in running.values where command.session == "voice" { command.task.cancel() }
                    voiceReply?.finish(with: nil)
                    let margin = Int(Self.commandStartMargin(engineID: wakeEngine?.identifier ?? "") * Double(MicrophoneRecorder.sampleRate))
                    result = .interrupted(max(0, position - margin))
                case .idle:
                    break
                }
                if case .stopped = result { break }
                if case .interrupted = result { break }
                if case .heard = result { break }
                if case .abandoned = result { break }
                if responded, spoke { break }
            }
            group.cancelAll()
            if !responded { adopt(job) }
            if case .finished = result, let unspoken {
                setPhase(.speaking(unspoken.text))
                switch await speakWithBargeIn(text: unspoken.text, language: unspoken.language) {
                case nil: break
                case .at(let at): result = .interrupted(at)
                case .heard(let capture): result = .heard(capture)
                case .stop(let text): await interrupt(); result = .stopped(text)
                case .abandoned: result = .abandoned
                }
            }
            return result
        }
        return result
    }

    // MARK: Conversation providers

    /// Conversation backends besides Friday's own pipeline (none ship today: see docs/PERSONAPLEX_EVALUATION.md).
    private var conversationProviders: [any RealtimeConversationProvider] = []

    public func setConversationProviders(_ providers: [any RealtimeConversationProvider]) {
        conversationProviders = providers.filter { !$0.isBuiltInPipeline }
    }

    public var availableConversationProviders: [any RealtimeConversationProvider] {
        [CascadedConversationProvider()] + conversationProviders
    }

    private func externalProvider(id: String) async -> (any RealtimeConversationProvider)? {
        guard id != CascadedConversationProvider.identifier,
              let provider = conversationProviders.first(where: { $0.id == id }) else { return nil }
        guard case .available = await provider.availability() else { return nil }
        // Someone who only speaks a language the model does not would never hear it: not worth its memory and GPU.
        if let only = settings().spokenLanguage.fixedLanguage, !provider.capabilities.languages.contains(only) { return nil }
        return provider
    }

    // MARK: Full duplex: work that outlives its turn

    /// Results of voice commands that finished after their turn had moved on, spoken between turns.
    private var announcements: [EngineResponse] = []
    /// A quiet follow-up wait was cancelled so that an announcement could be made.
    private var announcementPending = false

    /// The voice commands in flight, oldest first, as the conversation rules see them.
    func activeVoiceTasks() -> [ConversationTasks.Active] {
        let now = Date()
        return running.filter { $0.value.session == "voice" && !$0.value.task.isCancelled }
            .map { ConversationTasks.Active(id: $0.key, text: $0.value.text, startedAt: $0.value.startedAt,
                                            isLong: $0.value.isLong || now.timeIntervalSince($0.value.startedAt) > 4, step: $0.value.step) }
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// Waits for `task` unless the waiting task is cancelled (the task itself goes on).
    static func valueUnlessCancelled<T: Sendable>(of task: Task<T, Never>) async -> T? {
        let gate = ResumeOnce<T?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                Task { gate.resume(await task.value) }
            }
        } onCancel: {
            gate.resume(nil)
        }
    }

    /// Full duplex: listens while a command works and Friday is silent, so the person can ask how it is going, correct
    /// it or ask something else without the wake word. While Friday speaks the barge-in detector has the microphone;
    /// Friday's own echo, backchannels and talk not meant for it are let through.
    private func listenWhileWorking(from start: Int) async -> UtteranceCapture? {
        // Quick commands answer before this matters; waiting also keeps the microphone free for the reply's own
        // barge-in detector, and recognition is not doubled for every short command.
        let began = Date()
        try? await Task.sleep(for: .seconds(1.2))
        var position = (lastTalkAt ?? .distantPast) > began ? listener.recorder.position : start
        let me = self
        while !Task.isCancelled {
            guard isWorking else {
                try? await Task.sleep(for: .milliseconds(100))
                position = listener.recorder.position
                continue
            }
            let listenStarted = Date()
            let phaseBefore = snapshot.phase
            let outcome = await listener.listen(
                from: position, waitForSpeech: 4, giveUpAfter: 30, isComplete: { Assistant.isCompleteShortCommand($0) }
            ) { partial in
                Task { await me.showPartialWhileWorking(partial) }
            }
            if Task.isCancelled { return nil }
            position = listener.recorder.position
            if case .listening = snapshot.phase { setPhase(phaseBefore) }
            switch outcome {
            case .utterance(let capture):
                // Friday started talking during this capture: it may be its own voice; the barge-in path decides.
                if let talked = lastTalkAt, talked >= listenStarted { continue }
                let settings = settings()
                switch Self.overlapIntent(capture.text, spoken: lastSpokenReply, wakeWord: settings.wakeWord, variants: settings.wakeWordVariants) {
                case .turn, .stop, .hold:
                    return capture
                case .backchannel, .resume, .echo, .notForFriday:
                    continue
                }
            case .silence, .unintelligible, .cancelled:
                // Silence: listen on. Cancelled: another listen took the microphone; wait for it.
                try? await Task.sleep(for: .milliseconds(50))
                continue
            case .failed:
                return nil
            }
        }
        return nil
    }

    /// Thinking or running a step, with nothing being said or asked: the person may talk to Friday about it.
    private var isWorking: Bool {
        switch snapshot.phase {
        case .thinking, .acting: return snapshot.pending == nil
        case .listening(let partial): return !partial.isEmpty
        default: return false
        }
    }

    /// When Friday last started (or resumed) talking: a capture that overlaps it may contain its own voice.
    private var lastTalkAt: Date?

    private func showPartialWhileWorking(_ partial: String) {
        guard !partial.isEmpty, isWorking else { return }
        setPhase(.listening(partial: partial))
    }

    /// Keeps track of a command whose turn ended without its answer, and announces the answer when it comes.
    private func adopt(_ job: Task<EngineResponse, Never>) {
        let me = self
        adoptedJobs += 1
        Task { await me.announce(await job.value) }
    }

    /// Voice commands whose turn moved on, still running.
    private var adoptedJobs = 0

    private func announce(_ response: EngineResponse) async {
        adoptedJobs -= 1
        guard response.status != .cancelled, !response.message.isEmpty, settings().speakResponses else { return }
        if snapshot.inVoiceSession {
            announcements.append(response)
            // A session waiting quietly for a follow-up says it at once; one where the person is talking, after.
            let quiet: Bool
            switch snapshot.phase {
            case .listening(let partial): quiet = partial.isEmpty
            case .idle: quiet = true
            default: quiet = false
            }
            if quiet {
                announcementPending = true
                await listener.cancel()
            }
        } else {
            setPhase(.speaking(response.message))
            lastSpokenReply = response.message
            await output.speak(response.message, language: response.language)
            settle()
        }
    }

    /// Speaks the waiting announcements (they can be talked over like any reply).
    private func speakAnnouncements() async -> BargeIn? {
        while !announcements.isEmpty {
            let next = announcements.removeFirst()
            setPhase(.speaking(next.message))
            lastSpokenReply = next.message
            if let bargeIn = await speakWithBargeIn(text: next.message, language: next.language) { return bargeIn }
        }
        return nil
    }

    /// Runs the first of two requests said in one breath in the background; its answer is announced.
    private func startBackgroundVoiceCommand(_ text: String, language: Language?) {
        append(TranscriptItem(role: .user, text: text, source: "voice"))
        let request = CommandRequest(text: text, language: language, source: .voice, session: "voice")
        let me = self
        adopt(Task { await me.run(request, alongside: true, long: true) })
    }

    /// Cancels one voice command and says what that means: nothing, or which steps had already happened (those are
    /// not undone, and Friday does not pretend they are).
    private func cancelVoiceTask(_ id: UUID, language: Language, quietlyIfNothingDone: Bool = false) async -> String {
        guard let command = running[id] else {
            return quietlyIfNothingDone ? "" : language.pick("That had already finished.", "Eso ya había terminado.")
        }
        command.task.cancel()
        let response = await withTaskGroup(of: EngineResponse?.self) { group in
            group.addTask { await Self.valueUnlessCancelled(of: command.task) }
            group.addTask { try? await Task.sleep(for: .seconds(2)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let done = (response?.results ?? []).filter { $0.success && registry.descriptor(for: $0.tool)?.safety != .readOnly }
        guard !done.isEmpty else {
            return quietlyIfNothingDone ? "" : language.pick("OK, I've dropped it.", "Vale, lo dejo.")
        }
        let titles = done.map { registry.descriptor(for: $0.tool)?.title ?? $0.tool.rawValue }.joined(separator: ", ")
        return language.pick("Stopped. It had already done this, which is not undone automatically: \(titles).",
                             "Parado. Ya había hecho esto, que no se deshace solo: \(titles).")
    }

    /// A short reply within a voice turn (a status, a cancellation): spoken, in the transcript, and the conversation goes on.
    private func sayInTurn(_ text: String, language: Language) async -> TurnOutcome {
        append(TranscriptItem(role: .assistant, text: text, source: "voice"))
        lastSpokenReply = text
        guard settings().speakResponses else { return .listenAgain(from: nil, required: true) }
        setPhase(.speaking(text))
        switch await speakWithBargeIn(text: text, language: language) {
        case .heard(let capture)?: return .handle(capture)
        case .stop?: await interrupt(); publish { $0.inConversation = false }; return .ended
        case .at(let position)?: return .listenAgain(from: position, required: true)
        default: return .listenAgain(from: nil, required: true)
        }
    }

    private func speakWithBargeIn(text: String, language: Language) async -> BargeIn? {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        for phrase in SpeechSegmenter.segments(SpokenText.clean(text)) { continuation.yield(phrase) }
        continuation.finish()
        return await speakWithBargeIn(segments: stream, language: language)
    }

    /// How many "un momento" were said (the next one is a different phrase).
    private var acknowledgements = 0

    /// "Un momento" when the command is still thinking or acting and nothing has been said yet.
    private func acknowledgeIfStillWorking(language: Language) {
        guard let reply = voiceReply, !reply.hasSpoken, !running.isEmpty, snapshot.pending == nil else { return }
        switch snapshot.phase {
        case .thinking, .acting:
            // Varied, so a series of long tasks does not sound like a machine repeating itself.
            let phrases = language == .es ? ["Un momento.", "Déjame ver.", "Ya lo miro."] : ["One moment.", "Let me check.", "On it."]
            reply.say(phrases[acknowledgements % phrases.count])
            acknowledgements += 1
        default:
            break
        }
    }

    /// How speech over Friday's reply ended it.
    enum BargeIn: Sendable {
        /// Speech at this recorder position stopped the reply; the next capture starts there (half duplex).
        case at(Int)
        /// Full duplex: what the person said over the reply, heard and understood as their next turn.
        case heard(UtteranceCapture)
        /// "Para" over the reply.
        case stop(String)
        /// "Espera", and then nothing within the conversation's window.
        case abandoned
    }

    /// Speaks the phrases as they arrive. With barge-in enabled, sustained speech clearly louder than the playback the
    /// microphone picks up interrupts the speech; the detector calibrates on the playback itself, so it only starts once
    /// the first audio chunk plays. Half duplex, the reply stops there. Full duplex, it pauses and Friday listens to what
    /// is being said: a backchannel ("sí", "vale"), "sigue", a cough or its own echo resume it where it paused; "espera"
    /// keeps it paused; "para" stops it; anything else is the person's next turn. Returns nil when the reply was spoken
    /// to the end.
    private func speakWithBargeIn(segments: AsyncStream<String>, language: Language) async -> BargeIn? {
        let output = output
        let listener = listener
        let me = self
        let onFirstAudio: @Sendable () -> Void = { Task { await me.speechStarted() } }
        guard settings().bargeInEnabled else {
            await output.speak(segments: segments, language: language, onStart: onFirstAudio)
            return nil
        }
        let (playbackStarted, startSignal) = AsyncStream<Void>.makeStream()
        let sensitivity = settings().interruptionSensitivity
        let fullDuplex = settings().fullDuplex
        let echoCanceller = echoCanceller
        let player = output.player
        return await withTaskGroup(of: BargeIn?.self) { group in
            group.addTask {
                await output.speak(segments: segments, language: language) { onFirstAudio(); startSignal.yield() }
                startSignal.finish()
                return nil
            }
            group.addTask {
                var iterator = playbackStarted.makeAsyncIterator()
                guard await iterator.next() != nil else { return nil }  // nothing was played
                let routed = await player.isRoutedThroughEchoCanceller
                let echoCancelled = echoCanceller?.state == .active && routed
                // Louder and longer than for a normal endpoint while Friday talks (Jarvis-Live's echo rule): its own
                // voice through the speakers must not count as the user. With echo cancellation the residue is near
                // the room's floor, so a shorter, quieter interruption counts.
                let bargeIn = sensitivity.bargeIn(echoCancelled: echoCancelled)
                guard fullDuplex else {
                    return await listener.waitForSpeech(
                        timeout: 120, minimumDuration: bargeIn.minimumDuration, calibration: bargeIn.calibration, margin: bargeIn.margin
                    ).map(BargeIn.at)
                }
                while !Task.isCancelled {
                    guard let at = await listener.waitForSpeech(
                        timeout: 120, minimumDuration: bargeIn.minimumDuration, calibration: bargeIn.calibration, margin: bargeIn.margin)
                    else { return nil }
                    await player.pause()
                    if let decided = await me.understandOverlap(from: at, language: language) { return decided }
                    if Task.isCancelled { return nil }
                    await player.resume()
                    await me.resumedSpeaking()
                }
                return nil
            }
            let first = await group.next() ?? nil
            // The loser must end inside the group: a stopped player returns from `speak` at once, and a cancelled
            // detector returns within one 50 ms tick. Otherwise the implicit wait would speak the whole reply.
            if first != nil { await output.stop() }
            group.cancelAll()
            return first
        }
    }

    /// What the person said over the paused reply. Nil: resume it (a backchannel, "sigue", a cough, Friday's own echo,
    /// talk that is not for Friday).
    private func understandOverlap(from position: Int, language: Language) async -> BargeIn? {
        let settings = settings()
        let spoken = voiceReply?.spokenText ?? lastSpokenReply
        var start = position
        var waitForWords = 1.5
        var holding = false
        let me = self
        while !Task.isCancelled {
            setPhase(.interrupted(partial: ""))
            let outcome = await listener.listen(
                from: start, waitForSpeech: waitForWords, giveUpAfter: holding ? waitForWords + 15 : 15,
                isComplete: { Assistant.isCompleteShortCommand($0) }
            ) { partial in
                Task { await me.setPhase(.interrupted(partial: partial)) }
            }
            guard case .utterance(let capture) = outcome else {
                // Nothing intelligible: after "espera" the reply is dropped; otherwise it was a noise and goes on.
                return holding ? .abandoned : nil
            }
            let intent = Self.overlapIntent(capture.text, spoken: spoken, wakeWord: settings.wakeWord, variants: settings.wakeWordVariants)
            Self.logger.info("over the reply: \(String(describing: intent), privacy: .public)")
            switch intent {
            case .resume, .backchannel, .echo:
                return nil
            case .notForFriday:
                return holding ? .abandoned : nil
            case .stop:
                // "Olvida lo de los hoteles" while two things run cancels one of them, not everything.
                if settings.fullDuplex, ConversationTasks.isCancelByReference(capture.text), !activeVoiceTasks().isEmpty {
                    return .heard(capture)
                }
                return .stop(capture.text)
            case .hold:
                // Stay paused and listen for what comes next, as long as a follow-up may take.
                holding = true
                start = listener.recorder.position
                waitForWords = settings.conversationTimeoutSeconds
                continue
            case .turn:
                append(TranscriptItem(role: .system, text: language.pick("(interrupted)", "(interrumpido)"), source: "voice"))
                return .heard(capture)
            }
        }
        return nil
    }

    private func resumedSpeaking() {
        setPhase(.speaking(voiceReply?.spokenText ?? lastSpokenReply))
    }

    enum OverlapIntent: Equatable, CustomStringConvertible {
        case backchannel, resume, hold, stop, echo, notForFriday, turn
        var description: String {
            switch self {
            case .backchannel: return "backchannel"
            case .resume: return "resume"
            case .hold: return "hold"
            case .stop: return "stop"
            case .echo: return "echo"
            case .notForFriday: return "not for Friday"
            case .turn: return "new turn"
            }
        }
    }

    /// What words said over Friday's reply mean for it.
    static func overlapIntent(_ text: String, spoken: String, wakeWord: String, variants: [String]) -> OverlapIntent {
        let normalized = UtteranceNormalizer.normalize(text).text
        let key = phraseKey(normalized.isEmpty ? text : normalized)
        guard !key.isEmpty else { return .echo }
        if resumePhrases.contains(key) { return .resume }
        if backchannels.contains(key) { return .backchannel }
        switch stopKind(text) {
        case .stop?: return .stop
        case .hold?: return .hold
        case nil: break
        }
        if isEcho(text, of: spoken) { return .echo }
        if isConversationalFollowUp(key) || isAddressedToFriday(text, wakeWord: wakeWord, variants: variants) { return .turn }
        return .notForFriday
    }

    /// "Sigue", "continúa", "go on": the paused reply goes on.
    static let resumePhrases: Set<String> = [
        "sigue", "continua", "continuar", "adelante", "sigue hablando", "puedes seguir", "sigue por favor", "continua por favor",
        "vale sigue", "si sigue", "perdona sigue", "nada sigue", "go on", "continue", "carry on", "keep going", "go ahead",
        "please continue", "sorry go on", "sorry continue",
    ]
    /// Listening noises: the person is following, not taking the turn.
    static let backchannels: Set<String> = [
        "si", "si si", "vale", "vale vale", "aja", "mhm", "mm", "mmm", "ya", "ya ya", "claro", "ok", "okay", "vale ok",
        "entiendo", "de acuerdo", "ya veo", "bien", "perfecto", "genial", "guay", "aha", "uh huh", "uhum", "yes", "yeah",
        "yep", "right", "sure", "i see", "got it", "cool", "great", "okay okay", "ah vale", "ah ok", "oh", "ah",
    ]

    /// The shapes a correction or an addition takes in a conversation ("no, desde Heathrow", "mejor el sábado", "y que
    /// sean directos", "pero más barato", "actually make it Madrid"): addressed to Friday even without a question mark.
    static func isConversationalFollowUp(_ key: String) -> Bool {
        let words = key.split(separator: " ").map(String.init)
        guard let first = words.first else { return false }
        let openers: Set<String> = [
            "no", "si", "eso", "ese", "esa", "mejor", "pero", "y", "que", "en", "espera", "perdona", "perdon", "oye", "bueno", "vale", "cambia", "cambialo",
            "ahora", "tambien", "ademas", "sin", "con", "solo", "solamente", "desde", "hasta", "para", "el", "la", "los", "las",
            "yes", "ok", "okay", "actually", "instead", "and", "also", "but", "make", "change", "only", "just", "rather", "sorry", "wait",
            "from", "to", "with", "without",
        ]
        if openers.contains(first) { return true }
        let phrases = ["en realidad", "me referia", "quise decir", "i meant", "i mean", "what about", "y si", "que sea", "que sean"]
        return phrases.contains { key.hasPrefix($0) }
    }

    private func speechStarted() {
        if turnFirstAudioAt == nil { turnFirstAudioAt = Date().timeIntervalSince1970 }
        if case .speaking = snapshot.phase { return }
        setPhase(.speaking(voiceReply?.spokenText ?? ""))
    }

    /// A clock instant as wall-clock seconds since 1970.
    static func wall(_ instant: ContinuousClock.Instant) -> Double {
        let ago = instant.duration(to: .now)
        let (seconds, attoseconds) = ago.components
        return Date().timeIntervalSince1970 - (Double(seconds) + Double(attoseconds) / 1e18)
    }

}

/// The reply of one voice command, spoken while it is being written.
///
/// The planner streams the model's text as it arrives (`EngineEvent.responseText`, the whole text so far, restarting
/// on each model round). Complete phrases go to the voice at once; the first is held back until it is long enough
/// that it cannot be a bare "Done." claim the planner may still reject. When the final reply arrives, whatever it adds
/// to what was streamed is spoken; a final reply that differs from the stream (a tool result summarised) is spoken
/// whole after it. A reply that never streamed is simply spoken whole.
final class VoiceReplyStream: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<String>.Continuation
    private var segmenter = SpeechSegmenter.Incremental()
    /// The model's text in the current round, the phrases of it already handed to the voice, and those held back.
    private var roundText = ""
    private var roundEmitted = ""
    private var held: [String] = []
    private var streamOpen = false
    private var emitted = 0
    private var finished = false
    var itemID: UUID?
    /// Streamed text shorter than this is not spoken until the reply is final.
    static let minimumStreamedCharacters = 40
    /// A long answer is spoken up to about this many characters (≈ 15 s); the rest stays on screen. Questions, warnings
    /// and failures are always spoken whole.
    static let spokenCharacterBudget = 320
    private var spokenCharacters = 0
    private var capped = false
    private let language: Language

    init(continuation: AsyncStream<String>.Continuation, language: Language = .en) {
        self.continuation = continuation
        self.language = language
    }

    var hasSpoken: Bool { lock.withLock { emitted > 0 } }
    var spokenText: String { lock.withLock { roundEmitted } }

    /// The model's text so far (this round; a text that does not continue the previous one starts a new round).
    func receive(_ text: String) {
        lock.withLock {
            guard !finished else { return }
            if !text.hasPrefix(roundText) {
                // A new model round (a preamble, then tool results, then the answer): what was held of the old round
                // is dropped; what was already said stays said.
                segmenter = SpeechSegmenter.Incremental()
                roundText = ""
                roundEmitted = ""
                held = []
                streamOpen = false
            }
            let delta = String(text.dropFirst(roundText.count))
            roundText = text
            held += segmenter.append(delta.replacingOccurrences(of: #"[*_`#>]+"#, with: "", options: .regularExpression))
            if !streamOpen {
                guard roundText.count >= Self.minimumStreamedCharacters else { return }
                streamOpen = true
            }
            for phrase in held { yield(phrase); roundEmitted += (roundEmitted.isEmpty ? "" : " ") + phrase }
            held = []
        }
    }

    /// Something to say before the reply (an acknowledgement).
    func say(_ phrase: String) {
        lock.withLock { if !finished { yield(phrase) } }
    }

    /// The final reply (nil: nothing more to say). Ends the stream.
    func finish(with message: String?) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            defer { continuation.finish() }
            guard let message else { return }
            let final = SpokenText.clean(message)
            let rest: String
            if !roundEmitted.isEmpty, Self.key(final).hasPrefix(Self.key(roundEmitted)) {
                // The stream was this reply: say only what it has not said yet.
                rest = Self.remainder(of: final, after: roundEmitted)
            } else {
                rest = final
            }
            let critical = SpokenText.isCritical(final)
            for phrase in SpeechSegmenter.segments(rest) {
                if capped, !critical { break }
                yield(phrase, force: critical)
            }
            if capped, !critical { continuation.yield(language.pick("The rest is on screen.", "Te dejo el resto en pantalla.")) }
        }
    }

    private func yield(_ phrase: String, force: Bool = false) {
        // Openings that add nothing ("Claro,", "Sure!") are not said; nor is anything past the budget of a long answer.
        if emitted == 0, SpokenText.isFiller(phrase) { return }
        if spokenCharacters >= Self.spokenCharacterBudget, !force {
            capped = true
            return
        }
        let text = emitted == 0 ? SpokenText.dropOpening(phrase) : phrase
        continuation.yield(text)
        emitted += 1
        spokenCharacters += text.count
    }

    static func key(_ text: String) -> String {
        KeywordRouter.fold(text).filter { $0.isLetter || $0.isNumber }
    }

    /// The part of `final` after the words of `streamed` (compared on letters and digits only).
    static func remainder(of final: String, after streamed: String) -> String {
        let target = key(streamed)
        guard !target.isEmpty else { return final }
        var matched = 0
        var index = final.startIndex
        let targetCharacters = Array(target)
        while index < final.endIndex, matched < targetCharacters.count {
            let folded = KeywordRouter.fold(String(final[index])).filter { $0.isLetter || $0.isNumber }
            for character in folded where matched < targetCharacters.count && character == targetCharacters[matched] { matched += 1 }
            index = final.index(after: index)
        }
        // Only the leading punctuation the stream already said (", " after "Canberra"); the end stays as it is.
        let rest = final[index...].drop { $0.isWhitespace || ".,;:".contains($0) }
        return String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Assistant {
    /// True when most of the words Friday heard are words it just said (the speakers reaching the microphone).
    static func isEcho(_ heard: String, of spoken: String) -> Bool {
        let heardWords = KeywordRouter.fold(heard).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 1 }
        guard heardWords.count >= 2, !spoken.isEmpty else { return false }
        let spokenWords = Set(KeywordRouter.fold(spoken).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let overlap = heardWords.filter { spokenWords.contains($0) }.count
        return Double(overlap) / Double(heardWords.count) >= 0.6
    }

    /// Verbs that open a request, in both languages ("abre…", "pon…", "dime…", "open…", "tell me…").
    static let requestVerbs: Set<String> = [
        "abre", "abreme", "cierra", "pon", "ponme", "quita", "busca", "buscame", "dime", "dame", "crea", "anade", "agrega", "recuerdame", "recuerda",
        "apunta", "anota", "envia", "enviale", "manda", "mandale", "escribe", "escribele", "llama", "reproduce", "sube", "baja", "borra", "elimina",
        "enciende", "apaga", "activa", "desactiva", "muestra", "muestrame", "ensename", "explica", "explicame", "cuentame", "traduce", "calcula",
        "haz", "hazme", "mira", "comprueba", "revisa", "lee", "leeme", "programa", "cambia", "guarda", "descarga", "repite", "continua", "sigue",
        "open", "close", "quit", "play", "pause", "search", "find", "look", "tell", "give", "create", "add", "remind", "remember", "note", "send",
        "email", "text", "message", "call", "turn", "switch", "show", "explain", "translate", "calculate", "make", "set", "check", "read",
        "schedule", "change", "save", "download", "repeat", "continue", "write", "delete", "remove", "skip", "start",
    ]
    static let leadingFillers: Set<String> = ["y", "and", "vale", "ok", "okay", "ahora", "now", "tambien", "also", "oye", "hey", "porfa", "please", "luego", "then", "bueno", "so", "entonces"]

    /// Whether a follow-up heard without the wake word is meant for Friday: it names Friday, is a stop, a question, a
    /// request (starts with a request verb) or clearly belongs to one of Friday's areas. "Sí, tengo los dos un 8,75" or
    /// "Marc y Albert" from a conversation in the room are not.
    static func isAddressedToFriday(_ text: String, wakeWord: String, variants: [String]) -> Bool {
        if WakeWordMatcher.matches(text, wakeWord: wakeWord, variants: variants) { return true }
        if stopKind(text) != nil { return true }
        if text.contains("?") { return true }
        if KeywordRouter.route(text) != nil { return true }
        let words = phraseKey(text).split(separator: " ").map(String.init)
        // A question without its marks (the recogniser often drops them). A bare "que"/"como" starts statements as
        // often as questions ("que estaba en el gimnasio"), so only with a word that makes it a question.
        let questionWords: Set<String> = ["what", "whats", "who", "when", "where", "why", "how", "which", "cuando", "donde", "cual", "cuanto", "cuanta", "cuantos", "cuantas", "quien", "porque"]
        let afterQue: Set<String> = ["hora", "tiempo", "dia", "tal", "tengo", "hay", "es", "son", "significa", "pasa", "hace", "opinas", "piensas", "me", "te", "puedo", "puedes"]
        let start = Array(words.drop { leadingFillers.contains($0) })
        if let first = start.first {
            if questionWords.contains(first) { return true }
            if ["que", "como"].contains(first), start.count > 1, afterQue.contains(start[1]) { return true }
            if first == "por", start.count > 1, start[1] == "que" { return true }
        }
        for word in words.prefix(3) {
            if requestVerbs.contains(word) { return true }
            if !leadingFillers.contains(word) { break }
        }
        return false
    }

    /// A spoken yes/no for a browser approval, or nil when the utterance is neither.
    static func spokenApproval(_ text: String) -> Bool? {
        if let decision = ReplyClassifier.classify(text, optionCount: 0) {
            switch decision {
            case .confirm: return true
            case .cancel: return false
            case .choose, .answer: break
            }
        }
        let key = phraseKey(text)
        let yes = ["yes", "yeah", "yep", "sure", "ok", "okay", "go ahead", "approve", "approved", "confirm", "do it", "si", "vale", "claro", "adelante", "confirmo", "hazlo", "dale", "aprobado"]
        let no = ["no", "nope", "deny", "denied", "cancel", "stop", "dont", "don't", "no lo hagas", "cancela", "para", "rechaza", "rechazado"]
        if yes.contains(where: { key == $0 || key.hasPrefix($0 + " ") }) { return true }
        if no.contains(where: { key == $0 || key.hasPrefix($0 + " ") }) { return false }
        return nil
    }

    /// A spoken "done"/"cancel" while the browser waits for the user, or nil to keep waiting.
    static func spokenManualAnswer(_ text: String) -> Bool? {
        let key = phraseKey(text)
        let done = ["done", "i'm done", "im done", "ready", "finished", "go on", "continue", "carry on", "ok done", "okay done", "listo", "ya esta", "termine", "hecho", "sigue", "continua", "ya esta hecho", "vale listo"]
        let cancel = ["cancel", "stop", "give up", "forget it", "never mind", "cancela", "para", "dejalo", "olvidalo", "dejalo estar"]
        if key == "ya" { return true }  // only on its own: "ya no quiero" is not "done"
        if done.contains(where: { key == $0 || key.hasPrefix($0 + " ") || key.hasSuffix(" " + $0) }) { return true }
        if cancel.contains(where: { key == $0 || key.hasPrefix($0 + " ") }) { return false }
        return nil
    }
}

// MARK: - Browser approvals through the assistant

extension Assistant: BrowserInteractionHandling {
    nonisolated public func progress(_ progress: BrowserProgress) {
        Task { await self.browserProgress(progress) }
    }

    private func browserProgress(_ progress: BrowserProgress) {
        switch progress.kind {
        case .step, .status, .pageChanged:
            publish { $0.browserStatusLine = progress.title + (progress.url.map { " — \($0)" } ?? "") }
            if case .acting = snapshot.phase { setPhase(.acting(progress.title)) }
        case .waitingForUser:
            publish { $0.browserStatusLine = progress.title }
        case .finished:
            publish { $0.browserStatusLine = nil }
        case .answerDelta: break
        }
    }

    public func approve(_ approval: BrowserApproval) async -> Bool {
        let prompt = PendingPrompt(kind: .browserApproval, question: approval.question + (approval.detail.map { "\n" + $0 } ?? ""), options: ["Approve", "Deny"], token: approval.confirmationID)
        approvalPrompt = prompt
        approvalAnswer = nil
        publish { $0.pending = prompt }
        setPhase(.waiting(approval.question))
        return await withTaskCancellationHandler {
            if settings().speakResponses {
                let language = approval.language
                await output.speak(approval.question + " " + language.pick("Should I continue?", "¿Continúo?"), language: language)
                // The UI buttons work at any time: an answer given while Friday was asking wins, and Stop withdraws.
                if let decided = approvalOutcome(for: prompt) { return decided }
                // Listen for a spoken yes/no for a few seconds.
                let spoken = await listener.listen(from: listener.recorder.position, waitForSpeech: 8)
                if let decided = approvalOutcome(for: prompt) { return decided }
                if case .utterance(let capture) = spoken, let decision = Self.spokenApproval(capture.text) {
                    append(TranscriptItem(role: .user, text: capture.text, source: "voice"))
                    return answerApproval(decision)
                }
            }
            return await withCheckedContinuation { continuation in
                if let decided = approvalOutcome(for: prompt) { continuation.resume(returning: decided); return }
                approvalContinuation = continuation
            }
        } onCancel: {
            Task { await self.withdrawApproval(prompt.id) }
        }
    }

    /// An answer that arrived through the UI, or `false` when the prompt was withdrawn (Stop, cancellation); nil
    /// while the question is still open.
    private func approvalOutcome(for prompt: PendingPrompt) -> Bool? {
        if let answer = approvalAnswer { approvalAnswer = nil; return answer }
        if approvalPrompt?.id != prompt.id { return false }
        return nil
    }

    private func answerApproval(_ approved: Bool) -> Bool {
        approvalPrompt = nil
        publish { $0.pending = nil }
        if case .waiting = snapshot.phase { setPhase(.thinking) }
        return approved
    }

    private func withdrawApproval(_ id: UUID) async {
        guard approvalPrompt?.id == id else { return }
        approvalPrompt = nil
        publish { $0.pending = nil }
        if case .waiting = snapshot.phase { setPhase(.idle) }
        if let continuation = approvalContinuation { approvalContinuation = nil; continuation.resume(returning: false) }
        await output.stop()
        await listener.cancel()
    }

    /// UI buttons for a browser approval. Works while Friday is still asking aloud: the answer is kept, the
    /// question is cut short and `approve` returns it.
    public func answerBrowserApproval(_ approved: Bool) async {
        guard approvalPrompt != nil else { return }
        _ = answerApproval(approved)
        if let continuation = approvalContinuation {
            approvalContinuation = nil
            continuation.resume(returning: approved)
        } else {
            approvalAnswer = approved
            await output.stop()
            await listener.cancel()
        }
    }

    public func waitForUser(taskID: String, kind: String, message: String, url: String?) async -> Bool {
        let prompt = PendingPrompt(kind: .browserManual, question: message, options: ["Done", "Cancel"], token: taskID)
        manualPrompt = prompt
        manualAnswer = nil
        publish { $0.pending = prompt }
        setPhase(.waiting(message))
        return await withTaskCancellationHandler {
            var voice: Task<Void, Never>?
            if settings().speakResponses {
                let language = LanguageDetector.detect(message, fallback: .en)
                await output.speak(language.pick("I need you to finish that in the browser. Say “done” when you're ready.", "Necesito que lo completes tú en el navegador. Dime «listo» cuando termines."), language: language)
                if manualOutcome(for: prompt) == nil {
                    // Keep listening for the spoken "done" until the prompt is answered (by voice, button or Stop).
                    voice = Task { await self.listenForManualAnswer(prompt) }
                }
            }
            let result = await withCheckedContinuation { continuation in
                if let decided = manualOutcome(for: prompt) { continuation.resume(returning: decided); return }
                manualContinuation = continuation
            }
            voice?.cancel()
            return result
        } onCancel: {
            Task { await self.withdrawManual(prompt.id) }
        }
    }

    private func listenForManualAnswer(_ prompt: PendingPrompt) async {
        while !Task.isCancelled, manualPrompt?.id == prompt.id {
            let outcome = await listener.listen(from: listener.recorder.position, waitForSpeech: 20)
            guard manualPrompt?.id == prompt.id else { return }
            switch outcome {
            case .utterance(let capture):
                guard let answer = Self.spokenManualAnswer(capture.text) else { continue }
                append(TranscriptItem(role: .user, text: capture.text, source: "voice"))
                await answerManual(answer)
                return
            case .silence, .unintelligible:
                continue
            case .cancelled, .failed:
                return
            }
        }
    }

    private func manualOutcome(for prompt: PendingPrompt) -> Bool? {
        if let answer = manualAnswer { manualAnswer = nil; return answer }
        if manualPrompt?.id != prompt.id { return false }
        return nil
    }

    private func withdrawManual(_ id: UUID) async {
        guard manualPrompt?.id == id else { return }
        manualPrompt = nil
        publish { $0.pending = nil }
        if case .waiting = snapshot.phase { setPhase(.idle) }
        if let continuation = manualContinuation { manualContinuation = nil; continuation.resume(returning: false) }
        await output.stop()
        await listener.cancel()
    }

    /// UI buttons while the browser waits for the user; also reached by the spoken "done"/"listo".
    public func answerManual(_ done: Bool) async {
        guard manualPrompt != nil else { return }
        manualPrompt = nil
        publish { $0.pending = nil }
        if case .waiting = snapshot.phase { setPhase(.thinking) }
        if let continuation = manualContinuation {
            manualContinuation = nil
            continuation.resume(returning: done)
        } else {
            manualAnswer = done
            await output.stop()
            await listener.cancel()
        }
    }
}

// MARK: - Wake-word bridge

/// The `AssistantActivationHandler` the wake-word runtime calls. Keeps the runtime's contract: the detector stays
/// gated until this returns; cancellation ends the session.
public struct AssistantActivationBridge: AssistantActivationHandler {
    private let assistant: Assistant
    public init(assistant: Assistant) { self.assistant = assistant }
    public func onWakeWordDetected(_ event: WakeWordEvent, session: ActivationSession) async {
        await assistant.handleActivation(event, session: session)
    }
}
