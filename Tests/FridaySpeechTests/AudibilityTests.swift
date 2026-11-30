import Foundation
import Testing
@testable import FridaySpeech

/// A pretend output device: the guard's rules without touching the Mac's real volume.
final class FakeOutput: OutputDeviceControlling, @unchecked Sendable {
    let lock = NSLock()
    var state: OutputDeviceState?
    var present = true
    var sets: [Float] = []
    var observers: [(Float?) -> Void] = []

    init(kind: OutputDeviceKind, volume: Float, muted: Bool = false, settable: Bool = true) {
        state = OutputDeviceState(id: 1, uid: "dev", name: "Test", kind: kind, volume: volume, muted: muted, canSetVolume: settable)
    }

    func current() -> OutputDeviceState? { lock.withLock { present ? state : nil } }
    func volume(ofDeviceWithUID uid: String) -> Float? { lock.withLock { present ? state?.volume : nil } }
    func setVolume(_ value: Float, ofDeviceWithUID uid: String) -> Bool {
        lock.withLock { state?.volume = value; sets.append(value) }
        return true
    }
    func setMuted(_ muted: Bool, ofDeviceWithUID uid: String) -> Bool {
        lock.withLock { state?.muted = muted }
        return true
    }
    func observeVolume(ofDeviceWithUID uid: String, _ changed: @escaping @Sendable (Float?) -> Void) -> AnyObject? {
        lock.withLock { observers.append(changed) }
        return NSObject()
    }
    /// The user moving the slider.
    func userSets(_ value: Float) {
        let observers = lock.withLock { () -> [(Float?) -> Void] in state?.volume = value; return self.observers }
        for observer in observers { observer(value) }
    }
    var volume: Float? { lock.withLock { state?.volume } }
    var muted: Bool? { lock.withLock { state?.muted } }
}

@Suite struct OutputVolumeGuardTests {
    func record() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("friday-volume-\(UUID().uuidString).json") }
    func policy(raise: Bool = true, muted: Bool = false) -> AudibilityPolicy {
        var policy = AudibilityPolicy()
        policy.raiseSystemVolume = raise
        policy.evenWhenMuted = muted
        return policy
    }

    @Test(arguments: [Float(0), 0.05, 0.2, 0.5, 1.0])
    func builtInSpeakersAtEveryStartingVolume(start: Float) async {
        let device = FakeOutput(kind: .builtInSpeakers, volume: start)
        let url = record()
        let p = policy()
        let guardian = OutputVolumeGuard(recordURL: url, device: device) { p }
        await guardian.begin()
        let floor = p.speechFloor(for: .builtInSpeakers)!
        if start < floor {
            #expect(device.volume == floor, "raised to the speakers' speech floor")
            #expect(FileManager.default.fileExists(atPath: url.path), "the original is recorded before anything changes")
        } else {
            #expect(device.volume == start, "a loud enough volume is never touched")
            #expect(device.sets.isEmpty)
        }
        await guardian.restoreNow()
        #expect(device.volume == start, "and put back afterwards")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func nothingChangesWithoutConsent() async {
        let device = FakeOutput(kind: .builtInSpeakers, volume: 0.05)
        let guardian = OutputVolumeGuard(recordURL: record(), device: device) { AudibilityPolicy() }   // off by default
        await guardian.begin()
        #expect(device.sets.isEmpty)
        #expect(await guardian.lastDecision == .notAllowed(.builtInSpeakers, 0.05))
    }

    @Test func headphonesAreNeverBoostedLikeSpeakers() async {
        for kind in [OutputDeviceKind.wiredHeadphones, .bluetooth] {
            let device = FakeOutput(kind: kind, volume: 0)
            let p = policy()
            var louder = p
            louder.preference = 1.5
            let loud = louder
            let guardian = OutputVolumeGuard(recordURL: record(), device: device) { loud }
            await guardian.begin()
            let raised = device.volume ?? 1
            #expect(raised <= AudibilityPolicy.ceilings[kind]!, "\(kind) capped at its safety ceiling")
            #expect(raised < p.speechFloor(for: .builtInSpeakers)!, "\(kind) gets less than the speakers")
            await guardian.restoreNow()
            #expect(device.volume == 0)
        }
    }

    @Test func airPlayAndVirtualOutputsAreLeftAlone() async {
        for kind in [OutputDeviceKind.airPlay, .virtual] {
            let device = FakeOutput(kind: kind, volume: 0)
            let guardian = OutputVolumeGuard(recordURL: record(), device: device) { policy() }
            await guardian.begin()
            #expect(device.sets.isEmpty)
        }
    }

    @Test func aMuteIsRespectedUnlessAllowed() async {
        let device = FakeOutput(kind: .builtInSpeakers, volume: 0.6, muted: true)
        let guardian = OutputVolumeGuard(recordURL: record(), device: device) { policy() }
        await guardian.begin()
        #expect(device.muted == true)
        #expect(await guardian.lastDecision == .mutedRespected(.builtInSpeakers))

        let allowed = FakeOutput(kind: .builtInSpeakers, volume: 0.6, muted: true)
        let permissive = OutputVolumeGuard(recordURL: record(), device: allowed) { policy(muted: true) }
        await permissive.begin()
        #expect(allowed.muted == false)
        #expect((allowed.volume ?? 1) <= AudibilityPolicy.ceilings[.builtInSpeakers]!, "unmuted at a safe level, not at the old 60 %")
        await permissive.restoreNow()
        #expect(allowed.muted == true)
        #expect(allowed.volume == 0.6)
    }

    @Test func theUsersOwnChangeDuringSpeechIsKept() async throws {
        let device = FakeOutput(kind: .builtInSpeakers, volume: 0.05)
        let guardian = OutputVolumeGuard(recordURL: record(), device: device) { policy() }
        await guardian.begin()
        device.userSets(0.8)
        try await Task.sleep(for: .milliseconds(50))   // the listener hops onto the actor
        await guardian.restoreNow()
        #expect(device.volume == 0.8)
    }

    @Test func backToBackPhrasesDoNotBounceTheVolume() async throws {
        let device = FakeOutput(kind: .builtInSpeakers, volume: 0.1)
        let guardian = OutputVolumeGuard(recordURL: record(), device: device) { policy() }
        await guardian.begin()
        await guardian.end(after: .milliseconds(200))
        await guardian.begin()                          // the next phrase, within the delay
        try await Task.sleep(for: .milliseconds(300))
        #expect(device.volume == 0.4, "still raised")
        await guardian.end(after: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(200))
        #expect(device.volume == 0.1)
        #expect(device.sets == [0.4, 0.1])
    }

    @Test func aDeviceThatDisappearsIsNotTouchedAgain() async {
        let device = FakeOutput(kind: .bluetooth, volume: 0.02)
        let guardian = OutputVolumeGuard(recordURL: record(), device: device) { policy() }
        await guardian.begin()
        device.present = false                          // AirPods taken out mid-sentence
        await guardian.restoreNow()
        #expect(device.sets.count == 1)
    }

    @Test func aRecordLeftByACrashIsRestoredAtLaunchOnlyIfUntouched() async throws {
        let url = record()
        let device = FakeOutput(kind: .builtInSpeakers, volume: 0.05)
        do {
            let guardian = OutputVolumeGuard(recordURL: url, device: device) { policy() }
            await guardian.begin()                       // ... and Friday is killed here
        }
        #expect(OutputVolumeGuard.restore(fromRecordAt: url, device: device))
        #expect(device.volume == 0.05)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        let other = FakeOutput(kind: .builtInSpeakers, volume: 0.05)
        let url2 = record()
        do {
            let guardian = OutputVolumeGuard(recordURL: url2, device: other) { policy() }
            await guardian.begin()
        }
        other.userSets(0.7)                              // the user changed it before Friday came back
        #expect(!OutputVolumeGuard.restore(fromRecordAt: url2, device: other))
        #expect(other.volume == 0.7)
    }
}

