import Foundation
import WakeWordKit

/// Wake-word detection with a small neural classifier over openWakeWord's speech embeddings, trained for how "Jarvis" and
/// "Hey Jarvis" are really said — the English word, the Spanish jota ([ˈxaɾβis]), "Yarvis", "Jarbis" — and against the
/// Spanish and English look-alikes ("Javier", "ya había", "Travis"…). See Tools/WakeWordLab and docs/WAKE_WORD_BENCHMARK.md.
///
/// Per 80 ms step: one mel run (≈0.1 ms), one embedding run (≈1 ms) and the classifier (≈0.02 ms) on one CPU thread, and
/// nothing at all while the room is quiet (``SoundGate``). The audio around a detection is kept by the pipeline as usual.
///
/// Two stages: when the classifier has accepted a moment, an optional *verifier* (``SecondStage``) looks again at the
/// last 1.5 s of the same mel frames — a finer view of the sound than the embeddings — and can veto it. It runs only at
/// those moments (a few times an hour in a talkative room), never on ordinary steps. See Tools/WakeWordLab/lab/stage2.py.
public final class NeuralWakeWordEngine: WakeWordEngine, @unchecked Sendable {
    public struct Files: Sendable, Equatable {
        public var runtime: URL
        public var melspectrogram: URL
        public var embedding: URL
        public var classifier: URL
        /// More classifiers over the same features; the score is the mean of all (an ensemble costs ~0.02 ms a step each).
        public var extraClassifiers: [URL]
        /// The second stage's network (input `[batch, frames, 32]` mel frames, output a score), used with ``Configuration/secondStage``.
        public var verifier: URL?

        public init(runtime: URL, melspectrogram: URL, embedding: URL, classifier: URL, extraClassifiers: [URL] = [], verifier: URL? = nil) {
            self.runtime = runtime
            self.melspectrogram = melspectrogram
            self.embedding = embedding
            self.classifier = classifier
            self.extraClassifiers = extraClassifiers
            self.verifier = verifier
        }

        var classifiers: [URL] { [classifier] + extraClassifiers }
    }

    /// How the verifier decides: it reads the last `frames` mel frames and vetoes a detection scored below `threshold`.
    public struct SecondStage: Sendable, Equatable {
        public var frames: Int
        public var threshold: Float

        public init(frames: Int, threshold: Float) {
            self.frames = frames
            self.threshold = threshold
        }
    }

    public struct Configuration: Sendable {
        public var files: Files
        public var sensitivity: Float
        public var tuning: NeuralWakeWordTuning
        /// Consecutive steps at or above the threshold before the word counts (1: the first).
        public var patience: Int
        /// The person's own voice, when they have recorded it (see ``PersonalVerifier``).
        public var personal: PersonalVerifier?
        /// Keep the networks idle in a quiet room.
        public var gate: Bool
        public var windowLength: Int
        public var threads: Int
        /// The verifier's settings; nil (or no ``Files/verifier``) means one stage.
        public var secondStage: SecondStage?

        public init(
            files: Files, sensitivity: Float = 0.5, tuning: NeuralWakeWordTuning = .default, patience: Int = 1,
            personal: PersonalVerifier? = nil, gate: Bool = true, windowLength: Int = 16, threads: Int = 1, secondStage: SecondStage? = nil
        ) {
            self.files = files
            self.sensitivity = sensitivity
            self.tuning = tuning
            self.patience = patience
            self.personal = personal
            self.gate = gate
            self.windowLength = windowLength
            self.threads = threads
            self.secondStage = secondStage
        }

        var usesSecondStage: Bool { files.verifier != nil && secondStage != nil }
    }

    public static let engineID = "neural-jarvis"
    public static let sampleRate = 16_000
    public let identifier = NeuralWakeWordEngine.engineID
    public let audioRequirements = AudioRequirements(sampleRate: 16_000, frameLength: StreamingFeatures.step)

    /// What the last processed step looked like (diagnostics, the calibration screen's meter, tests).
    public struct Reading: Sendable, Equatable {
        public var score: Float
        public var personal: Float?
        public var threshold: Float
        public var gateOpen: Bool
        /// The verifier's score, on the steps where it ran (the classifier had accepted the moment).
        public var verifier: Float? = nil
    }

