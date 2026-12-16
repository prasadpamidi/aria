#if HALYARD_MLX
    import Foundation

    // MARK: - HalyardMLX

    /// Module-level identity for the `HalyardMLX` library.
    ///
    /// `HalyardMLX` adds an `LLMProvider` backed by Apple MLX
    /// (`mlx-swift-lm`) plus a curated model catalog, Hugging Face hub
    /// downloader, and disk manager so consumers can let users pick,
    /// fetch, and clean up models on device.
    public enum HalyardMLX {
        public static let version = "0.0.1-alpha.1"
    }
#endif