@Suite struct SpeechLoudnessTests {
    func tone(_ amplitude: Float, seconds: Double = 0.5, rate: Int = 24_000) -> [Float] {
        (0..<Int(Double(rate) * seconds)).map { amplitude * sinf(2 * .pi * 220 * Float($0) / Float(rate)) }
    }

    @Test func quietAndLoudVoicesComeOutAtTheSameLevel() {
        var a = SpeechLoudness(), b = SpeechLoudness()
        let quiet = a.process(tone(0.05), sampleRate: 24_000, isPhraseStart: true, isPhraseEnd: false)
        let loud = b.process(tone(0.6), sampleRate: 24_000, isPhraseStart: true, isPhraseEnd: false)
        let dq = SpeechLoudness.voicedDecibels(quiet)!, dl = SpeechLoudness.voicedDecibels(loud)!
        #expect(abs(dq - dl) < 1.5, "\(dq) vs \(dl) dB")
    }

    @Test func peaksNeverExceedTheCeiling() {
        var leveler = SpeechLoudness(targetDecibels: -6)
        var signal = tone(0.2)
        signal[1_000] = 1.0                              // a spike
        let out = leveler.process(signal, sampleRate: 24_000, isPhraseStart: false, isPhraseEnd: false)
        #expect(out.allSatisfy { abs($0) <= 0.89 + 1e-6 })
    }

    @Test func phrasesFadeInWithoutAClick() {
        var leveler = SpeechLoudness()
        let out = leveler.process([Float](repeating: 0.3, count: 4_800), sampleRate: 24_000, isPhraseStart: true, isPhraseEnd: true)
        #expect(abs(out.first ?? 1) < 0.01)
        #expect(abs(out.last ?? 1) < 0.01)
    }

    @Test func silenceStaysSilent() {
        var leveler = SpeechLoudness()
        let out = leveler.process([Float](repeating: 0, count: 2_400), sampleRate: 24_000, isPhraseStart: true, isPhraseEnd: false)
        #expect(out.allSatisfy { $0 == 0 })
    }
}

