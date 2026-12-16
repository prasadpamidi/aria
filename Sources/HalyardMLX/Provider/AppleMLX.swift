#if HALYARD_MLX
    import Foundation
    import Halyard

    #if canImport(MLXFoundationModels) && canImport(FoundationModels) && compiler(>=6.4)
        import FoundationModels
        import HalyardApple
        import MLXFoundationModels
        import MLXLMCommon
    #endif

    // MARK: - MLXEngine

    /// Which code path runs an MLX model (ADR 0006).
    ///
    /// - `apple`: mlx-swift-lm's `MLXLanguageModel` behind
    ///   `FoundationModelsProvider`. It needs the iOS/macOS 27 SDK and
    ///   runtime. Tools run only as typed tools (`typedTools`), like
    ///   every Foundation Models path.
    /// - `halyard`: HalyardMLX's own `MLXProvider`. It runs on every OS that
    ///   the package supports and takes plain `ToolDefinition`s.
    /// - `automatic`: `apple` where it can run the model's tools,
    ///   otherwise `halyard`.
    public enum MLXEngine: String, Sendable, Equatable, CaseIterable {
        case automatic
        case apple
        case halyard
    }

    // MARK: - MLXProviders

    /// Builds the provider for an MLX catalog entry.
    public enum MLXProviders {
        /// Whether Apple's `MLXLanguageModel` path can run on this OS and
        /// build.
        public static var appleEngineAvailable: Bool {
            #if canImport(MLXFoundationModels) && canImport(FoundationModels) && compiler(>=6.4)
                if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
                    return true
                }
            #endif
            return false
        }

        /// The engine that `make` will use for `engine`. `automatic`
        /// picks Apple's path when it is available and either the
        /// model takes no tools or typed tools were given. Tools passed
        /// only as `ToolDefinition`s would never run there.
        public static func resolve(
            _ engine: MLXEngine,
            entry: MLXModelCapabilities,
            hasTypedTools: Bool,
            appleAvailable: Bool = MLXProviders.appleEngineAvailable
        ) -> MLXEngine {
            switch engine {
            case .halyard:
                return .halyard
            case .apple:
                return appleAvailable ? .apple : .halyard
            case .automatic:
                guard appleAvailable else {
                    return .halyard
                }
                return entry.supportsTools && !hasTypedTools ? .halyard : .apple
            }
        }

        /// Builds a provider for `entry` with no typed tools. On Apple's
        /// path the model then gets no tools, so `.automatic` keeps a
        /// tool-using model on `MLXProvider`.
        public static func make(
            entry: MLXModelCapabilities,
            store: MLXModelStore,
            defaultInstructions: String? = nil,
            engine: MLXEngine = .automatic
        ) -> any LLMProvider {
            #if canImport(MLXFoundationModels) && canImport(FoundationModels) && compiler(>=6.4)
                if self.resolve(engine, entry: entry, hasTypedTools: false) == .apple,
                   #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
                    return AppleMLX.provider(
                        entry: entry,
                        store: store,
                        defaultInstructions: defaultInstructions
                    )
                }
            #endif
            return MLXProvider(capabilities: entry, store: store, defaultInstructions: defaultInstructions)
        }

        #if canImport(MLXFoundationModels) && canImport(FoundationModels) && compiler(>=6.4)
            /// Builds a provider for `entry` on the chosen engine.
            /// `typedTools` reach the model only on Apple's path;
            /// `MLXProvider` reads the agent's tool definitions instead.
            @available(iOS 26.0, macOS 26.0, *)
            public static func make(
                entry: MLXModelCapabilities,
                store: MLXModelStore,
                defaultInstructions: String? = nil,
                engine: MLXEngine = .automatic,
                typedTools: [FoundationModelsToolFactory],
                generationParameters: GenerateParameters = GenerateParameters()
            ) -> any LLMProvider {
                let chosen = self.resolve(engine, entry: entry, hasTypedTools: !typedTools.isEmpty)
                if chosen == .apple, #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
                    return AppleMLX.provider(
                        entry: entry,
                        store: store,
                        defaultInstructions: defaultInstructions,
                        typedTools: typedTools
                    )
                }
                return MLXProvider(
                    capabilities: entry,
                    store: store,
                    defaultInstructions: defaultInstructions,
                    generationParameters: generationParameters
                )
            }
        #endif
    }

    #if canImport(MLXFoundationModels) && canImport(FoundationModels) && compiler(>=6.4)

        // MARK: - AppleMLX

        /// Apple's `MLXLanguageModel` for an HalyardMLX catalog entry. The
        /// weights still come from `MLXModelStore`, so the catalog,
        /// downloads and on-disk layout don't change.
        @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
        public enum AppleMLX {
            /// The model's declared capabilities. A model that always
            /// reasons must declare `.reasoning`, or Apple's executor
            /// throws `unsupportedCapability`.
            public static func capabilities(
                for entry: MLXModelCapabilities
            ) -> [LanguageModelCapabilities.Capability] {
                var capabilities: [LanguageModelCapabilities.Capability] = [.guidedGeneration]
                if entry.supportsTools {
                    capabilities.append(.toolCalling)
                }
                if entry.supportsReasoning {
                    capabilities.append(.reasoning)
                }
                if entry.supportsVision {
                    capabilities.append(.vision)
                }
                return capabilities
            }

            public static func languageModel(
                entry: MLXModelCapabilities,
                store: MLXModelStore
            ) -> MLXLanguageModel {
                let id = entry.id
                let kind = entry.kind
                let format = entry.toolCallFormat
                return MLXLanguageModel(
                    configuration: ModelConfiguration(id: id),
                    capabilities: self.capabilities(for: entry),
                    // Unused: `load` hands back the store's container.
                    weightsLocation: { _ in FileManager.default.temporaryDirectory },
                    load: { _, _ in
                        try await store.container(for: id, kind: kind, toolCallFormat: format)
                    }
                )
            }

            public static func provider(
                entry: MLXModelCapabilities,
                store: MLXModelStore,
                defaultInstructions: String? = nil,
                typedTools: [FoundationModelsToolFactory] = []
            ) -> FoundationModelsProvider {
                FoundationModelsProvider(
                    model: self.languageModel(entry: entry, store: store),
                    defaultInstructions: defaultInstructions,
                    capabilities: ProviderCapabilities(
                        modelIdentifier: "apple-mlx.\(entry.id)",
                        supportsToolUse: entry.supportsTools,
                        supportsVision: entry.supportsVision,
                        maxContextTokens: entry.contextWindow
                    ),
                    typedTools: typedTools
                )
            }
        }
    #endif
#endif
