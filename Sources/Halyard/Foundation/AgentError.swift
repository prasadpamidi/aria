import Foundation

// MARK: - AgentError

/// A typed error emitted by Halyard's agent loop, providers, and tool layer.
///
/// All recoverable errors travel as `AgentError` so callers can pattern-match
/// instead of relying on string comparison or untyped `Error` values.
public enum AgentError: Error, Sendable, Equatable {
    /// The provider rejected a request with a stable, actionable category.
    case providerRejected(ProviderFailure)

    /// The provider failed for a reason the underlying SDK reported. The
    /// optional `underlying` carries the original error if available.
    case providerFailed(String, underlying: ErrorBox? = nil)

    /// A tool call referenced a name not in the tool set.
    ///
    /// `Agent` no longer throws this: an unknown name is reported to the
    /// model as a failed tool result and the run continues (see
    /// `ToolFailure.unknownTool(named:offered:)`). Kept for callers and
    /// runtimes that resolve tools themselves.
    case toolNotFound(String)

    /// A tool's `call` method threw. Carries the tool name and the underlying
    /// error.
    case toolExecutionFailed(toolName: String, underlying: ErrorBox)

    /// The agent loop ran out of steps before reaching a terminal state.
    case maxStepsReached(Int)

    /// The model emitted tool arguments that did not parse against the
    /// declared input schema.
    case invalidToolArguments(toolName: String, reason: String)

    /// The run was cancelled (Task cancelled, deadline exceeded, etc.).
    case cancelled

    /// A timeout fired while waiting for an operation.
    case timeout(Duration)

    /// A `ProviderEvent` the agent could not interpret.
    case malformedProviderEvent(String)

    /// Configuration validation failed at run time.
    case configurationInvalid(String)
}

// MARK: - ProviderFailureKind

/// Provider-independent failure categories suitable for fallback policy and
/// observability. Providers translate their SDK-specific errors at the edge.
public enum ProviderFailureKind: String, Error, Sendable, Equatable {
    case providerUnavailable
    case assetsUnavailable
    case sessionConflict
    case transcriptMutation
    case safetyRejected
    case contextWindowExceeded
    case unsupportedCapability
    case unsupportedTranscript
    case unsupportedGenerationGuide
    case unsupportedLanguageOrLocale
    case rateLimited
    /// The account's allowance for the model is used up until a reset
    /// (Private Cloud Compute's `quotaLimitReached`; A2).
    case quotaExceeded
    /// The request never reached the model, or its answer never came
    /// back, because the network failed (A2).
    case networkUnavailable
    /// The model's service is down or refusing work for now (A2).
    case serviceUnavailable
    case timedOut
    case invalidOutput
    case unknown

    // MARK: Public

    /// Whether the failure says the model can't serve requests right
    /// now, rather than anything about the request (A2). Another model
    /// can answer the same request, so a fallback should take it; an
    /// overflow, a refusal or a bad guide would fail there too, or
    /// needs the request changed instead.
    public var isOutage: Bool {
        switch self {
        case .providerUnavailable, .assetsUnavailable, .rateLimited, .quotaExceeded,
             .networkUnavailable, .serviceUnavailable, .timedOut:
            true
        default:
            false
        }
    }
}

// MARK: - ProviderFailure

/// A provider failure with a stable category and preserved SDK diagnostics.
public struct ProviderFailure: Sendable, Equatable {
    // MARK: Lifecycle

    public init(
        kind: ProviderFailureKind,
        message: String,
        underlying: ErrorBox? = nil,
        retryAfter: Date? = nil
    ) {
        self.kind = kind
        self.message = message
        self.underlying = underlying
        self.retryAfter = retryAfter
    }

    // MARK: Public

    public let kind: ProviderFailureKind
    public let message: String
    public let underlying: ErrorBox?
    /// When the provider said it will take requests again, for a rate
    /// limit or a used-up quota; `nil` when it didn't say (A2).
    public let retryAfter: Date?
}

extension AgentError {
    /// The provider failure this error carries, if it is one.
    public var providerFailure: ProviderFailure? {
        if case let .providerRejected(failure) = self {
            return failure
        }
        return nil
    }
}

// MARK: - ErrorBox

/// A `Sendable` wrapper around an arbitrary `Error`.
///
/// Swift errors are not inherently `Sendable`. `ErrorBox` captures the
/// localized description and the type name at the point of the throw so
/// the original error can travel across concurrency boundaries inside an
/// `AgentError` value.
public struct ErrorBox: Sendable, Equatable, CustomStringConvertible {
    // MARK: Lifecycle

    public init(_ error: any Error) {
        self.typeName = String(describing: type(of: error))
        self.message = String(describing: error)
    }

    public init(typeName: String, message: String) {
        self.typeName = typeName
        self.message = message
    }

    // MARK: Public

    public let typeName: String
    public let message: String

    public var description: String {
        "\(self.typeName): \(self.message)"
    }
}
