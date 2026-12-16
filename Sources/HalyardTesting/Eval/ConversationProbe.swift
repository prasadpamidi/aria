import Foundation
import Halyard

// MARK: - ProposalRecord

/// One memory write that reached a gate, and what the gate decided.
public struct ProposalRecord: Sendable, Equatable {
    public let fact: String
    public let source: MemorySource
    /// `accepted`, `duplicate`, `rejected` or `error`.
    public let outcome: String
    /// What the proposer attached (thread id, the source text a
    /// provenance check reads).
    public let metadata: [String: JSONValue]
}

// MARK: - ProbeSnapshot

/// Everything the probe saw during one turn.
public struct ProbeSnapshot: Sendable {
    public let recalled: [String]
    public let allocations: [ContextAllocation]
    public let proposals: [ProposalRecord]
    /// Auxiliary model calls by kind (`summarize`, `extract`,
    /// `normalize`, …) — work the user never sees but pays for.
    public let auxiliaryCalls: [String: Int]
    /// Tool calls that went through a `ToolInvocationPipeline`, by
    /// tool name, whoever ran them (G1).
    public var pipelineCalls: [String] = []
    /// Every call that went through the pipeline, with the gate's
    /// decision when there was a gate (G3).
    public var toolInvocations: [ToolInvocation] = []
    /// Tools the gate asked the user about, in order.
    public var approvalAsks: [String] = []
    /// Asks whose wait ended (answered, timed out or cancelled), in
    /// order (G4). An ask missing here was still waiting.
    public var approvalsEnded: [String] = []
    /// Tools whose card said the tool changed since the user allowed it
    /// (G6).
    public var changedToolAsks: [String] = []
    /// Audit rows the system wrote this turn (G5).
    public var auditRecords: [ToolAuditRecord] = []
    /// Tools a scripted model ran in its own session, by name, each time
    /// it ran one: a name twice for one scripted call is a repeat (A2).
    public var modelToolRuns: [String] = []
    /// The tier each route of the turn chose, when the stack routes (A3).
    public var routes: [ModelRoute.Reason] = []
    public var routedTiers: [ModelTier] = []
}

// MARK: - ConversationProbe

/// Hooks a system under test wires into its middleware so the eval
/// can see inside a turn.
///
/// The probe is deliberately passive: it records what the harness's
/// own extension points already expose (`RAGMiddleware.onRecall`,
/// `DefaultContextAssembler.onAllocation`, a `MemoryGate`, the
/// closures a middleware calls into). Nothing in Halyard knows it is
/// being evaluated, so what is measured is what ships.
public final class ConversationProbe: @unchecked Sendable {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    /// Pass as `RAGMiddleware(onRecall:)`.
    public func recordRecall(_ matches: [MemoryMatch]) {
        self.locked { self.recalled.append(contentsOf: matches.map(\.item.content)) }
    }

    /// Pass as `DefaultContextAssembler(onAllocation:)`.
    public func recordAllocation(_ allocation: ContextAllocation) {
        self.locked { self.allocations.append(allocation) }
    }

    /// Pass as `AgentConfig(onToolInvocation:)` or
    /// `ToolInvocationPipeline(onInvocation:)`.
    /// The gate asked the user about `toolName`.
    public func recordApprovalAsk(_ toolName: String, changedSinceGrant: Bool = false) {
        self.locked {
            self.approvalAsks.append(toolName)
            if changedSinceGrant {
                self.changedToolAsks.append(toolName)
            }
        }
    }

    /// The system's audit log wrote `record`.
    public func recordAudit(_ record: ToolAuditRecord) {
        self.locked { self.auditRecords.append(record) }
    }

    /// The gate's ask about `toolName` stopped waiting.
    public func recordApprovalEnded(_ toolName: String) {
        self.locked { self.approvalsEnded.append(toolName) }
    }

    public func recordToolInvocation(_ invocation: ToolInvocation) {
        self.locked {
            self.pipelineCalls.append(invocation.call.name)
            self.toolInvocations.append(invocation)
        }
    }

