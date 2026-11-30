import Foundation
import Testing
import FridayCore
import FridaySpeech
import WakeWordKit
@testable import FridayAssistant

@Suite struct SpokenFormattingTests {
    @Test func openingPleasantriesAreDropped() {
        #expect(SpokenText.dropOpening("Claro, con mucho gusto. Cuatrocientos ocho.") == "Cuatrocientos ocho.")
        #expect(SpokenText.dropOpening("Sure! It's quarter past five.") == "It's quarter past five.")
        #expect(SpokenText.dropOpening("He recibido tu solicitud y abro Chrome.") == "Abro Chrome.")
        #expect(SpokenText.dropOpening("Según los cálculos que he realizado, son 408.") == "Son 408.")
        // Never emptied, and content that merely starts with a similar word is kept.
        #expect(SpokenText.dropOpening("Claro.") == "Claro.")
        #expect(SpokenText.dropOpening("Claramente no, mañana llueve.") == "Claramente no, mañana llueve.")
    }

    @Test func symbolsAndEmojiAreReadNaturallyOrNotAtAll() {
        #expect(SpokenText.forVoice("17 × 24 = 408 🎉", language: .es) == "17 por 24 es 408")
        #expect(SpokenText.forVoice("17 x 24 = 408", language: .en) == "17 times 24 is 408")
        #expect(SpokenText.forVoice("Actualiza macOS e iOS", language: .es).contains("mac O ese"))
        #expect(SpokenText.forVoice("Madrid → Londres", language: .es) == "Madrid, Londres")
    }

    @Test func listsBecomeSentences() {
        let spoken = SpokenText.clean("Tienes:\n- leche\n- pan\n- huevos")
        #expect(!spoken.contains("-"))
        #expect(spoken.contains("leche."))
    }

    @Test func criticalRepliesAreRecognised() {
        #expect(SpokenText.isCritical("¿Quieres que lo envíe?"))
        #expect(SpokenText.isCritical("No se pudo enviar el correo: no hay conexión."))
        #expect(SpokenText.isCritical("Warning: this deletes 40 files."))
        #expect(!SpokenText.isCritical("Mañana hará sol en Madrid."))
    }

    @Test func aLongAnswerIsCutAndPointsToTheScreen() async {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let reply = VoiceReplyStream(continuation: continuation, language: .es)
        let long = (1...12).map { "Esta es la frase número \($0) de una respuesta bastante larga sobre la historia de Roma." }.joined(separator: " ")
        reply.finish(with: long)
        var said: [String] = []
        for await phrase in stream { said.append(phrase) }
        #expect(said.joined(separator: " ").count < long.count)
        #expect(said.last == "Te dejo el resto en pantalla.")
    }

    @Test func aLongQuestionIsSpokenWhole() async {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let reply = VoiceReplyStream(continuation: continuation, language: .es)
        let long = (1...10).map { "Este es el detalle número \($0) del correo que vas a enviar a tu jefe." }.joined(separator: " ") + " ¿Lo envío?"
        reply.finish(with: long)
        var said: [String] = []
        for await phrase in stream { said.append(phrase) }
        #expect(said.last?.hasSuffix("¿Lo envío?") == true)
    }

    @Test func aFillerOpeningIsNotSaid() async {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let reply = VoiceReplyStream(continuation: continuation, language: .es)
        reply.finish(with: "Claro, con mucho gusto. Son las cinco y cuarto.")
        var said: [String] = []
        for await phrase in stream { said.append(phrase) }
        #expect(said.joined(separator: " ") == "Son las cinco y cuarto.")
    }
}

@Suite struct QuickEndpointTests {
    @Test(arguments: ["abre Chrome", "Jarvis, abre Chrome", "¿qué hora es?", "cierra Safari", "para", "espera", "open Calculator", "pon música", "sube el volumen", "what time is it"])
    func completeShortCommands(text: String) {
        #expect(Assistant.isCompleteShortCommand(text), "\(text)")
    }

