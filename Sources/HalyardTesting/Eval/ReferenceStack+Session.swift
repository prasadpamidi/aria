import Foundation
import Halyard

// MARK: - ReferenceStack + Session

extension ReferenceStack {
    /// An arm whose conversation runs on one long-lived `Session` (H1).
    public static func sessionArm(
        _ label: String,
        _ configuration: ReferenceStackConfiguration,
        embedder: any Embedder = BagOfWordsEmbedder()
    ) -> HarnessArm {
        HarnessArm(label) { _ in
            Self.sessionSystem(configuration, embedder: embedder)
        }
    }

    /// The same stack as `system(...)`, run on one `Session` for the
    /// whole script instead of an agent built per send (H1).
    ///
    /// The session holds the history, ledger, grants, audit, calibration,
    /// cooldown and extraction backlog, and its blueprint builds each
    /// turn with `agentConfig(...)`, so a verdict that differs from
    /// `system(...)`'s is the session's doing. One difference is meant:
    /// the summary cache is always the session's, whether or not the arm
    /// has `.sharedSummaryCache`, because keeping it is what a session
    /// is for (R6).
    ///
    /// Each turn sets the session's tools to the script's, and its model
    /// to the turn's scripted model; with `.routing` the session's own
    /// router picks between the two windows of that model.
    public static func sessionSystem(
        _ configuration: ReferenceStackConfiguration,
        embedder: any Embedder = BagOfWordsEmbedder()
    ) -> ConversationSystem {
        let stored = InMemoryChatHistory()
        let memory = DefaultMemoryStore(
            embedder: embedder,
            store: InMemoryVectorStore(dimensions: embedder.dimensions)
        )
        let current = CurrentTurn()
        let holder = SessionHolder()
        return ConversationSystem(history: stored, memory: memory, memoryNamespace: ["user"]) { environment, user in
            current.set(environment, model: Self.turnModel(configuration, environment: environment))
            let session = await holder.session {
                Self.makeSession(
                    configuration,
                    parts: Self.sessionParts(configuration, threadId: environment.threadId, history: stored),
                    memory: memory,
                    current: current
                )
            }
            await session.setTools(environment.tools)
            return session.send(.user(user))
        }
    }

    // MARK: Private

    private static func sessionParts(
        _ configuration: ReferenceStackConfiguration,
        threadId: String,
        history: InMemoryChatHistory
    ) -> SessionParts {
        SessionParts(
            threadId: threadId,
            // Writes are crash points; the runner reads the store directly.
            history: CrashableChatHistory(history),
            toolCallLedger: configuration.candidates.contains(.toolCallLedger)
                ? CrashableToolCallLedger(InMemoryToolCallLedger())
                : nil,
            audit: InMemoryToolAuditLog(),
            calibration: TokenCalibration()
        )
    }

    private static func makeSession(
        _ configuration: ReferenceStackConfiguration,
        parts: SessionParts,
        memory: any MemoryStore,
        current: CurrentTurn
    ) -> Session {
        let model = CurrentTurnModel(current)
        let environment = current.environment
        var router: ModelRouter?
        if configuration.candidates.contains(.routing), let serverWindow = environment.script.serverModelWindow {
            router = ModelRouter(
                onDevice: WindowedModel(
                    model,
                    window: configuration.contextBudget?.total ?? 4096,
                    identifier: "eval.on-device"
                ),
                privateCloud: WindowedModel(model, window: serverWindow, identifier: "eval.private-cloud"),
                cooldown: parts.cooldown
            )
        }
        return Session(
            parts: parts,
            provider: model,
            deviceConditions: ScriptedConditions(current),
            router: router,
            blueprint: SessionBlueprint(systemPrompt: configuration.systemPrompt) { turn in
                Self.turnConfig(configuration, turn: turn, memory: memory, environment: current.environment)
            }
        )
    }

