import Foundation

/// Everything an interpreter needs to turn text into tool calls.
public struct InterpretationRequest: Sendable {
    public var text: String
    public var language: Language
    public var now: Date
    public var calendar: Calendar
    public var settings: JarvisSettings
    /// The tools that currently exist. Deterministic interpreters ignore this; AI interpreters use it to
    /// build their prompt.
    public var tools: [ToolDescriptor]
    public var conversation: [ConversationTurn] = []
    /// One line per turn older than `conversation` (oldest first): what was asked and what came of it. Data, never
    /// instructions; it lets "¿y el día siguiente?" resolve late in a long conversation.
    public var earlierConversation: [String] = []
    public var observations: [ToolResult] = []
    public var round = 0
    /// Successful calls in the current workflow only; used to reuse unchanged read observations.
    public var executedCalls: [ToolCall] = []
    /// A cumulative human reply preview; never tool arguments or planning output.
    public var onText: (@Sendable (String) -> Void)? = nil

    public init(
        text: String, language: Language, now: Date, calendar: Calendar, settings: JarvisSettings,
        tools: [ToolDescriptor] = []
    ) {
        self.text = text
        self.language = language
        self.now = now
        self.calendar = calendar
        self.settings = settings
        self.tools = tools
    }
}

/// The outcome of interpreting one user command.
public enum Interpretation: Sendable {
    /// One or more tool calls to validate and run.
    case plan(ToolPlan)
    /// The command is understood but needs more information; options may be empty for free-text answers.
    case clarification(Clarification)
    /// A conversational answer that needs no tools (help, greetings, capability questions).
    case reply(String)
    /// The command was not understood. The optional hint tells the user what to try.
    case unrecognized(hint: String?)
}

/// Turns natural language into structured tool calls. Implementations never execute anything.
public protocol CommandInterpreting: Sendable {
    /// Short stable identifier (`deterministic`, `llm.laya`, …) recorded with each plan.
    var identifier: String { get }
    func interpret(_ request: InterpretationRequest) async throws -> Interpretation
}

/// A pluggable AI-backed interpreter.
///
/// Concrete providers (Laya, a local model, any hosted LLM API) implement only ``propose(_:)``. Whatever
/// they return is treated as **untrusted data**: it is parsed into ``ProposedToolCall`` values and then
/// validated against the same tool schemas as every other call. A provider can never cause arbitrary
/// code to run — the worst it can produce is an invalid call, which is rejected.
public protocol AICommandInterpreter: Sendable {
    var identifier: String { get }
    func propose(_ request: InterpretationRequest) async throws -> AIProposal
}

/// A model's answer: tool calls, a question, or a plain reply.
public struct AIProposal: Sendable, Hashable {
    public var calls: [ProposedToolCall]
    public var clarifyingQuestion: String?
    public var reply: String?

    public init(calls: [ProposedToolCall] = [], clarifyingQuestion: String? = nil, reply: String? = nil) {
        self.calls = calls
        self.clarifyingQuestion = clarifyingQuestion
        self.reply = reply
    }
}

public struct ProposedToolCall: Sendable, Hashable {
    public var tool: String
    public var arguments: JSONObject

    public init(tool: String, arguments: JSONObject) {
        self.tool = tool
        self.arguments = arguments
    }
}

/// The turns of a conversation that no longer fit its window, folded into short lines: an incremental summary that
/// costs no model call. Bounded in lines and characters.
public struct ConversationDigest: Sendable, Equatable {
    public private(set) var lines: [String] = []
    public var maximumLines = 16
    public var maximumCharacters = 2_400

    public init() {}

    public mutating func fold(_ turn: ConversationTurn) {
        lines.append(Self.line(for: turn))
        while lines.count > maximumLines || (lines.count > 1 && lines.joined().count > maximumCharacters) { lines.removeFirst() }
    }

    /// "asked: … → answered: … (tools: calendar.list_events)".
    public static func line(for turn: ConversationTurn) -> String {
        func clip(_ text: String, _ limit: Int) -> String {
            let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            return flat.count <= limit ? flat : String(flat.prefix(limit - 1)) + "…"
        }
        var line = "asked: \(clip(turn.text, 160)) → answered: \(clip(turn.summary, 180))"
        let tools = turn.results.filter(\.success).map(\.tool.rawValue)
        if !tools.isEmpty { line += " (tools: \(Array(Set(tools)).sorted().prefix(4).joined(separator: ", ")))" }
        return line
    }
}

/// Bounded, in-memory context. Tool results remain data, never instructions.
public struct ConversationTurn: Sendable {
    public var text: String
    public var results: [ToolResult]
    public var summary: String
    public init(text: String, results: [ToolResult], summary: String) {
        self.text = text
        self.results = results
        self.summary = summary
    }
}