    @Test(arguments: ["abre Chrome y busca vuelos", "abre", "pon un temporizador de", "recuérdame llamar a", "busca vuelos a Londres para el", "what's the weather", "manda un mensaje a Lucía diciendo que"])
    func unfinishedOrOpenEnded(text: String) {
        #expect(!Assistant.isCompleteShortCommand(text), "\(text)")
    }

    @Test func trailingSilenceIsMeasuredAgainstTheSpeech() {
        var tracker = TrailingSilence()
        let speech = (0..<8_000).map { Float(0.2 * sin(Double($0) * 0.3)) }
        tracker.accept(speech)
        #expect(tracker.speechSeen)
        #expect(tracker.quietSeconds < 0.05)
        tracker.accept([Float](repeating: 0.0005, count: 8_000))   // half a second of room
        #expect(abs(tracker.quietSeconds - 0.5) < 0.05)
    }
}

@Suite struct VoiceSettingsNewOptionsTests {
    @Test func settingsSavedBeforeTheseOptionsKeepTheirValuesAndGetTheNewDefaults() throws {
        let stored = #"{"spanishVoiceID":"ef_dora","speakingVolume":1,"verifyWakeWord":true,"endpointSilenceSeconds":0.7,"revision":2,"speakingRate":1.1,"wakeWordVariants":["Jarbis","Yarvis"],"ttsEngineID":"auto"}"#
        let settings = try JSONDecoder().decode(VoiceSettings.self, from: Data(stored.utf8))
        #expect(settings.speakingRate == 1.1)
        #expect(settings.wakeWordVariants == ["Jarbis", "Yarvis"])
        #expect(settings.verifyOnlyUncertain)
        #expect(settings.adaptiveEndpointing)
        #expect(settings.wakeWordDuringSpeech)
        #expect(!settings.audibility.raiseSystemVolume, "raising the Mac's volume needs the user's consent")
        let again = try JSONDecoder().decode(VoiceSettings.self, from: JSONEncoder().encode(settings))
        #expect(again == settings)
    }
}

/// "Jarvis, para" while Friday works or speaks: the second detector runs over the recorder and reports where the word
/// ended, so the next capture starts there.
@Suite struct InterruptionByWakeWordTests {
    func listener() -> (VoiceListener, MicrophoneRecorder) {
        let recorder = MicrophoneRecorder(seconds: 30)
        let box = SettingsBox(SettingsBox.fast())
        return (VoiceListener(recorder: recorder, recognizers: [ScriptedRecognizer(["para"])], detector: { testDetector() }, settings: { box.current }), recorder)
    }

    @Test func aDetectionEndsTheWaitAtTheWordsPosition() async throws {
        let (listener, recorder) = listener()
        var behavior = MockWakeWordEngine.Behavior()
        behavior.requirements = AudioRequirements(sampleRate: 16_000, frameLength: 1_280)
        behavior.detectAtFrames = [5]
        let engine = MockWakeWordEngine(behavior: behavior)
        try await engine.initialize()
        let start = recorder.position
        feed(recorder, [Float](repeating: 0.01, count: 16_000))
        let position = await listener.waitForWakeWord(engine: engine, from: start)
        #expect(position == start + 6 * 1_280, "the end of the frame that detected")
        #expect(engine.currentSensitivity == VoiceListener.interruptionSensitivity, "stricter while Friday's voice may be in the room")
    }

    @Test func friday_saying_the_name_itself_does_not_interrupt() async throws {
        let (listener, recorder) = listener()
        var behavior = MockWakeWordEngine.Behavior()
        behavior.requirements = AudioRequirements(sampleRate: 16_000, frameLength: 1_280)
        behavior.detectAtFrames = [2]
        let engine = MockWakeWordEngine(behavior: behavior)
        try await engine.initialize()
        feed(recorder, [Float](repeating: 0.01, count: 16_000))
        let waiting = Task { await listener.waitForWakeWord(engine: engine, from: 0, shouldIgnore: { true }) }
        try await Task.sleep(for: .milliseconds(300))
        waiting.cancel()
        #expect(await waiting.value == nil)
    }
}
