// The floating assistant panel; adapted from the wake-word project's ActivationHUD (same author).
import AppKit
import FridayAssistant
import FridaySpeech
import Observation
import SwiftUI

/// A discreet panel near the top of the screen: listening state, live transcript, the answer, task progress and
/// the buttons of a pending question. It never steals keyboard focus; it accepts clicks only while a question
/// is pending.
@MainActor
final class AssistantHUDController {
    private let model: AppModel
    private let hudModel = HUDModel()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    init(model: AppModel) { self.model = model }

    func update(for snapshot: AssistantSnapshot) {
        let wasListening = hudModel.isListening
        let previousPending = hudModel.pending?.id
        hudModel.phase = snapshot.phase
        hudModel.inVoiceSession = snapshot.inVoiceSession
        hudModel.pending = snapshot.pending
        hudModel.steps = snapshot.currentSteps
        hudModel.browserLine = snapshot.browserStatusLine
        if let last = snapshot.transcript.last(where: { $0.role == .assistant }) { hudModel.answer = last.text }
        if let user = snapshot.transcript.last(where: { $0.role == .user }) { hudModel.request = user.text }
        // A voice session keeps the panel up from the wake word to the end, follow-up window and the moments between
        // phases included; a typed command shows it while busy; a question keeps it until answered.
        let visible = snapshot.inVoiceSession || snapshot.phase.isBusy || snapshot.pending != nil
        if visible { show() } else if hudModel.isVisible { hideSoon() }
        panel?.ignoresMouseEvents = snapshot.pending == nil
        // VoiceOver hears what matters: that Friday started listening, and a question it must answer.
        if hudModel.isListening, !wasListening {
            announce(model.t("Friday is listening", "Friday está escuchando"))
        } else if let pending = snapshot.pending, pending.id != previousPending {
            announce(pending.question)
        }
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func hideImmediately() {
        hideTask?.cancel()
        hudModel.isVisible = false
        panel?.orderOut(nil)
    }

    private func show() {
        hideTask?.cancel()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !hudModel.isVisible {
            position(panel)
            panel.orderFrontRegardless()
            hudModel.isVisible = true
        }
    }

    private func hideSoon() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))   // leave the answer readable
            guard !Task.isCancelled, let self else { return }
            self.hudModel.isVisible = false
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NonActivatingPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 260), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: AssistantHUDView(model: hudModel, app: model))
        return panel
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.maxY - size.height + 6))
    }
}

private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
final class HUDModel {
    var isVisible = false
    var phase: AssistantPhase = .idle
    var inVoiceSession = false
    var request = ""
    var answer = ""
    var steps: [String] = []
    var pending: PendingPrompt?
    var browserLine: String?

    var isListening: Bool { if case .listening = phase { true } else { false } }
}

struct AssistantHUDView: View {
    var model: HUDModel
    var app: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The state in a word or two, always shown above what is being said (the headline carries the words).
    private var stateLabel: String {
        if model.pending != nil { return app.t("Waiting for you to confirm", "Esperando tu confirmación") }
        switch model.phase {
        case .idle: return model.inVoiceSession ? app.t("In conversation", "Conversando") : app.t("Waiting for “Jarvis”", "Esperando «Jarvis»")
        case .listening: return app.t("Listening", "Escuchando")
        case .thinking: return app.t("Understanding", "Comprendiendo")
        case .acting: return app.t("Working on it", "Ejecutando la tarea")
        case .speaking: return app.t("Replying", "Respondiendo")
        case .interrupted: return app.t("Interrupted", "Interrumpido")
        case .waiting: return app.t("Waiting for your answer", "Esperando tu respuesta")
        case .error: return app.t("Error", "Error")
        }
    }

