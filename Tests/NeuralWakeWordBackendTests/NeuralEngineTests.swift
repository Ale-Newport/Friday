import Foundation
import Testing
import WakeWordKit
@testable import NeuralWakeWordBackend

/// The real engine: ONNX Runtime from Vendor/SherpaOnnx, openWakeWord's front end from Vendor/NeuralWakeWord, Friday's
/// classifier from Models/WakeWord. Skipped when they are not installed (a fresh clone without the fetch scripts).
enum RealNeural {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static var files: NeuralWakeWordEngine.Files {
        NeuralWakeWordEngine.Files(
            runtime: root.appendingPathComponent("Vendor/SherpaOnnx/lib/libonnxruntime.dylib"),
            melspectrogram: root.appendingPathComponent("Vendor/NeuralWakeWord/models/melspectrogram.onnx"),
            embedding: root.appendingPathComponent("Vendor/NeuralWakeWord/models/embedding_model.onnx"),
            classifier: root.appendingPathComponent("Models/WakeWord/jarvis.onnx"))
    }
    static let fixture = root.appendingPathComponent("Tests/NeuralWakeWordBackendTests/Fixtures/parity.json")
    static var isAvailable: Bool {
        [files.runtime, files.melspectrogram, files.embedding, files.classifier, fixture].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    struct Parity: Decodable {
        let pcm16_base64: String
        let first_scored_step: Int
        let scores: [Float]
        let max_step: Int
    }

    static func parity() throws -> (samples: [Float], expected: Parity) {
        let parity = try JSONDecoder().decode(Parity.self, from: Data(contentsOf: fixture))
        let data = Data(base64Encoded: parity.pcm16_base64) ?? Data()
        let samples = data.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float($0) / 32_767 } }
        return (samples, parity)
    }
}

@Suite(.enabled(if: RealNeural.isAvailable, "needs Vendor/NeuralWakeWord, Vendor/SherpaOnnx and Models/WakeWord"))
struct NeuralEngineTests {
    func engine(gate: Bool = false, threshold: Float = 0.5, patience: Int = 1) -> NeuralWakeWordEngine {
        NeuralWakeWordEngine(configuration: .init(
            files: RealNeural.files, tuning: NeuralWakeWordTuning(thresholdAtZero: threshold, thresholdAtMiddle: threshold, thresholdAtOne: threshold),
            patience: patience, gate: gate))
    }

    func run(_ engine: NeuralWakeWordEngine, _ samples: [Float]) throws -> (scores: [Float], detections: [Int]) {
        var scores: [Float] = []
        var detections: [Int] = []
        var step = 0
        for start in stride(from: 0, to: samples.count - 1_279, by: 1_280) {
            let frame = AudioFrame(samples: Array(samples[start..<(start + 1_280)]), sampleRate: 16_000, sequence: UInt64(step), captureTime: HostTime(seconds: Double(start) / 16_000))
            if try engine.processAudio(frame) != nil { detections.append(step) }
            scores.append(engine.lastReading.score)
            step += 1
        }
        return (scores, detections)
    }

    /// The Swift front end and classifier give the scores the Python pipeline (checked against openWakeWord itself) gives.
    @Test func scoresMatchThePythonPipelineStepForStep() async throws {
        let (samples, expected) = try RealNeural.parity()
        let engine = engine()
        try await engine.initialize()
        defer { engine.shutdown() }
        let (scores, _) = try run(engine, samples)
        // The engine primes from 26 steps of audio; from there on every step is scored.
        var compared = 0
        var worst: Float = 0
        for (index, value) in expected.scores.enumerated() {
            let step = expected.first_scored_step + index
            guard step >= 25, step < scores.count else { continue }
            worst = max(worst, abs(scores[step] - value))
            compared += 1
        }
        #expect(compared > 20)
        #expect(worst < 0.01, "largest score difference \(worst)")
    }

