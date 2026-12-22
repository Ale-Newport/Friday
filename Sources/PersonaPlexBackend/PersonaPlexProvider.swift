import Foundation
import FridayAssistant
import FridayCore
import FridaySpeech
import os

/// NVIDIA PersonaPlex, run by the `friday-personaplex` helper: an experimental, English-only voice that joins Friday's
/// conversations and may answer small talk itself (docs/PERSONAPLEX_EVALUATION.md). It does not transcribe the
/// person, call tools or say Friday's words — Friday's listener, planner and voice do all that — so the capabilities
/// say exactly that, and the assistant gives it only the turns it can answer.
public final class PersonaPlexProvider: InstallableConversationProvider {
    public static let identifier = "personaplex"
    public let id = PersonaPlexProvider.identifier
    public let displayName = "PersonaPlex (English only, experimental)"
    public let capabilities = ConversationCapabilities(
        fullDuplex: true, speaksOwnReplies: true, toolCalling: false, languages: [.en], backchannels: true,
        runsLocally: true, contextWindowSeconds: 20, transcribesUser: false, deliversAudio: true)
    public let isBuiltInPipeline = false
    public let summary = LocalizedText(
        en: "NVIDIA's full-duplex speech model, on this Mac's GPU. It hears the whole conversation and answers small talk in English in its own voice; every request, question about your things and anything in Spanish is still Friday's. It uses about 8 GB of memory and the GPU while a conversation is open, and stops 3 minutes after. On a busy Mac it falls behind and Friday answers instead. Model licence: CC-BY-NC-4.0 (non-commercial).",
        es: "El modelo de voz full-duplex de NVIDIA, en la GPU de este Mac. Oye toda la conversación y responde a la charla en inglés con su propia voz; cada petición, cada pregunta sobre tus cosas y todo lo que digas en español sigue siendo de Friday. Usa unos 8 GB de memoria y la GPU mientras hay una conversación abierta, y se detiene 3 minutos después. Con el Mac ocupado se retrasa y responde Friday. Licencia del modelo: CC-BY-NC-4.0 (no comercial).")

    private let installation: PersonaPlexInstallation
    private let helper: PersonaPlexHelper

    public init(installation: PersonaPlexInstallation, idleTimeout: Duration = .seconds(180)) {
        self.installation = installation
        helper = PersonaPlexHelper(installation: installation, idleTimeout: idleTimeout)
    }

    public func availability() async -> FridaySpeech.EngineAvailability {
        #if arch(arm64)
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)) else {
            return .unavailable(LocalizedText(en: "Needs macOS 15 or later.", es: "Necesita macOS 15 o posterior."))
        }
        guard installation.helperIsComplete else {
            return .unavailable(LocalizedText(
                en: "Not built into this copy of Friday (make personaplex).", es: "No incluido en esta copia de Friday (make personaplex)."))
        }
        guard installation.modelIsInstalled else {
            return .needsSetup(LocalizedText(en: "Install the model first.", es: "Instala primero el modelo."))
        }
        return .available
        #else
        return .unavailable(LocalizedText(en: "Needs Apple silicon.", es: "Necesita Apple silicon."))
        #endif
    }

    public func startSession(language: Language?) async throws -> any RealtimeConversationSession {
        guard await availability().isAvailable else { throw SpeechError.engineUnavailable("PersonaPlex is not installed") }
        return try await helper.startSession()
    }

    // MARK: Installation (Settings)

    public func installState() async -> ConversationModelState {
        guard installation.helperIsComplete else {
            return .cannotInstall(LocalizedText(
                en: "This copy of Friday was built without it: run make personaplex, then build Friday again.",
                es: "Esta copia de Friday se compiló sin él: ejecuta make personaplex y vuelve a compilar Friday."))
        }
        if installation.modelIsInstalled { return .installed(bytes: installation.modelBytes) }
        return .notInstalled(downloadBytes: PersonaPlexInstallation.downloadBytes,
                             alreadyOnThisMac: PersonaPlexInstallation.existingDownload() != nil)
    }

    public func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        if let existing = PersonaPlexInstallation.existingDownload() {
            try installation.link(from: existing)
            progress(1)
            return
        }
        try await helper.downloadModel(progress: progress)
    }

    public func uninstall() async throws {
        await helper.shutDown()
        try installation.removeModel()
    }
}

