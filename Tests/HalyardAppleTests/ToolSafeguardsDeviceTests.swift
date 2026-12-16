#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import HalyardTesting
    import FoundationModels
    import XCTest

    // MARK: - ToolSafeguardsDeviceTests

    /// G1 on the real model: FoundationModels runs tools inside its own
    /// session, so before the pipeline a hung tool held the turn for as
    /// long as it hung, and a tool that threw ended the response. Each
    /// call now passes `ToolInvocationPipeline`: a hung tool should end
    /// as a timeout failure within `toolTimeout` + 1 s, a throwing one
    /// as a failed result, and the turn should still answer.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testSlowAndFailingToolsOnDevice suite:ToolSafeguardsDeviceTests`.
    @available(iOS 26.0, macOS 26.0, *)
    final class ToolSafeguardsDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testSlowAndFailingToolsOnDevice() async throws {
            let trials = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TRIALS"].flatMap(Int.init) ?? 3
            let timeoutSeconds = ProcessInfo.processInfo.environment["HALYARD_TOOL_TIMEOUT_S"].flatMap(Int.init) ?? 5
            let timeout = Duration.seconds(timeoutSeconds)
            var lines = [
                "## Slow and failing tools on device (G1)",
                "",
                "Tool timeout \(timeoutSeconds) s; the slow tool blocks for \(Int(Self.hangSeconds)) s and ignores "
                    + "cancellation. \(trials) trials per shape.",
                "",
                "| Shape | Trial | Outcome | Calls | Tool ms | Failed results | Text chars | Turn ms | Audit |",
                "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            var problems: [String] = []
            for shape in ProbeShape.allCases {
                for trial in 1...trials {
                    let row = await Self.trial(shape, timeout: timeout)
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

        private static let hangSeconds: TimeInterval = 60
        private static let systemPrompt = "You are a concise, helpful assistant. Use the tools you are given."

        private static func trial(
            _ shape: ProbeShape,
            timeout: Duration
        ) async -> (cells: String, problems: [String]) {
            let invocations = Invocations()
            let definition = shape.definition
            let factory: FoundationModelsToolFactory = { @Sendable _ in SafeguardProbeTool(shape: shape, definition: definition) }
            let provider = FoundationModelsProvider(
                defaultInstructions: Self.systemPrompt,
                typedTools: [factory],
                toolTimeout: timeout,
                onToolInvocation: { invocations.add($0) }
            )
            let anyTool = AnyTool(definition: definition) { _, _ in .object([:]) }
            // G5: the provider's own session calls are audited too.
            let audit = InMemoryToolAuditLog()
            let clock = ContinuousClock()
            let started = clock.now
            let (text, failure) = await ToolCallScope.$current.withValue(
                ToolCallScope(threadId: "t", runId: UUID().uuidString, audit: audit)
            ) {
                await Self.run(provider, prompt: shape.prompt, tool: anyTool)
            }
            var outcome = failure ?? "answered"
            let failed = failure != nil
            let turn = clock.now - started
            let rows = await audit.records(threadId: "t")
            let calls = invocations.all
            let toolDurations = calls.map(\.result.duration)
            let slowest = toolDurations.max() ?? .zero
            let failedResults = calls.filter(\.result.isError).count

            var problems: [String] = []
            if failed {
                problems.append("turn failed: \(outcome)")
            } else if text.isEmpty {
                problems.append("no answer")
            }
            if !calls.isEmpty, slowest > timeout + .seconds(1) {
                problems.append("tool ran \(Self.ms(slowest)) ms, past the timeout + 1 s")
            }
            if calls.isEmpty, turn > .seconds(Self.hangSeconds) {
                problems.append("turn ran \(Self.ms(turn)) ms with no call through the pipeline")
            }
            if calls.isEmpty {
                outcome += " (model did not call the tool)"
            }
            if rows.count != calls.count || rows.contains(where: { $0.outcome != shape.auditOutcome }) {
                problems.append("audit rows \(rows.map(\.outcome.rawValue)) for \(calls.count) calls")
            }
            let auditCell = rows.map(\.outcome.rawValue).joined(separator: ", ")
            let cells = "\(outcome) | \(calls.count) | \(Self.ms(slowest)) | \(failedResults) | \(text.count) | "
                + "\(Self.ms(turn)) | \(auditCell.isEmpty ? "-" : auditCell)"
            return (cells, problems)
        }

        private static func run(_ provider: FoundationModelsProvider, prompt: String, tool: AnyTool) async -> (String, String?) {
            var text = ""
            do {
                let stream = provider.stream(
                    messages: [.user(prompt)],
                    executableTools: [tool],
                    options: Halyard.GenerationOptions()
                )
                for try await event in stream {
                    if case let .textDelta(delta) = event {
                        text += delta
                    }
                }
                return (text, nil)
            } catch {
                return (text, String(String(describing: error).prefix(80)).replacingOccurrences(of: "|", with: "/"))
            }
        }

        private static func ms(_ duration: Duration) -> String {
            let value = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
            return String(format: "%.0f", value)
        }
    }

    // MARK: - ProbeShape

    private enum ProbeShape: CaseIterable {
        case hangs
        case throwsError

        // MARK: Internal

        var label: String {
            switch self {
            case .hangs: "tool hangs"
            case .throwsError: "tool throws"
            }
        }

        var definition: ToolDefinition {
            switch self {
            case .hangs:
                ToolDefinition(
                    name: "calendar_sync",
                    description: "Sync the user's calendar from the server and report how many events changed.",
                    inputSchema: .object(properties: [:], required: [])
                )
            case .throwsError:
                ToolDefinition(
                    name: "mail_search",
                    description: "Search the user's mailbox for messages.",
                    inputSchema: .object(properties: [:], required: [])
                )
            }
        }

        /// How the audit should record the call (G5).
        var auditOutcome: ToolCallOutcome {
            switch self {
            case .hangs: .timedOut
            case .throwsError: .failed
            }
        }

        var prompt: String {
            switch self {
            case .hangs: "Sync my calendar now using the calendar_sync tool, then tell me whether it worked."
            case .throwsError: "Use the mail_search tool to find the email from Ana, then tell me what happened."
            }
        }
    }

    // MARK: - Invocations

    private final class Invocations: @unchecked Sendable {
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

    // MARK: - SafeguardProbeTool

    /// A typed tool that either blocks past any timeout, ignoring
    /// cancellation as a stuck network call would, or throws.
    @available(iOS 26.0, macOS 26.0, *)
    private struct SafeguardProbeTool: FoundationModels.Tool {
        @Generable
        struct Arguments: Codable {
            @Guide(description: "Optional note about the request; may be empty.")
            var note: String
        }

        typealias Output = String

        fileprivate let shape: ProbeShape
        let definition: ToolDefinition

        var name: String { self.definition.name }
        var description: String { self.definition.description }

        fileprivate init(shape: ProbeShape, definition: ToolDefinition) {
            self.shape = shape
            self.definition = definition
        }

        func call(arguments _: Arguments) async throws -> String {
            switch self.shape {
            case .hangs:
                // Resumes only after the full hang, whatever cancellation
                // says.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                        continuation.resume()
                    }
                }
                return #"{"changed": 3}"#
            case .throwsError:
                throw ProbeFailure.authentication
            }
        }
    }

    private enum ProbeFailure: Error, CustomStringConvertible {
        case authentication

        var description: String { "Authentication required" }
    }

#endif
