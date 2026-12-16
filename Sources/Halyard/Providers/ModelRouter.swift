import Foundation

// MARK: - ModelTier

/// Where a model runs (A3).
public enum ModelTier: String, Sendable, Equatable, CaseIterable {
    /// On this device: free, private, offline, but 4K and it heats the
    /// phone.
    case onDevice
    /// Apple's Private Cloud Compute: private and free, larger window,
    /// needs the network, limited by quota.
    case privateCloud
    /// A third-party server model: needs the network and costs money.
    case cloud
}

// MARK: - ModelRoute

/// Which model a turn starts on, why, and what it falls back to (A3).
public struct ModelRoute: Sendable {
    /// Why the turn goes where it does.
    public enum Reason: Sendable, Equatable {
        /// The request fits the on-device window and nothing says to move
        /// it.
        case fits
        /// Offline: only the on-device model can answer.
        case offline
        /// The phone is hot enough that running the model here makes it
        /// worse, or too hot to run it at all.
        case heat(DeviceConditions.Thermal)
        /// Low Power Mode: the battery is worth more than the round trip.
        case lowPower
        /// The request needs more than the on-device window can hold
        /// without dropping history.
        case needsLargerWindow(needed: Int, onDevice: Int)
        /// The tier the rules chose has no model, or is cooling down after
        /// a quota or rate limit; the next one takes the turn.
        case unavailable(ModelTier)
    }

    /// The tier the turn starts on.
    public let tier: ModelTier
    public let reason: Reason
    /// The tier's model with the others the route may fall back to
    /// behind it. Requests are built for `tier`'s window; a fallback is
    /// sent the request cut to fit its own.
    public let provider: any LLMProvider
    /// Every tier the turn may use, in order.
    public let ladder: [ModelTier]

    /// Whether the turn's model runs on this device, so the device's heat
    /// and battery bear on it.
    public var runsOnDevice: Bool {
        self.tier == .onDevice
    }

    /// `base` with its window set to the route's model's, keeping its
    /// reply reserve and shares: a turn routed to a 32K model is built
    /// for 32K, not for the phone's 4K.
    public func budget(from base: ContextBudget) -> ContextBudget {
        guard let window = self.provider.capabilities.effectiveContextTokens, window != base.total else {
            return base
        }
        return ContextBudget(
            total: window,
            reservedForOutput: base.reservedForOutput,
            maxTools: base.maxTools,
            maxToolShare: base.maxToolShare,
            maxToolResultShare: base.maxToolResultShare,
            safetyMargin: base.safetyMargin
        )
    }

    /// `base` for this route: unchanged on device; off device the turn
    /// is neither refused for heat nor capped for it, since the phone
    /// isn't running the model. Hidden calls that run on device are
    /// still deferred when hot.
    public func adaptation(_ base: DeviceAdaptation) -> DeviceAdaptation {
        guard !self.runsOnDevice else {
            return base
        }
        return DeviceAdaptation(
            constrainedReplyTokens: Int.max / 4,
            constrainedModelCalls: Int.max / 4,
            refusesWhenCritical: false,
            lowMemoryBytes: base.lowMemoryBytes,
            lowMemoryContextScale: base.lowMemoryContextScale,
            deferredHiddenCalls: base.deferredHiddenCalls,
            withholdsNetworkToolsOffline: base.withholdsNetworkToolsOffline
        )
    }
}

// MARK: - RoutingPolicy

