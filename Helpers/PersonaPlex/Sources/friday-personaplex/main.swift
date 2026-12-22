// friday-personaplex — PersonaPlex for Friday, in its own process.
//
//   friday-personaplex serve   --cache-root DIR [--voice NATF2] [--prompt TEXT] [--window FRAMES]
//   friday-personaplex install --cache-root DIR
//
// The weights live in DIR/qwen3-speech/models/aufklarer/PersonaPlex-7B-MLX-4bit (the layout speech-swift reads its
// voices from). `install` downloads them there (≈ 5.4 GB) and reports progress; `serve` loads them once and runs one
// conversation at a time, as Friday asks.
//
// Wire format, both directions on stdin/stdout: one byte kind, four bytes little-endian length, then the payload.
//   Friday → helper   1 audio: Float32 LE mono at 16 kHz (Friday's echo-cancelled microphone)
//                     2 control: JSON {"cmd": "start" | "stop" | "quit"}
//   helper → Friday   1 audio: Float32 LE mono at 24 kHz, one 80 ms frame of PersonaPlex's voice
//                     2 event: JSON {"event": "loading" | "ready" | "started" | "stopped" | "text" | "stats" |
//                                    "progress" | "installed" | "error", …}
// The helper plays nothing and opens no device: Friday plays the frames through its own (echo-cancelling) output.
// It exits when stdin closes, so it never outlives Friday.
import AVFoundation
import AudioCommon
import Darwin
import Foundation
import PersonaPlex

// MARK: Output

let outputLock = NSLock()

func send(kind: UInt8, _ payload: Data) {
    var header = Data([kind])
    var length = UInt32(payload.count).littleEndian
    withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
    outputLock.lock()
    defer { outputLock.unlock() }
    FileHandle.standardOutput.write(header + payload)
}

func emit(_ event: String, _ fields: [String: Any] = [:]) {
    var object = fields
    object["event"] = event
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
    send(kind: 2, data)
}

func sendAudio(_ samples: [Float]) {
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    send(kind: 1, data)
}

func footprintGB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1e9 : -1
}

// MARK: Arguments

let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}
guard arguments.count >= 2, let cacheRoot = option("--cache-root") else {
    FileHandle.standardError.write(Data("usage: friday-personaplex serve|install --cache-root DIR [--voice V] [--prompt P] [--window N]\n".utf8))
    exit(2)
}
let modelID = PersonaPlexModel.defaultModelId
let modelDirectory = URL(fileURLWithPath: cacheRoot)
    .appendingPathComponent("qwen3-speech/models/\(modelID)", isDirectory: true)
// speech-swift resolves the voices from QWEN3_CACHE_DIR, whatever folder the weights are loaded from.
setenv("QWEN3_CACHE_DIR", cacheRoot, 1)

let weightFiles = [
    "temporal.safetensors", "depformer.safetensors", "embeddings.safetensors", "mimi.safetensors",
    "voices/*.safetensors", "tokenizer_spm_32k_3.model", "config.json",
]

// MARK: install

if arguments[1] == "install" {
    do {
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        var lastReported = -1.0
        try await HuggingFaceDownloader.downloadWeights(
            modelId: modelID, to: modelDirectory, additionalFiles: weightFiles, offlineMode: false
        ) { fraction in
            guard fraction - lastReported >= 0.01 || fraction >= 1 else { return }
            lastReported = fraction
            emit("progress", ["fraction": fraction])
        }
        emit("installed", ["path": modelDirectory.path])
        exit(0)
    } catch {
        emit("error", ["message": "install failed: \(error.localizedDescription)"])
        exit(1)
    }
}
guard arguments[1] == "serve" else {
    FileHandle.standardError.write(Data("unknown command \(arguments[1])\n".utf8))
    exit(2)
}

// MARK: serve

let voice = PersonaPlexVoice(rawValue: option("--voice") ?? "NATF2") ?? .NATF2
let prompt = option("--prompt") ?? "You are Friday, a calm, friendly personal assistant. Keep replies short."
// The model attends to the last `window` frames (plus its voice and persona prompt, pinned): without a bound every
// step re-reads the whole conversation and gets slower (docs/PERSONAPLEX_EVALUATION.md). 250 frames = 20 s.
let window = Int(option("--window") ?? "250") ?? 250

emit("loading")
let loadStart = Date()
let model: PersonaPlexModel
do {
    model = try await PersonaPlexModel.fromPretrained(modelId: modelID, cacheDir: modelDirectory, offlineMode: true)
} catch {
    emit("error", ["message": "the model could not be loaded: \(error.localizedDescription)"])
    exit(1)
}
let promptTokens = model.tokenizeSystemPrompt(prompt)
// What the pinned prefix holds: the voice prompt's frames, 0.5 s of silence, the persona prompt, 0.5 s of silence.
let voiceFrames: Int = {
    // A safetensors file starts with an 8-byte little-endian length and a JSON header giving each tensor's shape.
    let file = modelDirectory.appendingPathComponent("voices/\(voice.rawValue).safetensors")
    guard let handle = try? FileHandle(forReadingFrom: file), let size = try? handle.read(upToCount: 8), size.count == 8 else { return 0 }
    let length = size.withUnsafeBytes { Int(UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))) }
    guard length < 10_000_000, let header = try? handle.read(upToCount: length),
          let object = try? JSONSerialization.jsonObject(with: header) as? [String: Any],
          let embeddings = object["embeddings"] as? [String: Any], let shape = embeddings["shape"] as? [Int] else { return 0 }
    return shape.first ?? 0
}()
let silenceFrames = 6
setenv("PP_WINDOW", String(window), 1)
setenv("PP_PIN", String(voiceFrames + silenceFrames + (promptTokens?.count ?? 0) + silenceFrames), 1)
model.warmUp()
emit("ready", ["load_s": Date().timeIntervalSince(loadStart), "footprint_gb": footprintGB(), "voice": voice.rawValue])

