import Foundation
import Testing
import FridayCore
import FridaySpeech
@testable import FridayAssistant

@Suite struct ConversationTasksTests {
    let flights = ConversationTasks.Active(id: UUID(), text: "Busca vuelos de Londres a Barcelona para el viernes", startedAt: Date(timeIntervalSinceNow: -12), isLong: true, step: "Buscando en la web")
    let hotels = ConversationTasks.Active(id: UUID(), text: "Busca tres hoteles en Zúrich", startedAt: Date(timeIntervalSinceNow: -5), isLong: true, step: nil)

    func relation(_ text: String) -> ConversationTasks.Relation {
        ConversationTasks.relation(of: text, to: [flights, hotels])
    }

    @Test func nothingRunningMeansANewRequest() {
        #expect(ConversationTasks.relation(of: "olvídalo", to: []) == .independent)
    }

    @Test func cancelReachesTheTaskItNames() {
        #expect(relation("olvida lo de los hoteles") == .cancel(hotels.id))
        #expect(relation("cancela la búsqueda de vuelos") == .cancel(flights.id))
        #expect(relation("olvídalo") == .cancel(hotels.id))   // the most recent
        #expect(relation("forget it") == .cancel(hotels.id))
        // "Para" and "deja de hablar" stop Friday; they are not a cancel by reference.
        #expect(relation("para") == .independent)
        #expect(relation("deja de hablar") == .independent)
    }

    @Test func statusQuestionsAreAnsweredFromTheBoard() {
        #expect(relation("¿cómo va?") == .status(hotels.id))
        #expect(relation("¿ya está?") == .status(hotels.id))
        #expect(relation("how's it going?") == .status(hotels.id))
        let reply = ConversationTasks.statusReply(for: flights, now: flights.startedAt.addingTimeInterval(12), language: .es)
        #expect(reply.contains("Buscando en la web"))
        #expect(reply.contains("12 segundos"))
    }

    @Test(arguments: ["No, mejor desde Heathrow", "que sean directos", "No, me refería a mañana", "Actually make it Madrid", "solo vuelos directos", "desde Heathrow"])
    func correctionsChangeTheLatestTask(_ text: String) {
        #expect(relation(text) == .correction(hotels.id), "\(text)")
    }

    @Test func otherRequestsAreIndependent() {
        #expect(relation("¿cuánto son 850 francos suizos en euros?") == .independent)
        #expect(relation("pon música de Coldplay") == .independent)
    }

    @Test func aCorrectionIsMergedWithItsRequest() {
        let text = ConversationTasks.merged(original: flights.text, correction: "mejor desde Heathrow", language: .es)
        #expect(text.contains("Londres a Barcelona") && text.contains("Heathrow"))
    }

    @Test func twoRequestsInOneBreathAreSplit() throws {
        let split = try #require(ConversationTasks.splitConcurrent("Busca tres hoteles en Zúrich. Mientras haces eso, dime cuánto son 850 francos suizos en euros"))
        #expect(split.background == "Busca tres hoteles en Zúrich")
        #expect(split.now == "dime cuánto son 850 francos suizos en euros")
        #expect(ConversationTasks.splitConcurrent("Find flights to Rome, and while you do that, tell me the time")?.now == "tell me the time")
        #expect(ConversationTasks.splitConcurrent("¿qué tengo mañana en el calendario?") == nil)
    }
}

/// The voice loop with full duplex: the person talks to Friday while a long command works.
@Suite(.serialized) struct FullDuplexLoopTests {
    func settings() -> VoiceSettings {
        var settings = SettingsBox.fast()
        settings.fullDuplex = true
        settings.conversationMode = true
        settings.conversationTimeoutSeconds = 1.2
        return settings
    }

    /// "¿Cómo va?" while a search works is answered from what it is doing; the search goes on and its result is
    /// said when it arrives.
    @Test func aStatusQuestionDoesNotCancelTheWork() async {
        let harness = AssistantHarness(script: ["slow 2500", "how's it going?"], settings: settings())
        harness.speakIntoMicrophone()
        harness.recognizer.onSession = { [recorder = harness.recorder] index in if index == 1 { feed(recorder, utteranceAudio()) } }
        await harness.assistant.runVoiceSession(wakeWordEndPosition: 0)
        let spoken = harness.tts.spoken
        #expect(spoken.count >= 2, "\(spoken)")
        #expect(spoken.first?.hasPrefix("Still on it") == true, "\(spoken)")
        #expect(spoken.last == "Slow done.", "the result is announced after the status: \(spoken)")
        #expect(harness.tools.calls.map(\.tool) == ["mock.slow"], "the command ran once, not again")
    }

