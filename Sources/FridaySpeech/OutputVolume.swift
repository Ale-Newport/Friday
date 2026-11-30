import AudioToolbox
import CoreAudio
import Foundation
import os

// MARK: - The output device

/// What kind of thing Friday's voice comes out of: decides how loud is safe.
public enum OutputDeviceKind: String, Codable, Sendable, CaseIterable {
    case builtInSpeakers, wiredHeadphones, bluetooth, external, airPlay, virtual, unknown

    /// Headphones of any kind: never boosted aggressively.
    public var isPersonal: Bool { self == .wiredHeadphones || self == .bluetooth }
}

public struct OutputDeviceState: Sendable, Equatable {
    public var id: AudioObjectID
    public var uid: String
    public var name: String
    public var kind: OutputDeviceKind
    /// The device's main volume, 0…1 (nil when the device has no volume control, e.g. HDMI to a TV).
    public var volume: Float?
    public var muted: Bool?
    public var canSetVolume: Bool
}

/// Reads and sets the default output device's volume through Core Audio (the same control as the menu-bar slider).
public enum SystemOutput {
    static let logger = Logger(subsystem: "com.alejandro.friday", category: "output-volume")

    public static func defaultDevice() -> AudioObjectID? {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    public static func device(withUID uid: String) -> AudioObjectID? {
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { string(of: $0, kAudioDevicePropertyDeviceUID) == uid }
    }

    public static func state(of id: AudioObjectID) -> OutputDeviceState {
        let uid = string(of: id, kAudioDevicePropertyDeviceUID) ?? "\(id)"
        let name = string(of: id, kAudioObjectPropertyName) ?? "Output"
        return OutputDeviceState(id: id, uid: uid, name: name, kind: kind(of: id, name: name), volume: volume(of: id), muted: muted(of: id), canSetVolume: isVolumeSettable(id))
    }

    public static func current() -> OutputDeviceState? { defaultDevice().map(state(of:)) }

    static func kind(of id: AudioObjectID, name: String) -> OutputDeviceKind {
        guard let transport = uint32(of: id, kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal) else { return .unknown }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            // The built-in output is one device with two sources: the speakers ('ispk') and the headphone jack ('hdpn').
            if let source = uint32(of: id, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput), source == fourCC("hdpn") {
                return .wiredHeadphones
            }
            return name.localizedCaseInsensitiveContains("headphone") || name.localizedCaseInsensitiveContains("auricular") ? .wiredHeadphones : .builtInSpeakers
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeAirPlay:
            return .airPlay
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate:
            return .virtual
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI:
            return .external
        default:
            return .unknown
        }
    }

