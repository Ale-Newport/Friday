import Foundation
import WakeWordKit

/// Learns how one person says "Jarvis" from a short calibration (see `VoiceLessonScript.calibration`), for the neural engine.
///
/// The recordings are run through the same networks the engine uses. Every recorded wake word gives a *template*: the
/// speech embeddings of the steps around the moment the general model scored it highest. A step whose embeddings match a
/// template closely enough gets its score raised (``PersonalVerifier``); the similarity needed is set *above* anything
/// in the person's own ordinary talk and in a bank of look-alike words ("Javier", "ya había", "Travis"…), so their talk
/// does not start waking Friday. Whether it helps is measured, not assumed: the recordings are split into folds, each
/// fold is checked with templates from the others only, and the result is installed only if it hears more of the
/// held-out recordings than the general model alone, with no false alarm on the person's talk.
///
/// Only numbers are kept (the templates); the audio is never written anywhere.
enum NeuralVoiceTrainer {
    struct Parameters: Codable, Sendable, Equatable {
        var length = 10
        var weight: Float = 0.6
        var scoreFloor: Float = 0.02
        var margin: Float = 0.03
        var minimumThreshold: Float = 0.6
        var maximumThreshold: Float = 0.97
        var minimumUtterances = 6
        /// Consecutive steps at or above the threshold (the engine's own patience).
        var patience = 1

