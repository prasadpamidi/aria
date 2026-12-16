import Foundation

// MARK: - ToolCallRecord

/// One tool call as the ledger knows it: written before the call runs,
/// updated as it starts and finishes, and closed once the call and its
/// result are part of the conversation (G2).
public struct ToolCallRecord: Sendable, Equatable, Codable {
    // MARK: Lifecycle

    public init(
        callId: String,
        threadId: String,
        runId: String,
        toolName: String,
        arguments: JSONValue,
        state: ToolCallState,
        resultText: String? = nil,
        isError: Bool = false,
        repaired: Bool = false
    ) {
        self.callId = callId
        self.threadId = threadId
        self.runId = runId
        self.toolName = toolName
        self.arguments = arguments
        self.state = state
        self.resultText = resultText
        self.isError = isError
        self.repaired = repaired
    }

    // MARK: Public

    public let callId: String
    public let threadId: String
    /// The agent run that made the call.
    public let runId: String
    public let toolName: String
    public let arguments: JSONValue
    public var state: ToolCallState
    /// What the model read for the call, once it finished.
    public var resultText: String?
    public var isError: Bool
    /// Whether a later run has already written this call into the
    /// conversation (`HistoryMiddleware`), so it is not written twice.
    public var repaired: Bool

    /// Whether `call` asks for the same thing: the same tool with the
    /// same arguments.
    public func matches(_ call: ToolCall) -> Bool {
        self.toolName == call.name && self.arguments == call.arguments
    }
}

// MARK: - ToolCallState

public enum ToolCallState: String, Sendable, Codable {
    /// The model asked for the call; it has not started.
    case pending
    /// The call is running. A record left here means the run ended
    /// while the call was in flight: whether it took effect is unknown.
    case started
    /// The call returned, or failed, and `resultText` is what the model
    /// read.
    case finished
}

// MARK: - ToolCallLedger

/// A durable journal of tool calls that are not yet part of the
/// conversation (G2).
///
/// History saves a step's tool calls and results together once the step
/// finishes. A run that ends mid-step (the app is closed, jetsam kills
/// it, the user cancels) used to leave no trace of a call that had
/// already sent an email or created an event, so the next run asked for
/// it again and it ran twice. `ToolInvocationPipeline` writes a record
/// before each call starts and updates it as it runs; the agent closes a
/// run's records once its step is saved. Records still open when the
/// next run on the thread starts belong to a run that ended early:
/// `HistoryMiddleware` writes them into the conversation (a finished
/// call with its result, a started one as "outcome unknown"), and the
/// pipeline answers a repeat of one of them from the record instead of
/// running it again.
///
/// Implementations must make `write` durable before returning: the
/// pipeline runs the call only after it does.
public protocol ToolCallLedger: Sendable {
    /// Insert or replace the record for `record.callId` on its thread.
    func write(_ record: ToolCallRecord) async throws

    /// The thread's open records, oldest first.
    func open(threadId: String) async throws -> [ToolCallRecord]

    /// Close the thread's open records: those of `runId`, or all of
    /// them when `runId` is `nil`.
    func close(threadId: String, runId: String?) async throws
}

// MARK: - InMemoryToolCallLedger

/// A `ToolCallLedger` held in memory. It survives a run, not the
/// process; use a persistent ledger (`GRDBToolCallLedger` in
/// `HalyardApple`) on device.
public actor InMemoryToolCallLedger: ToolCallLedger {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    public func write(_ record: ToolCallRecord) {
        if let index = self.records.firstIndex(where: {
            $0.threadId == record.threadId && $0.callId == record.callId
        }) {
            self.records[index] = record
        } else {
            self.records.append(record)
        }
    }

    public func open(threadId: String) -> [ToolCallRecord] {
        self.records.filter { $0.threadId == threadId }
    }

    public func close(threadId: String, runId: String?) {
        self.records.removeAll { record in
            record.threadId == threadId && (runId == nil || record.runId == runId)
        }
    }

    // MARK: Private

    private var records: [ToolCallRecord] = []
}

// MARK: - ToolCallScope

/// What every tool call of one run answers to: the run's ledger (G2),
/// gate (G3), audit (G5) and guardrails (G7).
///
/// `Agent` binds it for the length of a run when
/// `AgentConfig.toolCallLedger`, `toolGate`, `toolAudit` or `guardrails`
/// is set. A
/// `ToolInvocationPipeline` made inside the run picks it up, including
/// one a provider makes for the tools it runs in its own session, so a
/// provider needs no thread id of its own.
public struct ToolCallScope: Sendable {
    // MARK: Lifecycle

    public init(
        threadId: String,
        runId: String,
        ledger: (any ToolCallLedger)? = nil,
        gate: ToolGate? = nil,
        audit: (any ToolAuditLog)? = nil,
        guardrails: Guardrails? = nil
    ) {
        self.threadId = threadId
        self.runId = runId
        self.ledger = ledger
        self.gate = gate
        self.audit = audit
        self.guardrails = guardrails
    }

    // MARK: Public

    @TaskLocal public static var current: ToolCallScope?

    public let threadId: String
    public let runId: String
    public let ledger: (any ToolCallLedger)?
    public let gate: ToolGate?
    public let audit: (any ToolAuditLog)?
    /// The run's guardrails (G7), and what they remember across its
    /// calls.
    public let guardrails: Guardrails?
    public let guardrailRun = GuardrailRun()
}

// MARK: - Interrupted calls

extension ToolCallRecord {
    /// What the model reads for a call that a run ended early left
    /// behind, and whether it reads as a failure.
    public var interruptedResult: (text: String, isError: Bool) {
        switch self.state {
        case .finished:
            (self.resultText ?? "", self.isError)
        case .started:
            (Self.unknownOutcomeText(toolName: self.toolName), true)
        case .pending:
            (
                "The call to \(self.toolName) was not run: the app stopped before it started. "
                    + "It is safe to call it again if it is still needed.",
                true
            )
        }
    }

    /// What the model reads for a call that was running when the app
    /// stopped.
    public static func unknownOutcomeText(toolName: String) -> String {
        "The call to \(toolName) was interrupted before it reported back (the app stopped while it ran). "
            + "It may or may not have taken effect. Do not call it again; tell the user and ask them to "
            + "check before trying it again."
    }

    /// The conversation messages that put interrupted calls back where
    /// they belong: one assistant message carrying each run's calls,
    /// then one result per call.
    public static func conversation(for records: [ToolCallRecord]) -> [Message] {
        var messages: [Message] = []
        var runs: [String] = []
        for record in records where !runs.contains(record.runId) {
            runs.append(record.runId)
        }
        for run in runs {
            let calls = records.filter { $0.runId == run }
            messages.append(.assistant(
                "",
                toolCalls: calls.map { ToolCall(id: $0.callId, name: $0.toolName, arguments: $0.arguments) }
            ))
            for call in calls {
                messages.append(.tool(callId: call.callId, text: call.interruptedResult.text))
            }
        }
        return messages
    }
}
