import Foundation

// MARK: - RunawayGuard driver

extension RunawayGuard {
    // MARK: Public

    /// Run `attempt` under the guard.
    ///
    /// - Parameters:
    ///   - offersTools: `false` when the request offers no tools; the
    ///     request is then sent once with no guard, since there is
    ///     nothing different to fall back to and no runaway has been
    ///     seen without tools.
    ///   - onRetry: Told each time an attempt is stopped.
    ///   - attempt: Starts one attempt. `Progress` is that attempt's
    ///     own; from inside tools the provider runs itself, call
    ///     `mark()` as a tool starts (and don't run it when that returns
    ///     `false`) and `markFinished()` when it returns.
    public func stream(
        offersTools: Bool = true,
        onRetry: (@Sendable (Retry) -> Void)? = nil,
        attempt: @escaping @Sendable (Attempt, Progress) -> AsyncThrowingStream<ProviderEvent, any Error>
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let plan = offersTools ? self.attempts : [.withTools(retry: 0)]
        let driver = Driver(settings: self, onRetry: onRetry, attempt: attempt)
        return AsyncThrowingStream { continuation in
            let task = Task {
                await driver.drive(plan, continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - AttemptEnding

/// How one attempt ended.
private enum AttemptEnding {
    /// Over: finish the stream, with `error` if any.
    case finished(error: (any Error)?)
    /// Stopped by the guard. `calls` is non-nil when tools the provider
    /// runs have been called, so the request must not be resent.
    case stopped(RunawayGuard.StopReason, calls: [RunawayGuard.ExecutedCall]?)
}

// MARK: - Driver

/// Walks the attempts for one request.
private struct Driver: Sendable {
    // MARK: Internal

    typealias Continuation = AsyncThrowingStream<ProviderEvent, any Error>.Continuation

    typealias Ending = AttemptEnding

    /// How long a stopped attempt's stream gets to end once cancelled
    /// before the guard moves on without it. On a loaded Mac a Foundation
    /// Models stream stuck in prefill ignored cancellation for 293 s after
    /// the guard stopped it at 30 s; the turn waited all of it (S17 run).
    static let abandonAfter: Duration = .seconds(1)

    let settings: RunawayGuard
    let onRetry: (@Sendable (RunawayGuard.Retry) -> Void)?
    let attempt: @Sendable (RunawayGuard.Attempt, RunawayGuard.Progress) -> AsyncThrowingStream<
        ProviderEvent,
        any Error
    >

    func drive(_ plan: [RunawayGuard.Attempt], continuation: Continuation) async {
        var queue = plan
        var index = 0
        while index < queue.count {
            let current = queue[index]
            // The last attempt has nothing to fall back to, so it is not
            // watched: waiting it out is the only option.
            let isLast = index == queue.count - 1
            let ending = await self.run(current, watched: !isLast && current.offersTools, continuation: continuation)
            switch ending {
            case let .finished(error):
                continuation.finish(throwing: error)
                return
            case let .stopped(reason, calls):
                if Task.isCancelled {
                    continuation.finish(throwing: AgentError.cancelled)
                    return
                }
                let next: RunawayGuard.Attempt
                if let calls {
                    // A tool has run: never resend, answer from results.
                    next = .answerFromResults(calls)
                    queue = [next]
                    index = 0
                } else {
                    index += 1
                    if reason == .overflowBeforeProgress {
                        // The request itself is over the window: send
                        // the rest without earlier turns' results.
                        queue = queue.map(Self.compacted)
                    }
                    next = queue[index]
                }
                self.onRetry?(RunawayGuard.Retry(abandoned: current, next: next, reason: reason))
            }
        }
        continuation.finish()
    }

    // MARK: Private

    /// The watchdog: stop the attempt when it goes quiet or runs out of
    /// tool calls, until text shows or it ends. `true` when it stopped
    /// the attempt.
    private static func patrol(_ watch: AttemptWatch, limit: Duration, reader: Task<Ending, Never>) async -> Bool {
        let tick = min(limit / 5, .seconds(1))
        while !Task.isCancelled {
            try? await Task.sleep(for: tick)
            guard !Task.isCancelled else {
                return false
            }
            switch watch.check(limit: limit) {
            case .keepWatching:
                continue
            case .stop:
                reader.cancel()
                return true
            case .done:
                return false
            }
        }
        return false
    }

    private static func read(
        _ current: RunawayGuard.Attempt,
        watched: Bool,
        watch: AttemptWatch,
        attempt: @Sendable (RunawayGuard.Attempt, RunawayGuard.Progress) -> AsyncThrowingStream<
            ProviderEvent,
            any Error
        >,
        continuation: Continuation
    ) async -> Ending {
        var held: [ProviderEvent] = []
        var released = !watched
        func release() {
            released = true
            for event in held {
                continuation.yield(event)
            }
            held.removeAll()
        }
        do {
            for try await event in attempt(current, watch.progress) {
                guard watch.admit(event) else {
                    // Stopped already: this text must not show.
                    break
                }
                if released {
                    continuation.yield(event)
                } else {
                    held.append(event)
                    if watch.hasProgressed {
                        release()
                    }
                }
            }
        } catch {
            if let stop = watch.stopAfterError(error) {
                return stop
            }
            release()
            return .finished(error: error)
        }
        if let stop = watch.stopAfterEnd() {
            return stop
        }
        release()
        return .finished(error: nil)
    }

    private static func compacted(_ attempt: RunawayGuard.Attempt) -> RunawayGuard.Attempt {
        switch attempt {
        case let .withTools(retry, _):
            .withTools(retry: retry, compacted: true)
        case .withoutTools:
            .withoutTools(compacted: true)
        case .answerFromResults:
            attempt
        }
    }

    private static func outcome(of ending: Ending, watch: AttemptWatch) -> RunawayGuard.AttemptReport.Outcome {
        switch ending {
        case let .stopped(reason, _):
            return .stopped(reason)
        case let .finished(error):
            if let first = watch.firstProgress {
                return .committed(by: first.kind)
            }
            if let error {
                return .failed(String(describing: error))
            }
            return .finishedSilent
        }
    }

    /// Read one attempt, holding events back until it makes progress,
    /// and watch it until text shows.
    private func run(
        _ current: RunawayGuard.Attempt,
        watched: Bool,
        continuation: Continuation
    ) async -> Ending {
        let watch = AttemptWatch(watched: watched, maxToolCalls: self.settings.maxToolCalls)
        let attempt = self.attempt
        let race = EndingRace()
        let reader = Task {
            let ending = await Self.read(
                current,
                watched: watched,
                watch: watch,
                attempt: attempt,
                continuation: continuation
            )
            race.settle(ending)
            return ending
        }
        if watched, self.settings.answersAfterFailedTools {
            // Called as each tool returns, before the model reads its
            // result: stopped now, the attempt writes nothing.
            watch.progress.onFinished = {
                guard watch.stopForFailedTools() else {
                    return
                }
                reader.cancel()
                Task {
                    try? await Task.sleep(for: Self.abandonAfter)
                    if let stopped = watch.stopAfterEnd() {
                        race.settle(stopped)
                    }
                }
            }
        }
        var watchdog: Task<Void, Never>?
        if watched {
            let limit = self.settings.silenceLimit
            watchdog = Task {
                guard await Self.patrol(watch, limit: limit, reader: reader) else {
                    return
                }
                // A stream that ignores cancellation is left behind: the
                // watch drops anything it sends from now on.
                try? await Task.sleep(for: Self.abandonAfter)
                if let stopped = watch.stopAfterEnd() {
                    race.settle(stopped)
                }
            }
        }
        let ending = await withTaskCancellationHandler {
            await race.value
        } onCancel: {
            reader.cancel()
            Task {
                try? await Task.sleep(for: Self.abandonAfter)
                race.settle(.finished(error: AgentError.cancelled))
            }
        }
        watchdog?.cancel()
        self.settings.report?(RunawayGuard.AttemptReport(
            attempt: current,
            outcome: Self.outcome(of: ending, watch: watch),
            elapsed: ContinuousClock.now - watch.started,
            firstProgress: watch.firstProgress?.at,
            toolCalls: watch.progress.callCount
        ))
        return ending
    }
}

// MARK: - AttemptWatch

/// What the reader and the watchdog share about one attempt.
private final class AttemptWatch: @unchecked Sendable {
    // MARK: Lifecycle

    init(watched: Bool, maxToolCalls: Int) {
        self.watched = watched
        self.progress = RunawayGuard.Progress(maxToolCalls: watched ? maxToolCalls : .max)
    }

    // MARK: Internal

    enum Verdict {
        case keepWatching
        case stop
        case done
    }

    let watched: Bool
    let progress: RunawayGuard.Progress
    let started = ContinuousClock.now

    /// What showed first, and when.
    var firstProgress: (kind: String, at: Duration)? {
        self.locked { self.first }
    }

    /// `true` once text, a tool call, or a mark has been seen.
    var hasProgressed: Bool {
        self.locked { self.first != nil }
    }

    /// Note an event; `false` when the attempt has been stopped and the
    /// event is text that must not show.
    func admit(_ event: ProviderEvent) -> Bool {
        let marked = self.progress.isMarked
        return self.locked {
            if self.stop != nil {
                // Stopped: nothing more of this attempt shows, even from
                // a stream the guard has moved on from. A call it still
                // ran is kept for the answer from results.
                if case let .toolCallExecuted(call, result) = event {
                    self.executed.append(RunawayGuard.ExecutedCall(call: call, result: result))
                }
                return false
            }
            if marked, self.first == nil {
                self.note("mark")
            }
            switch event {
            case let .textDelta(chunk):
                guard !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return true
                }
                guard self.stop == nil else {
                    return false
                }
                self.textShown = true
                self.note("text")
            case .toolCallStart:
                self.callerRunsTools = true
                self.note("toolCallStart")
            case let .toolCallExecuted(call, result):
                self.executed.append(RunawayGuard.ExecutedCall(call: call, result: result))
                self.note("toolCallExecuted")
            default:
                break
            }
            return true
        }
    }

    /// The watchdog's look at the attempt.
    func check(limit: Duration) -> Verdict {
        let lastMark = self.progress.lastMarkAt
        let exhausted = self.progress.isExhausted
        let marked = self.progress.isMarked
        let running = self.progress.running
        return self.locked {
            if self.textShown || self.callerRunsTools {
                return .done
            }
            let now = ContinuousClock.now
            if self.first == nil, !marked {
                guard now - self.started >= limit else {
                    return .keepWatching
                }
                self.stop = .silentBeforeProgress
                return .stop
            }
            if exhausted {
                self.stop = .tooManyToolCalls
                return .stop
            }
            guard running == 0 else {
                // A tool is still working; the model is waiting on it.
                return .keepWatching
            }
            let last = [self.lastProgress, lastMark].compactMap(\.self).max() ?? self.started
            guard now - last >= limit else {
                return .keepWatching
            }
            self.stop = .stalledAfterTools
            return .stop
        }
    }

    /// Stop the attempt if every tool it ran has failed and nothing
    /// is running or on screen. `true` when it stopped it.
    func stopForFailedTools() -> Bool {
        let outcomes = self.progress.outcomes
        let running = self.progress.running
        guard !outcomes.failed.isEmpty, !outcomes.anySucceeded, running == 0 else {
            return false
        }
        return self.locked {
            guard self.watched, self.stop == nil, !self.textShown, !self.callerRunsTools else {
                return false
            }
            self.stop = .toolsFailed
            return true
        }
    }

    /// The attempt failed: stop it if the failure is a runaway the
    /// guard can recover from.
    func stopAfterError(_ error: any Error) -> AttemptEnding? {
        self.locked {
            if let stop = self.stop {
                return self.ending(stop)
            }
            guard self.watched, RunawayGuard.isContextOverflow(error), !self.textShown, !self.callerRunsTools else {
                return nil
            }
            let reason: RunawayGuard.StopReason
            if self.ranTools {
                reason = .overflowAfterTools
            } else if self.first == nil {
                reason = .overflowBeforeProgress
            } else {
                return nil
            }
            self.stop = reason
            return self.ending(reason)
        }
    }

    /// The attempt's stream ended: stopped, if the watchdog stopped it.
    func stopAfterEnd() -> AttemptEnding? {
        self.locked { self.stop.map { self.ending($0) } }
    }

    // MARK: Private

    private let lock = NSLock()
    private var first: (kind: String, at: Duration)?
    private var lastProgress: ContinuousClock.Instant?
    private var textShown = false
    private var callerRunsTools = false
    private var executed: [RunawayGuard.ExecutedCall] = []
    private var stop: RunawayGuard.StopReason?

    /// Tools the provider ran (or began to run) during the attempt.
    private var ranTools: Bool {
        !self.executed.isEmpty || self.first?.kind == "mark" || self.progress.isMarked
    }

    private func ending(_ reason: RunawayGuard.StopReason) -> AttemptEnding {
        if reason == .toolsFailed {
            // The pipeline's record: a tool that throws may never send
            // `toolCallExecuted`.
            return .stopped(reason, calls: self.progress.outcomes.failed)
        }
        return .stopped(reason, calls: self.ranTools ? self.executed : nil)
    }

    private func note(_ kind: String) {
        let now = ContinuousClock.now
        self.lastProgress = now
        if self.first == nil {
            self.first = (kind, now - self.started)
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}

// MARK: - EndingRace

/// The first of an attempt's endings: its stream's own, or the guard's
/// once it gives up waiting on a stream that ignores cancellation.
private final class EndingRace: @unchecked Sendable {
    // MARK: Internal

    var value: AttemptEnding {
        get async {
            await withCheckedContinuation { waiter in
                let ready: AttemptEnding? = self.locked {
                    if let result = self.result {
                        return result
                    }
                    self.waiter = waiter
                    return nil
                }
                if let ready {
                    waiter.resume(returning: ready)
                }
            }
        }
    }

    func settle(_ ending: AttemptEnding) {
        let waiter: CheckedContinuation<AttemptEnding, Never>? = self.locked {
            guard self.result == nil else {
                return nil
            }
            self.result = ending
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume(returning: ending)
    }

    // MARK: Private

    private let lock = NSLock()
    private var result: AttemptEnding?
    private var waiter: CheckedContinuation<AttemptEnding, Never>?

    private func locked<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}
