import Halyard

/// HalyardTools — Cross-platform tool implementations.
///
/// Tools that do not require Apple frameworks live here and can be used on
/// any platform Halyard supports. Tools that require Apple frameworks (Calendar,
/// HealthKit, EventKit, Contacts) live in `HalyardApple` under a `Tools` subfolder.
///
/// Examples of tools intended for this module:
/// - `HTTPTool` (uses an injected `HTTPClient`)
/// - `CalculatorTool`
/// - `JSONPathTool`
/// - `RegexExtractTool`
public enum HalyardTools {
    /// The current version. Matches `HalyardInfo.version` in lockstep.
    public static let version = HalyardInfo.version
}
