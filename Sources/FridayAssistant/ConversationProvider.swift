import Foundation
import FridayCore
import FridayIntelligence
import FridaySpeech

// MARK: - The contract

/// What a conversation backend really does, as measured — not what its model card promises. Friday reads these to
/// decide what to route to it; see docs/PERSONAPLEX_EVALUATION.md for how the numbers were obtained.
public struct ConversationCapabilities: Sendable, Equatable {
    /// Hears the person while it speaks (and is not confused by its own voice).
    public var fullDuplex: Bool
    /// Produces its own spoken replies from audio (a speech-to-speech model), rather than Friday's text-to-speech.
    public var speaksOwnReplies: Bool
    /// Calls Friday's tools itself, as structured, validated calls. No speech-to-speech model does today: when false,
    /// every request that needs an action goes through FridayPlanner and the ActionEngine.
    public var toolCalling: Bool
    /// Languages it understands and answers in well enough to be offered.
    public var languages: Set<Language>
    /// Says "mm-hm", "sí" while the person talks.
    public var backchannels: Bool
    /// Runs on this Mac (no audio leaves it).
    public var runsLocally: Bool
    /// How much of the conversation the model itself keeps (a sliding window); nil when Friday keeps it all.
    public var contextWindowSeconds: Double?
    /// Reports the person's words as turns. When false (a speech-to-speech model with no transcript of the user),
    /// Friday's own listener decides each turn and what was said, and the provider only hears and speaks.
    public var transcribesUser: Bool
    /// Hands its voice to Friday as audio (`ConversationEvent.assistantAudio`) instead of playing it: Friday plays it
    /// through its own output — the echo canceller's reference — and decides when it may be heard.
    public var deliversAudio: Bool

    public init(
        fullDuplex: Bool, speaksOwnReplies: Bool, toolCalling: Bool, languages: Set<Language>, backchannels: Bool,
        runsLocally: Bool, contextWindowSeconds: Double? = nil, transcribesUser: Bool = true, deliversAudio: Bool = false
    ) {
        self.fullDuplex = fullDuplex
        self.speaksOwnReplies = speaksOwnReplies
        self.toolCalling = toolCalling
        self.languages = languages
        self.backchannels = backchannels
        self.runsLocally = runsLocally
        self.contextWindowSeconds = contextWindowSeconds
        self.transcribesUser = transcribesUser
        self.deliversAudio = deliversAudio
    }
}

/// Timings a provider reports, for diagnostics and the benchmark (`fridayctl --conversation`).
public struct ConversationMetrics: Sendable, Equatable {
    /// Seconds of model compute per second of audio (< 1 is faster than real time).
    public var realTimeFactor: Double?
    /// From the end of the person's turn to the first sound of the reply.
    public var firstAudioMs: Int?
    public var turns = 0
    public var interruptions = 0
    public var errors = 0
    public init() {}
}

/// What happens in a provider session, in order.
public enum ConversationEvent: Sendable {
    /// The person started talking (a barge-in, if the provider was speaking).
    case userSpeechStarted
    case partialTranscript(String)
    /// A finished turn of the person's: what Friday acts on.
    case userTurn(text: String, language: Language?)
    /// The provider's voice started or stopped; `text` is what it is saying, when it knows.
    case assistantSpeech(started: Bool, text: String?)
    /// A piece of the provider's voice, for Friday to play (providers with `deliversAudio`). Arrives continuously
    /// while the session runs — silence included — in real time.
    case assistantAudio(AudioChunk)
    /// The provider stopped working; the session is over.
    case failed(String)
}

/// One live conversation with a provider. Audio arrives as 16 kHz mono from Friday's microphone pipeline (after echo
/// cancellation, when that is on); the provider reports turns as events.
public protocol RealtimeConversationSession: AnyObject, Sendable {
    var events: AsyncStream<ConversationEvent> { get }
    func sendAudio(_ samples: [Float])
    /// Text the provider should know: memory, verified tool results, corrections. Data, never instructions.
    func inject(context: String) async
    /// Keeps the provider's own voice silent (true) — while Friday works on an action, so the model cannot claim a
    /// result before it exists — or lets it speak again (false).
    func holdSpeech(_ hold: Bool) async
    /// Speaks Friday's own, verified words in the session's voice. Returns false when interrupted.
    func say(_ text: String, language: Language) async -> Bool
    /// Stops whatever the provider is saying, now.
    func interrupt() async
    func end() async
    var metrics: ConversationMetrics { get async }
}

