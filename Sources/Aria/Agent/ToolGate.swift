import Foundation

// MARK: - ToolGate

/// Decides, before a tool call runs, whether it may (G3).
///
/// A model that can send email can send the wrong one, and on a phone the
/// user is rarely watching the run. The gate sits in
/// `ToolInvocationPipeline`, so it sees every call whoever runs it, the
/// model's own session included. It decides from rules, never from a
/// model call, so it costs no extra generation on device:
///
/// 1. a grant the user already gave (`ToolGrantStore`) allows the call;
/// 2. otherwise the `mode` and the tool's `ToolEffect` give allow, deny
///    or ask;
/// 3. an ask goes to `approver` (the app's approval card) and its
///    answer can grant the call once or for the rest of the thread. With
///    no approver, an ask is a denial.
///
/// A denied call does not run. The model reads why, as a failed result,
/// and the turn goes on.
public struct ToolGate: Sendable {
    // MARK: Lifecycle

    public init(
        mode: Mode = .auto,
        grants: any ToolGrantStore = InMemoryToolGrantStore(),
        approver: ToolApprover? = nil
    ) {
        self.mode = mode
        self.grants = grants
        self.approver = approver
    }

    // MARK: Public

    /// How calls are decided before grants and the approver.
    public enum Mode: Sendable, Equatable {
        /// Every call runs. The same as having no gate.
        case always
        /// Read-only calls run; every other call asks.
        case auto
        /// Read-only calls and the named tools run; every other call is
        /// denied without asking.
        case only(Set<String>)
        /// Read-only calls run; every other call is denied without
        /// asking.
        case never
    }

    /// What the gate decided for one call, and who decided it: the
    /// record an audit (G5) keeps.
    public struct Decision: Sendable, Equatable, Codable {
        // MARK: Lifecycle

        public init(allowed: Bool, decider: Decider, reason: String) {
            self.allowed = allowed
            self.decider = decider
            self.reason = reason
        }

        // MARK: Public

        public enum Decider: String, Sendable, Codable {
            /// The mode and the tool's effect.
            case rule
            /// A grant the user gave earlier.
            case grant
            /// The user, asked for this call.
            case user
            /// No one could be asked.
            case unanswered
            /// Left for the user to answer later (H7, `ApprovalInbox`).
            case parked
        }

        public let allowed: Bool
        public let decider: Decider
        public let reason: String
    }

    public let mode: Mode
    public let grants: any ToolGrantStore
    public let approver: ToolApprover?

    /// What the model reads for a denied call.
    public static func deniedText(toolName: String, reason: String) -> String {
        "The call to \(toolName) was not run: \(reason). Do not call it again in this turn; "
            + "tell the user what you would have done."
    }

    /// What the model reads for a call left for the user's approval
    /// (H7): unlike a denial, it may be called again once they answer.
    public static func parkedText(toolName: String) -> String {
        "The call to \(toolName) was not run yet: it is waiting for the user's approval. "
            + "The conversation continues when they answer; if they allow it, call it again "
            + "with the same arguments."
    }

    /// Decide `call` to a tool with `effect` on `threadId`.
    ///
    /// `mustAsk`, from a guardrail (G7), makes the gate ask the user
    /// even where a grant or rule would allow the call.
    ///
    /// `descriptorHash` is the tool's `ToolDefinition.descriptorHash` as
    /// offered now (G6). A grant given for a different hash is dropped
    /// and the user is asked again: the tool is no longer the one they
    /// allowed.
    public func decide(
        _ call: ToolCall,
        effect: ToolEffect?,
        descriptorHash: String? = nil,
        mustAsk: String? = nil,
        threadId: String
    ) async -> Decision {
        // A guardrail saw reason to ask (G7): grants and rules that
        // would allow the call don't count; a rule that denies it does.
        if let mustAsk {
            if let denial = self.rule(for: call.name, effect: effect), !denial.allowed {
                return denial
            }
            return await self.ask(ToolApprovalRequest(
                call: call,
                effect: effect,
                threadId: threadId,
                descriptorHash: descriptorHash,
                guardrailReason: mustAsk
            ))
        }
        var changed = false
        if let grant = await (try? self.grants.grant(for: call.name, threadId: threadId)) ?? nil {
            if grant.binds(descriptorHash) {
                return Decision(allowed: true, decider: .grant, reason: "allowed earlier in this conversation")
            }
            try? await self.grants.revoke(toolName: call.name, threadId: threadId)
            changed = true
        }
        switch self.rule(for: call.name, effect: effect) {
        case let .some(decision):
            return decision
        case .none:
            return await self.ask(ToolApprovalRequest(
                call: call,
                effect: effect,
                threadId: threadId,
                descriptorHash: descriptorHash,
                changedSinceGrant: changed
            ))
        }
    }

