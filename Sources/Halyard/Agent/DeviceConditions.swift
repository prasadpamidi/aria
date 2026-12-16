import Foundation

// MARK: - DeviceConditions

/// What the phone is like at the start of a turn (D2): how hot it is,
/// whether Low Power Mode is on, how much memory the app may still use,
/// the network, and whether the app is in front.
///
/// Read once a turn through a `DeviceConditionsReading` and turned
/// into the turn's limits by `DeviceAdaptation`. Core only describes
/// the conditions; `HalyardApple` reads the real ones.
public struct DeviceConditions: Sendable, Equatable, Codable {
    // MARK: Lifecycle

    public init(
        thermal: Thermal = .nominal,
        lowPower: Bool = false,
        availableMemoryBytes: Int? = nil,
        network: Network = .online,
        foreground: Bool = true
    ) {
        self.thermal = thermal
        self.lowPower = lowPower
        self.availableMemoryBytes = availableMemoryBytes
        self.network = network
        self.foreground = foreground
    }

    // MARK: Public

    /// The four levels the OS reports.
    public enum Thermal: Int, Sendable, Comparable, Codable {
        case nominal
        case fair
        case serious
        case critical

        // MARK: Public

        public static func < (lhs: Thermal, rhs: Thermal) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public enum Network: String, Sendable, Codable {
        case online
        /// Low Data Mode or an expensive path such as cellular.
        case constrained
        case offline
    }

    /// Cool, plugged in or not, plenty of memory, online, in front.
    public static let normal = DeviceConditions()

    public let thermal: Thermal
    public let lowPower: Bool
    /// What the app may still allocate before the OS stops it, when
    /// known (`os_proc_available_memory` on iOS).
    public let availableMemoryBytes: Int?
    public let network: Network
    public let foreground: Bool
}

// MARK: - DeviceConditionsReading

/// Where the agent reads the conditions at the start of each turn.
public protocol DeviceConditionsReading: Sendable {
    func read() async -> DeviceConditions
}

// MARK: - FixedDeviceConditions

/// Always the same conditions: for tests, the eval, and apps that
/// decide the conditions themselves.
public struct FixedDeviceConditions: DeviceConditionsReading {
    // MARK: Lifecycle

    public init(_ conditions: DeviceConditions) {
        self.conditions = conditions
    }

    // MARK: Public

    public let conditions: DeviceConditions

    public func read() async -> DeviceConditions {
        self.conditions
    }
}

// MARK: - DeviceAdaptation

/// How a turn changes with the device's conditions (D2).
///
/// - `.serious` heat or Low Power Mode: replies capped at
///   `constrainedReplyTokens` and at most `constrainedModelCalls`.
/// - `.serious` heat also makes fact extraction and its check wait for
///   a later turn (`deferredHiddenCalls`; pass a `FactExtractionBacklog`
///   so they are caught up rather than lost). Heat passes; Low Power
///   can last all day, so it defers nothing. The summary always runs:
///   it keeps every later request short. A first version that skipped
///   every hidden call on both made a Low Power chat on the Mac slower
///   per turn (2.2 s against 1.5-2.1 s) and worse at recall (3 of 7
///   against 5-7).
/// - `.critical` heat: no new on-device generation. The turn is refused
///   before anything runs or is saved, with
///   `ProviderFailureKind.providerUnavailable`, so the app can send
///   the same message to a cloud model instead.
/// - Little memory left (under `lowMemoryBytes`): the context budget
///   shrinks by `lowMemoryContextScale`, since a longer prompt needs a
///   bigger cache.
///
/// Offline, tools that need the network are not offered and the model
/// is told which and why (D5). The foreground state is read and
/// reported but changes nothing yet (H3).
public struct DeviceAdaptation: Sendable, Equatable {
    // MARK: Lifecycle

