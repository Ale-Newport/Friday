import AVFoundation
import Foundation
import WakeWordKit
import os

/// One `AVAudioEngine` with Apple's voice processing (acoustic echo cancellation, noise suppression, optional automatic
/// gain): the speech Friday plays goes out through this engine, which makes it the echo canceller's reference, and the
/// microphone comes back with that speech removed. It is what lets Friday listen while it talks.
///
/// Measured on a MacBook Pro (M2 Max) with its own speakers and microphone (docs/AUDIO_PIPELINE.md):
/// * Friday's reply at the microphone: ≈ −44 dBFS without processing; with it, the room's floor (most frames silent).
/// * Audio of *other* apps (music, a video) is not cancelled: only what this engine plays is the reference.
/// * While it runs, any other capture of the same microphone goes almost silent (≈ −90 dBFS), so it must be the only
///   capture while it is on: the owner switches the microphone over to it (`SwitchableCaptureSource`).
/// * It costs ≈ 6 CPU points more than a plain capture, plus coreaudiod: on for conversations, off while Friday waits
///   for the wake word.
/// * The input format changes once, asynchronously, a few hundred milliseconds after the start (7 → 9 channels on that
///   Mac) and the tap stops delivering: the engine re-installs its tap on every configuration change, and a watchdog
///   re-installs it when the microphone has been silent for longer than one buffer should take.
public final class DuplexVoiceEngine: @unchecked Sendable {
    static let logger = Logger(subsystem: "com.alejandro.friday", category: "duplex-audio")

    /// Receives one buffer of echo-cancelled microphone audio (mono, channel 0 of the processed input). The pointer is
    /// only valid during the call. Called on the audio thread: copy and return.
    public typealias MicrophoneHandler = @Sendable (_ samples: UnsafeBufferPointer<Float>, _ sampleRate: Double, _ hostTime: HostTime) -> Void

    /// The format speech is scheduled in on `player` (the graph never changes while the engine runs).
    public static let outputSampleRate: Double = 48_000
    public let outputFormat = AVAudioFormat(standardFormatWithSampleRate: DuplexVoiceEngine.outputSampleRate, channels: 1)!

    public struct Status: Sendable, Equatable {
        public var isRunning = false
        /// Seconds from `start` to the first echo-cancelled buffer, for the last start.
        public var startupSeconds: Double?
        public var tapReinstalls = 0
        public var restarts = 0
        public var inputChannels = 0
        public var lastError: String?
    }

    public enum StartError: Error, LocalizedError, Equatable {
        case voiceProcessingUnavailable(String)
        case engineFailed(String)
        case noInput
        public var errorDescription: String? {
            switch self {
            case .voiceProcessingUnavailable(let detail): "Echo cancellation is not available on this audio device: \(detail)"
            case .engineFailed(let detail): "The echo-cancelling audio engine could not start: \(detail)"
            case .noInput: "The echo-cancelled microphone delivered no audio."
            }
        }
    }

    /// AVAudioEngine is not thread-safe: every engine operation runs on this queue.
    private let queue = DispatchQueue(label: "com.alejandro.friday.duplex", qos: .userInteractive)
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var handler: MicrophoneHandler?
    private var observer: NSObjectProtocol?
    private var watchdog: DispatchSourceTimer?
    private var lastInput = HostTime.now
    private var firstInput: HostTime?
    private var startedAt = HostTime.now
    private var status = Status()
    private var consecutiveFailures = 0
    /// Called (on the engine's queue) when the engine gave up: the owner returns to the plain microphone.
    public var onFailure: (@Sendable (String) -> Void)? {
        get { lock.withLock { failureHandler } }
        set { lock.withLock { failureHandler = newValue } }
    }
    private var failureHandler: (@Sendable (String) -> Void)?

    public init() {}

    deinit { queue.sync { tearDown() } }

    public var currentStatus: Status { lock.withLock { status } }
    public var isRunning: Bool { lock.withLock { status.isRunning } }

    /// The engine speech must be scheduled on while echo cancellation is on, with its player node. Nil when stopped.
    public var output: (engine: AVAudioEngine, player: AVAudioPlayerNode)? {
        lock.withLock {
            guard status.isRunning, let engine, let playerNode else { return nil }
            return (engine, playerNode)
        }
    }