    private var headline: String {
        switch model.phase {
        case .idle: return model.inVoiceSession ? app.t("Listening…", "Escuchando…") : app.t("Done", "Hecho")
        case .listening(let partial): return partial.isEmpty ? app.t("Listening…", "Escuchando…") : partial
        case .thinking: return app.t("Thinking…", "Pensando…")
        case .acting(let step): return step
        case .speaking: return app.t("Speaking", "Hablando")
        case .interrupted(let partial): return partial.isEmpty ? app.t("Paused — listening…", "En pausa — te escucho…") : partial
        case .waiting(let question): return question
        case .error(let message): return message
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                FridayOrb(animated: !reduceMotion, phase: model.phase).frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Friday").font(.system(.headline, design: .rounded, weight: .semibold))
                        Text(stateLabel).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 1).background(Capsule().fill(.quaternary))
                            .contentTransition(.opacity).animation(.easeInOut(duration: 0.15), value: stateLabel)
                    }
                    Text(headline).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        .contentTransition(.opacity).animation(.easeInOut(duration: 0.2), value: headline)
                }
                Spacer(minLength: 0)
                VoiceWaveform(phase: model.phase, inSession: model.inVoiceSession, animated: !reduceMotion && model.isVisible,
                              level: { app.composition.recorder.lastLevelDecibels })
                    .frame(width: 92, height: 30)
            }
            if case .speaking(let text) = model.phase, !text.isEmpty {
                Text(text).font(.body).lineLimit(5).fixedSize(horizontal: false, vertical: true)
            } else if case .idle = model.phase, !model.answer.isEmpty {
                Text(model.answer).font(.body).lineLimit(5).fixedSize(horizontal: false, vertical: true)
            }
            if !model.steps.isEmpty, case .acting = model.phase {
                HStack(spacing: 6) {
                    ForEach(model.steps.prefix(4), id: \.self) { step in
                        Text(step).font(.caption).padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(.quaternary))
                    }
                }
            }
            if let line = model.browserLine { Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if let pending = model.pending {
                HStack(spacing: 8) {
                    switch pending.kind {
                    case .clarification where !pending.options.isEmpty:
                        ForEach(Array(pending.options.enumerated()), id: \.offset) { index, option in
                            Button(option) { app.answer(pending, index: index, approve: nil) }.buttonStyle(.bordered).controlSize(.small)
                        }
                        Button(app.t("Cancel", "Cancelar")) { app.answer(pending, index: nil, approve: false) }.buttonStyle(.borderless).controlSize(.small)
                    case .clarification:
                        // An open question: the answer is spoken or typed in the chat; the only button dismisses it.
                        Text(app.t("Say or type your answer.", "Dilo o escríbelo en el chat.")).font(.caption).foregroundStyle(.secondary)
                        Button(app.t("Cancel", "Cancelar")) { app.answer(pending, index: nil, approve: false) }.buttonStyle(.bordered).controlSize(.small)
                    case .browserManual:
                        Button(app.t("Done", "Listo")) { app.answer(pending, index: nil, approve: true) }.buttonStyle(.borderedProminent).controlSize(.small)
                        Button(app.t("Cancel", "Cancelar")) { app.answer(pending, index: nil, approve: false) }.buttonStyle(.bordered).controlSize(.small)
                    default:
                        Button(app.t("Confirm", "Confirmar")) { app.answer(pending, index: nil, approve: true) }.buttonStyle(.borderedProminent).controlSize(.small)
                        Button(app.t("Cancel", "Cancelar")) { app.answer(pending, index: nil, approve: false) }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(width: 480, alignment: .leading)
        .background { RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.regularMaterial) }
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 1))
        .background { RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.black.opacity(0.001)).shadow(color: .black.opacity(0.28), radius: 18, y: 8) }
        .scaleEffect(model.isVisible ? 1 : 0.9, anchor: .top)
        .opacity(model.isVisible ? 1 : 0)
        .offset(y: model.isVisible ? 0 : -14)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.25), value: model.isVisible)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 14)
        .accessibilityElement(children: .contain)
    }
}

/// The orb: cyan while listening, violet while thinking, green while acting, warm while speaking.
struct FridayOrb: View {
    var animated = true
    var phase: AssistantPhase = .idle

    private var tint: Color {
        switch phase {
        case .listening: return .cyan
        case .thinking: return .purple
        case .acting: return .green
        case .speaking: return .orange
        case .interrupted: return .teal
        case .waiting: return .yellow
        case .error: return .red
        case .idle: return .cyan
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animated)) { context in
            let t = animated ? context.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                ForEach(0..<3, id: \.self) { ring in
                    let p = (t * 0.9 + Double(ring) / 3).truncatingRemainder(dividingBy: 1)
                    Circle().strokeBorder(tint.opacity((1 - p) * 0.5), lineWidth: 1.5).scaleEffect(0.55 + p * 0.55)
                }
                Circle()
                    .fill(RadialGradient(colors: [.white.opacity(0.95), tint, tint.opacity(0.6)], center: UnitPoint(x: 0.35, y: 0.3), startRadius: 1, endRadius: 22))
                    .scaleEffect(0.52 + 0.04 * sin(t * 4))
                    .shadow(color: tint.opacity(0.7), radius: 6)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A small live waveform: the microphone's level while Friday listens (and while it is interrupted or waiting for a
/// follow-up), a soft wave while it speaks, a slow shimmer while it thinks or works. Sampled at 30 Hz only while the
/// panel is visible; the level is a plain property of the recorder, so nothing here allocates audio.
struct VoiceWaveform: View {
    var phase: AssistantPhase
    var inSession: Bool
    var animated: Bool
    var level: () -> Float
    @State private var history = [Float](repeating: 0, count: 18)

    private var listensToMicrophone: Bool {
        switch phase {
        case .listening, .interrupted, .waiting: return true
        case .idle: return inSession
        default: return false
        }
    }

    private var tint: Color {
        switch phase {
        case .speaking: return .orange
        case .thinking: return .purple
        case .acting: return .green
        case .error: return .red
        default: return .cyan
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animated)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { canvas, size in
                let count = history.count
                let gap: CGFloat = 2
                let width = (size.width - gap * CGFloat(count - 1)) / CGFloat(count)
                for index in 0..<count {
                    let value: CGFloat
                    if listensToMicrophone {
                        value = CGFloat(history[index])
                    } else if case .speaking = phase {
                        value = 0.35 + 0.3 * CGFloat(sin(t * 7 + Double(index) * 0.7)) * CGFloat(sin(t * 2.3 + Double(index) * 0.21))
                    } else {
                        value = 0.12 + 0.08 * CGFloat(sin(t * 3 + Double(index) * 0.5))
                    }
                    let height = max(3, min(1, max(0, value)) * size.height)
                    let rect = CGRect(x: CGFloat(index) * (width + gap), y: (size.height - height) / 2, width: width, height: height)
                    canvas.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(tint.opacity(0.85)))
                }
            }
            .onChange(of: context.date) {
                guard listensToMicrophone else { return }
                // −60 dB (a quiet room) to −15 dB (close speech), eased so ordinary talk fills the bars.
                let normalised = max(0, min(1, (level() + 60) / 45))
                history.removeFirst()
                history.append(sqrt(normalised))
            }
        }
        .accessibilityHidden(true)
    }
}
