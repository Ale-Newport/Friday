import Foundation
import os

/// Short recordings of the wake word, kept on this Mac only when the user turns it on (Settings ▸ Voice ▸ "Keep my
/// activations to improve recognition"), so the calibration can learn from how they really call Friday day to day.
///
/// * Only the ~2.3 s around an activation are kept — never continuous audio, never anything between activations.
/// * Each clip is labelled: `confirmed` (a command followed), `falseActivation` (the user said it was not for Friday:
///   "no era para ti", "that wasn't for you", or the wake-word check rejected it), `missed` (the user said "Jarvis" and
///   nothing happened, and asked Friday to keep the last few seconds: menu bar ▸ "It didn't hear me"), or `unconfirmed`.
/// * Bounded: the oldest clips go first beyond ``limit``. Everything can be listed and deleted from Settings.
/// * 16 kHz, 16-bit WAV files in Application Support/Friday/Voice/Activations, readable only by the user.
public actor ActivationSamples {
    public enum Label: String, Codable, Sendable { case unconfirmed, confirmed, falseActivation, missed }

    public struct Entry: Codable, Sendable, Identifiable, Equatable {
        public var id: String
        public var date: Date
        public var label: Label
        public var seconds: Double
    }

    static let logger = Logger(subsystem: "com.alejandro.friday", category: "activation-samples")
    public static let limit = 200
    public let directory: URL
    private var index: [Entry] = []
    private var loaded = false

    public init(directory: URL) { self.directory = directory }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: indexURL), let entries = try? JSONDecoder().decode([Entry].self, from: data) {
            index = entries.filter { FileManager.default.fileExists(atPath: url(of: $0.id).path) }
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
        } catch {
            Self.logger.error("could not save the activation index: \(error.localizedDescription, privacy: .public)")
        }
    }

    func url(of id: String) -> URL { directory.appendingPathComponent("\(id).wav") }

    /// Keeps one activation's audio (16 kHz mono); returns its id.
    @discardableResult
    public func add(_ samples: [Float], label: Label = .unconfirmed, date: Date = Date()) -> String? {
        load()
        guard samples.count >= 4_000 else { return nil }
        let id = "\(Int(date.timeIntervalSince1970 * 1000))"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try WAVWriter.write(samples: samples, sampleRate: 16_000, to: url(of: id))
        } catch {
            Self.logger.error("could not keep an activation: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        index.append(Entry(id: id, date: date, label: label, seconds: Double(samples.count) / 16_000))
        while index.count > Self.limit { remove(index[0].id, saving: false) }
        save()
        return id
    }

    public func setLabel(_ label: Label, for id: String) {
        load()
        guard let position = index.firstIndex(where: { $0.id == id }) else { return }
        index[position].label = label
        save()
    }

    /// The most recent clip, for "that wasn't for you" said right after an activation.
    public func latest() -> Entry? {
        load()
        return index.last
    }

    public func entries() -> [Entry] {
        load()
        return index
    }

    public func samples(of id: String) -> [Float]? {
        guard let data = try? Data(contentsOf: url(of: id)), data.count > 44 else { return nil }
        return data.dropFirst(44).withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float($0) / 32_767 } }
    }

    public func remove(_ id: String) { remove(id, saving: true) }

    private func remove(_ id: String, saving: Bool) {
        load()
        try? FileManager.default.removeItem(at: url(of: id))
        index.removeAll { $0.id == id }
        if saving { save() }
    }

    public func removeAll() {
        load()
        for entry in index { try? FileManager.default.removeItem(at: url(of: entry.id)) }
        index = []
        save()
    }

    /// The clips as a calibration's input: confirmed activations are the person's wake word, false ones are talk that
    /// must not wake Friday.
    public func trainingMaterial() -> (wakeWords: [[Float]], notWakeWords: [[Float]]) {
        load()
        // A missed activation is the person's word the detector did not hear: the most useful recording there is.
        let confirmed = index.filter { $0.label == .confirmed || $0.label == .missed }.compactMap { samples(of: $0.id) }
        let rejected = index.filter { $0.label == .falseActivation }.compactMap { samples(of: $0.id) }
        return (confirmed, rejected)
    }
}