// MARK: - The helper process

/// Runs `friday-personaplex` while conversations need it: started on the first session, kept for `idleTimeout`
/// after the last (so a follow-up conversation does not wait for the model), then stopped to give back its memory.
/// It never outlives Friday: it exits when its input closes.
actor PersonaPlexHelper {
    private let installation: PersonaPlexInstallation
    private let idleTimeout: Duration
    private var process: Process?
    private let router = HelperRouter()
    private var idleStop: Task<Void, Never>?
    private static let logger = Logger(subsystem: "com.alejandro.friday", category: "personaplex")

    init(installation: PersonaPlexInstallation, idleTimeout: Duration) {
        self.installation = installation
        self.idleTimeout = idleTimeout
    }

    func startSession() throws -> PersonaPlexSession {
        idleStop?.cancel()
        idleStop = nil
        let writer = try running()
        router.session?.close(reason: nil)
        let session = PersonaPlexSession(writer: writer) { [weak self] session in
            Task { await self?.sessionEnded(session) }
        }
        router.session = session
        writer.send(control: "start")
        return session
    }

    /// Downloads the model with the helper (`install`), reporting progress. Only from Settings, on the person's click.
    func downloadModel(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let helper = installation.helper else { throw SpeechError.engineUnavailable("no helper") }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["install", "--cache-root", installation.cacheRoot.path]
        process.environment = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let failure = HelperFailure()
        let decoder = DecoderBox()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            for frame in decoder.decoder.append(data) where frame.kind == 2 {
                guard let event = HelperEvent(frame.payload) else { continue }
                switch event.name {
                case "progress": progress(event.number("fraction") ?? 0)
                case "error": failure.message = event.string("message")
                default: break
                }
            }
        }
        try process.run()
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                process.waitUntilExit()
                continuation.resume()
            }
        }
        output.fileHandleForReading.readabilityHandler = nil
        guard process.terminationStatus == 0, installation.modelIsInstalled else {
            throw SpeechError.engineUnavailable(failure.message ?? "the download did not finish")
        }
    }

    func shutDown() {
        idleStop?.cancel()
        idleStop = nil
        router.session?.close(reason: nil)
        router.session = nil
        if let writer = router.writer {
            writer.send(control: "quit")
            writer.close()
        }
        router.writer = nil
        process?.terminate()
        process = nil
    }

    private func sessionEnded(_ session: PersonaPlexSession) {
        guard router.session === session else { return }
        router.session = nil
        router.writer?.send(control: "stop")
        let timeout = idleTimeout
        idleStop = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.idleExpired()
        }
    }

    private func idleExpired() {
        guard router.session == nil else { return }
        Self.logger.info("conversation model idle: stopping its helper")
        shutDown()
    }

    /// The running helper's input, starting the helper when it is not running.
    private func running() throws -> HelperWriter {
        if let writer = router.writer, let process, process.isRunning { return writer }
        guard let helper = installation.helper else { throw SpeechError.engineUnavailable("no helper") }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["serve", "--cache-root", installation.cacheRoot.path, "--voice", "NATF2", "--prompt", Self.persona]
        // Only what it needs: no inherited secrets; offline, since the model is already installed.
        process.environment = ["HOME": NSHomeDirectory(), "HF_HUB_OFFLINE": "1", "TMPDIR": NSTemporaryDirectory()]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A helper that died must not take Friday with it: writing to its closed input fails instead of signalling.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let writer = HelperWriter(handle: input.fileHandleForWriting)
        let router = router
        let decoder = DecoderBox()
        // Frames are handed on from the reading thread itself, in order (audio must never be reordered).
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                Task { await self?.exited(process) }
                return
            }
            router.route(decoder.decoder.append(data))
        }
        process.terminationHandler = { [weak self] ended in Task { await self?.exited(ended) } }
        try process.run()
        Self.logger.info("conversation model helper started (pid \(process.processIdentifier))")
        self.process = process
        router.writer = writer
        return writer
    }

    private func exited(_ ended: Process) {
        guard process === ended else { return }
        Self.logger.info("conversation model helper exited")
        process = nil
        router.writer?.close()
        router.writer = nil
        router.session?.close(reason: "the helper stopped")
        router.session = nil
    }

    static let persona = "You are Friday, a calm, friendly personal assistant. Keep replies short and natural. "
        + "Never say you did something on the computer: another system does all actions and answers about the person's data."
}

