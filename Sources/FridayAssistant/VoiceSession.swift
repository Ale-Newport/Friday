import Foundation
import FridayCore
import FridayIntelligence
import FridaySpeech
import WakeWordKit
import os

/// Captures one utterance from the shared microphone ring buffer: feeds the recogniser and the voice-activity
/// detector until the person stops talking (or nothing is said), and returns the final transcript.
public struct UtteranceCapture: Sendable {
    public var text: String
    public var language: Language?
    public var confidence: Double?
    public var heardSpeech: Bool
    public var speechEndedAt: ContinuousClock.Instant?
    public var transcriptReadyAt: ContinuousClock.Instant
    /// Seconds of silence the listener waited after the last speech before ending the utterance.
    public var quietBeforeEndpoint: Double = 0
    /// Ended early because the words already made a complete short command.
    public var quickEndpoint = false
    /// What decided the end of the turn: the end-of-turn model's verdict on the last pause (0…1, nil when it did not
    /// run) and what the words said.
    public var turnEndProbability: Float?
    public var turnWords: TurnCompleteness?
}

/// The silence at the end of what has been heard: 20 ms frames, "quiet" meaning 18 dB below the loudest recent speech
/// (and below −40 dBFS), so the room's own noise does not count as speech.
struct TrailingSilence {
    private var carry: [Float] = []
    private var loudest: Float = -120
    private(set) var quietFrames = 0
    private(set) var speechSeen = false
    static let frame = MicrophoneRecorder.sampleRate / 50

    var quietSeconds: Double { Double(quietFrames) * 0.02 }

    mutating func accept(_ samples: [Float]) {
        carry.append(contentsOf: samples)
        var offset = 0
        while carry.count - offset >= Self.frame {
            var sum: Float = 0
            for index in offset..<(offset + Self.frame) { sum += carry[index] * carry[index] }
            offset += Self.frame
            let level = 10 * log10(max(1e-12, sum / Float(Self.frame)))
            loudest = max(level, loudest - 0.05)   // slowly forgets a shout
            if level > max(-55, loudest - 18) {
                quietFrames = 0
                if level > -50 { speechSeen = true }
            } else {
                quietFrames += 1
            }
        }
        carry.removeFirst(offset)
    }
}

public enum ListenOutcome: Sendable {
    case utterance(UtteranceCapture)
    /// Nothing was said before the wait ran out.
    case silence
    /// Speech was heard but the recogniser made no words of it (a cough, a fragment, noise shaped like speech).
    case unintelligible
    case cancelled
    /// The recogniser itself is not usable (no engine, the session could not be created).
    case failed(LocalizedText)
}

/// What the wake-word verification stage concluded about the audio around the detection.
public struct WakeWordVerification: Sendable, Hashable {
    public enum Outcome: Sendable, Hashable {
        case accepted(transcript: String)
        case rejected(transcript: String)
        /// The check could not run (no recogniser, no audio); the activation proceeds as if unverified.
        case skipped(String)
    }
    public var outcome: Outcome
    public var durationMs: Int
    public var isRejected: Bool { if case .rejected = outcome { return true } else { return false } }
}

