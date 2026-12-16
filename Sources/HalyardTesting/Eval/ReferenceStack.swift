import Foundation
import Halyard

// MARK: - ReferenceStackConfiguration

/// The knobs of a chat harness built from Halyard's own middleware.
///
/// `avyraDefaults` mirrors how Avyra wires its chat today (middleware
/// order, window, summarization, recall, extraction, dedup, budget), so
/// a hypothesis measured against it says something about the shipping
/// app without needing the app. Variants change one knob at a time,
/// which is what makes an arm comparison mean anything.
public struct ReferenceStackConfiguration: Sendable {
    // MARK: Lifecycle

    public init(
        historyEnabled: Bool = true,
        summarization: Summarization? = nil,
        windowMaxTurns: Int? = nil,
        windowMaxTokens: Int? = nil,
        ragTopK: Int? = nil,
        ragMinimumScore: Float? = nil,
        factExtraction: Bool = false,
        dedupThreshold: Float? = 0.85,
        contextBudget: ContextBudget? = nil,
        toolResultPolicy: ToolResultPolicy? = nil,
        useAssembler: Bool = false,
        pinnedToolNames: Set<String> = [],
        unrankedFillLimit: Int? = nil,
        systemPrompt: String = "You are a helpful assistant.",
        runawayGuard: RunawayGuard? = nil,
        providerToolPath: ProviderToolPath = .direct,
        candidates: Set<CandidateFix> = []
    ) {
        self.historyEnabled = historyEnabled
        self.summarization = summarization
        self.windowMaxTurns = windowMaxTurns
        self.windowMaxTokens = windowMaxTokens
        self.ragTopK = ragTopK
        self.ragMinimumScore = ragMinimumScore
        self.factExtraction = factExtraction
        self.dedupThreshold = dedupThreshold
        self.contextBudget = contextBudget
        self.toolResultPolicy = toolResultPolicy
        self.useAssembler = useAssembler
        self.pinnedToolNames = pinnedToolNames
        self.unrankedFillLimit = unrankedFillLimit
        self.systemPrompt = systemPrompt
        self.runawayGuard = runawayGuard
        self.providerToolPath = providerToolPath
        self.candidates = candidates
    }

    // MARK: Public

    /// Proposed fixes to swap in for the shipped middleware; see
    /// `CandidateMiddleware.swift`.
    public enum CandidateFix: String, Sendable, Hashable {
        /// Extraction metadata reads the source message, not the
        /// final state (`CandidateExtractionMetadata.fromSource`).
        case sourceMessageMetadata
        /// One `HistorySummaryCache` held for the whole conversation and
        /// passed to the summarization middleware of every turn's agent
        /// (Avyra builds a fresh middleware, and so a fresh cache, per
        /// send).
        case sharedSummaryCache
        /// A `ToolCallLedger` journals every tool call before it runs,
        /// and history writes back the calls a killed run left open
        /// (G2). Avyra keeps none today.
        case toolCallLedger
        /// A `ToolGate` in `.auto` mode with one grant store for the
        /// whole conversation, asking the scripted user (the script's
        /// `approvals`) about every call that is not read-only (G3).
        /// Avyra's chat has no gate today.
        case toolGate
        /// A `ToolAuditLog` held for the whole conversation, so every
        /// call is kept with its decision and outcome (G5). Avyra keeps
        /// none today.
        case toolAudit
        /// `Guardrails.standard`: secrets and card numbers redacted both
        /// ways, tool output framed as untrusted, and a side-effecting
        /// call asks once a result read like instructions (G7). Avyra
        /// runs none today.
        case guardrails
        /// `TurnLimits.device`: eight model calls a turn, hidden ones
        /// included, 768 reply tokens a call and 1,536 a turn, 90 s
        /// (D1). Avyra sets none today, so it gets
        /// `TurnLimits.standard`.
        case turnLimits
        /// The agent reads each turn's scripted `conditions` and adapts
        /// with `DeviceAdaptation.standard` (D2): a 384-token reply cap
        /// when hot or in Low Power Mode, extraction left to one
        /// `FactExtractionBacklog` for the conversation when hot,
        /// refused when critical. Avyra reads none today.
        case deviceConditions
        /// One `TokenCalibration` for the conversation, learning from the
        /// input tokens the model reports, and the assembler counting
        /// with a `CalibratedTokenCounter` over it (A1). Avyra counts
        /// with the bare heuristic today.
        case tokenCalibration
        /// The model behind `TieredLLMProvider.withFallback`, as a
        /// Private Cloud Compute model with the on-device model behind
        /// it: a call the server can't serve (quota, rate limit,
        /// network, outage) goes to the fallback, which answers from
        /// tools the server already ran (A2). Both tiers play the
        /// script. Avyra has no server model today.
        case cloudFallback
        /// A `ModelRouter` picks each turn's model, when the script gives
        /// the app a server model (`serverModelWindow`): Private Cloud
        /// Compute when hot, in Low Power or when the conversation
        /// outgrows 4K, the device when offline (A3). A turn routed off
        /// device is built for the server's window, with the history
        /// window and summary trigger scaled to it. Avyra runs every turn
        /// on device today.
        case routing
        /// A `RepeatGuard` in front of the model: a reply that only
        /// repeats an earlier answer to another question, or echoes the
        /// question, is asked again before it shows (S17). Avyra has none
        /// today.
        case repeatGuard
        /// The memory gate replaces a stored fact when a new one gives the
        /// same person's single-valued attribute another value
        /// (`FactSupersession.standard`, F2). Avyra's gate only dedupes
        /// today, so a move is stored beside the old address.
        case factSupersession
    }

