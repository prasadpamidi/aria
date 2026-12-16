# Layer 3 — Providers

This layer defines the boundary between Halyard's core orchestration and the actual model and tool implementations. It contains four protocols: `LLMProvider`, `Tool`, `Embedder`, and `Tokenizer`.

These are **protocols only** in `Halyard`. Concrete implementations live in `HalyardApple` (FoundationModels, MLX, Core ML, NLEmbedding) or in user code.

## `LLMProvider`

The model boundary.

```swift
public protocol LLMProvider: Sendable {
    var capabilities: ProviderCapabilities { get }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, Error>
}

public struct ProviderCapabilities: Sendable, Codable {
    public let supportsStreaming: Bool
    public let supportsToolUse: Bool
    public let supportsParallelToolCalls: Bool
    public let supportsVision: Bool
    public let supportsAudio: Bool
    public let supportsStructuredOutput: Bool
    public let supportsSystemPrompt: Bool
    public let maxContextTokens: Int?
    public let modelIdentifier: String
}

public struct GenerationOptions: Sendable {
    public var temperature: Double?
    public var topP: Double?
    public var topK: Int?
    public var maxTokens: Int?
    public var stopSequences: [String]
    public var responseFormat: ResponseFormat?
    public var seed: UInt64?
    public var providerSpecific: [String: JSONValue]
}

public enum ResponseFormat: Sendable {
    case text
    case json
    case schema(JSONSchema)
    /// Opaque JSON Schema passthrough. Use when the schema you want to
    /// hand to the provider doesn't round-trip cleanly through Halyard's
    /// typed `JSONSchema` model — e.g. a `Generable`-derived schema with
    /// `$ref` / `$defs` constructs that the typed JSON Schema decoder
    /// doesn't model. The provider serializes this as-is into its
    /// `response_format` field on the wire.
    case rawSchema(JSONValue)
}
```

### Structured output across providers

`Agent.respond(_:as: T.self)` derives the schema from any `@Generable` type and injects it into the provider's `GenerationOptions.responseFormat` automatically — typed `.schema(JSONSchema)` first, falling back to `.rawSchema(JSONValue)` when the typed encoder can't represent the FoundationModels-derived schema (nested generables with `$ref`s, etc.), and finally to `.json` for providers that don't honor the schema field. Same call works whether the underlying provider is `FoundationModelsProvider` (which uses `streamStructured(_:as:)` internally) or a cloud `LLMProvider` (which forwards `response_format` to the server).

```swift
@Generable struct Suggestion { var title: String; var steps: [String] }

for try await event in agent.respond(.message(.user("Suggest something")),
                                     as: Suggestion.self) {
    if case .partial(let snapshot) = event { render(snapshot) }
    if case .finish(let suggestion) = event { commit(suggestion) }
}
```

### Why streaming-only

The protocol exposes only `stream(...)`. Non-streaming consumption is achieved by collecting the stream:

```swift
let allEvents = try await Array(provider.stream(messages: msgs, tools: [], options: .init()))
```

One code path for both modes. Providers that don't natively stream emit a single `messageStop` event.

### `ProviderCapabilities`

The agent layer reads capabilities to adapt behavior:

- If `supportsToolUse` is `false`, the agent emits a structured-prompt fallback that asks the model to produce JSON tool calls in text.
- If `supportsParallelToolCalls` is `false`, the agent serializes tool execution.
- If `supportsStructuredOutput` is `false` and the user requests JSON output, the agent post-processes text into JSON.

Capabilities are static for a given provider instance — they don't change per request.

### `GenerationOptions.providerSpecific`

The escape hatch for provider-specific knobs (e.g., FoundationModels' tool-choice mode, MLX's repetition penalty). Untyped `JSONValue` here is intentional: typing every provider's quirks would explode core surface.

## `Tool`

The function-calling boundary.