    /// "Olvídalo" while a command works cancels it (only it), says so, and the conversation goes on.
    @Test func forgetItCancelsTheRunningCommandOnly() async {
        let harness = AssistantHarness(script: ["slow 4000", "olvídalo"], settings: settings())
        harness.speakIntoMicrophone()
        harness.recognizer.onSession = { [recorder = harness.recorder] index in if index == 1 { feed(recorder, utteranceAudio()) } }
        let started = ContinuousClock.now
        await harness.assistant.runVoiceSession(wakeWordEndPosition: 0)
        #expect(milliseconds(since: started) < 4_000, "the 4 s command was cancelled")
        #expect(harness.tts.spoken.joined(separator: " ") == "Vale, lo dejo.", "answered in the language it was asked in: \(harness.tts.spoken)")
    }
}

/// A speech-to-speech provider plugged in through the contract: its turns reach the planner, its voice is held while
/// Friday works, and what it says about actions is Friday's verified result.
@Suite(.serialized) struct ConversationProviderBridgeTests {
    final class FakeSession: RealtimeConversationSession, @unchecked Sendable {
        let lock = NSLock()
        var log: [String] = []
        let events: AsyncStream<ConversationEvent>
        let continuation: AsyncStream<ConversationEvent>.Continuation
        var audioSamples = 0
        init() { (events, continuation) = AsyncStream<ConversationEvent>.makeStream() }
        func record(_ entry: String) { lock.withLock { log.append(entry) } }
        func sendAudio(_ samples: [Float]) { lock.withLock { audioSamples += samples.count } }
        func inject(context: String) async { record("context: " + context) }
        func holdSpeech(_ hold: Bool) async { record("hold \(hold)") }
        func say(_ text: String, language: Language) async -> Bool { record("say: " + text); return true }
        func interrupt() async { record("interrupt") }
        func end() async { record("end"); continuation.finish() }
        var metrics: ConversationMetrics { get async { ConversationMetrics() } }
    }

    struct FakeProvider: RealtimeConversationProvider {
        let session: FakeSession
        let id = "fake-s2s"
        let displayName = "Fake"
        let capabilities = ConversationCapabilities(fullDuplex: true, speaksOwnReplies: true, toolCalling: false, languages: [.en], backchannels: true, runsLocally: true, contextWindowSeconds: 240)
        let isBuiltInPipeline = false
        func availability() async -> EngineAvailability { .available }
        func startSession(language: Language?) async throws -> any RealtimeConversationSession { session }
    }

    @Test func actionsGoThroughThePlannerAndOnlyVerifiedResultsAreSpoken() async throws {
        var settings = SettingsBox.fast()
        settings.conversationProvider = "fake-s2s"
        let harness = AssistantHarness(script: [], settings: settings)
        let session = FakeSession()
        await harness.assistant.setConversationProviders([FakeProvider(session: session)])
        harness.speakIntoMicrophone()
        let run = Task { await harness.assistant.runVoiceSession(wakeWordEndPosition: 0) }
        session.continuation.yield(.userTurn(text: "hello there", language: .en))   // small talk: the model answers
        session.continuation.yield(.userTurn(text: "slow 200", language: .en))      // needs Friday
        session.continuation.yield(.userTurn(text: "thanks, that's all", language: .en))
        await run.value
        let log = session.lock.withLock { session.log }
        #expect(harness.tools.calls.map(\.tool) == ["mock.slow"], "the action ran once, through the engine")
        let hold = try #require(log.firstIndex(of: "hold true"))
        let say = try #require(log.firstIndex(of: "say: Slow done."))
        #expect(hold < say, "the model's voice is held before Friday works: \(log)")
        #expect(log.contains { $0.hasPrefix("context: ") && $0.contains("mock.slow: completed") })
        #expect(!log.contains { $0.contains("hello there") && $0.hasPrefix("say") }, "small talk is left to the model")
        #expect(log.last == "end")
        #expect(session.lock.withLock { session.audioSamples } > 0, "the microphone reaches the provider")
    }
}
