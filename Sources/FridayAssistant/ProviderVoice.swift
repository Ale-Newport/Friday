import Foundation
import FridayCore
import FridaySpeech
import os

/// Holds a speech-to-speech model's voice until Friday decides a turn is the model's to answer, then lets it through
/// from where the person stopped talking — the model has usually begun by the time Friday has the words — and holds it
/// again when the reply ends. Pure and clock-driven, so it is tested without audio.
struct ProviderVoiceGate: Sendable {
    enum Event: Sendable, Equatable {
        /// The model's reply has begun (its first voiced frame is in `play`).
        case replyStarted
        /// The reply ended: a pause longer than `replyEndsAfter`. The gate is held again.
        case replyEnded
        /// The model did not begin a reply within `replyMustStartWithin` of the person's last word. Held again.
        case noReply
    }

    struct Output: Sendable {
        var play: [AudioChunk] = []
        var event: Event?
    }

    /// How much of the model's voice is kept while held, to release from the end of the person's words.
    var keep: Duration = .seconds(4)
    /// A frame is voice above this RMS (the model outputs near-digital silence between words).
    var voicedRMS: Float = 0.008
    var replyEndsAfter: Duration = .milliseconds(1200)
    var replyMustStartWithin: Duration = .seconds(2)

    private var recent: [(chunk: AudioChunk, at: ContinuousClock.Instant)] = []
    private var from: ContinuousClock.Instant?
    private var voiced = false
    private var lastVoice: ContinuousClock.Instant?

    var isOpen: Bool { from != nil }

    /// One frame of the model's voice, as it arrives (silence included).
    mutating func receive(_ chunk: AudioChunk, at now: ContinuousClock.Instant) -> Output {
        guard isOpen else {
            recent.append((chunk, now))
            while let first = recent.first, first.at.duration(to: now) > keep { recent.removeFirst() }
            return Output()
        }
        return pass(chunk, at: now)
    }

    /// Lets the model's reply to the turn that ended at `start` be heard: frames kept since then first (leading
    /// silence skipped), then live ones.
    mutating func open(from start: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Output {
        from = start
        voiced = false
        lastVoice = nil
        let kept = recent.filter { $0.at >= start }
        recent.removeAll()
        var output = Output()
        for frame in kept where isOpen {
            let step = pass(frame.chunk, at: frame.at)
            output.play += step.play
            output.event = step.event ?? output.event
        }
        if isOpen, !voiced, start.duration(to: now) > replyMustStartWithin {
            close()
            output.event = .noReply
        }
        return output
    }

    /// Holds the voice again (the person talked, or the turn went to Friday).
    mutating func close() {
        from = nil
        voiced = false
        lastVoice = nil
    }

    private mutating func pass(_ chunk: AudioChunk, at now: ContinuousClock.Instant) -> Output {
        guard let start = from else { return Output() }
        let isVoice = Self.rms(chunk.samples) > voicedRMS
        if !voiced {
            if isVoice {
                voiced = true
                lastVoice = now
                return Output(play: [chunk], event: .replyStarted)
            }
            if start.duration(to: now) > replyMustStartWithin {
                close()
                return Output(event: .noReply)
            }
            return Output()
        }
        if isVoice {
            lastVoice = now
            return Output(play: [chunk])
        }
        if let lastVoice, lastVoice.duration(to: now) > replyEndsAfter {
            close()
            return Output(event: .replyEnded)
        }
        return Output(play: [chunk])
    }

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }
}

/// Where a conversation model's voice is played: Friday's `SpeechOutput` (tests record it instead).
protocol ProviderVoiceOutput: Sendable {
    func play(providerAudio audio: AsyncThrowingStream<AudioChunk, any Error>) async -> Bool
    func stop() async
}

extension SpeechOutput: ProviderVoiceOutput {}

