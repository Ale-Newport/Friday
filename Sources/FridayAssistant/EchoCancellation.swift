import Foundation

/// Removes Friday's own voice from the microphone while a conversation lasts, so the person can talk over it at a
/// normal level and Friday never hears itself as the user (or as "Jarvis").
///
/// Voice processing is heavier than the plain capture the wake word needs (about six points of one core more, and it
/// changes how the microphone sounds), so it runs only during conversations: `begin()` after the person's first turn,
/// while Friday is thinking — never at the wake word, where switching would lose the first words of the request —
/// and `end()` when the conversation is over. The composition root implements it with macOS voice processing.
public protocol EchoCanceller: Sendable {
    /// Starts cancelling, if the output needs it (not with headphones) and it is enabled. Returns the resulting state.
    func begin() async -> EchoCancellationState
    /// Gives the microphone back to the plain, low-power capture.
    func end() async
    var state: EchoCancellationState { get }
}

public enum EchoCancellationState: String, Sendable, Codable {
    /// Not running (outside conversations, or turned off in Settings).
    case off
    /// Running: Friday's voice is played through the echo canceller and removed from the microphone.
    case active
    /// Not needed: the voice comes out of headphones.
    case notNeeded
    /// Voice processing could not start or stopped working; barge-in falls back to the level-calibrated detector.
    case failed
}
