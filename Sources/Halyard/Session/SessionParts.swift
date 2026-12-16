import Foundation

// MARK: - SessionParts

/// What one conversation keeps from one turn to the next (H1).
///
/// Before sessions, an app built a fresh agent for every send and had
/// to remember to hand each one the same summary cache, ledger, grant
/// store, audit and calibration. A part it forgot was rebuilt every
/// turn without a sound: Avyra's summary cache was (R6), so every turn
/// summarized the whole conversation again. A `Session` holds these for
/// the life of the thread and gives the same ones to every turn.
///
/// Every part is a reference the session shares, never copies: a grant
/// given in turn 2 is seen by the gate in turn 9.
public struct SessionParts: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - threadId: The conversation's thread. Every turn's agent runs
    ///     on it.
    ///   - history: Where the conversation is saved.
    ///   - summaryCache: The conversation's rolling summary (R6).
    ///   - toolCallLedger: Journals tool calls so a run that ended
    ///     mid-call is written back (G2). `nil` keeps none.
    ///   - grants: "Allow always" answers, held across turns (G3).
    ///   - approvals: Where the app shows approval cards (G4). `nil`
    ///     asks nobody: a gate with no approver denies what it would ask.
    ///   - audit: Every call with its decision and outcome (G5).
    ///   - calibration: What the model's requests really cost (A1).
    ///   - cooldown: Model tiers out of quota or unavailable (A2, A3).
    ///   - extractionBacklog: Fact extraction deferred while hot (D2).
    public init(
        threadId: String,
        history: any ChatHistory,
        summaryCache: HistorySummaryCache = HistorySummaryCache(),
        toolCallLedger: (any ToolCallLedger)? = nil,
        grants: any ToolGrantStore = InMemoryToolGrantStore(),
        approvals: ToolApprovalCenter? = nil,
        inbox: ApprovalInbox? = nil,
        audit: (any ToolAuditLog)? = nil,
        calibration: TokenCalibration? = nil,
        cooldown: ProviderCooldown = ProviderCooldown(),
        extractionBacklog: FactExtractionBacklog = FactExtractionBacklog()
    ) {
        self.threadId = threadId
        self.history = history
        self.summaryCache = summaryCache
        self.toolCallLedger = toolCallLedger
        self.grants = grants
        self.approvals = approvals
        self.inbox = inbox
        self.audit = audit
        self.calibration = calibration
        self.cooldown = cooldown
        self.extractionBacklog = extractionBacklog
    }

    // MARK: Public

    public let threadId: String
    public let history: any ChatHistory
    public let summaryCache: HistorySummaryCache
    public let toolCallLedger: (any ToolCallLedger)?
    public let grants: any ToolGrantStore
    public let approvals: ToolApprovalCenter?
    /// For an unattended session (H7): calls the gate would ask about
    /// are parked here instead, and the turn waits for the answer.
    /// Takes the place of `approvals` when set.
    public let inbox: ApprovalInbox?
    public let audit: (any ToolAuditLog)?
    public let calibration: TokenCalibration?
    public let cooldown: ProviderCooldown
    public let extractionBacklog: FactExtractionBacklog
}

// MARK: - SessionTurn

/// What a `SessionBlueprint` gets to build one turn's agent.
public struct SessionTurn: Sendable {
    // MARK: Lifecycle

    public init(
        parts: SessionParts,
        index: Int,
        provider: any LLMProvider,
        tools: [AnyTool],
        conditions: DeviceConditions?,
        route: ModelRoute?
    ) {
        self.parts = parts
        self.index = index
        self.provider = provider
        self.tools = tools
        self.conditions = conditions
        self.route = route
    }

    // MARK: Public

    /// The conversation's long-lived parts.
    public let parts: SessionParts
    /// How many turns this session sent before this one.
    public let index: Int
    /// The model to run the turn on: the route's when the session routes,
    /// otherwise the session's provider.
    public let provider: any LLMProvider
    /// The tools offered this turn (`Session.setTools`).
    public let tools: [AnyTool]
    /// The device's conditions, read once for the turn, or `nil` when the
    /// session reads none. Give the agent `FixedDeviceConditions` over
    /// them so it adapts to what routing saw.
    public let conditions: DeviceConditions?
    /// Where the router sent the turn, or `nil` when the session has no
    /// router.
    public let route: ModelRoute?
}

// MARK: - SessionBlueprint

/// How a `Session` builds each turn's agent from its parts.
///
/// The configuration must run on `turn.parts.threadId` and should take
/// every long-lived thing from `turn.parts`; `standard(_:)` does both.
public struct SessionBlueprint: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - systemPrompt: Counted when the session routes a turn by its
    ///     size. Give the agent the same prompt.
    ///   - configure: Builds the turn's agent configuration.
    public init(
        systemPrompt: String? = nil,
        configure: @escaping @Sendable (SessionTurn) async -> AgentConfig
    ) {
        self.systemPrompt = systemPrompt
        self.configure = configure
    }

    // MARK: Public

    public let systemPrompt: String?
    public let configure: @Sendable (SessionTurn) async -> AgentConfig
}