@Suite struct ProgressiveMP3Tests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/tones-24k-48kbps.mp3")

    /// Fed in network-sized pieces, the decoder hands out exactly the samples decoding the whole file gives.
    @Test(arguments: [720, 1_440, 4_096])
    func streamedDecodingEqualsDecodingTheWholeFile(piece: Int) throws {
        let data = try Data(contentsOf: Self.fixture)
        let whole = try NeuralTextToSpeech.decode(data)
        var decoder = ProgressiveMP3Decoder()
        var streamed: [Float] = []
        var chunks = 0
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + piece)
            if let chunk = try decoder.append(data.subdata(in: offset..<end)) { streamed += chunk.samples; chunks += 1 }
            offset = end
        }
        if let chunk = try decoder.finish() { streamed += chunk.samples; chunks += 1 }
        #expect(chunks >= 2, "audio is handed out before the whole file has arrived")
        #expect(streamed.count == whole.samples.count)
        let worst = zip(streamed, whole.samples).map { abs($0 - $1) }.max() ?? 1
        #expect(worst < 1e-4)
    }
}

/// The guard on this Mac's real output, through Core Audio (opt-in: `FRIDAY_VOLUME_HW_TEST=1 swift test --filter
/// OutputVolumeHardwareTests`). Only on the built-in speakers, nothing is played, the volume never goes above the
/// speakers' speech floor, and the original volume and mute are put back at the end.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["FRIDAY_VOLUME_HW_TEST"] == "1", "changes the Mac's volume: opt-in"))
struct OutputVolumeHardwareTests {
    let device = SystemOutputController()

    func withOriginalRestored(_ body: (OutputDeviceState) async throws -> Void) async throws {
        guard let state = device.current(), state.kind == .builtInSpeakers, state.canSetVolume, let original = state.volume else {
            Issue.record("needs the built-in speakers as the output")
            return
        }
        defer {
            device.setVolume(original, ofDeviceWithUID: state.uid)
            device.setMuted(state.muted ?? false, ofDeviceWithUID: state.uid)
        }
        try await body(state)
    }

    @Test func raisesAndRestoresAtLowStartingVolumes() async throws {
        try await withOriginalRestored { state in
            let policy = { () -> AudibilityPolicy in var p = AudibilityPolicy(); p.raiseSystemVolume = true; return p }()
            let floor = policy.speechFloor(for: .builtInSpeakers)!
            for start: Float in [0, 0.05, 0.2] {
                device.setMuted(false, ofDeviceWithUID: state.uid)
                device.setVolume(start, ofDeviceWithUID: state.uid)
                let measuredStart = device.volume(ofDeviceWithUID: state.uid) ?? -1
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("friday-hw-\(UUID().uuidString).json")
                let guardian = OutputVolumeGuard(recordURL: url, device: device) { policy }
                await guardian.begin()
                let during = device.volume(ofDeviceWithUID: state.uid) ?? -1
                #expect(abs(during - floor) < 0.02, "start \(start): raised to \(during)")
                await guardian.restoreNow()
                let after = device.volume(ofDeviceWithUID: state.uid) ?? -1
                #expect(abs(after - measuredStart) < 0.02, "start \(start): restored to \(after), expected \(measuredStart)")
            }
        }
    }

    @Test func aRealUserChangeIsSeenAndKept() async throws {
        try await withOriginalRestored { state in
            let policy = { () -> AudibilityPolicy in var p = AudibilityPolicy(); p.raiseSystemVolume = true; return p }()
            device.setMuted(false, ofDeviceWithUID: state.uid)
            device.setVolume(0.05, ofDeviceWithUID: state.uid)
            let guardian = OutputVolumeGuard(recordURL: FileManager.default.temporaryDirectory.appendingPathComponent("friday-hw-\(UUID().uuidString).json"), device: device) { policy }
            await guardian.begin()
            device.setVolume(0.3, ofDeviceWithUID: state.uid)     // as the volume keys would
            try await Task.sleep(for: .milliseconds(300))           // Core Audio notifies on its own queue
            await guardian.restoreNow()
            let after = device.volume(ofDeviceWithUID: state.uid) ?? -1
            #expect(abs(after - 0.3) < 0.02, "the user's 0.3 was kept (got \(after))")
        }
    }

    @Test func aCrashRecordIsRestoredFromTheRealDevice() async throws {
        try await withOriginalRestored { state in
            let policy = { () -> AudibilityPolicy in var p = AudibilityPolicy(); p.raiseSystemVolume = true; return p }()
            device.setMuted(false, ofDeviceWithUID: state.uid)
            device.setVolume(0.1, ofDeviceWithUID: state.uid)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("friday-hw-\(UUID().uuidString).json")
            do {
                let guardian = OutputVolumeGuard(recordURL: url, device: device) { policy }
                await guardian.begin()
            }
            #expect(OutputVolumeGuard.restore(fromRecordAt: url, device: device))
            #expect(abs((device.volume(ofDeviceWithUID: state.uid) ?? -1) - 0.1) < 0.02)
        }
    }
}
