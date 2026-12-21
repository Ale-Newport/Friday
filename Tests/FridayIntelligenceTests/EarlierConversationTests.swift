import Foundation
import Testing
import FridayCore
@testable import FridayIntelligence

@Suite struct EarlierConversationTests {
    func request(turns: Int, digest: [String] = []) -> InterpretationRequest {
        var request = InterpretationRequest(text: "¿y el día siguiente?", language: .es, now: Date(), calendar: .current, settings: JarvisSettings())
        request.conversation = (1...turns).map { ConversationTurn(text: "pregunta \($0)", results: [], summary: "respuesta \($0)") }
        request.earlierConversation = digest
        return request
    }

    /// A small model takes 3 turns in full; the older ones reach it as one summary line each, oldest dropped first.
    @Test func turnsBeyondTheModelWindowBecomeSummaryLines() {
        let lines = FridayPlanner.earlierConversation(request(turns: 8, digest: ["asked: hola → answered: hola"]), keepingLast: 3, budget: 2_400)
        #expect(lines.count == 6)
        #expect(lines.first == "asked: hola → answered: hola")
        #expect(lines.last?.contains("pregunta 5") == true)
        let tight = FridayPlanner.earlierConversation(request(turns: 8), keepingLast: 3, budget: 120)
        #expect(tight.joined(separator: "\n").count <= 120)
        #expect(tight.last?.contains("pregunta 5") == true, "the newest are kept")
    }

    @Test func nothingEarlierMeansNoSummary() {
        #expect(FridayPlanner.earlierConversation(request(turns: 2), keepingLast: 3, budget: 700).isEmpty)
    }
}
