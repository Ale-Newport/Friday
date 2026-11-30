import CoreServices
import Foundation
import os

/// Lowers the music while Friday listens and speaks, then puts it back — without pausing it.
///
/// macOS has no per-application volume control that other apps can use, but the two players people use most expose
/// their own volume to AppleScript: Music and Spotify. While a voice session is open, a player that is *playing* is
/// brought down to `duckedFraction` of its volume (so the user's command is heard and Friday's reply is intelligible),
/// and its own volume is restored afterwards, unless the user changed it meanwhile.
///
/// Only players Friday is already allowed to automate are touched: permission is checked without asking
/// (`AEDeterminePermissionToAutomateTarget`, no prompt), so ducking never pops up a dialog in the middle of a sentence.
public actor MediaDucker {
    public struct Player: Sendable, Hashable {
        public let bundleID: String
        public let scriptName: String
        public static let music = Player(bundleID: "com.apple.Music", scriptName: "Music")
        public static let spotify = Player(bundleID: "com.spotify.client", scriptName: "Spotify")
    }

    static let logger = Logger(subsystem: "com.alejandro.friday", category: "ducking")
    private let players: [Player]
    private let duckedFraction: Double
    private var saved: [Player: (original: Int, ducked: Int)] = [:]
    private var depth = 0
    private let queue = DispatchQueue(label: "com.alejandro.friday.ducking")

    public init(players: [Player] = [.music, .spotify], duckedFraction: Double = 0.3) {
        self.players = players
        self.duckedFraction = duckedFraction
    }

    /// Ducks every playing, already-authorised player. Nested calls are counted.
    public func duck() async {
        depth += 1
        guard depth == 1 else { return }
        for player in players where saved[player] == nil && Self.isAuthorized(player) {
            // "is running" is answered without launching the player; only a playing player is touched.
            guard let state = await run("if application \"\(player.scriptName)\" is running then tell application \"\(player.scriptName)\" to if player state is playing then return sound volume"),
                  let volume = Int(state.trimmingCharacters(in: .whitespacesAndNewlines)), volume > 0 else { continue }
            let target = max(1, Int((Double(volume) * duckedFraction).rounded()))
            _ = await run("tell application \"\(player.scriptName)\" to set sound volume to \(target)")
            saved[player] = (volume, target)
            Self.logger.info("ducked \(player.scriptName, privacy: .public) \(volume) → \(target)")
        }
    }

    /// Restores what `duck()` lowered (after the last nested call), unless the user moved the player's volume meanwhile.
    public func restore() async {
        depth = max(0, depth - 1)
        guard depth == 0 else { return }
        let entries = saved
        saved.removeAll()
        for (player, levels) in entries {
            guard let now = await run("if application \"\(player.scriptName)\" is running then tell application \"\(player.scriptName)\" to return sound volume").flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { continue }
            // Players round the volume they are given: allow a step.
            guard abs(now - levels.ducked) <= 2 else { continue }
            _ = await run("tell application \"\(player.scriptName)\" to set sound volume to \(levels.original)")
        }
    }

    public var isDucking: Bool { !saved.isEmpty }

    /// Whether Friday may send Apple Events to the player, asked *without* prompting the user.
    static func isAuthorized(_ player: Player) -> Bool {
        var target = AEAddressDesc()
        let bundle = Array(player.bundleID.utf8CString)
        guard bundle.withUnsafeBufferPointer({ AECreateDesc(DescType(typeApplicationBundleID), $0.baseAddress, $0.count - 1, &target) }) == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false) == noErr
    }

    /// Runs a one-line AppleScript off the actor (it blocks for a few milliseconds) and returns its string result.
    private func run(_ source: String) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                var error: NSDictionary?
                let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
                if let error { Self.logger.debug("ducking script failed: \(error.description, privacy: .public)") }
                continuation.resume(returning: result?.stringValue ?? (result.map { String($0.int32Value) }))
            }
        }
    }
}
