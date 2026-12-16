import Foundation

// MARK: - StandardSessionOptions

/// The knobs of `SessionBlueprint.standard(_:)`.
public struct StandardSessionOptions: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - systemPrompt: Prepended to every request.
    ///   - contextBudget: The on-device budget. A turn routed off device
    ///     is built for its model's window instead (A3).
    ///   - summarization: Rolling summary over `parts.summaryCache`.
    ///   - windowMaxTurns: History window, in turns, on device.
    ///   - windowMaxTokens: History window, in tokens, on device.
    ///   - gateMode: Gate every call with `parts.grants` and
    ///     `parts.approvals` (G3, G4). `nil` runs no gate.
    ///   - middleware: Added after history, summary and window: recall,
    ///     fact extraction (give it `turn.parts.extractionBacklog`).
    ///   - maxSteps: Provider calls per turn.
    ///   - turnLimits: What a turn may spend (D1).
    ///   - deviceAdaptation: How the turn adapts to the conditions (D2).
    ///   - toolTimeout: Per-call timeout (G1).
    ///   - guardrails: Checks on calls, results and requests (G7).
    public init(
        systemPrompt: String? = nil,
        contextBudget: ContextBudget? = nil,
        summarization: Summarization? = nil,
        windowMaxTurns: Int? = nil,
        windowMaxTokens: Int? = nil,
        gateMode: ToolGate.Mode? = nil,
        middleware: @escaping @Sendable (SessionTurn) -> [any AgentMiddleware] = { _ in [] },
        maxSteps: Int = 10,
        turnLimits: TurnLimits = .standard,
        deviceAdaptation: DeviceAdaptation = .standard,
        toolTimeout: Duration = .seconds(60),
        guardrails: Guardrails? = nil
    ) {
        self.systemPrompt = systemPrompt
        self.contextBudget = contextBudget
        self.summarization = summarization
        self.windowMaxTurns = windowMaxTurns
        self.windowMaxTokens = windowMaxTokens
        self.gateMode = gateMode
        self.middleware = middleware
        self.maxSteps = maxSteps
        self.turnLimits = turnLimits
        self.deviceAdaptation = deviceAdaptation
        self.toolTimeout = toolTimeout
        self.guardrails = guardrails
    }

    // MARK: Public

    /// When to fold older turns into a summary, and how.
    public struct Summarization: Sendable {
        // MARK: Lifecycle

        public init(
            triggerAfterTurns: Int,
            keepRecentTurns: Int,
            summarizer: @escaping @Sendable ([Message]) async throws -> String
        ) {
            self.triggerAfterTurns = triggerAfterTurns
            self.keepRecentTurns = keepRecentTurns
            self.summarizer = summarizer
        }

        // MARK: Public

        public let triggerAfterTurns: Int
        public let keepRecentTurns: Int
        public let summarizer: @Sendable ([Message]) async throws -> String
    }

    public let systemPrompt: String?
    public let contextBudget: ContextBudget?
    public let summarization: Summarization?
    public let windowMaxTurns: Int?
    public let windowMaxTokens: Int?
    public let gateMode: ToolGate.Mode?
    public let middleware: @Sendable (SessionTurn) -> [any AgentMiddleware]
    public let maxSteps: Int
    public let turnLimits: TurnLimits
    public let deviceAdaptation: DeviceAdaptation
    public let toolTimeout: Duration
    public let guardrails: Guardrails?
}

// MARK: - SessionBlueprint + standard

extension SessionBlueprint {
    /// Every turn wired from the session's parts: history with the
    /// ledger, the summary over the session's cache, the window, a gate
    /// over the session's grants and approval cards, the audit, an
    /// assembler counting with the session's calibration, and the
    /// route's model, budget and adaptation.
    ///
    /// A turn routed to a larger model gets the history window and the
    /// summary trigger scaled with the window, so a 32K model is not fed
    /// a 4K model's sixteen turns.
    public static func standard(_ options: StandardSessionOptions) -> SessionBlueprint {
        SessionBlueprint(systemPrompt: options.systemPrompt) { turn in
            Self.standardConfig(options, turn: turn)
        }
    }

    // MARK: Internal

    /// How many times larger the route's window is than the device's,
    /// at least 1.
    static func windowScale(_ route: ModelRoute?, budget: ContextBudget?) -> Int {
        guard let route, !route.runsOnDevice, let budget else {
            return 1
        }
        return max(1, route.budget(from: budget).total / max(1, budget.total))
    }

    // MARK: Private

    private static func standardConfig(_ options: StandardSessionOptions, turn: SessionTurn) -> AgentConfig {
        let parts = turn.parts
        let scale = Self.windowScale(turn.route, budget: options.contextBudget)
        let budget = options.contextBudget.map { base in turn.route.map { $0.budget(from: base) } ?? base }
        let adaptation = turn.route.map { $0.adaptation(options.deviceAdaptation) } ?? options.deviceAdaptation
        return AgentConfig(
            provider: turn.provider,
            tools: turn.tools,
            systemPrompt: options.systemPrompt,
            threadId: parts.threadId,
            middleware: Self.standardMiddleware(options, turn: turn, scale: scale),
            maxSteps: options.maxSteps,
            toolTimeout: options.toolTimeout,
            contextAssembler: DefaultContextAssembler(
                tokenCounter: parts.calibration.map { CalibratedTokenCounter(calibration: $0) }
                    ?? HeuristicTokenCounter()
            ),
            contextBudget: budget,
            toolCallLedger: parts.toolCallLedger,
            toolGate: options.gateMode.map { mode in
                ToolGate(mode: mode, grants: parts.grants, approver: parts.inbox?.approver ?? parts.approvals?.approver)
            },
            toolAudit: parts.audit,
            guardrails: options.guardrails,
            turnLimits: options.turnLimits,
            deviceConditions: turn.conditions.map(FixedDeviceConditions.init),
            deviceAdaptation: adaptation,
            tokenCalibration: parts.calibration
        )
    }

    private static func standardMiddleware(
        _ options: StandardSessionOptions,
        turn: SessionTurn,
        scale: Int
    ) -> [any AgentMiddleware] {
        let parts = turn.parts
        var middleware: [any AgentMiddleware] = [
            HistoryMiddleware(history: parts.history, toolCallLedger: parts.toolCallLedger)
        ]
        if let summarization = options.summarization {
            middleware.append(HistorySummarizationMiddleware(
                triggerAfterTurns: summarization.triggerAfterTurns * scale,
                keepRecentTurns: summarization.keepRecentTurns * scale,
                cache: parts.summaryCache,
                summarizer: summarization.summarizer
            ))
        }
        if options.windowMaxTurns != nil || options.windowMaxTokens != nil {
            middleware.append(HistoryWindowMiddleware(
                maxTurns: options.windowMaxTurns.map { $0 * scale },
                maxTokens: options.windowMaxTokens.map { $0 * scale }
            ))
        }
        return middleware + options.middleware(turn)
    }
}