    /// How often the second stage ran and how often it vetoed the first (diagnostics; since the engine was built).
    public struct SecondStageCounts: Sendable, Equatable {
        public var verified = 0
        public var vetoed = 0
        /// Detections accepted without the verifier because they matched the person's own recorded "Jarvis".
        public var personalBypass = 0
    }

    private enum Lifecycle { case created, ready, shutDown }

    private struct State {
        var lifecycle = Lifecycle.created
        var features: StreamingFeatures?
        var classifiers: [OnnxSession] = []
        var threshold: Float
        var gate = SoundGate()
        var above = 0
        var refractory = 0
        var reading = Reading(score: 0, personal: nil, threshold: 0, gateOpen: false)
        var stepsFed = 0
        var stepsSkipped = 0
        var classifierInput: [Float] = []
        var classifierOutput: [Float] = [0, 0, 0, 0]
        var verifier: OnnxSession?
        var verifierInput: [Float] = []
        var verifierOutput: [Float] = [0, 0, 0, 0]
        var secondStage = SecondStageCounts()
    }

    let configuration: Configuration
    private let state: Protected<State>

    public init(configuration: Configuration) {
        self.configuration = configuration
        self.state = Protected(State(threshold: configuration.tuning.threshold(forSensitivity: configuration.sensitivity)))
    }

    deinit { release() }