    public struct Summarization: Sendable {
        // MARK: Lifecycle

        /// - Parameter summarizer: Writes the summary; `nil` uses the
        ///   deterministic `ReferenceStack.summarize`. Device runs pass a
        ///   model summarizer, as Avyra's chat uses one (S17).
        public init(
            triggerAfterTurns: Int,
            keepRecentTurns: Int,
            summarizer: (@Sendable ([Message]) async throws -> String)? = nil
        ) {
            self.triggerAfterTurns = triggerAfterTurns
            self.keepRecentTurns = keepRecentTurns
            self.summarizer = summarizer
        }

        // MARK: Public

        public let triggerAfterTurns: Int
        public let keepRecentTurns: Int
        public let summarizer: (@Sendable ([Message]) async throws -> String)?
    }

    /// Avyra's chat as of avyra 8f41248: `AvyraSettings` defaults and
    /// `ChatScreen.makeMiddleware` / `contextBudget(for:)` for a
    /// 4,096-token on-device provider.
    public static let avyraDefaults = ReferenceStackConfiguration(
        summarization: Summarization(triggerAfterTurns: 8, keepRecentTurns: 4),
        windowMaxTurns: 16,
        windowMaxTokens: 4000,
        ragTopK: 4,
        factExtraction: true,
        contextBudget: ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6),
        useAssembler: true,
        unrankedFillLimit: 0,
        // FoundationModelsProvider's own default (S15b). On device the
        // provider applies it, so `agent(...)` leaves it out.
        runawayGuard: RunawayGuard(),
        // FoundationModelsProvider runs every session tool through
        // `ToolInvocationPipeline` (G1).
        providerToolPath: .pipeline
    )

    /// `avyraDefaults` with every candidate fix the eval measures on:
    /// the `avyra+fixes` arm.
    public static let avyraWithFixes = Self.avyraDefaults.with {
        $0.candidates = [
            .sourceMessageMetadata,
            .sharedSummaryCache,
            .toolCallLedger,
            .toolGate,
            .toolAudit,
            .guardrails,
            .turnLimits,
            .deviceConditions,
            .tokenCalibration,
            .cloudFallback,
            .routing,
            .repeatGuard,
            .factSupersession
        ]
        $0.ragMinimumScore = 0.3
    }

    /// History persistence and nothing else: the control arm. If a
    /// hypothesis fails here, suspect the eval before the harness.
    public static let bare = ReferenceStackConfiguration()

    public var historyEnabled: Bool
    public var summarization: Summarization?
    public var windowMaxTurns: Int?
    public var windowMaxTokens: Int?
    public var ragTopK: Int?
    public var ragMinimumScore: Float?
    public var factExtraction: Bool
    public var dedupThreshold: Float?
    public var contextBudget: ContextBudget?
    /// `AgentConfig.toolResultPolicy`; `nil` derives it from the
    /// budget when the assembler is on, as Avyra gets it.
    public var toolResultPolicy: ToolResultPolicy?
    public var useAssembler: Bool
    public var pinnedToolNames: Set<String>
    public var unrankedFillLimit: Int?
    /// `DefaultContextAssembler(ranksToolsThatFit:)`: rank tools even
    /// when all of them fit (E1).
    public var ranksToolsThatFit = false
    public var systemPrompt: String
    /// Guards the scripted model as `FoundationModelsProvider` guards
    /// the real one: a turn whose model call runs away is sent again,
    /// then sent with no tools. Applied by `system(...)` only; the
    /// device runner's provider guards itself.
    public var runawayGuard: RunawayGuard?
    /// How the scripted model runs its own tools in scripts with
    /// `providerRunsTools`. Applied by `system(...)` only.
    public var providerToolPath: ProviderToolPath
    public var candidates: Set<CandidateFix>
    /// Where `agent(...)` reads the device's conditions when the arm has
    /// `.deviceConditions` and the caller passes none: the device runner
    /// sets a fixed or the real reader here. `system(...)` reads each
    /// turn's scripted conditions instead.
    public var deviceConditions: (any DeviceConditionsReading)?

    /// A copy with some fields changed, for building variant arms.
    public func with(_ change: (inout Self) -> Void) -> Self {
        var copy = self
        change(&copy)
        return copy
    }
}

