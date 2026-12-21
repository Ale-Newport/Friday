import Foundation

// MARK: - Turn-taking
//
// When has the person finished speaking? A fixed silence is the old answer: too short and Friday answers half a request
// ("busca vuelos para el…"), too long and every reply starts late. Three cues decide here instead:
//
// * the silence itself (how long the voice has been quiet);
// * the sound of the last words — a `TurnEndDetector` reads intonation and rhythm (a voice that trails off on "para
//   el…" sounds unfinished, "¿qué hora es?" sounds finished);
// * the words — `LexicalTurnCues` knows that a sentence ending in "de", "y", "que", "mmm" or "a ver" is not over.
//
// `TurnPolicy` combines them into one decision per moment of silence. Everything here is pure and cheap except the
// detector, which the listener runs once per pause.

/// Judges from the sound of the last seconds of someone's voice whether they have finished their turn.
/// Implementations are called from one task at a time.
public protocol TurnEndDetector: AnyObject, Sendable {
    var id: String { get }
    /// The most audio the detector reads, in seconds; callers pass at most this much.
    var windowSeconds: Double { get }
    func availability() -> EngineAvailability
    /// Loads the model ahead of the first turn (optional; `probabilityOfTurnEnd` loads it otherwise).
    func warmUp()
    /// The probability (0…1) that the speaker has finished, from 16 kHz mono audio ending where they paused.
    func probabilityOfTurnEnd(_ samples: [Float]) throws -> Float
}

/// What the words alone say about whether a turn is over.
public enum TurnCompleteness: String, Sendable, Hashable {
    /// The words make a finished request or question ("¿qué hora es?", "pon música").
    case complete
    /// The words cannot be the end of a sentence ("para el", "música de", "a ver", "y otra cosa").
    case incomplete
    /// Nothing either way: the sound and the silence decide.
    case unknown
}

/// Spanish and English endings that mean "I have not finished" — a dangling article or preposition, a conjunction, a
/// hesitation or a discourse opener — and the punctuation that means "this was a question".
public enum LexicalTurnCues {
    public static func judge(_ text: String) -> TurnCompleteness {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown }
        // Trailing punctuation the recogniser wrote: an ellipsis, comma, colon or dash leaves the sentence open.
        if let last = trimmed.last {
            if "…,:;-—".contains(last) || trimmed.hasSuffix("...") { return .incomplete }
        }
        let words = Self.words(trimmed)
        guard let lastWord = words.last else { return .unknown }
        let folded = words.map(Self.fold)
        // Accented forms are complete words ("no sé", "¿y tú?", "¿por qué?", "para mí"); only the unaccented
        // function word is left dangling.
        if danglingWords.contains(lastWord.lowercased()) { return .incomplete }
        for length in [3, 2, 1] where folded.count >= length {
            let tail = folded.suffix(length).joined(separator: " ")
            if openingPhrases.contains(tail) { return .incomplete }
        }
        if trimmed.hasSuffix("?") || trimmed.hasSuffix("!") { return .complete }
        // Openers that are words of their own elsewhere ("está bueno", "hazlo luego", "eso creo") only count alone.
        if openersWhenAlone.contains(folded.joined(separator: " ")) { return .incomplete }
        return .unknown
    }

    /// Words that cannot end a sentence, compared exactly (lower case, accents kept): "que" is open, "qué" is not.
    static let danglingWords: Set<String> = [
        // Spanish articles, prepositions, conjunctions, possessives and clitics
        "el", "la", "los", "las", "un", "una", "unos", "unas", "al", "del", "lo",
        "a", "de", "para", "por", "con", "sin", "en", "entre", "hasta", "desde", "hacia", "sobre", "tras", "según", "segun",
        "y", "e", "o", "u", "ni", "pero", "sino", "porque", "aunque", "mientras", "que", "si", "como", "cuando", "donde", "cual",
        "mi", "mis", "tu", "tus", "su", "sus", "nuestro", "nuestra", "te", "se", "nos", "le", "les", "muy", "tan",
        // English ("a" is above). Only articles, conjunctions and possessives: English strands prepositions at the end of
        // finished sentences ("turn it on", "what is it for", "help me").
        "the", "an", "of", "and", "or", "but", "because", "than", "whether", "very", "my", "your", "their", "our",
    ]

    /// Hesitations and openers, compared folded (no accents, lower case): the person is still building the sentence.
    static let openingPhrases: Set<String> = [
        // Spanish hesitations and fillers
        "mm", "mmm", "mmmm", "eh", "ehm", "em", "emm", "ah", "pues", "o sea", "osea", "es que", "a ver", "vamos a ver",
        "espera", "un momento", "un segundo", "y otra cosa", "otra cosa", "una cosa", "por cierto", "y tambien",
        "y luego", "y despues", "estaba pensando", "estoy pensando", "quiero decir",
        // English
        "um", "uh", "er", "erm", "hmm", "uhm", "i mean", "you know", "let me see", "let me think", "and another thing",
        "another thing", "one more thing", "also", "and also", "and then", "wait", "hold on", "by the way", "i was thinking",
        "i think",
    ]

    /// Openers that end a sentence elsewhere ("está bueno", "hazlo luego", "eso creo", "very well"), so they mean
    /// "I am about to say something" only when they are all that was said.
    static let openersWhenAlone: Set<String> = [
        "bueno", "pues", "mira", "oye", "esto", "luego", "despues", "tambien", "ademas", "creo", "digo", "entonces",
        "bueno pues", "pues nada", "a ver bueno", "well", "so", "like", "then", "okay so", "ok so", "hey", "listen", "look",
    ]

    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }).map(String.init)
    }

    static func fold(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }
}

