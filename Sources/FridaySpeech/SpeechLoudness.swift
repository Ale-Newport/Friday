import Accelerate
import Foundation

/// Brings synthesised speech to one comfortable, consistent loudness before it is played: every voice (the online one,
/// Piper, Kokoro, Apple) and every phrase comes out at the same level, peaks never clip, and phrase boundaries never click.
///
/// * **Level** — the RMS of the *voiced* samples (the pauses do not count) is brought to `targetDecibels` with a gain that
///   is decided on the first audio of an utterance and then only glides (so a phrase never pumps), within ±`maxGainDecibels`.
/// * **Peaks** — a look-ahead-free limiter over the whole chunk: the gain is lowered just enough, around each sample that
///   would exceed `ceiling`, with a smooth 2 ms attack and 40 ms release (no distortion, no audible pumping on speech).
/// * **Edges** — a 4 ms fade-in at the start of every phrase and a 6 ms fade-out at its end.
///
/// This is the "dedicated speech gain": digital, inside Friday's own audio, and so it can only make speech as loud as the
/// output allows (full scale at the current system volume). Making Friday audible at a very low *system* volume is the job
/// of `OutputVolumeGuard`, which needs the user's consent.
public struct SpeechLoudness: Sendable {
    public var targetDecibels: Float
    public var maxGainDecibels: Float
    public var ceiling: Float

    private var gain: Float?
    private var limiterGain: Float = 1

    public init(targetDecibels: Float = -17, maxGainDecibels: Float = 14, ceiling: Float = 0.89) {
        self.targetDecibels = targetDecibels
        self.maxGainDecibels = maxGainDecibels
        self.ceiling = ceiling
    }

    /// Starts a new utterance (the gain is decided again from its first audio).
    public mutating func reset() {
        gain = nil
        limiterGain = 1
    }

    /// RMS (dBFS) of the samples that belong to speech: above 5 % of the chunk's peak.
    public static func voicedDecibels(_ samples: [Float]) -> Float? {
        guard !samples.isEmpty else { return nil }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        guard peak > 1e-4 else { return nil }
        let floor = peak * 0.05
        var sum: Double = 0
        var count = 0
        for sample in samples where abs(sample) > floor {
            sum += Double(sample * sample)
            count += 1
        }
        guard count > samples.count / 50 else { return nil }
        return Float(10 * log10(sum / Double(count)))
    }

    /// Levels one chunk. `isPhraseStart`/`isPhraseEnd` add the fades.
    public mutating func process(_ samples: [Float], sampleRate: Int, isPhraseStart: Bool, isPhraseEnd: Bool) -> [Float] {
        guard !samples.isEmpty else { return samples }
        let measured = Self.voicedDecibels(samples)
        if let measured {
            let wanted = min(maxGainDecibels, max(-maxGainDecibels, targetDecibels - measured))
            let wantedLinear = powf(10, wanted / 20)
            if let current = gain {
                // Glide towards the new estimate, a quarter of the way per chunk: no jumps between phrases.
                gain = current + (wantedLinear - current) * 0.25
            } else {
                gain = wantedLinear
            }
        }
        let g = gain ?? 1
        var out = [Float](repeating: 0, count: samples.count)
        var scale = g
        vDSP_vsmul(samples, 1, &scale, &out, 1, vDSP_Length(samples.count))
        limit(&out, sampleRate: sampleRate)
        if isPhraseStart { fade(&out, count: sampleRate * 4 / 1000, rising: true) }
        if isPhraseEnd { fade(&out, count: sampleRate * 6 / 1000, rising: false) }
        return out
    }

    private mutating func limit(_ x: inout [Float], sampleRate: Int) {
        let attack = expf(-1 / (0.002 * Float(sampleRate)))
        let release = expf(-1 / (0.040 * Float(sampleRate)))
        // Required gain per sample, made to start early (a 2 ms running minimum backwards) so the attack is never late.
        let window = max(1, sampleRate / 500)
        var required = [Float](repeating: 1, count: x.count)
        for index in x.indices {
            let magnitude = abs(x[index])
            if magnitude > ceiling { required[index] = ceiling / magnitude }
        }
        if required.contains(where: { $0 < 1 }) {
            // Each sample takes the smallest gain needed within the next `window` samples: the reduction starts early.
            var held = required
            for index in x.indices where required[index] < 1 {
                let from = max(0, index - window)
                for earlier in from..<index where held[earlier] > required[index] { held[earlier] = required[index] }
            }
            required = held
        }
        var level = limiterGain
        for index in x.indices {
            let target = required[index]
            level = target < level ? target + (level - target) * attack : target + (level - target) * release
            x[index] = max(-ceiling, min(ceiling, x[index] * level))
        }
        limiterGain = level
    }

    private func fade(_ x: inout [Float], count: Int, rising: Bool) {
        let n = min(count, x.count)
        guard n > 1 else { return }
        for i in 0..<n {
            let shape = 0.5 - 0.5 * cosf(Float.pi * Float(i) / Float(n - 1))
            if rising { x[i] *= shape } else { x[x.count - 1 - i] *= shape }
        }
    }
}
