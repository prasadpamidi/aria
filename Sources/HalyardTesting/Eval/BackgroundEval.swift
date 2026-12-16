import Foundation
import Halyard

// MARK: - BackgroundEval

/// H3: the app goes to the background at every point of a tool turn.
///
/// The turn emails Ana, adds a meeting (two side effects), then streams
/// its reply in three pieces, in both shapes (Halyard runs the tools; the
/// model runs them, as FoundationModels does). At point `n` of the turn
/// (a store write, a ledger write, a model call or event, a tool's side
/// effect) the app leaves the screen, then either comes back or is
/// killed while away and relaunched.
///
/// Two arms:
/// - `today`: an agent per send, as Avyra runs today. Nothing stops on
///   background: the turn keeps calling the model (which an iPhone
///   forbids on the GPU), and a kill ends it at that point (G2's kill),
///   so the relaunched user has to ask again.
/// - `session+suspend`: one `Session`; the app calls `requestSuspend()`
///   when it leaves, `suspend()` to wait for the stop, then `wake()` on
///   return, or, after a kill, `finishCutTurn()` on a relaunched
///   session over the same stores.
///
/// Both arms journal calls to the ledger (G2), so the measure is the
/// backgrounding alone.
public enum BackgroundEval {
    // MARK: Public

    public enum Arm: String, CaseIterable, Sendable {
        case today
        case suspend = "session+suspend"
    }

    public enum Away: String, CaseIterable, Sendable {
        case back = "comes back"
        case killed = "killed while away"
    }

    /// What one backgrounding did.
    public struct Outcome: Sendable {
        public let arm: Arm
        public let point: Int
        public let providerRunsTools: Bool
        public let away: Away
        /// The point's label, `nil` when the turn ended before it.
        public let backgroundedAt: String?
        /// Model calls started while the app was away.
        public let callsWhileAway: Int
        /// Pieces of model output (text, tool calls) read after the one
        /// at the background point, while the app was away. Boundaries
        /// and reports of tools the model ran are not output.
        public let eventsWhileAway: Int
        /// Side effects that happened, by tool name.
        public let effects: [String]
        /// Tools whose outcome the thread reports as unknown.
        public let toldUnknown: [String]
        /// The thread ends on a whole reply.
        public let answered: Bool
        /// Times the user asked the question.
        public let questionsAsked: Int
        /// The user saw part of the reply before the app was killed.
        public let streamedBeforeAway: Bool
        /// The thread keeps that part as an interrupted reply.
        public let cutReplyKept: Bool
        public let orphans: Int
        /// The case did not end within its time limit.
        public let hung: Bool
    }

    /// The points tried: every one the turn reaches (about 30), and a
    /// few past the last, which never come.
    public static let points = 1...40

    public static let ask = "Email Ana that I'm running late, then add our 3 pm meeting to my calendar."

    public static let replyPieces = ["Done: ", "emailed Ana ", "and added the meeting."]

    /// Every point, shape and outcome for `arm`.
    public static func run(_ arm: Arm) async -> [Outcome] {
        var outcomes: [Outcome] = []
        for point in Self.points {
            for providerRunsTools in [false, true] {
                for away in Away.allCases {
                    await outcomes.append(Self.run(arm, point: point, providerRunsTools: providerRunsTools, away: away))
                }
            }
        }
        return outcomes
    }

    public static func run(_ arm: Arm, point: Int, providerRunsTools: Bool, away: Away) async -> Outcome {
        let stores = Stores()
        let watch = AwayWatch()
        let model = Self.model(providerRunsTools: providerRunsTools, watch: watch)
        let result: RunResult =
            switch arm {
            case .today:
                await Self.runToday(point: point, away: away, stores: stores, model: model, watch: watch)
            case .suspend:
                await Self.runSuspend(point: point, away: away, stores: stores, model: model, watch: watch)
            }
        let saved = await (try? stores.history.messages(threadId: Self.threadId)) ?? []
        return Self.outcome(arm, point, providerRunsTools, away, result, saved: saved, watch: watch)
    }

    // MARK: Internal

    /// What a case's run left, before the thread is read.
    struct RunResult {
        let plans: [CrashPlan]
        let backgroundedAt: String?
        let hung: Bool
        /// The thread held the whole reply when the app was relaunched.
        var answeredBeforeRelaunch = false
        /// The points the agent got past before the app was killed:
        /// through the background point, which a stop lets the agent
        /// read; up to the kill point, which never runs.
        var shownPoints: [String] = []
    }

    /// What reading a stream gave.
    struct Drained {
        let hung: Bool
    }

    /// Whether the app is away, and the model calls made meanwhile.
    final class AwayWatch: @unchecked Sendable {
        // MARK: Internal

        var callsWhileAway: Int {
            self.lock.withLock { self.calls }
        }

        var eventsWhileAway: Int {
            self.lock.withLock { self.events }
        }

        func noteEvent() {
            self.lock.withLock {
                if self.away {
                    self.events += 1
                }
            }
        }

        func leave() {
            self.lock.withLock { self.away = true }
        }

        func comeBack() {
            self.lock.withLock { self.away = false }
        }

        func noteCall() {
            self.lock.withLock {
                if self.away {
                    self.calls += 1
                }
            }
        }

        // MARK: Private

        private let lock = NSLock()
        private var away = false
        private var calls = 0
        private var events = 0
    }

    /// The case's stores, kept across a relaunch.
    struct Stores {
        let history = InMemoryChatHistory()
        let ledger = InMemoryToolCallLedger()

        var parts: SessionParts {
            SessionParts(
                threadId: BackgroundEval.threadId,
                history: CrashableChatHistory(self.history),
                toolCallLedger: CrashableToolCallLedger(self.ledger)
            )
        }
    }