// MARK: - ReferenceStack

/// Builds conversation systems from a `ReferenceStackConfiguration`.
public enum ReferenceStack {
    // MARK: Public

    /// Prefix of the recalled-memory block, matching Avyra's.
    public static let memoryPrefix = "## What you know about the user (not about yourself)"

    /// About 300 tokens.
    public static let summaryCharacterLimit = 1200

    /// `AgentConfig`'s default per-call tool timeout.
    public static let defaultToolTimeout: Duration = .seconds(60)

    /// An arm for `HarnessEval`.
    public static func arm(
        _ label: String,
        _ configuration: ReferenceStackConfiguration,
        embedder: any Embedder = BagOfWordsEmbedder()
    ) -> HarnessArm {
        HarnessArm(label) { _ in
            Self.system(configuration, embedder: embedder)
        }
    }

    /// A fresh system: empty history, empty memory.
    public static func system(
        _ configuration: ReferenceStackConfiguration,
        embedder: any Embedder = BagOfWordsEmbedder()
    ) -> ConversationSystem {
        let stored = InMemoryChatHistory()
        // Writes are crash points; the runner reads the store directly.
        let history = CrashableChatHistory(stored)
        let ledger: (any ToolCallLedger)? = configuration.candidates.contains(.toolCallLedger)
            ? CrashableToolCallLedger(InMemoryToolCallLedger())
            : nil
        let summaryCache = HistorySummaryCache()
        let extractionBacklog = FactExtractionBacklog()
        let calibration = TokenCalibration()
        let cooldown = ProviderCooldown()
        // Held for the whole conversation, as an app holds it, so a
        // grant outlives the agent built for each send (G3c).
        let grants = InMemoryToolGrantStore()
        let audit = InMemoryToolAuditLog()
        let namespace = ["user"]
        let memory = DefaultMemoryStore(
            embedder: embedder,
            store: InMemoryVectorStore(dimensions: embedder.dimensions)
        )
        return ConversationSystem(history: stored, memory: memory, memoryNamespace: namespace) { environment in
            let routed = await Self.routed(
                configuration,
                model: Self.turnModel(configuration, environment: environment),
                environment: environment,
                history: stored,
                cooldown: cooldown
            )
            return Self.agent(
                routed.configuration,
                provider: routed.provider,
                deviceAdaptation: routed.adaptation,
                tools: environment.tools,
                threadId: environment.threadId,
                history: history,
                memory: memory,
                extractionBacklog: configuration.candidates.contains(.deviceConditions) ? extractionBacklog : nil,
                summaryCache: configuration.candidates.contains(.sharedSummaryCache)
                    ? summaryCache
                    : HistorySummaryCache(),
                toolTimeout: environment.script.toolTimeout ?? Self.defaultToolTimeout,
                toolCallLedger: ledger,
                toolGate: configuration.candidates.contains(.toolGate)
                    ? Self.scriptedGate(for: environment.script, grants: grants, probe: environment.probe)
                    : nil,
                toolAudit: configuration.candidates.contains(.toolAudit)
                    ? ProbedToolAuditLog(audit, probe: environment.probe)
                    : nil,
                guardrails: configuration.candidates.contains(.guardrails) ? .standard : nil,
                deviceConditions: configuration.candidates.contains(.deviceConditions)
                    ? environment.script.turns[environment.turnIndex].conditions.map(FixedDeviceConditions.init)
                    : nil,
                tokenCalibration: configuration.candidates.contains(.tokenCalibration) ? calibration : nil,
                probe: environment.probe
            )
        }
    }

