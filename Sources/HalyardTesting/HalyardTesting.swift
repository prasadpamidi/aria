import Halyard

/// HalyardTesting — Mocks, fixtures, and test helpers for Halyard.
///
/// This module ships scripted providers, deterministic embedders, recording
/// observers, and other utilities that make agent tests fast, deterministic,
/// and Linux-friendly.
///
/// Intended targets that depend on `HalyardTesting`:
/// - `HalyardTests` (core unit tests)
/// - `HalyardAppleTests` (Apple-specific tests that still use mocks for some layers)
/// - Consumer test targets
public enum HalyardTesting {
    /// The current version. Matches `HalyardInfo.version` in lockstep.
    public static let version = HalyardInfo.version
}
