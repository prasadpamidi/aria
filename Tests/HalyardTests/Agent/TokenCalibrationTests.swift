@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - TokenCalibrationTests

/// A1: estimates learn the model's own token counts.
@Suite("Token calibration learns the model's counts")
struct TokenCalibrationTests {
    // MARK: Internal

    @Test("Before any sample the calibrated counter counts as its base")
    func identityBeforeSamples() {
        let base = HeuristicTokenCounter()
        let counter = CalibratedTokenCounter(base: base, calibration: TokenCalibration())
        #expect(counter.count(text: "Hello there, how are you?") == base.count(text: "Hello there, how are you?"))
        #expect(counter.perRequestTokens == 0)
    }

    @Test("A fixed cost plus a scale is recovered from samples of different sizes")
    func fitsScaleAndOverhead() {
        let calibration = TokenCalibration()
        for estimate in [400, 700, 900, 1200, 1500, 2200, 2600, 3000] {
            calibration.record(estimate: estimate, actual: Int(Double(estimate) * 1.3) + 40)
        }
        let fit = calibration.fit
        #expect(abs(fit.scale - 1.3) < 0.01)
        #expect(abs(fit.overhead - 40) <= 1)
        #expect(fit.samples == 8)
    }

    @Test("A line from too few samples is not trusted: the ratio is used")
    func fewSamplesUseRatio() {
        let calibration = TokenCalibration()
        for estimate in [400, 900, 1500, 3000] {
            calibration.record(estimate: estimate, actual: Int(Double(estimate) * 1.3) + 40)
        }
        #expect(calibration.fit.overhead == 0)
    }

    @Test("Samples of one size give a ratio, held to the allowed range")
    func ratioWhenSizesAgree() {
        let calibration = TokenCalibration()
        for _ in 0..<4 {
            calibration.record(estimate: 1000, actual: 1200)
        }
        #expect(abs(calibration.fit.scale - 1.2) < 0.001)
        #expect(calibration.fit.overhead == 0)
        let wild = TokenCalibration()
        for _ in 0..<3 {
            wild.record(estimate: 100, actual: 10000)
        }
        #expect(wild.fit.scale == 3.0)
    }

    @Test("A sample priced with a calibrated counter is undone before it is fitted")
    func calibratedSampleIsUndone() {
        let calibration = TokenCalibration()
        let fit = TokenCalibration.Fit(scale: 1.5, overhead: 20, samples: 3)
        // 1,000 estimated tokens became 1,520 under the fit.
        for _ in 0..<3 {
            calibration.record(calibrated: 1520, under: fit, actual: 1300)
        }
        #expect(abs(calibration.fit.scale - 1.3) < 0.001)
    }

    @Test("A few low samples never price below the estimate; the first ones change nothing")
    func fewSamplesStayOnTheSafeSide() {
        let calibration = TokenCalibration()
        calibration.record(estimate: 600, actual: 330)
        calibration.record(estimate: 600, actual: 320)
        #expect(calibration.fit.scale == 1)
        calibration.record(estimate: 600, actual: 310)
        #expect(calibration.fit.scale == 1)
        for _ in 0..<5 {
            calibration.record(estimate: 600, actual: 300)
        }
        #expect(calibration.fit.scale < 0.6)
    }

    @Test("The agent feeds reported input tokens to the calibration and the assembler holds back the fixed cost")
    func agentRecordsReportedUsage() async throws {
        let calibration = TokenCalibration()
        let assembler = DefaultContextAssembler(tokenCounter: CalibratedTokenCounter(calibration: calibration))
        let provider = ReportsInput(MockLLMProvider(scenes: [.text("One."), .text("Two.")]), input: 500)
        for user in ["First question", "Second question, a little longer than the first"] {
            let agent = Agent(config: AgentConfig(
                provider: provider,
                contextAssembler: assembler,
                contextBudget: ContextBudget(total: 4096),
                tokenCalibration: calibration
            ))
            for try await _ in agent.stream(.message(.user(user))) {}
        }
        #expect(calibration.fit.samples == 2)
    }

    // MARK: Private

    /// `base`, reporting a fixed input count on every call.
    private final class ReportsInput: LLMProvider, @unchecked Sendable {
        init(_ base: MockLLMProvider, input: Int) {
            self.base = base
            self.input = input
        }

        var capabilities: ProviderCapabilities {
            self.base.capabilities
        }

        func stream(
            messages: [Message],
            tools: [ToolDefinition],
            options: GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            let scene = self.base.stream(messages: messages, tools: tools, options: options)
            let input = self.input
            return AsyncThrowingStream { continuation in
                Task {
                    do {
                        for try await event in scene {
                            continuation.yield(event)
                        }
                        continuation.yield(.usage(TokenUsage(inputTokens: input, outputTokens: 1)))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
        }

        private let base: MockLLMProvider
        private let input: Int
    }
}
