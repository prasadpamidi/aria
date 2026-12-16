#if canImport(FoundationModels) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import FoundationModels
    import XCTest
    @testable import Halyard
    @testable import HalyardApple

    @available(iOS 26.0, macOS 26.0, *)
    final class FoundationModelsErrorMapperTests: XCTestCase {
        override func setUpWithError() throws {
            guard #available(iOS 26.0, macOS 26.0, *) else {
                throw XCTSkip("Requires iOS 26 / macOS 26 runtime")
            }
        }

        func testCancellationStaysCancellation() {
            XCTAssertEqual(
                FoundationModelsErrorMapper.map(CancellationError()),
                .cancelled
            )
        }

        func testExistingAgentErrorPassesThroughUnchanged() {
            let expected = AgentError.configurationInvalid("bad configuration")
            XCTAssertEqual(FoundationModelsErrorMapper.map(expected), expected)
        }

        func testUnknownErrorPreservesTypeAndMessage() {
            let mapped = FoundationModelsErrorMapper.map(TestError.failure)
            guard case let .providerRejected(failure) = mapped else {
                return XCTFail("Expected typed provider rejection, got \(mapped)")
            }

            XCTAssertEqual(failure.kind, .unknown)
            XCTAssertEqual(failure.underlying?.typeName, "TestError")
            XCTAssertTrue(failure.underlying?.message.contains("failure") == true)
        }

        /// A2: Private Cloud Compute refusing the process's session (no
        /// entitlement) is the model being unavailable, an outage.
        func testRefusedSessionIsUnavailable() {
            let refused = NSError(
                domain: "ModelManagerServices.ModelManagerError",
                code: 1046,
                userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"]
            )
            XCTAssertEqual(FoundationModelsErrorMapper.map(refused).failureKind, .providerUnavailable)
        }

        func testUnavailableReasonsMapToActionableKinds() {
            XCTAssertEqual(
                FoundationModelsErrorMapper.mapUnavailable(.deviceNotEligible).failureKind,
                .providerUnavailable
            )
            XCTAssertEqual(
                FoundationModelsErrorMapper.mapUnavailable(.appleIntelligenceNotEnabled).failureKind,
                .providerUnavailable
            )
            XCTAssertEqual(
                FoundationModelsErrorMapper.mapUnavailable(.modelNotReady).failureKind,
                .assetsUnavailable
            )
        }

        #if compiler(>=6.4)
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            func testLanguageModelErrorsMapToStableKinds() throws {
                guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
                    throw XCTSkip("Requires iOS 27 / macOS 27 runtime")
                }
                let cases: [(any Error, ProviderFailureKind)] = [
                    (
                        LanguageModelError.contextSizeExceeded(.init(
                            contextSize: 4096,
                            tokenCount: 4097,
                            debugDescription: "too many tokens"
                        )),
                        .contextWindowExceeded
                    ),
                    (
                        LanguageModelError.rateLimited(.init(
                            resetDate: nil,
                            debugDescription: "slow down"
                        )),
                        .rateLimited
                    ),
                    (
                        LanguageModelError.guardrailViolation(.init(
                            debugDescription: "guardrail"
                        )),
                        .safetyRejected
                    ),
                    (
                        LanguageModelError.refusal(.init(
                            explanation: "cannot comply",
                            debugDescription: "refused"
                        )),
                        .safetyRejected
                    ),
                    (
                        LanguageModelError.unsupportedCapability(.init(
                            capability: .vision,
                            debugDescription: "no images"
                        )),
                        .unsupportedCapability
                    ),
                    (
                        LanguageModelError.unsupportedTranscriptContent(.init(
                            unsupportedContent: [],
                            debugDescription: "bad transcript"
                        )),
                        .unsupportedTranscript
                    ),
                    (
                        LanguageModelError.unsupportedGenerationGuide(.init(
                            schemaName: "Food",
                            debugDescription: "bad guide"
                        )),
                        .unsupportedGenerationGuide
                    ),
                    (
                        LanguageModelError.unsupportedLanguageOrLocale(.init(
                            languageCode: .english,
                            debugDescription: "unsupported language"
                        )),
                        .unsupportedLanguageOrLocale
                    ),
                    (
                        LanguageModelError.timeout(.init(debugDescription: "timed out")),
                        .timedOut
                    ),
                ]

                for (error, expectedKind) in cases {
                    XCTAssertEqual(
                        FoundationModelsErrorMapper.map(error).failureKind,
                        expectedKind
                    )
                }
            }

            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            func testSystemAndSessionErrorsMapToStableKinds() throws {
                guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
                    throw XCTSkip("Requires iOS 27 / macOS 27 runtime")
                }
                let cases: [(any Error, ProviderFailureKind)] = [
                    (
                        SystemLanguageModel.Error.assetsUnavailable(.init(
                            debugDescription: "assets missing"
                        )),
                        .assetsUnavailable
                    ),
                    (LanguageModelSession.Error.concurrentRequests, .sessionConflict),
                    (LanguageModelSession.Error.transcriptMutationWhileResponding, .transcriptMutation),
                ]

                for (error, expectedKind) in cases {
                    XCTAssertEqual(
                        FoundationModelsErrorMapper.map(error).failureKind,
                        expectedKind
                    )
                }
            }

            /// A2: Private Cloud Compute's failures are outages, with the
            /// reset date kept, and a rate limit keeps its reset too.
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            func testPrivateCloudErrorsMapToOutages() throws {
                guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
                    throw XCTSkip("Requires iOS 27 / macOS 27 runtime")
                }
                let reset = Date(timeIntervalSinceNow: 3600)
                let cases: [OutageCase] = [
                    OutageCase(
                        error: PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(
                            resetDate: reset,
                            debugDescription: "quota"
                        )),
                        kind: .quotaExceeded,
                        reset: reset
                    ),
                    OutageCase(
                        error: PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "offline")),
                        kind: .networkUnavailable,
                        reset: nil
                    ),
                    OutageCase(
                        error: PrivateCloudComputeLanguageModel.Error.serviceUnavailable(.init(debugDescription: "down")),
                        kind: .serviceUnavailable,
                        reset: nil
                    ),
                    OutageCase(
                        error: LanguageModelError.rateLimited(.init(resetDate: reset, debugDescription: "slow down")),
                        kind: .rateLimited,
                        reset: reset
                    ),
                ]
                for outage in cases {
                    let mapped = FoundationModelsErrorMapper.map(outage.error)
                    guard case let .providerRejected(failure) = mapped else {
                        XCTFail("Expected a provider rejection, got \(mapped)")
                        continue
                    }
                    XCTAssertEqual(failure.kind, outage.kind)
                    XCTAssertTrue(failure.kind.isOutage)
                    XCTAssertEqual(failure.retryAfter, outage.reset)
                }
                XCTAssertEqual(
                    FoundationModelsErrorMapper.mapPrivateCloudAvailability(
                        PrivateCloudComputeLanguageModel.Availability.unavailable(.deviceNotEligible)
                    )?.failureKind,
                    .providerUnavailable
                )
                XCTAssertNil(FoundationModelsErrorMapper.mapPrivateCloudAvailability(.available))
            }
        #endif
    }

    private extension AgentError {
        var failureKind: ProviderFailureKind? {
            guard case let .providerRejected(failure) = self else {
                return nil
            }
            return failure.kind
        }
    }

    private struct OutageCase {
        let error: any Error
        let kind: ProviderFailureKind
        let reset: Date?
    }

    private enum TestError: Error {
        case failure
    }

#endif