// MARK: Microphone: 16 kHz from Friday → 24 kHz for Mimi

let ring = AudioRingBuffer(capacity: 24_000 * 30)
/// One Mimi frame: 80 ms at 24 kHz.
let mimiFrameSize = 1920
/// More than this waiting (0.5 s) and the model skips ahead.
let catchUpAbove = 24_000 / 2

final class Upsampler: @unchecked Sendable {
    private let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private lazy var converter = AVAudioConverter(from: input, to: output)!

    func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let capacity = AVAudioFrameCount(samples.count * 3 / 2 + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        // `.noDataNow` (not end of stream) keeps the converter's filter state between chunks: no clicks at the joins.
        converter.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }

    func reset() { converter.reset() }
}
let upsampler = Upsampler()

// MARK: Control

enum Command: String { case start, stop, quit }
let (commands, commandQueue) = AsyncStream<Command>.makeStream()

func readExactly(_ count: Int) -> Data? {
    var data = Data()
    while data.count < count {
        let chunk = FileHandle.standardInput.readData(ofLength: count - data.count)
        if chunk.isEmpty { return nil }
        data.append(chunk)
    }
    return data
}

let reader = Thread {
    while let header = readExactly(5) {
        let kind = header[header.startIndex]
        let length = header.dropFirst().withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard length <= 4_000_000, let payload = length == 0 ? Data() : readExactly(length) else { break }
        switch kind {
        case 1:
            let samples = payload.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            ring.write(upsampler.process(samples))
        case 2:
            if let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
               let name = object["cmd"] as? String, let command = Command(rawValue: name) {
                commandQueue.yield(command)
            }
        default:
            break
        }
    }
    // Friday went away: stop with it.
    commandQueue.yield(.quit)
}
reader.start()

// MARK: Text the model says (its inner monologue), for Friday's transcript and echo filter

final class Monologue: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [Int32] = []
    private var padRun = 0
    private var lastSent = Date.distantPast
    private var dirty = false
    let decode: ([Int32]) -> String

    init(decode: @escaping ([Int32]) -> String) { self.decode = decode }

    func reset() { lock.withLock { tokens = []; padRun = 0; dirty = false } }

    /// One token per 80 ms frame; ids ≤ 3 are padding. A second of padding ends an utterance.
    func add(_ token: Int32) {
        let text: String? = lock.withLock {
            if token > 3 {
                tokens.append(token)
                padRun = 0
                dirty = true
            } else {
                padRun += 1
                if padRun == 12, !tokens.isEmpty { tokens = []; dirty = false }
            }
            guard dirty, Date().timeIntervalSince(lastSent) > 0.25 else { return nil }
            dirty = false
            lastSent = Date()
            return decode(tokens)
        }
        if let text { emit("text", ["text": text]) }
    }
}
let tokenizer = model.tokenizer
let monologue = Monologue { tokenizer?.decode($0) ?? "" }
model.realtimeTextTokenHandler = { monologue.add($0) }

// MARK: Conversations

var conversation: Task<Void, Never>?

func startConversation() {
    _ = ring.read(ring.available)
    upsampler.reset()
    monologue.reset()
    let stream = model.respondRealtime(voice: voice, systemPromptTokens: promptTokens, userAudioBuffer: ring, maxSteps: .max)
    conversation = Task.detached(priority: .userInitiated) {
        var frames = 0
        var windowStart = Date()
        var windowFrames = 0
        var droppedMs = 0.0
        do {
            for try await frame in stream {
                if Task.isCancelled { break }
                if frames == 0 {
                    // The voice and persona prompts took a moment: what the microphone heard meanwhile is not
                    // replayed, or every reply would come that much late.
                    let stale = ring.available - mimiFrameSize
                    if stale > 0 { _ = ring.read(stale) }
                    emit("started")
                }
                // Real time over completeness: when the model falls behind (a busy Mac), it skips what it has not
                // heard yet rather than answering later and later. Friday's own recogniser still hears every word.
                if ring.available > catchUpAbove {
                    let skip = ring.available - mimiFrameSize
                    _ = ring.read(skip)
                    droppedMs += Double(skip) / 24
                }
                frames += 1
                windowFrames += 1
                sendAudio(frame)
                let elapsed = Date().timeIntervalSince(windowStart)
                if elapsed >= 1 {
                    // backlog: microphone audio waiting to be heard (how far behind real time the model is);
                    // dropped: audio skipped to keep up, in this window.
                    emit("stats", [
                        "step_ms": elapsed * 1000 / Double(windowFrames), "backlog_ms": Double(ring.available) / 24,
                        "dropped_ms": droppedMs, "window_ms": elapsed * 1000, "frames": frames, "footprint_gb": footprintGB(),
                    ])
                    windowStart = Date()
                    windowFrames = 0
                    droppedMs = 0
                }
            }
            emit("stopped")
        } catch {
            emit("error", ["message": "the conversation stopped: \(error.localizedDescription)"])
        }
    }
}

for await command in commands {
    switch command {
    case .start:
        if let running = conversation { running.cancel(); await running.value }
        startConversation()
    case .stop:
        if let running = conversation { running.cancel(); await running.value }
        conversation = nil
    case .quit:
        conversation?.cancel()
        exit(0)
    }
}
exit(0)