```swift
public protocol Tool: Sendable {
    associatedtype Input: Codable & Sendable
    associatedtype Output: Codable & Sendable

    static var name: String { get }
    static var description: String { get }
    static var inputSchema: JSONSchema { get }
    static var outputSchema: JSONSchema? { get }

    func call(_ input: Input, context: ToolContext) async throws -> Output
}

extension Tool {
    public static var outputSchema: JSONSchema? { nil }     // optional default

    public static var definition: ToolDefinition {
        ToolDefinition(
            name: name,
            description: description,
            inputSchema: inputSchema,
            outputSchema: outputSchema
        )
    }
}
```

### Why associated types

Type-safe input and output. The compiler enforces that `Calculator.Input` is `CalculatorInput`, not `Any`. Tools cannot accidentally produce the wrong shape.

### `ToolContext`

```swift
public struct ToolContext: Sendable {
    public let runId: UUID
    public let cancellationToken: CancellationToken
    public let metadata: [String: JSONValue]
}
```

Intentionally minimal. Tools that need additional context (an HTTP client, a database connection) take those as `init` parameters, not via `ToolContext`.

### Type erasure

`Tool` has associated types, so collections need `AnyTool`:

```swift
public struct AnyTool: Sendable {
    public let definition: ToolDefinition
    public let execute: @Sendable (JSONValue, ToolContext) async throws -> JSONValue

    public init<T: Tool>(_ tool: T) {
        self.definition = T.definition
        self.execute = { args, ctx in
            let typedInput = try JSONDecoder().decode(T.Input.self, from: try args.encoded())
            let output = try await tool.call(typedInput, context: ctx)
            return try JSONValue.encode(output)
        }
    }
}
```

`AgentConfig.tools: [AnyTool]` — that's how tools are passed to the agent.

### Example tool

```swift
struct WeatherTool: Tool {
    struct Input: Codable, Sendable {
        let city: String
        let units: Units
        enum Units: String, Codable, Sendable { case metric, imperial }
    }

    struct Output: Codable, Sendable {
        let temperature: Double
        let condition: String
    }

    static var name = "get_weather"
    static var description = "Get current weather for a city"
    static var inputSchema: JSONSchema {
        .object(properties: [
            "city": .string(description: "City name"),
            "units": .string(description: "Units", enumValues: ["metric", "imperial"])
        ], required: ["city", "units"])
    }

    let httpClient: HTTPClient

    func call(_ input: Input, context: ToolContext) async throws -> Output {
        // ...
    }
}
```

## `Embedder`

```swift
public protocol Embedder: Sendable {
    var dimensions: Int { get }
    var maxInputLength: Int { get }
    var modelIdentifier: String { get }

    func embed(_ texts: [String]) async throws -> [[Float]]
    func embed(_ text: String) async throws -> [Float]
}

extension Embedder {
    public func embed(_ text: String) async throws -> [Float] {
        let result = try await embed([text])
        guard let vector = result.first else {
            throw AgentError.providerFailed("embedder returned no vectors", underlying: nil)
        }
        return vector
    }
}
```

### Design notes

- Batch is the primary API; single-text is a default convenience. Most embedders benefit from batching.
- Vectors are `[Float]`, not `[Double]`. Embeddings rarely need 64-bit precision; `Float` halves memory.
- `dimensions` is required so consumers (e.g., `VectorStore`) can validate before storing.
- `maxInputLength` is in characters, not tokens, to avoid coupling to a specific tokenizer. Embedders that have a token limit truncate or chunk internally.

## `Tokenizer`

```swift
public protocol Tokenizer: Sendable {
    var modelIdentifier: String { get }

    func count(_ text: String) async throws -> Int
    func count(_ messages: [Message]) async throws -> Int
}
```

Used by `HistoryPolicy.tokenWindow` and any other component that needs token-precise truncation.

### Design notes

- Counting messages, not just text, because most models add per-message overhead (role markers, separators).
- Async because some tokenizers may need to lazy-load weights.
- Halyard does not ship a tokenizer in core. `HalyardApple` provides `BPETokenizer` (configurable) and a wrapper around FoundationModels' token estimator. The default `HistoryPolicy.lastN` does not require a tokenizer.

## Implementation responsibilities (in `HalyardApple`)