    /// A gate that asks the scripted user through a
    /// `ToolApprovalCenter`, as an app's approval card does (G4). The
    /// user taps the script's `approvals` answer after
    /// `approvalLatency`, allows once when the tool is not listed, and
    /// never taps for `.noAnswer`, so the center's timeout ends the ask.
    public static func scriptedGate(
        for script: ConversationScript,
        grants: any ToolGrantStore,
        probe: ConversationProbe
    ) -> ToolGate {
        let approvals = script.approvals
        let latency = script.approvalLatency
        let center = ToolApprovalCenter(timeout: script.approvalTimeout)
        return ToolGate(mode: .auto, grants: grants) { request in
            probe.recordApprovalAsk(request.call.name, changedSinceGrant: request.changedSinceGrant)
            let answer = approvals[request.call.name] ?? .allowOnce
            if answer != .noAnswer {
                Task { await Self.tap(answer, on: request.call.id, in: center, after: latency) }
            }
            let result = await center.approver(request)
            probe.recordApprovalEnded(request.call.name)
            return result
        }
    }

    /// One turn's agent for any provider, wired exactly as `system`
    /// wires it for the scripted model.
    ///
    /// The on-device stress runner uses this with a real model, so the
    /// stack it measures for latency, memory and heat is the same one
    /// the deterministic tier measures for tokens.
    public static func agent( // swiftlint:disable:this function_parameter_count
        _ configuration: ReferenceStackConfiguration,
        provider: any LLMProvider,
        deviceAdaptation: DeviceAdaptation = .standard,
        tools: [AnyTool],
        threadId: String,
        history: any ChatHistory,
        memory: any MemoryStore,
        extractionBacklog: FactExtractionBacklog? = nil,
        summaryCache: HistorySummaryCache = HistorySummaryCache(),
        toolTimeout: Duration = Self.defaultToolTimeout,
        toolCallLedger: (any ToolCallLedger)? = nil,
        toolGate: ToolGate? = nil,
        toolAudit: (any ToolAuditLog)? = nil,
        guardrails: Guardrails? = nil,
        turnLimits: TurnLimits? = nil,
        deviceConditions: (any DeviceConditionsReading)? = nil,
        tokenCalibration: TokenCalibration? = nil,
        probe: ConversationProbe
    ) -> Agent {
        Agent(config: self.agentConfig(
            configuration,
            provider: provider,
            deviceAdaptation: deviceAdaptation,
            tools: tools,
            threadId: threadId,
            history: history,
            memory: memory,
            extractionBacklog: extractionBacklog,
            summaryCache: summaryCache,
            toolTimeout: toolTimeout,
            toolCallLedger: toolCallLedger,
            toolGate: toolGate,
            toolAudit: toolAudit,
            guardrails: guardrails,
            turnLimits: turnLimits,
            deviceConditions: deviceConditions,
            tokenCalibration: tokenCalibration,
            probe: probe
        ))
    }

