import Foundation
import Logging

// MARK: - HalyardInfo

/// Package metadata for Halyard.
///
/// Named `HalyardInfo` rather than `Halyard` so the module name remains usable for
/// module-qualified type references inside the package
/// (e.g. `Halyard.GenerationOptions` in modules that also import frameworks
/// with same-named types).
///
/// For the architecture and design, see the `docs/` folder of the
/// repository, starting with `docs/overview.md`.
public enum HalyardInfo {
    /// The current version of Halyard. Must be kept in lockstep with
    /// the most recent Git tag — consumer apps (e.g. Avyra's
    /// Settings → "Powered by Halyard SDK" badge) read this at
    /// runtime, so a stale value lies to users about which SDK
    /// they're actually shipping against. Bump every release.
    ///
    /// Halyard follows semantic versioning once it reaches `1.0.0`. Until then,
    /// breaking changes may occur on minor version bumps.
    public static let version = "0.14.2"
}

/// Internal logger used by core types. Backends are installed by the platform
/// module (e.g., `HalyardApple` installs an `OSLog` backend) or by the consumer.
let halyardLogger = Logger(label: "com.halyard.core")