        static let `default` = Parameters()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Parameters()
            length = try c.decodeIfPresent(Int.self, forKey: .length) ?? d.length
            weight = try c.decodeIfPresent(Float.self, forKey: .weight) ?? d.weight
            scoreFloor = try c.decodeIfPresent(Float.self, forKey: .scoreFloor) ?? d.scoreFloor
            margin = try c.decodeIfPresent(Float.self, forKey: .margin) ?? d.margin
            minimumThreshold = try c.decodeIfPresent(Float.self, forKey: .minimumThreshold) ?? d.minimumThreshold
            maximumThreshold = try c.decodeIfPresent(Float.self, forKey: .maximumThreshold) ?? d.maximumThreshold
            minimumUtterances = try c.decodeIfPresent(Int.self, forKey: .minimumUtterances) ?? d.minimumUtterances
            patience = try c.decodeIfPresent(Int.self, forKey: .patience) ?? d.patience
        }
    }

    /// One recording, as the engine heard it.
    struct Analysis {
        var maxScore: Float
        var bestStep: Int
        /// Embeddings of every step (96 each), oldest first, and the score of every step.
        var embeddings: [[Float]]
        var scores: [Float]
    }

    static func trainer(profileDirectory: URL) -> VoiceTrainer {
        let file = profileDirectory.appendingPathComponent(NeuralWakeWordBackend.FileName.personal)
        return VoiceTrainer(
            learn: { recordings, environment, progress in
                guard let located = NeuralWakeWordBackend.locate(in: environment) else {
                    throw VoiceTrainingError.unavailable("The neural wake-word models are missing. Run Scripts/fetch-neural-wakeword.sh and rebuild.")
                }
                let threshold = located.tuning.threshold(forSensitivity: environment.sensitivity)
                let hardNegatives = NeuralWakeWordBackend.hardNegativeBank(in: environment)
                var parameters = located.personalParameters
                parameters.patience = located.patience
                return try await learn(recordings: recordings, files: located.files, threshold: threshold, parameters: parameters,
                                       hardNegatives: hardNegatives, progress: progress)
            },
            install: { report in
                guard report.isImprovement, !report.payload.isEmpty else { throw VoiceTrainingError.failed("There is nothing worth keeping from that calibration.") }
                return VoiceProfileChange(keptPrevious: try ProfileFile.write(report.payload, to: file))
            },
            revert: { change in try ProfileFile.revert(file, restoring: change.keptPrevious) },
            currentProfile: { ProfileFile.describe(file) },
            removeProfile: { try ProfileFile.setAside(file).map { VoiceProfileChange(keptPrevious: $0) } },
            lessonStyle: .compact
        )
    }

    static func learn(
        recordings: VoiceRecordings, files: NeuralWakeWordEngine.Files, threshold: Float, parameters: Parameters,
        hardNegatives: [[Float]], progress: @escaping @Sendable (VoiceTrainingProgress) -> Void
    ) async throws -> VoiceTrainingReport {
        let utterances = recordings.utterances.map(\.samples).filter { $0.count >= VoiceRecordings.sampleRate / 4 }
        guard utterances.count >= parameters.minimumUtterances else {
            return VoiceTrainingReport(verdict: .notEnoughSpeech(reason: "Only \(utterances.count) recordings could be used; at least \(parameters.minimumUtterances) are needed."))
        }
        progress(VoiceTrainingProgress(message: "Listening to your recordings…", fraction: 0.05))
        let analyser = try Analyser(files: files)
        var analyses: [Analysis] = []
        for (index, samples) in utterances.enumerated() {
            try Task.checkCancellation()
            analyses.append(try analyser.analyse(samples))
            progress(VoiceTrainingProgress(message: "Listening to your recordings…", fraction: 0.05 + 0.55 * Double(index + 1) / Double(utterances.count)))
        }
        var talk: [Analysis] = []
        for samples in recordings.ordinaryTalk where samples.count >= VoiceRecordings.sampleRate {
            try Task.checkCancellation()
            talk.append(try analyser.analyse(samples))
        }
        progress(VoiceTrainingProgress(message: "Checking what it learned…", fraction: 0.7))
        let outcome = evaluate(analyses: analyses, talk: talk, hardNegatives: hardNegatives, threshold: threshold, parameters: parameters)
        progress(VoiceTrainingProgress(message: "Done", fraction: 1))
        return outcome
    }

    /// The decision, separated from the networks so it can be tested with made-up embeddings.
    static func evaluate(analyses: [Analysis], talk: [Analysis], hardNegatives: [[Float]], threshold: Float, parameters: Parameters) -> VoiceTrainingReport {
        let length = parameters.length
        let templates = analyses.compactMap { template(from: $0, length: length) }
        guard templates.count >= parameters.minimumUtterances else {
            return VoiceTrainingReport(verdict: .notEnoughSpeech(reason: "The name could not be found clearly enough in the recordings."))
        }
        // The similarity the person's own talk (and the look-alike bank) reaches, against all templates.
        let probe = PersonalVerifier(templates: templates, length: length, similarityThreshold: 0, weight: 1, scoreFloor: 0)
        var negativeSimilarity: Float = 0
        var talkSteps = 0
        for analysis in talk {
            for end in stride(from: length + 1, through: analysis.embeddings.count, by: 1) where analysis.scores[end - 1] >= parameters.scoreFloor {
                negativeSimilarity = max(negativeSimilarity, probe.similarity(window(analysis, endingAt: end, length: length + 1)))
                talkSteps += 1
            }
        }
        for negative in hardNegatives { negativeSimilarity = max(negativeSimilarity, probe.similarity(negative)) }
        let similarityThreshold = min(parameters.maximumThreshold, max(parameters.minimumThreshold, negativeSimilarity + parameters.margin))

        // Held-out check: k folds, templates from the other folds only.
        let folds = min(5, analyses.count)
        var heardBefore = 0, heardAfter = 0
        for (index, analysis) in analyses.enumerated() {
            let fold = index % folds
            let training = analyses.enumerated().filter { $0.offset % folds != fold }.compactMap { template(from: $0.element, length: length) }
            let verifier = PersonalVerifier(templates: training, length: length, similarityThreshold: similarityThreshold, weight: parameters.weight, scoreFloor: parameters.scoreFloor)
            if heard(analysis, by: nil, threshold: threshold, patience: parameters.patience) { heardBefore += 1 }
            if heard(analysis, by: verifier, threshold: threshold, patience: parameters.patience) { heardAfter += 1 }
        }
        // False alarms: the person's own talk with every template in force.
        let full = PersonalVerifier(templates: templates, length: length, similarityThreshold: similarityThreshold, weight: parameters.weight, scoreFloor: parameters.scoreFloor)
        let falseAlarms = talk.filter { heard($0, by: full, threshold: threshold, patience: parameters.patience) }.count
        let lookalikeAlarms = hardNegatives.filter { full.similarity($0) >= similarityThreshold }.count

        var notes = [
            String(format: "Similarity needed: %.2f (your ordinary talk and the look-alike words reach %.2f).", similarityThreshold, negativeSimilarity),
            "Held-out recordings heard: \(heardBefore) of \(analyses.count) by the general model, \(heardAfter) with your voice profile.",
        ]
        if analyses.count - heardAfter >= 2 {
            notes.append("Some recordings are still not heard: record a few more of those (quieter, from further away, or faster) and run the calibration again.")
        }
        let verdict: VoiceTrainingReport.Verdict
        if falseAlarms > 0 || lookalikeAlarms > 0 {
            verdict = .notImproved(reason: "Your profile would also react to ordinary talk, so it was not kept.")
        } else if heardAfter > heardBefore {
            verdict = .improved
        } else {
            verdict = .notImproved(reason: heardBefore == analyses.count
                ? "The general model already hears every recording; nothing to add."
                : "Your recordings did not make it hear more; nothing was changed.")
        }
        let payload = (try? JSONEncoder().encode(full)) ?? Data()
        return VoiceTrainingReport(
            verdict: verdict, heldBack: analyses.count, heardBefore: heardBefore, heardAfter: heardAfter, total: analyses.count,
            totalHeardBefore: heardBefore, totalHeardAfter: heardAfter, silenceChecks: talkSteps, falseAlarms: falseAlarms + lookalikeAlarms,
            notes: notes, payload: verdict == .improved ? payload : Data())
    }

    /// The `length` embeddings ending at the step the general model scored highest (the end of the word, as heard).
    static func template(from analysis: Analysis, length: Int) -> [Float]? {
        guard analysis.embeddings.count >= length, analysis.bestStep + 1 >= length else { return nil }
        return analysis.embeddings[(analysis.bestStep + 1 - length)...analysis.bestStep].flatMap { $0 }
    }

    static func window(_ analysis: Analysis, endingAt end: Int, length: Int) -> [Float] {
        analysis.embeddings[(end - length)..<end].flatMap { $0 }
    }

    /// Whether the engine would detect the word in this recording: `patience` consecutive steps whose (effective) score
    /// reaches the threshold, as the engine itself decides.
    static func heard(_ analysis: Analysis, by verifier: PersonalVerifier?, threshold: Float, patience: Int = 1) -> Bool {
        let needed = (verifier?.length ?? 0) + 1
        guard analysis.embeddings.count >= needed else { return false }
        var run = 0
        for end in needed...analysis.embeddings.count {
            var score = analysis.scores[end - 1]
            if let verifier, score < threshold, score >= verifier.scoreFloor {
                score = verifier.combine(score: score, similarity: verifier.similarity(window(analysis, endingAt: end, length: needed)))
            }
            run = score >= threshold ? run + 1 : 0
            if run >= max(1, patience) { return true }
        }
        return false
    }

    /// Runs the engine's networks over a recording, as the engine would hear it in a quiet room.
    final class Analyser {
        let features: StreamingFeatures
        let classifiers: [OnnxSession]

        init(files: NeuralWakeWordEngine.Files) throws {
            do {
                _ = try OnnxRuntime.load(from: files.runtime)
                let mel = try OnnxSession(model: files.melspectrogram)
                let embedding = try OnnxSession(model: files.embedding)
                var sessions: [OnnxSession] = []
                for url in files.classifiers { sessions.append(try OnnxSession(model: url)) }
                classifiers = sessions
                features = StreamingFeatures(mel: mel, embedding: embedding, windowLength: 16)
            } catch {
                throw VoiceTrainingError.unavailable(error.errorDescription ?? "The neural wake-word models could not be loaded.")
            }
        }

        func analyse(_ samples: [Float]) throws -> Analysis {
            var stream = features
            stream.reset()
            // Two seconds of a quiet room first, so the networks have their context when the word begins; and a little after.
            var seed: UInt64 = 0x9E37_79B9
            func hiss() -> Float {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return (Float(Int64(bitPattern: seed >> 11) & 0xFFFF) / 65_535 - 0.5) * 0.0006
            }
            let lead = (0..<(StreamingFeatures.step * 26)).map { _ in hiss() }
            let tail = (0..<(StreamingFeatures.step * 6)).map { _ in hiss() }
            var audio = lead + samples.map { $0 + hiss() } + tail
            audio = Array(audio.prefix(audio.count / StreamingFeatures.step * StreamingFeatures.step))
            var embeddings: [[Float]] = []
            var scores: [Float] = []
            var output = [Float](repeating: 0, count: 4)
            for start in stride(from: 0, to: audio.count, by: StreamingFeatures.step) {
                stream.append(Array(audio[start..<(start + StreamingFeatures.step)]))
                do {
                    if stream.isPrimed { try stream.advance() } else if try !stream.prime() { continue }
                    guard let window = stream.window else { continue }
                    var score: Float = 0
                    for classifier in classifiers {
                        score += try window.withUnsafeBufferPointer { (input) throws(WakeWordError) -> Float in
                            try output.withUnsafeMutableBufferPointer { (out) throws(WakeWordError) -> Float in
                                _ = try classifier.run(input, shape: [1, 16, 96], into: out)
                                return out[0]
                            }
                        }
                    }
                    score /= Float(max(1, classifiers.count))
                    embeddings.append(Array(window.suffix(StreamingFeatures.embeddingSize)))
                    scores.append(score)
                } catch {
                    throw VoiceTrainingError.failed(error.errorDescription ?? "The recording could not be analysed.")
                }
            }
            let best = scores.indices.max { scores[$0] < scores[$1] } ?? 0
            return Analysis(maxScore: scores.max() ?? 0, bestStep: best, embeddings: embeddings, scores: scores)
        }
    }
}

