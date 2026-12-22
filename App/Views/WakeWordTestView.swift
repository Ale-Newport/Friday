import SwiftUI
import WakeWordCore
import WakeWordKit

/// "Test the wake word": the runtime's accuracy test (`AccuracyTestRunner`) with prompts on screen. Friday counts
/// detections only — nothing is recorded, nothing is sent anywhere, and the assistant is not activated while it runs.
struct WakeWordTestView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var planID = "mixed-es"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.t("Test the wake word", "Probar la palabra de activación")).font(.title2.bold())
            let plans = WakeWordTestPlans.all(spanish: model.prefersSpanish)
            if case .idle = model.wakeTest.phase {
                Picker(model.t("Test", "Prueba"), selection: $planID) {
                    ForEach(plans) { plan in Text(plan.title).tag(plan.id) }
                }
                if let plan = plans.first(where: { $0.id == planID }) {
                    Text(plan.instructions).foregroundStyle(.secondary)
                }
                Text(model.t("Only counts and timings are kept; no audio is recorded. Friday does not answer during the test.",
                             "Solo se guardan recuentos y tiempos; no se graba audio. Friday no responde durante la prueba."))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(model.t("Start", "Empezar")) { if let plan = plans.first(where: { $0.id == planID }) { model.startWakeTest(plan) } }
                        .buttonStyle(.borderedProminent)
                    Spacer()
                    Button(model.t("Close", "Cerrar")) { dismiss() }
                }
            } else {
                progress
            }
            if !model.wakeTestResults.isEmpty {
                Divider()
                Text(model.t("Earlier results", "Resultados anteriores")).font(.headline)
                ForEach(model.wakeTestResults.suffix(5).reversed()) { result in
                    Text(resultLine(result)).font(.callout).monospacedDigit()
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear { model.refreshWakeTestResults() }
    }

    @ViewBuilder private var progress: some View {
        let progress = model.wakeTest
        switch progress.phase {
        case .prompting(let prompt, let trial, let of):
            Text(model.t("Trial \(trial) of \(of)", "Intento \(trial) de \(of)")).foregroundStyle(.secondary)
            Text(prompt).font(.system(size: 34, weight: .semibold)).frame(maxWidth: .infinity, minHeight: 90)
        case .resting(let trial, let of):
            Text(model.t("Trial \(trial) of \(of)", "Intento \(trial) de \(of)")).foregroundStyle(.secondary)
            Text("…").font(.system(size: 34)).frame(maxWidth: .infinity, minHeight: 90)
        case .freeRun(let remaining):
            Text(model.t("Keep talking or playing sound without saying “Jarvis”: \(Int(remaining)) s left",
                         "Sigue hablando o con sonido sin decir «Jarvis»: quedan \(Int(remaining)) s"))
                .frame(maxWidth: .infinity, minHeight: 90)
        case .finished:
            if let result = progress.result { Text(resultLine(result)).font(.title3).monospacedDigit() }
        case .idle:
            EmptyView()
        }
        HStack {
            Text(model.t("Heard \(progress.hits) · missed \(progress.misses) · false activations \(progress.falseActivations)",
                         "Oídas \(progress.hits) · perdidas \(progress.misses) · activaciones falsas \(progress.falseActivations)"))
                .monospacedDigit()
            Spacer()
            if case .finished = progress.phase {
                Button(model.t("Done", "Hecho")) { model.resetWakeTest() }.buttonStyle(.borderedProminent)
            } else {
                Button(model.t("Stop", "Parar")) { model.stopWakeTest() }
            }
        }
    }

    private func resultLine(_ result: AccuracyRunResult) -> String {
        var parts = [result.title]
        if let rate = result.hitRate { parts.append(model.t("heard \(Int((rate * 100).rounded())) % (\(result.hits)/\(result.positiveTrials))", "oídas \(Int((rate * 100).rounded())) % (\(result.hits)/\(result.positiveTrials))")) }
        if result.negativeTrials > 0 { parts.append(model.t("\(result.falseAccepts) of \(result.negativeTrials) look-alikes woke it", "\(result.falseAccepts) de \(result.negativeTrials) parecidas lo activaron")) }
        if result.unpromptedDetections > 0 { parts.append(model.t("\(result.unpromptedDetections) unprompted", "\(result.unpromptedDetections) sin pedirlo")) }
        if let latency = result.meanDetectionLatencyMs { parts.append(String(format: "%.0f ms", latency)) }
        if !result.completed { parts.append(model.t("(stopped)", "(detenida)")) }
        return parts.joined(separator: " · ")
    }
}

/// The tests offered, in the person's language: the name alone, the look-alikes Spanish speakers produce, both mixed,
/// and two minutes of talk.
enum WakeWordTestPlans {
    static let decoysSpanish = ["ya ves", "ya había", "Javi", "Harvey", "Charles", "Javier", "hallarlo", "llevarlos", "a ver si", "gallardo"]

    static func all(spanish: Bool) -> [AccuracyPlan] {
        guard spanish else { return [.mixed, .sayJarvis20, .similarSounds, .normalSpeech] }
        return [
            AccuracyPlan(id: "mixed-es", title: "«Jarvis» y palabras parecidas",
                         instructions: "Di lo que aparezca. «Jarvis» debe activarlo; las demás, no.",
                         kind: .prompted((0..<24).map { index in
                             index % 3 == 2
                                 ? AccuracyTrial(prompt: "Di «\(decoysSpanish[(index / 3) % decoysSpanish.count])»", expectsDetection: false)
                                 : AccuracyTrial(prompt: ["Di «Jarvis»", "Di «Oye Jarvis»", "Di «Jarvis» bajito", "Di «Hey Jarvis»"][index % 4], expectsDetection: true)
                         })),
            AccuracyPlan(id: "say-20-es", title: "Decir «Jarvis» 20 veces",
                         instructions: "Di «Jarvis» cada vez que aparezca, con tu volumen normal (prueba también desde más lejos).",
                         kind: .prompted((1...20).map { AccuracyTrial(prompt: "Di «Jarvis» (\($0) de 20)", expectsDetection: true) })),
            AccuracyPlan(id: "decoys-es", title: "Solo palabras parecidas",
                         instructions: "Di cada palabra que aparezca. Ninguna debe activar a Friday.",
                         kind: .prompted(decoysSpanish.map { AccuracyTrial(prompt: "Di «\($0)»", expectsDetection: false) })),
            AccuracyPlan(id: "speech-120-es", title: "Conversación normal (2 min)",
                         instructions: "Habla, lee en voz alta o pon un pódcast sin decir «Jarvis». Cada activación es falsa.",
                         kind: .freeRun(duration: 120)),
        ]
    }
}
