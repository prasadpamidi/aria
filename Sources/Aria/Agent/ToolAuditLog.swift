import Foundation

// MARK: - ToolAuditRecord

/// One tool call as it was decided and ended: the row an audit keeps
/// (G5).
///
/// The ledger (G2) holds a call only while it is open and deletes it once
/// the run's step is saved; the audit keeps every call for good, keyed by
/// the same `callId` and `runId`, so the two join. Each row says who
/// allowed the call (`decision.decider`: a rule, a grant, the user, or no
/// one) and why, and how it ended. It keeps the size of the result, not
/// the result: results can hold anything the tool read.
public struct ToolAuditRecord: Sendable, Equatable, Codable {
    // MARK: Lifecycle

    public init(
        callId: String,
        threadId: String,
        runId: String,
        toolName: String,
        arguments: JSONValue,
        effect: ToolEffect?,
        decision: ToolGate.Decision,
        outcome: ToolCallOutcome,
        startedAt: Date,
        durationMs: Int,
        resultCharacters: Int,
        descriptorHash: String? = nil
    ) {
        self.callId = callId
        self.threadId = threadId
        self.runId = runId
        self.toolName = toolName
        self.arguments = arguments
        self.effect = effect
        self.decision = decision
        self.outcome = outcome
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.resultCharacters = resultCharacters
        self.descriptorHash = descriptorHash
    }

    // MARK: Public

    /// Characters an argument string keeps in the audit (G5c).
    public static let argumentCharacters = 200

    public let callId: String
    public let threadId: String
    public let runId: String
    public let toolName: String
    /// The call's arguments, bounded and redacted by the pipeline
    /// (`bounded(_:)`).
    public let arguments: JSONValue
    /// What the tool declared it changes, when it declared it.
    public let effect: ToolEffect?
    /// Who allowed or refused the call. With no gate, the rule
    /// "no gate" allowed it.
    public let decision: ToolGate.Decision
    public let outcome: ToolCallOutcome
    public let startedAt: Date
    public let durationMs: Int
    /// The length of the text the model read for the call.
    public let resultCharacters: Int
    /// The tool's descriptor as it was offered for this call (G6): which
    /// version of the tool ran.
    public let descriptorHash: String?

    /// `arguments` as an audit row keeps them (G5c): every string with
    /// secrets and card numbers redacted, then cut to
    /// `argumentCharacters` with its full length noted. Arguments can
    /// hold whatever the user typed (an email body); the audit is for who
    /// allowed what, not a second copy of the conversation.
    public static func bounded(_ arguments: JSONValue) -> JSONValue {
        switch arguments {
        case let .string(text):
            let redacted = SecretRedaction.redactAll(text)
            guard redacted.count > Self.argumentCharacters else {
                return .string(redacted)
            }
            return .string(String(redacted.prefix(Self.argumentCharacters)) + "… (\(text.count) characters)")
        case let .array(items):
            return .array(items.map(Self.bounded))
        case let .object(fields):
            return .object(fields.mapValues(Self.bounded))
        default:
            return arguments
        }
    }
}

// MARK: - ToolCallOutcome

/// How one call ended.
public enum ToolCallOutcome: String, Sendable, Codable {
    /// The tool ran and returned.
    case succeeded
    /// The tool ran and threw.
    case failed
    /// The tool ran past its timeout and was left behind.
    case timedOut
    /// The run was cancelled while the tool ran: whether it took effect
    /// is unknown.
    case cancelled
    /// The gate refused it; the tool did not run.
    case denied
    /// The tool did not run for another reason: the runaway guard's call
    /// limit, or a ledger that could not record it first.
    case notRun
    /// A repeat of a call an earlier, interrupted run made: answered
    /// from the ledger, not run again.
    case replayed
}

// MARK: - ToolAuditLog

/// Where audit rows are kept (G5). Pass one as `AgentConfig.toolAudit`;
/// the pipeline appends a row for every call it ends, whoever ran the
/// call.
public protocol ToolAuditLog: Sendable {
    func append(_ record: ToolAuditRecord) async throws
    /// The rows on `threadId`, oldest first.
    func records(threadId: String) async throws -> [ToolAuditRecord]
}

// MARK: - InMemoryToolAuditLog

/// Rows held for the life of the process.
public actor InMemoryToolAuditLog: ToolAuditLog {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    public func append(_ record: ToolAuditRecord) {
        self.rows.append(record)
    }

    public func records(threadId: String) -> [ToolAuditRecord] {
        self.rows.filter { $0.threadId == threadId }
    }

    // MARK: Private

    private var rows: [ToolAuditRecord] = []
}

// MARK: - SessionBundle + audit

extension SessionBundle {
    /// The same bundle with a thread's audit rows attached, for export.
    public func including(toolAudit: [ToolAuditRecord]) -> SessionBundle {
        SessionBundle(
            id: self.id,
            createdAt: self.createdAt,
            version: self.version,
            agent: self.agent,
            stateGraph: self.stateGraph,
            toolAudit: toolAudit
        )
    }
}
