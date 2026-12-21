import Foundation
import FridayCore
import FridayIntelligence

/// The work Friday is doing for the voice conversation, and how a new turn relates to it.
///
/// A conversation is not one request at a time: the person corrects a search while it runs ("no, mejor desde
/// Heathrow"), asks how it is going, cancels one of two things ("olvida lo de los hoteles"), or asks something else in
/// the meantime ("mientras, dime cuánto son 850 francos en euros"). These rules decide, from the words, which of those a
/// turn is. They are deliberately conservative: when in doubt a turn is a new request, which is what Friday did before.
enum ConversationTasks {
    /// A command in flight, as the rules see it.
    struct Active: Sendable, Equatable {
        var id: UUID
        var text: String
        var startedAt: Date
        /// A web task or anything that has been working for a while: a new request runs next to it instead of
        /// replacing it.
        var isLong: Bool
        /// The step it is on, when the planner said ("Buscando en la web").
        var step: String?
    }

    enum Relation: Equatable {
        /// A new request. It runs next to long work and replaces short work, as before.
        case independent
        /// Changes the request of this task: the task is cancelled and run again with the correction.
        case correction(UUID)
        /// "Olvídalo", "cancela lo de los hoteles": cancels this task only.
        case cancel(UUID)
        /// "¿Cómo va?": answered from what the task is doing; nothing is cancelled.
        case status(UUID)
    }

    /// How `text` relates to the tasks in flight (most recent last). Nil-equivalent `.independent` when nothing runs.
    static func relation(of text: String, to tasks: [Active]) -> Relation {
        guard let latest = tasks.last else { return .independent }
        let key = Assistant.phraseKey(UtteranceNormalizer.normalize(text).text.isEmpty ? text : UtteranceNormalizer.normalize(text).text)
        guard !key.isEmpty else { return .independent }
        if statusPhrases.contains(key) || statusPhrases.contains(where: { key.hasPrefix($0 + " ") }) { return .status(latest.id) }
        if let target = cancelTarget(key, in: tasks) { return .cancel(target) }
        if isCorrection(key) { return .correction(latest.id) }
        return .independent
    }

    // MARK: Status

    static let statusPhrases: Set<String> = [
        "como va", "como vas", "como lo llevas", "ya esta", "ya lo tienes", "ya has terminado", "has terminado", "que estas haciendo",
        "que haces", "cuanto te falta", "te falta mucho", "como va eso", "como va la busqueda", "sigues", "sigues con ello",
        "how is it going", "hows it going", "how's it going", "are you done", "are you done yet", "what are you doing",
        "any progress", "how long", "how much longer", "is it done", "still working", "are you still working",
    ]

    /// What Friday says about a task that is still running: only what is known (its request, the step it is on, how
    /// long it has run), never a guess about results.
    static func statusReply(for task: Active, now: Date = Date(), language: Language) -> String {
        let seconds = max(1, Int(now.timeIntervalSince(task.startedAt)))
        let elapsed = seconds < 60
            ? language.pick("\(seconds) seconds", "\(seconds) segundos")
            : language.pick("\(seconds / 60) min", "\(seconds / 60) min")
        let request = shortened(task.text)
        if let step = task.step, !step.isEmpty {
            return language.pick("Still on it: \(step), for \(elapsed) so far (\(request)).",
                                 "Sigo con ello: \(step), llevo \(elapsed) (\(request)).")
        }
        return language.pick("Still working on \"\(request)\", for \(elapsed) so far.",
                             "Sigo con «\(request)», llevo \(elapsed).")
    }

    // MARK: Cancel by reference

    static let cancelVerbs: Set<String> = [
        "olvida", "olvidalo", "olvidala", "olvidate", "cancela", "cancelalo", "cancelala", "deja", "dejalo", "dejala", "para", "anula",
        "forget", "cancel", "drop", "stop", "never", "nevermind", "abort", "scrap",
    ]
    /// Words that only point ("lo de", "la búsqueda de", "that"): not what the task is about.
    static let pointerWords: Set<String> = [
        "lo", "la", "el", "los", "las", "de", "del", "eso", "esto", "esa", "ese", "que", "busqueda", "tarea", "cosa", "mejor", "ya",
        "no", "mind", "it", "that", "the", "about", "search", "task", "thing", "with", "of", "please", "por", "favor", "jarvis",
        "y", "and", "pero", "but", "tambien", "also", "otra", "other", "ahora", "now",
    ]