/// The personal profile file: written atomically, the previous one kept aside (never overwritten), revertible.
enum ProfileFile {
    static func write(_ data: Data, to file: URL) throws -> String? {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let kept = try setAside(file)
        try data.write(to: file, options: .atomic)
        return kept
    }

    /// Moves the current profile to `personal.previous.json` (or `-2`, `-3`…); returns where it went.
    static func setAside(_ file: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let base = file.deletingPathExtension().lastPathComponent
        var candidate = file.deletingLastPathComponent().appendingPathComponent("\(base).previous.json")
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = file.deletingLastPathComponent().appendingPathComponent("\(base).previous-\(number).json")
            number += 1
        }
        try FileManager.default.moveItem(at: file, to: candidate)
        return candidate.path
    }

    static func revert(_ file: URL, restoring previous: String?) throws {
        if FileManager.default.fileExists(atPath: file.path) { _ = try setAside(file) }
        if let previous, FileManager.default.fileExists(atPath: previous) {
            try FileManager.default.moveItem(at: URL(fileURLWithPath: previous), to: file)
        }
    }

    static func describe(_ file: URL) -> VoiceProfile? {
        guard let data = try? Data(contentsOf: file), let verifier = try? JSONDecoder().decode(PersonalVerifier.self, from: data) else { return nil }
        let date = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
        return VoiceProfile(summary: "Your voice: \(verifier.templates.count) recordings of the name" + (verifier.ownerOnly ? " (only your voice wakes Friday)" : ""), learnedAt: date)
    }
}
