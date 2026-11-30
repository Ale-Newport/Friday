import Foundation
import AVFoundation
import FridayCore
import os

/// Online neural voices (Microsoft's "Read aloud" voices, through the sidecar): by far the most natural Spanish Friday
/// can speak. The transport is injected (the app passes the sidecar client), so this module needs no network code.
///
/// Every `synthesize` call is one request: the speech output already cuts replies into short phrases and prefetches the
/// next one while the current plays. When the transport is missing or fails, the stream throws before any audio and
/// `SpeechOutput` speaks the phrase with the local fallback voice instead.
public final class NeuralTextToSpeech: TextToSpeechEngine, @unchecked Sendable {
    public static let engineID = "neural"
    /// What the transport returns: MP3 (or any format AVAudioFile reads) for one phrase.
    public typealias Fetch = @Sendable (_ text: String, _ voice: String, _ ratePercent: Int) async throws -> Data
    public typealias Warm = @Sendable () async -> Void
    /// The same, streamed: MP3 bytes as the service produces them.
    public typealias StreamFetch = @Sendable (_ text: String, _ voice: String, _ ratePercent: Int) -> AsyncThrowingStream<Data, any Error>

    public static let allVoices: [TTSVoice] = [
        ("es-ES-AlvaroNeural", "Álvaro (es-ES)", "es-ES"), ("es-ES-ElviraNeural", "Elvira (es-ES)", "es-ES"),
        ("es-ES-XimenaNeural", "Ximena (es-ES)", "es-ES"), ("es-MX-JorgeNeural", "Jorge (es-MX)", "es-MX"),
        ("es-MX-DaliaNeural", "Dalia (es-MX)", "es-MX"), ("en-GB-RyanNeural", "Ryan (en-GB)", "en-GB"),
        ("en-GB-SoniaNeural", "Sonia (en-GB)", "en-GB"), ("en-US-AndrewNeural", "Andrew (en-US)", "en-US"),
        ("en-US-AvaNeural", "Ava (en-US)", "en-US"), ("en-US-EmmaMultilingualNeural", "Emma multilingual (en-US)", "en-US"),
    ].map { TTSVoice(id: $0.0, name: $0.1, language: $0.2, engineID: engineID) }

    public static let defaultSpanishVoice = "es-ES-AlvaroNeural"
    public static let defaultEnglishVoice = "en-GB-RyanNeural"

    public let id = NeuralTextToSpeech.engineID
    public let displayName = "Neural voices (online)"
    static let logger = Logger(subsystem: "com.alejandro.friday", category: "neural-tts")

    private struct State {
        var fetch: Fetch?
        var stream: StreamFetch?
        var warm: Warm?
        /// After a failure the engine reports itself unavailable for a while, so every phrase does not wait for a
        /// timeout while offline.
        var failedUntil: Date = .distantPast
        var lastError: String?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// How long a failure keeps the engine out of the rotation.
    public static let backoff: TimeInterval = 30

    /// Whether to use the streamed transport when there is one (Settings; the latency measurements switch it).
    private let streamingEnabled: @Sendable () -> Bool

    public init(streamingEnabled: @escaping @Sendable () -> Bool = { true }) {
        self.streamingEnabled = streamingEnabled
    }

    /// Connects the engine to a transport (nil: none, e.g. the sidecar stopped).
    public func setTransport(fetch: Fetch?, warm: Warm?, stream: StreamFetch? = nil) {
        state.withLock {
            $0.fetch = fetch
            $0.stream = stream
            $0.warm = warm
            if fetch != nil { $0.failedUntil = .distantPast }
        }
    }

    public func availability() async -> EngineAvailability {
        let (fetch, failedUntil, lastError) = state.withLock { ($0.fetch, $0.failedUntil, $0.lastError) }
        guard fetch != nil else {
            return .needsSetup(LocalizedText(
                en: "The online voices need Friday's helper process (the sidecar), which is not running.",
                es: "Las voces online necesitan el proceso auxiliar de Friday (el sidecar), que no está en marcha."))
        }
        if Date() < failedUntil {
            return .unavailable(LocalizedText(
                en: "The online voice could not be reached (\(lastError ?? "offline")); a local voice is speaking meanwhile.",
                es: "No se pudo contactar con la voz online (\(lastError ?? "sin conexión")); mientras tanto habla una voz local."))
        }
        return .available
    }

    /// Opens the connections to the voice service (the TLS handshake is most of the first phrase's latency).
    public func warmUp() async {
        let warm = state.withLock { $0.warm }
        await warm?()
    }

    public func voices() async -> [TTSVoice] { Self.allVoices }

