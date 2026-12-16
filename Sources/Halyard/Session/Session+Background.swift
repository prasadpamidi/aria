import Foundation

// MARK: - Session + Background

/// Backgrounding (H3).
///
/// An iPhone gives a backgrounded app no GPU and may kill it while it is
/// away. Before this, a turn running when the app left the screen kept
/// generating until the system froze it; killed while away, the reply it
/// had started was lost, and the question waited for the user to ask it
/// again.
///
/// `suspend(grace:toolWait:)` stops the running turn at its next safe
/// point (`TurnStop`): between tokens, never inside a tool call. Steps
/// that finished are saved, the cut step's calls are in the ledger
/// (G2), and the reply it had streamed is saved as an interrupted reply
/// the chat shows and models never read. New sends wait. `wake()` writes
/// the cut step's calls back and finishes the turn on the same stream,
/// without the user asking again; a relaunched app finishes it with
/// `finishCutTurn()`.
extension Session {
    // MARK: Public

    /// Stop the running turn at its next safe point and hold new turns,
    /// without waiting: for a callback that can't wait, such as the
    /// scene resigning active. `suspend(grace:toolWait:)` waits for the
    /// stop.
    public nonisolated func requestSuspend() {
        self.stop.request()
    }

    /// Stop for the background and wait until the turn has stopped.
    ///
    /// - Parameters:
    ///   - grace: How long the running turn may go on to finish first:
    ///     zero for a model that must leave the GPU now (MLX), the
    ///     background task's time for one that may keep working
    ///     (FoundationModels).
    ///   - toolWait: How long a running tool call may take to report
    ///     once the stop is asked for. Past it the turn is cancelled,
    ///     and the call's outcome is unknown (G2).
    @discardableResult
    public func suspend(grace: Duration = .zero, toolWait: Duration = .seconds(10)) async -> SuspendReport {
        let clock = ContinuousClock()
        if grace > .zero {
            let deadline = clock.now + grace
            while self.phase == .running, clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        if self.phase != .parked {
            self.keptCutReply = false
            self.stoppedMidTool = false
        }
        self.stop.request()
        if self.phase == .running {
            let deadline = clock.now + toolWait
            while self.phase == .running, clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            if self.phase == .running {
                self.stoppedMidTool = true
                self.consuming?.cancel()
                while self.phase == .running {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
        }
        let open = await (try? self.parts.toolCallLedger?.open(threadId: self.parts.threadId)) ?? []
        return SuspendReport(
            cutTurn: self.phase == .parked,
            keptCutReply: self.keptCutReply,
            stoppedMidTool: self.stoppedMidTool,
            openCalls: open.filter { !$0.repaired }.count
        )
    }

    /// Back in the foreground: write the cut step's calls into the
    /// conversation, let held sends run, and finish the cut turn on its
    /// stream.
    ///
    /// - Parameter finishingCutTurn: `false` ends the cut turn's stream
    ///   as cancelled instead; `finishCutTurn()` can finish it later.
    /// - Returns: How many open calls were written back.
    @discardableResult
    public func wake(finishingCutTurn: Bool = true) async -> Int {
        var restored = 0
        if let ledger = self.parts.toolCallLedger {
            restored = await (try? ledger.open(threadId: self.parts.threadId))?.filter { !$0.repaired }.count ?? 0
            try? await HistoryMiddleware.restoreInterruptedCalls(
                from: ledger,
                into: self.parts.history,
                threadId: self.parts.threadId
            )
        }
        self.finishesCutTurn = finishingCutTurn
        self.stop.clear()
        self.unpark(finishingCutTurn)
        let held = self.held
        self.held = [:]
        for waiter in held.values {
            waiter.resume()
        }
        return restored
    }

    /// Finish a turn that stopped before it answered, after a relaunch:
    /// the thread's last question gets its answer without being asked
    /// again. Ends at once, with no events, when the thread has nothing
    /// to answer (`SessionState.awaitsReply`).
    public nonisolated func finishCutTurn() -> AsyncThrowingStream<AgentEvent, any Error> {
        self.send(.messages([]), using: nil, finishingCutTurn: true)
    }

    // MARK: Internal

    /// What a turn is doing, for `suspend`.
    enum TurnPhase {
        case idle
        case running
        /// Stopped for the background, waiting for `wake()`.
        case parked
    }

    /// How one run of a turn's agent ended.
    enum TurnEnding {
        case finished
        case failed(any Error)
        /// Stopped by the session's stop, with the reply the cut step
        /// had streamed.
        case cut(String)
    }

    nonisolated func send(
        _ input: AgentInput,
        using blueprint: SessionBlueprint?,
        finishingCutTurn: Bool
    ) -> AsyncThrowingStream<AgentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let starter = Task {
                let run = await self.enqueue(
                    input,
                    blueprint: blueprint,
                    finishingCutTurn: finishingCutTurn,
                    continuation: continuation
                )
                await withTaskCancellationHandler {
                    await run.value
                } onCancel: {
                    run.cancel()
                }
            }
            continuation.onTermination = { _ in starter.cancel() }
        }
    }

    /// The reply text the unfinished step has streamed so far.
    static func cutReply(_ text: String, after event: AgentEvent) -> String {
        switch event {
        case .stepStart,
             .stepEnd:
            ""
        case let .textDelta(delta):
            text + delta
        default:
            text
        }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? AgentError) == .cancelled
    }

