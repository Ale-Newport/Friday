import Foundation
import FridayCore
import FridaySpeech

/// Everything about listening and speaking. Persisted by the app; read per interaction.
public struct VoiceSettings: Codable, Sendable, Hashable {
    public var wakeWordEnabled = true
    public var wakeWord = "Jarvis"
    /// Keep listening for follow-ups after answering, without the wake word.
    public var conversationMode = true
    public var conversationTimeoutSeconds: Double = 8
    /// Seconds of silence that end an utterance.
    /// 0.7 s: Jarvis-Live measured 1.0 s as sluggish and 0.5 s as cutting people off mid-pause.
    public var endpointSilenceSeconds: Double = 0.7
    /// Give up when nothing is said after the wake word.
    public var noSpeechTimeoutSeconds: Double = 6
    public var maxUtteranceSeconds: Double = 25
    /// `apple` (SpeechAnalyzer) or `whisper` (sidecar, optional).
    public var recognizerID = "apple"
    /// `auto` detects per utterance; otherwise a fixed language.
    public var spokenLanguage: LanguagePreference = .automatic
    public var customVocabulary: [String] = []
    /// `auto` (online neural voice, then Piper/Kokoro/Apple as fallbacks, per phrase), `neural`, `piper`, `kokoro` or `apple`.
    public var ttsEngineID = "auto"
    public var englishVoiceID: String?
    public var spanishVoiceID: String?
    public var speakingRate: Float = 1.0
    public var speakingVolume: Float = 1.0
    public var speakResponses = true
    public var speakTypedResponses = false
    /// Short chime instead of a spoken "Yes?" on activation.
    public var acknowledgementStyle: Acknowledgement = .chime
    /// Sustained speech, clearly louder than the playback the microphone picks up, stops Friday mid-sentence.
    public var bargeInEnabled = true
    /// Second opinion on every activation: the audio around the wake word is transcribed and the activation is
    /// dropped quietly unless a spelling of the wake word is heard. Costs a few hundred milliseconds per activation
    /// (see `VoiceListener.verifyWakeWord`); on by default since 17 Nov 2026, when people talking Spanish in the room
    /// kept waking the free detector.
    public var verifyWakeWord = true
    /// Other ways the user calls Friday ("Jarbis", "Yarvis", "hey Jarvis"): recorded in the voice lesson, accepted by the
    /// wake-word check and stripped from commands.
    public var wakeWordVariants: [String] = []
    /// Speak a short "un momento" when a command is still working after a few seconds.
    public var acknowledgeLongTasks = true
    /// Listen for "para"/"cállate"/"stop" while a command runs and while Friday speaks (`VoiceListener.watchForCommand`).
    public var stopWatcherEnabled = true
    /// When Apple's recogniser is unsure, ask faster-whisper (in the sidecar) for a second opinion.
    public var secondOpinionEnabled = true
    /// With `verifyWakeWord`: only detections the engine is unsure of (confidence below `confidentWakeScore`) are
    /// transcribed; a confident one starts listening at once (saves the recognition, ≈ 0.3–0.6 s, on most activations).
    public var verifyOnlyUncertain = true
    public var confidentWakeScore: Double = 0.9
    /// End an utterance after a shorter silence (`quickEndpointSeconds`) when what was heard is already a complete
    /// command ("abre Chrome", "¿qué hora es?"); longer requests keep `endpointSilenceSeconds`.
    public var adaptiveEndpointing = true
    public var quickEndpointSeconds: Double = 0.45
    /// Keep the ~2 s around each activation on this Mac (labelled by what followed) so the calibration can learn from
    /// real use. Off unless the user turns it on; bounded; reviewable and deletable in Settings.
    public var keepActivationSamples = false
    /// Play the online voice while it is still being synthesised (≈0.2 s to first audio instead of the whole phrase).
    public var streamOnlineVoice = true
    /// Keep listening for "Jarvis" while Friday speaks, so "Jarvis, para" / "Jarvis, espera" / a new command interrupts it.
    public var wakeWordDuringSpeech = true
    /// How loud Friday makes itself, and whether it may raise the Mac's volume while speaking (off until the user says so).
    public var audibility = AudibilityPolicy()
    /// Full duplex: Friday keeps listening while it talks and works. Speech over it pauses the reply and is understood
    /// ("espera" waits, "sigue" resumes, "olvídalo" cancels, a correction changes the running task) instead of simply
    /// cutting it off; a long task keeps running while the conversation goes on.
    public var fullDuplex = true
    /// Which conversation provider runs voice sessions: Friday's own pipeline ("cascaded", the default) or another one
    /// registered by the app. Requests that need an action always go through Friday's planner.
    public var conversationProvider = "cascaded"
    /// During a conversation, remove Friday's own voice from the microphone (macOS voice processing), so the user can
    /// talk over it at a normal level. Not used with headphones, which have no echo.
    public var echoCancellation = true
    /// How readily speech over Friday counts as an interruption.
    public var interruptionSensitivity: InterruptionSensitivity = .normal
    /// Bumped when a default changes in a way stored settings should follow (see `init(from:)`).
    public var revision = VoiceSettings.currentRevision
    public static let currentRevision = 2

