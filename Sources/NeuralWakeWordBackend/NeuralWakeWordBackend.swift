import CryptoKit
import Foundation
import WakeWordKit

/// Registration point for the neural "Jarvis" engine: where its files are, how it is described, how it is built.
///
/// Files (found through the engine's resource locator, like every engine):
/// * `libonnxruntime.dylib` — native code, from the library directories only (the app bundle);
/// * `neural-jarvis/melspectrogram.onnx`, `neural-jarvis/embedding_model.onnx` — openWakeWord's front end (Apache-2.0,
///   fetched by Scripts/fetch-neural-wakeword.sh, pinned SHA-256);
/// * `neural-jarvis/jarvis.onnx` — the classifier trained by Tools/WakeWordLab (Models/WakeWord in the repository);
/// * `neural-jarvis/verifier.onnx` — optional, named by the card: the second stage, which re-checks each detection;
/// * `neural-jarvis/personal.json` — optional, in the user's models folder: the person's own voice (``PersonalVerifier``),
///   written by the calibration (Settings ▸ Voice ▸ Calibrate "Jarvis").
public enum NeuralWakeWordBackend {
    public static let engineID = NeuralWakeWordEngine.engineID

    enum FileName {
        static let runtime = "libonnxruntime.dylib"
        static let directory = "neural-jarvis"
        static let melspectrogram = "neural-jarvis/melspectrogram.onnx"
        static let embedding = "neural-jarvis/embedding_model.onnx"
        static let classifier = "neural-jarvis/jarvis.onnx"
        static let directoryName = "neural-jarvis"
        static let tuning = "neural-jarvis/jarvis.json"
        static let personal = "neural-jarvis/personal.json"
        /// Look-alike words' embedding windows (16 × 96 float32 each), used to keep a personal profile from accepting them.
        static let hardNegatives = "neural-jarvis/hard-negatives.f32"
    }

    /// SHA-256 of openWakeWord's v0.5.1 front-end models (the same digests are in Vendor/NeuralWakeWord/neural.lock).
    static let frontEndDigests = [
        "melspectrogram.onnx": "ba2b0e0f8b7b875369a2c89cb13360ff53bac436f2895cced9f479fa65eb176f",
        "embedding_model.onnx": "70d164290c1d095d1d4ee149bc5e00543250a7316b59f31d056cff7bd3075c1f",
    ]

    public struct Located: Sendable {
        public var files: NeuralWakeWordEngine.Files
        public var tuning: NeuralWakeWordTuning
        public var personal: PersonalVerifier?
        public var personalURL: URL?
        var personalParameters: NeuralVoiceTrainer.Parameters = .default
        public var patience = 1
        /// The second stage, when the card names one and its file is present.
        public var secondStage: NeuralWakeWordEngine.SecondStage?
    }

