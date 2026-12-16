import Foundation
import Halyard
import Logging
import WorkflowKit

#if canImport(FoundationModels)
    import FoundationModels
    import HalyardApple

    // MARK: - AgentRuntime

    /// Process-wide host for the agent stack — the agent analog of
    /// `WorkflowRuntime`, but reusable across apps. Bridges a compiled
    /// `Halyard.Agent`'s `AgentEvent` stream into the app-level
    /// `AgentRunEvent` stream, handling approval parking, checkpoint
    /// events, and run-record lifecycle.
    ///
    /// App-agnostic: the host injects provider routing + extra tool
    /// sources at `boot`. `@available(iOS 26)` + `FoundationModels`
    /// because the agent tool surface routes through FoundationModels;
    /// the models + stores in AgentKit stay usable without it.
    @available(iOS 26.0, macOS 26.0, *)
    @MainActor
    public final class AgentRuntime {
        // MARK: Lifecycle

        private init(
            store: AgentStore,
            runStore: AgentRunStore,
            compiler: AgentCompiler,
            harness: Harness
        ) {
            self.store = store
            self.runStore = runStore
            self.compiler = compiler
            self.harness = harness
        }

        // MARK: Public

        public private(set) static var shared: AgentRuntime?

        public let store: AgentStore
        public let runStore: AgentRunStore

        /// One session per thread (H1). Every run on a thread goes
        /// through its session: runs on the same thread queue instead of
        /// interleaving their history, and share its ledger, audit and
        /// calibration. A host that also chats on these threads can ask
        /// for the same session here.
        public let harness: Harness

        /// Install the runtime. Idempotent. Seeding default agents is
        /// the host's responsibility (call before `boot`).
        ///
        /// - Parameters:
        ///   - chatHistory / checkpointer: from the host's Halyard storage
        ///     (e.g. HalyardApple's `GRDBStorage`).
        ///   - broker: the host's `CapabilityBroker` (agents call
        ///     first-party, so they bypass grants).
        ///   - extraTools: host MCP / workflow / plugin / skill-load tools.
        ///   - toolGate: the gate each run's tool calls answer to (G4);
        ///     none by default.
        ///   - makeProvider: host LLM routing (or
        ///     `AgentProviders.foundationModelsOnly`).
        ///   - sessionParts: the long-lived parts of a thread's session
        ///     (H1): pass the host's persistent ledger, audit, grants and
        ///     calibration. Default: the thread's history and nothing else.
        public static func boot(
            store: AgentStore,
            runStore: AgentRunStore,
            chatHistory: any ChatHistory,
            checkpointer: any Checkpointer,
            broker: CapabilityBroker,
            skillProvider: SkillProvider?,
            extraTools: @escaping AgentExtraToolsProvider,
            extraMiddleware: @escaping AgentExtraMiddlewareProvider = { _ in [] },
            toolGate: @escaping AgentToolGateProvider = { _, _ in nil },
            sessionParts: (@Sendable (_ threadId: String) -> SessionParts)? = nil,
            makeProvider: @escaping AgentProviderFactory
        ) {
            guard self.shared == nil else {
                // Second `boot` calls are a no-op rather than a
                // crash — but they're also almost always a bug
                // (host trying to re-wire stores at runtime,
                // tests forgetting to reset, etc). Log so the
                // silent-ignore doesn't hide a wiring mistake.
                self.logger.warning(
                    "AgentRuntime.boot called after first boot — ignored. First-boot wiring still in effect."
                )
                return
            }
            let compiler = AgentCompiler(
                broker: broker,
                skillProvider: skillProvider,
                checkpointer: checkpointer,
                runStore: runStore,
                extraTools: extraTools,
                extraMiddleware: extraMiddleware,
                makeToolGate: toolGate,
                makeProvider: makeProvider
            )
            let makeParts = sessionParts ?? { threadId in SessionParts(threadId: threadId, history: chatHistory) }
            self.shared = AgentRuntime(
                store: store,
                runStore: runStore,
                compiler: compiler,
                harness: Harness { threadId in
                    // Each run brings its own blueprint (`send(_:using:)`);
                    // this one is only for a host that sends on the
                    // session directly without one.
                    Session(
                        parts: makeParts(threadId),
                        provider: FoundationModelsProvider(),
                        blueprint: .standard(StandardSessionOptions())
                    )
                }
            )
            // Sweep runs the previous process left mid-flight. A run in
            // `.running` after process restart is by definition orphaned
            // — the agent loop only lives in-memory. Mark it `.failed`
            // so the Active Runs list, Live Activity, and any UI showing
            // run state agree about reality.
            Self.recoverOrphanedRuns(runStore: runStore)
        }

        /// Mark any run still in `.running` as `.failed` — invoked at
        /// boot to clear ghost runs from a previous process. Safe to
        /// call multiple times; the predicate filters to runs that need
        /// fixing.
        public static func recoverOrphanedRuns(runStore: AgentRunStore) {
            guard let runs = try? runStore.list() else {
                return
            }
            for run in runs where run.status == .running {
                Self.logger.info("boot.sweep orphaned runID=\(run.id) — marking failed")
                _ = try? runStore.update(id: run.id) { row in
                    row.status = .failed
                    if (row.outputSummary ?? "").isEmpty {
                        row.outputSummary = "Interrupted — the app restarted before this run finished."
                    }
                }
            }
        }

        /// Launch a fresh run of `agentID`.
        public func runStreaming(
            agentID: UUID,
            input: String,
            attended: Bool,
            threadId: String? = nil
        ) -> AsyncThrowingStream<AgentRunEvent, any Error> {
            Self.logger.info(
                "runStreaming agentID=\(agentID) input=\"\(input)\" attended=\(attended) threadId=\(threadId ?? "(new)")"
            )
            return AsyncThrowingStream { continuation in
                let task = Task { @MainActor in
                    do {
                        guard let definition = try self.store.load(id: agentID) else {
                            throw AgentRuntimeError.agentNotFound(agentID)
                        }
                        Self.logger.debug(
                            "runStreaming loaded definition name=\(definition.name) policy=\(definition.approvalPolicy)"
                        )
                        let record = try self.runStore.create(
                            agentID: agentID,
                            inputSummary: input,
                            threadId: threadId
                        )
                        Self.logger.info(
                            "runStreaming created runID=\(record.id) threadId=\(record.threadId)"
                        )
                        continuation.yield(.runStarted(runID: record.id))
                        let sink = AgentApprovalSink()
                        let events = await self.send(
                            .message(.user(input)),
                            on: record.threadId,
                            run: AgentRunSetup(
                                definition: definition,
                                runID: record.id,
                                recorder: SessionRecorder(),
                                attended: attended,
                                approvalSink: sink,
                                onCheckpoint: { checkpointID, step in
                                    continuation.yield(.checkpointSaved(checkpointID: checkpointID, step: step))
                                }
                            )
                        )
                        try await self.drive(
                            events: events,
                            runID: record.id,
                            sink: sink,
                            isPostApprove: false,
                            continuation: continuation
                        )
                    } catch {
                        continuation.yield(.failed(Self.describe(error)))
                        continuation.finish()
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        /// Resume a paused / awaiting-approval run. History replay (via
        /// `HistoryMiddleware` on the same `threadId`) rehydrates the
        /// conversation; a continuation nudge re-enters the loop.
        ///
        /// Contract: when resolving an approval, the host executes the
        /// proposed side effect first, then calls this with
        /// `approval: .approve`.
        public func resumeStreaming(
            runID: UUID,
            approval: ApprovalResolution? = nil
        ) -> AsyncThrowingStream<AgentRunEvent, any Error> {
            Self.logger.info(
                "resumeStreaming runID=\(runID) approval=\(approval.map(String.init(describing:)) ?? "nil")"
            )
            return AsyncThrowingStream { continuation in
                let task = Task { @MainActor in
                    do {
                        guard let record = try self.runStore.load(id: runID) else {
                            throw AgentRuntimeError.runNotFound(runID)
                        }
                        guard let definition = try self.store.load(id: record.agentID) else {
                            throw AgentRuntimeError.agentNotFound(record.agentID)
                        }
                        let nudge = Self.resumeNudge(record: record, approval: approval)
                        Self.logger.debug(
                            "resumeStreaming nudge=\"\(nudge)\" status=\(record.status) pendingKind=\(record.pendingProposal?.kind ?? "nil")"
                        )
                        continuation.yield(.runStarted(runID: record.id))
                        _ = try? self.runStore.update(id: runID) { row in
                            row.status = .running
                            row.pendingProposal = nil
                        }
                        let sink = AgentApprovalSink()
                        let setup = AgentRunSetup(
                            definition: definition,
                            runID: record.id,
                            recorder: SessionRecorder(),
                            attended: true,
                            approvalSink: sink,
                            onCheckpoint: { checkpointID, step in
                                continuation.yield(.checkpointSaved(checkpointID: checkpointID, step: step))
                            }
                        )
                        // A `.approve`/`.edit` resume means the host
                        // already executed the side effect — the loop
                        // is just generating a wrap-up message at this
                        // point. Flag that so a guardrail trip or
                        // similar generative hiccup doesn't downgrade
                        // a successful action into a "Run failed".
                        let isPostApprove = approval.map { approval in
                            switch approval {
                            case .approve, .edit: true
                            case .reject: false
                            }
                        } ?? false
                        try await self.drive(
                            events: self.send(.message(.user(nudge)), on: record.threadId, run: setup),
                            runID: record.id,
                            sink: sink,
                            isPostApprove: isPostApprove,
                            continuation: continuation
                        )
                    } catch {
                        continuation.yield(.failed(Self.describe(error)))
                        continuation.finish()
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        // MARK: Private

        /// `swift-log` Logger — replaces the old `print("[AGENT] ...")`
        /// debug spam that polluted production stdout. The label
        /// matches Halyard's `com.halyard.<target>.<role>` namespace
        /// so hosts can selectively quiet AgentKit logs via
        /// `LoggingSystem.bootstrap` without touching workflow /
        /// core / chat logs.
        ///
        /// `nonisolated(unsafe)` because `Logger` is value-typed and
        /// internally thread-safe (writes go through the configured
        /// `LogHandler`); but Swift 6 strict concurrency flags a
        /// static let unless we say so.
        private static nonisolated(unsafe) let logger = Logger(label: "com.halyard.agentkit.runtime")

        private let compiler: AgentCompiler

        /// Friendly error text for `.failed` events + `outputSummary`.
        /// `AgentError` doesn't conform to `LocalizedError`, so the
        /// default `error.localizedDescription` collapses to
        /// "Halyard.AgentError error 0". Unwrap to surface the real
        /// reason (provider failure detail, tool name + cause, etc.).
        private static func describe(_ error: any Error) -> String {
            guard let agentError = error as? AgentError else {
                return error.localizedDescription
            }
            switch agentError {
            case let .providerRejected(failure):
                if let underlying = failure.underlying {
                    return "Provider rejected (\(failure.kind.rawValue)): \(Self.condense(underlying.message))"
                }
                return "Provider rejected (\(failure.kind.rawValue)): \(failure.message)"
            case let .providerFailed(message, underlying):
                if let underlying {
                    return "Provider failed: \(message) — \(Self.condense(underlying.message))"
                }
                return "Provider failed: \(message)"
            case let .toolNotFound(name):
                return "Tool not found: \(name)"
            case let .toolExecutionFailed(toolName, underlying):
                return "Tool \(toolName) failed: \(Self.condense(underlying.message))"
            case let .maxStepsReached(steps):
                return "Reached max steps (\(steps))"
            case let .invalidToolArguments(toolName, reason):
                return "Bad arguments for \(toolName): \(reason)"
            case .cancelled:
                return "Cancelled."
            case let .timeout(duration):
                return "Timed out after \(duration)"
            case let .malformedProviderEvent(detail):
                return "Malformed provider event: \(detail)"
            case let .configurationInvalid(detail):
                return "Configuration error: \(detail)"
            }
        }

        /// NSError descriptions cascade verbosely with " UserInfo={…}"
        /// dumps that aren't useful in the UI. Keep just the head (the
        /// localized cause), cap length, and tack on a known-issue
        /// hint when we recognize a common cause so users understand
        /// what to try next.
        private static func condense(_ message: String) -> String {
            let head = message.components(separatedBy: " UserInfo=").first ?? message
            let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = trimmed.count <= 220
                ? trimmed
                : String(trimmed.prefix(220)) + "…"
            if let hint = Self.knownIssueHint(in: message) {
                return summary + "\n\n" + hint
            }
            return summary
        }

        /// Map known SDK-side noise to a one-line "what to try" hint.
        /// The most common one today is FoundationModels' on-device
        /// safety classifier failing to decode `thoughtContents` on
        /// some iOS 26 simulator runtimes — the underlying NSError
        /// surfaces "SensitiveContentAnalysisML". Usually transient.
        private static func knownIssueHint(in message: String) -> String? {
            if message.contains("SensitiveContentAnalysisML") || message.contains("thoughtContents") {
                return "Apple's on-device safety classifier hiccuped — usually transient. Tap Try again, or pick a server LLM for this agent."
            }
            return nil
        }

        private static func resumeNudge(
            record: AgentRunRecord,
            approval: ApprovalResolution?
        ) -> String {
            guard let approval, let proposal = record.pendingProposal else {
                return "Continue."
            }
            switch approval {
            case .approve, .edit:
                // Constrained nudge — the open-ended "Continue or
                // finish" let the model re-narrate the entire plan
                // it already proposed pre-approval (it had nothing
                // new to say, so it just repeated itself). Forcing
                // a short acknowledgment + STOP gives a clean
                // single confirmation line in the UI.
                return """
                The user approved your proposed action "\(proposal.title)" and the app already carried it out.
                Reply with ONE short confirmation sentence (e.g. "Done — scheduled 4 reminders.") and STOP.
                Do NOT re-describe the plan, do NOT re-list the items, do NOT call any more tools.
                """
            case .reject:
                return """
                The user rejected your proposed action "\(proposal.title)".
                Acknowledge in ONE short sentence (e.g. "Understood — not scheduling those.") and STOP.
                Do NOT attempt the action again.
                """
            }
        }

        /// Send `input` on the thread's session, with the run's own
        /// blueprint for the turn.
        private func send(
            _ input: AgentInput,
            on threadId: String,
            run: AgentRunSetup
        ) async -> AsyncThrowingStream<AgentEvent, any Error> {
            let compiler = self.compiler
            let session = await self.harness.session(threadId: threadId)
            return session.send(input, using: SessionBlueprint { turn in
                await MainActor.run { compiler.config(run, turn: turn) }
            })
        }

        private func drive(
            events: AsyncThrowingStream<AgentEvent, any Error>,
            runID: UUID,
            sink: AgentApprovalSink,
            isPostApprove: Bool,
            continuation: AsyncThrowingStream<AgentRunEvent, any Error>.Continuation
        ) async throws {
            Self.logger.debug("drive START runID=\(runID) isPostApprove=\(isPostApprove)")
            var output = ""
            var finishReason: FinishReason = .endTurn
            do {
                for try await event in events {
                    switch event {
                    case .userMessageReceived:
                        Self.logger.trace("event userMessageReceived")
                    case let .stepStart(index):
                        Self.logger.trace("event stepStart index=\(index)")
                        continuation.yield(.stepStart(index))
                    case .assistantStart:
                        Self.logger.trace("event assistantStart")
                        continuation.yield(.assistantStart)
                    case let .textDelta(delta):
                        output += delta
                        continuation.yield(.textDelta(delta))
                    case let .toolCallRequested(call):
                        Self.logger.debug(
                            "event toolCallRequested name=\(call.name) id=\(call.id) args=\(call.arguments)"
                        )
                        continuation.yield(.toolCallRequested(call))
                    case let .toolExecutionStart(callId):
                        Self.logger.trace("event toolExecutionStart callId=\(callId)")
                        continuation.yield(.toolExecutionStart(callId: callId))
                    case let .toolExecutionEnd(callId, result):
                        Self.logger.debug(
                            "event toolExecutionEnd callId=\(callId) isError=\(result.isError) output=\(result.output)"
                        )
                        continuation.yield(.toolExecutionEnd(callId: callId, result: result))
                    case let .stepEnd(index):
                        Self.logger.trace("event stepEnd index=\(index) sinkHasProposal=\(sink.proposal != nil)")
                        continuation.yield(.stepEnd(index))
                    case let .finish(reason):
                        Self.logger.debug("event finish reason=\(reason)")
                        finishReason = reason
                    case let .error(error):
                        Self.logger.error("event error \(error)")
                        throw error
                    }
                }
            } catch {
                // Cancellation has different semantics from a
                // genuine model / tool failure. The consumer
                // has already torn down the AsyncThrowingStream
                // (the `task.cancel()` in `onTermination` is what
                // typically caused this), so yielding `.failed`
                // would land on a dead continuation. Boot-time
                // `recoverOrphanedRuns` will clean up any
                // record still stuck in `.running` next launch.
                if error is CancellationError {
                    Self.logger.info("drive CANCELLED runID=\(runID) — leaving rescue paths untouched")
                    return
                }
                // Sink-first: if a proposal was already recorded
                // before the stream errored (e.g. FoundationModels
                // guardrail trips on the post-propose wrap-up text),
                // the agentic contract is satisfied — the model
                // made its call. Honor the proposal rather than
                // waste it on a generative hiccup. Without this,
                // the user sees "Run failed" with no way to approve
                // a perfectly good proposal that was already in the
                // sink.
                let hasProposal = sink.proposal != nil
                Self.logger.warning(
                    "drive CAUGHT error=\(Self.describe(error)) hasProposal=\(hasProposal)"
                )
                if let proposal = sink.proposal {
                    Self.logger.info("drive RESCUE proposal-after-error kind=\(proposal.kind)")
                    _ = try? self.runStore.update(id: runID) { row in
                        row.status = .awaitingApproval
                        row.pendingProposal = proposal
                    }
                    continuation.yield(.awaitingApproval(proposal))
                    continuation.finish()
                    return
                }
                // Post-approve rescue: when the resume after `.approve`
                // / `.edit` errors out, the host already executed the
                // side effect — only the cosmetic wrap-up text failed.
                // Treat as success rather than failure so the user
                // doesn't see "Run failed" for an action that actually
                // landed.
                if isPostApprove {
                    Self.logger.info("drive RESCUE post-approve generative error swallowed")
                    _ = try? self.runStore.update(id: runID) { row in
                        row.status = .completed
                        if (row.outputSummary ?? "").isEmpty {
                            row.outputSummary = "Action carried out."
                        }
                    }
                    continuation.yield(.finished(reason: .endTurn, output: "Done."))
                    continuation.finish()
                    return
                }
                _ = try? self.runStore.update(id: runID) { row in
                    row.status = .failed
                    row.outputSummary = Self.describe(error)
                }
                continuation.yield(.failed(Self.describe(error)))
                continuation.finish()
                return
            }
            Self.logger.debug(
                "drive stream-end finishReason=\(finishReason) sinkHasProposal=\(sink.proposal != nil) outputLen=\(output.count)"
            )
            if let proposal = sink.proposal {
                Self.logger.info("drive PARK awaitingApproval kind=\(proposal.kind)")
                _ = try? self.runStore.update(id: runID) { row in
                    row.status = .awaitingApproval
                    row.pendingProposal = proposal
                }
                continuation.yield(.awaitingApproval(proposal))
                continuation.finish()
                return
            }
            Self.logger.info("drive FINISH completed")
            _ = try? self.runStore.update(id: runID) { row in
                row.status = .completed
                row.outputSummary = output
            }
            continuation.yield(.finished(reason: finishReason, output: output))
            continuation.finish()
        }
    }

    // MARK: - AgentRuntimeError

    public enum AgentRuntimeError: Error, Sendable, Equatable {
        case agentNotFound(UUID)
        case runNotFound(UUID)
    }

#endif
