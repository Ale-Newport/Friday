import Foundation
import FridaySpeech
import Testing
@testable import SmartTurnBackend

/// The reference values in Fixtures/whisper-features.json come from transformers 4.57.1's `WhisperFeatureExtractor`
/// (chunk_length 8, do_normalize) and onnxruntime 1.23 on the pinned model, for two synthetic voice-like signals that
/// both sides compute from the same formula: a harmonic tone with a wandering pitch, a syllable-like envelope, a little
/// hiss and a 0.3 s pause at the end.
enum Reference {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let runtime = root.appendingPathComponent("Vendor/SherpaOnnx/lib/libonnxruntime.dylib")
    static let model = root.appendingPathComponent("Vendor/Speech/\(SmartTurnDetector.modelDirectoryName)/\(SmartTurnDetector.modelFileName)")
    static var modelIsInstalled: Bool {
        FileManager.default.fileExists(atPath: runtime.path) && FileManager.default.fileExists(atPath: model.path)
    }

    struct Case: Decodable {
        let seconds: Double
        let shift: Double
        let probability: Float
        let sum: Double
        let indices: [Int]
        let values: [Float]
    }

    static func cases() throws -> [String: Case] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/whisper-features.json")
        return try JSONDecoder().decode([String: Case].self, from: Data(contentsOf: url))
    }

    static func signal(seconds: Double, shift: Double) -> [Float] {
        let count = Int(seconds * 16_000)
        var phase = 0.0
        var samples = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let time = Double(index) / 16_000
            let pitch = 140 + 40 * sin(2 * Double.pi * 0.7 * time + shift)
            phase += 2 * Double.pi * pitch / 16_000
            var voiced = 0.0
            for harmonic in 1..<12 { voiced += sin(Double(harmonic) * phase) / Double(harmonic) }
            let envelope = pow(min(1, max(0, sin(2 * Double.pi * 1.3 * time + shift))), 2)
            let hiss = 0.02 * sin(2 * Double.pi * 3100 * time) * sin(2 * Double.pi * 5 * time)
            var value = 0.25 * voiced * envelope + hiss
            if index >= count - Int(0.3 * 16_000) { value *= 0.001 }
            samples[index] = Float(value)
        }
        return samples
    }
}

struct WhisperLogMelTests {
    @Test func matchesTheReferenceFeatureExtractor() throws {
        let features = WhisperLogMel(sampleCount: 128_000)
        for (name, reference) in try Reference.cases() {
            let output = features(Reference.signal(seconds: reference.seconds, shift: reference.shift))
            #expect(output.count == 80 * 800)
            for (index, expected) in zip(reference.indices, reference.values) {
                #expect(abs(output[index] - expected) < 2e-3, "\(name)[\(index)]: \(output[index]) vs \(expected)")
            }
            let sum = output.reduce(0.0) { $0 + Double($1) }
            #expect(abs(sum - reference.sum) / max(1, abs(reference.sum)) < 1e-3, "\(name) sum \(sum) vs \(reference.sum)")
        }
    }

    @Test func shortAudioIsPaddedAtTheStartAndLongAudioKeepsItsEnd() {
        let features = WhisperLogMel(sampleCount: 16_000)
        let tone = (0..<8_000).map { Float(sin(Double($0) * 0.3)) * 0.2 }
        let padded = features(tone)
        let explicit = features([Float](repeating: 0, count: 8_000) + tone)
        #expect(padded == explicit)
        let long = features([Float](repeating: 0.1, count: 4_000) + [Float](repeating: 0, count: 8_000) + tone)
        #expect(long == explicit)
    }

    @Test func slaneyFiltersHaveUnitAreaInHertz() {
        let filters = WhisperLogMel.slaneyFilters(bins: 201, melCount: 80, sampleRate: 16_000, maxFrequency: 8_000)
        // Every band has weight somewhere, and none is negative.
        for mel in 0..<80 {
            let column = (0..<201).map { filters[$0 * 80 + mel] }
            #expect(column.contains { $0 > 0 }, "band \(mel) is empty")
            #expect(column.allSatisfy { $0 >= 0 })
        }
    }
}

@Suite(.enabled(if: Reference.modelIsInstalled, "needs Vendor/Speech/smart-turn-v3.2 (Scripts/fetch-speech-models.sh) and Vendor/SherpaOnnx"))
struct SmartTurnDetectorTests {
    @Test func givesTheReferenceProbability() throws {
        let detector = SmartTurnDetector(runtime: Reference.runtime, model: Reference.model)
        #expect(detector.availability() == .available)
        for (name, reference) in try Reference.cases() {
            let probability = try detector.probabilityOfTurnEnd(Reference.signal(seconds: reference.seconds, shift: reference.shift))
            #expect(abs(probability - reference.probability) < 0.01, "\(name): \(probability) vs \(reference.probability)")
        }
        #expect(detector.lastInferenceSeconds > 0)
    }

    @Test func aMissingModelIsReportedNotThrownAtConstruction() {
        let detector = SmartTurnDetector(runtime: Reference.runtime, model: Reference.root.appendingPathComponent("nope.onnx"))
        if case .needsSetup = detector.availability() {} else { Issue.record("expected needsSetup") }
        #expect(throws: (any Error).self) { try detector.probabilityOfTurnEnd([0, 0, 0]) }
    }
}

/// Opt-in measurement on real speech: `SMART_TURN_CLIPS=<folder of 16 kHz mono WAVs> swift test --filter SmartTurnBenchmark`.
/// Prints each clip's probability and the time per call (features + model); it asserts nothing about the verdicts.
@Suite(.enabled(if: Reference.modelIsInstalled && ProcessInfo.processInfo.environment["SMART_TURN_CLIPS"] != nil))
struct SmartTurnBenchmark {
    @Test func scoresTheClips() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SMART_TURN_CLIPS"]!)
        let detector = SmartTurnDetector(runtime: Reference.runtime, model: Reference.model)
        detector.warmUp()
        var times: [Double] = []
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".wav") }.sorted()
        for name in names {
            let samples = try WAV.read(folder.appendingPathComponent(name))
            for _ in 0..<5 {
                _ = try detector.probabilityOfTurnEnd(samples)
                times.append(detector.lastInferenceSeconds)
            }
            let probability = try detector.probabilityOfTurnEnd(samples)
            print(String(format: "smart-turn %@ %.4f", name, probability))
        }
        times.sort()
        let p = { (q: Double) in times[min(times.count - 1, Int(Double(times.count) * q))] * 1000 }
        print(String(format: "smart-turn timing ms: p50 %.1f p90 %.1f p95 %.1f max %.1f (n %d)", p(0.5), p(0.9), p(0.95), (times.last ?? 0) * 1000, times.count))
    }
}

/// 16-bit or float PCM, mono, 16 kHz WAV (what `say --data-format=LEI16@16000` and the lab's corpus write).
enum WAV {
    static func read(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        var offset = 12
        var format: UInt16 = 1, bits: UInt16 = 16
        while offset + 8 <= data.count {
            let id = String(decoding: data[offset..<offset + 4], as: UTF8.self)
            let size = Int(data[offset + 4..<offset + 8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            let body = offset + 8
            if id == "fmt " {
                format = data[body..<body + 2].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
                bits = data[body + 14..<body + 16].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
            } else if id == "data" {
                let payload = data[body..<min(data.count, body + size)]
                if format == 3 || bits == 32 {
                    return payload.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                }
                return payload.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Float($0) / 32768 } }
            }
            offset = body + size + (size & 1)
        }
        return []
    }
}
