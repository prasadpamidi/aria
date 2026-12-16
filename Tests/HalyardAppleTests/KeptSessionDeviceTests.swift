#if canImport(FoundationModels)

    import Halyard
    import FoundationModels
    import XCTest

    // MARK: - KeptSessionDeviceTests

    /// H2 probe, before any fix: does keeping one `LanguageModelSession`
    /// across turns make the on-device model faster than building a new
    /// session from the same transcript every turn, as Halyard's provider
    /// does today? And does `prewarm()` while the user types shorten the
    /// first turn?
    ///
    /// Plain Foundation Models, no Halyard stack, so the numbers are the
    /// mechanism's alone. Each arm runs the same 12 growing turns;
    /// arms are interleaved (rebuilt, kept, kept, rebuilt) so drift
    /// from heat cancels. Time to first token is from the send to the
    /// first non-empty snapshot.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testKeptSessionOnDevice suite:KeptSessionDeviceTests`.
    @available(iOS 26.0, macOS 26.0, *)
    final class KeptSessionDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testKeptSessionOnDevice() async throws {
            var lines = [
                "## Kept vs rebuilt model session on device (H2 probe)",
                "",
                "\(Self.prompts.count) turns per run. TTFT = send to first text. "
                    + "Turn 1 of the prewarm arms waits \(Self.typingPause) after `prewarm()` before sending, "
                    + "as a user typing would.",
                "",
                "| Arm | Turn 1 TTFT ms | Later TTFT ms (median) | Last-3 TTFT ms (median) | ms/turn | Errors | Thermal |",
                "| --- | --- | --- | --- | --- | --- | --- |",
            ]
            var detail: [String] = ["", "TTFT per turn (ms):", ""]
            for arm in [Arm.rebuilt, .kept, .keptPrewarmed, .rebuiltPrewarmed, .rebuiltPrewarmed, .keptPrewarmed, .kept, .rebuilt] {
                let run = await Self.run(arm)
                lines.append(run.row)
                detail.append("- \(arm.rawValue): " + run.ttfts.map(String.init).joined(separator: ", "))
            }
            let markdown = (lines + detail).joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        // MARK: Private

        private enum Arm: String {
            /// A new session from the previous transcript every turn:
            /// what `FoundationModelsProvider` does today.
            case rebuilt
            /// One session, each turn appended.
            case kept
            case rebuiltPrewarmed = "rebuilt + prewarm"
            case keptPrewarmed = "kept + prewarm"

            var keeps: Bool {
                self == .kept || self == .keptPrewarmed
            }

            var prewarms: Bool {
                self == .rebuiltPrewarmed || self == .keptPrewarmed
            }
        }

        private static let typingPause: Duration = .seconds(2)

        private static let instructions = """
        You are a concise, helpful assistant on a phone. Answer in two or three sentences. \
        Remember what the user tells you about themselves and use it in later answers.
        """

        private static let prompts = [
            "Hi! I'm planning a week in Lisbon in May with my partner. We love food and walking.",
            "What neighbourhoods should we stay in?",
            "We're vegetarian. Any dishes we should look for?",
            "How do we get from the airport to the centre?",
            "Is it worth a day trip to Sintra?",
            "What should we pack for the weather?",
            "My partner gets seasick. Is the ferry to Cacilhas rough?",
            "Suggest a relaxed plan for our first day.",
            "What's a good spot for sunset?",
            "Any tips for avoiding crowds at the tram 28?",
            "Remind me: what did I say about our diet, and what dish did you suggest?",
            "Summarise our plan in three bullet points.",
        ]

        private static func run(_ arm: Arm) async -> (row: String, ttfts: [Int]) {
            var ttfts: [Int] = []
            var errors = 0
            let options = GenerationOptions(maximumResponseTokens: 160)
            var session = LanguageModelSession(instructions: Self.instructions)
            let started = ContinuousClock.now
            for (index, prompt) in Self.prompts.enumerated() {
                if index == 0, arm.prewarms {
                    session.prewarm()
                    try? await Task.sleep(for: Self.typingPause)
                } else if index > 0, !arm.keeps {
                    session = LanguageModelSession(transcript: session.transcript)
                }
                let sent = ContinuousClock.now
                var first: Duration?
                do {
                    for try await snapshot in session.streamResponse(to: prompt, options: options) {
                        if first == nil, !String(describing: snapshot.content).isEmpty {
                            first = ContinuousClock.now - sent
                        }
                    }
                } catch {
                    errors += 1
                    // Keep going on a fresh session over what was kept.
                    session = LanguageModelSession(transcript: session.transcript)
                }
                ttfts.append(Self.milliseconds(first ?? (ContinuousClock.now - sent)))
            }
            let total = ContinuousClock.now - started
            let typing = arm.prewarms ? Self.typingPause : .zero
            let perTurn = Self.milliseconds((total - typing) / Self.prompts.count)
            let later = Array(ttfts.dropFirst())
            let row = "| \(arm.rawValue) | \(ttfts.first ?? 0) | \(Self.median(later)) | "
                + "\(Self.median(Array(ttfts.suffix(3)))) | \(perTurn) | \(errors) | "
                + "\(Self.thermal()) |"
            return (row, ttfts)
        }

        private static func milliseconds(_ duration: Duration) -> Int {
            Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
        }

        private static func median(_ values: [Int]) -> Int {
            guard !values.isEmpty else {
                return 0
            }
            return values.sorted()[values.count / 2]
        }

        private static func thermal() -> String {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: "nominal"
            case .fair: "fair"
            case .serious: "serious"
            case .critical: "critical"
            @unknown default: "unknown"
            }
        }
    }

#endif
