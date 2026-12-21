import Foundation
import FridayCore
import Testing

@testable import FridayMemory

@Suite struct ConversationContextTests {
    /// After a restart the voice session starts from the stored exchanges of the last hour, paired user → reply.
    @Test func recentExchangesComeBackAsEngineContext() async throws {
        let store = try MemoryStore.inMemory()
        let old = fixedNow.addingTimeInterval(-7_200)
        try await store.appendTurn(session: "friday", role: "user", text: "old question", now: old)
        try await store.appendTurn(session: "friday", role: "assistant", text: "old answer", now: old)
        try await store.appendTurn(session: "friday", role: "user", text: "¿Qué tengo mañana?", now: fixedNow.addingTimeInterval(-600))
        try await store.appendTurn(session: "friday", role: "assistant", text: "Dentista a las 10.", now: fixedNow.addingTimeInterval(-598))
        try await store.appendTurn(session: "friday", role: "user", text: "unanswered", now: fixedNow.addingTimeInterval(-10))
        let turns = try await store.contextTurns(session: "friday", maxAge: 3_600, now: fixedNow)
        #expect(turns.map(\.text) == ["¿Qué tengo mañana?"])
        #expect(turns.map(\.summary) == ["Dentista a las 10."])
    }
}