Concrete implementations live in `HalyardApple/Providers/` and conform to the protocols above. They handle:

- Translating `[Message]` to the provider's native format (e.g., FoundationModels `Transcript`).
- Translating `[ToolDefinition]` to the provider's native tool shape.
- Mapping native streaming events to `ProviderEvent`.
- Honoring `GenerationOptions` (mapping the cross-platform options to provider knobs).
- Reporting accurate `ProviderCapabilities`.

The agent layer never sees the provider's native types.

### Runaway turns (`RunawayGuard`)

A model call can run away: on FoundationModels about one tool turn in six
to twenty generated for 66–90 s and then failed with
`contextWindowExceeded` (S15b in `docs/evals.md`), usually after calling a
tool, sometimes with no call at all. `RunawayGuard` (core) watches each
attempt that offers tools. Until it makes progress (visible text, a tool
call event, or `Progress.mark()` from inside a tool the provider's own
session runs) its events are held back; silent past `silenceLimit` (30 s),
or overflowing first, it is sent again (`retriesWithTools`, default 1),
then once with no tools. Once a tool the provider runs has been called the
request is never resent, but a stall (no running tool and no text for the
limit), more than `maxToolCalls` calls (8; the tool refuses with
`toolCallLimitMessage`), or an overflow ends the attempt with an
`answerFromResults` attempt: no tools, and the results as text
(`answerMessages(_:from:)`). Text on screen stands, errors and all.
`FoundationModelsProvider` applies it to every request (`runawayGuard:`,
`.off` to disable) and marks every session tool's start and finish;
`RunawayGuardedProvider` wraps providers whose tool calls arrive as events.
A stopped attempt's stream gets one second (`abandonAfter`) to end once
cancelled; one that ignores cancellation (a Foundation Models stream stuck
in prefill on a loaded Mac held a turn 323 s) is left behind, and nothing
it sends later shows.

### Repeat guard (S17)

The system model falls into loops in long chats: one reply copies an
earlier answer to a different question, or echoes the question, and every
later request shows it more of the same until a tool result changes the
context. `RepeatGuard` holds a reply's text while it still reads as the
start of such a candidate and releases it the moment it differs; a reply
that ends as a whole repeat is sent once more without the turns that gave
that answer and with a note to answer the latest message, and the second
reply shows whatever it says. Replies after this turn's tool results, to
the same question asked again, or under 12 characters are never
candidates. `FoundationModelsProvider` takes one (`repeatGuard`, off by
default: on device the second attempt usually copied again or refused);
`RepeatGuardedProvider` wraps any other provider.

### Tools the provider runs (`ToolInvocationPipeline`)

FoundationModels calls tools inside its own session and feeds their
output straight back into generation, so the agent loop never sees those
calls run. `FoundationModelsProvider` therefore wraps every session tool
in the core `ToolInvocationPipeline` (G1), the same path the loop uses:
the runaway guard's call count, a per-call timeout (`toolTimeout`, 60 s)
that does not wait on a tool ignoring cancellation, errors and timeouts
as failed results with guidance, the attempt's shared result allowance,
and `onToolInvocation` for every call. Before it, a hung tool held the
turn for as long as it hung and a tool that threw failed the turn.

### Kept model sessions (H2)

`FoundationModelsProvider` turns each request into a transcript and a
prompt. It used to build a new `LanguageModelSession` from that transcript
every time, so the model read the whole conversation again each turn, and
prefill is most of a phone's time and energy per turn. Now a session a
request finished on cleanly is kept in the provider's
`FoundationModelsSessionCache`, keyed by what its transcript says, and the
next request whose transcript before its new prompt says exactly that
(same instructions, tool definitions, prompts, replies, calls and results,
same model) continues it. Anything else builds a new session, so a kept
session never shows the model something the request didn't hold.

On the Mac a kept session answered with its first token about 30% sooner
after turn 1 and 38% sooner by turn 10, and stayed flat where a rebuilt
one grew with the conversation.

