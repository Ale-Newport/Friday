import Foundation
import NeuralWakeWordBackend
import SherpaOnnxBackend
import WakeWordKit

// `friday-bench kws-batch AUDIO.f32 INDEX.json [options]` — the shipped sherpa-onnx engine (activity gate, level stage, tuning
// exactly as in the app) over clips prepared by Tools/WakeWordLab, which compares every wake-word engine on the same audio.
//
//   AUDIO.f32    16 kHz mono little-endian float32 samples, every clip one after the other
//   INDEX.json   [{"id": "...", "offset": samples, "count": samples}, …]
//
// Each clip is heard as a fresh stream. One JSON line per clip on stdout (or --out): {"id": …, "detections": [seconds, …]}.
// A summary — frames processed, inference time per 100 ms frame — goes to stderr.
//
// Options: --sensitivity S (0…1, default 0.5) · --boost B · --threshold T · --paths N · --keywords "A/B/C" · --keywords-file F
//          --no-gate · --no-agc · --sherpa DIR · --out FILE

private struct BatchOptions {
    var sensitivity: Float = 0.5
    var boost: Float?
    var threshold: Float?
    var paths = SherpaOnnxBackend.defaultMaxActivePaths
    var keywords: [String]?
    var gate = true
    var agc = true
    var sherpa = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Vendor/SherpaOnnx")
    var out: URL?

    init(_ arguments: [String]) {
        var iterator = arguments.makeIterator()
        while let flag = iterator.next() {
            switch flag {
            case "--sensitivity": sensitivity = iterator.next().flatMap(Float.init) ?? sensitivity
            case "--boost": boost = iterator.next().flatMap(Float.init)
            case "--threshold": threshold = iterator.next().flatMap(Float.init)
            case "--paths": paths = iterator.next().flatMap(Int.init) ?? paths
            case "--keywords": keywords = iterator.next().map { $0.split(separator: "/").map { String($0).trimmingCharacters(in: .whitespaces) } }
            case "--keywords-file":
                if let path = iterator.next(), let text = try? String(contentsOfFile: path, encoding: .utf8) {
                    keywords = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                }
            case "--no-gate": gate = false
            case "--no-agc": agc = false
            case "--sherpa": sherpa = URL(fileURLWithPath: iterator.next() ?? sherpa.path)
            case "--out": out = iterator.next().map { URL(fileURLWithPath: $0) }
            default: FileHandle.standardError.write(Data("kws-batch: ignoring “\(flag)”\n".utf8))
            }
        }
    }
}

private struct IndexEntry: Decodable {
    let id: String
    let offset: Int
    let count: Int
}