    /// The task "olvídalo" / "cancela lo de los hoteles" refers to: the one whose request shares the named words, or the
    /// most recent one for a bare "olvídalo". Nil when the words are not a cancellation.
    static func cancelTarget(_ key: String, in tasks: [Active]) -> UUID? {
        let words = key.split(separator: " ").map(String.init)
        guard let first = words.first, cancelVerbs.contains(first) || key.hasPrefix("never mind") || key.hasPrefix("no lo hagas") else { return nil }
        // "Para" alone is a stop of everything, not a cancel by reference; "para de hablar" neither.
        if first == "para", words.count == 1 || words.contains("hablar") || words.contains("talking") { return nil }
        if first == "stop", words.count == 1 || words.contains("talking") { return nil }
        if first == "deja", words.dropFirst().first == "de" { return nil }   // "deja de hablar"
        let named = words.dropFirst().filter { !pointerWords.contains($0) && !cancelVerbs.contains($0) && $0.count > 2 }
        guard !named.isEmpty else { return tasks.last?.id }
        let scored = tasks.map { task -> (UUID, Int) in
            let taskWords = Set(Assistant.phraseKey(task.text).split(separator: " ").map { stem(String($0)) })
            return (task.id, named.filter { taskWords.contains(stem($0)) }.count)
        }
        if let best = scored.max(by: { $0.1 < $1.1 }), best.1 > 0 { return best.0 }
        return tasks.last?.id
    }

    /// Whether the words cancel one task ("olvídalo", "cancela lo de los hoteles") rather than stop Friday ("para").
    static func isCancelByReference(_ text: String) -> Bool {
        let probe = Active(id: UUID(), text: "", startedAt: Date(), isLong: false, step: nil)
        return cancelTarget(Assistant.phraseKey(text), in: [probe]) != nil
    }

    /// A crude stem, enough to match "hoteles" with "hotel" and "vuelos" with "vuelo".
    static func stem(_ word: String) -> String {
        var word = word
        for suffix in ["es", "s"] where word.count > 4 && word.hasSuffix(suffix) {
            word.removeLast(suffix.count)
            break
        }
        return word
    }

    // MARK: Corrections

    /// "No, mejor desde Heathrow", "que sean directos", "me refería a mañana", "actually make it Madrid": the words of
    /// a change to what was just asked, rather than a new request.
    static func isCorrection(_ key: String) -> Bool {
        let openers = [
            "no ", "mejor ", "en realidad", "me referia", "quise decir", "que sean", "que sea", "y que sean", "y que sea", "pero que",
            "pero mejor", "solo ", "solamente ", "sin ", "cambia", "cambialo", "espera mejor", "espera no", "perdon ", "perdona ",
            "desde ", "para el ", "para la ", "a partir de",
            "actually", "instead", "make it", "i meant", "i mean ", "rather", "only ", "no wait", "wait no", "sorry i meant",
            "change it", "from ", "without ",
        ]
        return openers.contains { key.hasPrefix($0) || key == $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The request run again after a correction: the original and the correction together, so the planner (which does
    /// not keep cancelled turns in its context) reads one request.
    static func merged(original: String, correction: String, language: Language) -> String {
        language.pick("\(original) — correction: \(correction)", "\(original) — corrección: \(correction)")
    }

    // MARK: Two requests in one breath

    /// "Busca tres hoteles en Zúrich. Mientras haces eso, dime cuánto son 850 francos en euros": two requests, the first
    /// to run in the background and the second at once. Nil when the text is one request.
    static func splitConcurrent(_ text: String) -> (background: String, now: String)? {
        let markers = [
            "mientras haces eso", "mientras lo haces", "mientras tanto", "y mientras", "mientras buscas", "mientras esperas",
            "while you do that", "while you're doing that", "while you are doing that", "while you're at it", "in the meantime",
            "meanwhile", "and while you",
        ]
        let lower = text.lowercased()
        for marker in markers {
            guard let range = lower.range(of: marker) else { continue }
            let headEnd = text.index(text.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: range.lowerBound))
            let tailStart = text.index(text.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: range.upperBound))
            let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            let head = String(text[..<headEnd]).trimmingCharacters(in: trim)
            let tail = String(text[tailStart...]).trimmingCharacters(in: trim)
            guard head.split(separator: " ").count >= 2, tail.split(separator: " ").count >= 2 else { return nil }
            return (head, tail)
        }
        return nil
    }

    static func shortened(_ text: String, limit: Int = 60) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}

/// A continuation that is resumed exactly once, by whichever comes first: the value, or a cancellation (nil). The
/// value may arrive before the continuation is installed.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var early: T?
    private var done = false

    func install(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        if done, let early {
            lock.unlock()
            continuation.resume(returning: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ value: T) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
        } else {
            early = value
            lock.unlock()
        }
    }
}
