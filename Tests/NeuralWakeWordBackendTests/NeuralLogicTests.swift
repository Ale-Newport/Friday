import Foundation
import Testing
import WakeWordKit
@testable import NeuralWakeWordBackend

/// The neural engine's decisions that need no model: the sensitivity mapping, the personal verifier, the calibration's
/// verdict, and the profile file.
@Suite struct NeuralTuningTests {
    @Test func sensitivityMovesTheThresholdMonotonically() {
        let tuning = NeuralWakeWordTuning(thresholdAtZero: 0.9, thresholdAtMiddle: 0.5, thresholdAtOne: 0.2)
        #expect(abs(tuning.threshold(forSensitivity: 0) - 0.9) < 1e-5)
        #expect(abs(tuning.threshold(forSensitivity: 0.5) - 0.5) < 1e-5)
        #expect(abs(tuning.threshold(forSensitivity: 1) - 0.2) < 1e-5)
        var previous: Float = 1
        for step in 0...20 {
            let value = tuning.threshold(forSensitivity: Float(step) / 20)
            #expect(value <= previous, "more sensitivity must never need a higher score")
            previous = value
        }
        // Nonsense in, the middle out.
        #expect(abs(tuning.threshold(forSensitivity: .nan) - 0.5) < 1e-5)
        #expect(abs(tuning.threshold(forSensitivity: 7) - 0.2) < 1e-5)
    }
}

@Suite struct PersonalVerifierTests {
    static func embedding(_ seed: Int) -> [Float] {
        var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1
        return (0..<96).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: state >> 11) % 1000) / 1000
        }
    }

    /// A 16-step window whose last `word.count` steps are `word`, the rest noise-like.
    static func window(ending word: [[Float]], filler: Int = 500) -> [Float] {
        let padding = (0..<(16 - word.count)).map { embedding(filler + $0) }
        return (padding + word).flatMap { $0 }
    }

    let word = (0..<10).map { PersonalVerifierTests.embedding(100 + $0) }

    @Test func theSameWordIsFullySimilarAndAnotherIsNot() {
        let verifier = PersonalVerifier(templates: [word.flatMap { $0 }], length: 10, similarityThreshold: 0.8, weight: 0.6, scoreFloor: 0.02)
        #expect(verifier.similarity(Self.window(ending: word)) > 0.999)
        // Shifted by one step (the word ended one step earlier): still found.
        let shifted = Self.window(ending: word + [Self.embedding(9_999)])
        #expect(verifier.similarity(shifted) > 0.999)
        let other = (0..<10).map { Self.embedding(7_000 + $0 * 13) }
        #expect(verifier.similarity(Self.window(ending: other)) < verifier.similarity(Self.window(ending: word)))
    }

    @Test func combineRaisesOnlyAboveTheFloorAndTheSimilarityThreshold() {
        let verifier = PersonalVerifier(templates: [word.flatMap { $0 }], length: 10, similarityThreshold: 0.8, weight: 0.6, scoreFloor: 0.05)
        #expect(verifier.combine(score: 0.3, similarity: 1.0) > 0.85)          // a full match: +0.6
        #expect(verifier.combine(score: 0.3, similarity: 0.8) == 0.3)          // at the threshold: nothing
        #expect(verifier.combine(score: 0.01, similarity: 1.0) == 0.01)        // below the floor: never promoted
        #expect(verifier.combine(score: 0.9, similarity: 1.0) <= 1)            // never above 1
        let off = PersonalVerifier(templates: [word.flatMap { $0 }], length: 10, similarityThreshold: 0.8, weight: 0, scoreFloor: 0.05)
        #expect(off.combine(score: 0.3, similarity: 1.0) == 0.3)
    }

    @Test func ownerOnlyRequiresThePersonsWord() {
        var verifier = PersonalVerifier(templates: [word.flatMap { $0 }], length: 10, similarityThreshold: 0.8, weight: 0.6, scoreFloor: 0.05)
        verifier.ownerOnly = true
        #expect(verifier.combine(score: 0.95, similarity: 0.5) == 0)          // someone else's clear "Jarvis": refused
        #expect(verifier.combine(score: 0.95, similarity: 0.9) == 0.95)       // the owner's: accepted as is
    }

    @Test func profilesRoundTripThroughJSON() throws {
        let verifier = PersonalVerifier(templates: [word.flatMap { $0 }], length: 10, similarityThreshold: 0.83, weight: 0.6, scoreFloor: 0.02)
        let decoded = try JSONDecoder().decode(PersonalVerifier.self, from: JSONEncoder().encode(verifier))
        #expect(decoded == verifier)
    }
}