It is **off by default** (`sessionCache` is `nil`). In a 30-turn device
chat with a tool, continuing 27–28 of 30 turns was no faster, and
Avyra's stack never continues because its
instructions change every turn. Turn it on only where a device run shows
it helps; `statistics.misses` says why requests built a session.

- Requests that offer tools are kept too, keyed by each tool's name,
  description and descriptor hash. The session's tools send through a
  binding that the continuing request rebinds to its own stream, tool
  pipeline, result allowance and progress, so a call is run and reported
  by the request that made it.
- The cache keeps two sessions by default, so a chat's session survives
  one hidden call in between; `removeAll()` frees them (for example when
  the app goes to the background). Share one cache between providers
  built for the same chat.
- Anything that changes the instructions starts a new session: the
  provider folds every system message (summary, recalled memories) into
  them.

### Foundation Models multimodal prompts

With the iOS 27 SDK and an iOS 27-family runtime,
`FoundationModelsProvider` carries image parts from the final Halyard `Message`
into the native Foundation Models `Prompt`. The same conversion is used by
plain streaming and `Agent.respond(_:as:)`, so guided generation does not lose
the image while producing typed output.

- `ImageContent.Source.data` accepts declared JPEG or PNG data, verifies the
  encoded type, decodes it, and passes an Apple image attachment. Decoding also
  removes encoded metadata from the prompt payload.
- `ImageContent.Source.url` and `ImageContent.Source.identifier` must be
  resolved to in-memory data by the application before calling the provider.
- Invalid or unresolved sources fail as `AgentError.configurationInvalid`
  before a model session is created.
- Image prompts explicitly request the Foundation Models vision capability and
  fail on older runtime versions instead of silently dropping the image.

The existing text-only path remains available on iOS 26. Consumers injecting a
custom `LanguageModel` must describe its real vision support in the supplied
`ProviderCapabilities`. Halyard rejects image input when that declaration is
false, then validates the requested vision capability against the model before
generation.

### Foundation Models model injection

On iOS 27 and related Apple platform releases, `FoundationModelsProvider` can
accept any concrete Foundation Models `LanguageModel`. Both Apple's default
system model and an injected model use the same transcript, tool, streaming,
and structured-output paths.

The two initializers deliberately have different ownership rules:

- `FoundationModelsProvider()` checks `SystemLanguageModel.default.availability`.
- `FoundationModelsProvider(model:capabilities:)` uses only the supplied model.
  It does not check system-model availability or fall back to the system model.
- Declared capabilities that the injected model cannot provide fail with
  `AgentError.configurationInvalid` before generation starts.
- Session-construction and model-execution errors continue through the existing
  `AgentError.providerFailed(..., underlying:)` stream error path.

Halyard does not load custom model resources and does not choose a fallback. The
consumer owns the runtime package, assets, device eligibility, and routing
policy. In particular, the root `Halyard` target does not depend on Core AI;
`HalyardApple` integrates through Foundation Models protocols only.

#### Niora integration map

Once Core AI can coexist with Niora's normal simulator builds, Niora can add a
developer-only custom-local subtype beneath its existing `.useLocal` resolution.
It should not add a new cloud or server resolution for an on-device model. The
relevant seams in Niora are:

- `iOS/Niora/Services/AI/Runtime/AgentWiring.swift:63` — construct the injected
  provider for seeded agents.
- `iOS/Niora/LLMs/Halyard/HalyardContext.swift:557` — construct it for capability-based
  agents while preserving the existing tool and middleware setup.
- `iOS/Niora/Services/AICapabilityRouter.swift:96` — select the developer-only
  custom-local subtype without changing production routing.

`FoundationModelsWorkflowProvider` remains a separate Niora adapter until its
workflow surface is migrated to Halyard's `LLMProvider`; this integration must not
silently bypass that boundary.

### Private Cloud Compute (A2)

`FoundationModelsProvider.privateCloudCompute()` (iOS / macOS 27) wraps
Apple's `PrivateCloudComputeLanguageModel`. It checks the service's
availability before each request, reads the window from `contextSize`, and
reports usage from the session (only for requests that ran no tool). The app
needs Apple's Private Cloud Compute entitlement.