/// When a turn leaves the device (A3).
public struct RoutingPolicy: Sendable, Equatable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - offloadsAt: The heat at which a turn goes to a server model.
    ///     `.serious` is where the on-device model itself is throttled
    ///     and the phone's own adaptation caps replies (D2).
    ///   - offloadsInLowPower: Send Low Power turns to a server model.
    ///   - usesPaidCloud: Whether a third-party model may take turns.
    ///     Off by default: it costs money and leaves Apple's privacy
    ///     guarantees, so the app should ask.
    ///   - offloadsOnConstrainedNetwork: Whether a turn on Low Data Mode
    ///     or cellular goes to a server model for heat, battery or size.
    public init(
        offloadsAt: DeviceConditions.Thermal = .serious,
        offloadsInLowPower: Bool = true,
        usesPaidCloud: Bool = false,
        offloadsOnConstrainedNetwork: Bool = true
    ) {
        self.offloadsAt = offloadsAt
        self.offloadsInLowPower = offloadsInLowPower
        self.usesPaidCloud = usesPaidCloud
        self.offloadsOnConstrainedNetwork = offloadsOnConstrainedNetwork
    }

    // MARK: Public

    public static let standard = RoutingPolicy()

    public let offloadsAt: DeviceConditions.Thermal
    public let offloadsInLowPower: Bool
    public let usesPaidCloud: Bool
    public let offloadsOnConstrainedNetwork: Bool
}

// MARK: - ModelRouter

