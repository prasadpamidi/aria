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

    /// Decide `call` to a tool with `effect` on `threadId`.
    public func decide(_ call: ToolCall, effect: ToolEffect?, threadId: String) async -> Decision {
        if await (try? self.grants.isGranted(toolName: call.name, threadId: threadId)) == true {
            return Decision(allowed: true, decider: .grant, reason: "allowed earlier in this conversation")
        }
        switch self.rule(for: call.name, effect: effect) {
        case let .some(decision):
            return decision
        case .none:
            return await self.ask(call, effect: effect, threadId: threadId)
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

    private func ask(_ call: ToolCall, effect: ToolEffect?, threadId: String) async -> Decision {
        guard let approver = self.approver else {
            return Decision(allowed: false, decider: .unanswered, reason: "it needs the user's approval")
        }
        let answer = await approver(ToolApprovalRequest(call: call, effect: effect, threadId: threadId))
        switch answer {
        case .allowOnce:
            return Decision(allowed: true, decider: .user, reason: "the user allowed it")
        case .allowForThread:
            try? await self.grants.grant(toolName: call.name, threadId: threadId)
            return Decision(allowed: true, decider: .user, reason: "the user allowed it for this conversation")
        case let .deny(reason):
            return Decision(allowed: false, decider: .user, reason: reason ?? "the user did not allow it")
        case .noAnswer:
            return Decision(allowed: false, decider: .unanswered, reason: "the user did not answer in time")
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

    public init(call: ToolCall, effect: ToolEffect?, threadId: String) {
        self.call = call
        self.effect = effect
        self.threadId = threadId
    }

    // MARK: Public

    public let call: ToolCall
    public let effect: ToolEffect?
    public let threadId: String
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
}

// MARK: - ToolGrantStore

/// The grants users gave: which tools may run on a thread without
/// asking. Held by the app, not the agent, so a grant outlives the agent
/// Avyra builds for each send.
public protocol ToolGrantStore: Sendable {
    func isGranted(toolName: String, threadId: String) async throws -> Bool
    func grant(toolName: String, threadId: String) async throws
    func revoke(toolName: String, threadId: String) async throws
    /// The grants on `threadId`, or on every thread when `nil`, oldest
    /// first: what a Settings screen lists for the user to revoke (G4).
    func grants(threadId: String?) async throws -> [ToolGrant]
}

// MARK: - ToolGrant

/// One tool the user allowed on one thread without asking again.
public struct ToolGrant: Sendable, Equatable, Codable {
    // MARK: Lifecycle

    public init(toolName: String, threadId: String, grantedAt: Date) {
        self.toolName = toolName
        self.threadId = threadId
        self.grantedAt = grantedAt
    }

    // MARK: Public

    public let toolName: String
    public let threadId: String
    public let grantedAt: Date
}

// MARK: - InMemoryToolGrantStore

/// Grants held for the life of the process.
public actor InMemoryToolGrantStore: ToolGrantStore {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    public func isGranted(toolName: String, threadId: String) -> Bool {
        self.granted.contains { $0.toolName == toolName && $0.threadId == threadId }
    }

    public func grant(toolName: String, threadId: String) {
        guard !self.isGranted(toolName: toolName, threadId: threadId) else {
            return
        }
        self.granted.append(ToolGrant(toolName: toolName, threadId: threadId, grantedAt: Date()))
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