The service's limits move with load, and a quota can read healthy while
requests are refused, so failures, not a check beforehand, drive fallback:

| Failure | `ProviderFailureKind` | `retryAfter` |
| --- | --- | --- |
| `quotaLimitReached` | `quotaExceeded` | the reset date |
| `networkFailure` | `networkUnavailable` | – |
| `serviceUnavailable` | `serviceUnavailable` | – |
| `LanguageModelError.rateLimited` | `rateLimited` | the reset date |

Put the on-device model behind it with
`TieredLLMProvider.withFallback(primary:fallback:cooldown:)`. Its
`OutageEscalationPolicy` moves on for `ProviderFailureKind.isOutage`
failures and, by default, unclassified ones, with nothing shown yet; an
overflow or a safety refusal stays the server model's. Availability is not
proof: on the Mac a test host without the entitlement read `.available`,
then every session was refused ("Operation not permitted",
`ModelManagerError` 1046), which now maps to `providerUnavailable`. A `ProviderCooldown` held across sends passes the server over until
the reset after a quota or rate limit, or for 60 s after it was unavailable
(also when no reset was given). Tools the
server ran before it failed are not run again: the fallback answers from
their results. Never call `QuotaUsage.LimitIncreaseSuggestion.show()` from a
turn; it presents system UI and belongs to a user action.

`GenerationOptions.reasoningLevel` (`light`, `moderate`, `deep`, `custom`)
becomes the request's `ContextOptions.reasoningLevel` where the model reports
the reasoning capability, and is ignored elsewhere.

### Routing between models (A3)

`ModelRouter(onDevice:privateCloud:cloud:policy:cooldown:)` decides each
turn's model before its request is built, from the turn's
`DeviceConditions` and `promptTokens(_:tools:)` of the whole conversation:

| Condition | Model |
| --- | --- |
| Offline | on device |
| Heat at `policy.offloadsAt` (`.serious`) or above | Private Cloud Compute |
| Low Power Mode (`offloadsInLowPower`) | Private Cloud Compute |
| Conversation plus reply over the on-device window | Private Cloud Compute |
| Otherwise | on device |

A tier with no model, a paid model without `usesPaidCloud`, or a model
cooling down is skipped. The route's provider is the chosen model with the
others behind it under `OutageEscalationPolicy`; a fallback with a smaller
window is sent the request cut to fit by whole turns. Build the turn's
agent with `route.provider`, `route.budget(from:)` and
`route.adaptation(_:)`; off device the phone's heat neither refuses nor caps
the turn. Hidden calls still run wherever the app runs them.

## What this layer does NOT include

- Concrete provider implementations. Those live in `HalyardApple`.
- HTTP clients. `Halyard` does not import `URLSession`. If a remote provider is needed, the user injects an `HTTPClient`.
- The agent loop. Providers are providers; the loop is in Layer 5.
- Memory. Embedders live here, but `VectorStore` and `MemoryStore` are Layer 4.

## Testing

The Provider layer is tested via `MockLLMProvider` (in `HalyardTesting`):

```swift
public final class MockLLMProvider: LLMProvider, @unchecked Sendable {
    public var scriptedResponses: [[ProviderEvent]]
    public init(scripted: [[ProviderEvent]]) { ... }
    public func stream(...) -> AsyncThrowingStream<ProviderEvent, Error> {
        // emits the next scripted response
    }
}
```

Used in agent tests to drive deterministic agent behavior.

## Future considerations

- **Provider lifecycle.** Today providers are stateless `Sendable` values. If a provider needs initialization (loading weights), it can do so in `init` or expose a `prepare()` method. Avoid building a complex lifecycle protocol prematurely.
- **Streaming embedders.** Long-input embedding could stream chunks. Defer until a real embedder needs it.
- **Tool versioning.** `ToolDefinition` doesn't include a version. If tool definitions need to evolve while old agent runs are mid-flight, add `version: String?` to the definition.
- **Multimodal output.** Today providers emit text and tool calls. Audio/image output would extend `ProviderEvent` with new cases.
