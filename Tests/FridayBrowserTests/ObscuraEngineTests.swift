import Foundation
import Testing
import FridayCore
import FridaySidecar
@testable import FridayBrowser

/// With Friday's own windowless browser (Obscura): a CAPTCHA is never waited on in an invisible window, the result
/// says why the task stopped, and "show me the page" opens it in the user's own browser.
@Suite(.serialized) struct ObscuraEngineTests {
    @Test func aChallengeIsReportedNotWaitedOn() async throws {
        let sidecar = FakeSidecar()
        let interaction = RecordingInteraction()
        let integration = TestSupport.integration(sidecar, interaction: interaction)
        let call = try TestSupport.webTask(integration)
        async let outcome = integration.execute(call, context: TestSupport.context(.es))
        #expect(await sidecar.waitForSubscribers(1))
        await sidecar.emit("needs_user", ["kind": "captcha", "message": "Bot check", "url": "https://x.es/check", "host": "x.es",
                                          "wait_id": "w1", "handoff": "open_in_browser"])
        let error = "x.es asks for a person (captcha); Friday does not get past that. Open the page in your browser to continue: https://x.es/check"
        await sidecar.setTask(["status": "partial", "steps": [], "error_code": "needs_user_browser", "current": ["url": "https://x.es/check"]])
        await sidecar.emit("task.status", ["status": "partial", "error": .string(error), "error_code": "needs_user_browser"])
        guard case .done(let output) = try await outcome else { Issue.record("expected a partial result"); return }
        #expect(interaction.waits.isEmpty, "nothing to wait for: there is no window to solve it in")
        #expect(interaction.progress.contains { $0.title.hasPrefix("x.es pide una comprobación humana. Friday no se las salta") })
        #expect(output.data?["error_code"]?.stringValue == "needs_user_browser")
        #expect(output.message.contains("https://x.es/check"))
        #expect(await sidecar.posts.filter { $0.path.hasSuffix("/resume") }.isEmpty)
    }

    @Test func showingThePageOpensItInTheUsersBrowser() async throws {
        let sidecar = FakeSidecar()
        await sidecar.setFocusResponse(["engine": "obscura", "tabs": [["id": "t1", "url": "https://example.com/a", "active": true]]])
        let integration = TestSupport.integration(sidecar, interaction: RecordingInteraction())
        let opened = OpenedURLs()
        integration.setPageOpener { url in opened.append(url); return true }
        let call = try ToolRegistry(integrations: [integration]).validate(ToolCall(tool: "web.focus", arguments: [:]))
        guard case .done(let output) = try await integration.execute(call, context: TestSupport.context()) else { Issue.record("expected done"); return }
        #expect(opened.urls == [URL(string: "https://example.com/a")!])
        #expect(output.message == "Opened the page in your browser.")
    }

    @Test func obscuraErrorsAreExplainedFromTheirCodes() {
        #expect(WebAgentTexts.chromeError(code: "obscura_integrity", fallback: "x", language: .en).contains("integrity check"))
        #expect(WebAgentTexts.chromeError(code: "obscura_exited", fallback: "x", language: .es).hasPrefix("El motor de navegación de Friday se detuvo"))
        #expect(WebAgentTexts.engineName(mode: "obscura", language: .es) == "El navegador de Friday")
        #expect(WebAgentTexts.engineName(mode: "managed", language: .en) == "Chrome")
    }

    @Test func connectDefaultsToFridaysOwnBrowser() throws {
        let integration = WebAgentIntegration()
        let connect = try #require(integration.tools.first { $0.name == "web.connect" })
        #expect(connect.summary.contains("'obscura' (default)"))
        let task = try #require(integration.tools.first { $0.name == "web.task" })
        #expect(!task.summary.contains("Google Chrome"))
    }
}

final class OpenedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URL] = []
    var urls: [URL] { lock.withLock { stored } }
    func append(_ url: URL) { lock.withLock { stored.append(url) } }
}
