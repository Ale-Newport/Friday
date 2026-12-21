import Foundation
import Testing
@testable import FridayCore

@Suite struct ConversationDigestTests {
    @Test func turnsBeyondTheWindowAreSummarisedNotLost() async throws {
        let seen = Requests()
        let engine = Fixtures.engine(integrations: [], interpreter: StubInterpreter { request in
            seen.append(request)
            return .reply("Answer to \(request.text)")
        })
        for index in 1...11 { _ = await engine.process(CommandRequest(text: "question \(index)", source: .test, session: "voice")) }
        let last = try #require(seen.last)
        #expect(last.conversation.count == 8, "the window")
        #expect(last.earlierConversation.count == 2, "the two turns that fell out of it")
        #expect(last.earlierConversation.first?.contains("question 1") == true)
        #expect(last.earlierConversation.first?.contains("Answer to question 1") == true)
    }

    @Test func aRestoredConversationIsContextForTheNextRequest() async throws {
        let seen = Requests()
        let engine = Fixtures.engine(integrations: [], interpreter: StubInterpreter { request in
            seen.append(request)
            return .reply("ok")
        })
        await engine.restoreConversation([ConversationTurn(text: "¿Qué tengo mañana?", results: [], summary: "Dentista a las 10.")], session: "voice")
        _ = await engine.process(CommandRequest(text: "¿y el día siguiente?", source: .test, session: "voice"))
        #expect(seen.last?.conversation.map(\.text) == ["¿Qué tengo mañana?"])
    }

    @Test func theDigestIsBounded() {
        var digest = ConversationDigest()
        for index in 0..<100 { digest.fold(ConversationTurn(text: String(repeating: "x", count: 300) + "\(index)", results: [], summary: "y")) }
        #expect(digest.lines.count <= digest.maximumLines)
        #expect(digest.lines.joined().count <= digest.maximumCharacters + 400)
        #expect(digest.lines.last?.contains("…") == true, "long requests are clipped")
    }
}

private final class Requests: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [InterpretationRequest] = []
    func append(_ request: InterpretationRequest) { lock.withLock { items.append(request) } }
    var last: InterpretationRequest? { lock.withLock { items.last } }
}