/// Hands the helper's output to the conversation it belongs to, on the thread that reads it.
final class HelperRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var currentSession: PersonaPlexSession?
    private var currentWriter: HelperWriter?
    private static let logger = Logger(subsystem: "com.alejandro.friday", category: "personaplex")

    var session: PersonaPlexSession? {
        get { lock.withLock { currentSession } }
        set { lock.withLock { currentSession = newValue } }
    }

    var writer: HelperWriter? {
        get { lock.withLock { currentWriter } }
        set { lock.withLock { currentWriter = newValue } }
    }

    func route(_ frames: [HelperFrame]) {
        let session = session
        for frame in frames {
            switch frame.kind {
            case 1:
                session?.deliver(audio: frame.payload)
            case 2:
                guard let event = HelperEvent(frame.payload) else { continue }
                switch event.name {
                case "ready":
                    writer?.accepting = true
                    Self.logger.info("conversation model ready in \(event.number("load_s") ?? 0, format: .fixed(precision: 1)) s")
                case "text":
                    session?.deliver(text: event.string("text") ?? "")
                case "stats":
                    session?.deliver(stats: event)
                case "error":
                    let message = event.string("message") ?? "error"
                    Self.logger.error("conversation model: \(message, privacy: .public)")
                    session?.close(reason: message)
                default:
                    break
                }
            default:
                break
            }
        }
    }
}

/// The decoder of one output stream, touched only by that stream's reading thread (handlers run one at a time).
final class DecoderBox: @unchecked Sendable {
    var decoder = HelperFrameDecoder()
}

// MARK: - One conversation

final class PersonaPlexSession: RealtimeConversationSession, @unchecked Sendable {
    let events: AsyncStream<ConversationEvent>
    private let continuation: AsyncStream<ConversationEvent>.Continuation
    private let writer: HelperWriter
    private let onEnd: @Sendable (PersonaPlexSession) -> Void
    private let lock = NSLock()
    private var closed = false
    private var stats = ConversationMetrics()
    /// Consecutive seconds in which the model had to skip most of what it heard.
    private var slowSeconds = 0

    init(writer: HelperWriter, onEnd: @escaping @Sendable (PersonaPlexSession) -> Void) {
        self.writer = writer
        self.onEnd = onEnd
        (events, continuation) = AsyncStream.makeStream(of: ConversationEvent.self)
    }

    func sendAudio(_ samples: [Float]) {
        guard !lock.withLock({ closed }) else { return }
        writer.send(audio: samples)
    }

    /// The model takes no text once a conversation runs (its persona is set when it starts): Friday's context stays
    /// with Friday.
    func inject(context: String) async {}
    /// Friday decides what of the model's voice is heard (it plays it); nothing to hold here.
    func holdSpeech(_ hold: Bool) async {}
    /// The model cannot say given words: Friday says its own replies in its own voice.
    func say(_ text: String, language: Language) async -> Bool { false }
    func interrupt() async {}

    func end() async { close(reason: nil) }

    var metrics: ConversationMetrics { get async { lock.withLock { stats } } }

    func deliver(audio payload: Data) {
        let samples = payload.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        continuation.yield(.assistantAudio(AudioChunk(samples: samples, sampleRate: 24_000)))
    }

    func deliver(text: String) {
        continuation.yield(.assistantSpeech(started: true, text: text))
    }

