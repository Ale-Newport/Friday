import Foundation
import WakeWordKit

/// The microphone, with a second path that can take over for a while: while Friday is in a conversation the
/// echo-cancelling duplex engine delivers the microphone (with Friday's own voice removed) to the same handler, so the
/// wake-word pipeline, the ring buffer and the recogniser keep one continuous stream; when the conversation ends the
/// plain capture comes back. Only one of the two may run: voice processing mutes any other capture of the device.
///
/// The alternate path is given as closures so this module does not depend on the speech module that owns it.
public final class SwitchableCaptureSource: AudioCaptureSource, @unchecked Sendable {
    public struct Alternate: Sendable {
        /// Starts delivering audio to the handler; returns once audio flows (or throws).
        public var start: @Sendable (_ handler: @escaping AudioChunkHandler) async throws -> Void
        public var stop: @Sendable () -> Void
        public var isRunning: @Sendable () -> Bool
        public init(start: @escaping @Sendable (@escaping AudioChunkHandler) async throws -> Void, stop: @escaping @Sendable () -> Void, isRunning: @escaping @Sendable () -> Bool) {
            self.start = start
            self.stop = stop
            self.isRunning = isRunning
        }
    }

    public enum Mode: String, Sendable { case microphone, alternate }

    private struct State {
        var handler: AudioChunkHandler?
        var input: AudioInputSelection = .systemDefault
        var mode: Mode = .microphone
        var switching = false
        /// Bumped by every switch, so a slow alternate start that lost a race cannot take over afterwards.
        var generation = 0
        var lastSwitchSeconds: Double?
    }

    private let inner: any AudioCaptureSource
    private let state = Protected(State())

    public init(wrapping inner: any AudioCaptureSource) {
        self.inner = inner
    }

    public var mode: Mode { state.withLock { $0.mode } }
    /// Seconds the last switch to the alternate path left the stream without audio.
    public var lastSwitchSeconds: Double? { state.withLock { $0.lastSwitchSeconds } }

    // MARK: AudioCaptureSource

    public var isRunning: Bool {
        let mode = state.withLock { $0.mode }
        return mode == .alternate ? true : inner.isRunning
    }

    public func events() -> AsyncStream<AudioCaptureEvent> { inner.events() }

    @discardableResult
    public func start(input: AudioInputSelection, handler: @escaping AudioChunkHandler) throws(AudioCaptureError) -> AudioCaptureInfo {
        state.withLock {
            $0.handler = handler
            $0.input = input
        }
        // The owner (re)starting the capture always means the plain microphone: a route change or an error recovery.
        let alternateWasOn = state.withLock { s -> Bool in
            let on = s.mode == .alternate
            s.mode = .microphone
            s.generation += 1
            return on
        }
        if alternateWasOn { alternateStop?() }
        return try inner.start(input: input, handler: handler)
    }

    public func stop() {
        let alternateWasOn = state.withLock { s -> Bool in
            let on = s.mode == .alternate
            s.mode = .microphone
            s.generation += 1
            return on
        }
        if alternateWasOn { alternateStop?() }
        inner.stop()
    }

    // MARK: Switching

    private var alternateStop: (@Sendable () -> Void)? { currentAlternate.withLock { $0?.stop } }
    private let currentAlternate = Protected<Alternate?>(nil)

    /// Hands the microphone to `alternate`: the plain capture stops, the alternate starts with the same handler. On
    /// failure the plain capture is restarted and the error is rethrown. No-op when the alternate already runs.
    public func switchToAlternate(_ alternate: Alternate) async throws {
        let ticket = state.withLock { s -> (generation: Int, handler: AudioChunkHandler?, input: AudioInputSelection)? in
            guard s.mode == .microphone, !s.switching, let handler = s.handler else { return nil }
            s.switching = true
            s.generation += 1
            return (s.generation, handler, s.input)
        }
        guard let ticket, let handler = ticket.handler else { return }
        let started = HostTime.now
        currentAlternate.withLock { $0 = alternate }
        inner.stop()
        do {
            try await alternate.start(handler)
        } catch {
            // Back to the plain microphone, unless the source was stopped or restarted meanwhile (its owner decides).
            let stillOurs = state.withLock { s -> Bool in
                s.switching = false
                return s.generation == ticket.generation && s.handler != nil
            }
            currentAlternate.withLock { $0 = nil }
            if stillOurs { _ = try? inner.start(input: ticket.input, handler: handler) }
            throw error
        }
        let stillOurs = state.withLock { s -> Bool in
            s.switching = false
            guard s.generation == ticket.generation else { return false }
            s.mode = .alternate
            s.lastSwitchSeconds = HostTime.now.seconds(since: started)
            return true
        }
        if !stillOurs { alternate.stop() }
    }

    /// Gives the microphone back to the plain capture. No-op when it already has it.
    public func switchToMicrophone() {
        let ticket = state.withLock { s -> (handler: AudioChunkHandler, input: AudioInputSelection)? in
            guard s.mode == .alternate, let handler = s.handler else { return nil }
            s.mode = .microphone
            s.generation += 1
            return (handler, s.input)
        }
        guard let ticket else { return }
        currentAlternate.withLock { $0 }?.stop()
        currentAlternate.withLock { $0 = nil }
        do {
            try inner.start(input: ticket.input, handler: ticket.handler)
        } catch {
            // The owner hears about it the usual way: the plain source reports its own failures; nothing runs now.
        }
    }
}