@Suite struct CalibrationVerdictTests {
    typealias Analysis = NeuralVoiceTrainer.Analysis

    /// A recording as the analyser would describe it: `steps` embeddings, the person's word ending at `wordEnd`.
    static func recording(word: [[Float]], score: Float, steps: Int = 30, wordEnd: Int = 20, filler: Int) -> Analysis {
        var embeddings = (0..<steps).map { PersonalVerifierTests.embedding(filler + $0) }
        for (offset, value) in word.enumerated() { embeddings[wordEnd - word.count + 1 + offset] = value }
        var scores = [Float](repeating: 0.01, count: steps)
        scores[wordEnd] = score
        return Analysis(maxScore: score, bestStep: wordEnd, embeddings: embeddings, scores: scores)
    }

    let word = (0..<10).map { PersonalVerifierTests.embedding(100 + $0) }

    @Test func aVoiceTheModelDoubtsIsLearnedAndHeard() {
        // Ten recordings of the same word that the general model scores 0.3 (below 0.5); small variations of it.
        let recordings = (0..<10).map { index in
            Self.recording(word: word.map { $0.map { $0 + Float(index) * 0.001 } }, score: 0.3, filler: 1_000 * (index + 1))
        }
        let talk = (0..<3).map { Self.recording(word: (0..<10).map { PersonalVerifierTests.embedding(50_000 + $0 * 7) }, score: 0.05, filler: 90_000 + $0 * 100) }
        let report = NeuralVoiceTrainer.evaluate(analyses: recordings, talk: talk, hardNegatives: [], threshold: 0.5, parameters: .default)
        #expect(report.heardBefore == 0)
        #expect(report.heardAfter == 10)
        #expect(report.falseAlarms == 0)
        #expect(report.verdict == .improved)
        #expect(!report.payload.isEmpty)
    }

    @Test func aProfileThatWouldWakeOnTheirTalkIsNotKept() {
        let recordings = (0..<8).map { Self.recording(word: word, score: 0.3, filler: 1_000 * ($0 + 1)) }
        // Their ordinary talk contains the very same sounds, scored low but above the floor.
        let talk = [Self.recording(word: word, score: 0.3, filler: 70_000)]
        let report = NeuralVoiceTrainer.evaluate(analyses: recordings, talk: talk, hardNegatives: [], threshold: 0.5, parameters: .default)
        #expect(report.verdict != .improved)
        #expect(report.payload.isEmpty)
    }

    @Test func nothingIsAddedWhenEverythingIsAlreadyHeard() {
        let recordings = (0..<8).map { Self.recording(word: word, score: 0.9, filler: 1_000 * ($0 + 1)) }
        let report = NeuralVoiceTrainer.evaluate(analyses: recordings, talk: [], hardNegatives: [], threshold: 0.5, parameters: .default)
        #expect(report.heardBefore == 8)
        if case .notImproved = report.verdict {} else { Issue.record("expected notImproved, got \(report.verdict)") }
    }

    @Test func tooFewRecordingsAskForMore() {
        let recordings = (0..<3).map { Self.recording(word: word, score: 0.3, filler: 1_000 * ($0 + 1)) }
        let report = NeuralVoiceTrainer.evaluate(analyses: recordings, talk: [], hardNegatives: [], threshold: 0.5, parameters: .default)
        if case .notEnoughSpeech = report.verdict {} else { Issue.record("expected notEnoughSpeech, got \(report.verdict)") }
    }
}

@Suite struct ProfileFileTests {
    func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("friday-profile-\(UUID().uuidString)/neural-jarvis/personal.json")
    }

    @Test func installingKeepsThePreviousAndRevertingRestoresIt() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent().deletingLastPathComponent()) }
        #expect(try ProfileFile.write(Data("first".utf8), to: file) == nil)
        let kept = try ProfileFile.write(Data("second".utf8), to: file)
        #expect(kept != nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "second")
        try ProfileFile.revert(file, restoring: kept)
        #expect(try String(contentsOf: file, encoding: .utf8) == "first")
        // The one given up is set aside, never deleted.
        let siblings = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(siblings.contains { $0.contains("previous") })
    }

    @Test func removingSetsTheProfileAside() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent().deletingLastPathComponent()) }
        _ = try ProfileFile.write(Data("mine".utf8), to: file)
        let aside = try ProfileFile.setAside(file)
        #expect(aside != nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: aside!))
    }
}
