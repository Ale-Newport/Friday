import AppKit
import Combine
import FridayAssistant
import FridayBrowser
import FridayComputer
import FridayCore
import FridayIntegrations
import FridayIntelligence
import FridaySpeech
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label(model.t("General", "General"), systemImage: "gearshape") }
            VoiceSettingsView().tabItem { Label(model.t("Voice", "Voz"), systemImage: "waveform") }
            IntelligenceSettingsView().tabItem { Label(model.t("Intelligence", "Inteligencia"), systemImage: "brain") }
            BrowserSettings().tabItem { Label(model.t("Browser", "Navegador"), systemImage: "globe") }
            IntegrationsSettings().tabItem { Label(model.t("Integrations", "Integraciones"), systemImage: "square.grid.2x2") }
            PermissionsSettings().tabItem { Label(model.t("Permissions", "Permisos"), systemImage: "lock.shield") }
            PrivacySettings().tabItem { Label(model.t("Privacy & Memory", "Privacidad y memoria"), systemImage: "hand.raised") }
        }
        .frame(width: 640, height: 560)
        .noticeAlert()
    }
}

struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var recording = false
    @State private var testingWakeWord = false
    /// What the control channel is doing right now, so the toggle never looks on while nothing is listening.
    private var ipcStatusText: String {
        let ipc = model.composition.ipc
        if ipc.isRunning { return model.t("Listening at \(ipc.socketPath)", "Escuchando en \(ipc.socketPath)") }
        if let error = ipc.lastError { return error }
        return model.t("Off", "Desactivado")
    }

    var body: some View {
        Form {
            Section(model.t("Activation", "Activación")) {
                Toggle(model.t("Listen for “\(model.voice.wakeWord)”", "Escuchar «\(model.voice.wakeWord)»"), isOn: Binding(get: { model.voice.wakeWordEnabled }, set: { model.setWakeWordEnabled($0) }))
                TextField(model.t("Wake word (requires a matching detector model; “Jarvis” is built in)", "Palabra de activación (requiere un modelo; «Jarvis» viene incluido)"), text: model.voiceBinding(\.wakeWord))
                HStack {
                    Text(model.t("Keyboard shortcut", "Atajo de teclado"))
                    Spacer()
                    HotKeyRecorder(combo: model.hotkey, recording: $recording) { model.setHotkey($0) }
                    Toggle("", isOn: Binding(get: { model.hotkeyEnabled }, set: { model.setHotkeyEnabled($0) })).labelsHidden()
                }
                if let error = model.hotkeyError { Text(error).font(.caption).foregroundStyle(.red) }
                Toggle(model.t("Open at login", "Abrir al iniciar sesión"), isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            }
            Section(model.t("Language", "Idioma")) {
                Picker(model.t("Reply language", "Idioma de respuesta"), selection: model.engineBinding(\.languagePreference)) {
                    Text(model.t("Automatic (match what I say)", "Automático (según lo que diga)")).tag(LanguagePreference.automatic)
                    Text("English").tag(LanguagePreference.english)
                    Text("Español").tag(LanguagePreference.spanish)
                }
            }
            Section(model.t("Wake-word detection", "Detección de la palabra")) {
                Picker(model.t("Detector", "Detector"), selection: Binding(get: { model.wakeSettings.engineID }, set: { id in model.updateWake { $0.engineID = id } })) {
                    ForEach(model.wakeEngines, id: \.id) { engine in Text(engine.name).tag(engine.id) }
                }
                if let threshold = model.wakeSecondStageThreshold {
                    Text(model.t("Second check: on. Each detection is looked at again by a second network over the last 1.5 s of sound, which vetoes look-alikes such as “ya ves” or “llevarlos” (threshold \(String(format: "%.2f", threshold))).",
                                 "Segunda comprobación: activada. Cada detección la revisa otra red sobre el último segundo y medio de sonido, que descarta parecidas como «ya ves» o «llevarlos» (umbral \(String(format: "%.2f", threshold)))."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Text(model.t("Sensitivity", "Sensibilidad"))
                    Slider(value: Binding(get: { Double(model.wakeSettings.sensitivity) }, set: { value in model.updateWake { s in s.sensitivity = Float(value) } }), in: 0...1)
                }
                Text(model.t("Raise it for accents or distance; lower it if TV or conversation triggers Friday. The middle is the measured sweet spot (docs/WAKE_WORD_BENCHMARK.md).", "Súbela para acentos o distancia; bájala si la tele o una conversación activan a Friday. El punto medio es el óptimo medido (docs/WAKE_WORD_BENCHMARK.md)."))
                    .font(.caption).foregroundStyle(.secondary)
                Text(model.wakeStatusText).font(.caption)
                if case .error = model.wake.state { Button(model.t("Retry", "Reintentar")) { model.retryWakeWord() } }
                Button(model.t("Test the wake word…", "Probar la palabra de activación…")) { testingWakeWord = true }
                    .disabled(!model.voice.wakeWordEnabled)
            }
            .sheet(isPresented: $testingWakeWord) { WakeWordTestView() }
            Section(model.t("Teach it how you call it", "Enséñale cómo lo llamas")) {
                TextField(model.t("Other ways you call it (comma-separated): Jarbis, Yarvis, hey Jarvis…", "Otras formas de llamarlo (separadas por comas): Jarbis, Yarvis, hey Jarvis…"),
                          text: Binding(get: { model.voice.wakeWordVariants.joined(separator: ", ") },
                                        set: { text in model.updateVoice { $0.wakeWordVariants = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } } }))
                Text(model.t("Recorded in the lesson below, accepted by the wake-word check and removed from your commands.", "Se graban en la lección de abajo, se aceptan al comprobar la palabra y se quitan de tus órdenes."))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(model.t("Train “Jarvis”…", "Entrenar «Jarvis»…")) {
                        model.prepareVoiceLessonUnlessOneIsUnderWay()
                        openWindow(id: VoiceLessonWindow.id)
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    Spacer()
                    if model.voiceProfile != nil {
                        Text(model.t("Your voice profile is in use", "Tu perfil de voz está en uso")).font(.caption).foregroundStyle(.secondary)
                        Button(model.t("Remove", "Quitar")) { model.removeVoiceProfile() }
                    }
                }
                if let profile = model.voiceProfile {
                    Text(profile.summary + ".").font(.caption).foregroundStyle(.secondary)
                    if let check = profile.speakerCheck {
                        Toggle(model.t("Only my voice wakes Friday (speaker check)", "Solo mi voz activa a Friday (verificación del hablante)"),
                               isOn: Binding(get: { check }, set: { model.setSpeakerCheck($0) }))
                        Text(model.t("Other people saying “Jarvis” are ignored. Your voice changes (a cold, whispering, distance), so check the figure above “with the speaker check on” before relying on it; turn it off if Friday stops hearing you.",
                                     "Se ignora a otras personas que digan «Jarvis». Tu voz cambia (un resfriado, susurrar, la distancia): comprueba arriba cuántas de tus grabaciones se oyen con la verificación activada («with the speaker check on») antes de confiar en ella, y desactívala si Friday deja de oírte."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if model.voiceLessonIsCalibration == true {
                    Text(model.t("About three minutes: the name plainly, in different ways (quietly, quickly, asking), from further away, with “hey”/“oye”, followed by a request, and a short reading that starts with words that sound like it. What Friday learns is kept only if it hears more of your held-out recordings than the base model, without waking on your reading or on a bank of look-alike words.",
                                 "Unos tres minutos: el nombre tal cual, de varias maneras (bajito, rápido, preguntando), desde más lejos, con «oye»/«hey», seguido de una petición, y una lectura corta que empieza con palabras que se le parecen. Lo aprendido solo se queda si oye más de tus grabaciones de prueba que el modelo base, sin activarse con tu lectura ni con un banco de palabras parecidas."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(model.t("About four minutes: the name plainly, with different intonations, your variants and a short reading. Friday then also tests every recording over people talking, music and fan noise, so it keeps working with the TV or music on.",
                                 "Unos cuatro minutos: el nombre tal cual, con distintas entonaciones, tus variantes y una lectura corta. Después Friday prueba cada grabación con gente hablando, música y ruido de fondo, para que siga funcionando con la tele o música puesta."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .task { model.refreshVoiceProfile() }
            Section(model.t("Local control channel", "Canal de control local")) {
                Toggle(model.t("Allow `fridayctl` and other local programs to send commands", "Permitir que `fridayctl` y otros programas locales envíen comandos"), isOn: model.engineBinding(\.ipcEnabled))
                Text(model.ipcStatusText).font(.caption).foregroundStyle(model.engineSettings.ipcEnabled && !model.composition.ipc.isRunning ? .red : .secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct HotKeyRecorder: View {
    var combo: HotKeyCombo
    @Binding var recording: Bool
    var onChange: (HotKeyCombo) -> Void
    @State private var monitor: Any?

    var body: some View {
        Button(recording ? "…" : combo.display) {
            recording.toggle()
            if recording {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    if let new = HotKeyCombo.from(event: event) { onChange(new) }
                    recording = false
                    if let monitor { NSEvent.removeMonitor(monitor) }
                    monitor = nil
                    return nil
                }
            } else if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
        .buttonStyle(.bordered).frame(minWidth: 90)
    }
}

/// The chosen conversation engine's own model, when it is installed on demand: its size before anything is fetched,
/// the install's progress, and removing it.
struct ConversationModelRow: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingRemoval = false

    var body: some View {
        switch model.conversationModelState {
        case .installed(let bytes)?:
            HStack {
                Label(model.t("Model installed", "Modelo instalado") + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file),
                      systemImage: "checkmark.circle")
                Spacer()
                Button(model.t("Remove…", "Eliminar…"), role: .destructive) { confirmingRemoval = true }
            }
            .confirmationDialog(model.t("Remove the model from Friday?", "¿Quitar el modelo de Friday?"), isPresented: $confirmingRemoval) {
                Button(model.t("Remove", "Eliminar"), role: .destructive) { model.removeConversationModel() }
            } message: {
                Text(model.t("Friday goes back to its own pipeline. A copy that another tool downloaded stays where it is.",
                             "Friday vuelve a su cadena propia. Una copia descargada por otra herramienta se queda donde está."))
            }
        case .notInstalled(let size, let alreadyOnThisMac)?:
            if let progress = model.conversationModelProgress {
                ProgressView(value: progress) { Text(model.t("Installing the model…", "Instalando el modelo…")) }
            } else if alreadyOnThisMac {
                Button(model.t("Use the copy already on this Mac (no download)", "Usar la copia que ya hay en este Mac (sin descargar)")) {
                    model.installConversationModel()
                }
            } else {
                Button(model.t("Download the model (", "Descargar el modelo (") + ByteCountFormatter.string(fromByteCount: size, countStyle: .file) + ")") {
                    model.installConversationModel()
                }
            }
        case .cannotInstall(let why)?:
            Text(model.t(why.en, why.es)).font(.caption).foregroundStyle(.secondary)
        case nil:
            EmptyView()
        }
    }
}

struct VoiceSettingsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Form {
            Section(model.t("Conversation", "Conversación")) {
                Toggle(model.t("Full duplex: keep listening while Friday speaks and works", "Full duplex: seguir escuchando mientras Friday habla y trabaja"), isOn: model.voiceBinding(\.fullDuplex))
                Text(model.t("Talk over Friday at any moment: “wait” pauses it, “go on” resumes, “forget it” cancels what you mean, and a correction (“no, from Heathrow”) changes the task that is running.",
                             "Háblale encima cuando quieras: «espera» lo pausa, «continúa» sigue, «olvídalo» cancela aquello a lo que te refieres y una corrección («no, desde Heathrow») cambia la tarea en marcha."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(model.t("Echo cancellation (remove Friday's own voice from the microphone)", "Cancelación de eco (quitar la voz de Friday del micrófono)"), isOn: model.voiceBinding(\.echoCancellation))
                    .disabled(!model.voice.fullDuplex)
                Text(model.t("macOS voice processing, with its noise suppression and level control, during conversations on the Mac's speakers. With headphones there is no echo, so it is not used.",
                             "El procesado de voz de macOS, con su supresión de ruido y control de nivel, durante las conversaciones por los altavoces del Mac. Con auriculares no hay eco y no se usa."))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(model.t("Interruption sensitivity", "Sensibilidad a interrupciones"), selection: model.voiceBinding(\.interruptionSensitivity)) {
                    Text(model.t("Low (only clear interruptions)", "Baja (solo interrupciones claras)")).tag(VoiceSettings.InterruptionSensitivity.low)
                    Text(model.t("Normal", "Normal")).tag(VoiceSettings.InterruptionSensitivity.normal)
                    Text(model.t("High (short words stop it)", "Alta (basta una palabra corta)")).tag(VoiceSettings.InterruptionSensitivity.high)
                }
                Picker(model.t("Conversation engine", "Motor de conversación"), selection: model.voiceBinding(\.conversationProvider)) {
                    ForEach(model.conversationProviders, id: \.id) { provider in Text(provider.name).tag(provider.id) }
                }
                if let summary = model.conversationEngineSummary {
                    Text(model.t(summary.en, summary.es)).font(.caption).foregroundStyle(.secondary)
                }
                ConversationModelRow()
            }
            .task(id: model.voice.conversationProvider) { await model.refreshConversationEngine() }
            Section(model.t("Listening", "Escucha")) {
                Picker(model.t("Speech recognition", "Reconocimiento de voz"), selection: model.voiceBinding(\.recognizerID)) {
                    ForEach(model.recognizers, id: \.id) { engine in Text(engine.name + (engine.availability.isAvailable ? "" : " (unavailable)")).tag(engine.id) }
                }
                Picker(model.t("Spoken language", "Idioma hablado"), selection: model.voiceBinding(\.spokenLanguage)) {
                    Text(model.t("Spanish and English (automatic)", "Español e inglés (automático)")).tag(LanguagePreference.automatic)
                    Text("English").tag(LanguagePreference.english)
                    Text("Español").tag(LanguagePreference.spanish)
                }
                Toggle(model.t("Keep listening for follow-ups after answering", "Seguir escuchando tras responder"), isOn: model.voiceBinding(\.conversationMode))
                HStack { Text(model.t("Follow-up window", "Ventana para continuar")); Slider(value: model.voiceBinding(\.conversationTimeoutSeconds), in: 2...30, step: 1); Text("\(Int(model.voice.conversationTimeoutSeconds)) s").monospacedDigit() }
                HStack { Text(model.t("End of sentence after", "Fin de frase tras")); Slider(value: model.voiceBinding(\.endpointSilenceSeconds), in: 0.4...2, step: 0.1); Text(String(format: "%.1f s", model.voice.endpointSilenceSeconds)).monospacedDigit() }
                Picker(model.t("When activated", "Al activarse"), selection: model.voiceBinding(\.acknowledgementStyle)) {
                    Text(model.t("Chime", "Tono")).tag(VoiceSettings.Acknowledgement.chime)
                    Text(model.t("Say “Yes?”", "Decir «¿Sí?»")).tag(VoiceSettings.Acknowledgement.spoken)
                    Text(model.t("Silent", "Silencio")).tag(VoiceSettings.Acknowledgement.silent)
                }
                Toggle(model.t("Let me interrupt Friday while it speaks", "Permitirme interrumpir a Friday mientras habla"), isOn: model.voiceBinding(\.bargeInEnabled))
                Text(model.t("Saying “stop”, “para”, “cállate” or “basta” at any moment — while Friday thinks, acts or speaks — stops everything silently and goes back to waiting for “Jarvis”.", "Decir «para», «cállate», «basta» o «stop» en cualquier momento — mientras Friday piensa, actúa o habla — lo detiene todo en silencio y vuelve a esperar «Jarvis»."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(model.t("Say “one moment” when a task takes a while", "Decir «un momento» cuando una tarea tarda"), isOn: model.voiceBinding(\.acknowledgeLongTasks))
                Toggle(model.t("Double-check the wake word before answering", "Comprobar la palabra de activación antes de responder"), isOn: model.voiceBinding(\.verifyWakeWord))
                if model.voice.verifyWakeWord {
                    Toggle(model.t("Only when the detector is unsure", "Solo cuando el detector duda"), isOn: model.voiceBinding(\.verifyOnlyUncertain))
                }
                Text(model.t("Runs a quick recognition of what was just heard and ignores activations that do not contain “Jarvis”. Checking only uncertain detections keeps confident ones instant.", "Reconoce rápidamente lo que acaba de oír e ignora las activaciones que no contienen «Jarvis». Comprobar solo las dudosas mantiene instantáneas las seguras."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(model.t("Answer short commands sooner", "Responder antes a las órdenes cortas"), isOn: model.voiceBinding(\.adaptiveEndpointing))
                Text(model.t("“Open Chrome”, “what time is it?”, “stop”: Friday stops listening after a short pause instead of waiting for the full end-of-sentence silence.", "«Abre Chrome», «¿qué hora es?», «para»: Friday deja de escuchar tras una pausa corta en lugar de esperar todo el silencio de fin de frase."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(model.t("“Jarvis” interrupts Friday while it works or speaks", "«Jarvis» interrumpe a Friday mientras trabaja o habla"), isOn: model.voiceBinding(\.wakeWordDuringSpeech))
            }
            Section(model.t("Speaking", "Habla")) {
                Toggle(model.t("Speak answers to voice requests", "Responder en voz alta a las peticiones por voz"), isOn: model.voiceBinding(\.speakResponses))
                Toggle(model.t("Also speak answers to typed requests", "Responder en voz alta también a lo escrito"), isOn: model.voiceBinding(\.speakTypedResponses))
                Picker(model.t("Voice engine", "Motor de voz"), selection: model.voiceBinding(\.ttsEngineID)) {
                    ForEach(model.ttsEngines, id: \.id) { engine in Text(engine.name + (engine.availability.isAvailable ? "" : " — " + describe(engine.availability))).tag(engine.id) }
                }
                .onChange(of: model.voice.ttsEngineID) { _, _ in Task { await model.refreshVoiceEngines() } }
                Picker(model.t("English voice", "Voz en inglés"), selection: Binding(get: { model.voice.englishVoiceID ?? "" }, set: { value in model.updateVoice { s in s.englishVoiceID = value.isEmpty ? nil : value } })) {
                    Text(model.t("Default", "Por defecto")).tag("")
                    ForEach(model.voices.filter { $0.baseLanguage == .en }) { Text($0.name).tag($0.id) }
                }
                Picker(model.t("Spanish voice", "Voz en español"), selection: Binding(get: { model.voice.spanishVoiceID ?? "" }, set: { value in model.updateVoice { s in s.spanishVoiceID = value.isEmpty ? nil : value } })) {
                    Text(model.t("Default", "Por defecto")).tag("")
                    ForEach(model.voices.filter { $0.baseLanguage == .es }) { Text($0.name).tag($0.id) }
                }
                HStack { Text(model.t("Rate", "Velocidad")); Slider(value: Binding(get: { Double(model.voice.speakingRate) }, set: { value in model.updateVoice { s in s.speakingRate = Float(value) } }), in: 0.6...1.6, step: 0.05) }
                HStack { Text(model.t("Volume", "Volumen")); Slider(value: Binding(get: { Double(model.voice.speakingVolume) }, set: { value in model.updateVoice { s in s.speakingVolume = Float(value) } }), in: 0...1) }
                HStack {
                    Button(model.t("Preview English", "Probar inglés")) { model.previewVoice(language: .en) }
                    Button(model.t("Preview Spanish", "Probar español")) { model.previewVoice(language: .es) }
                }
            }
            Section(model.t("Learning from use", "Aprender del uso")) {
                Toggle(model.t("Keep my activations to improve recognition", "Guardar mis activaciones para mejorar el reconocimiento"), isOn: model.voiceBinding(\.keepActivationSamples))
                Text(model.t("Keeps about two seconds around each “Jarvis”, on this Mac only (never continuous audio), up to 200 clips. Say “that wasn't for you” after a mistaken activation to mark it; when it misses you, menu bar ▸ “It didn't hear me” keeps the last 4 seconds.", "Guarda unos dos segundos alrededor de cada «Jarvis», solo en este Mac (nunca audio continuo), hasta 200 clips. Di «no era para ti» tras una activación equivocada para marcarla; si no te oye, menú ▸ «No me ha oído» guarda los últimos 4 segundos."))
                    .font(.caption).foregroundStyle(.secondary)
                let counts = model.activationSampleCounts
                Text(model.t("Kept: \(counts.confirmed) confirmed, \(counts.missed) missed, \(counts.falseActivations) mistaken, \(counts.other) unlabelled", "Guardadas: \(counts.confirmed) confirmadas, \(counts.missed) no oídas, \(counts.falseActivations) equivocadas, \(counts.other) sin etiquetar"))
                    .font(.callout)
                HStack {
                    Button(model.t("Learn from them", "Aprender de ellas")) { model.learnFromActivationSamples() }
                        .disabled(counts.confirmed + counts.missed < 6)
                    Button(model.t("Delete all", "Borrar todas"), role: .destructive) { model.deleteActivationSamples() }
                        .disabled(counts.confirmed + counts.falseActivations + counts.missed + counts.other == 0)
                }
                if let message = model.activationLearning { Text(message).font(.caption) }
            }
            .onAppear { model.refreshActivationSamples() }
            Section(model.t("Loudness", "Volumen de la voz")) {
                HStack {
                    Text(model.t("Friday's loudness", "Volumen de Friday"))
                    Slider(value: Binding(get: { Double(model.voice.audibility.preference) }, set: { value in model.updateVoice { s in s.audibility.preference = Float(value) } }), in: 0.5...1.5, step: 0.05)
                }
                Toggle(model.t("Lower music while Friday listens and speaks", "Bajar la música mientras Friday escucha y habla"), isOn: model.voiceBinding(\.audibility.duckMedia))
                Text(model.t("Music and Spotify are turned down, not paused, and put back afterwards (only if Friday already has permission to control them).", "Música y Spotify se bajan, no se pausan, y vuelven a su volumen después (solo si Friday ya tiene permiso para controlarlos)."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(model.t("Raise the Mac's volume while Friday speaks if it is too low to hear", "Subir el volumen del Mac mientras Friday habla si está demasiado bajo"), isOn: model.voiceBinding(\.audibility.raiseSystemVolume))
                if model.voice.audibility.raiseSystemVolume {
                    Toggle(model.t("Even when the output is muted", "Incluso con el sonido silenciado"), isOn: model.voiceBinding(\.audibility.evenWhenMuted))
                }
                Text(model.t("Only while Friday speaks, to a safe level for the device (lower for headphones and AirPods), and put back right after — unless you change the volume yourself meanwhile. If Friday quits mid-sentence, the volume is restored at the next launch.", "Solo mientras Friday habla, hasta un nivel seguro para el dispositivo (más bajo con auriculares y AirPods), y se restablece justo después, salvo que tú cambies el volumen entretanto. Si Friday se cierra a mitad de frase, se restablece al abrirlo."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(model.t("Vocabulary", "Vocabulario")) {
                TextField(model.t("Names, apps and words to recognise better (comma-separated)", "Nombres, apps y palabras a reconocer mejor (separadas por comas)"), text: Binding(get: { model.voice.customVocabulary.joined(separator: ", ") }, set: { text in model.updateVoice { $0.customVocabulary = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } } }))
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshVoiceEngines() }
    }

    func describe(_ availability: FridaySpeech.EngineAvailability) -> String {
        switch availability {
        case .available: return ""
        case .needsSetup(let m), .unavailable(let m): return m.resolved(model.language)
        }
    }
}

struct IntelligenceSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var apiKey = ""
    @State private var compatibleKey = ""
    var body: some View {
        Form {
            Section("ChatGPT") {
                if let account = model.chatGPT {
                    LabeledContent(model.t("Signed in as", "Sesión iniciada como"), value: account.email ?? account.subject)
                    LabeledContent(model.t("Plan usage", "Uso del plan"), value: account.planUsageGranted ? model.t("Granted", "Concedido") : model.t("Not granted", "No concedido"))
                    HStack {
                        Button(model.t("Sign out", "Cerrar sesión")) { model.signOutChatGPT() }
                        Button(model.t("Refresh models", "Actualizar modelos")) { Task { await model.refreshModels("chatgpt") } }
                    }
                } else {
                    Text(model.t("Use your ChatGPT plan through the official “Sign in with ChatGPT” flow. Your browser opens; Friday receives a token and stores it in the Keychain. Your ChatGPT conversations are not shared.", "Usa tu plan de ChatGPT con el flujo oficial «Iniciar sesión con ChatGPT». Se abre el navegador; Friday recibe un token y lo guarda en el llavero. Tus conversaciones de ChatGPT no se comparten."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(model.signInInProgress ? model.t("Waiting for the browser…", "Esperando al navegador…") : model.t("Continue with ChatGPT", "Continuar con ChatGPT")) { model.signInWithChatGPT() }.disabled(model.signInInProgress).buttonStyle(.borderedProminent)
                }
                Toggle(model.t("Use ChatGPT when available", "Usar ChatGPT cuando esté disponible"), isOn: model.intelligenceBinding(\.chatGPTEnabled))
                modelPicker(provider: "chatgpt", title: model.t("Model for planning", "Modelo para planificar"), binding: model.intelligenceBinding(\.chatGPTModel))
                modelPicker(provider: "chatgpt", title: model.t("Fast model", "Modelo rápido"), binding: model.intelligenceBinding(\.chatGPTFastModel))
            }
            Section(model.t("OpenAI API key (metered)", "Clave de API de OpenAI (de pago)")) {
                Toggle(model.t("Use an API key", "Usar una clave de API"), isOn: model.intelligenceBinding(\.openAIKeyEnabled))
                SecureField(model.t("sk-… (stored in the Keychain)", "sk-… (se guarda en el llavero)"), text: $apiKey).onSubmit { model.setOpenAIKey(apiKey); apiKey = "" }
                HStack {
                    Button(model.t("Save key", "Guardar clave")) { model.setOpenAIKey(apiKey); apiKey = "" }.disabled(apiKey.isEmpty)
                    Button(model.t("Remove key", "Quitar clave")) { model.setOpenAIKey("") }
                    Button(model.t("Refresh models", "Actualizar modelos")) { Task { await model.refreshModels("openai") } }
                }
                modelPicker(provider: "openai", title: model.t("Model", "Modelo"), binding: model.intelligenceBinding(\.openAIModel))
                Toggle(model.t("Allow falling back to a paid provider when the free ones fail", "Permitir recurrir a un proveedor de pago si fallan los gratuitos"), isOn: model.intelligenceBinding(\.allowPaidFallback))
            }
            Section(model.t("Local or compatible server (Ollama, LM Studio…)", "Servidor local o compatible (Ollama, LM Studio…)")) {
                HStack {
                    Button(model.discoveringLocalServers ? model.t("Looking…", "Buscando…") : model.t("Detect local servers", "Detectar servidores locales")) {
                        Task { await model.discoverLocalServers(announce: true) }
                    }
                    .disabled(model.discoveringLocalServers)
                    if model.localServers != nil {
                        Text(model.localServersSummary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(model.t("Friday looks for Ollama and LM Studio on this Mac at launch and sets them up when no local model is configured yet; a server you configured yourself is never changed.",
                             "Friday busca Ollama y LM Studio en este Mac al arrancar y los configura cuando aún no hay un modelo local; un servidor que hayas configurado tú nunca se cambia."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(model.t("Use a compatible server", "Usar un servidor compatible"), isOn: model.intelligenceBinding(\.compatibleEnabled))
                TextField(model.t("Endpoint", "Dirección"), text: model.intelligenceBinding(\.compatibleEndpoint))
                HStack {
                    TextField(model.t("Model name", "Nombre del modelo"), text: model.intelligenceBinding(\.compatibleModel))
                    Button(model.t("List models", "Listar modelos")) { Task { await model.refreshModels("compatible") } }
                }
                modelPicker(provider: "compatible", title: model.t("Detected models", "Modelos detectados"), binding: Binding(get: { model.intelligence.compatibleModel.isEmpty ? nil : model.intelligence.compatibleModel }, set: { value in model.updateIntelligence { s in s.compatibleModel = value ?? "" } }))
                SecureField(model.t("API key (optional)", "Clave de API (opcional)"), text: $compatibleKey).onSubmit { model.setCompatibleKey(compatibleKey); compatibleKey = "" }
                Toggle(model.t("Server supports function calling", "El servidor admite llamadas a funciones"), isOn: model.intelligenceBinding(\.compatibleSupportsTools))
            }
            Section(model.t("Apple on-device model", "Modelo de Apple en el dispositivo")) {
                Toggle(model.t("Use Apple's on-device model as the free offline fallback", "Usar el modelo de Apple en el dispositivo como respaldo gratuito sin conexión"), isOn: model.intelligenceBinding(\.appleOnDeviceEnabled))
                if let status = model.providers.first(where: { $0.id == "apple" }) { Text(status.detail.resolved(model.language)).font(.caption).foregroundStyle(.secondary) }
            }
            Section(model.t("Routing", "Enrutado")) {
                Toggle(model.t("Fast path for obvious commands (no model call)", "Vía rápida para comandos obvios (sin modelo)"), isOn: model.intelligenceBinding(\.fastPathEnabled))
                Toggle(model.t("Laya intent routing through the sidecar", "Enrutado de intención con Laya en el proceso auxiliar"), isOn: model.intelligenceBinding(\.layaRoutingEnabled))
                Toggle(model.t("Share screen context (frontmost app, selection) with the model when relevant", "Compartir el contexto de pantalla (app activa, selección) con el modelo cuando sea relevante"), isOn: model.intelligenceBinding(\.shareScreenContext))
                Stepper(model.t("Max tool rounds per request: \(model.intelligence.maxToolRounds)", "Máx. de rondas de herramientas por petición: \(model.intelligence.maxToolRounds)"), value: model.intelligenceBinding(\.maxToolRounds), in: 1...24)
            }
            Section(model.t("Provider status", "Estado de proveedores")) {
                ForEach(model.providers) { status in
                    HStack {
                        Image(systemName: status.enabled && status.configured ? "checkmark.circle.fill" : "circle").foregroundStyle(status.enabled && status.configured ? .green : .secondary)
                        VStack(alignment: .leading) {
                            Text(status.displayName)
                            Text(status.detail.resolved(model.language)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let selected = status.selectedModel { Text(selected).font(.caption).monospaced() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshProviders() }
    }

    @ViewBuilder
    func modelPicker(provider: String, title: String, binding: Binding<String?>) -> some View {
        let models = model.providers.first(where: { $0.id == provider })?.models ?? []
        Picker(title, selection: Binding(get: { binding.wrappedValue ?? "" }, set: { binding.wrappedValue = $0.isEmpty ? nil : $0 })) {
            Text(model.t("Automatic", "Automático")).tag("")
            ForEach(models) { Text($0.displayName).tag($0.id) }
        }
    }
}

struct BrowserSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showChrome = false

    var body: some View {
        Form {
            Section(model.t("Browser agent", "Agente de navegación")) {
                LabeledContent(model.t("Sidecar", "Proceso auxiliar"), value: sidecarText)
                HStack {
                    Button(model.t("Start", "Iniciar")) { model.startSidecar() }
                    Button(model.t("Stop", "Detener")) { model.stopSidecar() }
                    Button(model.t("Refresh", "Actualizar")) { Task { await model.refreshWebStatus() } }
                }
                if let status = model.webStatus {
                    LabeledContent("Laya", value: status.layaState)
                    LabeledContent(model.t("Planning model", "Modelo de planificación"), value: status.llmModel.isEmpty ? "—" : status.llmModel + (status.llmReachable ? "" : " (unreachable)"))
                    if let error = status.error { Text(error).foregroundStyle(.red).font(.caption) }
                }
            }
            Section(model.t("Browser", "Navegador")) {
                if let status = model.webStatus {
                    LabeledContent(model.t("Engine", "Motor"), value: engineText(status))
                    LabeledContent(model.t("State", "Estado"), value: stateText(status))
                    if status.usesFridaysBrowser {
                        if let verified = status.engineVerified {
                            LabeledContent(model.t("Integrity", "Integridad"), value: verified
                                ? model.t("Matches the pinned build", "Coincide con la versión fijada")
                                : model.t("Not verified — it will not run", "Sin verificar — no se ejecutará"))
                        }
                        if let memory = status.engineMemoryMB {
                            LabeledContent(model.t("Memory", "Memoria"), value: "\(memory) MB" + (status.engineStartupMs.map { model.t(" · started in \($0) ms", " · arrancó en \($0) ms") } ?? ""))
                        }
                        Toggle(model.t("Keep cookies and sign-ins between tasks", "Conservar cookies y sesiones entre tareas"), isOn: Binding(
                            get: { status.keepsBrowsingData ?? true }, set: { model.setKeepsBrowsingData($0) }))
                    }
                    if status.chromeState != "connected", let problem = status.chromeError {
                        Text(WebAgentTexts.chromeError(code: status.chromeErrorCode, fallback: problem, language: model.language)).foregroundStyle(.red).font(.caption)
                    }
                }
                HStack {
                    Button(model.t("Test the browser", "Probar el navegador")) { model.connectChrome(mode: model.webStatus?.chromeMode ?? "obscura") }
                    Button(model.t("Clear browsing data…", "Borrar datos de navegación…")) { model.clearBrowsingData() }
                }
                .disabled(model.composition.sidecar == nil)
                Text(model.t("Friday browses with its own headless browser (Obscura), in the background and without windows. It needs no Google Chrome. It only listens on this Mac, behind a per-launch key, and stops with Friday. Purchases, sends and deletions wait for your approval; when a site asks for a CAPTCHA or a sign-in, Friday stops and can open the page in your own browser.",
                             "Friday navega con su propio navegador sin interfaz (Obscura), en segundo plano y sin ventanas. No necesita Google Chrome. Solo escucha en este Mac, protegido con una clave por arranque, y se detiene con Friday. Compras, envíos y borrados esperan tu aprobación; si un sitio pide un CAPTCHA o iniciar sesión, Friday se detiene y puede abrir la página en tu navegador."))
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup(model.t("Use Google Chrome instead", "Usar Google Chrome en su lugar"), isExpanded: $showChrome) {
                    HStack {
                        Button(model.t("Friday's browser", "Navegador de Friday")) { model.connectChrome(mode: "obscura") }
                        Button(model.t("Chrome (Friday profile)", "Chrome (perfil de Friday)")) { model.connectChrome(mode: "managed") }
                        Button(model.t("My open Chrome", "Mi Chrome abierto")) { model.connectChrome(mode: "existing") }
                    }
                    .disabled(model.composition.sidecar == nil)
                    Text(model.t("Only if a site needs a real Chrome: Friday then drives Chrome through the DevTools Protocol, in its own profile or in your open Chrome (you allow remote debugging). Friday never switches to Chrome on its own.",
                                 "Solo si un sitio necesita un Chrome real: Friday maneja entonces Chrome mediante DevTools, con su propio perfil o con tu Chrome abierto (tú permites la depuración remota). Friday nunca cambia a Chrome por su cuenta."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !model.recentWebTasks.isEmpty {
                Section(model.t("Recent web tasks", "Tareas web recientes")) {
                    ForEach(model.recentWebTasks) { task in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.goal).lineLimit(2)
                            Text([taskStatusText(task.status), task.elapsedMs.map { String(format: "%.1f s", Double($0) / 1000) }, task.url.flatMap { URL(string: $0)?.host }]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshWebStatus() }
    }

    func engineText(_ status: WebAgentStatus) -> String {
        switch status.chromeMode {
        case "obscura": return "Obscura " + (status.engineVersion ?? "") + model.t(" (Friday's own, headless)", " (propio de Friday, sin interfaz)")
        case "managed": return model.t("Google Chrome, Friday profile", "Google Chrome, perfil de Friday") + (status.chromeInstalled ? "" : model.t(" — not installed", " — no instalado"))
        case "existing": return model.t("Your open Google Chrome", "Tu Google Chrome abierto")
        default: return status.chromeMode
        }
    }

    func stateText(_ status: WebAgentStatus) -> String {
        switch status.chromeState {
        case "connected": return model.t("Running", "En marcha")
        case "disconnected": return status.usesFridaysBrowser ? model.t("Idle — starts with the next web task", "En reposo — arranca con la siguiente tarea web") : model.t("Not connected", "No conectado")
        case "connecting": return model.t("Starting…", "Arrancando…")
        default: return status.chromeState
        }
    }

    func taskStatusText(_ status: String) -> String {
        switch status {
        case "done": return model.t("Done", "Hecho")
        case "partial": return model.t("Partial", "Parcial")
        case "failed": return model.t("Failed", "Falló")
        case "cancelled": return model.t("Cancelled", "Cancelada")
        case "running", "queued": return model.t("Running", "En curso")
        case "waiting_user": return model.t("Waiting for you", "Esperándote")
        default: return status
        }
    }

    var sidecarText: String {
        switch model.sidecarState {
        case .stopped: return model.t("Stopped", "Detenido")
        case .starting: return model.t("Starting…", "Iniciando…")
        case .running(let endpoint): return model.t("Running (port \(endpoint.baseURL.port ?? 0), v\(endpoint.version))", "En marcha (puerto \(endpoint.baseURL.port ?? 0), v\(endpoint.version))")
        case .failed(let reason): return model.t("Failed: \(reason)", "Falló: \(reason)")
        }
    }
}

struct IntegrationsSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Form {
            Section {
                ForEach(model.composition.integrations, id: \.id) { integration in
                    let status = model.integrationStatuses[integration.id]
                    HStack {
                        Image(systemName: integration.symbolName).frame(width: 22)
                        VStack(alignment: .leading) {
                            Text(integration.displayName.resolved(model.language))
                            Text(status.map { stateText($0) } ?? "…").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(integration.tools.count) " + model.t("tools", "herramientas")).font(.caption).foregroundStyle(.tertiary)
                        if let status, status.state == .needsPermission || status.state == .denied {
                            Button(model.t("Allow…", "Permitir…")) { model.requestPermission(for: integration) }
                        }
                    }
                }
                Button(model.t("Check again", "Comprobar de nuevo")) { model.refreshIntegrationStatuses() }
            } header: {
                Label(model.t("Integrations and their status", "Integraciones y su estado"), systemImage: "square.grid.2x2")
            } footer: {
                Text(model.t("The sections below set up the tools that need it: allowed folders, approved Shortcuts, web search, the default weather location, the Clock shortcuts and the background rain-check agent.", "Las secciones de abajo configuran las herramientas que lo necesitan: carpetas permitidas, Atajos aprobados, búsqueda web, la ubicación predeterminada del tiempo, los atajos del Reloj y el agente de lluvia en segundo plano."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            IntegrationCapabilitySections()
        }
        .formStyle(.grouped)
        .task { model.refreshIntegrationStatuses() }
    }

    func stateText(_ status: IntegrationStatus) -> String {
        let detail = status.detail?.resolved(model.language)
        switch status.state {
        case .ready: return model.t("Ready", "Listo")
        case .needsPermission: return model.t("Needs permission", "Necesita permiso")
        case .denied: return model.t("Permission denied", "Permiso denegado")
        case .restricted: return model.t("Restricted", "Restringido")
        case .needsSetup: return detail ?? model.t("Needs setup", "Necesita configuración")
        case .unavailable: return detail ?? model.t("Unavailable", "No disponible")
        }
    }
}

struct PermissionsSettings: View {
    @Environment(AppModel.self) private var model
    // Accessibility and Screen Recording are granted in System Settings, outside the app: the values are re-read when
    // the view appears, after a request and whenever Friday becomes active again (the user comes back from there).
    @State private var accessibilityGranted = false
    @State private var screenRecordingGranted = false
    var body: some View {
        Form {
            Section(model.t("macOS permissions", "Permisos de macOS")) {
                permissionRow(model.t("Microphone", "Micrófono"), granted: model.microphoneAuthorized, why: model.t("Wake word and voice commands.", "Palabra de activación y comandos de voz."), url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                permissionRow(model.t("Speech recognition", "Reconocimiento de voz"), granted: nil, why: model.t("On-device transcription of what you say.", "Transcripción en el dispositivo de lo que dices."), url: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
                permissionRow(model.t("Accessibility", "Accesibilidad"), granted: accessibilityGranted, why: model.t("Reading on-screen elements, clicking, typing and arranging windows on request.", "Leer elementos en pantalla, pulsar, escribir y organizar ventanas cuando lo pidas."), url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility", request: { _ = ComputerPermissions.requestAccessibility(); refreshPermissions() })
                permissionRow(model.t("Screen Recording", "Grabación de pantalla"), granted: screenRecordingGranted, why: model.t("Screenshots only when you ask about your screen.", "Capturas solo cuando preguntas por tu pantalla."), url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture", request: { _ = ComputerPermissions.requestScreenRecording(); refreshPermissions() })
                permissionRow(model.t("Automation (Apple Events)", "Automatización (Apple Events)"), granted: nil, why: model.t("Music, Notes, Mail, Messages, browsers, System Events. Each app is asked once.", "Música, Notas, Mail, Mensajes, navegadores, System Events. Cada app se pide una vez."), url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
                permissionRow(model.t("Reminders, Calendar, Contacts", "Recordatorios, Calendario, Contactos"), granted: nil, why: model.t("Asked the first time a request needs them (see Integrations).", "Se piden la primera vez que una petición los necesita (ver Integraciones)."), url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")
                permissionRow(model.t("Notifications (Friday Condition Agent)", "Notificaciones (Friday Condition Agent)"), granted: ConditionService.lastAgentStatus().map(\.notificationsAuthorized), why: model.t("Rain-check conditions delivered while Friday is closed. Requested from Settings ▸ Integrations ▸ Future conditions.", "Avisos de lluvia entregados con Friday cerrado. Se solicitan desde Ajustes ▸ Integraciones ▸ Condiciones futuras."), url: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
                Button(model.t("Check again", "Comprobar de nuevo")) { refreshPermissions() }
            }
            Section {
                Text(model.t("Friday asks for each permission only when a request needs it and explains why first. You can revoke any of them in System Settings; Friday keeps working with whatever you allow.", "Friday pide cada permiso solo cuando una petición lo necesita y explica antes por qué. Puedes revocarlos en Ajustes del Sistema; Friday sigue funcionando con lo que permitas.")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshPermissions() }
    }

    private func refreshPermissions() {
        accessibilityGranted = ComputerPermissions.accessibilityStatus() == .granted
        screenRecordingGranted = ComputerPermissions.screenRecordingStatus() == .granted
        model.refreshIntegrationStatuses()
    }

    @ViewBuilder
    func permissionRow(_ title: String, granted: Bool?, why: String, url: String, request: (() -> Void)? = nil) -> some View {
        HStack {
            Image(systemName: granted == true ? "checkmark.circle.fill" : (granted == false ? "xmark.circle" : "questionmark.circle")).foregroundStyle(granted == true ? .green : .secondary)
            VStack(alignment: .leading) { Text(title); Text(why).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            if let request, granted != true { Button(model.t("Request", "Solicitar")) { request() } }
            Button(model.t("Open Settings", "Abrir Ajustes")) { model.openSystemSettings(url) }
        }
    }
}

struct PrivacySettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var memoryEnabled = true
    @State private var memoryCounts: [String: Int] = [:]
    var body: some View {
        Form {
            Section(model.t("Memory", "Memoria")) {
                Toggle(model.t("Remember preferences, entities and knowledge I tell Friday", "Recordar preferencias, entidades y datos que le cuente a Friday"), isOn: $memoryEnabled)
                    .onChange(of: memoryEnabled) { _, value in Task { try? await model.composition.memoryStore?.setEnabled(value); await refresh() } }
                ForEach(memoryCounts.sorted(by: { $0.key < $1.key }), id: \.key) { kind, count in LabeledContent(kind, value: "\(count)") }
                HStack {
                    // The list is a tool run directly (no model); it shows in the chat window.
                    Button(model.t("Show memory…", "Ver memoria…")) { model.showMemory(); openWindow(id: ChatWindow.id); NSApp.activate(ignoringOtherApps: true) }
                    Button(model.t("Export…", "Exportar…")) { exportMemory() }
                    Button(model.t("Forget everything", "Olvidar todo")) { Task { if await model.forgetAllMemory() { await refresh() } } }
                }
                .disabled(model.composition.memoryStore == nil)
            }
            Section(model.t("Conversation", "Conversación")) {
                Toggle(model.t("Keep context between requests", "Mantener el contexto entre peticiones"), isOn: model.engineBinding(\.rememberSession))
                Toggle(model.t("Save command history", "Guardar el historial de comandos"), isOn: model.engineBinding(\.saveHistory))
                Toggle(model.t("Save full conversations in history", "Guardar conversaciones completas"), isOn: model.engineBinding(\.saveConversations))
                Button(model.t("Clear conversation history", "Borrar el historial de conversaciones")) { Task { _ = try? await model.composition.memoryStore?.clearAllConversations(); await model.composition.history.clear() } }
            }
            Section(model.t("Microphone and recordings", "Micrófono y grabaciones")) {
                LabeledContent(model.t("Microphone", "Micrófono"), value: microphoneLine)
                Text(model.t("While Friday waits for “Jarvis”, the last 30 seconds of sound live only in memory and are overwritten continuously; nothing is transcribed or saved until the wake word is heard.",
                             "Mientras Friday espera «Jarvis», los últimos 30 segundos de sonido solo están en memoria y se sobrescriben sin parar; nada se transcribe ni se guarda hasta oír la palabra."))
                    .font(.caption).foregroundStyle(.secondary)
                let counts = model.activationSampleCounts
                let kept = counts.confirmed + counts.falseActivations + counts.missed + counts.other
                LabeledContent(model.t("Kept activations (≈2 s each)", "Activaciones guardadas (≈2 s cada una)"),
                               value: model.voice.keepActivationSamples ? "\(kept)" : model.t("off · \(kept)", "desactivado · \(kept)"))
                LabeledContent(model.t("Voice profile", "Perfil de voz"),
                               value: model.voiceProfile == nil ? model.t("none", "ninguno") : model.t("numbers learned from your recordings (no audio)", "números aprendidos de tus grabaciones (sin audio)"))
                HStack {
                    Button(model.t("Delete kept activations", "Borrar activaciones guardadas"), role: .destructive) { model.deleteActivationSamples() }
                        .disabled(kept == 0)
                    Button(model.t("Remove voice profile", "Quitar perfil de voz")) { model.removeVoiceProfile() }
                        .disabled(model.voiceProfile == nil)
                    Button(model.t("Delete all training data…", "Borrar todos los datos de entrenamiento…"), role: .destructive) { model.deleteVoiceTrainingData() }
                }
                Text(model.t("Calibration recordings are analysed in memory and discarded; only the profile's numbers are kept. A removed profile is set aside in Application Support/Friday, not sent anywhere.",
                             "Las grabaciones de la calibración se analizan en memoria y se descartan; solo se guardan los números del perfil. Un perfil quitado se aparta en Application Support/Friday, no se envía a ningún sitio."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .onAppear { model.refreshActivationSamples(); model.refreshVoiceProfile() }
            Section(model.t("What leaves this Mac", "Qué sale de este Mac")) {
                Text(model.t("Wake-word detection, speech recognition (Apple), voice synthesis (Kokoro/Apple), intent routing (Laya) and all Apple-app actions run locally. Only the text of your requests, relevant tool results and page text the browser agent reads go to the language model you connected (ChatGPT, OpenAI, or none when you use a local model).", "La detección de la palabra, el reconocimiento de voz (Apple), la síntesis (Kokoro/Apple), el enrutado (Laya) y todas las acciones en apps de Apple se ejecutan en local. Solo el texto de tus peticiones, los resultados relevantes de herramientas y el texto de páginas que lee el agente de navegación van al modelo que conectes (ChatGPT, OpenAI, o ninguno con un modelo local)."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
    }

    func refresh() async {
        guard let store = model.composition.memoryStore else { return }
        memoryEnabled = await store.isEnabled
        var counts: [String: Int] = [:]
        for kind in ["preference", "entity", "knowledge", "workflow"] { counts[kind] = (try? await store.count(kind: .init(rawValue: kind)!)) ?? 0 }
        memoryCounts = counts
    }

    private var microphoneLine: String {
        let access: String
        switch model.wake.microphone {
        case .authorized: access = model.t("allowed", "permitido")
        case .denied: access = model.t("denied in System Settings", "denegado en Ajustes del Sistema")
        case .notDetermined: access = model.t("not asked yet", "aún no solicitado")
        default: access = model.t("restricted", "restringido")
        }
        let device = model.wake.capture?.deviceName
        let listening = model.voice.wakeWordEnabled ? model.t("listening for “Jarvis”", "esperando «Jarvis»") : model.t("wake word off", "palabra desactivada")
        return [access, device, listening].compactMap { $0 }.joined(separator: " · ")
    }

    func exportMemory() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "friday-memory.json"
        guard panel.runModal() == .OK, let url = panel.url, let store = model.composition.memoryStore else { return }
        Task { if let data = try? await store.export() { try? data.write(to: url) } }
    }
}
