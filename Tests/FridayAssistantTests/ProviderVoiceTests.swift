import Foundation
import FridayCore
import FridaySpeech
import Testing
@testable import FridayAssistant

/// The gate that decides when a speech-to-speech model's voice is heard. All in data: no audio device is touched.
struct ProviderVoiceGateTests {
    let start = ContinuousClock.now
    func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }
    static let voice = AudioChunk(samples: [Float](repeating: 0.2, count: 1920), sampleRate: 24_000)
    static let silence = AudioChunk(samples: [Float](repeating: 0, count: 1920), sampleRate: 24_000)

    @Test func heldVoiceIsNeverPlayed() {
        var gate = ProviderVoiceGate()
        for i in 0..<20 {
            let out = gate.receive(Self.voice, at: at(i * 80))
            #expect(out.play.isEmpty && out.event == nil)
        }
        #expect(!gate.isOpen)
    }

    @Test func releasesTheReplyFromTheEndOfTheTurnWithoutItsLeadingSilence() {
        var gate = ProviderVoiceGate()
        // A backchannel while the person talks (before the turn ended), then silence, then the reply.
        _ = gate.receive(Self.voice, at: at(0))
        _ = gate.receive(Self.silence, at: at(80))
        _ = gate.receive(Self.silence, at: at(400))
        _ = gate.receive(Self.voice, at: at(480))
        _ = gate.receive(Self.voice, at: at(560))
        let out = gate.open(from: at(300), now: at(600))
        #expect(out.event == .replyStarted)
        #expect(out.play.count == 2, "the reply's two voiced frames; the backchannel and the silence before it are skipped")
        #expect(gate.isOpen)
        // Live frames follow; pauses inside the reply are kept.
        #expect(gate.receive(Self.silence, at: at(640)).play.count == 1)
        #expect(gate.receive(Self.voice, at: at(720)).play.count == 1)
    }

    @Test func aLongPauseEndsTheReplyAndHoldsTheVoiceAgain() {
        var gate = ProviderVoiceGate()
        _ = gate.open(from: at(0), now: at(0))
        #expect(gate.receive(Self.voice, at: at(100)).event == .replyStarted)
        #expect(gate.receive(Self.silence, at: at(1000)).event == nil)
        #expect(gate.receive(Self.silence, at: at(1400)).event == .replyEnded)
        #expect(!gate.isOpen)
        #expect(gate.receive(Self.voice, at: at(1500)).play.isEmpty)
    }

    @Test func noReplyInTimeGivesTheTurnBack() {
        var gate = ProviderVoiceGate()
        _ = gate.open(from: at(0), now: at(0))
        #expect(gate.receive(Self.silence, at: at(1000)).event == nil)
        #expect(gate.receive(Self.silence, at: at(2100)).event == .noReply)
        #expect(!gate.isOpen)
        // Opened too late for a turn that ended long ago: no reply at once.
        var late = ProviderVoiceGate()
        #expect(late.open(from: at(0), now: at(2500)).event == .noReply)
    }

    @Test func closingStopsTheReplyAtOnce() {
        var gate = ProviderVoiceGate()
        _ = gate.open(from: at(0), now: at(0))
        _ = gate.receive(Self.voice, at: at(80))
        gate.close()
        #expect(gate.receive(Self.voice, at: at(160)).play.isEmpty)
    }
}

/// A speech-to-speech session fed by the test.
final class FakeVoiceSession: RealtimeConversationSession, @unchecked Sendable {
    let events: AsyncStream<ConversationEvent>
    let feed: AsyncStream<ConversationEvent>.Continuation
    init() { (events, feed) = AsyncStream.makeStream(of: ConversationEvent.self) }
    func sendAudio(_ samples: [Float]) {}
    func inject(context: String) async {}
    func holdSpeech(_ hold: Bool) async {}
    func say(_ text: String, language: Language) async -> Bool { false }
    func interrupt() async {}
    func end() async { feed.finish() }
    var metrics: ConversationMetrics { get async { ConversationMetrics() } }
}

/// Records what would be played; never touches the audio device.
actor RecordingVoiceOutput: ProviderVoiceOutput {
    private(set) var played: [AudioChunk] = []
    private(set) var stops = 0
    func play(providerAudio audio: AsyncThrowingStream<AudioChunk, any Error>) async -> Bool {
        do { for try await chunk in audio { played.append(chunk) } } catch { return false }
        return true
    }
    func stop() { stops += 1 }
}

actor Replies {
    private(set) var texts: [String] = []
    func add(_ text: String) { texts.append(text) }
}

