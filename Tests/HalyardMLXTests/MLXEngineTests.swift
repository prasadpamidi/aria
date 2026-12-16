#if HALYARD_MLX
    #if canImport(MLXLMCommon)
        import Halyard
        import MLXLMCommon
        import XCTest
        @testable import HalyardMLX

        final class MLXEngineTests: XCTestCase {
            private let tooled = MLXModelCapabilities.qwen25Instruct1_5B4bit

            func testAutomaticPicksAppleWhenTypedToolsAreGiven() {
                XCTAssertTrue(tooled.supportsTools)
                XCTAssertEqual(
                    MLXProviders.resolve(.automatic, entry: tooled, hasTypedTools: true, appleAvailable: true),
                    .apple
                )
            }

            func testAutomaticKeepsHalyardWhenToolsCouldNotRunOnApplesPath() {
                // Tools passed only as definitions never run on a
                // Foundation Models path, so the model would lose them.
                XCTAssertEqual(
                    MLXProviders.resolve(.automatic, entry: tooled, hasTypedTools: false, appleAvailable: true),
                    .halyard
                )
            }

            func testAppleFallsBackToHalyardBelowTheSDK() {
                XCTAssertEqual(
                    MLXProviders.resolve(.apple, entry: tooled, hasTypedTools: true, appleAvailable: false),
                    .halyard
                )
                XCTAssertEqual(
                    MLXProviders.resolve(.automatic, entry: tooled, hasTypedTools: true, appleAvailable: false),
                    .halyard
                )
            }

            func testHalyardIsAlwaysHalyard() {
                XCTAssertEqual(
                    MLXProviders.resolve(.halyard, entry: tooled, hasTypedTools: true, appleAvailable: true),
                    .halyard
                )
            }

            func testRequestOptionsOverrideProviderDefaults() {
                let base = GenerateParameters(maxTokens: 2048, temperature: 0.6)
                let applied = MLXProvider.parameters(
                    base,
                    applying: Halyard.GenerationOptions(temperature: 0.2, topP: 0.9, maxTokens: 300)
                )
                XCTAssertEqual(applied.maxTokens, 300)
                XCTAssertEqual(applied.temperature, 0.2, accuracy: 0.0001)
                XCTAssertEqual(applied.topP, 0.9, accuracy: 0.0001)
            }

            func testUnsetOptionsKeepProviderDefaults() {
                let base = GenerateParameters(maxTokens: 2048, temperature: 0.6)
                let applied = MLXProvider.parameters(base, applying: Halyard.GenerationOptions())
                XCTAssertEqual(applied.maxTokens, 2048)
                XCTAssertEqual(applied.temperature, 0.6, accuracy: 0.0001)
            }
        }
    #endif
#endif
