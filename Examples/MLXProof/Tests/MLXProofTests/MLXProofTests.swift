import Halyard
import HalyardApple
import HalyardMLX
import HalyardTesting
import Foundation
import FoundationModels
import MLXFoundationModels
import MLXLMCommon
import XCTest

// MARK: - MLXProofTests

/// A5: Apple's `MLXLanguageModel` beside HalyardMLX's `MLXProvider`, on the
/// same weights and the same Halyard session. See README.md.
@available(iOS 27.0, macOS 27.0, *)
final class MLXProofTests: XCTestCase {
    // MARK: Internal

    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MLX_HALYARD_PROOF"] == "1",
            "Set MLX_HALYARD_PROOF=1 to run the MLX comparison"
        )
    }

    func testAppleMLXBesideHalyardMLX() async throws {
        let environment = ProcessInfo.processInfo.environment
        let id = environment["MLX_HALYARD_PROOF_MODEL"] ?? "mlx-community/Qwen2.5-1.5B-Instruct-4bit"
        let rounds = environment["MLX_HALYARD_PROOF_ROUNDS"].flatMap(Int.init) ?? 3
        let entry = try XCTUnwrap(MLXModelCatalog.entry(for: id), "\(id) is not in HalyardMLX's catalog")
        let store = MLXModelStore()
        // Both arms read the weights HalyardMLX downloads and loads.
        _ = try await store.container(for: id)

        var lines = [
            "## MLXLanguageModel beside HalyardMLX (A5/A6)",
            "",
            "Model \(id), \(rounds) rounds, arms interleaved.",
            "",
            "| Arm | Round | First token ms (turns 1-\(Self.chat.count)) | Reply chars | Chars/s | Chat ms | Prefix reused / prefilled | Chars/s per turn | Reused per turn | Peak MB | Tool called | Stop ms | After stop | Errors |",
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
        ]
        var problems: [String] = []
        for round in 1...rounds {
            // Rotate the three arms so none always runs first.
            let arms: [Arm] = [.halyard, .apple, .halyardNoReuse]
            let shift = (round - 1) % arms.count
            let order = Array(arms[shift...] + arms[..<shift])
            for arm in order {
                let result = await Self.run(arm, id: id, entry: entry, store: store)
                lines.append("| \(arm.rawValue) | \(round) | \(result.cells) |")
                problems += result.errors.map { "\(arm.rawValue) round \(round): \($0)" }
            }
        }
        lines.append("")
        lines += problems.map { "- \($0)" }
        let markdown = lines.joined(separator: "\n")
        print("\n" + markdown + "\n")
        if let path = environment["MLX_HALYARD_PROOF_REPORT"] {
            let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
            try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    // MARK: Private

    private enum Arm: String {
        case halyard = "HalyardMLX MLXProvider"
        case apple = "Apple MLXLanguageModel"
        case halyardNoReuse = "HalyardMLX, no prefix reuse"
    }

    private struct RunResult {
        let cells: String
        let errors: [String]
    }

    private static let systemPrompt = "You are a concise, helpful assistant."

    private static let chatScript = [
        "Hi! I'm planning a weekend in Lisbon.",
        "What are three neighbourhoods worth walking?",
        "Which of those is best for a sunset view?",
        "Suggest a simple dinner plan near there.",
        "How do I get there from the airport?",
        "Summarize the plan in two sentences.",
        "Add a museum for Saturday morning.",
        "What should I pack for the weather?",
        "Is a day trip to Sintra realistic?",
        "Which day suits Sintra best?",
        "Give me a budget for the weekend.",
        "Summarize the whole weekend as a list.",
    ]

    /// MLX_HALYARD_PROOF_TURNS (6 by default, 12 at most): how long the chat runs.
    private static let chat: [String] = {
        let turns = ProcessInfo.processInfo.environment["MLX_HALYARD_PROOF_TURNS"].flatMap(Int.init) ?? 6
        return Array(chatScript.prefix(max(1, min(turns, chatScript.count))))
    }()

    private static func provider(
        _ arm: Arm,
        id: String,
        entry: MLXModelCapabilities,
        store: MLXModelStore,
        kit: FoundationModelsToolKit
    ) -> any LLMProvider {
        switch arm {
        case .halyard, .halyardNoReuse:
            // Same reply cap as the Apple arm (FoundationModelsProvider's
            // default), so chat time compares engines, not answer lengths.
            // MLX_HALYARD_PROOF_UNCAPPED=1 restores the A5 first-run setup.
            let uncapped = ProcessInfo.processInfo.environment["MLX_HALYARD_PROOF_UNCAPPED"] == "1"
            let parameters = GenerateParameters(
                maxTokens: uncapped ? nil : FoundationModelsProvider.defaultMaximumResponseTokens
            )
            return MLXProvider(
                capabilities: entry,
                store: store,
                defaultInstructions: Self.systemPrompt,
                generationParameters: parameters,
                reusesPromptPrefix: arm == .halyard
            )
        case .apple:
            // The A6 factory, so this run also checks it builds.
            return AppleMLX.provider(
                entry: entry,
                store: store,
                defaultInstructions: Self.systemPrompt,
                typedTools: [kit.factory]
            )
        }
    }

    private static func session(_ provider: any LLMProvider, tools: [AnyTool]) -> Session {
        Session(
            parts: SessionParts(threadId: UUID().uuidString, history: InMemoryChatHistory()),
            provider: provider,
            tools: tools,
            blueprint: .standard(StandardSessionOptions(systemPrompt: Self.systemPrompt))
        )
    }

    private static func run(
        _ arm: Arm,
        id: String,
        entry: MLXModelCapabilities,
        store: MLXModelStore
    ) async -> RunResult {
        let notes = NoteLog()
        let kit = registerFoundationModelsTool(ProofNoteTool(log: notes))
        let provider = Self.provider(arm, id: id, entry: entry, store: store, kit: kit)
        var errors: [String] = []
        let clock = ContinuousClock()

        // Chat: six turns, no tools.
        let chat = Self.session(provider, tools: [])
        var firstTokens: [Int] = []
        var chars = 0
        var generating = Duration.zero
        var turnRates: [String] = []
        var turnReused: [String] = []
        let chatStarted = clock.now
        for message in Self.chat {
            let reusedBefore = (provider as? MLXProvider)?.promptPrefixTotals.reused
            let turn = await Self.turn(chat.send(.user(message)), clock: clock)
            firstTokens.append(turn.firstTokenMs)
            chars += turn.text.count
            generating += turn.afterFirstToken
            let rate = turn.afterFirstToken > .zero ? Double(turn.text.count) / Self.seconds(turn.afterFirstToken) : 0
            turnRates.append(String(format: "%.0f", rate))
            if let reusedBefore, let after = (provider as? MLXProvider)?.promptPrefixTotals.reused {
                turnReused.append("\(after - reusedBefore)")
            }
            if let error = turn.error {
                errors.append("chat: \(error)")
            }
        }
        let chatMs = Self.ms(clock.now - chatStarted)
        // H4: prompt tokens the chat skipped (cache) and paid (prefill).
        let totals = (provider as? MLXProvider)?.promptPrefixTotals
        let prefix = totals.map { "\($0.reused) / \($0.prefilled)" } ?? "-"
        let charsPerSecond = generating > .zero ? Double(chars) / Self.seconds(generating) : 0

        // Tool: a turn that has to call the note tool.
        let toolSession = Self.session(provider, tools: [kit.anyTool])
        let toolTurn = await Self.turn(
            toolSession.send(.user("Use the notes tool to save a note with the text 'buy milk'.")),
            clock: clock
        )
        if let error = toolTurn.error {
            errors.append("tool: \(error)")
        }

        // Stop: a long reply cut after its first text (H3).
        let stop = await Self.stop(provider, clock: clock)
        if let error = stop.error {
            errors.append("stop: \(error)")
        }

        let peak = ProcessFootprint.peakResidentBytes.map { "\($0 / 1_048_576)" } ?? "-"
        let cells = [
            firstTokens.map(String.init).joined(separator: ", "),
            "\(chars)",
            String(format: "%.0f", charsPerSecond),
            "\(chatMs)",
            prefix,
            turnRates.joined(separator: ", "),
            turnReused.isEmpty ? "-" : turnReused.joined(separator: ", "),
            peak,
            notes.count > 0 ? "yes (\(notes.count))" : "no",
            "\(stop.stopMs)",
            "\(stop.eventsAfter)",
            "\(errors.count)",
        ]
        return RunResult(cells: cells.joined(separator: " | "), errors: errors)
    }

    private struct TurnResult {
        var text = ""
        var firstTokenMs = 0
        var afterFirstToken = Duration.zero
        var error: String?
    }

    private static func turn(
        _ stream: AsyncThrowingStream<AgentEvent, any Error>,
        clock: ContinuousClock
    ) async -> TurnResult {
        var result = TurnResult()
        let started = clock.now
        var first: ContinuousClock.Instant?
        do {
            for try await event in stream {
                switch event {
                case let .textDelta(delta):
                    if first == nil {
                        first = clock.now
                    }
                    result.text += delta
                case let .error(error):
                    result.error = String(describing: error).prefix(120).description
                default:
                    break
                }
            }
        } catch {
            result.error = result.error ?? String(describing: error).prefix(120).description
        }
        let end = clock.now
        result.firstTokenMs = first.map { Self.ms($0 - started) } ?? -1
        result.afterFirstToken = first.map { end - $0 } ?? .zero
        return result
    }

    private static func stop(
        _ provider: any LLMProvider,
        clock: ContinuousClock
    ) async -> (stopMs: Int, eventsAfter: Int, error: String?) {
        let session = Self.session(provider, tools: [])
        let seen = Seen()
        let turn = Task {
            await seen.read(session.send(.user("Describe a long walk through Lisbon in ten sentences.")))
        }
        for _ in 0..<12000 where seen.text.isEmpty && !seen.done {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let asked = clock.now
        _ = await session.suspend()
        let stopMs = Self.ms(clock.now - asked)
        let atStop = seen.events
        try? await Task.sleep(for: .milliseconds(500))
        let after = seen.events - atStop
        await session.wake()
        await turn.value
        return (stopMs, after, seen.error)
    }

    private static func ms(_ duration: Duration) -> Int {
        Int(Self.seconds(duration) * 1000)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

// MARK: - ProofNoteTool

@available(iOS 27.0, macOS 27.0, *)
@Generable
struct ProofNoteInput: Codable {
    @Guide(description: "The note's text")
    var text: String
}

struct ProofNoteOutput: Codable, Equatable, Sendable {
    let saved: Bool
}

@available(iOS 27.0, macOS 27.0, *)
struct ProofNoteTool: GenerableTool {
    typealias Input = ProofNoteInput
    typealias Output = ProofNoteOutput

    static let name = "notes__add_note"
    static let description = "Save a note for the user."
    static let inputSchema = JSONSchema.object(
        properties: ["text": .string(description: "The note's text")],
        required: ["text"]
    )

    let log: NoteLog

    func call(_ input: ProofNoteInput, context _: ToolContext) async throws -> ProofNoteOutput {
        self.log.add(input.text)
        return ProofNoteOutput(saved: true)
    }
}

// MARK: - NoteLog

final class NoteLog: @unchecked Sendable {
    // MARK: Internal

    var count: Int {
        self.lock.withLock { self.notes.count }
    }

    func add(_ note: String) {
        self.lock.withLock { self.notes.append(note) }
    }

    // MARK: Private

    private let lock = NSLock()
    private var notes: [String] = []
}

// MARK: - Seen

private final class Seen: @unchecked Sendable {
    // MARK: Internal

    var text: String {
        self.lock.withLock { self.collected }
    }

    var events: Int {
        self.lock.withLock { self.count }
    }

    var error: String? {
        self.lock.withLock { self.failure }
    }

    var done: Bool {
        self.lock.withLock { self.finished }
    }

    func read(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async {
        do {
            for try await event in stream {
                self.lock.withLock {
                    self.count += 1
                    if case let .textDelta(delta) = event {
                        self.collected += delta
                    }
                }
            }
        } catch {
            self.lock.withLock { self.failure = String(describing: error) }
        }
        self.lock.withLock { self.finished = true }
    }

    // MARK: Private

    private let lock = NSLock()
    private var collected = ""
    private var count = 0
    private var failure: String?
    private var finished = false
}