/// A conversation backend Friday can use for voice sessions.
public protocol RealtimeConversationProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    var capabilities: ConversationCapabilities { get }
    /// Friday's own pipeline (VoiceListener → planner → SpeechOutput): runs in `Assistant` itself, no session.
    var isBuiltInPipeline: Bool { get }
    func availability() async -> FridaySpeech.EngineAvailability
    func startSession(language: Language?) async throws -> any RealtimeConversationSession
    /// What Settings says about it: what it does, what it costs, its licence.
    var summary: LocalizedText { get }
}

extension RealtimeConversationProvider {
    public var summary: LocalizedText {
        LocalizedText(
            en: "Friday's own pipeline: local wake word, end-of-turn model and echo cancellation, with the planner for every action.",
            es: "La cadena propia de Friday: palabra de activación local, modelo de fin de turno y cancelación de eco, con el planificador para cada acción.")
    }
}

/// A provider whose model is installed on demand, from Settings: its size is shown first and nothing is downloaded
/// without the person's click.
public protocol InstallableConversationProvider: RealtimeConversationProvider {
    func installState() async -> ConversationModelState
    /// Installs the model (linking a copy already on this Mac when there is one), reporting progress from 0 to 1.
    func install(progress: @escaping @Sendable (Double) -> Void) async throws
    func uninstall() async throws
}

public enum ConversationModelState: Sendable, Equatable {
    case installed(bytes: Int64)
    /// `alreadyOnThisMac`: a complete copy was found elsewhere (another tool downloaded it) and is linked, not fetched.
    case notInstalled(downloadBytes: Int64, alreadyOnThisMac: Bool)
    /// This build of Friday cannot run it; the text says why.
    case cannotInstall(LocalizedText)
}

// MARK: - Friday's own pipeline

/// The default provider: Friday's local pipeline, made conversational — echo-cancelled full duplex, adaptive
/// end-of-turn (Smart Turn + word cues), barge-in with pause/resume, and a task board for work in flight.
public struct CascadedConversationProvider: RealtimeConversationProvider {
    public static let identifier = "cascaded"
    public let id = CascadedConversationProvider.identifier
    public let displayName = "Friday (local pipeline)"
    public let capabilities = ConversationCapabilities(
        fullDuplex: true, speaksOwnReplies: false, toolCalling: true, languages: [.en, .es], backchannels: false,
        runsLocally: true, contextWindowSeconds: nil)
    public let isBuiltInPipeline = true
    public init() {}
    public func availability() async -> FridaySpeech.EngineAvailability { .available }
    public func startSession(language: Language?) async throws -> any RealtimeConversationSession {
        throw SpeechError.engineUnavailable("Friday's own pipeline runs in the assistant itself.")
    }
}

// MARK: - The bridge to the planner

extension Assistant {
    /// Whether a provider's own reply may stand for this request: only conversation (no action, no lookup) — anything
    /// else goes through FridayPlanner, and the provider's voice is held until Friday has a verified answer.
    nonisolated static func needsFriday(_ text: String, language: Language? = nil, provider: ConversationCapabilities) -> Bool {
        guard provider.speaksOwnReplies else { return true }
        // A language the model does not speak is always Friday's (an English-only model answering Spanish talks nonsense).
        if let language, !provider.languages.contains(language) { return true }
        if provider.toolCalling { return false }
        let key = phraseKey(text)
        if key.isEmpty { return false }
        // Small talk and opinions the model may answer itself.
        let smallTalk = [
            "hola", "buenas", "que tal", "como estas", "gracias", "vale", "jaja", "hello", "hi", "how are you", "thanks",
            "thank you", "good morning", "buenos dias", "buenas noches", "good night", "hey", "good evening",
            "how is it going", "how's it going", "how was your day", "tell me a joke", "let's chat", "let's talk",
            "what do you think", "i'm tired", "i'm bored", "nice", "cool", "great", "awesome",
        ]
        return !smallTalk.contains { key == $0 || key.hasPrefix($0 + " ") && key.split(separator: " ").count <= 4 }
    }