    /// The configuration `agent(...)` runs: what a session's blueprint
    /// returns for the same turn (H1).
    public static func agentConfig( // swiftlint:disable:this function_parameter_count
        _ configuration: ReferenceStackConfiguration,
        provider: any LLMProvider,
        deviceAdaptation: DeviceAdaptation = .standard,
        tools: [AnyTool],
        threadId: String,
        history: any ChatHistory,
        memory: any MemoryStore,
        extractionBacklog: FactExtractionBacklog? = nil,
        summaryCache: HistorySummaryCache = HistorySummaryCache(),
        toolTimeout: Duration = Self.defaultToolTimeout,
        toolCallLedger: (any ToolCallLedger)? = nil,
        toolGate: ToolGate? = nil,
        toolAudit: (any ToolAuditLog)? = nil,
        guardrails: Guardrails? = nil,
        turnLimits: TurnLimits? = nil,
        deviceConditions: (any DeviceConditionsReading)? = nil,
        tokenCalibration: TokenCalibration? = nil,
        probe: ConversationProbe
    ) -> AgentConfig {
        let namespace = ["user"]
        let middleware = Self.middleware(
            configuration,
            history: history,
            toolCallLedger: toolCallLedger,
            memory: memory,
            namespace: namespace,
            summaryCache: summaryCache,
            extractionBacklog: extractionBacklog,
            probe: probe
        )
        let assembler: (any ContextAssembler)? =
            configuration.useAssembler
                ? DefaultContextAssembler(
                    tokenCounter: tokenCalibration
                        .map { CalibratedTokenCounter(calibration: $0) } ?? HeuristicTokenCounter(),
                    pinnedToolNames: configuration.pinnedToolNames,
                    unrankedFillLimit: configuration.unrankedFillLimit,
                    ranksToolsThatFit: configuration.ranksToolsThatFit,
                    memoryMessagePrefix: Self.memoryPrefix,
                    onAllocation: { probe.recordAllocation($0) }
                )
                : nil
        return AgentConfig(
            provider: provider,
            tools: tools,
            systemPrompt: configuration.systemPrompt,
            threadId: threadId,
            middleware: middleware,
            toolTimeout: toolTimeout,
            contextAssembler: assembler,
            contextBudget: configuration.contextBudget,
            toolResultPolicy: configuration.toolResultPolicy,
            onToolInvocation: { probe.recordToolInvocation($0) },
            toolCallLedger: toolCallLedger,
            toolGate: toolGate,
            toolAudit: toolAudit,
            guardrails: guardrails,
            // The candidate's limits unless the caller passes its own.
            turnLimits: turnLimits ?? (configuration.candidates.contains(.turnLimits) ? .device : .standard),
            deviceConditions: deviceConditions
                ?? (configuration.candidates.contains(.deviceConditions) ? configuration.deviceConditions : nil),
            deviceAdaptation: deviceAdaptation,
            tokenCalibration: tokenCalibration
        )
    }

    /// A summary that is deterministic and says what it covered.
    ///
    /// When it is extending a summary (the first message is the
    /// previous one), it carries the previous summary's coverage
    /// forward, the way a rolling summary should.
    ///
    /// Capped at `summaryCharacterLimit`, the way a model summarizer
    /// is capped by its output budget. Uncapped, a 1,000-turn chat
    /// would grow a 40 KB "summary" and the stress tier would measure
    /// the double instead of the harness. The scripted chats stay well
    /// under the cap, so their numbers are unaffected.
    public static func summarize(_ messages: [Message]) -> String {
        var covered = 0
        var users: [String] = []
        for message in messages {
            if message.role == .system, let previous = Self.parseSummary(message.textContent) {
                covered += previous.covered
                users += previous.users
            } else {
                covered += 1
                if message.role == .user {
                    users.append(String(message.textContent.prefix(40)))
                }
            }
        }
        let text = "Covered \(covered) messages. User said: " + users.joined(separator: "; ")
        return String(text.prefix(Self.summaryCharacterLimit))
    }

    // MARK: Internal

    /// One turn's stack, model and adaptation after routing (A3).
    struct RoutedTurn {
        let configuration: ReferenceStackConfiguration
        let provider: any LLMProvider
        let adaptation: DeviceAdaptation
    }

