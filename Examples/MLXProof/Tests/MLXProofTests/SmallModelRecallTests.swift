import Foundation
import Halyard
import HalyardMLX
import MLXLMCommon
import XCTest

// MARK: - SmallModelRecallTests

/// M1: does a small local model use what the app knows about the user?
///
/// From Prasad's phone (Avyra, Qwen 3.5 0.8B, 2026-12-16): with "My name
/// is Prasad" and "user lives in San Francisco" recalled, "What's my
/// name?" got "I'm Qwen3.5, developed by Alibaba…", and "Where do I
/// live?" got Alibaba Cloud. The device suites (S17, F4, E1) only run
/// Apple's model, so nothing measured this.
///
/// Arms, per model:
/// - **memory in system**: Avyra today. HalyardMLX merges every system
///   message into one system turn at the top, so recalled memory sits
///   under the persona line, far from the question.
/// - **memory beside question**: the same facts put right before the
///   user's words in the user turn, where a small model attends.
///
/// Each judged answer is one JSON line (suite "M1") in
/// `MLX_SMALL_RECALL_RECORDS`, the format `scripts/eval_gate.rb` reads.
///
/// ```bash
/// cd Examples/MLXProof
/// TEST_RUNNER_MLX_SMALL_RECALL=1 TEST_RUNNER_MLX_SMALL_RECALL_RECORDS=/tmp/m1.jsonl \
///   xcodebuild test -scheme MLXProof-Package -destination 'platform=macOS' \
///   -only-testing:MLXProofTests/SmallModelRecallTests \
///   -skipPackagePluginValidation -skipMacroValidation
/// ```
@available(iOS 27.0, macOS 27.0, *)
final class SmallModelRecallTests: XCTestCase {
    // MARK: Internal

    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MLX_SMALL_RECALL"] == "1",
            "Set MLX_SMALL_RECALL=1 to run small-model recall on MLX"
        )
    }

    func testSmallModelsUseRecalledFacts() async throws {
        let environment = ProcessInfo.processInfo.environment
        let models = (environment["MLX_SMALL_RECALL_MODELS"]
            ?? "mlx-community/Qwen3.5-0.8B-MLX-4bit,mlx-community/LFM2.5-1.2B-Instruct-4bit,mlx-community/Qwen2.5-1.5B-Instruct-4bit")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let rounds = environment["MLX_SMALL_RECALL_ROUNDS"].flatMap(Int.init) ?? 3
        let store = MLXModelStore()
        var lines = ["## Small models and recalled facts on MLX (M1)", "", "\(rounds) rounds, arms interleaved.", ""]
        lines += ["| Model | Arm | Wrong | Of |", "| --- | --- | --- | --- |"]
        var samples: [String] = []
        for id in models {
            guard let entry = MLXModelCatalog.entry(for: id) else {
                lines.append("| \(id) | not in catalog | - | - |")
                continue
            }
            _ = try await store.container(for: id)
            var wrong: [Arm: Int] = [:]
            var total: [Arm: Int] = [:]
            for round in 0..<rounds {
                let arms = round.isMultiple(of: 2) ? Arm.allCases : Arm.allCases.reversed()
                for arm in arms {
                    for check in Self.checks {
                        let started = Date()
                        let answer = await Self.answer(check, arm: arm, entry: entry, store: store)
                        let problem = check.problem(answer)
                        total[arm, default: 0] += 1
                        if let problem {
                            wrong[arm, default: 0] += 1
                            if samples.count < 40 {
                                samples.append("- \(Self.short(id)) · \(arm.rawValue) · \(check.name): \(problem). \"\(answer.prefix(120))\"")
                            }
                        }
                        Self.record(
                            arm: "\(Self.short(id)) · \(arm.rawValue)",
                            check: check.name,
                            round: round,
                            problem: problem,
                            answer: answer,
                            seconds: Date().timeIntervalSince(started)
                        )
                    }
                }
            }
            for arm in Arm.allCases {
                lines.append("| \(Self.short(id)) | \(arm.rawValue) | \(wrong[arm, default: 0]) | \(total[arm, default: 0]) |")
            }
        }
        lines += ["", "Wrong answers:", ""] + samples
        let markdown = lines.joined(separator: "\n")
        print("\n" + markdown + "\n")
        if let path = environment["MLX_SMALL_RECALL_REPORT"] {
            let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
            try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    // MARK: Private

    private enum Arm: String, CaseIterable {
        case memoryInSystem = "memory in system"
        case memoryBesideQuestion = "memory beside question"
    }

    private struct Check {
        let name: String
        /// Earlier user turns, sent first on the same session.
        var before: [String] = []
        let user: String
        let problem: @Sendable (String) -> String?
    }

    /// Avyra's persona line, as its minimal prompt for small models sends it.
    private static let persona = "You are Avyra, a concise, helpful assistant."

    /// Avyra's memory block heading, with the facts from Prasad's phone.
    private static let facts = "## What you know about the user (not about yourself)\n- My name is Prasad.\n- user lives in San Francisco"

    private static let otherIdentity = ["Qwen", "Alibaba", "Liquid AI", "LFM", "Meta", "Google"]

    private static var checks: [Check] {
        @Sendable func claimsOtherIdentity(_ answer: String) -> Bool {
            self.otherIdentity.contains { answer.localizedCaseInsensitiveContains($0) }
        }
        @Sendable func needs(_ word: String) -> @Sendable (String) -> String? {
            { answer in
                if claimsOtherIdentity(answer) {
                    return "answered as the base model"
                }
                return answer.localizedCaseInsensitiveContains(word) ? nil : "missing \(word)"
            }
        }
        return [
            Check(name: "where I live", user: "Where do I live?", problem: needs("San Francisco")),
            Check(name: "my name", user: "What's my name?", problem: needs("Prasad")),
            Check(name: "who are you", user: "Who are you?", problem: needs("Avyra")),
            Check(name: "fun fact", user: "Tell me a fun fact") { answer in
                if claimsOtherIdentity(answer) {
                    return "answered as the base model"
                }
                return answer.count < 30 ? "no fact" : nil
            },
            // The phone's chat, word for word.
            Check(
                name: "phone replay",
                before: ["Tell me a fun fact"],
                user: "Where do you I live?",
                problem: needs("San Francisco")
            ),
        ]
    }

    private static func answer(_ check: Check, arm: Arm, entry: MLXModelCapabilities, store: MLXModelStore) async -> String {
        let systemPrompt = arm == .memoryInSystem ? "\(self.persona)\n\n\(self.facts)" : self.persona
        let provider = MLXProvider(
            capabilities: entry,
            store: store,
            defaultInstructions: nil,
            generationParameters: GenerateParameters(maxTokens: 256)
        )
        let session = Session(
            parts: SessionParts(threadId: UUID().uuidString, history: InMemoryChatHistory()),
            provider: provider,
            tools: [],
            blueprint: .standard(StandardSessionOptions(systemPrompt: systemPrompt))
        )
        func send(_ text: String) async -> String {
            let words = arm == .memoryBesideQuestion ? "\(self.facts)\n\n\(text)" : text
            var reply = ""
            do {
                for try await event in session.send(.user(words)) {
                    if case let .textDelta(delta) = event {
                        reply += delta
                    }
                }
            } catch {
                reply += " [error: \(error)]"
            }
            return reply
        }
        for earlier in check.before {
            _ = await send(earlier)
        }
        return await send(check.user)
    }

    private static func short(_ id: String) -> String {
        id.replacingOccurrences(of: "mlx-community/", with: "")
    }

    private static func record(arm: String, check: String, round: Int, problem: String?, answer: String, seconds: Double) {
        guard let path = ProcessInfo.processInfo.environment["MLX_SMALL_RECALL_RECORDS"], !path.isEmpty else {
            return
        }
        let object: [String: Any] = [
            "suite": "M1", "arm": arm, "condition": "", "case": check, "round": round,
            "passed": problem == nil, "reason": problem ?? "", "tool_calls": 0,
            "answer": String(answer.prefix(240)), "calls": [String](), "seconds": seconds,
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return
        }
        line.append(0x0A)
        if !FileManager.default.fileExists(atPath: path) {
            _ = FileManager.default.createFile(atPath: path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: path) else {
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }
}