func kwsBatch(_ arguments: [String]) async {
    guard arguments.count > 3 else {
        print("usage: friday-bench kws-batch AUDIO.f32 INDEX.json [--sensitivity S] [--boost B] [--threshold T] [--paths N] [--keywords \"A/B\"] [--keywords-file F] [--no-gate] [--no-agc] [--out FILE]")
        exit(2)
    }
    let audioURL = URL(fileURLWithPath: arguments[2])
    let indexURL = URL(fileURLWithPath: arguments[3])
    let options = BatchOptions(Array(arguments.dropFirst(4)))
    guard let data = try? Data(contentsOf: audioURL, options: .alwaysMapped),
          let indexData = try? Data(contentsOf: indexURL),
          let index = try? JSONDecoder().decode([IndexEntry].self, from: indexData) else {
        print("kws-batch: cannot read \(audioURL.path) or \(indexURL.path)")
        exit(2)
    }
    let shipped = SherpaOnnxBackend.phoneModel
    let directory = options.sherpa.appendingPathComponent("models/\(shipped.directory)")
    let model = SherpaOnnxWakeWordEngine.ModelFiles(
        encoder: directory.appendingPathComponent(shipped.encoder), decoder: directory.appendingPathComponent(shipped.decoder),
        joiner: directory.appendingPathComponent(shipped.joiner), tokens: directory.appendingPathComponent(shipped.tokens)
    )
    var tuning = KeywordTuning.default
    if options.boost != nil || options.threshold != nil {
        let middle = KeywordTuning.default.values(forSensitivity: options.sensitivity)
        let boost = options.boost ?? middle.boost, threshold = options.threshold ?? middle.threshold
        tuning = KeywordTuning(boostAtZero: boost, boostAtOne: boost, thresholdAtZero: threshold, thresholdAtOne: threshold)
    }
    let engine = SherpaOnnxWakeWordEngine(configuration: .init(
        libraryURL: options.sherpa.appendingPathComponent("lib/libsherpa-onnx-c-api.dylib"), model: model,
        pronunciations: options.keywords ?? shipped.pronunciations, sensitivity: options.sensitivity, tuning: tuning,
        maxActivePaths: options.paths, activityGate: options.gate ? ActivityGate.Configuration() : nil,
        levelNormaliser: options.agc ? LevelNormaliser.Configuration() : nil,
        integrity: shipped.digests.map { .verified($0) } ?? .unverified
    ))
    do {
        try await engine.initialize()
    } catch {
        print("kws-batch: \(error.errorDescription ?? "\(error)")")
        exit(1)
    }
    defer { engine.shutdown() }

    let output: FileHandle
    if let out = options.out {
        FileManager.default.createFile(atPath: out.path, contents: nil)
        output = (try? FileHandle(forWritingTo: out)) ?? .standardOutput
    } else {
        output = .standardOutput
    }
    let frameLength = engine.audioRequirements.frameLength
    let clock = ContinuousClock()
    var frameTimes: [Double] = []
    frameTimes.reserveCapacity(1 << 16)
    var framesTotal = 0
    let started = clock.now
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let all = raw.bindMemory(to: Float.self)
        for entry in index {
            guard entry.offset >= 0, entry.count >= 0, entry.offset + entry.count <= all.count else { continue }
            var detections: [Double] = []
            do {
                try engine.updateSensitivity(options.sensitivity)   // a fresh stream for every clip
                var position = 0
                while position + frameLength <= entry.count {
                    let samples = Array(all[(entry.offset + position)..<(entry.offset + position + frameLength)])
                    let frame = AudioFrame(samples: samples, sampleRate: 16_000, sequence: UInt64(position / frameLength),
                                           captureTime: HostTime(seconds: Double(position) / 16_000))
                    let before = clock.now
                    let hit = try engine.processAudio(frame)
                    let elapsed = before.duration(to: clock.now)
                    frameTimes.append(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
                    framesTotal += 1
                    if hit != nil { detections.append(Double(position + frameLength) / 16_000) }
                    position += frameLength
                }
            } catch {
                FileHandle.standardError.write(Data("kws-batch: \(entry.id): \(error)\n".utf8))
            }
            let line = "{\"id\":\(jsonString(entry.id)),\"detections\":[\(detections.map { String(format: "%.3f", $0) }.joined(separator: ","))]}\n"
            output.write(Data(line.utf8))
        }
    }
    let wall = started.duration(to: clock.now)
    let sorted = frameTimes.sorted()
    func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] * 1000 }
    let summary = String(format: "{\"frames\":%d,\"wall_s\":%.2f,\"frame_ms_median\":%.4f,\"frame_ms_p95\":%.4f,\"frame_ms_p99\":%.4f,\"frame_ms_mean\":%.4f}\n",
                         framesTotal, Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18,
                         pct(0.5), pct(0.95), pct(0.99), sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count) * 1000)
    FileHandle.standardError.write(Data(summary.utf8))
}

private func jsonString(_ value: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: [value])) ?? Data("[\"\"]".utf8)
    let text = String(decoding: data, as: UTF8.self)
    return String(text.dropFirst().dropLast())
}

