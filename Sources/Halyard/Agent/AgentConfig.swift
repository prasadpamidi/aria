import Foundation

// MARK: - AgentConfig

/// Static configuration for an `Agent`.
///
/// `AgentConfig` is a value type; the agent reads it but never modifies
/// it. Construct one config per agent identity and reuse across calls.
public struct AgentConfig: Sendable {
    // MARK: Lifecycle

    public init(
        provider: any LLMProvider,
        tools: [AnyTool] = [],
        systemPrompt: String? = nil,
        threadId: String? = nil,
        generationOptions: GenerationOptions = .init(),
        middleware: [any AgentMiddleware] = [],
        maxSteps: Int = 10,
        parallelToolCalls: Bool = true,
        toolTimeout: Duration = .seconds(60),
        contextAssembler: (any ContextAssembler)? = nil,
        contextBudget: ContextBudget? = nil,
        toolResultPolicy: ToolResultPolicy? = nil,
        onToolInvocation: (@Sendable (ToolInvocation) -> Void)? = nil,
        toolCallLedger: (any ToolCallLedger)? = nil,
        toolGate: ToolGate? = nil,
        toolAudit: (any ToolAuditLog)? = nil,
        guardrails: Guardrails? = nil,
        turnLimits: TurnLimits = .standard,
        deviceConditions: (any DeviceConditionsReading)? = nil,
        deviceAdaptation: DeviceAdaptation = .standard,
        tokenCalibration: TokenCalibration? = nil
    ) {
        self.provider = provider
        self.tools = tools
        self.systemPrompt = systemPrompt
        self.threadId = threadId
        self.generationOptions = generationOptions
        self.middleware = middleware
        self.maxSteps = maxSteps
        self.parallelToolCalls = parallelToolCalls
        self.toolTimeout = toolTimeout
        self.contextAssembler = contextAssembler
        self.contextBudget = contextBudget
        self.toolResultPolicy = toolResultPolicy
        self.onToolInvocation = onToolInvocation
        self.toolCallLedger = toolCallLedger
        self.toolGate = toolGate
        self.toolAudit = toolAudit
        self.guardrails = guardrails
        self.turnLimits = turnLimits
        self.deviceConditions = deviceConditions
        self.deviceAdaptation = deviceAdaptation
        self.tokenCalibration = tokenCalibration
    }

    // MARK: Public

    /// The LLM that drives the loop.
    public let provider: any LLMProvider

    /// Tools available for the model to call. The set is fixed for the
    /// life of the config; dynamic tool addition is a future feature.
    public let tools: [AnyTool]

    /// Optional system prompt prepended to every step's messages.
    public let systemPrompt: String?

    /// If `nil`, the agent generates a fresh thread id for each run.
    public let threadId: String?

    /// Generation options forwarded to the provider on every step.
    public let generationOptions: GenerationOptions

    /// Lifecycle hooks invoked around the loop. Order matters — the
    /// agent applies them sequentially, threading `AgentState` through.
    public let middleware: [any AgentMiddleware]

    /// Maximum number of provider invocations per run. The last one is
    /// a wrap-up with no tools offered, and the run then finishes with
    /// `FinishReason.maxStepsReached` and an answer (D1).
    public let maxSteps: Int

    /// What one turn may spend before it must answer: model calls,
    /// output tokens, wall clock, repeated failing calls (D1). See
    /// `TurnLimits`.
    public let turnLimits: TurnLimits

    /// Where the device's conditions are read at the start of each turn
    /// (D2). Pass one for an on-device model; `nil` reads none and the
    /// turn runs as configured.
    public let deviceConditions: (any DeviceConditionsReading)?

    /// How the conditions change the turn: limits, context budget, and
    /// refusing when critically hot. See `DeviceAdaptation`.
    public let deviceAdaptation: DeviceAdaptation

    /// Told what each request really cost when the provider reports
    /// input tokens, against what `contextAssembler` estimated (A1).
    /// Give the assembler a `CalibratedTokenCounter` over the same
    /// calibration, and hold one calibration per model for as long as
    /// the app talks to it. `nil` learns nothing.
    public let tokenCalibration: TokenCalibration?

    /// When `true` and the provider supports it, multiple tool calls
    /// from a single step run concurrently via `TaskGroup`.
    public let parallelToolCalls: Bool

    /// Per-tool execution timeout. Triggers `AgentError.timeout`.
    public let toolTimeout: Duration
    /// Told about every tool call this agent's loop runs, once it has
    /// ended (`ToolInvocationPipeline`). Calls a provider runs inside
    /// its own session go to that provider's pipeline instead.
    public let onToolInvocation: (@Sendable (ToolInvocation) -> Void)?

    /// Journals every tool call of a run before it runs (G2), including
    /// calls a provider runs in its own session. Pass the same ledger to
    /// `HistoryMiddleware` so a run that ended mid-call is written back
    /// into the conversation, and a repeat of its calls is answered from
    /// the ledger instead of running twice. `nil` keeps no journal.
    public let toolCallLedger: (any ToolCallLedger)?

    /// Decides whether each tool call may run before it does (G3),
    /// including calls a provider runs in its own session. `nil` runs
    /// every call.
    public let toolGate: ToolGate?

    /// Where every tool call is recorded with its decision and outcome
    /// (G5), the calls the provider's own session runs included. `nil`
    /// keeps no audit.
    public let toolAudit: (any ToolAuditLog)?

    /// Checks on tool calls, tool results and requests (G7), such as
    /// `Guardrails.standard`. `nil` runs none.
    public let guardrails: Guardrails?

    /// Decides what fits in each provider call.
    ///
    /// `nil` preserves the historical behaviour exactly: the system
    /// prompt is prepended, every registered tool is sent, and history
    /// is bounded only by whatever middleware the caller wired. Opt in
    /// to get budgeting that can actually see the whole request —
    /// middleware cannot, since it runs before the system prompt is
    /// prepended and never observes tool definitions at all.
    public let contextAssembler: (any ContextAssembler)?

    /// Budget handed to `contextAssembler`. Ignored when no assembler
    /// is set.
    ///
    /// When an assembler is set and this is `nil`, the agent derives a
    /// budget from `provider.capabilities.effectiveContextTokens`.
    public let contextBudget: ContextBudget?

    /// How large tool results are digested before they join the
    /// conversation. See `ToolResultPolicy`.
    ///
    /// `nil` derives one when a `contextAssembler` is set, from the
    /// same budget the assembler uses, so a result enters state already
    /// at the size the assembler would cut it to, and the window,
    /// summary and history never see the raw payload. With no assembler
    /// there is no budget to derive from and results pass whole, as
    /// before. Pass `.unbounded` to opt out with an assembler set.
    public let toolResultPolicy: ToolResultPolicy?
}

extension AgentConfig {
    /// Look up a registered tool by name. Used by the agent loop when a
    /// `ToolCall` arrives from the provider.
    func tool(named name: String) -> AnyTool? {
        self.tools.first { $0.name == name }
    }
}
