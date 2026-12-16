#if HALYARD_MLX
    #if canImport(MLXLMCommon)
        import XCTest
        @testable import HalyardMLX

        final class MLXPrefixPlanTests: XCTestCase {
            private let history = Array(0 ..< 100)

            func testFollowUpReusesTheWholeEarlierPrompt() {
                let plan = MLXPrefixPlan.plan(cached: history, prompt: history + [500, 501, 502])
                XCTAssertEqual(plan, MLXPrefixPlan(reused: 100, trim: 0))
            }

            func testDivergingPromptTrimsBackToTheSharedPrefix() {
                // A window trim or summary changed the prompt after token 40.
                let prompt = Array(0 ..< 40) + [900, 901] + Array(40 ..< 60)
                let plan = MLXPrefixPlan.plan(cached: history, prompt: prompt)
                XCTAssertEqual(plan, MLXPrefixPlan(reused: 40, trim: 60))
            }

            func testIdenticalPromptStillLeavesOneTokenToPrefill() {
                let plan = MLXPrefixPlan.plan(cached: history, prompt: history)
                XCTAssertEqual(plan, MLXPrefixPlan(reused: 99, trim: 1))
            }

            func testShortSharedPrefixIsNotWorthACache() {
                let prompt = Array(0 ..< 10) + Array(1000 ..< 1100)
                XCTAssertNil(MLXPrefixPlan.plan(cached: history, prompt: prompt))
            }

            func testNewSystemPromptReusesNothing() {
                XCTAssertNil(MLXPrefixPlan.plan(cached: history, prompt: [7] + history))
            }

            func testEmptyCacheReusesNothing() {
                XCTAssertNil(MLXPrefixPlan.plan(cached: [], prompt: history))
            }
        }
    #endif
#endif
