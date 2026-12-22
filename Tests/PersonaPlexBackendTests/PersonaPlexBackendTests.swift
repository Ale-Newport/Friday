import AVFoundation
import Foundation
import FridayAssistant
import FridayCore
import FridaySpeech
import Testing
@testable import PersonaPlexBackend

struct PersonaPlexWireFormatTests {
    @Test func framesSurviveArbitrarySplits() {
        let audio = [Float](repeating: 0.25, count: 1920).withUnsafeBufferPointer { Data(buffer: $0) }
        let event = Data(#"{"event":"text","text":"Hello"}"#.utf8)
        let stream = HelperFrameDecoder.encode(kind: 1, payload: audio) + HelperFrameDecoder.encode(kind: 2, payload: event)
            + HelperFrameDecoder.encode(kind: 2, payload: Data())
        for chunkSize in [1, 3, 5, 7, 100, 4096, stream.count] {
            var decoder = HelperFrameDecoder()
            var frames: [HelperFrame] = []
            var offset = 0
            while offset < stream.count {
                let end = min(stream.count, offset + chunkSize)
                frames += decoder.append(Data(stream[offset..<end]))
                offset = end
            }
            #expect(frames.map(\.kind) == [1, 2, 2], "chunk size \(chunkSize)")
            #expect(frames.first?.payload == audio)
            #expect(HelperEvent(frames[1].payload)?.string("text") == "Hello")
            #expect(frames[2].payload.isEmpty)
        }
    }

    @Test func eventsReadNumbersAndIgnoreJunk() {
        let stats = HelperEvent(Data(#"{"event":"stats","step_ms":96.5,"backlog_ms":120}"#.utf8))
        #expect(stats?.name == "stats")
        #expect(stats?.number("step_ms") == 96.5)
        #expect(HelperEvent(Data("not json".utf8)) == nil)
        #expect(HelperEvent(Data(#"{"no":"event"}"#.utf8)) == nil)
    }
}

struct PersonaPlexInstallationTests {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("personaplex-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A Hugging Face cache with one complete snapshot, its files linked to blobs as the hub lays them out.
    private func makeHub(in root: URL) throws -> URL {
        let repo = root.appendingPathComponent("hub/models--aufklarer--PersonaPlex-7B-MLX-4bit")
        let snapshot = repo.appendingPathComponent("snapshots/abc123")
        let blobs = repo.appendingPathComponent("blobs")
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        for (index, file) in PersonaPlexInstallation.requiredFiles.enumerated() {
            let blob = blobs.appendingPathComponent("blob\(index)")
            try Data(repeating: 1, count: 100 + index).write(to: blob)
            let link = snapshot.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: blob)
        }
        return root.appendingPathComponent("hub")
    }

    @Test func findsAndLinksACopyAlreadyOnThisMacWithoutCopyingIt() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = try makeHub(in: root)
        let snapshot = try #require(PersonaPlexInstallation.existingDownload(hubRoot: hub))
        let installation = PersonaPlexInstallation(helper: nil, cacheRoot: root.appendingPathComponent("Friday/Models/PersonaPlex"))
        #expect(!installation.modelIsInstalled)
        try installation.link(from: snapshot)
        #expect(installation.modelIsInstalled)
        // Folders are real (speech-swift does not follow a linked folder); files are links (no space used).
        let voices = installation.modelDirectory.appendingPathComponent("voices")
        let voiceAttributes = try FileManager.default.attributesOfItem(atPath: voices.path)
        #expect(voiceAttributes[.type] as? FileAttributeType == .typeDirectory)
        let file = installation.modelDirectory.appendingPathComponent("config.json")
        #expect((try FileManager.default.attributesOfItem(atPath: file.path))[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(installation.modelBytes == Int64(PersonaPlexInstallation.requiredFiles.indices.map { 100 + $0 }.reduce(0, +)))
        // Removing it removes Friday's links only, never the download it points to.
        try installation.removeModel()
        #expect(!installation.modelIsInstalled)
        #expect(PersonaPlexInstallation.existingDownload(hubRoot: hub) != nil)
    }

    @Test func anIncompleteDownloadIsNotUsed() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = try makeHub(in: root)
        let snapshot = try #require(PersonaPlexInstallation.existingDownload(hubRoot: hub))
        try FileManager.default.removeItem(at: snapshot.appendingPathComponent("temporal.safetensors"))
        #expect(PersonaPlexInstallation.existingDownload(hubRoot: hub) == nil)
    }

    @Test func withoutTheHelperItIsNotOfferedAndSaysHowToBuildIt() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = PersonaPlexProvider(installation: PersonaPlexInstallation(helper: nil, cacheRoot: root))
        #expect(!(await provider.availability().isAvailable))
        guard case .cannotInstall = await provider.installState() else {
            Issue.record("expected cannotInstall")
            return
        }
        // It is honest about itself: English only, no transcript of the person, no tools.
        #expect(provider.capabilities.languages == [.en])
        #expect(!provider.capabilities.transcribesUser)
        #expect(!provider.capabilities.toolCalling)
        #expect(provider.capabilities.deliversAudio)
    }