    static let threadId = "background"

    // MARK: Private

    /// How long one case may take before it counts as hung.
    private static let limit = Duration.seconds(10)

    private static var tools: [AnyTool] {
        ConversationFixtures.sideEffectTools.map(\.anyTool)
    }

    private static func runToday(
        point: Int,
        away: Away,
        stores: Stores,
        model: any LLMProvider,
        watch: AwayWatch
    ) async -> RunResult {
        let parts = stores.parts
        let config = AgentConfig(
            provider: model,
            tools: Self.tools,
            threadId: Self.threadId,
            middleware: [HistoryMiddleware(history: parts.history, toolCallLedger: parts.toolCallLedger)],
            toolCallLedger: parts.toolCallLedger
        )
        switch away {
        case .back:
            let plan = CrashPlan(backgroundAt: point) { watch.leave() }
            let drained = await Self.drain(plan: plan) { Agent(config: config).stream(.message(.user(Self.ask))) }
            watch.comeBack()
            return RunResult(
                plans: [plan],
                backgroundedAt: plan.backgroundedAt,
                hung: drained.hung
            )
        case .killed:
            // Killed where it left: nothing after the point runs.
            let plan = CrashPlan(crashAt: point)
            let first = await Self.drain(plan: plan) { Agent(config: config).stream(.message(.user(Self.ask))) }
            guard plan.isCrashed else {
                return RunResult(plans: [plan], backgroundedAt: nil, hung: first.hung)
            }
            // Relaunched, the user sees no answer and asks again.
            let before = await Self.answered(stores)
            let relaunch = CrashPlan(crashAt: nil)
            let again = await Self.drain(plan: relaunch) { Agent(config: config).stream(.message(.user(Self.ask))) }
            return RunResult(
                plans: [plan, relaunch],
                backgroundedAt: plan.crashedAt,
                hung: first.hung || again.hung,
                answeredBeforeRelaunch: before,
                shownPoints: Array(plan.points.dropLast())
            )
        }
    }

    private static func runSuspend(
        point: Int,
        away: Away,
        stores: Stores,
        model: any LLMProvider,
        watch: AwayWatch
    ) async -> RunResult {
        let session = Self.session(stores: stores, model: model)
        let plan = CrashPlan(backgroundAt: point) {
            watch.leave()
            session.requestSuspend()
        }
        let turnDone = Flag()
        let turn = Task {
            let hung = await CrashPlan.$current.withValue(plan) {
                await Self.drainBounded(session.send(.user(Self.ask)))
            }
            turnDone.set()
            return hung
        }
        // Wait until the app leaves, or the turn ends first.
        let clock = ContinuousClock()
        let deadline = clock.now + Self.limit
        while plan.backgroundedAt == nil, !turnDone.isSet, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        guard plan.backgroundedAt != nil else {
            let drained = await turn.value
            return RunResult(plans: [plan], backgroundedAt: nil, hung: drained.hung)
        }
        _ = await session.suspend()
        switch away {
        case .back:
            watch.comeBack()
            await session.wake()
            let drained = await turn.value
            return RunResult(
                plans: [plan],
                backgroundedAt: plan.backgroundedAt,
                hung: drained.hung
            )
        case .killed:
            turn.cancel()
            let first = await turn.value
            watch.comeBack()
            let before = await Self.answered(stores)
            let relaunched = Self.session(stores: stores, model: model)
            let relaunch = CrashPlan(crashAt: nil)
            let finished = await Self.drain(plan: relaunch) { relaunched.finishCutTurn() }
            return RunResult(
                plans: [plan, relaunch],
                backgroundedAt: plan.backgroundedAt,
                hung: first.hung || finished.hung,
                answeredBeforeRelaunch: before,
                shownPoints: Array(plan.points.prefix(point))
            )
        }
    }

    private static func answered(_ stores: Stores) async -> Bool {
        await answers((try? stores.history.messages(threadId: self.threadId)) ?? [])
    }

    private static func session(stores: Stores, model: any LLMProvider) -> Session {
        Session(
            parts: stores.parts,
            provider: model,
            tools: self.tools,
            blueprint: SessionBlueprint { turn in
                AgentConfig(
                    provider: turn.provider,
                    tools: turn.tools,
                    threadId: turn.parts.threadId,
                    middleware: [
                        HistoryMiddleware(history: turn.parts.history, toolCallLedger: turn.parts.toolCallLedger),
                    ],
                    toolCallLedger: turn.parts.toolCallLedger
                )
            }
        )
    }

    /// Run a stream to its end under `plan`.
    private static func drain(
        plan: CrashPlan,
        _ stream: @Sendable () -> AsyncThrowingStream<AgentEvent, any Error>
    ) async -> Drained {
        await CrashPlan.$current.withValue(plan) {
            await Self.drainBounded(stream())
        }
    }

    /// Read every event, within the case's limit.
    private static func drainBounded(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async -> Drained {
        let done = Flag()
        let reader = Task {
            do {
                for try await _ in stream { }
            } catch { }
            done.set()
        }
        let clock = ContinuousClock()
        let deadline = clock.now + Self.limit
        while !done.isSet, clock.now < deadline {
            if Task.isCancelled {
                reader.cancel()
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let hung = !done.isSet
        reader.cancel()
        return Drained(hung: hung)
    }
}

// MARK: - Flag

private final class Flag: @unchecked Sendable {
    // MARK: Internal

    var isSet: Bool {
        self.lock.withLock { self.value }
    }

    func set() {
        self.lock.withLock { self.value = true }
    }

    // MARK: Private

    private let lock = NSLock()
    private var value = false
}