    // The "virtual main volume" is the menu-bar slider: one value for all channels, which Core Audio maps onto them.
    static var volumeAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    public static func volume(of id: AudioObjectID) -> Float? {
        var address = volumeAddress
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func isVolumeSettable(_ id: AudioObjectID) -> Bool {
        var address = volumeAddress
        guard AudioObjectHasProperty(id, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
    }

    @discardableResult
    public static func setVolume(_ value: Float, of id: AudioObjectID) -> Bool {
        var address = volumeAddress
        var v = Float32(min(1, max(0, value)))
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        if status != noErr { logger.error("setting the output volume failed (\(status))") }
        return status == noErr
    }

    public static func muted(of id: AudioObjectID) -> Bool? {
        uint32(of: id, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput).map { $0 != 0 }
    }

    @discardableResult
    public static func setMuted(_ muted: Bool, of id: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return false }
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    static func uint32(of id: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func string(of id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func fourCC(_ text: String) -> UInt32 { text.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
}

// MARK: - Device access (a protocol, so the guard's rules can be tested without touching the real output)

public protocol OutputDeviceControlling: Sendable {
    func current() -> OutputDeviceState?
    func volume(ofDeviceWithUID uid: String) -> Float?
    @discardableResult func setVolume(_ value: Float, ofDeviceWithUID uid: String) -> Bool
    @discardableResult func setMuted(_ muted: Bool, ofDeviceWithUID uid: String) -> Bool
    /// Calls `changed` whenever the device's volume changes (from anyone); returns a token that stops it when released.
    func observeVolume(ofDeviceWithUID uid: String, _ changed: @escaping @Sendable (Float?) -> Void) -> AnyObject?
}

/// The real thing: the default output device through Core Audio.
public struct SystemOutputController: OutputDeviceControlling {
    public init() {}
    public func current() -> OutputDeviceState? { SystemOutput.current() }
    public func volume(ofDeviceWithUID uid: String) -> Float? { SystemOutput.device(withUID: uid).flatMap(SystemOutput.volume(of:)) }
    public func setVolume(_ value: Float, ofDeviceWithUID uid: String) -> Bool {
        guard let id = SystemOutput.device(withUID: uid) else { return false }
        return SystemOutput.setVolume(value, of: id)
    }
    public func setMuted(_ muted: Bool, ofDeviceWithUID uid: String) -> Bool {
        guard let id = SystemOutput.device(withUID: uid) else { return false }
        return SystemOutput.setMuted(muted, of: id)
    }
    public func observeVolume(ofDeviceWithUID uid: String, _ changed: @escaping @Sendable (Float?) -> Void) -> AnyObject? {
        guard let id = SystemOutput.device(withUID: uid) else { return nil }
        return VolumeListener(id: id, changed: changed)
    }

    final class VolumeListener: @unchecked Sendable {
        let id: AudioObjectID
        let block: AudioObjectPropertyListenerBlock
        init?(id: AudioObjectID, changed: @escaping @Sendable (Float?) -> Void) {
            self.id = id
            block = { _, _ in changed(SystemOutput.volume(of: id)) }
            var address = SystemOutput.volumeAddress
            guard AudioObjectAddPropertyListenerBlock(id, &address, DispatchQueue.global(qos: .utility), block) == noErr else { return nil }
        }
        deinit {
            var address = SystemOutput.volumeAddress
            AudioObjectRemovePropertyListenerBlock(id, &address, DispatchQueue.global(qos: .utility), block)
        }
    }
}

// MARK: - Policy

/// How loud Friday may make itself, per kind of output. Off unless the user turns it on (it changes the Mac's volume).
public struct AudibilityPolicy: Codable, Sendable, Hashable {
    /// The user's consent to raise the system volume while Friday speaks (Settings ▸ Voice).
    public var raiseSystemVolume = false
    /// Also when the output is muted (otherwise a mute is respected and Friday shows its reply instead).
    public var evenWhenMuted = false
    /// Lower music and other media while Friday listens and speaks.
    public var duckMedia = true
    /// The user's preferred speech loudness, 0.5…1.5 (scales the floors, within the safety ceilings).
    public var preference: Float = 1

    /// The volume Friday needs to be heard comfortably on each kind of output.
    public static let floors: [OutputDeviceKind: Float] = [
        .builtInSpeakers: 0.40, .external: 0.35, .wiredHeadphones: 0.22, .bluetooth: 0.25, .unknown: 0.30,
    ]
    /// Never above this, whatever the preference (headphones above all: no surprise in someone's ears).
    public static let ceilings: [OutputDeviceKind: Float] = [
        .builtInSpeakers: 0.65, .external: 0.55, .wiredHeadphones: 0.35, .bluetooth: 0.38, .unknown: 0.40,
    ]

    public init() {}

    /// The volume to use while speaking on `kind`, or nil when this kind is never changed (AirPlay, virtual devices).
    public func speechFloor(for kind: OutputDeviceKind) -> Float? {
        guard let floor = Self.floors[kind], let ceiling = Self.ceilings[kind] else { return nil }
        return min(ceiling, max(0.05, floor * min(1.5, max(0.5, preference))))
    }
}

// MARK: - The guard

/// Makes sure Friday is heard when the Mac's volume is very low — only with the user's consent, only while Friday speaks,
/// never louder than is safe for the device, and always putting things back:
///
/// 1. `begin()` reads the default output device. If its volume is below the speech floor for that kind of device (and
///    a mute is respected unless the user allowed otherwise), it records the original state in a file *first*, then
///    raises the volume to the floor.
/// 2. While raised, a Core Audio listener watches the volume: if anyone else changes it (the user pressing a volume
///    key), that is the user's choice and nothing is restored over it.
/// 3. `end()` (after the last phrase, with a short delay so back-to-back phrases do not bounce the volume and Bluetooth
///    latency is covered) restores the original volume and mute — on the original device, even if the default output
///    changed meanwhile — and deletes the record.
/// 4. After a crash or force-quit mid-sentence, `recoverAfterCrash()` (at launch) finds the record and restores the
///    device if it is still at the volume Friday set.
public actor OutputVolumeGuard {
    struct Record: Codable, Equatable {
        var uid: String
        var original: Float
        var originalMuted: Bool?
        var raisedTo: Float
        var date: Date
    }

    private let policy: @Sendable () -> AudibilityPolicy
    private let recordURL: URL
    private let device: any OutputDeviceControlling
    private var raised: Record?
    private var listener: AnyObject?
    private var userOverrode = false
    private var pendingEnd: Task<Void, Never>?
    private var depth = 0
    /// What happened at the last `begin()` (diagnostics, the HUD's "muted" hint, tests).
    public private(set) var lastDecision: Decision = .none

    public enum Decision: Sendable, Equatable {
        case none
        case loudEnough(OutputDeviceKind, Float)
        case raised(OutputDeviceKind, from: Float, to: Float)
        case notAllowed(OutputDeviceKind, Float)
        case mutedRespected(OutputDeviceKind)
        case unsupported(OutputDeviceKind)
    }

    public init(recordURL: URL, device: any OutputDeviceControlling = SystemOutputController(), policy: @escaping @Sendable () -> AudibilityPolicy) {
        self.recordURL = recordURL
        self.device = device
        self.policy = policy
    }

    /// Called before Friday speaks. Nested calls are counted; the volume is restored after the last `end()`.
    public func begin() {
        depth += 1
        pendingEnd?.cancel()
        pendingEnd = nil
        guard raised == nil, depth == 1 else { return }
        guard let state = device.current() else { lastDecision = .none; return }
        let policy = policy()
        guard let floor = policy.speechFloor(for: state.kind), state.canSetVolume, let volume = state.volume else {
            lastDecision = .unsupported(state.kind)
            return
        }
        let muted = state.muted ?? false
        if volume >= floor, !muted { lastDecision = .loudEnough(state.kind, volume); return }
        guard policy.raiseSystemVolume else { lastDecision = .notAllowed(state.kind, muted ? 0 : volume); return }
        // A mute with the slider up is the user's explicit mute key: respected unless they allowed otherwise. A slider at
        // zero is "0 %", which is what the user asked Friday to speak through.
        if muted, volume >= 0.02, !policy.evenWhenMuted { lastDecision = .mutedRespected(state.kind); return }
        // Never *lower* a volume that is merely muted: unmuting at the user's level is enough when it is above the floor.
        let target = max(floor, muted ? min(volume, AudibilityPolicy.ceilings[state.kind] ?? floor) : floor)
        let record = Record(uid: state.uid, original: volume, originalMuted: state.muted, raisedTo: target, date: Date())
        guard save(record) else { return }   // no record, no change: a crash must always be recoverable
        raised = record
        userOverrode = false
        if muted { device.setMuted(false, ofDeviceWithUID: state.uid) }
        if abs(volume - target) > 0.005 { device.setVolume(target, ofDeviceWithUID: state.uid) }
        listener = device.observeVolume(ofDeviceWithUID: state.uid) { [weak self] now in
            Task { await self?.volumeChanged(now, expected: target) }
        }
        lastDecision = .raised(state.kind, from: muted ? 0 : volume, to: target)
        SystemOutput.logger.info("raised \(state.kind.rawValue, privacy: .public) volume \(volume) → \(target) while speaking")
    }

    /// Called when Friday stops speaking (finished or interrupted). Restores after `delay`, unless speech begins again.
    public func end(after delay: Duration = .milliseconds(400)) {
        depth = max(0, depth - 1)
        guard depth == 0, raised != nil else { return }
        pendingEnd?.cancel()
        pendingEnd = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.restore()
        }
    }

    /// Restores at once (app quitting, tests).
    public func restoreNow() {
        pendingEnd?.cancel()
        depth = 0
        restore()
    }

    private func restore() {
        guard let record = raised else { return }
        listener = nil
        raised = nil
        defer { remove() }
        guard !userOverrode else {
            SystemOutput.logger.info("the volume was changed during speech; leaving the user's setting")
            return
        }
        // Gone (unplugged headphones), or changed behind our back: leave it.
        guard let now = device.volume(ofDeviceWithUID: record.uid), abs(now - record.raisedTo) <= 0.02 else { return }
        device.setVolume(record.original, ofDeviceWithUID: record.uid)
        if record.originalMuted == true { device.setMuted(true, ofDeviceWithUID: record.uid) }
    }

    /// At launch: a record left behind means Friday stopped mid-sentence; put the device back if nobody touched it.
    public func recoverAfterCrash() {
        Self.restore(fromRecordAt: recordURL, device: device)
    }

    /// Synchronous, for quit paths that cannot wait for the actor (and for launch): restores what the record says if
    /// the device is still at the volume Friday set, then deletes the record. Returns whether a volume was restored.
    @discardableResult
    public nonisolated static func restore(fromRecordAt url: URL, device: any OutputDeviceControlling = SystemOutputController()) -> Bool {
        guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(Record.self, from: data) else { return false }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let now = device.volume(ofDeviceWithUID: record.uid), abs(now - record.raisedTo) <= 0.02 else { return false }
        device.setVolume(record.original, ofDeviceWithUID: record.uid)
        if record.originalMuted == true { device.setMuted(true, ofDeviceWithUID: record.uid) }
        SystemOutput.logger.notice("restored the output volume Friday had raised")
        return true
    }

    public var isRaised: Bool { raised != nil }

    private func volumeChanged(_ now: Float?, expected: Float) {
        guard raised != nil, let now, abs(now - expected) > 0.02 else { return }
        userOverrode = true
    }

    // MARK: The record

    private func save(_ record: Record) -> Bool {
        do {
            try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
            return true
        } catch {
            SystemOutput.logger.error("could not record the original volume; not changing it: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func remove() { try? FileManager.default.removeItem(at: recordURL) }
}