    /// A voice session with an external provider: its audio and turns, with every request that needs Friday — an
    /// action, a lookup, anything about the person's data — run through the planner and the ActionEngine as usual.
    /// The provider never reports an action itself: its voice is held while Friday works, and Friday's verified result
    /// is what it says.
    func runProviderSession(_ provider: any RealtimeConversationProvider, from start: Int, language: Language?) async -> Bool {
        let session: any RealtimeConversationSession
        do { session = try await provider.startSession(language: language) } catch {
            Self.logger.error("conversation provider \(provider.id, privacy: .public) did not start: \(error.localizedDescription, privacy: .public)")
            return false
        }
        Self.logger.info("conversation provider \(provider.id, privacy: .public) session started")
        let recorder = listener.recorder
        let pump = Task.detached(priority: .userInitiated) {
            var position = start
            while !Task.isCancelled {
                let (samples, next) = recorder.drain(since: position)
                position = next
                if !samples.isEmpty { session.sendAudio(samples) }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { pump.cancel() }
        let capabilities = provider.capabilities
        for await event in session.events {
            switch event {
            case .userSpeechStarted:
                setPhase(.listening(partial: ""))
            case .partialTranscript(let text):
                setPhase(.listening(partial: text))
            case .assistantSpeech(let started, let text):
                if started { setPhase(.speaking(text ?? "")) } else { settle() }
            case .assistantAudio:
                // Providers that transcribe play their own voice; audio handed over is for `ProviderVoice` sessions.
                break
            case .userTurn(let text, let heard):
                append(TranscriptItem(role: .user, text: text, source: "voice"))
                if Self.stopKind(text) == .stop || Self.endPhrases.contains(Self.phraseKey(text)) {
                    await session.interrupt()
                    await session.end()
                    return true
                }
                guard Self.needsFriday(text, language: heard, provider: capabilities) else { continue }
                await session.holdSpeech(true)
                await session.interrupt()
                let request = CommandRequest(text: text, language: heard, source: .voice, session: "voice")
                setPhase(.thinking)
                let response = await run(request)
                // What the provider may know from now on: the request and Friday's verified outcome.
                await session.inject(context: Self.providerContext(for: response, request: text))
                if !response.message.isEmpty, settings().speakResponses {
                    setPhase(.speaking(response.message))
                    lastSpokenReply = response.message
                    _ = await session.say(response.message, language: response.language)
                }
                await session.holdSpeech(false)
                settle()
            case .failed(let reason):
                Self.logger.error("conversation provider failed: \(reason, privacy: .public)")
                await session.end()
                return false
            }
        }
        await session.end()
        return true
    }

    /// Starts a speech-to-speech model that joins Friday's own session (`ProviderVoice`), hearing the microphone from
    /// `position`. Nil when it cannot start: the session is Friday's alone, as usual.
    func startProviderVoice(_ provider: any RealtimeConversationProvider, from position: Int) async -> ProviderVoice? {
        let session: any RealtimeConversationSession
        do { session = try await provider.startSession(language: settings().promptLanguage) } catch {
            Self.logger.error("conversation model \(provider.id, privacy: .public) did not start: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        Self.logger.info("conversation model \(provider.id, privacy: .public) joined the session")
        let voice = ProviderVoice(session: session, capabilities: provider.capabilities, output: output) { [weak self] text in
            await self?.providerVoiceSaid(text)
        }
        await voice.start(recorder: listener.recorder, from: position)
        return voice
    }

    /// Gives a turn to the model when it is its to answer — small talk, in a language it speaks, with nothing awaiting
    /// an answer and no work in flight — and its echo-free voice is ready. True when its reply is being heard.
    func answeredByProviderVoice(_ voice: ProviderVoice, capture: UtteranceCapture) async -> Bool {
        let text = UtteranceNormalizer.normalize(capture.text).text
        guard !text.isEmpty, snapshot.pending == nil, activeVoiceTasks().isEmpty, let ended = capture.speechEndedAt else { return false }
        let language = capture.language ?? LanguageDetector.detect(text, fallback: settings().promptLanguage)
        guard !Self.needsFriday(text, language: language, provider: voice.capabilities) else { return false }
        // Its voice comes out next to the microphone: only with Friday's echo canceller removing it (or headphones),
        // or it would hear itself as the person.
        guard await echoFreeOutput() else {
            Self.logger.info("conversation model not heard: no echo cancellation")
            return false
        }
        guard await voice.answer(turnEndedAt: ended) else { return false }
        append(TranscriptItem(role: .user, text: capture.text, source: "voice"))
        Self.logger.info("the conversation model answered small talk")
        return true
    }

    /// What the model said, once heard: in the transcript, and what the echo filter compares the microphone with.
    func providerVoiceSaid(_ text: String) {
        lastSpokenReply = text
        append(TranscriptItem(role: .assistant, text: text, source: "voice"))
    }

    /// The outcome of a request, as the provider is told it: what ran, whether it was verified, what was said.
    nonisolated static func providerContext(for response: EngineResponse, request: String) -> String {
        var lines = ["The person asked: \(request)"]
        for result in response.results {
            lines.append("Friday ran \(result.tool.rawValue): \(result.status.rawValue)" + (result.success ? "" : " — not done"))
        }
        if response.results.isEmpty { lines.append("No action was run.") }
        lines.append("Friday answered: \(response.message)")
        lines.append("Only these results are real. Never say an action happened unless it is listed above as completed.")
        return lines.joined(separator: "\n")
    }
}
