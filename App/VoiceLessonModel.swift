import AppKit
import Observation
import SwiftUI
import WakeWordCore
import WakeWordKit

/// "Train «Jarvis»": follows a ``VoiceLesson`` (record the name, intonations, the person's own variants, ordinary talk;
/// then the tuner — which also hears every recording over babble, music and noise — proposes a profile to install).
@MainActor
@Observable
final class VoiceLessonModel {
    private(set) var state: VoiceLessonState
    let script: VoiceLessonScript
    private(set) var hasStarted = false
    private let lesson: VoiceLesson
    private var follower: Task<Void, Never>?

    init(lesson: VoiceLesson, script: VoiceLessonScript) {
        self.lesson = lesson
        self.script = script
        self.state = VoiceLessonState(stepCount: script.steps.count)
        follower = Task { [weak self] in
            for await update in await lesson.stateUpdates() {
                guard let self else { return }
                self.state = update
            }
        }
    }

    var step: VoiceLessonScript.Step? { script.steps.indices.contains(state.stepIndex) ? script.steps[state.stepIndex] : nil }

    var hasWorkToKeep: Bool {
        guard hasStarted else { return false }
        switch state.phase {
        case .starting, .calibrating, .recording, .readyToLearn, .learning, .installing: return true
        case .finished: return state.report?.isImprovement == true
        default: return false
        }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        Task { await lesson.begin() }
    }
    func redoStep() { Task { await lesson.redoStep() } }
    func nextStep() { Task { await lesson.finishStep() } }
    func learn() { Task { await lesson.startLearning() } }
    func install() { Task { await lesson.install() } }
    func close() {
        let lesson = lesson
        Task { [follower] in
            await lesson.cancel()
            follower?.cancel()
        }
    }
}

extension AppModel {
    /// Whether the engine in use learns from a short calibration (the neural engine) rather than the full lesson whose
    /// recordings are also replayed over noise (sherpa-onnx). Nil when it cannot learn a voice.
    var voiceLessonIsCalibration: Bool? {
        composition.voiceTrainer(engineID: wakeSettings.engineID).map { $0.lessonStyle == .compact }
    }

    /// A fresh lesson for the window (the one there, if any, is let go of). Nil when the engine cannot learn.
    func prepareVoiceLesson() {
        voiceLesson?.close()
        voiceLesson = nil
        guard let trainer = composition.voiceTrainer(engineID: wakeSettings.engineID) else {
            voiceLessonUnavailable = t("The wake-word engine in use cannot learn a voice (choose the free engine).", "El motor de activación en uso no puede aprender una voz (elige el motor gratuito).")
            return
        }
        voiceLessonUnavailable = nil
        let script = trainer.lessonStyle == .compact
            ? VoiceLessonScript.calibration(spanish: language == .es)
            : VoiceLessonScript.friday(spanish: language == .es, variants: voice.wakeWordVariants)
        let composition = composition
        let lesson = VoiceLesson(
            script: script, runtime: composition.wakeRuntime, trainer: trainer,
            environment: { [weak self] in
                await MainActor.run { composition.wakeEnvironment(sensitivity: self?.wakeSettings.sensitivity ?? 0.5) }
            },
            profileDidChange: { [weak self] in Task { @MainActor in self?.refreshVoiceProfile() } })
        voiceLesson = VoiceLessonModel(lesson: lesson, script: script)
    }

    func prepareVoiceLessonUnlessOneIsUnderWay() {
        if voiceLesson?.hasWorkToKeep != true { prepareVoiceLesson() }
    }

    func endVoiceLesson() {
        voiceLesson?.close()
        voiceLesson = nil
        refreshVoiceProfile()
    }

    func refreshVoiceProfile() {
        voiceProfile = composition.voiceTrainer(engineID: wakeSettings.engineID)?.currentProfile()
    }

    func removeVoiceProfile() {
        guard let trainer = composition.voiceTrainer(engineID: wakeSettings.engineID) else { return }
        _ = try? trainer.removeProfile()
        refreshVoiceProfile()
        let runtime = composition.wakeRuntime
        Task { _ = await runtime.reloadEngine() }
    }

    /// "Delete my training data": the voice profile, every profile set aside before it and the kept activations, for
    /// good, after a confirmation.
    func deleteVoiceTrainingData() {
        let alert = NSAlert()
        alert.messageText = t("Delete your voice training data?", "¿Borrar tus datos de entrenamiento de voz?")
        alert.informativeText = t("Your voice profile, the earlier profiles kept aside and the kept activations are deleted from this Mac. This cannot be undone; Friday goes back to the base model.",
                                  "Se borran de este Mac tu perfil de voz, los perfiles anteriores apartados y las activaciones guardadas. No se puede deshacer; Friday vuelve al modelo base.")
        alert.addButton(withTitle: t("Delete", "Borrar"))
        alert.addButton(withTitle: t("Cancel", "Cancelar"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let removed = (try? composition.voiceTrainer(engineID: wakeSettings.engineID)?.deleteAllProfiles?()) ?? 0
        let store = composition.activationSamples
        let runtime = composition.wakeRuntime
        Task {
            await store.removeAll()
            refreshActivationSamples()
            _ = await runtime.reloadEngine()
        }
        refreshVoiceProfile()
        activationLearning = t("Deleted \(removed) profile file(s) and the kept activations.", "Borrados \(removed) archivo(s) de perfil y las activaciones guardadas.")
    }

    /// The optional speaker check: only the voice of the installed profile wakes Friday.
    func setSpeakerCheck(_ on: Bool) {
        guard let trainer = composition.voiceTrainer(engineID: wakeSettings.engineID), let set = trainer.setSpeakerCheck else { return }
        do { try set(on) } catch { notice = error.localizedDescription }
        refreshVoiceProfile()
        let runtime = composition.wakeRuntime
        Task { _ = await runtime.reloadEngine() }
    }
}
