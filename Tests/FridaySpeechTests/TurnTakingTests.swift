import FridaySpeech
import Testing

struct LexicalTurnCuesTests {
    @Test(arguments: [
        // The mission's own examples: hesitations, dangling words and openers keep the turn open.
        "A ver... estaba pensando que", "Busca vuelos para el", "¿Puedes poner música de", "Y otra cosa", "Y otra cosa...",
        "¿Puedes poner música de... mmm", "busca vuelos para el… espera", "pon música de", "a las seis y", "estaba pensando que",
        "o sea", "es que", "bueno", "pues", "Oye", "y luego", "dime una cosa", "recuérdame llamar a",
        "can you find me flights to the", "I was thinking", "um", "and another thing", "let me think", "so", "well",
    ])
    func unfinishedSentencesAreIncomplete(_ text: String) {
        #expect(LexicalTurnCues.judge(text) == .incomplete, "\(text)")
    }

    @Test(arguments: [
        // Accented words are whole words, not dangling function words.
        "No sé", "¿Y tú?", "¿Por qué?", "Es para mí", "Llámale a él", "¿Qué hora es?", "¿Cómo?", "Sí",
        "¿Qué tiempo hace mañana?", "What time is it?", "Stop!",
    ])
    func finishedQuestionsAndWholeWordsAreNotIncomplete(_ text: String) {
        #expect(LexicalTurnCues.judge(text) != .incomplete, "\(text)")
    }

    @Test(arguments: [
        // Words that end sentences elsewhere count as openers only when alone; English strands prepositions.
        "está bueno", "hazlo luego", "eso creo", "very well", "turn it on", "what is it for", "help me", "I think so",
        "Sí, eso, pero más barato", "Bueno, en realidad no", "pon música de Coldplay", "busca vuelos para el sábado",
    ])
    func finishedStatementsAreLeftToTheVoice(_ text: String) {
        #expect(LexicalTurnCues.judge(text) == .unknown, "\(text)")
    }

    @Test func emptyTextSaysNothing() {
        #expect(LexicalTurnCues.judge("   ") == .unknown)
    }
}

struct TurnPolicyTests {
    let policy = TurnPolicy()

    @Test func finishedWordsAndVoiceEndQuickly() {
        #expect(!policy.shouldEnd(quietSeconds: 0.2, words: .complete, voice: 0.9))
        #expect(policy.shouldEnd(quietSeconds: 0.3, words: .complete, voice: 0.9))
        #expect(policy.shouldEnd(quietSeconds: 0.4, words: .unknown, voice: 0.8))
    }

    @Test func anUnfinishedVoiceGetsMoreTime() {
        #expect(!policy.shouldEnd(quietSeconds: 1.0, words: .unknown, voice: 0.2))
        #expect(policy.shouldEnd(quietSeconds: 1.4, words: .unknown, voice: 0.2))
        // Finished words but a voice that trails off: the ordinary pause, not the quick one.
        #expect(policy.requiredSilence(words: .complete, voice: 0.1) == policy.fallback)
    }

    @Test func danglingWordsWaitForTheSearchForAWord() {
        // Even a voice that sounds finished ("para el." read flat) does not end a sentence that cannot end there.
        #expect(!policy.shouldEnd(quietSeconds: 2.0, words: .incomplete, voice: 0.97))
        #expect(policy.shouldEnd(quietSeconds: 2.4, words: .incomplete, voice: 0.97))
    }

    @Test func withoutADetectorTheSettingsSilenceDecides() {
        let custom = TurnPolicy(fallback: 0.9)
        #expect(custom.requiredSilence(words: .unknown, voice: nil) == 0.9)
        #expect(custom.requiredSilence(words: .complete, voice: nil) == custom.completeWords)
        let short = TurnPolicy(fallback: 0.25)
        #expect(short.requiredSilence(words: .complete, voice: 0.9) <= 0.25)
        #expect(short.requiredSilence(words: .unknown, voice: 0.9) <= 0.25)
    }
}
