import Foundation
import WakeWordKit

/// openWakeWord's front end, streamed in 80 ms steps: log-mel frames (32 bands, 10 ms hop) from `melspectrogram.onnx`,
/// then Google's `speech_embedding` (96 values) over the last 76 frames from `embedding_model.onnx`.
///
/// After `T` samples (a multiple of 1280) the mel frames that start at or before `T − 640` exist — each step adds
/// exactly eight, computed from the step's samples plus 480 samples of left context — and the step's embedding is made
/// from the last 76 of them. This is exactly what openWakeWord's own streaming code does (Tools/WakeWordLab checks
/// the Python port against it to 1.5e-6, and `NeuralFeatureParityTests` checks this file against the Python port).
///
/// Nothing here decides anything: ``window`` is the input of the wake-word classifier.
struct StreamingFeatures {
    static let step = 1_280
    static let melContext = 480
    static let melFramesPerStep = 8
    static let melBands = 32
    static let melWindow = 76
    static let embeddingSize = 96
    /// Steps of audio needed to produce `windowLength` embeddings from scratch (the mel window reaches ~10 steps back).
    static func stepsToPrime(windowLength: Int) -> Int { windowLength + 10 }

    let mel: OnnxSession
    let embedding: OnnxSession
    let windowLength: Int
    /// Mel frames kept beyond what the embeddings need: the second stage reads the last ones (``melTail(frames:)``).
    let melFramesKept: Int

    /// The most recent audio, in the 16-bit scale the mel model expects, oldest first.
    private var raw: [Float]
    private var rawCount = 0
    private let rawCapacity: Int
    /// Mel frames (oldest first, `melBands` values each) and embeddings (oldest first), only while ``isPrimed``.
    private var melFrames: [Float] = []
    private var embeddings: [Float] = []
    private(set) var isPrimed = false

    // Scratch buffers, reused every step so the audio path allocates nothing after warm-up.
    private var melInput: [Float]
    private var melOutput: [Float]
    private var embeddingInput: [Float]
    private var embeddingOutput: [Float]

    init(mel: OnnxSession, embedding: OnnxSession, windowLength: Int = 16, melFramesKept: Int = 0) {
        self.mel = mel
        self.embedding = embedding
        self.windowLength = windowLength
        self.melFramesKept = melFramesKept
        rawCapacity = (Self.stepsToPrime(windowLength: windowLength) + 4) * Self.step
        raw = [Float](repeating: 0, count: rawCapacity)
        melInput = [Float](repeating: 0, count: Self.step + Self.melContext)
        melOutput = [Float](repeating: 0, count: Self.melFramesPerStep * Self.melBands * 2)
        embeddingInput = [Float](repeating: 0, count: Self.melWindow * Self.melBands)
        embeddingOutput = [Float](repeating: 0, count: Self.embeddingSize)
    }

    /// Steps of audio held, up to the capacity.
    var bufferedSteps: Int { rawCount / Self.step }

    /// Keeps a step of audio (always: it is cheap, and it is what the model needs if the gate opens next).
    mutating func append(_ samples: [Float]) {
        precondition(samples.count == Self.step)
        if rawCount + Self.step > rawCapacity {
            let drop = rawCount + Self.step - rawCapacity
            raw.withUnsafeMutableBufferPointer { buffer in
                let base = buffer.baseAddress!
                base.update(from: base + drop, count: rawCount - drop)
            }
            rawCount -= drop
        }
        for (index, sample) in samples.enumerated() {
            // The front end was trained on 16-bit audio: the same rounding, the same clipping.
            raw[rawCount + index] = (max(-1, min(1, sample)) * 32_767).rounded()
        }
        rawCount += Self.step
    }

    /// Forgets everything computed (not the audio): the next ``prime()`` starts from the raw buffer.
    mutating func invalidate() {
        isPrimed = false
        melFrames.removeAll(keepingCapacity: true)
        embeddings.removeAll(keepingCapacity: true)
    }

    /// Forgets the audio too (a frame that was not audio, a new stream).
    mutating func reset() {
        invalidate()
        rawCount = 0
    }

    /// Builds the mel frames and the last `windowLength` embeddings from the buffered audio, as if every step had been
    /// processed as it came. Needs ``stepsToPrime(windowLength:)`` steps of audio; returns false when there is less.
    mutating func prime() throws(WakeWordError) -> Bool {
        let steps = Self.stepsToPrime(windowLength: windowLength)
        guard rawCount >= steps * Self.step else { return false }
        let start = rawCount - steps * Self.step
        let count = steps * Self.step
        // Frames start every 160 samples from `start`; the last is the one the streaming path would have made last.
        let frameCount = (count - 512) / 160 + 1
        var output = [Float](repeating: 0, count: (frameCount + 2) * Self.melBands)
        let produced = try raw.withUnsafeBufferPointer { (rawBuffer) throws(WakeWordError) -> Int in
            let slice = UnsafeBufferPointer(rebasing: rawBuffer[start..<(start + count)])
            return try output.withUnsafeMutableBufferPointer { (out) throws(WakeWordError) -> Int in
                try mel.run(slice, shape: [1, Int64(count)], into: out)
            }
        }
        let frames = produced / Self.melBands
        guard frames >= Self.melWindow + Self.melFramesPerStep * (windowLength - 1) else {
            throw .internalFailure("the mel model returned \(frames) frames for \(steps) steps")
        }
        melFrames = output.prefix(frames * Self.melBands).map { $0 / 10 + 2 }
        embeddings.removeAll(keepingCapacity: true)
        for index in stride(from: windowLength - 1, through: 0, by: -1) {
            let end = frames - Self.melFramesPerStep * index
            try appendEmbedding(endingAtFrame: end)
        }
        trimMel()
        isPrimed = true
        return true
    }

