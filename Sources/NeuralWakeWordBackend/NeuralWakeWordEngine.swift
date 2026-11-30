import Foundation
import WakeWordKit

/// Wake-word detection with a small neural classifier over openWakeWord's speech embeddings, trained for how "Jarvis" and
/// "Hey Jarvis" are really said — the English word, the Spanish jota ([ˈxaɾβis]), "Yarvis", "Jarbis" — and against the
/// Spanish and English look-alikes ("Javier", "ya había", "Travis"…). See Tools/WakeWordLab and docs/WAKE_WORD_BENCHMARK.md.
///
/// Per 80 ms step: one mel run (≈0.1 ms), one embedding run (≈1 ms) and the classifier (≈0.02 ms) on one CPU thread, and
/// nothing at all while the room is quiet (``SoundGate``). The audio around a detection is kept by the pipeline as usual.
public final class NeuralWakeWordEngine: WakeWordEngine, @unchecked Sendable {
    public struct Files: Sendable, Equatable {
        public var runtime: URL
        public var melspectrogram: URL
        public var embedding: URL
        public var classifier: URL
        /// More classifiers over the same features; the score is the mean of all (an ensemble costs ~0.02 ms a step each).
        public var extraClassifiers: [URL]

        public init(runtime: URL, melspectrogram: URL, embedding: URL, classifier: URL, extraClassifiers: [URL] = []) {
            self.runtime = runtime
            self.melspectrogram = melspectrogram
            self.embedding = embedding
            self.classifier = classifier
            self.extraClassifiers = extraClassifiers
        }

        var classifiers: [URL] { [classifier] + extraClassifiers }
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

        public init(
            files: Files, sensitivity: Float = 0.5, tuning: NeuralWakeWordTuning = .default, patience: Int = 1,
            personal: PersonalVerifier? = nil, gate: Bool = true, windowLength: Int = 16, threads: Int = 1
        ) {
            self.files = files
            self.sensitivity = sensitivity
            self.tuning = tuning
            self.patience = patience
            self.personal = personal
            self.gate = gate
            self.windowLength = windowLength
            self.threads = threads
        }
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
        for url in [files.runtime, files.melspectrogram, files.embedding] + files.classifiers where !FileManager.default.fileExists(atPath: url.path) {
            throw .engineUnavailable("missing \(url.lastPathComponent)")
        }
        let configuration = self.configuration
        // Loading three networks: off the cooperative pool.
        let outcome: Result<(StreamingFeatures, [OnnxSession]), WakeWordError> = await withCheckedContinuation { continuation in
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
                    continuation.resume(returning: .success((StreamingFeatures(mel: mel, embedding: embedding, windowLength: configuration.windowLength), classifiers)))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        let (features, classifiers) = try outcome.get()
        let installed = state.withLock { state -> Bool in
            guard state.lifecycle == .created else { return false }
            state.features = features
            state.classifiers = classifiers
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
            if let verifier = configuration.personal {
                let similarity = verifier.similarity(window)
                personal = similarity
                effective = verifier.combine(score: score, similarity: similarity)
            }
            state.reading = Reading(score: score, personal: personal, threshold: state.threshold, gateOpen: open)
            if effective >= state.threshold { state.above += 1 } else { state.above = 0 }
            guard state.above >= max(1, configuration.patience), state.refractory == 0 else { return nil }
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
    var activity: (fed: Int, skipped: Int) { state.withLock { ($0.stepsFed, $0.stepsSkipped) } }

    public func shutdown() { release() }

    private func release() {
        state.withLock { state in
            state.features = nil
            state.classifiers = []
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
        func geometric(_ a: Float, _ b: Float, _ t: Float) -> Float { a * powf(b / a, t) }
        return s <= 0.5 ? geometric(thresholdAtZero, thresholdAtMiddle, s * 2) : geometric(thresholdAtMiddle, thresholdAtOne, (s - 0.5) * 2)
    }
}