    public enum Acknowledgement: String, Codable, Sendable, CaseIterable { case chime, spoken, silent }

    public enum InterruptionSensitivity: String, Codable, Sendable, CaseIterable {
        case low, normal, high
        /// Seconds of speech, and decibels above the calibrated playback level, that make an interruption.
        public func bargeIn(echoCancelled: Bool) -> (minimumDuration: Double, margin: Float, calibration: Double) {
            switch (self, echoCancelled) {
            case (.low, false): return (0.7, 11, 0.8)
            case (.normal, false): return (0.5, 9, 0.8)
            case (.high, false): return (0.35, 7, 0.8)
            // With Friday's voice removed the residue is near the room's floor: shorter and quieter speech counts.
            case (.low, true): return (0.4, 8, 0.4)
            case (.normal, true): return (0.25, 6, 0.4)
            case (.high, true): return (0.18, 5, 0.4)
            }
        }
    }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case wakeWordEnabled, wakeWord, conversationMode, conversationTimeoutSeconds, endpointSilenceSeconds, noSpeechTimeoutSeconds
        case maxUtteranceSeconds, recognizerID, spokenLanguage, customVocabulary, ttsEngineID, englishVoiceID, spanishVoiceID
        case speakingRate, speakingVolume, speakResponses, speakTypedResponses, acknowledgementStyle, bargeInEnabled, verifyWakeWord
        case wakeWordVariants, acknowledgeLongTasks, stopWatcherEnabled, secondOpinionEnabled, revision
        case verifyOnlyUncertain, confidentWakeScore, adaptiveEndpointing, quickEndpointSeconds, wakeWordDuringSpeech, audibility, streamOnlineVoice, keepActivationSamples
        case fullDuplex, echoCancellation, interruptionSensitivity, conversationProvider
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VoiceSettings()
        wakeWordEnabled = try c.decodeIfPresent(Bool.self, forKey: .wakeWordEnabled) ?? d.wakeWordEnabled
        wakeWord = try c.decodeIfPresent(String.self, forKey: .wakeWord) ?? d.wakeWord
        conversationMode = try c.decodeIfPresent(Bool.self, forKey: .conversationMode) ?? d.conversationMode
        conversationTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .conversationTimeoutSeconds) ?? d.conversationTimeoutSeconds
        endpointSilenceSeconds = try c.decodeIfPresent(Double.self, forKey: .endpointSilenceSeconds) ?? d.endpointSilenceSeconds
        noSpeechTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .noSpeechTimeoutSeconds) ?? d.noSpeechTimeoutSeconds
        maxUtteranceSeconds = try c.decodeIfPresent(Double.self, forKey: .maxUtteranceSeconds) ?? d.maxUtteranceSeconds
        recognizerID = try c.decodeIfPresent(String.self, forKey: .recognizerID) ?? d.recognizerID
        spokenLanguage = try c.decodeIfPresent(LanguagePreference.self, forKey: .spokenLanguage) ?? d.spokenLanguage
        customVocabulary = try c.decodeIfPresent([String].self, forKey: .customVocabulary) ?? d.customVocabulary
        ttsEngineID = try c.decodeIfPresent(String.self, forKey: .ttsEngineID) ?? d.ttsEngineID
        englishVoiceID = try c.decodeIfPresent(String.self, forKey: .englishVoiceID)
        spanishVoiceID = try c.decodeIfPresent(String.self, forKey: .spanishVoiceID)
        speakingRate = try c.decodeIfPresent(Float.self, forKey: .speakingRate) ?? d.speakingRate
        speakingVolume = try c.decodeIfPresent(Float.self, forKey: .speakingVolume) ?? d.speakingVolume
        speakResponses = try c.decodeIfPresent(Bool.self, forKey: .speakResponses) ?? d.speakResponses
        speakTypedResponses = try c.decodeIfPresent(Bool.self, forKey: .speakTypedResponses) ?? d.speakTypedResponses
        acknowledgementStyle = try c.decodeIfPresent(Acknowledgement.self, forKey: .acknowledgementStyle) ?? d.acknowledgementStyle
        bargeInEnabled = try c.decodeIfPresent(Bool.self, forKey: .bargeInEnabled) ?? d.bargeInEnabled
        verifyWakeWord = try c.decodeIfPresent(Bool.self, forKey: .verifyWakeWord) ?? d.verifyWakeWord
        wakeWordVariants = try c.decodeIfPresent([String].self, forKey: .wakeWordVariants) ?? d.wakeWordVariants
        acknowledgeLongTasks = try c.decodeIfPresent(Bool.self, forKey: .acknowledgeLongTasks) ?? d.acknowledgeLongTasks
        stopWatcherEnabled = try c.decodeIfPresent(Bool.self, forKey: .stopWatcherEnabled) ?? d.stopWatcherEnabled
        secondOpinionEnabled = try c.decodeIfPresent(Bool.self, forKey: .secondOpinionEnabled) ?? d.secondOpinionEnabled
        verifyOnlyUncertain = try c.decodeIfPresent(Bool.self, forKey: .verifyOnlyUncertain) ?? d.verifyOnlyUncertain
        confidentWakeScore = try c.decodeIfPresent(Double.self, forKey: .confidentWakeScore) ?? d.confidentWakeScore
        adaptiveEndpointing = try c.decodeIfPresent(Bool.self, forKey: .adaptiveEndpointing) ?? d.adaptiveEndpointing
        quickEndpointSeconds = try c.decodeIfPresent(Double.self, forKey: .quickEndpointSeconds) ?? d.quickEndpointSeconds
        wakeWordDuringSpeech = try c.decodeIfPresent(Bool.self, forKey: .wakeWordDuringSpeech) ?? d.wakeWordDuringSpeech
        audibility = try c.decodeIfPresent(AudibilityPolicy.self, forKey: .audibility) ?? d.audibility
        streamOnlineVoice = try c.decodeIfPresent(Bool.self, forKey: .streamOnlineVoice) ?? d.streamOnlineVoice
        keepActivationSamples = try c.decodeIfPresent(Bool.self, forKey: .keepActivationSamples) ?? d.keepActivationSamples
        fullDuplex = try c.decodeIfPresent(Bool.self, forKey: .fullDuplex) ?? d.fullDuplex
        conversationProvider = try c.decodeIfPresent(String.self, forKey: .conversationProvider) ?? d.conversationProvider
        echoCancellation = try c.decodeIfPresent(Bool.self, forKey: .echoCancellation) ?? d.echoCancellation
        interruptionSensitivity = try c.decodeIfPresent(InterruptionSensitivity.self, forKey: .interruptionSensitivity) ?? d.interruptionSensitivity
        let stored = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        if stored < 2 {
            // Revision 2: the old defaults (Kokoro, 0.8 s endpointing) move to the new ones; explicit choices stay.
            if ttsEngineID == "kokoro" { ttsEngineID = d.ttsEngineID }
            if endpointSilenceSeconds == 0.8 { endpointSilenceSeconds = d.endpointSilenceSeconds }
            // Conversations in Spanish near the Mac woke the free detector and their sentences were taken as
            // commands: the wake-word check is on unless the user had turned it on or off since revision 2.
            if !verifyWakeWord { verifyWakeWord = d.verifyWakeWord }
        }
        revision = Self.currentRevision
    }

    /// The language Friday speaks when it has to say something before hearing the user (prompts, acknowledgements).
    public var promptLanguage: Language {
        switch spokenLanguage {
        case .english: return .en
        case .spanish: return .es
        case .automatic: return Language(hint: Locale.current.language.languageCode?.identifier) ?? .en
        }
    }
}
