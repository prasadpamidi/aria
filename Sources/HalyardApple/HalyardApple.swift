#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import Halyard

    /// HalyardApple — Apple-platform implementations of Halyard's protocols.
    ///
    /// This module contains the concrete implementations that bridge Halyard's
    /// platform-agnostic protocols to Apple frameworks:
    ///
    /// - `FoundationModelsProvider` (LLMProvider over Apple FoundationModels)
    /// - `MLXProvider` (LLMProvider over MLX)
    /// - `CoreMLProvider` (LLMProvider over Core ML)
    /// - `NLEmbeddingEmbedder`, `CoreMLEmbedder`, `MLXEmbedder` (Embedder)
    /// - `SwiftDataChatHistory`, `SwiftDataCheckpointer` (memory)
    /// - `SQLiteVecVectorStore` (VectorStore)
    /// - `OSLogObserver`, `OSLogMiddleware` (observability)
    ///
    /// Implementation is pending. See `docs/architecture.md` for the target design.
    public enum HalyardApple {
        /// The current version. Matches `HalyardInfo.version` in lockstep.
        public static let version = HalyardInfo.version
    }

#endif