/// Decides, at each moment of silence after speech, whether the turn is over. All durations are seconds of trailing
/// silence; the listener asks again on every 40 ms tick.
public struct TurnPolicy: Sendable, Hashable {
    /// The pause after which the sound of the voice is judged (the detector runs once per pause, at this point).
    public var checkAfter: Double = 0.2
    /// A turn whose words say finished (and whose voice does not say otherwise) ends after this much silence.
    public var completeWords: Double = 0.3
    /// A turn whose voice sounds finished (the words say nothing either way) ends after this much silence.
    public var finishedVoice: Double = 0.4
    /// Without a detector, or when it failed: the fixed silence of the settings ("End of sentence after").
    public var fallback: Double = 0.7
    /// A voice that sounds unfinished gets this long to go on.
    public var unfinishedVoice: Double = 1.4
    /// Words that cannot be the end ("para el…", "a ver…") get this long: people search for a word.
    public var hesitation: Double = 2.4
    /// Detector probability at or above which the voice counts as finished.
    public var threshold: Float = 0.5

    public init() {}

    public init(fallback: Double) {
        self.fallback = fallback
        completeWords = min(completeWords, fallback)
        finishedVoice = min(finishedVoice, fallback)
    }

    /// Whether the detector should run now: speech was heard, the pause is long enough, and this pause has not been
    /// judged yet.
    public func shouldJudge(quietSeconds: Double) -> Bool { quietSeconds >= checkAfter }

    /// The silence this turn needs before it ends, from what the words and (if judged) the voice say.
    public func requiredSilence(words: TurnCompleteness, voice: Float?) -> Double {
        switch words {
        case .incomplete:
            return hesitation
        case .complete:
            if let voice, voice < threshold { return fallback }
            return completeWords
        case .unknown:
            guard let voice else { return fallback }
            return voice >= threshold ? finishedVoice : unfinishedVoice
        }
    }

    public func shouldEnd(quietSeconds: Double, words: TurnCompleteness, voice: Float?) -> Bool {
        quietSeconds >= requiredSilence(words: words, voice: voice)
    }
}