    /// Processes the newest step (already appended): eight mel frames, one embedding. Call only while primed.
    mutating func advance() throws(WakeWordError) {
        precondition(isPrimed && rawCount >= Self.step + Self.melContext)
        let start = rawCount - Self.step - Self.melContext
        for index in 0..<melInput.count { melInput[index] = raw[start + index] }
        let shape: [Int64] = [1, Int64(melInput.count)]
        let produced = try melInput.withUnsafeBufferPointer { (input) throws(WakeWordError) -> Int in
            try melOutput.withUnsafeMutableBufferPointer { (out) throws(WakeWordError) -> Int in try mel.run(input, shape: shape, into: out) }
        }
        guard produced == Self.melFramesPerStep * Self.melBands else {
            throw .internalFailure("the mel model returned \(produced) values for one step")
        }
        for index in 0..<produced { melFrames.append(melOutput[index] / 10 + 2) }
        try appendEmbedding(endingAtFrame: melFrames.count / Self.melBands)
        trimMel()
    }

    /// The classifier's input: the last `windowLength` embeddings, oldest first (`windowLength × 96` values).
    var window: [Float]? {
        guard isPrimed, embeddings.count == windowLength * Self.embeddingSize else { return nil }
        return embeddings
    }

    /// The last `frames` mel frames, oldest first (`frames × 32` values): they end exactly where the newest embedding's
    /// frames end, i.e. with the classifier's window. Nil until that many exist (at most ``melFramesKept``).
    func melTail(frames: Int) -> ArraySlice<Float>? {
        let count = frames * Self.melBands
        guard isPrimed, frames > 0, melFrames.count >= count else { return nil }
        return melFrames[(melFrames.count - count)...]
    }

    private mutating func appendEmbedding(endingAtFrame end: Int) throws(WakeWordError) {
        let first = (end - Self.melWindow) * Self.melBands
        guard first >= 0 else { throw .internalFailure("not enough mel frames for an embedding") }
        for index in 0..<embeddingInput.count { embeddingInput[index] = melFrames[first + index] }
        let shape: [Int64] = [1, Int64(Self.melWindow), Int64(Self.melBands), 1]
        let produced = try embeddingInput.withUnsafeBufferPointer { (input) throws(WakeWordError) -> Int in
            try embeddingOutput.withUnsafeMutableBufferPointer { (out) throws(WakeWordError) -> Int in try embedding.run(input, shape: shape, into: out) }
        }
        guard produced == Self.embeddingSize else { throw .internalFailure("the embedding model returned \(produced) values") }
        embeddings.append(contentsOf: embeddingOutput)
        if embeddings.count > windowLength * Self.embeddingSize {
            embeddings.removeFirst(embeddings.count - windowLength * Self.embeddingSize)
        }
    }

    private mutating func trimMel() {
        let keep = (max(Self.melWindow, melFramesKept) + Self.melFramesPerStep) * Self.melBands
        if melFrames.count > keep { melFrames.removeFirst(melFrames.count - keep) }
    }
}

/// Keeps the networks idle while the room is quiet (the same rule as the sherpa-onnx engine's gate, on 80 ms steps):
/// open when a step is clearly above the room's floor or simply loud, closed after a stretch of quiet.
struct SoundGate {
    var marginDecibels: Float = 8
    var openAboveDecibels: Float = -48
    var hangoverSteps = 19          // ≈ 1.5 s
    var floorWindowSteps = 125      // ≈ 10 s
    var floorPercentile: Float = 0.2

    private(set) var isOpen = false
    private(set) var floorDecibels: Float = -120
    private var levels: [Float] = []
    private var cursor = 0
    private var quietSteps = 0

    mutating func update(levelDecibels level: Float) -> Bool {
        guard level.isFinite else { return isOpen }
        if levels.isEmpty {
            levels = [Float](repeating: level, count: max(1, floorWindowSteps))
        } else {
            levels[cursor] = level
            cursor = (cursor + 1) % levels.count
        }
        let sorted = levels.sorted()
        floorDecibels = sorted[min(sorted.count - 1, Int(Float(sorted.count) * floorPercentile))]
        if level > floorDecibels + marginDecibels || level > openAboveDecibels {
            isOpen = true
            quietSteps = 0
        } else if isOpen {
            quietSteps += 1
            if quietSteps > hangoverSteps { isOpen = false }
        }
        return isOpen
    }
}
