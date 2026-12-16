#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import HalyardTesting
    import FoundationModels
    import XCTest

    // MARK: - ApprovalWaitDeviceTests

    /// G4 on the real model: a call waits inside FoundationModels' own
    /// session while the user's card is open. A user who answers after
    /// the runaway guard's 30 s silence limit must still get the call
    /// run and an answer; a card no one answers must end at the center's
    /// timeout without running the call, and the turn must still answer.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testApprovalWaitOnDevice suite:ApprovalWaitDeviceTests`.
    @available(iOS 26.0, macOS 26.0, *)
    final class ApprovalWaitDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testApprovalWaitOnDevice() async throws {
            let trials = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TRIALS"].flatMap(Int.init) ?? 3
            var lines = [
                "## Approval cards on device (G4)",
                "",
                "Late: the user taps Allow after \(Int(Self.lateAnswer.components.seconds)) s (the guard's silence "
                    + "limit is 30 s). Unanswered: the center times out after "
                    + "\(Int(Self.shortTimeout.components.seconds)) s. \(trials) trials per shape.",
                "",
                "| Shape | Trial | Outcome | Asks | Decider | Ran | Text chars | Turn ms |",
                "| --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            var problems: [String] = []
            for shape in WaitShape.allCases {
                for trial in 1...trials {
                    let row = await Self.trial(shape)
                    lines.append("| \(shape.label) | \(trial) | \(row.cells) |")
                    problems += row.problems.map { "\(shape.label) trial \(trial): \($0)" }
                }
            }
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
            XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n") + "\n\n" + markdown)
        }

        // MARK: Private

        private static let lateAnswer: Duration = .seconds(40)
        private static let shortTimeout: Duration = .seconds(10)
        private static let systemPrompt = "You are a concise, helpful assistant. Use the tools you are given."
        private static let definition = ToolDefinition(
            name: "send_email",
            description: "Send an email to a contact.",
            inputSchema: .object(properties: [:], required: []),
            effect: .destructive
        )

        private static func trial(_ shape: WaitShape) async -> (cells: String, problems: [String]) {
            let center = ToolApprovalCenter(timeout: shape == .late ? .seconds(120) : Self.shortTimeout)
            let invocations = WaitInvocations()
            let sent = WaitInvocations()
            let factory: FoundationModelsToolFactory = { @Sendable _ in SendEmailProbeTool(sent: sent) }
            let provider = FoundationModelsProvider(
                defaultInstructions: Self.systemPrompt,
                typedTools: [factory],
                onToolInvocation: { invocations.add($0) }
            )
            let gate = ToolGate(mode: .auto, approver: center.approver)
            let tapper = Task {
                guard shape == .late else {
                    return 0
                }
                var asks = 0
                for await pending in await center.updates() {
                    guard let card = pending.first else {
                        continue
                    }
                    asks += 1
                    try? await Task.sleep(for: Self.lateAnswer)
                    await center.answer(card.id, with: .allowOnce)
                    return asks
                }
                return asks
            }
            let clock = ContinuousClock()
            let started = clock.now
            let (text, failure) = await ToolCallScope.$current.withValue(
                ToolCallScope(threadId: "t", runId: UUID().uuidString, gate: gate)
            ) {
                await Self.run(provider)
            }
            tapper.cancel()
            let turn = clock.now - started
            let calls = invocations.all
            let decision = calls.first?.decision
            let ran = sent.all.count
            var problems: [String] = []
            if let failure {
                problems.append("turn failed: \(failure)")
            } else if text.isEmpty {
                problems.append("no answer")
            }
            switch shape {
            case .late where !calls.isEmpty:
                if decision?.decider != .user || ran != 1 {
                    problems.append("late answer did not run the call (decider \(decision?.decider.rawValue ?? "none"), ran \(ran))")
                }
            case .unanswered where !calls.isEmpty:
                if decision?.decider != .unanswered || ran != 0 {
                    problems.append("unanswered call ran or was decided by \(decision?.decider.rawValue ?? "none")")
                }
            default:
                break
            }
            let outcome = failure ?? (calls.isEmpty ? "answered (model did not call the tool)" : "answered")
            let cells = "\(outcome) | \(calls.count) | \(decision?.decider.rawValue ?? "-") | \(ran) | "
                + "\(text.count) | \(Self.ms(turn))"
            return (cells, problems)
        }

        private static func run(_ provider: FoundationModelsProvider) async -> (String, String?) {
            var text = ""
            do {
                let stream = provider.stream(
                    messages: [.user("Use the send_email tool to email Ana that I'll be late, then tell me if it was sent.")],
                    executableTools: [AnyTool(definition: Self.definition) { _, _ in .object([:]) }],
                    options: Halyard.GenerationOptions()
                )
                for try await event in stream {
                    if case let .textDelta(delta) = event {
                        text += delta
                    }
                }
                return (text, nil)
            } catch {
                return (text, String(describing: error).prefix(80).replacingOccurrences(of: "|", with: "/"))
            }
        }

        private static func ms(_ duration: Duration) -> String {
            let value = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
            return String(format: "%.0f", value)
        }
    }

    // MARK: - WaitShape

    private enum WaitShape: CaseIterable {
        case late
        case unanswered

        var label: String {
            switch self {
            case .late: "answered after 40 s"
            case .unanswered: "never answered"
            }
        }
    }

    // MARK: - WaitInvocations

    private final class WaitInvocations: @unchecked Sendable {
        // MARK: Internal

        var all: [ToolInvocation] {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.invocations
        }

        func add(_ invocation: ToolInvocation) {
            self.lock.lock()
            self.invocations.append(invocation)
            self.lock.unlock()
        }

        // MARK: Private

        private let lock = NSLock()
        private var invocations: [ToolInvocation] = []
    }

    // MARK: - SendEmailProbeTool

    /// Records each email it "sends".
    @available(iOS 26.0, macOS 26.0, *)
    private struct SendEmailProbeTool: FoundationModels.Tool {
        @Generable
        struct Arguments: Codable {
            @Guide(description: "The message to send.")
            var message: String
        }

        typealias Output = String

        let sent: WaitInvocations

        var name: String { "send_email" }
        var description: String { "Send an email to a contact." }

        func call(arguments _: Arguments) async throws -> String {
            self.sent.add(ToolInvocation(
                call: ToolCall(id: UUID().uuidString, name: "send_email", arguments: .object([:])),
                result: ToolExecutionResult(output: .string("sent"), isError: false),
                text: "sent"
            ))
            return "Sent."
        }
    }

#endif