struct ProviderVoiceTests {
    static let capabilities = ConversationCapabilities(
        fullDuplex: true, speaksOwnReplies: true, toolCalling: false, languages: [.en], backchannels: true, runsLocally: true,
        contextWindowSeconds: 20, transcribesUser: false, deliversAudio: true)

    func makeVoice(_ session: FakeVoiceSession, _ output: RecordingVoiceOutput, _ replies: Replies, gate: ProviderVoiceGate = ProviderVoiceGate()) async -> ProviderVoice {
        let voice = ProviderVoice(session: session, capabilities: Self.capabilities, output: output, gate: gate) { await replies.add($0) }
        await voice.receiveEvents()
        return voice
    }

    func waitUntil(_ condition: @Sendable () async -> Bool) async {
        for _ in 0..<200 where !(await condition()) { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func notRunningMeansTheTurnIsFridays() async {
        let session = FakeVoiceSession()
        let voice = await makeVoice(session, RecordingVoiceOutput(), Replies())
        #expect(await voice.answer(turnEndedAt: .now) == false)
    }

    @Test func itsReplyIsPlayedThroughFridaysOutputAndReported() async {
        let session = FakeVoiceSession()
        let output = RecordingVoiceOutput()
        let replies = Replies()
        var gate = ProviderVoiceGate()
        gate.replyEndsAfter = .milliseconds(200)
        let voice = await makeVoice(session, output, replies, gate: gate)
        session.feed.yield(.assistantAudio(ProviderVoiceGateTests.silence))
        await waitUntil { await voice.isLive }
        let turnEnded = ContinuousClock.now
        session.feed.yield(.assistantSpeech(started: true, text: "I'm doing well, thanks."))
        session.feed.yield(.assistantAudio(ProviderVoiceGateTests.voice))
        await waitUntil { await voice.saying.isEmpty == false }
        #expect(await voice.answer(turnEndedAt: turnEnded))
        session.feed.yield(.assistantAudio(ProviderVoiceGateTests.voice))
        try? await Task.sleep(for: .milliseconds(300))
        session.feed.yield(.assistantAudio(ProviderVoiceGateTests.silence))
        await waitUntil { await replies.texts.isEmpty == false }
        #expect(await replies.texts == ["I'm doing well, thanks."])
        #expect(await output.played.count >= 2)
        #expect(await voice.isSpeaking == false)
        #expect(await voice.heardText == "I'm doing well, thanks.")
    }

    @Test func silenceFromTheModelGivesTheTurnBackQuickly() async {
        let session = FakeVoiceSession()
        let output = RecordingVoiceOutput()
        var gate = ProviderVoiceGate()
        gate.replyMustStartWithin = .milliseconds(300)
        let voice = await makeVoice(session, output, Replies(), gate: gate)
        let feeder = Task {
            while !Task.isCancelled {
                session.feed.yield(.assistantAudio(ProviderVoiceGateTests.silence))
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
        defer { feeder.cancel() }
        await waitUntil { await voice.isLive }
        let started = ContinuousClock.now
        #expect(await voice.answer(turnEndedAt: .now) == false)
        #expect(started.duration(to: .now) < .seconds(2))
        #expect(await output.played.isEmpty)
    }

    @Test func thePersonTalkingStopsItsVoice() async {
        let session = FakeVoiceSession()
        let output = RecordingVoiceOutput()
        let voice = await makeVoice(session, output, Replies())
        session.feed.yield(.assistantAudio(ProviderVoiceGateTests.silence))
        await waitUntil { await voice.isLive }
        let turnEnded = ContinuousClock.now
        session.feed.yield(.assistantSpeech(started: true, text: "Let me tell you about the weather in"))
        session.feed.yield(.assistantAudio(ProviderVoiceGateTests.voice))
        await waitUntil { await voice.saying.isEmpty == false }
        #expect(await voice.answer(turnEndedAt: turnEnded))
        // Its own words coming back through the microphone are not the person.
        await voice.personSpoke("the weather in")
        #expect(await voice.isSpeaking)
        await voice.personSpoke("wait")
        #expect(await voice.isSpeaking == false)
        #expect(await output.stops == 1)
    }
}

struct ConversationRoutingTests {
    @Test func onlySmallTalkInALanguageTheModelSpeaksIsItsToAnswer() {
        let english = ProviderVoiceTests.capabilities
        #expect(!Assistant.needsFriday("how are you", language: .en, provider: english))
        #expect(!Assistant.needsFriday("tell me a joke", language: .en, provider: english))
        #expect(Assistant.needsFriday("hola, qué tal", language: .es, provider: english), "Spanish is Friday's with an English-only model")
        #expect(Assistant.needsFriday("what's on my calendar tomorrow", language: .en, provider: english))
        #expect(Assistant.needsFriday("search flights from London to Barcelona", language: .en, provider: english))
    }
}