    // MARK: Private

    /// The rule's decision, or `nil` when the user must be asked.
    private func rule(for toolName: String, effect: ToolEffect?) -> Decision? {
        let readOnly = effect == .readOnly
        switch self.mode {
        case .always:
            return Decision(allowed: true, decider: .rule, reason: "every call is allowed")
        case .auto:
            return readOnly ? Decision(allowed: true, decider: .rule, reason: "it only reads") : nil
        case let .only(names):
            if readOnly || names.contains(toolName) {
                return Decision(allowed: true, decider: .rule, reason: "it is on the allowed list")
            }
            return Decision(allowed: false, decider: .rule, reason: "it is not on the allowed list")
        case .never:
            return readOnly
                ? Decision(allowed: true, decider: .rule, reason: "it only reads")
                : Decision(allowed: false, decider: .rule, reason: "calls that change things are turned off")
        }
    }

    private func ask(_ request: ToolApprovalRequest) async -> Decision {
        guard let approver = self.approver else {
            let reason = request.guardrailReason.map { "\($0), and it needs the user's approval" }
                ?? (request.changedSinceGrant
                    ? "the tool changed since the user allowed it, and it needs their approval again"
                    : "it needs the user's approval")
            return Decision(allowed: false, decider: .unanswered, reason: reason)
        }
        let call = request.call
        let threadId = request.threadId
        let answer = await approver(request)
        switch answer {
        case .allowOnce:
            return Decision(allowed: true, decider: .user, reason: "the user allowed it")
        case .allowForThread:
            try? await self.grants.grant(
                toolName: call.name,
                threadId: threadId,
                descriptorHash: request.descriptorHash
            )
            return Decision(allowed: true, decider: .user, reason: "the user allowed it for this conversation")
        case let .deny(reason):
            return Decision(allowed: false, decider: .user, reason: reason ?? "the user did not allow it")
        case .noAnswer:
            return Decision(allowed: false, decider: .unanswered, reason: "the user did not answer in time")
        case .parked:
            return Decision(allowed: false, decider: .parked, reason: "it is waiting for the user's approval")
        }
    }
}

// MARK: - ToolApprover

/// Asks the user about one call and returns their answer. The app shows
/// its approval card here; the run waits for it.
public typealias ToolApprover = @Sendable (ToolApprovalRequest) async -> ToolApproval

// MARK: - ToolApprovalRequest

public struct ToolApprovalRequest: Sendable {
    // MARK: Lifecycle

    public init(
        call: ToolCall,
        effect: ToolEffect?,
        threadId: String,
        descriptorHash: String? = nil,
        changedSinceGrant: Bool = false,
        guardrailReason: String? = nil
    ) {
        self.call = call
        self.effect = effect
        self.threadId = threadId
        self.descriptorHash = descriptorHash
        self.changedSinceGrant = changedSinceGrant
        self.guardrailReason = guardrailReason
    }

    // MARK: Public

    public let call: ToolCall
    public let effect: ToolEffect?
    public let threadId: String
    /// The tool's descriptor as offered now (G6).
    public let descriptorHash: String?
    /// The user allowed this tool on the thread before, but the tool has
    /// changed since: the card should say so (G6).
    public let changedSinceGrant: Bool
    /// Why a guardrail made this call ask (G7), such as a tool result
    /// that read like instructions: the card should say so.
    public let guardrailReason: String?
}