    public static func locate(in environment: EngineEnvironment) -> Located? {
        let resources = environment.resources
        guard let runtime = resources.locateLibrary(FileName.runtime),
              let mel = resources.locate(FileName.melspectrogram),
              let embedding = resources.locate(FileName.embedding),
              let classifier = resources.locate(FileName.classifier) else { return nil }
        var tuning = NeuralWakeWordTuning.default
        var parameters = NeuralVoiceTrainer.Parameters.default
        var patience = 1
        if let url = resources.locate(FileName.tuning), let data = try? Data(contentsOf: url),
           let card = try? JSONDecoder().decode(ModelCard.self, from: data) {
            if let t = card.thresholds { tuning = NeuralWakeWordTuning(thresholdAtZero: t.strict, thresholdAtMiddle: t.balanced, thresholdAtOne: t.sensitive) }
            if let p = card.personalization { parameters = p }
            if let value = card.patience { patience = max(1, min(4, value)) }
        }
        let personalURL = resources.locate(FileName.personal)
        let personal = personalURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(PersonalVerifier.self, from: $0) }
        // An ensemble: the card names the other classifiers (files next to jarvis.onnx); each must be present.
        var extra: [URL] = []
        var verifier: URL?
        var secondStage: NeuralWakeWordEngine.SecondStage?
        if let url = resources.locate(FileName.tuning), let data = try? Data(contentsOf: url),
           let card = try? JSONDecoder().decode(ModelCard.self, from: data) {
            for name in card.ensemble ?? [] where name != "jarvis.onnx" {
                guard let other = resources.locate("\(FileName.directoryName)/\(name)") else { return nil }
                extra.append(other)
            }
            // A missing verifier is not an error: the engine then runs its first stage alone, as before.
            if let stage = card.verifier, stage.frames > 0, (0...1).contains(stage.threshold),
               let file = resources.locate("\(FileName.directoryName)/\(stage.file)") {
                verifier = file
                secondStage = .init(frames: stage.frames, threshold: stage.threshold)
            }
        }
        return Located(files: .init(runtime: runtime, melspectrogram: mel, embedding: embedding, classifier: classifier, extraClassifiers: extra,
                                    verifier: verifier),
                       tuning: tuning, personal: personal, personalURL: personalURL, personalParameters: parameters, patience: patience,
                       secondStage: secondStage)
    }

    /// What Tools/WakeWordLab writes next to a model it exports: the operating points chosen on its validation sets,
    /// the detection patience, and the personalisation parameters chosen by its simulation.
    struct ModelCard: Decodable {
        struct Thresholds: Decodable { var strict: Float; var balanced: Float; var sensitive: Float }
        var thresholds: Thresholds?
        var patience: Int?
        var personalization: NeuralVoiceTrainer.Parameters?
        var ensemble: [String]?
        struct Verifier: Decodable { var file: String; var frames: Int; var threshold: Float }
        var verifier: Verifier?
    }

    /// The look-alike bank shipped with the model (empty when it is missing: the trainer then relies on the person's talk).
    static func hardNegativeBank(in environment: EngineEnvironment) -> [[Float]] {
        guard let url = environment.resources.locate(FileName.hardNegatives), let data = try? Data(contentsOf: url) else { return [] }
        let size = 16 * StreamingFeatures.embeddingSize
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return stride(from: 0, to: values.count - size + 1, by: size).map { Array(values[$0..<($0 + size)]) }
    }

    public static var descriptor: EngineDescriptor { makeDescriptor(voiceTrainer: nil) }

    /// The engine with its calibration: the person's profile is kept in `profileDirectory` (the user's models folder,
    /// where the engine looks for `neural-jarvis/personal.json`).
    public static func descriptor(profileDirectory: URL) -> EngineDescriptor {
        makeDescriptor(voiceTrainer: NeuralVoiceTrainer.trainer(profileDirectory: profileDirectory))
    }

    private static func makeDescriptor(voiceTrainer: VoiceTrainer?) -> EngineDescriptor {
        EngineDescriptor(
            id: engineID,
            displayName: "Neural “Jarvis” (free, Spanish-aware)",
            summary: "A small neural network trained for “Jarvis” and “Hey Jarvis” as Spanish and English speakers say them, "
                + "running entirely on this Mac. No account, key or internet connection; audio never leaves the Mac.",
            credentials: [],
            capabilities: EngineCapabilities(supportsLiveSensitivity: true, reportsConfidence: true),
            preflight: { environment in
                guard let located = locate(in: environment) else {
                    return .unavailable(reason: "Missing the neural wake-word models or ONNX Runtime. Run Scripts/fetch-neural-wakeword.sh and Scripts/fetch-sherpa.sh, then rebuild.")
                }
                for url in [located.files.melspectrogram, located.files.embedding] {
                    if let expected = frontEndDigests[url.lastPathComponent], ModelDigest.sha256(of: url) != expected {
                        return .unavailable(reason: "\(url.lastPathComponent) is damaged or not the expected file. Run Scripts/fetch-neural-wakeword.sh and rebuild.")
                    }
                }
                return .ready
            },
            voiceTrainer: voiceTrainer,
            makeEngine: { environment throws(WakeWordError) in
                guard environment.keywords == [.jarvis] else { throw .invalidConfiguration("the neural backend listens for \"Jarvis\" only") }
                guard let located = locate(in: environment) else {
                    throw .engineUnavailable("the neural wake-word models or ONNX Runtime are missing; run Scripts/fetch-neural-wakeword.sh")
                }
                return NeuralWakeWordEngine(configuration: .init(
                    files: located.files, sensitivity: environment.sensitivity, tuning: located.tuning, patience: located.patience,
                    personal: located.personal, secondStage: environment.secondStage ? located.secondStage : nil
                ))
            }
        )
    }
}

enum ModelDigest {
    static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
