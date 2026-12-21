import Foundation
import WakeWordKit

/// A continuously running ring buffer of the last seconds of microphone audio at 16 kHz, fed from the wake-word
/// pipeline's audio tap (one microphone, one capture — never a second `AVAudioEngine`). When the wake word fires,
/// the recogniser reads from here starting right after the keyword, so the words spoken in the same breath
/// ("Jarvis open Chrome") are not lost to the detector's ~0.4 s latency.
///
/// Thread model: `append` runs on the audio thread (after the pipeline released its lock); readers run anywhere.
public final class MicrophoneRecorder: @unchecked Sendable {
    public static let sampleRate = 16_000

    private struct State {
        var ring: [Float]
        var writeIndex = 0
        var totalWritten = 0  // samples ever written (monotonic); position of the next write
        var resampler: StreamingResampler?
        var scratch: [Float] = []
        var lastArrival = HostTime.now
        var lastLevel: Float = -120
        /// Where recent buffers started: (ring position of their first resampled sample, its capture time). Lets a
        /// detector's timestamp be turned into the exact sample, across gaps (a capture restart, the switch to echo
        /// cancellation) and however late the buffer reached the tap.
        var anchors: [(position: Int, time: HostTime)] = []
        var anchorStart = 0
    }

    /// Buffers kept as anchors (≈ 25 s at 10 buffers per second).
    static let anchorLimit = 256

    private let lock = NSLock()
    private var state: State
    private let capacity: Int

    public init(seconds: Double = 20) {
        capacity = Int(max(2, min(120, seconds)) * Double(Self.sampleRate))
        state = State(ring: [Float](repeating: 0, count: capacity))
        state.scratch.reserveCapacity(Self.sampleRate)
    }

    /// The wake-word pipeline's `AudioTap`. Samples arrive at the microphone's rate (often 48 kHz); they are
    /// resampled to 16 kHz here.
    public func tap(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, hostTime: HostTime? = nil) {
        guard sampleRate >= 1_000, !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if state.resampler == nil || state.resampler?.inputRate != sampleRate {
            state.resampler = StreamingResampler(inputRate: sampleRate, outputRate: Double(Self.sampleRate))
        }
        if let hostTime, let resampler = state.resampler {
            // The resampler's look-ahead delays its output: the first sample written now was captured that much
            // before this buffer's first sample.
            let delay = Double(resampler.latencyInputSamples) / sampleRate
            appendAnchor(position: state.totalWritten, time: hostTime.advanced(bySeconds: -delay))
        }
        state.scratch.removeAll(keepingCapacity: true)
        state.resampler?.process(samples, appendingTo: &state.scratch)
        var energy: Float = 0
        for raw in state.scratch {
            let sample = raw.isFinite ? min(1, max(-1, raw)) : 0
            state.ring[state.writeIndex] = sample
            state.writeIndex = (state.writeIndex + 1) % capacity
            state.totalWritten += 1
            energy += sample * sample
        }
        if !state.scratch.isEmpty {
            let rms = (energy / Float(state.scratch.count)).squareRoot()
            state.lastLevel = 20 * log10(max(rms, 1e-6))
        }
        state.lastArrival = .now
    }

    /// Position (in samples since start) of the next sample to be written.
    public var position: Int { lock.withLock { state.totalWritten } }
    public var lastLevelDecibels: Float { lock.withLock { state.lastLevel } }

    private func appendAnchor(position: Int, time: HostTime) {
        if state.anchors.count < Self.anchorLimit {
            state.anchors.append((position, time))
        } else {
            state.anchors[state.anchorStart] = (position, time)
            state.anchorStart = (state.anchorStart + 1) % Self.anchorLimit
        }
    }

    /// The sample position that corresponds to a host time. With capture times (the app's microphone) it is exact to
    /// the sample: the latest buffer that started at or before `time`, plus the samples since its start. Without them
    /// (tests feeding samples directly) the latest buffer is assumed to have ended when it arrived.
    public func position(at time: HostTime) -> Int {
        lock.withLock {
            let count = state.anchors.count
            if count > 0 {
                var best: (position: Int, time: HostTime)?
                for offset in 0..<count {
                    let anchor = state.anchors[(state.anchorStart + offset) % count]
                    if anchor.time <= time, best.map({ anchor.time >= $0.time }) ?? true { best = anchor }
                }
                if let best {
                    let position = best.position + Int((time.seconds(since: best.time) * Double(Self.sampleRate)).rounded())
                    return max(0, min(state.totalWritten, position))
                }
            }
            let secondsAgo = time.seconds(since: state.lastArrival)
            return max(0, state.totalWritten + Int(secondsAgo * Double(Self.sampleRate)))
        }
    }

    /// Samples from `from` (inclusive) to `to` (exclusive), clamped to what the ring still holds.
    public func samples(from: Int, to: Int) -> [Float] {
        lock.withLock {
            let oldest = max(0, state.totalWritten - capacity)
            let start = max(from, oldest)
            let end = min(to, state.totalWritten)
            guard start < end else { return [] }
            var out = [Float](repeating: 0, count: end - start)
            for (offset, absolute) in (start..<end).enumerated() { out[offset] = state.ring[absolute % capacity] }
            return out
        }
    }

    /// Everything written since `position` (exclusive of nothing), and the new position.
    public func drain(since position: Int) -> (samples: [Float], position: Int) {
        let now = self.position
        return (samples(from: position, to: now), now)
    }
}