/// A speech-to-speech model that hears the whole conversation and may answer small talk in its own voice, next to
/// Friday (providers whose capabilities say `transcribesUser: false, deliversAudio: true`, such as PersonaPlex).
/// Friday's listener still decides every turn and hears every word; the model's voice is heard only for the turns
/// Friday gives it, played through Friday's output so the echo canceller removes it from the microphone. Everything
/// else — requests, questions about the person's data, other languages — is Friday's, with its own voice: the model
/// never speaks for an action.
actor ProviderVoice {
    nonisolated let capabilities: ConversationCapabilities
    private let session: any RealtimeConversationSession
    private let output: any ProviderVoiceOutput
    private var gate: ProviderVoiceGate
    private var playback: AsyncThrowingStream<AudioChunk, any Error>.Continuation?
    private var playbackStream: AsyncThrowingStream<AudioChunk, any Error>?
    private var playing: (id: Int, task: Task<Void, Never>)?
    private var plays = 0
    private var waiter: CheckedContinuation<Bool, Never>?
    private var lastFrameAt: ContinuousClock.Instant?
    private var tasks: [Task<Void, Never>] = []
    /// What the model is saying (its own text), and what it said in the reply last heard.
    private(set) var saying = ""
    private(set) var lastReply = ""
    private static let logger = Logger(subsystem: "com.alejandro.friday", category: "provider-voice")

    /// Told what the model said each time one of its replies has been heard (for the transcript and echo filter).
    private let onReply: @Sendable (String) async -> Void

    init(
        session: any RealtimeConversationSession, capabilities: ConversationCapabilities, output: any ProviderVoiceOutput,
        gate: ProviderVoiceGate = ProviderVoiceGate(), onReply: @escaping @Sendable (String) async -> Void
    ) {
        self.gate = gate
        self.session = session
        self.capabilities = capabilities
        self.output = output
        self.onReply = onReply
    }

    /// Starts hearing the microphone from `position` and receiving the model's voice.
    func start(recorder: MicrophoneRecorder, from position: Int) {
        let session = session
        tasks.append(Task.detached(priority: .userInitiated) {
            var position = position
            while !Task.isCancelled {
                let (samples, next) = recorder.drain(since: position)
                position = next
                if !samples.isEmpty { session.sendAudio(samples) }
                try? await Task.sleep(for: .milliseconds(20))
            }
        })
        receiveEvents()
    }

    /// Receives the model's voice and words (without a microphone: tests feed the session directly).
    func receiveEvents() {
        let session = session
        tasks.append(Task { [weak self] in
            for await event in session.events {
                guard let self else { return }
                await self.handle(event)
            }
        })
    }

    /// Whether the model is running in step with the conversation (its voice has been arriving).
    var isLive: Bool {
        guard let lastFrameAt else { return false }
        return lastFrameAt.duration(to: .now) < .milliseconds(600)
    }

    var isSpeaking: Bool { playing != nil }

    /// What the microphone may be hearing of the model now: its current words while it is heard, else its last reply.
    var heardText: String { isSpeaking ? saying : lastReply }

    /// Lets the model answer the turn that ended at `speechEndedAt`. Returns true once its reply is being heard, false
    /// (in at most ~2 s) when it is not running or did not answer, in which case the turn is Friday's.
    func answer(turnEndedAt speechEndedAt: ContinuousClock.Instant) async -> Bool {
        guard isLive, !gate.isOpen else { return false }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: AudioChunk.self)
        playbackStream = stream
        playback = continuation
        apply(gate.open(from: speechEndedAt, now: .now))
        if gate.isOpen, !isSpeaking {
            // Waiting: resolved by the frames to come, or by the watchdog when they stop coming.
            let wait = gate.replyMustStartWithin + .milliseconds(500)
            let watchdog = Task { [weak self] in
                try? await Task.sleep(for: wait)
                await self?.giveUp()
            }
            let started = await withCheckedContinuation { waiter = $0 }
            watchdog.cancel()
            return started
        }
        return isSpeaking
    }

    /// The person spoke (a partial transcript): their turn now, so the model's voice stops at once.
    func personSpoke(_ partial: String) async {
        guard gate.isOpen || isSpeaking, !partial.isEmpty, !Assistant.isEcho(partial, of: saying) else { return }
        await hold()
    }

    /// Holds the model's voice and stops what is playing of it.
    func hold() async {
        gate.close()
        finishPlayback()
        resolve(false)
        if playing != nil {
            playing = nil
            await output.stop()
        }
    }

    func end() async {
        await hold()
        for task in tasks { task.cancel() }
        tasks = []
        await session.end()
    }

    private func handle(_ event: ConversationEvent) {
        switch event {
        case .assistantAudio(let chunk):
            lastFrameAt = .now
            apply(gate.receive(chunk, at: .now))
        case .assistantSpeech(_, let text):
            if let text { saying = text }
        case .failed(let reason):
            Self.logger.error("conversation model stopped: \(reason, privacy: .public)")
            lastFrameAt = nil
            gate.close()
            finishPlayback()
            resolve(false)
        case .userSpeechStarted, .partialTranscript, .userTurn:
            // Friday's own listener decides the person's turns.
            break
        }
    }

    private func apply(_ step: ProviderVoiceGate.Output) {
        for chunk in step.play { playback?.yield(chunk) }
        switch step.event {
        case .replyStarted?:
            if let stream = playbackStream, playing == nil {
                playbackStream = nil
                plays += 1
                let id = plays
                let output = output
                playing = (id, Task { [weak self] in
                    await output.play(providerAudio: stream)
                    await self?.playbackEnded(id)
                })
            }
            resolve(true)
        case .replyEnded?:
            lastReply = saying
            finishPlayback()
        case .noReply?:
            finishPlayback()
            resolve(false)
        case nil:
            break
        }
    }

    private func giveUp() {
        guard waiter != nil, !isSpeaking else { return }
        gate.close()
        finishPlayback()
        resolve(false)
    }

    private func finishPlayback() {
        playback?.finish()
        playback = nil
        playbackStream = nil
    }

    private func playbackEnded(_ id: Int) async {
        guard playing?.id == id else { return }
        playing = nil
        lastReply = saying
        if !saying.isEmpty { await onReply(saying) }
    }

    private func resolve(_ started: Bool) {
        waiter?.resume(returning: started)
        waiter = nil
    }
}