    @Test func aSpokenJarvisIsDetectedOnceNearTheWord() async throws {
        let (samples, expected) = try RealNeural.parity()
        let engine = engine(gate: true, threshold: 0.5)
        try await engine.initialize()
        defer { engine.shutdown() }
        let (_, detections) = try run(engine, samples)
        #expect(detections.count == 1)
        if let first = detections.first { #expect(abs(first - expected.max_step) <= 8) }
    }

    @Test func aQuietRoomCostsNothingAndNeverDetects() async throws {
        let engine = engine(gate: true, threshold: 0.5)
        try await engine.initialize()
        defer { engine.shutdown() }
        var state: UInt64 = 7
        let room = (0..<(16_000 * 20)).map { _ -> Float in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Float(Int64(bitPattern: state >> 11) & 0xFFFF) / 65_535 - 0.5) * 0.0004
        }
        let (_, detections) = try run(engine, room)
        #expect(detections.isEmpty)
        #expect(engine.activity.fed == 0, "the networks must stay idle in a quiet room (fed \(engine.activity.fed) steps)")
    }

    @Test func notAudioIsIgnoredAndTheEngineRecovers() async throws {
        let (samples, _) = try RealNeural.parity()
        let engine = engine(threshold: 0.5)
        try await engine.initialize()
        defer { engine.shutdown() }
        let garbage = AudioFrame(samples: [Float](repeating: .nan, count: 1_280), sampleRate: 16_000, sequence: 0, captureTime: HostTime(seconds: 0))
        #expect(try engine.processAudio(garbage) == nil)
        let (_, detections) = try run(engine, samples)
        #expect(detections.count == 1)
    }

    @Test func lifecycleAndFrameChecks() async throws {
        let engine = engine()
        #expect(throws: WakeWordError.self) { try engine.processAudio(AudioFrame(samples: [Float](repeating: 0, count: 1_280), sampleRate: 16_000, sequence: 0, captureTime: HostTime(seconds: 0))) }
        try await engine.initialize()
        #expect(throws: WakeWordError.self) { try engine.processAudio(AudioFrame(samples: [Float](repeating: 0, count: 1_600), sampleRate: 16_000, sequence: 0, captureTime: HostTime(seconds: 0))) }
        #expect(throws: WakeWordError.self) { try engine.updateSensitivity(2) }
        engine.shutdown()
        engine.shutdown()
        #expect(throws: WakeWordError.self) { try engine.processAudio(AudioFrame(samples: [Float](repeating: 0, count: 1_280), sampleRate: 16_000, sequence: 0, captureTime: HostTime(seconds: 0))) }
    }

    @Test func missingFilesAreReportedNotCrashed() async {
        var files = RealNeural.files
        files.classifier = files.classifier.deletingLastPathComponent().appendingPathComponent("nope.onnx")
        let engine = NeuralWakeWordEngine(configuration: .init(files: files))
        await #expect(throws: WakeWordError.self) { try await engine.initialize() }
    }
}

/// The second stage (the verifier over the last 1.5 s of mel frames). Needs Models/WakeWord/verifier.onnx and its fixture.
enum RealVerifier {
    static let model = RealNeural.root.appendingPathComponent("Models/WakeWord/verifier.onnx")
    static let fixture = RealNeural.root.appendingPathComponent("Tests/NeuralWakeWordBackendTests/Fixtures/verifier-parity.json")
    static var isAvailable: Bool { RealNeural.isAvailable && [model, fixture].allSatisfy { FileManager.default.fileExists(atPath: $0.path) } }

    struct Parity: Decodable {
        let pcm16_base64: String
        let first_step: Int
        let scores: [Float]
    }

