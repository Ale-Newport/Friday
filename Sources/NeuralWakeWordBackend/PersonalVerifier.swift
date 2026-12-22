import Foundation

/// How the person says "Jarvis", learned from a few recordings: the speech embeddings of each recorded wake word are kept
/// as templates, and every step is compared with them. A step that sounds like the person's own "Jarvis" gets a higher
/// effective score, so their pronunciation is heard even where the general model is unsure — without locking Friday to
/// one voice (anyone's clear "Jarvis" still passes on the general score alone).
///
/// The templates are numbers, not audio: they cannot be played back. See docs/VOICE_PERSONALIZATION.md.
public struct PersonalVerifier: Sendable, Equatable, Codable {
    /// Each template: `length × 96` values, the embeddings of one recorded wake word ending at its last step, oldest first.
    public var templates: [[Float]]
    /// Steps compared (the end of the classifier window).
    public var length: Int
    /// Similarity (mean cosine, 0…1) at which a step counts as the person's word.
    public var similarityThreshold: Float
    /// How far a full match raises the effective score; 0 disables the personal path.
    public var weight: Float
    /// Below this general score a step is never promoted, however similar (keeps look-alikes and other sounds out).
    public var scoreFloor: Float
    /// Owner-only mode: the person's word is *required* (other voices are not accepted). Off by default.
    public var ownerOnly: Bool
    /// What the calibration measured when this profile was made, to compare it with the base model later (absent in
    /// profiles written before December 2026).
    public var measured: Measured?

    public struct Measured: Sendable, Equatable, Codable {
        /// Held-out recordings of the name heard by the base model alone, and with this profile.
        public var heardByBase: Int
        public var heardWithProfile: Int
        public var recordings: Int
        /// Detections in the person's ordinary reading and look-alike words, with this profile (0 for a kept profile).
        public var falseAlarms: Int
        public var date: Date
        /// Held-out recordings still heard with the speaker check on (only the person's voice wakes Friday).
        public var heardWithSpeakerCheck: Int?
    }

    public init(templates: [[Float]], length: Int, similarityThreshold: Float, weight: Float, scoreFloor: Float, ownerOnly: Bool = false) {
        self.templates = templates
        self.length = length
        self.similarityThreshold = similarityThreshold
        self.weight = weight
        self.scoreFloor = scoreFloor
        self.ownerOnly = ownerOnly
    }

    static let embeddingSize = 96

    /// The best match of the window's last `length` steps with any template, allowing the word to sit one step earlier
    /// or later. Mean cosine similarity of aligned embeddings, in 0…1 (negative similarities count as 0).
    public func similarity(_ window: [Float]) -> Float {
        let size = Self.embeddingSize
        let steps = window.count / size
        guard steps >= length + 1, !templates.isEmpty else { return 0 }
        var best: Float = 0
        for shift in 0...1 {
            let end = steps - shift
            let start = end - length
            guard start >= 0 else { continue }
            for template in templates where template.count == length * size {
                var total: Float = 0
                for step in 0..<length {
                    total += Self.cosine(window, (start + step) * size, template, step * size, size)
                }
                best = max(best, total / Float(length))
            }
        }
        return max(0, best)
    }

    /// The score the threshold is compared with.
    public func combine(score: Float, similarity: Float) -> Float {
        // Owner-only refuses any voice but the person's; the person's own word is still promoted as usual (otherwise
        // turning the check on would lose exactly the recordings the profile was made to hear).
        if ownerOnly, similarity < similarityThreshold { return min(score, 0) }
        guard weight > 0, score >= scoreFloor, similarity > similarityThreshold else { return score }
        let excess = min(1, (similarity - similarityThreshold) / max(1e-3, 1 - similarityThreshold))
        return min(1, score + weight * excess)
    }

    static func cosine(_ a: [Float], _ aStart: Int, _ b: [Float], _ bStart: Int, _ count: Int) -> Float {
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for index in 0..<count {
            let x = a[aStart + index], y = b[bStart + index]
            dot += x * y
            na += x * x
            nb += y * y
        }
        let denominator = (na * nb).squareRoot()
        return denominator > 0 ? dot / denominator : 0
    }
}
