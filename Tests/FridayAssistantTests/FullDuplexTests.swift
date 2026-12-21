import Foundation
import Testing
@testable import FridayAssistant

/// What words said over Friday's reply mean (full duplex): the mission's conversation — "busca vuelos de Londres a
/// Barcelona" … "espera, mejor desde Heathrow" … "y que sean directos" — must reach the planner as turns, while "sí",
/// "vale", a cough or Friday's own voice must not stop it.
@Suite struct FullDuplexTests {
    let spoken = "Estoy comparando los vuelos disponibles de Londres a Barcelona para el viernes."

    func intent(_ text: String) -> Assistant.OverlapIntent {
        Assistant.overlapIntent(text, spoken: spoken, wakeWord: "Jarvis", variants: [])
    }

    @Test(arguments: ["Sí", "vale", "ajá", "mhm", "claro", "Yeah", "right", "ya veo", "de acuerdo"])
    func backchannelsLetFridayGoOn(_ text: String) {
        #expect(intent(text) == .backchannel, "\(text)")
    }

    @Test(arguments: ["sigue", "continúa", "go on", "vale, sigue", "continue"])
    func resumeWordsResume(_ text: String) {
        #expect(intent(text) == .resume, "\(text)")
    }

    @Test func holdAndStopKeepTheirMeaning() {
        #expect(intent("espera") == .hold)
        #expect(intent("un momento") == .hold)
        #expect(intent("para") == .stop)
        #expect(intent("cállate") == .stop)
        #expect(intent("stop talking") == .stop)
    }

    @Test(arguments: [
        "No, mejor desde Heathrow", "Y que sean directos", "mejor el sábado", "pero más barato", "no, me refería a mañana",
        "Sí, eso, pero más barato", "Actually make it Madrid", "solo vuelos directos", "desde Heathrow", "¿Y el día siguiente?",
        "Jarvis, abre Spotify",
    ])
    func correctionsAndQuestionsAreTurns(_ text: String) {
        #expect(intent(text) == .turn, "\(text)")
    }

    @Test func fridaysOwnVoiceIsAnEcho() {
        #expect(intent("comparando los vuelos disponibles de Londres") == .echo)
        #expect(intent("") == .echo)
    }

    @Test func talkNotMeantForFridayLetsItGoOn() {
        #expect(intent("cariño la cena está lista") == .notForFriday)
    }
}
