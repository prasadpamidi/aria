#if canImport(FoundationModels) && compiler(>=6.4)
    import Foundation
    import FoundationModels
    import Halyard

    // MARK: - Private Cloud Compute (A2)

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension FoundationModelsProvider {
        /// A provider backed by Apple's Private Cloud Compute model.
        ///
        /// The model runs on Apple's servers, privately, with a larger
        /// window than the on-device model's 4,096 tokens. It runs tools
        /// in its own session the way the on-device model does, so the
        /// same tool pipeline, runaway guard and result bounds apply.
        ///
        /// Its limits move with server load: a request can come back
        /// rate limited, out of quota until a reset, or failed on the
        /// network, even when the quota reads healthy beforehand. Those
        /// arrive as `quotaExceeded`, `rateLimited`, `networkUnavailable`
        /// and `serviceUnavailable` (with `retryAfter` when Apple gave a
        /// reset), so put the on-device model behind it with
        /// `TieredLLMProvider.withFallback(primary:fallback:cooldown:)`
        /// rather than checking `quotaUsage` first.
        ///
        /// Throws `providerUnavailable` when the device isn't eligible or
        /// the service isn't ready. The window is read from the model.
        ///
        /// The app needs Apple's Private Cloud Compute entitlement.
        public static func privateCloudCompute(
            model: PrivateCloudComputeLanguageModel = PrivateCloudComputeLanguageModel(),
            defaultInstructions: String? = nil,
            typedTools: [FoundationModelsToolFactory] = [],
            toolResultPolicy: ToolResultPolicy? = nil,
            runawayGuard: RunawayGuard = RunawayGuard(),
            toolTimeout: Duration = .seconds(60),
            onToolInvocation: (@Sendable (ToolInvocation) -> Void)? = nil
        ) async throws -> FoundationModelsProvider {
            if let unavailable = FoundationModelsErrorMapper.mapPrivateCloudAvailability(model.availability) {
                throw unavailable
            }
            let window: Int
            do {
                window = try await model.contextSize
            } catch {
                throw FoundationModelsErrorMapper.map(error)
            }
            let capabilities = ProviderCapabilities.privateCloudCompute(window: window, model: model.capabilities)
            return FoundationModelsProvider(
                defaultInstructions: defaultInstructions,
                capabilities: capabilities,
                typedTools: typedTools,
                profileConfiguration: nil,
                toolResultPolicy: toolResultPolicy,
                runawayGuard: runawayGuard,
                toolTimeout: toolTimeout,
                onToolInvocation: onToolInvocation,
                sessionFactory: .privateCloud(model: model, declaredCapabilities: capabilities)
            )
        }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension ProviderCapabilities {
        /// What Private Cloud Compute offers, with its window as the
        /// model reports it (A1, A2).
        static func privateCloudCompute(window: Int, model: LanguageModelCapabilities) -> ProviderCapabilities {
            ProviderCapabilities(
                modelIdentifier: "apple.privatecloudcompute",
                supportsStreaming: true,
                supportsToolUse: model.contains(.toolCalling),
                supportsParallelToolCalls: false,
                supportsVision: model.contains(.vision),
                supportsAudio: false,
                supportsStructuredOutput: model.contains(.guidedGeneration),
                supportsSystemPrompt: true,
                maxContextTokens: window,
                usableContextTokens: window
            )
        }
    }
#endif
