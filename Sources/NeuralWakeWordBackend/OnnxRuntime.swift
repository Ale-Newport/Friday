import COnnxRuntime
import Foundation
import WakeWordKit

/// ONNX Runtime, loaded at run time from the library Friday already ships with sherpa-onnx.
enum OnnxRuntime {
    private static let state = Protected<Result<String, WakeWordError>?>(nil)

    /// Loads the library once per process; later calls return the first outcome (a failed load is retried).
    static func load(from url: URL) throws(WakeWordError) -> String {
        if let outcome = state.withLock({ $0 }), case .success(let version) = outcome { return version }
        var error = [CChar](repeating: 0, count: 512)
        let status = url.path.withCString { cort_load($0, &error, error.count) }
        guard status == CORT_OK, let version = cort_version().map({ String(cString: $0) }) else {
            let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw .engineUnavailable("ONNX Runtime could not be loaded from \(url.lastPathComponent): \(message)")
        }
        state.withLock { $0 = .success(version) }
        return version
    }
}

/// One model: one float tensor in, one float tensor out. `run` is safe to call from one thread at a time per session
/// (the engine calls it under its own lock).
final class OnnxSession: @unchecked Sendable {
    private let handle: OpaquePointer
    let name: String

    init(model url: URL, threads: Int = 1, coreML: Bool = false) throws(WakeWordError) {
        var error = [CChar](repeating: 0, count: 512)
        var session: OpaquePointer?
        let status = url.path.withCString { cort_session_create($0, Int32(threads), coreML ? 1 : 0, &session, &error, error.count) }
        guard status == CORT_OK, let session else {
            let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw .engineUnavailable("\(url.lastPathComponent) could not be loaded: \(message)")
        }
        handle = session
        name = url.lastPathComponent
    }

    deinit { cort_session_destroy(handle) }

    /// The model's input shape (free dimensions are −1).
    var inputShape: [Int64] {
        var shape = [Int64](repeating: 0, count: 8)
        var rank = 0
        guard cort_session_input_shape(handle, &shape, shape.count, &rank) == CORT_OK else { return [] }
        return Array(shape.prefix(rank))
    }

    /// Runs the model on `input` (with `shape`) and writes the output into `output`; returns the number of values.
    @discardableResult
    func run(_ input: UnsafeBufferPointer<Float>, shape: [Int64], into output: UnsafeMutableBufferPointer<Float>) throws(WakeWordError) -> Int {
        var error = [CChar](repeating: 0, count: 256)
        var count = 0
        let status = shape.withUnsafeBufferPointer { dims in
            cort_session_run(handle, input.baseAddress, dims.baseAddress, dims.count, output.baseAddress, output.count, &count, &error, error.count)
        }
        guard status == CORT_OK else {
            let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw .internalFailure("\(name): \(message)")
        }
        return count
    }

    func run(_ input: [Float], shape: [Int64], outputCount: Int) throws(WakeWordError) -> [Float] {
        var output = [Float](repeating: 0, count: outputCount)
        let produced = try input.withUnsafeBufferPointer { (inputBuffer) throws(WakeWordError) -> Int in
            try output.withUnsafeMutableBufferPointer { (outputBuffer) throws(WakeWordError) -> Int in
                try run(inputBuffer, shape: shape, into: outputBuffer)
            }
        }
        return Array(output.prefix(produced))
    }
}
