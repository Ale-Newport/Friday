// PersonaPlex on this Mac: offline (whole clip) and simulated live (80 ms chunks at wall-clock pace).
// Reads WAV files, writes WAV files, plays nothing.
import AVFoundation
import AudioCommon
import Darwin
import Foundation
import PersonaPlex

func footprintGB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1e9 : -1
}

func load24k(_ path: String) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    let converter = AVAudioConverter(from: file.processingFormat, to: target)!
    let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: input)
    let capacity = AVAudioFrameCount(Double(file.length) * 24_000 / file.processingFormat.sampleRate) + 4096
    let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)!
    var done = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if done { status.pointee = .endOfStream; return nil }
        done = true; status.pointee = .haveData; return input
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
}

func write24k(_ samples: [Float], to path: String) throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: URL(fileURLWithPath: path), settings: format.settings)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count)))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    try file.write(from: buffer)
}

func pct(_ values: [Double], _ p: Double) -> Double {
    let s = values.sorted()
    return s.isEmpty ? .nan : s[min(s.count - 1, Int(Double(s.count) * p))]
}

func rms(_ x: ArraySlice<Float>) -> Float {
    x.isEmpty ? 0 : sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count))
}

func emit(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    fflush(stdout)
}

// ppbench MODEL_DIR MODE(offline|realtime) OUT_DIR PROMPT FILE...
let args = CommandLine.arguments
guard args.count >= 6 else { print("usage: ppbench MODEL_DIR offline|realtime OUT_DIR PROMPT FILE..."); exit(2) }
let modelDir = URL(fileURLWithPath: args[1])
let mode = args[2]
let outDir = args[3]
let prompt = args[4]
let files = Array(args[5...])
let voice = PersonaPlexVoice(rawValue: ProcessInfo.processInfo.environment["PP_VOICE"] ?? "NATF2") ?? .NATF2
let tag = modelDir.path.contains("8bit") ? "int8" : (modelDir.path.contains("4bit") ? "int4" : "model")

let loadStart = Date()
let model = try await PersonaPlexModel.fromPretrained(
    modelId: tag == "int8" ? PersonaPlexModel.modelId8bit : PersonaPlexModel.defaultModelId,
    cacheDir: modelDir, offlineMode: true)
let loadSeconds = Date().timeIntervalSince(loadStart)
let warmStart = Date()
model.warmUp()
emit(["event": "loaded", "model": tag, "load_s": loadSeconds, "warmup_s": Date().timeIntervalSince(warmStart),
      "footprint_gb": footprintGB(), "voice": voice.rawValue])

for path in files {
    let clip = try load24k(path)
    let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    if mode == "offline" {
        let frames = clip.count / 1920
        let started = Date()
        let (audio, text) = model.respond(userAudio: clip, voice: voice, systemPrompt: prompt, maxSteps: frames + 125, verbose: true)
        let seconds = Date().timeIntervalSince(started)
        try write24k(audio, to: "\(outDir)/\(name).\(tag).offline.wav")
        emit(["event": "offline", "file": name, "model": tag, "input_s": Double(clip.count) / 24_000,
              "output_s": Double(audio.count) / 24_000, "wall_s": seconds,
              "text": model.tokenizer?.decode(text.filter { $0 > 3 }) ?? "", "footprint_gb": footprintGB()])
    } else {
        // Live simulation: 0.5 s of silence, the clip, then 8 s of silence, written into the ring buffer in 80 ms
        // pieces at wall-clock pace from the moment the model yields its first frame.
        let lead = [Float](repeating: 0, count: 12_000)
        let tail = [Float](repeating: 0, count: Int(24_000 * (Double(ProcessInfo.processInfo.environment["PP_TAIL_S"] ?? "8") ?? 8)))
        let stream = lead + clip + tail
        let speechEndSample = lead.count + clip.count
        let totalFrames = stream.count / 1920
        let ring = AudioRingBuffer(capacity: stream.count + 48_000)
        var times: [Double] = []
        var output: [Float] = []
        var feederStart: Date?
        var feeder: Task<Void, Never>?
        let runStart = Date()
        for try await frame in model.respondRealtime(voice: voice, systemPromptTokens: model.tokenizeSystemPrompt(prompt),
                                                     userAudioBuffer: ring, maxSteps: totalFrames) {
            let now = Date()
            if feederStart == nil {
                feederStart = now
                let start = now
                feeder = Task.detached(priority: .userInitiated) {
                    var index = 0
                    while index * 1920 < stream.count {
                        let due = start.addingTimeInterval(Double(index) * 0.08)
                        let wait = due.timeIntervalSinceNow
                        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                        let lo = index * 1920
                        ring.write(Array(stream[lo..<min(stream.count, lo + 1920)]))
                        index += 1
                    }
                }
            }
            times.append(now.timeIntervalSince(feederStart!))
            output.append(contentsOf: frame)
        }
        feeder?.cancel()
        let intervals = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }
        // Lag: how much later than real time each frame came out (frame i is due at i × 80 ms after the first).
        let lags = times.enumerated().map { ($0.element - Double($0.offset) * 0.08) * 1000 }
        // First reply sound after the end of the user's speech, in wall-clock time since the speech ended.
        let speechEndAt = Double(speechEndSample) / 24_000   // seconds after the feeder started
        let floor = rms(output[...]) * 0.25
        var firstReply: Double?
        for (i, t) in times.enumerated() where t >= speechEndAt {
            let lo = i * 1920
            if lo + 1920 <= output.count, rms(output[lo..<(lo + 1920)]) > max(floor, 0.01) { firstReply = t - speechEndAt; break }
        }
        var talkingDuringUser = 0
        for (i, t) in times.enumerated() where t >= 0.5 && t < speechEndAt {
            let lo = i * 1920
            if lo + 1920 <= output.count, rms(output[lo..<(lo + 1920)]) > max(floor, 0.01) { talkingDuringUser += 1 }
        }
        try write24k(output, to: "\(outDir)/\(name).\(tag).realtime.wav")
        // Per-frame wall-clock times (seconds after the first frame), to see whether steps slow down as the context fills.
        let timesJSON = try JSONSerialization.data(withJSONObject: ["frame_s": times, "speech_end_s": speechEndAt])
        try timesJSON.write(to: URL(fileURLWithPath: "\(outDir)/\(name).\(tag).realtime.times.json"))
        let quarter = max(1, intervals.count / 4)
        emit(["event": "realtime", "file": name, "model": tag, "frames": times.count, "expected_frames": totalFrames,
              "prefill_s": feederStart.map { $0.timeIntervalSince(runStart) } ?? -1,
              "step_ms_p50": pct(intervals, 0.5), "step_ms_p90": pct(intervals, 0.9), "step_ms_p99": pct(intervals, 0.99),
              "step_ms_max": intervals.max() ?? -1, "rtf": pct(intervals, 0.5) / 80,
              "lag_ms_end": lags.last ?? -1, "lag_ms_max": lags.max() ?? -1,
              "first_reply_after_speech_s": firstReply ?? -1, "frames_talking_over_user": talkingDuringUser,
              "step_ms_p50_first_quarter": pct(Array(intervals.prefix(quarter)), 0.5),
              "step_ms_p50_last_quarter": pct(Array(intervals.suffix(quarter)), 0.5),
              "footprint_gb": footprintGB()])
    }
}