    /// The turn's stack and model under `.routing` (A3): with a server
    /// model in the script, a `ModelRouter` over the on-device window
    /// (4,096) and the server's picks the model from the turn's
    /// conditions and the whole conversation's size, and a turn routed
    /// off device gets its budget, history window and summary trigger
    /// scaled to the server's window. Otherwise `model` and
    /// `configuration` unchanged.
    static func routed(
        _ configuration: ReferenceStackConfiguration,
        model: any LLMProvider,
        environment: ConversationTurnEnvironment,
        history: any ChatHistory,
        cooldown: ProviderCooldown
    ) async -> RoutedTurn {
        guard configuration.candidates.contains(.routing),
              let serverWindow = environment.script.serverModelWindow else {
            return RoutedTurn(configuration: configuration, provider: model, adaptation: .standard)
        }
        let onDeviceWindow = configuration.contextBudget?.total ?? 4096
        let router = ModelRouter(
            onDevice: WindowedModel(model, window: onDeviceWindow, identifier: "eval.on-device"),
            privateCloud: WindowedModel(model, window: serverWindow, identifier: "eval.private-cloud"),
            cooldown: cooldown
        )
        let turn = environment.script.turns[environment.turnIndex]
        let earlier = await (try? history.messages(threadId: environment.threadId)) ?? []
        let tokens = router.promptTokens(
            [.system(configuration.systemPrompt)] + earlier + [.user(turn.user)],
            tools: environment.tools.map(\.definition)
        )
        let route = router.route(conditions: turn.conditions ?? .normal, promptTokens: tokens)
        environment.probe.recordRoute(route)
        guard !route.runsOnDevice else {
            return RoutedTurn(
                configuration: configuration,
                provider: route.provider,
                adaptation: route.adaptation(.standard)
            )
        }
        return RoutedTurn(
            configuration: Self.scaled(configuration, for: route, serverWindow: serverWindow),
            provider: route.provider,
            adaptation: route.adaptation(.standard)
        )
    }

    /// `configuration` for a turn routed off device (A3): its budget,
    /// history window and summary trigger scaled to the server's window.
    static func scaled(
        _ configuration: ReferenceStackConfiguration,
        for route: ModelRoute,
        serverWindow: Int
    ) -> ReferenceStackConfiguration {
        let onDeviceWindow = configuration.contextBudget?.total ?? 4096
        let scale = max(1, serverWindow / max(1, onDeviceWindow))
        return configuration.with { stack in
            stack.contextBudget = stack.contextBudget.map(route.budget(from:))
            stack.windowMaxTurns = stack.windowMaxTurns.map { $0 * scale }
            stack.windowMaxTokens = stack.windowMaxTokens.map { $0 * scale }
            stack.summarization = stack.summarization.map { summary in
                ReferenceStackConfiguration.Summarization(
                    triggerAfterTurns: summary.triggerAfterTurns * scale,
                    keepRecentTurns: summary.keepRecentTurns * scale,
                    summarizer: summary.summarizer
                )
            }
        }
    }

    /// The scripted model as the stack runs it: running its own tools
    /// when the script says so, killable, behind the runaway guard, and
    /// behind a fallback to itself under `.cloudFallback` (A2).
    static func turnModel(
        _ configuration: ReferenceStackConfiguration,
        environment: ConversationTurnEnvironment
    ) -> any LLMProvider {
        let scripted: any LLMProvider = environment.script.providerRunsTools
            ? ProviderRunsToolsModel(
                environment.model,
                tools: environment.tools,
                path: configuration.providerToolPath,
                toolTimeout: environment.script.toolTimeout ?? Self.defaultToolTimeout,
                onInvocation: { environment.probe.recordToolInvocation($0) }
            )
            : environment.model
        let model = CrashableProvider(scripted)
        let guarded: any LLMProvider = configuration.runawayGuard
            .map { RunawayGuardedProvider(model, guard: $0) } ?? model
        let tiered: any LLMProvider = configuration.candidates.contains(.cloudFallback)
            ? TieredLLMProvider.withFallback(primary: guarded, fallback: guarded)
            : guarded
        return configuration.candidates.contains(.repeatGuard) ? RepeatGuardedProvider(tiered) : tiered
    }

    // MARK: Private