public actor VoiceListener {
    static let logger = Logger(subsystem: "com.alejandro.friday", category: "listener")

    /// How many words a recognition session is given at most (custom vocabulary, wake word, app/contact names).
    public static let maximumVocabulary = 300
    /// The provider's words are fetched again in the background when older than this.
    static let vocabularyRefreshInterval: Duration = .seconds(60)
    /// Seconds of audio before the detector's end-of-keyword time that are transcribed to verify a wake word.
    public static let wakeWordVerificationWindow = 1.2

    public let recorder: MicrophoneRecorder
    private let recognizers: [String: any SpeechRecognizer]
    private let makeDetector: @Sendable () -> any VoiceActivityDetector
    /// A second detector with short endpointing, for the stop-command watcher (it runs next to `listen`).
    private let makeWatchDetector: @Sendable () -> any VoiceActivityDetector
    private var watchDetector: (any VoiceActivityDetector)?
    private let settings: @Sendable () -> VoiceSettings
    /// Reads the sound of the last words at each pause (Smart Turn); nil: silence and words decide alone.
    private let turnDetector: (any TurnEndDetector)?
    private var current: Task<ListenOutcome, Never>?
    private var generation = 0
    /// One detector, reset per utterance: building a Silero detector loads an ONNX model.
    private var cachedDetector: (detector: any VoiceActivityDetector, silence: Double)?
    private var vocabularyProvider: (@Sendable () async -> [String])?
    /// Bumped whenever the provider changes, so a fetch that was in flight cannot write back the old provider's words.
    private var vocabularyGeneration = 0
    private var providedVocabulary: [String] = []
    private var vocabularyFetchedAt: ContinuousClock.Instant?
    private var vocabularyRefresh: Task<Void, Never>?
    /// A second recogniser (faster-whisper in the sidecar) asked only when the first one is unsure. Audio is 16 kHz
    /// mono; the language is "auto", "en" or "es". Nil: none.
    public typealias SecondOpinion = @Sendable (_ samples: [Float], _ language: String) async -> (text: String, language: Language?)?
    private var secondOpinion: SecondOpinion?
    /// Below this confidence the first recogniser's transcript is checked (measured: right answers 0.92–1.00,
    /// garbled ones 0.31–0.58).
    public static let secondOpinionThreshold = 0.8
    /// How long a second opinion may take before the first transcript is used anyway.
    public static let secondOpinionBudget: Duration = .milliseconds(2_500)

    public init(
        recorder: MicrophoneRecorder, recognizers: [any SpeechRecognizer], detector: @escaping @Sendable () -> any VoiceActivityDetector,
        watchDetector: (@Sendable () -> any VoiceActivityDetector)? = nil, turnDetector: (any TurnEndDetector)? = nil,
        settings: @escaping @Sendable () -> VoiceSettings
    ) {
        self.recorder = recorder
        self.turnDetector = turnDetector
        self.recognizers = Dictionary(uniqueKeysWithValues: recognizers.map { ($0.id, $0) })
        self.makeDetector = detector
        self.makeWatchDetector = watchDetector ?? { EnergyVoiceActivityDetector(minimumSilence: 0.35, minimumSpeech: 0.15, maximumSpeech: 4) }
        self.settings = settings
    }

    public func availableRecognizers() async -> [(id: String, name: String, availability: FridaySpeech.EngineAvailability)] {
        var result: [(String, String, FridaySpeech.EngineAvailability)] = []
        for recognizer in recognizers.values.sorted(by: { $0.id < $1.id }) { result.append((recognizer.id, recognizer.displayName, await recognizer.availability())) }
        return result
    }

    func activeRecognizer() async -> (any SpeechRecognizer)? {
        let preferred = settings().recognizerID
        if let recognizer = recognizers[preferred], await recognizer.availability().isAvailable { return recognizer }
        if let apple = recognizers["apple"], await apple.availability().isAvailable { return apple }
        return nil
    }

    public func warmUp() async {
        for recognizer in recognizers.values { await recognizer.warmUp() }
        if let turnDetector, turnDetector.availability().isAvailable {
            await Task.detached(priority: .utility) { turnDetector.warmUp() }.value
        }
    }

    /// Whether the end-of-turn model is installed and loaded, for diagnostics.
    public func turnDetectorAvailability() -> FridaySpeech.EngineAvailability? { turnDetector?.availability() }

    public func setSecondOpinion(_ provider: SecondOpinion?) { secondOpinion = provider }

    // MARK: Vocabulary

    /// Words the recogniser should expect besides the settings' custom vocabulary and the wake word: installed app
    /// names, playlists, contacts… The provider is called in the background (now, and again when its words are
    /// older than a minute at the next listen), never on the path between the wake word and the first transcript.
    public func setVocabularyProvider(_ provider: (@Sendable () async -> [String])?) {
        vocabularyProvider = provider
        vocabularyGeneration += 1
        providedVocabulary = []
        vocabularyFetchedAt = nil
        vocabularyRefresh?.cancel()
        vocabularyRefresh = nil
        if provider != nil { scheduleVocabularyRefresh() }
    }

    /// Fetches the provider's words now and waits for them (the app calls it after installing an app or editing
    /// contacts; tests use it to make the next listen deterministic).
    public func refreshVocabulary() async {
        guard let provider = vocabularyProvider else { return }
        let generation = vocabularyGeneration
        let words = await provider()
        // The provider may have been replaced or removed while it was answering (this actor is re-entrant).
        guard generation == vocabularyGeneration else { return }
        providedVocabulary = Self.mergeVocabulary([words])
        vocabularyFetchedAt = ContinuousClock.now
    }

    private func scheduleVocabularyRefresh() {
        guard vocabularyRefresh == nil else { return }
        vocabularyRefresh = Task { [weak self] in
            await self?.refreshVocabulary()
            await self?.finishVocabularyRefresh()
        }
    }

    private func finishVocabularyRefresh() { vocabularyRefresh = nil }

    /// The words for the next recognition session, oldest source first so the cap trims the provider's tail.
    func vocabulary(for settings: VoiceSettings) -> [String] {
        if vocabularyProvider != nil, vocabularyFetchedAt.map({ $0.duration(to: .now) > Self.vocabularyRefreshInterval }) ?? true {
            scheduleVocabularyRefresh()
        }
        return Self.mergeVocabulary([[settings.wakeWord], settings.customVocabulary, providedVocabulary])
    }

    /// Trims, drops empties and very long entries, removes duplicates (case and accent insensitively, keeping the
    /// first spelling) and caps the list.
    static func mergeVocabulary(_ lists: [[String]], limit: Int = maximumVocabulary) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for list in lists {
            for raw in list {
                let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !word.isEmpty, word.count <= 60 else { continue }
                let key = KeywordRouter.fold(word)
                guard seen.insert(key).inserted else { continue }
                result.append(word)
                if result.count >= limit { return result }
            }
        }
        return result
    }

    // MARK: Listening

    private func detector(for settings: VoiceSettings) -> any VoiceActivityDetector {
        if let cached = cachedDetector, cached.silence == settings.endpointSilenceSeconds {
            cached.detector.reset()
            return cached.detector
        }
        let fresh = makeDetector()
        cachedDetector = (fresh, settings.endpointSilenceSeconds)
        return fresh
    }

    func languageHint(for settings: VoiceSettings) -> SpeechLanguageHint {
        switch settings.spokenLanguage {
        case .automatic: return .bilingual(primary: settings.promptLanguage)
        case .english: return .fixed(.en)
        case .spanish: return .fixed(.es)
        }
    }

    /// Listens from `startPosition` (a recorder sample position, e.g. the end of the wake word) until the end of the
    /// utterance. `onPartial` receives live text for the HUD. `waitForSpeech` is how long to wait for the first words.
    /// Cancelling the calling task, `cancel()`, or a newer `listen` ends it with `.cancelled`.
    public func listen(
        from startPosition: Int, waitForSpeech: Double? = nil, giveUpAfter: Double? = nil,
        isComplete: (@Sendable (String) -> Bool)? = nil, onPartial: (@Sendable (String) -> Void)? = nil
    ) async -> ListenOutcome {
        generation += 1
        let myGeneration = generation
        // The detector is shared: wait for the previous capture to let go of it (a cancelled capture exits within
        // one 40 ms tick) before resetting it for this one.
        if let previous = current {
            previous.cancel()
            _ = await previous.value
            if current == previous { current = nil }
        }
        guard myGeneration == generation else { return .cancelled }
        let settings = settings()
        let recorder = recorder
        guard let recognizer = await activeRecognizer() else {
            return .failed(LocalizedText(en: "No speech recogniser is available.", es: "No hay ningún reconocedor de voz disponible."))
        }
        guard myGeneration == generation else { return .cancelled }
        let session: any SpeechRecognitionSession
        do {
            session = try await recognizer.makeSession(language: languageHint(for: settings), vocabulary: vocabulary(for: settings))
        } catch {
            Self.logger.error("recognition session failed: \(error.localizedDescription, privacy: .public)")
            return .failed(LocalizedText(en: "Speech recognition could not start: \(error.localizedDescription)", es: "No se pudo iniciar el reconocimiento de voz: \(error.localizedDescription)"))
        }
        guard myGeneration == generation else { session.cancel(); return .cancelled }
        let detector = detector(for: settings)
        let turnDetector = (settings.adaptiveEndpointing && turnDetector?.availability().isAvailable == true) ? turnDetector : nil
        let policy = TurnPolicy(fallback: settings.endpointSilenceSeconds)
        let task = Task<ListenOutcome, Never> {
            let clock = ContinuousClock()
            let started = clock.now
            var position = startPosition
            var heardSpeech = false
            var speechEndedAt: ContinuousClock.Instant?
            let partial = OSAllocatedUnfairLock(initialState: "")
            let noSpeechLimit = waitForSpeech ?? settings.noSpeechTimeoutSeconds
            let reader = Task {
                for await update in session.updates {
                    let changed = partial.withLock { last -> Bool in
                        guard !update.text.isEmpty, update.text != last else { return false }
                        last = update.text
                        return true
                    }
                    if changed { onPartial?(update.text) }
                }
            }
            // Adaptive endpointing: the trailing silence is measured here (20 ms frames against the utterance's own
            // loudness), so a complete short command can end before the detector's full silence has passed.
            var trailing = TrailingSilence()
            var sawSpeech = false
            var quick = false
            // Turn-taking: each pause is judged once (the model reads the last 8 s), and the words are read again on
            // every tick, so "busca vuelos para el…" keeps the turn open while "¿qué hora es?" ends it at once.
            var pauseJudged = false
            var voiceVerdict: Float?
            var wordsVerdict: TurnCompleteness?
            var segmentClosedAt: ContinuousClock.Instant?
            defer { reader.cancel() }
            while !Task.isCancelled {
                let (samples, next) = recorder.drain(since: position)
                position = next
                if !samples.isEmpty {
                    detector.accept(samples)
                    session.feed(AudioChunk(samples: samples, sampleRate: MicrophoneRecorder.sampleRate))
                    trailing.accept(samples)
                }
                if detector.isSpeechActive { sawSpeech = true }
                if trailing.quietFrames == 0 {   // speech again: a new pause will be judged afresh
                    pauseJudged = false
                    voiceVerdict = nil
                    segmentClosedAt = nil
                }
                // "Heard speech" means the detector closed a segment, not that it flickered: both detectors raise
                // `isSpeechActive` on the first loud frame and drop anything shorter than their minimum without ever
                // producing a segment (a cough, a key click, the chime through the speakers).
                let segments = detector.popSegments()
                if !segments.isEmpty { heardSpeech = true }
                let elapsed = started.duration(to: clock.now)
                let heardText = partial.withLock { $0 }
                let turnTaking = settings.adaptiveEndpointing && !heardText.isEmpty
                if heardSpeech, !segments.isEmpty, !detector.isSpeechActive {
                    // The detector's own silence has passed. Without turn-taking (or with no words yet) that ends the
                    // utterance, as it always did; with it, the policy below may give an unfinished sentence longer.
                    if !turnTaking {
                        speechEndedAt = clock.now
                        break
                    }
                    segmentClosedAt = segmentClosedAt ?? clock.now
                }
                if turnTaking, sawSpeech, trailing.speechSeen {
                    var quiet = trailing.quietSeconds
                    // In a noisy room the level may never fall far enough to count as quiet; the detector's closed
                    // segment still says how long the voice has been silent.
                    if let closed = segmentClosedAt, !detector.isSpeechActive {
                        let since = closed.duration(to: clock.now)
                        quiet = max(quiet, settings.endpointSilenceSeconds + Double(since.components.seconds) + Double(since.components.attoseconds) / 1e18)
                    }
                    if policy.shouldJudge(quietSeconds: quiet) {
                        if !pauseJudged, let turnDetector {
                            pauseJudged = true
                            let window = recorder.samples(from: max(startPosition, position - Int(turnDetector.windowSeconds) * MicrophoneRecorder.sampleRate), to: position)
                            voiceVerdict = await Task.detached(priority: .userInitiated) { try? turnDetector.probabilityOfTurnEnd(window) }.value
                        }
                        let words: TurnCompleteness = isComplete?(heardText) == true ? .complete : LexicalTurnCues.judge(heardText)
                        wordsVerdict = words
                        if policy.shouldEnd(quietSeconds: quiet, words: words, voice: voiceVerdict) {
                            heardSpeech = true
                            quick = quiet < settings.endpointSilenceSeconds
                            speechEndedAt = clock.now
                            break
                        }
                    }
                }
                // The wait for the first words keeps running while nothing is confirmed and nothing is in progress.
                if !heardSpeech, !detector.isSpeechActive, elapsed > .seconds(noSpeechLimit) {
                    session.cancel()
                    return .silence
                }
                // An absolute limit for callers that need one (follow-ups while people talk nearby without pause).
                if let giveUpAfter, elapsed > .seconds(giveUpAfter) {
                    session.cancel()
                    return .silence
                }
                if elapsed > .seconds(settings.maxUtteranceSeconds) {
                    detector.flush()
                    if !detector.popSegments().isEmpty { heardSpeech = true }
                    speechEndedAt = clock.now
                    break
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            if Task.isCancelled { session.cancel(); return .cancelled }
            let final = await session.finish()
            var text = final.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var heardLanguage = final.language
            var confidence = final.confidence
            // A doubtful transcript (low confidence, or speech with no words) gets a second opinion, within a budget.
            if heardSpeech, let secondOpinion, settings.secondOpinionEnabled, text.isEmpty || (confidence ?? 1) < VoiceListener.secondOpinionThreshold {
                let audio = recorder.samples(from: startPosition, to: position)
                if audio.count >= MicrophoneRecorder.sampleRate / 4, audio.count <= MicrophoneRecorder.sampleRate * 30 {
                    let hint: String = switch settings.spokenLanguage { case .english: "en"; case .spanish: "es"; case .automatic: "auto" }
                    let checked = await withTaskGroup(of: (text: String, language: Language?)?.self) { group in
                        group.addTask { await secondOpinion(audio, hint) }
                        group.addTask { try? await Task.sleep(for: VoiceListener.secondOpinionBudget); return nil }
                        let first = await group.next() ?? nil
                        group.cancelAll()
                        return first
                    }
                    if let checked, !checked.text.isEmpty {
                        VoiceListener.logger.info("second opinion replaced a transcript of confidence \(String(format: "%.2f", confidence ?? 0), privacy: .public)")
                        text = checked.text
                        heardLanguage = checked.language ?? heardLanguage
                        confidence = 0.9
                    }
                }
            }
            guard !text.isEmpty else { return heardSpeech ? .unintelligible : .silence }
            // The words decide the language when they are clear; the lane that won only breaks ties (#3).
            let language = LanguageDetector.resolve(text, heard: heardLanguage)
            if let wordsVerdict {
                let voice = voiceVerdict.map { String(format: "%.2f", $0) } ?? "-"
                VoiceListener.logger.info("turn ended after \(String(format: "%.2f", trailing.quietSeconds), privacy: .public) s: words \(wordsVerdict.rawValue, privacy: .public), voice \(voice, privacy: .public)")
            }
            return .utterance(UtteranceCapture(
                text: text, language: language, confidence: confidence, heardSpeech: heardSpeech, speechEndedAt: speechEndedAt,
                transcriptReadyAt: clock.now, quietBeforeEndpoint: trailing.quietSeconds, quickEndpoint: quick,
                turnEndProbability: voiceVerdict, turnWords: wordsVerdict))
        }
        current = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if current == task { current = nil }
        return outcome
    }

    public func cancel() {
        generation += 1
        current?.cancel()
        current = nil
    }

    // MARK: Stop-command watcher

    /// Listens alongside everything else (a command running, Friday speaking, a question being asked) for a short
    /// utterance that `matches` accepts — "para", "cállate", "stop" — and returns its text; nil when cancelled.
    ///
    /// It never touches `listen`'s session or detector: each short speech segment (≤ `maximumSegment` seconds; stop
    /// commands are short, Friday's own sentences through the speakers are not) gets its own one-off recognition, so
    /// a browser approval or a follow-up can listen at the same time.
    public func watchForCommand(
        from startPosition: Int, language: Language? = nil, maximumSegment: Double = 2.5, matches: @escaping @Sendable (String) -> Bool
    ) async -> String? {
        guard let recognizer = await activeRecognizer() else { Self.logger.info("watcher: no recogniser"); return nil }
        Self.logger.info("watcher: listening for a stop command")
        let detector = watchDetector ?? makeWatchDetector()
        watchDetector = detector
        detector.reset()
        let recorder = recorder
        let settings = settings()
        // The conversation's language first (a stop is usually said in it), then the other.
        let first: Language
        switch settings.spokenLanguage {
        case .english: first = .en
        case .spanish: first = .es
        case .automatic: first = language ?? settings.promptLanguage
        }
        let languages: [Language] = settings.spokenLanguage == .automatic ? [first, first == .es ? .en : .es] : [first]
        let vocabulary = Self.mergeVocabulary([Assistant.stopVocabulary])
        var position = startPosition
        let maximumSamples = Int(maximumSegment * Double(MicrophoneRecorder.sampleRate))
        var ticks = 0
        var drained = 0
        while !Task.isCancelled {
            let (samples, next) = recorder.drain(since: position)
            position = next
            drained += samples.count
            if !samples.isEmpty { detector.accept(samples) }
            ticks += 1
            if ticks % 250 == 0 {
                Self.logger.debug("watcher: \(drained, privacy: .public) samples so far, speech active: \(detector.isSpeechActive, privacy: .public)")
            }
            let popped = detector.popSegments()
            for segment in popped where segment.samples.count > maximumSamples || segment.samples.count < MicrophoneRecorder.sampleRate / 8 {
                Self.logger.debug("watcher: skipped a \(String(format: "%.2f", Double(segment.samples.count) / Double(MicrophoneRecorder.sampleRate)), privacy: .public) s segment")
            }
            for segment in popped where segment.samples.count <= maximumSamples && segment.samples.count >= MicrophoneRecorder.sampleRate / 8 {
                // Each language on its own: a bilingual session keeps the longer hypothesis, and "¡para!" comes back
                // as "But uh." from the English lane. A stop in either language counts.
                for language in languages {
                    guard let session = try? await recognizer.makeSession(language: .fixed(language), vocabulary: vocabulary) else { continue }
                    let chunk = MicrophoneRecorder.sampleRate / 10
                    var offset = 0
                    while offset < segment.samples.count {
                        let end = min(offset + chunk, segment.samples.count)
                        session.feed(AudioChunk(samples: Array(segment.samples[offset..<end]), sampleRate: MicrophoneRecorder.sampleRate))
                        offset = end
                    }
                    // A little silence lets the recogniser close the last word.
                    session.feed(AudioChunk(samples: [Float](repeating: 0, count: MicrophoneRecorder.sampleRate / 4), sampleRate: MicrophoneRecorder.sampleRate))
                    let text = await session.finish().text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if Task.isCancelled { return nil }
                    Self.logger.info("watcher: \(String(format: "%.2f", Double(segment.samples.count) / Double(MicrophoneRecorder.sampleRate)), privacy: .public) s segment heard in \(language.rawValue, privacy: .public) as “\(text, privacy: .private)”")
                    if !text.isEmpty, matches(text) { return text }
                }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return nil
    }

    // MARK: Wake word while Friday works or speaks

    /// Runs `engine` (a second, stricter instance of the wake-word engine, owned by the assistant) over the microphone
    /// from `startPosition` until it hears the wake word, and returns the recorder position where that detection ended,
    /// so the next capture starts right there ("Jarvis, para" / "Jarvis, espera" / "Jarvis, mejor abre Safari").
    /// `shouldIgnore` is asked at each detection (Friday saying the name itself must not interrupt it). nil when
    /// cancelled. Never runs on the actor: one engine step is ~1–4 ms of work.
    public nonisolated func waitForWakeWord(engine: any WakeWordEngine, from startPosition: Int, shouldIgnore: @escaping @Sendable () -> Bool = { false }) async -> Int? {
        let frameLength = engine.audioRequirements.frameLength
        guard engine.audioRequirements.sampleRate == MicrophoneRecorder.sampleRate, frameLength > 0 else { return nil }
        try? engine.updateSensitivity(Self.interruptionSensitivity)   // a fresh stream, strict while Friday's voice plays
        var position = startPosition
        var carry: [Float] = []
        var carryStart = startPosition
        var sequence: UInt64 = 0
        while !Task.isCancelled {
            let (samples, next) = recorder.drain(since: position)
            position = next
            carry.append(contentsOf: samples)
            var offset = 0
            while carry.count - offset >= frameLength {
                let frame = AudioFrame(samples: Array(carry[offset..<(offset + frameLength)]), sampleRate: MicrophoneRecorder.sampleRate,
                                       sequence: sequence, captureTime: HostTime(seconds: Double(carryStart + offset) / Double(MicrophoneRecorder.sampleRate)))
                sequence += 1
                offset += frameLength
                if (try? engine.processAudio(frame)) != nil, !shouldIgnore() {
                    Self.logger.info("wake word heard while busy: interrupting")
                    return carryStart + offset
                }
            }
            carry.removeFirst(offset)
            carryStart += offset
            try? await Task.sleep(for: .milliseconds(40))
        }
        return nil
    }

    /// The interruption detector's sensitivity: stricter than the idle detector, because Friday's own voice is in the room.
    public static let interruptionSensitivity: Float = 0.3

    // MARK: Barge-in

    /// Waits for sustained speech energy (used for barge-in while Friday is speaking) and returns the recorder
    /// position where that speech began, less a 0.2 s margin for the detector's latency, so the next capture can
    /// start there and the words that interrupted Friday are not lost. `nil` on timeout or cancellation.
    ///
    /// With `calibration` > 0 the first seconds set the reference level: whatever the microphone picks up then (the
    /// speakers playing Friday's reply, the room) is the floor, and only audio `margin` dB above it counts as speech.
    /// Without calibration the reference is the quietest recent frame, as for ordinary endpointing.
    public func waitForSpeech(timeout: Double, minimumDuration: Double = 0.35, calibration: Double = 0, margin: Float = 8) async -> Int? {
        var position = recorder.position
        let clock = ContinuousClock()
        let started = clock.now
        var activeSince: ContinuousClock.Instant?
        var activeSincePosition = 0
        var calibrationLevels: [Float] = []
        var reference: Float = calibration > 0 ? .infinity : -60
        var carry: [Float] = []
        var carryPosition = position  // recorder position of carry[0]
        let frame = MicrophoneRecorder.sampleRate / 50  // 20 ms
        while started.duration(to: clock.now) < .seconds(timeout), !Task.isCancelled {
            let (samples, next) = recorder.drain(since: position)
            position = next
            carry.append(contentsOf: samples)
            var levels: [(level: Float, start: Int)] = []
            while carry.count >= frame {
                var sum: Float = 0
                for sample in carry.prefix(frame) { sum += sample * sample }
                carry.removeFirst(frame)
                let rms = (sum / Float(frame)).squareRoot()
                levels.append((rms > 0 ? 20 * log10(rms) : -120, carryPosition))
                carryPosition += frame
            }
            let elapsed = started.duration(to: clock.now)
            if calibration > 0, elapsed < .seconds(calibration) {
                calibrationLevels.append(contentsOf: levels.map(\.level))
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            if reference == .infinity {
                // The playback level: the loud part of the calibration window, never below a quiet room.
                let sorted = calibrationLevels.sorted()
                reference = sorted.isEmpty ? -50 : max(-50, sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))])
            } else if calibration == 0 {
                for entry in levels where entry.level < reference { reference = entry.level }
            }
            if let first = levels.first(where: { $0.level > reference + margin }) {
                if activeSince == nil {
                    activeSince = clock.now
                    activeSincePosition = first.start
                }
                if let since = activeSince, since.duration(to: clock.now) >= .seconds(minimumDuration) {
                    return max(0, activeSincePosition - MicrophoneRecorder.sampleRate / 5)
                }
            } else if !levels.isEmpty {
                activeSince = nil
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    // MARK: Wake-word verification

    /// Transcribes the ring-buffer audio that ends at `endPosition` (the detector's end-of-keyword position) and
    /// says whether a spelling of `wakeWord` is in it. The window is `wakeWordVerificationWindow` plus `margin`
    /// seconds long, because the detector reports the keyword's end a few hundred milliseconds late.
    public func verifyWakeWord(endingAt endPosition: Int, wakeWord: String, margin: Double = 0.6) async -> WakeWordVerification {
        let clock = ContinuousClock()
        let started = clock.now
        func elapsed() -> Int { milliseconds(started.duration(to: clock.now)) }
        let start = max(0, endPosition - Int((Self.wakeWordVerificationWindow + margin) * Double(MicrophoneRecorder.sampleRate)))
        let samples = recorder.samples(from: start, to: endPosition)
        guard samples.count >= MicrophoneRecorder.sampleRate / 4 else {
            return WakeWordVerification(outcome: .skipped("the ring buffer no longer holds the wake word"), durationMs: elapsed())
        }
        let settings = settings()
        guard let recognizer = await activeRecognizer() else {
            return WakeWordVerification(outcome: .skipped("no speech recogniser"), durationMs: elapsed())
        }
        let session: any SpeechRecognitionSession
        do {
            session = try await recognizer.makeSession(language: languageHint(for: settings), vocabulary: Self.mergeVocabulary([[wakeWord], WakeWordMatcher.spellings(for: wakeWord, variants: settings.wakeWordVariants)]))
        } catch {
            return WakeWordVerification(outcome: .skipped("recognition session failed: \(error.localizedDescription)"), durationMs: elapsed())
        }
        let chunk = MicrophoneRecorder.sampleRate / 10
        var offset = 0
        while offset < samples.count {
            let end = min(offset + chunk, samples.count)
            session.feed(AudioChunk(samples: Array(samples[offset..<end]), sampleRate: MicrophoneRecorder.sampleRate))
            offset = end
        }
        let final = await session.finish()
        let transcript = final.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // No words at all is inconclusive (a quiet or clipped keyword), not evidence of other speech: an activation
        // is only dropped when the recogniser positively heard something else.
        guard !transcript.isEmpty else { return WakeWordVerification(outcome: .skipped("no words transcribed"), durationMs: elapsed()) }
        let accepted = WakeWordMatcher.matches(transcript, wakeWord: wakeWord, variants: settings.wakeWordVariants)
        return WakeWordVerification(outcome: accepted ? .accepted(transcript: transcript) : .rejected(transcript: transcript), durationMs: elapsed())
    }
}

func milliseconds(_ duration: Duration) -> Int {
    let (seconds, attoseconds) = duration.components
    return Int(seconds * 1000 + attoseconds / 1_000_000_000_000_000)
}

/// Decides whether a transcript contains the wake word, tolerating the spellings recognisers produce for it
/// ("Yarvis", "Jarbis", "Llarvis", "jar vis").
public enum WakeWordMatcher {
    /// Known spellings of the wake word, one word each (the multi-word ones contribute their last word).
    static func spellings(for wakeWord: String, variants: [String] = []) -> [String] {
        let targets = targets(for: wakeWord)
        var result = targets
        // The user's own ways of calling it ("Jarbis", "hey Yarvis"): each word of four letters or more counts.
        for variant in variants {
            for word in KeywordRouter.fold(variant).split(whereSeparator: { !$0.isLetter }) where word.count >= 4 && !["hola", "okay"].contains(String(word)) {
                result.append(String(word))
            }
        }
        for spelling in UtteranceNormalizer.wakeWordSpellings {
            guard let last = spelling.split(separator: " ").last.map(String.init) else { continue }
            // Only the family of the configured word: "Friday" must not be verified by a "Jarvis" spelling.
            if targets.contains(where: { editDistance(last, $0) <= 2 }) { result.append(last) }
        }
        return result
    }

    /// The words of the wake word worth matching ("hey friday" → ["friday"]).
    static func targets(for wakeWord: String) -> [String] {
        let words = KeywordRouter.fold(wakeWord).split(whereSeparator: { !$0.isLetter }).map(String.init)
        let long = words.filter { $0.count >= 4 }
        return long.isEmpty ? words.filter { !$0.isEmpty } : long
    }

    public static func matches(_ transcript: String, wakeWord: String, variants: [String] = []) -> Bool {
        let heard = KeywordRouter.fold(transcript).split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard !heard.isEmpty else { return false }
        let targets = targets(for: wakeWord)
        let known = Set(spellings(for: wakeWord, variants: variants).map { KeywordRouter.fold($0) })
        for (index, word) in heard.enumerated() {
            if known.contains(word) { return true }
            // "jar vis", "yar bis": the recogniser split the word.
            if index + 1 < heard.count, known.contains(word + heard[index + 1]) { return true }
            for target in targets where target.count >= 4 {
                let suffix = String(target.suffix(4))
                if word.count >= target.count - 1, word.hasSuffix(suffix) { return true }
                let tolerance = target.count >= 6 ? 2 : 1
                if abs(word.count - target.count) <= tolerance, editDistance(word, target) <= tolerance { return true }
            }
        }
        return false
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var previous = Array(0...y.count)
        var row = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            row[0] = i
            for j in 1...y.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&previous, &row)
        }
        return previous[y.count]
    }
}
