#if ARIA_MLX
    #if canImport(MLXLMCommon)
        import Aria
        import MLXLMCommon
        import XCTest
        @testable import AriaMLX

        final class MLXEngineTests: XCTestCase {
            private let tooled = MLXModelCapabilities.qwen25Instruct1_5B4bit

            func testAutomaticPicksAppleWhenTypedToolsAreGiven() {
                XCTAssertTrue(tooled.supportsTools)
                XCTAssertEqual(
                    MLXProviders.resolve(.automatic, entry: tooled, hasTypedTools: true, appleAvailable: true),
                    .apple
                )
            }

            func testAutomaticKeepsAriaWhenToolsCouldNotRunOnApplesPath() {
                // Tools passed only as definitions never run on a
                // Foundation Models path, so the model would lose them.
                XCTAssertEqual(
                    MLXProviders.resolve(.automatic, entry: tooled, hasTypedTools: false, appleAvailable: true),
                    .aria
                )
            }

            func testAppleFallsBackToAriaBelowTheSDK() {
                XCTAssertEqual(
                    MLXProviders.resolve(.apple, entry: tooled, hasTypedTools: true, appleAvailable: false),
                    .aria
                )
                XCTAssertEqual(
                    MLXProviders.resolve(.automatic, entry: tooled, hasTypedTools: true, appleAvailable: false),
                    .aria
                )
            }

            func testAriaIsAlwaysAria() {
                XCTAssertEqual(
                    MLXProviders.resolve(.aria, entry: tooled, hasTypedTools: true, appleAvailable: true),
                    .aria
                )
            }

            func testRequestOptionsOverrideProviderDefaults() {
                let base = GenerateParameters(maxTokens: 2048, temperature: 0.6)
                let applied = MLXProvider.parameters(
                    base,
                    applying: Aria.GenerationOptions(temperature: 0.2, topP: 0.9, maxTokens: 300)
                )
                XCTAssertEqual(applied.maxTokens, 300)
                XCTAssertEqual(applied.temperature, 0.2, accuracy: 0.0001)
                XCTAssertEqual(applied.topP, 0.9, accuracy: 0.0001)
            }

            func testUnsetOptionsKeepProviderDefaults() {
                let base = GenerateParameters(maxTokens: 2048, temperature: 0.6)
                let applied = MLXProvider.parameters(base, applying: Aria.GenerationOptions())
                XCTAssertEqual(applied.maxTokens, 2048)
                XCTAssertEqual(applied.temperature, 0.6, accuracy: 0.0001)
            }
        }
    #endif
#endif