    @Test func aHelperWithoutItsMetalKernelsIsIncomplete() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("friday-personaplex")
        try Data("#!/bin/sh\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        var installation = PersonaPlexInstallation(helper: helper, cacheRoot: root)
        #expect(!installation.helperIsComplete)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("Resources/mlx.metallib"))
        installation.helper = helper
        #expect(installation.helperIsComplete)
    }
}

/// The real helper and model, driven from a WAV file: frames are counted, never played. Opt-in, since it needs the
/// helper (`make personaplex`), the model and ~8 GB of memory:
///   FRIDAY_PERSONAPLEX_E2E=<cache root with the model> FRIDAY_PERSONAPLEX_WAV=<question.wav> swift test --filter PersonaPlexEndToEnd
struct PersonaPlexEndToEndTests {
    static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["FRIDAY_PERSONAPLEX_E2E"] != nil && environment["FRIDAY_PERSONAPLEX_WAV"] != nil))
    func answersAQuestionFromAFile() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var installation = PersonaPlexInstallation.locate(repositoryRoot: root, applicationSupport: FileManager.default.temporaryDirectory)
        installation.cacheRoot = URL(fileURLWithPath: try #require(Self.environment["FRIDAY_PERSONAPLEX_E2E"]))
        try #require(installation.helperIsComplete && installation.modelIsInstalled)
        let provider = PersonaPlexProvider(installation: installation, idleTimeout: .seconds(5))
        let samples = try Self.read16k(URL(fileURLWithPath: try #require(Self.environment["FRIDAY_PERSONAPLEX_WAV"])))
        let session = try await provider.startSession(language: .en)

        let collector = Task { () -> (frames: Int, voiced: Int, text: String, failure: String?) in
            var frames = 0, voiced = 0, text = "", failure: String?
            let began = ContinuousClock.now
            for await event in session.events {
                if Self.environment["FRIDAY_PERSONAPLEX_TRACE"] != nil {
                    let t = began.duration(to: .now)
                    switch event {
                    case .assistantAudio: if frames % 10 == 0 { print("trace \(t) audio #\(frames)") }
                    default: print("trace \(t) \(event)")
                    }
                }
                switch event {
                case .assistantAudio(let chunk):
                    frames += 1
                    if ProviderVoiceRMS.of(chunk.samples) > 0.008 { voiced += 1 }
                case .assistantSpeech(_, let words): text = words ?? text
                case .failed(let reason): failure = reason
                default: break
                }
            }
            return (frames, voiced, text, failure)
        }
        // As Friday's microphone pump does: audio from the start, in 20 ms chunks at the pace of real speech — a quiet
        // room while the model loads (it drops audio until ready), the question, then 8 s to answer.
        let padded = [Float](repeating: 0, count: 16_000 * 10) + samples + [Float](repeating: 0, count: 16_000 * 8)
        let clock = ContinuousClock()
        let start = clock.now
        for (index, offset) in stride(from: 0, to: padded.count, by: 320).enumerated() {
            session.sendAudio(Array(padded[offset..<min(padded.count, offset + 320)]))
            try await clock.sleep(until: start + .milliseconds(20 * (index + 1)))
        }
        await session.end()
        let result = await collector.value
        print("personaplex e2e: \(result.frames) frames, \(result.voiced) voiced, text: \(result.text), failure: \(result.failure ?? "none")")
        #expect(result.frames > 50)
        #expect(result.voiced > 5)
        #expect(!result.text.isEmpty)
        try? await Task.sleep(for: .seconds(6))
    }

    static func read16k(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let converter = try #require(AVAudioConverter(from: file.processingFormat, to: target))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: input)
        let output = try #require(AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(file.length) * 16_000 / file.processingFormat.sampleRate) + 1024))
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}

enum ProviderVoiceRMS {
    static func of(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
    }
}

struct PersonaPlexPaceTests {
    @Test func onlySkippingMostOfTheSpeechCountsAsFallingBehind() {
        #expect(!PersonaPlexSession.isFallingBehind(droppedMs: 0, windowMs: 1000), "waiting for the microphone is not slowness")
        #expect(!PersonaPlexSession.isFallingBehind(droppedMs: 450, windowMs: 1000), "a busy Mac: skips some, still useful")
        #expect(PersonaPlexSession.isFallingBehind(droppedMs: 1200, windowMs: 1000))
        #expect(!PersonaPlexSession.isFallingBehind(droppedMs: 100, windowMs: 0))
    }
}