    static func parity() throws -> (samples: [Float], expected: Parity) {
        let parity = try JSONDecoder().decode(Parity.self, from: Data(contentsOf: fixture))
        let data = Data(base64Encoded: parity.pcm16_base64) ?? Data()
        return (data.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float($0) / 32_767 } }, parity)
    }

    static func engine(classifierThreshold: Float, verifierThreshold: Float, patience: Int = 1) -> NeuralWakeWordEngine {
        var files = RealNeural.files
        files.verifier = model
        let t = classifierThreshold
        return NeuralWakeWordEngine(configuration: .init(
            files: files, tuning: NeuralWakeWordTuning(thresholdAtZero: t, thresholdAtMiddle: t, thresholdAtOne: t), patience: patience,
            gate: false, secondStage: .init(frames: 150, threshold: verifierThreshold)))
    }
}

@Suite(.enabled(if: RealVerifier.isAvailable, "needs Models/WakeWord/verifier.onnx and its parity fixture"))
struct SecondStageTests {
    func run(_ engine: NeuralWakeWordEngine, _ samples: [Float]) throws -> (verifier: [Float?], detections: [Int]) {
        var verdicts: [Float?] = []
        var detections: [Int] = []
        var step = 0
        for start in stride(from: 0, to: samples.count - 1_279, by: 1_280) {
            let frame = AudioFrame(samples: Array(samples[start..<(start + 1_280)]), sampleRate: 16_000, sequence: UInt64(step), captureTime: HostTime(seconds: Double(start) / 16_000))
            if try engine.processAudio(frame) != nil { detections.append(step) }
            verdicts.append(engine.lastReading.verifier)
            step += 1
        }
        return (verdicts, detections)
    }

    /// The verifier reads the same mel frames, ending at the same place, as the lab's verifier: equal scores step for step.
    @Test func verifierScoresMatchThePythonPipeline() async throws {
        let (samples, expected) = try RealVerifier.parity()
        // Every step reaches the (zero) first-stage threshold and every verdict is a veto: the verifier runs on each step.
        let engine = RealVerifier.engine(classifierThreshold: 0, verifierThreshold: 1.01)
        try await engine.initialize()
        defer { engine.shutdown() }
        let (verdicts, detections) = try run(engine, samples)
        #expect(detections.isEmpty)
        var compared = 0
        var worst: Float = 0
        for (index, value) in expected.scores.enumerated() {
            let step = expected.first_step + index
            guard step >= 25, step < verdicts.count, let got = verdicts[step] else { continue }
            worst = max(worst, abs(got - value))
            compared += 1
        }
        #expect(compared > 20)
        #expect(worst < 0.02, "largest verifier difference \(worst)")
    }

    @Test func aVerifierThatAcceptsEverythingChangesNothing() async throws {
        let (samples, _) = try RealNeural.parity()
        let plain = NeuralWakeWordEngine(configuration: .init(files: RealNeural.files, tuning: .init(thresholdAtZero: 0.5, thresholdAtMiddle: 0.5, thresholdAtOne: 0.5), gate: false))
        let checked = RealVerifier.engine(classifierThreshold: 0.5, verifierThreshold: 0)
        try await plain.initialize()
        try await checked.initialize()
        defer { plain.shutdown(); checked.shutdown() }
        let a = try NeuralEngineTests().run(plain, samples).detections
        let b = try run(checked, samples).detections
        #expect(a == b && a.count == 1)
        #expect(checked.secondStageCounts.verified == 1 && checked.secondStageCounts.vetoed == 0)
    }

    @Test func aVetoKeepsCheckingTheNextStepsAndNeverDetects() async throws {
        let (samples, _) = try RealNeural.parity()
        let engine = RealVerifier.engine(classifierThreshold: 0.5, verifierThreshold: 1.01)
        try await engine.initialize()
        defer { engine.shutdown() }
        let (_, detections) = try run(engine, samples)
        #expect(detections.isEmpty)
        let counts = engine.secondStageCounts
        #expect(counts.vetoed == counts.verified && counts.verified >= 2, "a veto leaves the next accepted steps to be checked (\(counts))")
    }
}
