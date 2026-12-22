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
        /// The second stage's score at every step it was asked about (nil elsewhere, and always without a second stage).
        var verdicts: [Float?] = []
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
                                       hardNegatives: hardNegatives, secondStage: environment.secondStage ? located.secondStage : nil,
                                       progress: progress)
            },
            install: { report in
                guard report.isImprovement, !report.payload.isEmpty else { throw VoiceTrainingError.failed("There is nothing worth keeping from that calibration.") }
                return VoiceProfileChange(keptPrevious: try ProfileFile.write(report.payload, to: file))
            },
            revert: { change in try ProfileFile.revert(file, restoring: change.keptPrevious) },
            currentProfile: { ProfileFile.describe(file) },
            removeProfile: { try ProfileFile.setAside(file).map { VoiceProfileChange(keptPrevious: $0) } },
            lessonStyle: .compact,
            setSpeakerCheck: { on in try ProfileFile.setSpeakerCheck(on, in: file) },
            deleteAllProfiles: { try ProfileFile.deleteAll(file) }
        )
    }

    static func learn(
        recordings: VoiceRecordings, files: NeuralWakeWordEngine.Files, threshold: Float, parameters: Parameters,
        hardNegatives: [[Float]], secondStage: NeuralWakeWordEngine.SecondStage? = nil,
        progress: @escaping @Sendable (VoiceTrainingProgress) -> Void
    ) async throws -> VoiceTrainingReport {
        let utterances = recordings.utterances.map(\.samples).filter { $0.count >= VoiceRecordings.sampleRate / 4 }
        guard utterances.count >= parameters.minimumUtterances else {
            return VoiceTrainingReport(verdict: .notEnoughSpeech(reason: "Only \(utterances.count) recordings could be used; at least \(parameters.minimumUtterances) are needed."))
        }
        progress(VoiceTrainingProgress(message: "Listening to your recordings…", fraction: 0.05))
        let analyser = try Analyser(files: files, secondStage: secondStage)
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
        let outcome = evaluate(analyses: analyses, talk: talk, hardNegatives: hardNegatives, threshold: threshold, parameters: parameters,
                               secondStage: secondStage)
        progress(VoiceTrainingProgress(message: "Done", fraction: 1))
        return outcome
    }

    /// The decision, separated from the networks so it can be tested with made-up embeddings.
    static func evaluate(analyses: [Analysis], talk: [Analysis], hardNegatives: [[Float]], threshold: Float, parameters: Parameters,
                         secondStage: NeuralWakeWordEngine.SecondStage? = nil) -> VoiceTrainingReport {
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
        var heardBefore = 0, heardAfter = 0, heardOwnerOnly = 0
        for (index, analysis) in analyses.enumerated() {
            let fold = index % folds
            let training = analyses.enumerated().filter { $0.offset % folds != fold }.compactMap { template(from: $0.element, length: length) }
            let verifier = PersonalVerifier(templates: training, length: length, similarityThreshold: similarityThreshold, weight: parameters.weight, scoreFloor: parameters.scoreFloor)
            if heard(analysis, by: nil, threshold: threshold, patience: parameters.patience, secondStage: secondStage) { heardBefore += 1 }
            if heard(analysis, by: verifier, threshold: threshold, patience: parameters.patience, secondStage: secondStage) { heardAfter += 1 }
            // The optional speaker check: would the person's own held-out word still pass when only their voice may wake it?
            var ownerOnly = verifier
            ownerOnly.ownerOnly = true
            if heard(analysis, by: ownerOnly, threshold: threshold, patience: parameters.patience, secondStage: secondStage) { heardOwnerOnly += 1 }
        }
        // False alarms: the person's own talk with every template in force.
        let full = PersonalVerifier(templates: templates, length: length, similarityThreshold: similarityThreshold, weight: parameters.weight, scoreFloor: parameters.scoreFloor)
        let falseAlarms = talk.filter { heard($0, by: full, threshold: threshold, patience: parameters.patience, secondStage: secondStage) }.count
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
        var kept = full
        kept.measured = .init(heardByBase: heardBefore, heardWithProfile: heardAfter, recordings: analyses.count,
                              falseAlarms: falseAlarms + lookalikeAlarms, date: Date(), heardWithSpeakerCheck: heardOwnerOnly)
        let payload = (try? JSONEncoder().encode(kept)) ?? Data()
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
    /// reaches the threshold, and — with a second stage — a verdict the verifier does not veto (the person's own word,
    /// matched by the profile, is not second-guessed), as the engine itself decides.
    static func heard(_ analysis: Analysis, by verifier: PersonalVerifier?, threshold: Float, patience: Int = 1,
                      secondStage: NeuralWakeWordEngine.SecondStage? = nil) -> Bool {
        let needed = (verifier?.length ?? 0) + 1
        guard analysis.embeddings.count >= needed else { return false }
        var run = 0
        for end in needed...analysis.embeddings.count {
            var score = analysis.scores[end - 1]
            var ownWord = false
            // As the engine: the profile's combined score (which, with the speaker check, also rejects other voices).
            // Below both the floor and the threshold nothing it does can make the step count.
            if let verifier, score >= min(verifier.scoreFloor, threshold) {
                let similarity = verifier.similarity(window(analysis, endingAt: end, length: needed))
                ownWord = verifier.weight > 0 && similarity > verifier.similarityThreshold
                score = verifier.combine(score: score, similarity: similarity)
            }
            run = score >= threshold ? run + 1 : 0
            guard run >= max(1, patience) else { continue }
            if let secondStage, !ownWord, end - 1 < analysis.verdicts.count, let verdict = analysis.verdicts[end - 1], verdict < secondStage.threshold {
                continue   // vetoed; the next step is checked again
            }
            return true
        }
        return false
    }

    /// Runs the engine's networks over a recording, as the engine would hear it in a quiet room.
    final class Analyser {
        let features: StreamingFeatures
        let classifiers: [OnnxSession]
        let verifier: OnnxSession?
        let secondStage: NeuralWakeWordEngine.SecondStage?

        init(files: NeuralWakeWordEngine.Files, secondStage: NeuralWakeWordEngine.SecondStage? = nil) throws {
            do {
                _ = try OnnxRuntime.load(from: files.runtime)
                let mel = try OnnxSession(model: files.melspectrogram)
                let embedding = try OnnxSession(model: files.embedding)
                var sessions: [OnnxSession] = []
                for url in files.classifiers { sessions.append(try OnnxSession(model: url)) }
                classifiers = sessions
                if let secondStage, let url = files.verifier {
                    verifier = try OnnxSession(model: url)
                    self.secondStage = secondStage
                } else {
                    verifier = nil
                    self.secondStage = nil
                }
                features = StreamingFeatures(mel: mel, embedding: embedding, windowLength: 16, melFramesKept: self.secondStage?.frames ?? 0)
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
            var verdicts: [Float?] = []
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
                    // The verifier only matters where the first stage could accept: ask it there (≈1 ms each).
                    var verdict: Float?
                    if let verifier, let stage = secondStage, score >= 0.05, let tail = stream.melTail(frames: stage.frames) {
                        let input = Array(tail)
                        verdict = try input.withUnsafeBufferPointer { (input) throws(WakeWordError) -> Float in
                            try output.withUnsafeMutableBufferPointer { (out) throws(WakeWordError) -> Float in
                                _ = try verifier.run(input, shape: [1, Int64(stage.frames), Int64(StreamingFeatures.melBands)], into: out)
                                return out[0]
                            }
                        }
                    }
                    verdicts.append(verdict)
                } catch {
                    throw VoiceTrainingError.failed(error.errorDescription ?? "The recording could not be analysed.")
                }
            }
            let best = scores.indices.max { scores[$0] < scores[$1] } ?? 0
            return Analysis(maxScore: scores.max() ?? 0, bestStep: best, embeddings: embeddings, scores: scores, verdicts: verdicts)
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
        var summary = "Your voice: \(verifier.templates.count) recordings of the name" + (verifier.ownerOnly ? " (only your voice wakes Friday)" : "")
        if let measured = verifier.measured {
            summary += ". Measured when it was made: \(measured.heardWithProfile) of \(measured.recordings) held-out recordings heard (base model: \(measured.heardByBase)), \(measured.falseAlarms) false alarms in your reading"
            if let owner = measured.heardWithSpeakerCheck { summary += "; with the speaker check on: \(owner) of \(measured.recordings)" }
        }
        return VoiceProfile(summary: summary, learnedAt: date, speakerCheck: verifier.ownerOnly)
    }

    /// Removes the profile and the ones set aside next to it (`personal.previous*.json`); returns how many went.
    static func deleteAll(_ file: URL) throws -> Int {
        let folder = file.deletingLastPathComponent()
        let base = file.deletingPathExtension().lastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var removed = 0
        for name in names where name == file.lastPathComponent || (name.hasPrefix("\(base).previous") && name.hasSuffix(".json")) {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            removed += 1
        }
        return removed
    }

    /// Turns the speaker check on or off in the installed profile (rewritten atomically; the rest is unchanged).
    static func setSpeakerCheck(_ on: Bool, in file: URL) throws {
        let data = try Data(contentsOf: file)
        var verifier = try JSONDecoder().decode(PersonalVerifier.self, from: data)
        verifier.ownerOnly = on
        try JSONEncoder().encode(verifier).write(to: file, options: .atomic)
    }
}