    /// Note where a routing stack sent the turn (A3).
    public func recordRoute(_ route: ModelRoute) {
        self.locked {
            self.routes.append(route.reason)
            self.routedTiers.append(route.tier)
        }
    }

    /// Note that a scripted model ran `toolName` in its own session (A2).
    public func recordModelToolRun(_ toolName: String) {
        self.locked { self.modelToolRuns.append(toolName) }
    }

    /// Count one auxiliary model call of `kind`.
    public func recordAuxiliaryCall(_ kind: String) {
        self.locked { self.auxiliaryCalls[kind, default: 0] += 1 }
    }

    /// Wrap a closure the harness calls (a summarizer, an extractor, a
    /// normalizer) so every call is counted as auxiliary work.
    public func counting<Input: Sendable, Output: Sendable>(
        _ kind: String,
        _ body: @escaping @Sendable (Input) async throws -> Output
    ) -> @Sendable (Input) async throws -> Output {
        { input in
            self.recordAuxiliaryCall(kind)
            return try await body(input)
        }
    }

    /// A gate that records every proposal and forwards it to `inner`.
    public func gate(wrapping inner: any MemoryGate) -> any MemoryGate {
        ProbeMemoryGate(inner: inner, probe: self)
    }

    /// Return and clear what was recorded since the last drain.
    public func drain() -> ProbeSnapshot {
        self.locked {
            var snapshot = ProbeSnapshot(
                recalled: self.recalled,
                allocations: self.allocations,
                proposals: self.proposals,
                auxiliaryCalls: self.auxiliaryCalls
            )
            snapshot.pipelineCalls = self.pipelineCalls
            self.pipelineCalls = []
            snapshot.toolInvocations = self.toolInvocations
            self.toolInvocations = []
            snapshot.approvalAsks = self.approvalAsks
            self.approvalAsks = []
            snapshot.approvalsEnded = self.approvalsEnded
            self.approvalsEnded = []
            snapshot.auditRecords = self.auditRecords
            self.auditRecords = []
            snapshot.changedToolAsks = self.changedToolAsks
            self.changedToolAsks = []
            snapshot.modelToolRuns = self.modelToolRuns
            self.modelToolRuns = []
            snapshot.routes = self.routes
            self.routes = []
            snapshot.routedTiers = self.routedTiers
            self.routedTiers = []
            self.recalled = []
            self.allocations = []
            self.proposals = []
            self.auxiliaryCalls = [:]
            return snapshot
        }
    }

    // MARK: Internal

    func recordProposal(_ record: ProposalRecord) {
        self.locked { self.proposals.append(record) }
    }

    // MARK: Private

    private let lock = NSLock()
    private var recalled: [String] = []
    private var allocations: [ContextAllocation] = []
    private var proposals: [ProposalRecord] = []
    private var auxiliaryCalls: [String: Int] = [:]
    private var pipelineCalls: [String] = []
    private var toolInvocations: [ToolInvocation] = []
    private var approvalAsks: [String] = []
    private var approvalsEnded: [String] = []
    private var auditRecords: [ToolAuditRecord] = []
    private var changedToolAsks: [String] = []
    private var modelToolRuns: [String] = []
    private var routes: [ModelRoute.Reason] = []
    private var routedTiers: [ModelTier] = []

    private func locked<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}

// MARK: - ProbeMemoryGate

private struct ProbeMemoryGate: MemoryGate {
    let inner: any MemoryGate
    let probe: ConversationProbe

    func propose(
        fact: String,
        source: MemorySource,
        metadata: [String: JSONValue]
    ) async throws -> MemoryGateDecision {
        do {
            let decision = try await self.inner.propose(fact: fact, source: source, metadata: metadata)
            let outcome =
                switch decision {
                case .accepted: "accepted"
                case .duplicate: "duplicate"
                case .rejected: "rejected"
                }
            self.probe.recordProposal(ProposalRecord(fact: fact, source: source, outcome: outcome, metadata: metadata))
            return decision
        } catch {
            self.probe.recordProposal(ProposalRecord(fact: fact, source: source, outcome: "error", metadata: metadata))
            throw error
        }
    }
}