    /// Whether the thread's last question has no answer yet: it ends on
    /// the question, a call or a result, or a cut-off reply, or the
    /// ledger holds calls not yet written back.
    func awaitsReply() async -> Bool {
        let open = await (try? self.parts.toolCallLedger?.open(threadId: self.parts.threadId)) ?? []
        if open.contains(where: { !$0.repaired }) {
            return true
        }
        let saved = await (try? self.parts.history.messages(threadId: self.parts.threadId)) ?? []
        guard let last = saved.last(where: { $0.role != .system }) else {
            return false
        }
        switch last.role {
        case .user,
             .tool:
            return true
        case .assistant:
            return !last.toolCalls.isEmpty || last.isInterruptedReply
        default:
            return false
        }
    }

    /// Save the reply the cut step had streamed, marked interrupted.
    func keepCutReply(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let reply = Message.assistant(text, metadata: [Message.interruptedReplyKey: .bool(true)])
        if await (try? self.parts.history.append(reply, threadId: self.parts.threadId)) != nil {
            self.keptCutReply = true
        }
    }

    /// Wait while suspended; a cancelled wait ends at once.
    func waitWhileSuspended() async {
        guard self.stop.isRequested else {
            return
        }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !self.stop.isRequested {
                    waiter.resume()
                } else {
                    self.held[id] = waiter
                }
            }
        } onCancel: {
            Task { await self.release(id) }
        }
    }

    /// Wait for `wake()`. Returns whether to finish the cut turn.
    func park() async -> Bool {
        guard self.stop.isRequested else {
            return self.finishesCutTurn
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    waiter.resume(returning: false)
                } else {
                    self.parked = waiter
                }
            }
        } onCancel: {
            Task { await self.unpark(false) }
        }
    }

    // MARK: Private

    private func unpark(_ finishing: Bool) {
        self.parked?.resume(returning: finishing)
        self.parked = nil
    }

    private func release(_ id: UUID) {
        self.held.removeValue(forKey: id)?.resume()
    }
}

// MARK: - SuspendReport

/// What `Session.suspend(grace:toolWait:)` did.
public struct SuspendReport: Sendable, Equatable {
    /// A turn was stopped before it answered; `wake()` finishes it.
    public let cutTurn: Bool
    /// The cut step had streamed part of a reply, now saved as an
    /// interrupted reply.
    public let keptCutReply: Bool
    /// A tool call did not report within `toolWait`, so the turn was
    /// cancelled inside it and its outcome is unknown.
    public let stoppedMidTool: Bool
    /// Calls the ledger holds that `wake()` will write back.
    public let openCalls: Int
}
