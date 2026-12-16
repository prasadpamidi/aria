#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import Halyard

    @available(iOS 26.0, macOS 26.0, *)
    enum FoundationModelsErrorMapper {
        // MARK: Internal

        static func map(_ error: any Error) -> AgentError {
            if error is CancellationError {
                return .cancelled
            }
            if let agentError = error as? AgentError {
                return agentError
            }

            #if compiler(>=6.4)
                if #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *),
                   let mapped = mapCurrent(error) {
                    return mapped
                }
            #endif

            if let error = error as? LanguageModelSession.GenerationError {
                return self.mapLegacy(error)
            }
            return self.rejected(.unknown, error)
        }

        static func mapUnavailable(
            _ reason: SystemLanguageModel.Availability.UnavailableReason
        ) -> AgentError {
            switch reason {
            case .deviceNotEligible, .appleIntelligenceNotEnabled:
                self.rejected(
                    .providerUnavailable,
                    message: "Foundation Models is unavailable: \(String(describing: reason))"
                )
            case .modelNotReady:
                self.rejected(
                    .assetsUnavailable,
                    message: "Foundation Models assets are not ready"
                )
            @unknown default:
                self.rejected(
                    .providerUnavailable,
                    message: "Foundation Models availability is unknown"
                )
            }
        }

        /// The model service refused to open a session for this process
        /// (A2). On the Mac a test host without Private Cloud Compute's
        /// entitlement saw `availability == .available`, then every
        /// request failed as `LanguageModelError` -1 wrapping
        /// `ModelManagerError` 1046, "Operation not permitted". The model
        /// can't serve this app, so another one should answer.
        static func isRefusedSession(_ lowered: String) -> Bool {
            lowered.contains("operation not permitted")
                || (lowered.contains("modelmanagererror") && lowered.contains("1046"))
        }

        // MARK: Private

        private static func mapLegacy(
            _ error: LanguageModelSession.GenerationError
        ) -> AgentError {
            let kind: ProviderFailureKind =
                switch error {
                case .exceededContextWindowSize:
                    .contextWindowExceeded
                case .assetsUnavailable:
                    .assetsUnavailable
                case .guardrailViolation, .refusal:
                    .safetyRejected
                case .unsupportedGuide:
                    .unsupportedGenerationGuide
                case .unsupportedLanguageOrLocale:
                    .unsupportedLanguageOrLocale
                case .decodingFailure:
                    .invalidOutput
                case .rateLimited:
                    .rateLimited
                case .concurrentRequests:
                    .sessionConflict
                @unknown default:
                    .unknown
                }
            return self.rejected(kind, error)
        }

        #if compiler(>=6.4)
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            private static func mapCurrent(_ error: any Error) -> AgentError? {
                if let error = error as? PrivateCloudComputeLanguageModel.Error {
                    return self.mapPrivateCloud(error)
                }
                if let error = error as? LanguageModelError {
                    if case let .rateLimited(limit) = error {
                        return self.rejected(.rateLimited, error, retryAfter: limit.resetDate)
                    }
                    let kind: ProviderFailureKind =
                        switch error {
                        case .contextSizeExceeded:
                            .contextWindowExceeded
                        case .rateLimited:
                            .rateLimited
                        case .guardrailViolation, .refusal:
                            .safetyRejected
                        case .unsupportedCapability:
                            .unsupportedCapability
                        case .unsupportedTranscriptContent:
                            .unsupportedTranscript
                        case .unsupportedGenerationGuide:
                            .unsupportedGenerationGuide
                        case .unsupportedLanguageOrLocale:
                            .unsupportedLanguageOrLocale
                        case .timeout:
                            .timedOut
                        @unknown default:
                            .unknown
                        }
                    return self.rejected(kind, error)
                }
                if let error = error as? SystemLanguageModel.Error {
                    switch error {
                    case .assetsUnavailable:
                        return self.rejected(.assetsUnavailable, error)
                    @unknown default:
                        return self.rejected(.unknown, error)
                    }
                }
                if let error = error as? LanguageModelSession.Error {
                    switch error {
                    case .concurrentRequests:
                        return self.rejected(.sessionConflict, error)
                    case .transcriptMutationWhileResponding:
                        return self.rejected(.transcriptMutation, error)
                    @unknown default:
                        return self.rejected(.unknown, error)
                    }
                }
                return nil
            }

            /// Private Cloud Compute's own failures (A2): out of quota until
            /// a reset, the network, or the service. Each says the model
            /// can't serve requests now, so a fallback takes the turn.
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            static func mapPrivateCloud(_ error: PrivateCloudComputeLanguageModel.Error) -> AgentError {
                switch error {
                case let .quotaLimitReached(limit):
                    self.rejected(.quotaExceeded, error, retryAfter: limit.resetDate)
                case .networkFailure:
                    self.rejected(.networkUnavailable, error)
                case .serviceUnavailable:
                    self.rejected(.serviceUnavailable, error)
                @unknown default:
                    self.rejected(.serviceUnavailable, error)
                }
            }

            /// Private Cloud Compute's availability as an error, `nil` when
            /// it is available (A2).
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            static func mapPrivateCloudAvailability(
                _ availability: PrivateCloudComputeLanguageModel.Availability
            ) -> AgentError? {
                switch availability {
                case .available:
                    nil
                case let .unavailable(reason):
                    self.rejected(
                        .providerUnavailable,
                        message: "Private Cloud Compute is unavailable: \(String(describing: reason))"
                    )
                }
            }
        #endif

        private static func rejected(
            _ kind: ProviderFailureKind,
            _ error: any Error,
            retryAfter: Date? = nil
        ) -> AgentError {
            let underlying = ErrorBox(error)
            // The window filling up is worded "Provided 4,411 tokens, but
            // the maximum allowed is 4,096" as well as "Content contains
            // … exceeds the maximum allowed context size"; classify both
            // as an overflow when the framework's case didn't (S15b).
            let lowered = underlying.message.lowercased()
            let kind: ProviderFailureKind =
                if kind == .unknown, lowered.contains("tokens"), lowered.contains("maximum allowed") {
                    .contextWindowExceeded
                } else if kind == .unknown, Self.isRefusedSession(lowered) {
                    .providerUnavailable
                } else {
                    kind
                }
            return .providerRejected(.init(
                kind: kind,
                message: underlying.message,
                underlying: underlying,
                retryAfter: retryAfter
            ))
        }

        private static func rejected(
            _ kind: ProviderFailureKind,
            message: String
        ) -> AgentError {
            .providerRejected(.init(kind: kind, message: message))
        }
    }
#endif