// `friday-bench nkws-batch AUDIO.f32 INDEX.json --classifier FILE [--models DIR] [--runtime DYLIB] [--sensitivity S]
//  [--threshold T] [--patience N] [--verifier FILE --verifier-threshold T] [--no-gate] [--scores OUT.f32] [--out FILE]`
//  — the neural engine, exactly as the app runs it (with --verifier: both stages), over
// the same streams. With --scores, every 80 ms step's classifier score is written (0 where the gate kept it idle), for
// the parity check against Tools/WakeWordLab.
func nkwsBatch(_ arguments: [String]) async {
    guard arguments.count > 3 else {
        print("usage: friday-bench nkws-batch AUDIO.f32 INDEX.json --classifier FILE [--models DIR] [--runtime DYLIB] [--sensitivity S] [--threshold T] [--patience N] [--verifier FILE --verifier-threshold T] [--no-gate] [--scores OUT.f32] [--out FILE]")
        exit(2)
    }
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    var models = root.appendingPathComponent("Vendor/NeuralWakeWord/models")
    var runtime = root.appendingPathComponent("Vendor/SherpaOnnx/lib/libonnxruntime.dylib")
    var classifier: URL?
    var sensitivity: Float = 0.5
    var threshold: Float?
    var patience = 1
    var verifier: URL?
    var verifierThreshold: Float = 0.5
    var gate = true
    var scoresURL: URL?
    var outURL: URL?
    var iterator = arguments.dropFirst(4).makeIterator()
    while let flag = iterator.next() {
        switch flag {
        case "--models": models = URL(fileURLWithPath: iterator.next() ?? models.path)
        case "--runtime": runtime = URL(fileURLWithPath: iterator.next() ?? runtime.path)
        case "--classifier": classifier = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--sensitivity": sensitivity = iterator.next().flatMap(Float.init) ?? sensitivity
        case "--threshold": threshold = iterator.next().flatMap(Float.init)
        case "--patience": patience = iterator.next().flatMap(Int.init) ?? patience
        case "--verifier": verifier = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--verifier-threshold": verifierThreshold = iterator.next().flatMap(Float.init) ?? verifierThreshold
        case "--no-gate": gate = false
        case "--scores": scoresURL = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--out": outURL = iterator.next().map { URL(fileURLWithPath: $0) }
        default: FileHandle.standardError.write(Data("nkws-batch: ignoring “\(flag)”\n".utf8))
        }
    }
    guard let classifier else { print("nkws-batch: --classifier is required"); exit(2) }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[2]), options: .alwaysMapped),
          let indexData = try? Data(contentsOf: URL(fileURLWithPath: arguments[3])),
          let index = try? JSONDecoder().decode([IndexEntry].self, from: indexData) else {
        print("nkws-batch: cannot read the audio or the index")
        exit(2)
    }
    var tuning = NeuralWakeWordTuning.default
    if let threshold { tuning = NeuralWakeWordTuning(thresholdAtZero: threshold, thresholdAtMiddle: threshold, thresholdAtOne: threshold) }
    let engine = NeuralWakeWordEngine(configuration: .init(
        files: .init(runtime: runtime, melspectrogram: models.appendingPathComponent("melspectrogram.onnx"),
                     embedding: models.appendingPathComponent("embedding_model.onnx"), classifier: classifier, verifier: verifier),
        sensitivity: sensitivity, tuning: tuning, patience: patience, gate: gate,
        secondStage: verifier == nil ? nil : .init(frames: 150, threshold: verifierThreshold)))
    do { try await engine.initialize() } catch {
        print("nkws-batch: \(error.errorDescription ?? "\(error)")")
        exit(1)
    }
    defer { engine.shutdown() }
    let output: FileHandle
    if let outURL {
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        output = (try? FileHandle(forWritingTo: outURL)) ?? .standardOutput
    } else {
        output = .standardOutput
    }
    var scores: [Float] = []
    let step = engine.audioRequirements.frameLength
    let clock = ContinuousClock()
    var times: [Double] = []
    var verifierTimes: [Double] = []   // the steps on which the second stage also ran
    let started = clock.now
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let all = raw.bindMemory(to: Float.self)
        for entry in index {
            guard entry.offset >= 0, entry.count >= 0, entry.offset + entry.count <= all.count else { continue }
            var detections: [Double] = []
            do {
                try engine.updateSensitivity(sensitivity)
                var position = 0
                while position + step <= entry.count {
                    let samples = Array(all[(entry.offset + position)..<(entry.offset + position + step)])
                    let frame = AudioFrame(samples: samples, sampleRate: 16_000, sequence: UInt64(position / step), captureTime: HostTime(seconds: Double(position) / 16_000))
                    let before = clock.now
                    let hit = try engine.processAudio(frame)
                    let elapsed = before.duration(to: clock.now)
                    times.append(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
                    let reading = engine.lastReading
                    if reading.verifier != nil { verifierTimes.append(times[times.count - 1]) }
                    if scoresURL != nil { scores.append(reading.gateOpen ? reading.score : 0) }
                    if hit != nil { detections.append(Double(position + step) / 16_000) }
                    position += step
                }
            } catch {
                FileHandle.standardError.write(Data("nkws-batch: \(entry.id): \(error)\n".utf8))
            }
            output.write(Data("{\"id\":\(jsonString(entry.id)),\"detections\":[\(detections.map { String(format: "%.3f", $0) }.joined(separator: ","))]}\n".utf8))
        }
    }
    if let scoresURL { scores.withUnsafeBufferPointer { try? Data(buffer: $0).write(to: scoresURL) } }
    let wall = started.duration(to: clock.now)
    let sorted = times.sorted()
    func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] * 1000 }
    let counts = engine.secondStageCounts
    FileHandle.standardError.write(Data(String(format: "{\"frames\":%d,\"wall_s\":%.2f,\"frame_ms_median\":%.4f,\"frame_ms_p95\":%.4f,\"frame_ms_p99\":%.4f,\"frame_ms_max\":%.4f,\"frame_ms_mean\":%.4f,\"verified\":%d,\"vetoed\":%d}\n",
        sorted.count, Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18, pct(0.5), pct(0.95), pct(0.99),
        sorted.last.map { $0 * 1000 } ?? 0, sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count) * 1000,
        counts.verified, counts.vetoed).utf8))
    if !verifierTimes.isEmpty {
        let v = verifierTimes.sorted()
        func vp(_ p: Double) -> Double { v[min(v.count - 1, Int(Double(v.count) * p))] * 1000 }
        FileHandle.standardError.write(Data(String(format: "{\"verified_steps\":%d,\"verified_step_ms_median\":%.3f,\"verified_step_ms_p95\":%.3f,\"verified_step_ms_max\":%.3f}\n",
            v.count, vp(0.5), vp(0.95), v.last! * 1000).utf8))
    }
}