    public func synthesize(_ text: String, voice: TTSVoice, rate: Float) -> AsyncThrowingStream<AudioChunk, any Error> {
        let (fetch, available) = state.withLock { ($0.fetch, $0.stream) }
        let streamFetch = streamingEnabled() ? available : nil
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard fetch != nil || streamFetch != nil else {
                    continuation.finish(throwing: SpeechError.engineUnavailable("no transport"))
                    return
                }
                var yielded = false
                do {
                    let percent = max(-50, min(100, Int(((rate.isFinite ? rate : 1) - 1) * 100)))
                    if let streamFetch {
                        // Played from the first quarter of a second of audio on, while the rest is still being synthesised.
                        var decoder = ProgressiveMP3Decoder()
                        for try await data in streamFetch(text, voice.id, percent) {
                            try Task.checkCancellation()
                            if let chunk = try decoder.append(data) { yielded = true; continuation.yield(chunk) }
                        }
                        if let chunk = try decoder.finish() { yielded = true; continuation.yield(chunk) }
                    } else if let fetch {
                        let data = try await fetch(text, voice.id, percent)
                        try Task.checkCancellation()
                        continuation.yield(try Self.decode(data))
                        yielded = true
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch where Task.isCancelled || Self.isCancellation(error) {
                    // The phrase was dropped (Friday was interrupted, or the prefetched phrase is no longer needed):
                    // not a failure of the service, so no back-off.
                    continuation.finish()
                } catch where yielded {
                    // The stream broke after audio had started: keep what was said, no back-off for a glitch.
                    Self.logger.info("neural voice stream ended early: \(error.localizedDescription, privacy: .public)")
                    continuation.finish()
                } catch {
                    let message = error.localizedDescription
                    Self.logger.warning("neural voice failed: \(message, privacy: .public)")
                    self.state.withLock {
                        $0.failedUntil = Date().addingTimeInterval(Self.backoff)
                        $0.lastError = String(message.prefix(120))
                    }
                    continuation.finish(throwing: SpeechError.synthesisFailed(message))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        let nested = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        if (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == NSURLErrorCancelled { return true }
        if let nested, nested.domain == NSURLErrorDomain, nested.code == NSURLErrorCancelled { return true }
        return false
    }

    /// Decodes compressed audio (MP3) into mono float samples.
    static func decode(_ data: Data) throws -> AudioChunk {
        var chunk = try decodeAll(data)
        // MP3 encoders pad the start with silence; trim leading near-silence (≤ 60 ms) so phrases join tightly.
        chunk.samples = trimLead(chunk.samples, rate: chunk.sampleRate)
        return chunk
    }

    static func trimLead(_ samples: [Float], rate: Int) -> [Float] {
        let limit = min(samples.count, rate * 6 / 100)
        if let firstSound = samples.prefix(limit).firstIndex(where: { abs($0) > 0.002 }), firstSound > 0 {
            return Array(samples.dropFirst(firstSound))
        }
        return samples
    }

    /// Decodes a whole MP3 (or a prefix of one) without trimming.
    static func decodeAll(_ data: Data) throws -> AudioChunk {
        guard !data.isEmpty else { throw SpeechError.synthesisFailed("empty audio") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("friday-tts-\(UUID().uuidString).mp3")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw SpeechError.synthesisFailed("no audio frames")
        }
        try file.read(into: buffer)
        guard let channels = buffer.floatChannelData else { throw SpeechError.synthesisFailed("unexpected audio format") }
        let count = Int(buffer.frameLength)
        var samples = Array(UnsafeBufferPointer(start: channels[0], count: count))
        if format.channelCount > 1 {
            for channel in 1..<Int(format.channelCount) {
                let other = UnsafeBufferPointer(start: channels[channel], count: count)
                for index in 0..<count { samples[index] += other[index] }
            }
            let scale = 1 / Float(format.channelCount)
            for index in 0..<count { samples[index] *= scale }
        }
        return AudioChunk(samples: samples, sampleRate: Int(format.sampleRate))
    }
}

/// Decodes an MP3 that is still arriving. Each time enough new bytes have come in, the whole buffer is decoded again
/// (a phrase is a few dozen kilobytes: a few milliseconds) and only the samples that can no longer change are handed
/// on — everything but the last two MP3 frames, which may still be incomplete or depend on bytes not yet received. The
/// result is sample for sample what decoding the finished file gives.
struct ProgressiveMP3Decoder {
    private var data = Data()
    private var emitted = 0
    private var decodedBytes = 0
    private var trimmed = false
    private var lead = 0
    /// Bytes to wait for between decodes, and audio to have before the first chunk (≈ 0.25 s at 48 kbit/s).
    static let stepBytes = 1_440
    static let firstChunkBytes = 1_800
    static let safetySamples = 1_152 * 2

    mutating func append(_ bytes: Data) throws -> AudioChunk? {
        data.append(bytes)
        guard data.count - decodedBytes >= Self.stepBytes, data.count >= Self.firstChunkBytes else { return nil }
        return try emit(final: false)
    }

    /// Everything not handed out yet, including the last frames held back while more data could still arrive.
    mutating func finish() throws -> AudioChunk? {
        guard !data.isEmpty else { return nil }
        return try emit(final: true)
    }

    private mutating func emit(final: Bool) throws -> AudioChunk? {
        let decoded: AudioChunk
        do {
            decoded = try NeuralTextToSpeech.decodeAll(data)
        } catch where !final {
            return nil   // a prefix the decoder cannot read yet: wait for more
        }
        decodedBytes = data.count
        if !trimmed, decoded.samples.count > decoded.sampleRate / 10 {
            let kept = NeuralTextToSpeech.trimLead(decoded.samples, rate: decoded.sampleRate)
            lead = decoded.samples.count - kept.count
            trimmed = true
        }
        let stable = final ? decoded.samples.count : max(0, decoded.samples.count - Self.safetySamples)
        let from = max(emitted, lead)
        guard stable > from else { return nil }
        emitted = stable
        return AudioChunk(samples: Array(decoded.samples[from..<stable]), sampleRate: decoded.sampleRate)
    }
}