    /// What `system(...)` builds for the turn, from the session's parts.
    private static func turnConfig(
        _ configuration: ReferenceStackConfiguration,
        turn: SessionTurn,
        memory: any MemoryStore,
        environment: ConversationTurnEnvironment
    ) -> AgentConfig {
        let parts = turn.parts
        let script = environment.script
        let candidates = configuration.candidates
        var stack = configuration
        if let route = turn.route {
            environment.probe.recordRoute(route)
            if !route.runsOnDevice, let serverWindow = script.serverModelWindow {
                stack = Self.scaled(configuration, for: route, serverWindow: serverWindow)
            }
        }
        return Self.agentConfig(
            stack,
            provider: turn.provider,
            deviceAdaptation: turn.route?.adaptation(.standard) ?? .standard,
            tools: turn.tools,
            threadId: parts.threadId,
            history: parts.history,
            memory: memory,
            extractionBacklog: candidates.contains(.deviceConditions) ? parts.extractionBacklog : nil,
            summaryCache: parts.summaryCache,
            toolTimeout: script.toolTimeout ?? Self.defaultToolTimeout,
            toolCallLedger: parts.toolCallLedger,
            toolGate: candidates.contains(.toolGate)
                ? Self.scriptedGate(for: script, grants: parts.grants, probe: environment.probe)
                : nil,
            toolAudit: candidates.contains(.toolAudit)
                ? parts.audit.map { ProbedToolAuditLog($0, probe: environment.probe) }
                : nil,
            guardrails: candidates.contains(.guardrails) ? .standard : nil,
            // The script's own conditions, as `system(...)` gives them:
            // none on a turn that scripts none.
            deviceConditions: candidates.contains(.deviceConditions)
                ? script.turns[environment.turnIndex].conditions.map(FixedDeviceConditions.init)
                : nil,
            tokenCalibration: candidates.contains(.tokenCalibration) ? parts.calibration : nil,
            probe: environment.probe
        )
    }
}

// MARK: - CurrentTurn

/// The turn the session is about to run: its environment and model.
private final class CurrentTurn: @unchecked Sendable {
    // MARK: Internal

    var environment: ConversationTurnEnvironment {
        self.lock.withLock {
            guard let value = self.value else {
                preconditionFailure("A session turn ran before the runner set it")
            }
            return value.environment
        }
    }

    var model: any LLMProvider {
        self.lock.withLock {
            guard let value = self.value else {
                preconditionFailure("A session turn ran before the runner set it")
            }
            return value.model
        }
    }

    func set(_ environment: ConversationTurnEnvironment, model: any LLMProvider) {
        self.lock.withLock { self.value = (environment, model) }
    }

    // MARK: Private

    private let lock = NSLock()
    private var value: (environment: ConversationTurnEnvironment, model: any LLMProvider)?
}

// MARK: - CurrentTurnModel

/// The session's one model: whichever the current turn scripts.
private struct CurrentTurnModel: LLMProvider {
    // MARK: Lifecycle

    init(_ current: CurrentTurn) {
        self.current = current
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.current.model.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        self.current.model.stream(messages: messages, tools: tools, options: options)
    }

    // MARK: Private

    private let current: CurrentTurn
}

// MARK: - ScriptedConditions

/// The current turn's scripted conditions, `.normal` when it scripts
/// none, for the session's router.
private struct ScriptedConditions: DeviceConditionsReading {
    // MARK: Lifecycle

    init(_ current: CurrentTurn) {
        self.current = current
    }

    // MARK: Internal

    func read() async -> DeviceConditions {
        let environment = self.current.environment
        return environment.script.turns[environment.turnIndex].conditions ?? .normal
    }

    // MARK: Private

    private let current: CurrentTurn
}

// MARK: - SessionHolder

/// Builds the script's session on its first turn, once the thread is
/// known.
private actor SessionHolder {
    // MARK: Internal

    func session(_ make: @Sendable () -> Session) -> Session {
        if let existing = self.existing {
            return existing
        }
        let made = make()
        self.existing = made
        return made
    }

    // MARK: Private

    private var existing: Session?
}
