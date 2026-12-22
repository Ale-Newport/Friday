import Foundation
import FridayAssistant
import FridayAudio
import FridaySpeech
import os

/// Echo cancellation with macOS voice processing, for the length of a conversation (see `EchoCanceller`).
///
/// Measured on a MacBook Pro's speakers (docs/AUDIO_PIPELINE.md): Friday's reply reaches the raw microphone at about
/// −44 dBFS and the voice-processed one at the room's floor (−55 dBFS); Friday saying "Jarvis" woke the detector 2 times
/// in 6 instead of 5 (the rest is the reply-text rule in `Assistant.runSpeakingAndWatching`). Two constraints shape this class: voice processing silences any other capture of the same
/// microphone (so it replaces the plain capture instead of running next to it), and it cancels only what this process
/// plays through the same engine (so Friday's voice is routed through it; music from other apps is not removed).
final class VoiceProcessingEchoCanceller: EchoCanceller, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.alejandro.friday", category: "echo")
    private let duplex = DuplexVoiceEngine()
    private let capture: SwitchableCaptureSource
    private let player: SpeechPlayer
    private let lock = NSLock()
    private var current: EchoCancellationState = .off

    init(capture: SwitchableCaptureSource, player: SpeechPlayer) {
        self.capture = capture
        self.player = player
        duplex.onFailure = { [weak self] reason in self?.gaveUp(reason) }
    }

    var state: EchoCancellationState { lock.withLock { current } }

    /// Startup time, tap re-installs and restarts of the last run, for diagnostics.
    var status: DuplexVoiceEngine.Status { duplex.currentStatus }

    func begin() async -> EchoCancellationState {
        if state == .active { return .active }
        guard let output = SystemOutput.current(), Self.needsCancellation(output) else {
            set(.notNeeded)
            return .notNeeded
        }
        let duplex = duplex
        let alternate = SwitchableCaptureSource.Alternate(
            start: { handler in _ = try await duplex.start(automaticGain: true, handler: handler) },
            stop: { duplex.stop() },
            isRunning: { duplex.isRunning })
        do {
            try await capture.switchToAlternate(alternate)
        } catch {
            Self.logger.error("echo cancellation could not start: \(error.localizedDescription, privacy: .public)")
            set(.failed)
            return .failed
        }
        guard capture.mode == .alternate else {
            // The capture was restarted meanwhile (a device change): the plain microphone stays.
            set(.off)
            return .off
        }
        await player.setDuplexOutput(duplex)
        let seconds = capture.lastSwitchSeconds ?? 0
        Self.logger.info("echo cancellation on (\(output.name, privacy: .public), switch \(String(format: "%.2f", seconds), privacy: .public) s)")
        set(.active)
        return .active
    }

    func end() async {
        guard state != .off else { return }
        await player.setDuplexOutput(nil)
        capture.switchToMicrophone()
        set(.off)
        Self.logger.info("echo cancellation off")
    }

    /// The engine could not keep the microphone alive: the plain capture takes over again so the wake word keeps
    /// working; the conversation continues with the level-calibrated barge-in.
    private func gaveUp(_ reason: String) {
        set(.failed)
        let player = player, capture = capture
        Task {
            await player.setDuplexOutput(nil)
            capture.switchToMicrophone()
        }
    }

    private func set(_ state: EchoCancellationState) { lock.withLock { current = state } }

    /// Headphones have no echo, and voice processing on a Bluetooth headset would switch it to its low-quality
    /// call profile; every loudspeaker (built-in, external, a display, a Bluetooth speaker, AirPlay) needs it.
    static func needsCancellation(_ output: OutputDeviceState) -> Bool {
        switch output.kind {
        case .wiredHeadphones:
            return false
        case .bluetooth:
            let name = output.name.lowercased()
            let headsets = ["airpods", "headphone", "auricular", "buds", "beats", "wh-", "wf-", "qc", "bose", "earbud", "pods"]
            let speakers = ["speaker", "altavoz", "homepod", "soundlink", "boom", "jbl", "sonos", "flip", "charge"]
            if speakers.contains(where: name.contains) { return true }
            return !headsets.contains(where: name.contains)
        case .builtInSpeakers, .external, .airPlay, .virtual, .unknown:
            return true
        }
    }
}