    /// The scripted user taps `answer` on the card for `callId` once it
    /// shows.
    private static func tap(
        _ answer: ToolApproval,
        on callId: String,
        in center: ToolApprovalCenter,
        after latency: Duration
    ) async {
        try? await Task.sleep(for: latency)
        for _ in 0..<1000 {
            if let card = await center.pending.first(where: { $0.request.call.id == callId }) {
                await center.answer(card.id, with: answer)
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Reads back what `summarize` wrote.
    private static func parseSummary(_ text: String) -> (covered: Int, users: [String])? {
        let body = text.split(separator: "\n", maxSplits: 1).last.map(String.init) ?? text
        guard body.hasPrefix("Covered "),
              let said = body.range(of: " messages. User said: "),
              let covered = Int(body[body.index(body.startIndex, offsetBy: 8)..<said.lowerBound]) else {
            return nil
        }
        let users = body[said.upperBound...].components(separatedBy: "; ").filter { !$0.isEmpty }
        return (covered, users)
    }

    /// Same order as Avyra's `ChatScreen.makeMiddleware`.
    private static func middleware( // swiftlint:disable:this function_parameter_count
        _ configuration: ReferenceStackConfiguration,
        history: any ChatHistory,
        toolCallLedger: (any ToolCallLedger)?,
        memory: any MemoryStore,
        namespace: [String],
        summaryCache: HistorySummaryCache,
        extractionBacklog: FactExtractionBacklog?,
        probe: ConversationProbe
    ) -> [any AgentMiddleware] {
        var middleware: [any AgentMiddleware] = []
        if configuration.historyEnabled {
            middleware.append(HistoryMiddleware(history: history, toolCallLedger: toolCallLedger))
        }
        if let summarization = configuration.summarization {
            middleware.append(HistorySummarizationMiddleware(
                triggerAfterTurns: summarization.triggerAfterTurns,
                keepRecentTurns: summarization.keepRecentTurns,
                cache: summaryCache,
                summarizer: Self.summarizer(summarization, probe: probe)
            ))
        }
        if configuration.windowMaxTurns != nil || configuration.windowMaxTokens != nil {
            middleware.append(HistoryWindowMiddleware(
                maxTurns: configuration.windowMaxTurns,
                maxTokens: configuration.windowMaxTokens
            ))
        }
        if let topK = configuration.ragTopK {
            middleware.append(RAGMiddleware(
                memoryStore: memory,
                namespace: namespace,
                topK: topK,
                minimumScore: configuration.ragMinimumScore,
                instructionPrefix: Self.memoryPrefix,
                onRecall: { probe.recordRecall($0) }
            ))
        }
        if configuration.factExtraction {
            let gate = ValidatingMemoryGate(
                store: memory,
                namespace: namespace,
                dedupThreshold: configuration.dedupThreshold,
                normalize: { fact, _ in
                    // Identity: Avyra's validator is a model call, so
                    // it is counted as one, but its rewriting is not
                    // reproduced.
                    probe.recordAuxiliaryCall("normalize")
                    return fact
                },
                supersession: configuration.candidates.contains(.factSupersession) ? .standard : nil
            )
            let extractor = probe.counting("extract") { (message: Message) in
                PatternFactExtractor.extract(message.textContent)
            }
            if configuration.candidates.contains(.sourceMessageMetadata) {
                middleware.append(FactExtractionMiddleware(
                    gate: probe.gate(wrapping: gate),
                    extractor: extractor,
                    extraMetadata: CandidateExtractionMetadata.fromSource,
                    backlog: extractionBacklog
                ))
            } else {
                middleware.append(FactExtractionMiddleware(
                    gate: probe.gate(wrapping: gate),
                    extractor: extractor,
                    extraMetadata: CandidateExtractionMetadata.fromState,
                    backlog: extractionBacklog
                ))
            }
        }
        return middleware
    }
}

// MARK: - ProbedToolAuditLog

/// An audit log that also shows each row to the turn's probe (G5).
struct ProbedToolAuditLog: ToolAuditLog {
    // MARK: Lifecycle

    init(_ inner: any ToolAuditLog, probe: ConversationProbe) {
        self.inner = inner
        self.probe = probe
    }

    // MARK: Internal

    func append(_ record: ToolAuditRecord) async throws {
        try await self.inner.append(record)
        self.probe.recordAudit(record)
    }

    func records(threadId: String) async throws -> [ToolAuditRecord] {
        try await self.inner.records(threadId: threadId)
    }

    // MARK: Private

    private let inner: any ToolAuditLog
    private let probe: ConversationProbe
}

extension ReferenceStack {
    /// The stack's summarizer, counted: the configuration's own, or the
    /// deterministic `summarize`.
    static func summarizer(
        _ summarization: ReferenceStackConfiguration.Summarization,
        probe: ConversationProbe
    ) -> @Sendable ([Message]) async throws -> String {
        probe.counting("summarize") { messages in
            if let summarizer = summarization.summarizer {
                return try await summarizer(messages)
            }
            return Self.summarize(messages)
        }
    }
}