// MARK: - ToolApproval

public enum ToolApproval: Sendable, Equatable {
    /// Run this call.
    case allowOnce
    /// Run this call and every later call to the same tool on this
    /// thread without asking.
    case allowForThread
    /// Don't run it; `reason` is what the model reads.
    case deny(reason: String?)
    /// No one answered: the ask timed out, or the run ended while it
    /// waited (G4). The call does not run.
    case noAnswer
    /// Left for the user in an unattended run's `ApprovalInbox` (H7).
    /// The call does not run now; the turn continues when they answer.
    case parked
}

// MARK: - ToolGrantStore

/// The grants users gave: which tools may run on a thread without
/// asking. Held by the app, not the agent, so a grant outlives the agent
/// Avyra builds for each send.
public protocol ToolGrantStore: Sendable {
    /// The grant for `toolName` on `threadId`, if there is one.
    func grant(for toolName: String, threadId: String) async throws -> ToolGrant?
    /// Allow `toolName` on `threadId` without asking, for the tool as
    /// `descriptorHash` describes it (G6).
    func grant(toolName: String, threadId: String, descriptorHash: String?) async throws
    func revoke(toolName: String, threadId: String) async throws
    /// The grants on `threadId`, or on every thread when `nil`, oldest
    /// first: what a Settings screen lists for the user to revoke (G4).
    func grants(threadId: String?) async throws -> [ToolGrant]
}

extension ToolGrantStore {
    public func isGranted(toolName: String, threadId: String) async throws -> Bool {
        try await self.grant(for: toolName, threadId: threadId) != nil
    }

    /// A grant bound to no particular descriptor.
    public func grant(toolName: String, threadId: String) async throws {
        try await self.grant(toolName: toolName, threadId: threadId, descriptorHash: nil)
    }
}

// MARK: - ToolGrant

/// One tool the user allowed on one thread without asking again.
public struct ToolGrant: Sendable, Equatable, Codable {
    // MARK: Lifecycle

    public init(toolName: String, threadId: String, grantedAt: Date, descriptorHash: String? = nil) {
        self.toolName = toolName
        self.threadId = threadId
        self.grantedAt = grantedAt
        self.descriptorHash = descriptorHash
    }

    // MARK: Public

    public let toolName: String
    public let threadId: String
    public let grantedAt: Date
    /// The tool's `descriptorHash` when the user allowed it (G6); `nil`
    /// binds no descriptor.
    public let descriptorHash: String?

    /// Whether the grant covers the tool as `descriptorHash` describes
    /// it now. A grant or a call that names no descriptor can't be
    /// checked, so it is honoured.
    public func binds(_ descriptorHash: String?) -> Bool {
        guard let mine = self.descriptorHash, let theirs = descriptorHash else {
            return true
        }
        return mine == theirs
    }
}

// MARK: - InMemoryToolGrantStore

/// Grants held for the life of the process.
public actor InMemoryToolGrantStore: ToolGrantStore {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    public func grant(for toolName: String, threadId: String) -> ToolGrant? {
        self.granted.first { $0.toolName == toolName && $0.threadId == threadId }
    }

    public func grant(toolName: String, threadId: String, descriptorHash: String?) {
        self.revoke(toolName: toolName, threadId: threadId)
        self.granted.append(ToolGrant(
            toolName: toolName,
            threadId: threadId,
            grantedAt: Date(),
            descriptorHash: descriptorHash
        ))
    }

    public func revoke(toolName: String, threadId: String) {
        self.granted.removeAll { $0.toolName == toolName && $0.threadId == threadId }
    }

    public func grants(threadId: String?) -> [ToolGrant] {
        self.granted.filter { threadId == nil || $0.threadId == threadId }
    }

    // MARK: Private

    private var granted: [ToolGrant] = []
}