    public func initialize() async throws(WakeWordError) {
        switch state.withLock({ $0.lifecycle }) {
        case .shutDown: throw .shutDown
        case .ready: return
        case .created: break
        }
        let files = configuration.files
        let verifierURL = configuration.usesSecondStage ? files.verifier : nil
        for url in [files.runtime, files.melspectrogram, files.embedding] + files.classifiers + (verifierURL.map { [$0] } ?? [])
        where !FileManager.default.fileExists(atPath: url.path) {
            throw .engineUnavailable("missing \(url.lastPathComponent)")
        }
        let configuration = self.configuration
        // Loading three networks: off the cooperative pool.
        let outcome: Result<(StreamingFeatures, [OnnxSession], OnnxSession?), WakeWordError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(WakeWordError) {
                    _ = try OnnxRuntime.load(from: files.runtime)
                    let mel = try OnnxSession(model: files.melspectrogram, threads: configuration.threads)
                    let embedding = try OnnxSession(model: files.embedding, threads: configuration.threads)
                    var classifiers: [OnnxSession] = []
                    for url in files.classifiers {
                        let classifier = try OnnxSession(model: url, threads: configuration.threads)
                        let shape = classifier.inputShape
                        guard shape.count == 3, shape[1] == Int64(configuration.windowLength), shape[2] == Int64(StreamingFeatures.embeddingSize) else {
                            throw WakeWordError.invalidConfiguration("\(url.lastPathComponent) expects \(shape), not [batch, \(configuration.windowLength), 96]")
                        }
                        classifiers.append(classifier)
                    }
                    var verifier: OnnxSession?
                    if let verifierURL, let stage = configuration.secondStage {
                        let session = try OnnxSession(model: verifierURL, threads: configuration.threads)
                        let shape = session.inputShape
                        guard shape.count == 3, shape[1] == Int64(stage.frames), shape[2] == Int64(StreamingFeatures.melBands) else {
                            throw WakeWordError.invalidConfiguration("\(verifierURL.lastPathComponent) expects \(shape), not [batch, \(stage.frames), 32]")
                        }
                        verifier = session
                    }
                    let features = StreamingFeatures(mel: mel, embedding: embedding, windowLength: configuration.windowLength,
                                                     melFramesKept: verifier == nil ? 0 : configuration.secondStage?.frames ?? 0)
                    continuation.resume(returning: .success((features, classifiers, verifier)))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        let (features, classifiers, verifier) = try outcome.get()
        let installed = state.withLock { state -> Bool in
            guard state.lifecycle == .created else { return false }
            state.features = features
            state.classifiers = classifiers
            state.verifier = verifier
            state.verifierInput = [Float](repeating: 0, count: (configuration.secondStage?.frames ?? 0) * StreamingFeatures.melBands)
            state.classifierInput = [Float](repeating: 0, count: configuration.windowLength * StreamingFeatures.embeddingSize)
            state.lifecycle = .ready
            return true
        }
        if !installed, state.withLock({ $0.lifecycle }) == .shutDown { throw .shutDown }
    }

    public func processAudio(_ frame: AudioFrame) throws(WakeWordError) -> DetectionResult? {
        try state.withLock { (state) throws(WakeWordError) -> DetectionResult? in
            switch state.lifecycle {
            case .created: throw .notInitialized
            case .shutDown: throw .shutDown
            case .ready: break
            }
            guard var features = state.features, !state.classifiers.isEmpty else { throw .notInitialized }
            guard frame.samples.count == StreamingFeatures.step else {
                throw .invalidFrame(expected: StreamingFeatures.step, actual: frame.samples.count)
            }
            guard frame.sampleRate == Self.sampleRate else { throw .invalidConfiguration("frame sample rate \(frame.sampleRate) ≠ 16000") }
            defer { state.features = features }
            let level = frame.samples.withUnsafeBufferPointer { AudioLevel.measure($0) }
            // NaN, infinity or absurd values (a driver glitch) are not audio: forget everything and start again.
            guard level.rmsDecibels.isFinite, level.peak <= 16 else {
                features.reset()
                state.above = 0
                state.stepsSkipped += 1
                return nil
            }
            features.append(frame.samples)
            if state.refractory > 0 { state.refractory -= 1 }
            let open = configuration.gate ? state.gate.update(levelDecibels: level.rmsDecibels) : true
            state.reading.gateOpen = open
            guard open else {
                if features.isPrimed { features.invalidate() }
                state.above = 0
                state.stepsSkipped += 1
                return nil
            }
            if features.isPrimed {
                try features.advance()
            } else if try !features.prime() {
                state.stepsSkipped += 1
                return nil   // not yet enough audio since the stream began
            }
            state.stepsFed += 1
            guard let window = features.window else { return nil }
            var score: Float = 0
            for classifier in state.classifiers {
                score += try Self.classify(window, classifier: classifier, length: configuration.windowLength, output: &state.classifierOutput)
            }
            score /= Float(state.classifiers.count)
            var personal: Float?
            var effective = score
            var ownWord = false
            if let verifier = configuration.personal {
                let similarity = verifier.similarity(window)
                personal = similarity
                effective = verifier.combine(score: score, similarity: similarity)
                ownWord = verifier.weight > 0 && similarity > verifier.similarityThreshold
            }
            state.reading = Reading(score: score, personal: personal, threshold: state.threshold, gateOpen: open)
            if effective >= state.threshold { state.above += 1 } else { state.above = 0 }
            guard state.above >= max(1, configuration.patience), state.refractory == 0 else { return nil }
            // Second stage. A veto changes nothing else: the next step, if still accepted, is checked again (the word
            // may sit better in the next window). The person's own recorded word is not second-guessed.
            if let session = state.verifier, let stage = configuration.secondStage {
                if ownWord {
                    state.secondStage.personalBypass += 1
                } else if let tail = features.melTail(frames: stage.frames) {
                    for (index, value) in tail.enumerated() { state.verifierInput[index] = value }
                    let verdict = try Self.verify(state.verifierInput, session: session, frames: stage.frames, output: &state.verifierOutput)
                    state.reading.verifier = verdict
                    state.secondStage.verified += 1
                    if verdict < stage.threshold {
                        state.secondStage.vetoed += 1
                        return nil
                    }
                }
            }
            state.above = 0
            state.refractory = 13   // ≈ 1 s: one "Jarvis" is one detection
            return DetectionResult(keyword: .jarvis, confidence: effective)
        }
    }

    private static func classify(_ window: [Float], classifier: OnnxSession, length: Int, output: inout [Float]) throws(WakeWordError) -> Float {
        let shape: [Int64] = [1, Int64(length), Int64(StreamingFeatures.embeddingSize)]
        let produced = try window.withUnsafeBufferPointer { (input) throws(WakeWordError) -> Int in
            try output.withUnsafeMutableBufferPointer { (out) throws(WakeWordError) -> Int in try classifier.run(input, shape: shape, into: out) }
        }
        guard produced >= 1, output[0].isFinite else { throw .internalFailure("the classifier returned no score") }
        return output[0]
    }

    private static func verify(_ input: [Float], session: OnnxSession, frames: Int, output: inout [Float]) throws(WakeWordError) -> Float {
        let shape: [Int64] = [1, Int64(frames), Int64(StreamingFeatures.melBands)]
        let produced = try input.withUnsafeBufferPointer { (input) throws(WakeWordError) -> Int in
            try output.withUnsafeMutableBufferPointer { (out) throws(WakeWordError) -> Int in try session.run(input, shape: shape, into: out) }
        }
        guard produced >= 1, output[0].isFinite else { throw .internalFailure("the verifier returned no score") }
        return output[0]
    }

    /// Sensitivity moves the threshold only: instant, nothing is reloaded.
    public func updateSensitivity(_ value: Float) throws(WakeWordError) {
        guard (0...1).contains(value) else { throw .invalidConfiguration("sensitivity \(value) is outside 0...1") }
        let threshold = configuration.tuning.threshold(forSensitivity: value)
        try state.withLock { (state) throws(WakeWordError) in
            switch state.lifecycle {
            case .created: throw .notInitialized
            case .shutDown: throw .shutDown
            case .ready: break
            }
            state.threshold = threshold
            state.above = 0
            state.features?.reset()   // a fresh stream, as the sherpa engine gives (tools rely on it between clips)
            state.gate = SoundGate()
            state.refractory = 0
        }
    }

    public var lastReading: Reading { state.withLock { $0.reading } }
    public var secondStageCounts: SecondStageCounts { state.withLock { $0.secondStage } }
    public var hasSecondStage: Bool { state.withLock { $0.verifier != nil } }
    var activity: (fed: Int, skipped: Int) { state.withLock { ($0.stepsFed, $0.stepsSkipped) } }

    public func shutdown() { release() }

    private func release() {
        state.withLock { state in
            state.features = nil
            state.classifiers = []
            state.verifier = nil
            state.lifecycle = .shutDown
        }
    }
}

/// How the 0…1 sensitivity becomes the classifier's threshold: geometric between the two ends, so equal slider steps
/// are equal ratios of the threshold. The middle is the operating point chosen on the validation sets
/// (docs/WAKE_WORD_BENCHMARK.md).
public struct NeuralWakeWordTuning: Sendable, Equatable {
    public var thresholdAtZero: Float
    public var thresholdAtMiddle: Float
    public var thresholdAtOne: Float

    public init(thresholdAtZero: Float, thresholdAtMiddle: Float, thresholdAtOne: Float) {
        self.thresholdAtZero = thresholdAtZero
        self.thresholdAtMiddle = thresholdAtMiddle
        self.thresholdAtOne = thresholdAtOne
    }

    public static let `default` = NeuralWakeWordTuning(thresholdAtZero: 0.9, thresholdAtMiddle: 0.5, thresholdAtOne: 0.2)

    public func threshold(forSensitivity sensitivity: Float) -> Float {
        let s = min(1, max(0, sensitivity.isFinite ? sensitivity : 0.5))
        // Geometric between positive thresholds (they span decades); equal or non-positive ends are taken linearly, so a
        // threshold of 0 is 0 and not 0 · (0/0)^t = NaN (which no score would ever reach).
        func geometric(_ a: Float, _ b: Float, _ t: Float) -> Float { a == b ? a : (a > 0 && b > 0 ? a * powf(b / a, t) : a + (b - a) * t) }
        return s <= 0.5 ? geometric(thresholdAtZero, thresholdAtMiddle, s * 2) : geometric(thresholdAtMiddle, thresholdAtOne, (s - 0.5) * 2)
    }
}
