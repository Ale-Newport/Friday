import Accelerate
import Foundation

/// Whisper's log-mel spectrogram, as `WhisperFeatureExtractor` computes it, for 16 kHz mono audio of a fixed length:
/// 25 ms periodic Hann windows every 10 ms (centred, reflect-padded), the power spectrum, 80 Slaney mel bands from 0 to
/// 8 kHz, log10, clamped to 8 decades below the loudest value and mapped to roughly [-1, 1]. The last frame is dropped,
/// as Whisper does, so 8 s give 800 frames. The result is mel-major (`[mel * frames + frame]`), the layout of the
/// model's (1, 80, 800) input.
///
/// 400 is not a length vDSP's FFT handles, so the transform is two matrix products with precomputed cosine and sine
/// tables (800 × 400 × 201 multiply-adds each, a few milliseconds through Accelerate).
struct WhisperLogMel: Sendable {
    static let fftLength = 400
    static let hop = 160
    static let bins = fftLength / 2 + 1
    static let sampleRate = 16_000

    let sampleCount: Int
    let melCount: Int
    let frameCount: Int
    private let cosTable: [Float]     // fftLength × bins, row-major
    private let sinTable: [Float]
    private let melFilters: [Float]   // bins × melCount, row-major
    private let window: [Float]

    init(sampleCount: Int, melCount: Int = 80) {
        self.sampleCount = sampleCount
        self.melCount = melCount
        frameCount = sampleCount / Self.hop
        let n = Self.fftLength
        window = (0..<n).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n))) }
        var cosines = [Float](repeating: 0, count: n * Self.bins)
        var sines = [Float](repeating: 0, count: n * Self.bins)
        for sample in 0..<n {
            for bin in 0..<Self.bins {
                // Reduced modulo n first so the angle stays exact for large products.
                let angle = 2 * Double.pi * Double((sample * bin) % n) / Double(n)
                cosines[sample * Self.bins + bin] = Float(cos(angle))
                sines[sample * Self.bins + bin] = Float(sin(angle))
            }
        }
        cosTable = cosines
        sinTable = sines
        melFilters = Self.slaneyFilters(bins: Self.bins, melCount: melCount, sampleRate: Self.sampleRate, maxFrequency: 8_000)
    }

    /// Features for exactly `sampleCount` samples (shorter input is zero-padded at the start, longer input keeps its end).
    func callAsFunction(_ input: [Float]) -> [Float] {
        let audio: [Float]
        if input.count >= sampleCount {
            audio = Array(input.suffix(sampleCount))
        } else {
            audio = [Float](repeating: 0, count: sampleCount - input.count) + input
        }
        let normalized = Self.normalize(audio)
        let n = Self.fftLength
        let half = n / 2
        // Reflect padding (the edge sample is not repeated), as numpy's "reflect".
        var padded = [Float](repeating: 0, count: sampleCount + n)
        for index in 0..<half { padded[index] = normalized[half - index] }
        for index in 0..<sampleCount { padded[half + index] = normalized[index] }
        for index in 0..<half { padded[half + sampleCount + index] = normalized[sampleCount - 2 - index] }

        let frames = frameCount
        var windowed = [Float](repeating: 0, count: frames * n)
        padded.withUnsafeBufferPointer { source in
            windowed.withUnsafeMutableBufferPointer { target in
                for frame in 0..<frames {
                    vDSP_vmul(source.baseAddress! + frame * Self.hop, 1, window, 1, target.baseAddress! + frame * n, 1, vDSP_Length(n))
                }
            }
        }
        var real = [Float](repeating: 0, count: frames * Self.bins)
        var imaginary = [Float](repeating: 0, count: frames * Self.bins)
        vDSP_mmul(windowed, 1, cosTable, 1, &real, 1, vDSP_Length(frames), vDSP_Length(Self.bins), vDSP_Length(n))
        vDSP_mmul(windowed, 1, sinTable, 1, &imaginary, 1, vDSP_Length(frames), vDSP_Length(Self.bins), vDSP_Length(n))
        var power = [Float](repeating: 0, count: frames * Self.bins)
        vDSP_vmma(real, 1, real, 1, imaginary, 1, imaginary, 1, &power, 1, vDSP_Length(power.count))   // re² + im²
        var mel = [Float](repeating: 0, count: frames * melCount)
        vDSP_mmul(power, 1, melFilters, 1, &mel, 1, vDSP_Length(frames), vDSP_Length(melCount), vDSP_Length(Self.bins))
        mel.withUnsafeMutableBufferPointer { buffer in
            let values = buffer.baseAddress!
            let length = vDSP_Length(buffer.count)
            var floor: Float = 1e-10
            vDSP_vthr(values, 1, &floor, values, 1, length)
            var count = Int32(buffer.count)
            vvlog10f(values, values, &count)
            var peak: Float = 0
            vDSP_maxv(values, 1, &peak, length)
            var lowest = peak - 8
            vDSP_vthr(values, 1, &lowest, values, 1, length)
            var quarter: Float = 0.25
            var one: Float = 1
            vDSP_vsmsa(values, 1, &quarter, &one, values, 1, length)   // (x + 4) / 4
        }
        var transposed = [Float](repeating: 0, count: mel.count)
        vDSP_mtrans(mel, 1, &transposed, 1, vDSP_Length(melCount), vDSP_Length(frames))
        return transposed
    }

    /// Zero mean and unit variance over the whole window (padding included), as the feature extractor's `do_normalize`.
    static func normalize(_ samples: [Float]) -> [Float] {
        var mean: Float = 0
        var meanSquare: Float = 0
        vDSP_meanv(samples, 1, &mean, vDSP_Length(samples.count))
        vDSP_measqv(samples, 1, &meanSquare, vDSP_Length(samples.count))
        let variance = max(0, meanSquare - mean * mean)
        let scale = 1 / (variance + 1e-7).squareRoot()
        var negativeMean = -mean
        var factor = scale
        var result = [Float](repeating: 0, count: samples.count)
        result.withUnsafeMutableBufferPointer { buffer in
            vDSP_vsadd(samples, 1, &negativeMean, buffer.baseAddress!, 1, vDSP_Length(samples.count))
            vDSP_vsmul(buffer.baseAddress!, 1, &factor, buffer.baseAddress!, 1, vDSP_Length(samples.count))
        }
        return result
    }

    /// Slaney-scale triangular filters with Slaney area normalisation (librosa's and transformers' defaults for Whisper),
    /// `bins × melCount`, row-major.
    static func slaneyFilters(bins: Int, melCount: Int, sampleRate: Int, maxFrequency: Double) -> [Float] {
        func hertzToMel(_ hertz: Double) -> Double {
            let minLogHertz = 1_000.0, minLogMel = 15.0, logStep = 27.0 / log(6.4)
            return hertz >= minLogHertz ? minLogMel + log(hertz / minLogHertz) * logStep : 3 * hertz / 200
        }
        func melToHertz(_ mel: Double) -> Double {
            let minLogHertz = 1_000.0, minLogMel = 15.0, logStep = log(6.4) / 27.0
            return mel >= minLogMel ? minLogHertz * exp(logStep * (mel - minLogMel)) : 200 * mel / 3
        }
        let lowMel = hertzToMel(0), highMel = hertzToMel(maxFrequency)
        let edges = (0..<(melCount + 2)).map { melToHertz(lowMel + (highMel - lowMel) * Double($0) / Double(melCount + 1)) }
        let nyquist = Double(sampleRate / 2)
        let frequencies = (0..<bins).map { nyquist * Double($0) / Double(bins - 1) }
        var filters = [Float](repeating: 0, count: bins * melCount)
        for mel in 0..<melCount {
            let lower = edges[mel], centre = edges[mel + 1], upper = edges[mel + 2]
            let area = 2 / (upper - lower)
            for bin in 0..<bins {
                let frequency = frequencies[bin]
                let rising = (frequency - lower) / (centre - lower)
                let falling = (upper - frequency) / (upper - centre)
                let weight = max(0, min(rising, falling))
                filters[bin * melCount + mel] = Float(weight * area)
            }
        }
        return filters
    }
}
