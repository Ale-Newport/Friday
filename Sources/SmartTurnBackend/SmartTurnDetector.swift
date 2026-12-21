import COnnxRuntime
import Foundation
import FridayCore
import FridaySpeech

/// Smart Turn v3.2 (pipecat-ai, BSD-2-Clause): a Whisper-tiny encoder with a classification head, trained on 23
/// languages including Spanish, that reads the last 8 s of someone's voice and gives the probability that they have
/// finished their turn. It hears what silence alone cannot: a voice that trails off on "para el…" or hangs on "mmm"
/// sounds unfinished, a falling "…a las seis." sounds done. Runs on ONNX Runtime (the library Friday already ships with
/// sherpa-onnx, loaded at run time), on the CPU, once per pause — never while Friday waits for the wake word.
public final class SmartTurnDetector: TurnEndDetector, @unchecked Sendable {
    public let id = "smart-turn-v3.2"
    public let windowSeconds = 8.0
    public static let modelFileName = "smart-turn-v3.2-cpu.onnx"
    public static let modelDirectoryName = "smart-turn-v3.2"

    private let runtimeURL: URL
    private let modelURL: URL
    private let threads: Int
    private let lock = NSLock()
    private var session: OpaquePointer?
    private var loadFailure: String?
    private let features = WhisperLogMel(sampleCount: 8 * WhisperLogMel.sampleRate)
    /// Seconds the last call took (features and model), for diagnostics.
    public private(set) var lastInferenceSeconds: Double = 0

    /// `runtime`: `libonnxruntime.dylib`. `model`: `smart-turn-v3.2-cpu.onnx`.
    public init(runtime: URL, model: URL, threads: Int = 2) {
        runtimeURL = runtime
        modelURL = model
        self.threads = threads
    }

    deinit {
        if let session { cort_session_destroy(session) }
    }

    public func availability() -> EngineAvailability {
        let files = FileManager.default
        guard files.fileExists(atPath: modelURL.path) else {
            return .needsSetup(LocalizedText(
                en: "The end-of-turn model is not installed: run Scripts/fetch-speech-models.sh.",
                es: "El modelo de fin de turno no está instalado: ejecuta Scripts/fetch-speech-models.sh."))
        }
        guard files.fileExists(atPath: runtimeURL.path) else {
            return .needsSetup(LocalizedText(
                en: "ONNX Runtime is missing: run Scripts/fetch-sherpa.sh.",
                es: "Falta ONNX Runtime: ejecuta Scripts/fetch-sherpa.sh."))
        }
        if let failure = lock.withLock({ loadFailure }) {
            return .unavailable(LocalizedText(en: "The end-of-turn model failed to load: \(failure)", es: "El modelo de fin de turno no se pudo cargar: \(failure)"))
        }
        return .available
    }

    public func warmUp() {
        lock.withLock { _ = try? loadedSession() }
    }

    public func probabilityOfTurnEnd(_ samples: [Float]) throws -> Float {
        let started = ContinuousClock.now
        let input = features(samples)
        let probability: Float = try lock.withLock {
            let session = try loadedSession()
            var output = [Float](repeating: 0, count: 4)
            var produced = 0
            var error = [CChar](repeating: 0, count: 256)
            let shape: [Int64] = [1, Int64(features.melCount), Int64(features.frameCount)]
            let status = input.withUnsafeBufferPointer { values in
                shape.withUnsafeBufferPointer { dims in
                    cort_session_run(session, values.baseAddress, dims.baseAddress, dims.count, &output, output.count, &produced, &error, error.count)
                }
            }
            guard status == CORT_OK, produced >= 1 else { throw SpeechError.recognitionFailed("smart turn: \(Self.message(error))") }
            return output[0]
        }
        let elapsed = started.duration(to: .now)
        lastInferenceSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        // The exported model ends in a sigmoid; a raw logit would fall outside [0, 1].
        return probability.isFinite ? min(1, max(0, probability)) : 0
    }

    /// The session, loaded on first use. Called under `lock`.
    private func loadedSession() throws -> OpaquePointer {
        if let session { return session }
        if let loadFailure { throw SpeechError.engineUnavailable(loadFailure) }
        var error = [CChar](repeating: 0, count: 512)
        var status = runtimeURL.path.withCString { cort_load($0, &error, error.count) }
        guard status == CORT_OK else {
            loadFailure = "ONNX Runtime: \(Self.message(error))"
            throw SpeechError.engineUnavailable(loadFailure!)
        }
        var created: OpaquePointer?
        status = modelURL.path.withCString { cort_session_create($0, Int32(threads), 0, &created, &error, error.count) }
        guard status == CORT_OK, let created else {
            loadFailure = "\(modelURL.lastPathComponent): \(Self.message(error))"
            throw SpeechError.engineUnavailable(loadFailure!)
        }
        session = created
        return created
    }

    private static func message(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