    public init(
        constrainedReplyTokens: Int = 384,
        constrainedModelCalls: Int = 4,
        refusesWhenCritical: Bool = true,
        lowMemoryBytes: Int = 512 * 1024 * 1024,
        lowMemoryContextScale: Double = 0.75,
        deferredHiddenCalls: Set<String> = ["extract", "validate"],
        withholdsNetworkToolsOffline: Bool = true
    ) {
        self.deferredHiddenCalls = deferredHiddenCalls
        self.withholdsNetworkToolsOffline = withholdsNetworkToolsOffline
        self.constrainedReplyTokens = max(1, constrainedReplyTokens)
        self.constrainedModelCalls = max(1, constrainedModelCalls)
        self.refusesWhenCritical = refusesWhenCritical
        self.lowMemoryBytes = lowMemoryBytes
        self.lowMemoryContextScale = min(1, max(0.1, lowMemoryContextScale))
    }

    // MARK: Public

    /// What a refused turn's error says.
    public static let refusalMessage =
        "The device is too hot to run the on-device model. Try again once it cools down, or use a cloud model."

    public static let standard = DeviceAdaptation()

    public let constrainedReplyTokens: Int
    public let constrainedModelCalls: Int
    public let refusesWhenCritical: Bool
    public let lowMemoryBytes: Int
    public let lowMemoryContextScale: Double
    /// Hidden calls a constrained turn leaves for a later one.
    public let deferredHiddenCalls: Set<String>
    /// Offline, leave out tools whose definition says they need the
    /// network (`ToolDefinition.requiresNetwork`) and say so (D5).
    public let withholdsNetworkToolsOffline: Bool

    /// What the system prompt says when the device is offline and some
    /// of `tools` need the network; `nil` when nothing is withheld.
    public func offlineNote(for tools: [AnyTool], under conditions: DeviceConditions) -> String? {
        guard self.withholdsNetworkToolsOffline, conditions.network == .offline else {
            return nil
        }
        let withheld = tools.filter { $0.definition.requiresNetwork == true }.map(\.name)
        guard !withheld.isEmpty else {
            return nil
        }
        return "The device is offline, so these tools can't be used now: "
            + withheld.joined(separator: ", ")
            + ". If the user asks for something that needs them, say it needs a connection."
    }

    /// Whether these conditions call for the constrained turn.
    public func isConstrained(_ conditions: DeviceConditions) -> Bool {
        conditions.thermal >= .serious || conditions.lowPower
    }

    /// Whether the turn may run on this device at all.
    public func refuses(_ conditions: DeviceConditions) -> Bool {
        self.refusesWhenCritical && conditions.thermal == .critical
    }

    /// `limits` as these conditions allow.
    public func limits(_ limits: TurnLimits, under conditions: DeviceConditions) -> TurnLimits {
        guard self.isConstrained(conditions) else {
            return limits
        }
        return TurnLimits(
            modelCalls: min(limits.modelCalls ?? .max, self.constrainedModelCalls),
            hiddenCalls: limits.hiddenCalls,
            hiddenCallsBeforeAnswer: limits.hiddenCallsBeforeAnswer,
            // Only heat defers: Low Power can last all day, and work
            // deferred that long is work lost.
            deferredHiddenCalls: conditions.thermal >= .serious
                ? limits.deferredHiddenCalls.union(self.deferredHiddenCalls)
                : limits.deferredHiddenCalls,
            outputTokensPerCall: min(limits.outputTokensPerCall ?? .max, self.constrainedReplyTokens),
            outputTokens: limits.outputTokens,
            wallClock: limits.wallClock,
            repeatedFailures: limits.repeatedFailures,
            overflowRetries: limits.overflowRetries,
            wrapUpTokens: min(limits.wrapUpTokens, self.constrainedReplyTokens),
            fallbackAnswer: limits.fallbackAnswer
        )
    }

    /// `budget` as these conditions allow.
    public func budget(_ budget: ContextBudget, under conditions: DeviceConditions) -> ContextBudget {
        guard let available = conditions.availableMemoryBytes, available < self.lowMemoryBytes else {
            return budget
        }
        return budget.scaled(by: self.lowMemoryContextScale)
    }
}