/// Picks each turn's model: on device, then Private Cloud Compute, then a
/// third-party cloud, from the device's conditions and the turn's size
/// (A3).
///
/// Decided before the request is built, because the size rule is about
/// the whole conversation: once a request is assembled for 4K, the
/// history that didn't fit is already gone. A turn goes to a server
/// model when the phone is hot (`offloadsAt`), in Low Power Mode, or when
/// the conversation plus the reply needs more than the on-device window;
/// offline it stays on device. Private Cloud Compute is private and free,
/// so it is the relief valve before a paid model, which is used only when
/// the policy allows it.
///
/// The route's provider puts the chosen model first and the others
/// behind it (`TieredLLMProvider.withFallback` rules: outages fall
/// back, tools already run are not run again), with each fallback sent
/// the request cut to its own window. Build the turn's agent with
/// `route.provider`, `route.budget(from:)` and `route.adaptation(_:)`.
public struct ModelRouter: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - onDevice: The on-device model; always present.
    ///   - privateCloud: Private Cloud Compute, when the app has it.
    ///   - cloud: A third-party model, when the app has one.
    ///   - cooldown: Held across turns: a tier out of quota, rate limited
    ///     or unavailable is passed over until it is back.
    ///   - counter: Counts the conversation for the size rule and cuts a
    ///     fallback's request to its window.
    ///   - replyReserve: Tokens the reply needs beside the request.
    public init(
        onDevice: any LLMProvider,
        privateCloud: (any LLMProvider)? = nil,
        cloud: (any LLMProvider)? = nil,
        policy: RoutingPolicy = .standard,
        cooldown: ProviderCooldown? = ProviderCooldown(),
        counter: any TokenCounter = HeuristicTokenCounter(),
        replyReserve: Int = 768
    ) {
        self.models = [.onDevice: onDevice, .privateCloud: privateCloud, .cloud: cloud].compactMapValues { $0 }
        self.policy = policy
        self.cooldown = cooldown
        self.counter = counter
        self.replyReserve = replyReserve
    }

    // MARK: Public

    /// Tokens `messages`, `tools` and the request's fixed cost take: the
    /// size the size rule compares with the on-device window.
    public func promptTokens(_ messages: [Message], tools: [ToolDefinition] = []) -> Int {
        messages.reduce(0) { $0 + self.counter.count(message: $1) }
            + tools.reduce(0) { $0 + self.counter.count(tool: $1) }
            + self.counter.perRequestTokens
    }

    /// Where a turn whose request needs `promptTokens` goes under
    /// `conditions`.
    public func route(conditions: DeviceConditions, promptTokens: Int) -> ModelRoute {
        let (wanted, reason) = self.wantedTier(conditions: conditions, promptTokens: promptTokens)
        let reachable = self.reachable(conditions)
        let order = Self.preference(startingAt: wanted).filter { reachable.contains($0) }
        let ladder = order.isEmpty ? [ModelTier.onDevice] : order
        let first = ladder[0]
        let provider = self.ladderProvider(ladder)
        return ModelRoute(
            tier: first,
            reason: first == wanted ? reason : .unavailable(wanted),
            provider: provider,
            ladder: ladder
        )
    }

    // MARK: Private

    private let models: [ModelTier: any LLMProvider]
    private let policy: RoutingPolicy
    private let cooldown: ProviderCooldown?
    private let counter: any TokenCounter
    private let replyReserve: Int

    /// The order to try tiers in, from `tier`: the cheaper private tiers
    /// before a paid one, and the device last when starting off it.
    private static func preference(startingAt tier: ModelTier) -> [ModelTier] {
        switch tier {
        case .onDevice: [.onDevice, .privateCloud, .cloud]
        case .privateCloud: [.privateCloud, .cloud, .onDevice]
        case .cloud: [.cloud, .privateCloud, .onDevice]
        }
    }

    private static func key(_ tier: ModelTier) -> Int {
        ModelTier.allCases.firstIndex(of: tier) ?? 0
    }

    private func wantedTier(conditions: DeviceConditions, promptTokens: Int) -> (ModelTier, ModelRoute.Reason) {
        if conditions.network == .offline {
            return (.onDevice, .offline)
        }
        if conditions.network == .constrained, !self.policy.offloadsOnConstrainedNetwork {
            return (.onDevice, .fits)
        }
        if conditions.thermal >= self.policy.offloadsAt {
            return (.privateCloud, .heat(conditions.thermal))
        }
        if conditions.lowPower, self.policy.offloadsInLowPower {
            return (.privateCloud, .lowPower)
        }
        let window = self.models[.onDevice]?.capabilities.effectiveContextTokens ?? 4096
        if promptTokens + self.replyReserve > window {
            return (.privateCloud, .needsLargerWindow(needed: promptTokens + self.replyReserve, onDevice: window))
        }
        return (.onDevice, .fits)
    }

    /// Tiers with a model that may take this turn: offline only the
    /// device, a paid model only when allowed, none cooling down.
    private func reachable(_ conditions: DeviceConditions) -> [ModelTier] {
        ModelTier.allCases.filter { tier in
            guard self.models[tier] != nil else {
                return false
            }
            switch tier {
            case .onDevice:
                return true
            case .privateCloud:
                return conditions.network != .offline && self.cooldown?.isCoolingDown(Self.key(tier)) != true
            case .cloud:
                return conditions.network != .offline && self.policy.usesPaidCloud
                    && self.cooldown?.isCoolingDown(Self.key(tier)) != true
            }
        }
    }

    private func ladderProvider(_ ladder: [ModelTier]) -> any LLMProvider {
        let tiers = ladder.compactMap { self.models[$0] }
        guard tiers.count > 1 else {
            return tiers[0]
        }
        // Each tier's failures cool it down under its own key, so a turn
        // that starts elsewhere still knows the tier is out.
        let cooldown = self.cooldown
        return TieredLLMProvider(
            tiers: tiers.enumerated().map { index, model in
                CoolingTier(model, key: Self.key(ladder[index]), cooldown: cooldown)
            },
            policy: OutageEscalationPolicy(),
            fittingEachTier: self.counter
        )
    }
}

// MARK: - CoolingTier

/// `model`, noting its failures in `cooldown` under its tier's key, so the
/// router passes the tier over on later turns.
private struct CoolingTier: LLMProvider {
    // MARK: Lifecycle

    init(_ model: any LLMProvider, key: Int, cooldown: ProviderCooldown?) {
        self.model = model
        self.key = key
        self.cooldown = cooldown
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.model.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        self.noting(self.model.stream(messages: messages, tools: tools, options: options))
    }

    func stream(
        messages: [Message],
        executableTools: [AnyTool],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        self.noting(self.model.stream(messages: messages, executableTools: executableTools, options: options))
    }

    // MARK: Private

    private let model: any LLMProvider
    private let key: Int
    private let cooldown: ProviderCooldown?

    private func noting(
        _ events: AsyncThrowingStream<ProviderEvent, any Error>
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        guard let cooldown = self.cooldown else {
            return events
        }
        let key = self.key
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    cooldown.record(error, tier: key)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