    /// Starts the engine and waits (up to `timeout`) until echo-cancelled audio flows. `automaticGain` raises quiet
    /// speech (and the room's floor, ≈ 10 dB); off keeps levels comparable to the plain microphone.
    @discardableResult
    public func start(automaticGain: Bool = true, timeout: Duration = .milliseconds(1_500), handler: @escaping MicrophoneHandler) async throws -> Double {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                do {
                    try self.startOnQueue(automaticGain: automaticGain, handler: handler)
                    continuation.resume()
                } catch {
                    self.tearDown()
                    continuation.resume(throwing: error)
                }
            }
        }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if let seconds = lock.withLock({ status.startupSeconds }) { return seconds }
            try? await Task.sleep(for: .milliseconds(10))
        }
        stop()
        throw StartError.noInput
    }

    private func startOnQueue(automaticGain: Bool, handler: @escaping MicrophoneHandler) throws {
        tearDown()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        do {
            try input.setVoiceProcessingEnabled(true)
        } catch {
            throw StartError.voiceProcessingUnavailable(error.localizedDescription)
        }
        // Friday's voice must not push other apps down (the default ducks them hard); `MediaDucker` lowers music.
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        input.isVoiceProcessingAGCEnabled = automaticGain
        input.isVoiceProcessingInputMuted = false
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: outputFormat)
        // An explicit stereo connection: letting the engine pick the output's hardware format fails to initialise
        // (−10875) with voice processing on.
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: AVAudioFormat(standardFormatWithSampleRate: Self.outputSampleRate, channels: 2))
        lock.withLock {
            self.engine = engine
            self.playerNode = player
            self.handler = handler
            self.firstInput = nil
            self.startedAt = .now
            self.lastInput = .now
            self.status = Status()
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async { self?.configurationChanged() }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw StartError.engineFailed(error.localizedDescription)
        }
        // The tap goes on after the start: one installed before it is invalidated by the format change that follows.
        installTap()
        lock.withLock { status.isRunning = true }
        startWatchdog()
    }

    private func installTap() {
        guard let engine else { return }
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        lock.withLock { status.inputChannels = Int(format.channelCount) }
        // `nil`: the node's own (multi-channel) format. Asking for mono here makes the output unit fail to initialise.
        input.installTap(onBus: 0, bufferSize: 2_048, format: nil) { [weak self] buffer, time in
            guard let self, let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let count = Int(buffer.frameLength)
            let rate = buffer.format.sampleRate
            let hostTime = time.isHostTimeValid ? HostTime(ticks: time.hostTime) : HostTime.now.advanced(bySeconds: -Double(count) / rate)
            let deliver: MicrophoneHandler? = self.lock.withLock {
                self.lastInput = .now
                if self.firstInput == nil {
                    self.firstInput = .now
                    self.status.startupSeconds = HostTime.now.seconds(since: self.startedAt)
                }
                return self.handler
            }
            // Channel 0 is the processed (echo-cancelled) voice; the others are the array's raw channels and references.
            deliver?(UnsafeBufferPointer(start: channels[0], count: count), rate, hostTime)
        }
    }

    private func startWatchdog() {
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.checkInput() }
        timer.resume()
        watchdog = timer
    }

    private func checkInput() {
        guard let engine else { return }
        let silent = lock.withLock { HostTime.now.seconds(since: lastInput) }
        guard silent > 0.6 else { consecutiveFailures = 0; return }
        Self.logger.notice("echo-cancelled input silent for \(String(format: "%.2f", silent), privacy: .public) s: re-installing the tap")
        lock.withLock { status.tapReinstalls += 1; lastInput = .now }
        if !engine.isRunning { restart(engine) } else { installTap() }
        consecutiveFailures += 1
        if consecutiveFailures >= 6 { giveUp("no echo-cancelled input after repeated restarts") }
    }

    private func configurationChanged() {
        guard let engine else { return }
        Self.logger.info("duplex engine configuration changed (running: \(engine.isRunning, privacy: .public))")
        lock.withLock { status.tapReinstalls += 1 }
        if engine.isRunning { installTap() } else { restart(engine) }
    }

    private func restart(_ engine: AVAudioEngine) {
        lock.withLock { status.restarts += 1 }
        engine.prepare()
        do {
            try engine.start()
            installTap()
            if lock.withLock({ status.isRunning }) { playerNode?.play() }
        } catch {
            Self.logger.error("duplex engine could not restart: \(error.localizedDescription, privacy: .public)")
            lock.withLock { status.lastError = error.localizedDescription }
            consecutiveFailures += 1
            if consecutiveFailures >= 3 { giveUp(error.localizedDescription) }
        }
    }

    private func giveUp(_ reason: String) {
        Self.logger.error("echo cancellation gave up: \(reason, privacy: .public)")
        let failure = lock.withLock { () -> (@Sendable (String) -> Void)? in
            status.lastError = reason
            return failureHandler
        }
        tearDown()
        failure?(reason)
    }

    /// Stops the engine and releases the microphone and the output. Idempotent.
    public func stop() {
        queue.sync { tearDown() }
    }

    private func tearDown() {
        watchdog?.cancel()
        watchdog = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let (engine, player) = lock.withLock { () -> (AVAudioEngine?, AVAudioPlayerNode?) in
            let pair = (self.engine, self.playerNode)
            self.engine = nil
            self.playerNode = nil
            self.handler = nil
            status.isRunning = false
            return pair
        }
        player?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        consecutiveFailures = 0
    }
}

/// Where Friday's speech is played and whether the microphone hears it, for deciding whether echo cancellation is
/// worth turning on: headphones and AirPods do not leak speech into the microphone; built-in and external speakers do.
public enum SpeechOutputRoute: String, Sendable, Codable {
    case speakers
    case headphones
    case unknown

    /// Whether the microphone is likely to hear Friday's own voice.
    public var needsEchoCancellation: Bool { self != .headphones }
}