    func deliver(stats event: HelperEvent) {
        guard let window = event.number("window_ms"), window > 0 else { return }
        let dropped = event.number("dropped_ms") ?? 0
        let tooSlow: Bool = lock.withLock {
            // How much slower than real time it ran: what it heard plus what it had to skip, over the time it took.
            stats.realTimeFactor = (window + dropped) / window
            slowSeconds = Self.isFallingBehind(droppedMs: dropped, windowMs: window) ? slowSeconds + 1 : 0
            return slowSeconds >= 5
        }
        // Five seconds in a row skipping more than half of what the person said (under half real time): it cannot
        // keep a conversation on this Mac now. Friday carries on alone — its voice and pipeline are unaffected —
        // instead of keeping the GPU busy for nothing. Time spent waiting for the microphone does not count.
        if tooSlow { close(reason: "too slow on this Mac right now (it skipped \(Int(dropped)) ms of \(Int(window)) ms)") }
    }

    static func isFallingBehind(droppedMs: Double, windowMs: Double) -> Bool {
        windowMs > 0 && droppedMs / (droppedMs + windowMs) > 0.5
    }

    func close(reason: String?) {
        let first: Bool = lock.withLock {
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        if let reason { continuation.yield(.failed(reason)) }
        continuation.finish()
        onEnd(self)
    }
}

// MARK: - Wire format (see Helpers/PersonaPlex/Sources/friday-personaplex/main.swift)

struct HelperFrame: Sendable {
    var kind: UInt8
    var payload: Data
}

/// Splits the helper's output into frames: one byte kind, four bytes little-endian length, the payload.
struct HelperFrameDecoder {
    private var buffer = Data()

    mutating func append(_ data: Data) -> [HelperFrame] {
        buffer.append(data)
        var frames: [HelperFrame] = []
        while buffer.count >= 5 {
            let start = buffer.startIndex
            let length = buffer[(start + 1)..<(start + 5)].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard buffer.count >= 5 + length else { break }
            frames.append(HelperFrame(kind: buffer[start], payload: Data(buffer[(start + 5)..<(start + 5 + length)])))
            buffer = Data(buffer[(start + 5 + length)...])
        }
        return frames
    }

    static func encode(kind: UInt8, payload: Data) -> Data {
        var data = Data([kind])
        var length = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        return data + payload
    }
}

struct HelperEvent: @unchecked Sendable {   // read-only JSON values
    let name: String
    private let fields: [String: Any]

    init?(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any], let name = object["event"] as? String else { return nil }
        self.name = name
        fields = object
    }

    func number(_ key: String) -> Double? { (fields[key] as? NSNumber)?.doubleValue }
    func string(_ key: String) -> String? { fields[key] as? String }
}

/// Writes to the helper's input off the caller's thread. Audio is dropped while the helper is still loading (it reads
/// nothing then, and a full pipe would block) or when it falls far behind; controls are always sent.
final class HelperWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "com.alejandro.friday.personaplex.input", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = 0
    private var isClosed = false
    private var acceptingAudio = false

    init(handle: FileHandle) { self.handle = handle }

    var accepting: Bool {
        get { lock.withLock { acceptingAudio } }
        set { lock.withLock { acceptingAudio = newValue } }
    }

    func send(audio samples: [Float]) {
        let payload = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let allowed: Bool = lock.withLock {
            guard acceptingAudio, !isClosed, pending < 512 * 1024 else { return false }
            pending += payload.count + 5
            return true
        }
        guard allowed else { return }
        write(HelperFrameDecoder.encode(kind: 1, payload: payload), counted: true)
    }

    func send(control command: String) {
        guard !lock.withLock({ isClosed }) else { return }
        write(HelperFrameDecoder.encode(kind: 2, payload: Data("{\"cmd\":\"\(command)\"}".utf8)), counted: false)
    }

    func close() {
        lock.withLock { isClosed = true }
        queue.async { [handle] in try? handle.close() }
    }

    private func write(_ data: Data, counted: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if !lock.withLock({ isClosed }) { try? handle.write(contentsOf: data) }
            if counted { lock.withLock { pending -= data.count } }
        }
    }
}

final class HelperFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var message: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
