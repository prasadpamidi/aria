# Architecture

Halyard is organized as six strictly-layered components, a harness layer that holds a conversation across turns, and platform-specific implementation modules. This document describes the layers, the dependency graph, and the Swift Package layout.

For what happens inside one turn on a phone, and why each piece exists, read [harness-internals.md](harness-internals.md).

## The six layers

```
┌─────────────────────────────────────────────────────────────┐
│  Layer 6:  StateGraph     (optional, for branching agents)  │
├─────────────────────────────────────────────────────────────┤
│  Layer 5:  Agent          (the tool-calling loop)           │
├─────────────────────────────────────────────────────────────┤
│  Layer 4:  Memory         (History, Checkpointer, Vector)   │
├─────────────────────────────────────────────────────────────┤
│  Layer 3:  Providers      (LLMProvider, Tool, Embedder)     │
├─────────────────────────────────────────────────────────────┤
│  Layer 2:  Runnable       (composable Input → Output)       │
├─────────────────────────────────────────────────────────────┤
│  Layer 1:  Foundation     (Message, JSONSchema, Events)     │
└─────────────────────────────────────────────────────────────┘
```

A layer may depend only on layers below it. Layer 6 depends on 1–5; layer 1 depends on nothing but the Swift Standard Library and a small subset of Foundation.

## What lives where

### Layer 1 — Foundation
Pure data. Value types and enums with no behavior beyond `Codable`/`Sendable`.

- `Message`, `ContentPart`, `ToolCall`, `ToolDefinition`
- `ProviderEvent`, `AgentEvent`, `FinishReason`
- `JSONSchema`, `JSONValue`
- `AgentError`, `RunOptions`, `CancellationToken`

See [layers/01-foundation.md](layers/01-foundation.md).

### Layer 2 — Runnable
The composability primitive.

- `Runnable<Input, Output>` protocol
- Combinators: `pipe`, `map`, `parallel`, `withRetry`, `withTimeout`, `withObserver`
- `Observer` protocol (no-op default)

See [layers/02-runnable.md](layers/02-runnable.md).

### Layer 3 — Providers
The model and tool boundary.

- `LLMProvider` protocol, `ProviderCapabilities`, `GenerationOptions`
- `Tool` protocol, `AnyTool` (type-erased), `ToolContext`
- `Embedder` protocol
- `Tokenizer` protocol
- `ModelRouter`, `ModelRoute`, `ModelTier` (on device → Private Cloud Compute → cloud), `TieredLLMProvider` with cooldown
- Stream guards: `RunawayGuard` (runaway tool arguments, stalls), `RepeatGuard` (replies that only repeat)

See [layers/03-providers.md](layers/03-providers.md).

### Layer 4 — Memory
Storage and recall protocols.

- `ChatHistory` protocol
- `Checkpointer` protocol
- `VectorStore` protocol
- `MemoryStore` protocol (composes Embedder + VectorStore)
- `HistoryPolicy` (how messages are selected for the model context)
- In-memory default implementations

See [layers/04-memory.md](layers/04-memory.md).

### Layer 5 — Agent
The orchestrator.

- `AgentConfig`, `AgentState`, `AgentInput`
- `AgentMiddleware` protocol and the standard middleware: history, rolling summary, history window, RAG recall, fact extraction
- `Agent` actor (conforms to `Runnable<AgentInput, AgentEvent>`)
- The tool-calling control loop, with one smaller resend on overflow
- `ToolInvocationPipeline`: the one path every tool call takes, with `ToolGate`, `ToolApprovalCenter`, `ApprovalInbox`, `ToolCallLedger`, `ToolAuditLog` and `Guardrails`
- `TurnLimits`, `DeviceConditions` and `DeviceAdaptation`
- Built-in tools: `ask_user`, `update_plan`, `delegate`

See [layers/05-agent.md](layers/05-agent.md).

### Context assembly (used by Layer 5)
The last step before a request reaches the provider: the only place that sees the whole request.

- `ContextAssembler`, `ContextBudget` (tool, result and reply shares)
- `ToolCard` (compact tool definitions), tool selectors and the working set
- `ToolResultPolicy`, `ToolResultAllowance`, `ReadToolResultTool` (digests of large results)
- `TokenCounter`, `TokenCalibration` (fits estimates to the model's own counts)

### Harness — Session
Holds one conversation for as long as the app talks in it.

- `Harness` (one `Session` per thread), `SessionReference`
- `Session` actor: one turn at a time, device conditions and routing per turn, `suspend`/`wake` for backgrounding
- `SessionParts` (history, summary cache, ledger, grants, approvals or inbox, audit, calibration, cooldown, extraction backlog)
- `SessionBlueprint` and `SessionBlueprint.standard(_:)`

### Layer 6 — StateGraph
Optional graph orchestration for branching, multi-node workflows.

- `StateGraph<State>` (conforms to `Runnable<State, State>`)
- `Node`, `Edge`, `Channel` for state merging
- Conditional edges and reducers

See [layers/06-stategraph.md](layers/06-stategraph.md).

## Dependency graph

```
                 ┌──────────────┐
                 │  StateGraph  │  Layer 6
                 └──────┬───────┘
                        │
                 ┌──────▼───────┐
                 │    Agent     │  Layer 5
                 └──────┬───────┘
                        │
              ┌─────────┼─────────┐
              │         │         │
        ┌─────▼───┐ ┌───▼────┐ ┌──▼──────────┐
        │ Memory  │ │Providers│ │ Middleware  │  Layer 4 / 3
        └────┬────┘ └────┬───┘ └──────┬──────┘
             │           │            │
             └────┬──────┴────────────┘
                  │
            ┌─────▼─────┐
            │  Runnable │  Layer 2
            └─────┬─────┘
                  │
            ┌─────▼─────┐
            │Foundation │  Layer 1
            └───────────┘
```

`AgentMiddleware` lives at Layer 5 conceptually but its protocol surface is reachable from any layer that needs to expose hooks.

## Swift Package layout

The repository is a single Swift Package with multiple targets. Targets map to library products that consumers can depend on à la carte.

```
aria/
├── Package.swift
├── Sources/
│   ├── Halyard/                    ← Layers 1–6 + harness, platform-agnostic (Linux-buildable)
│   │   ├── Foundation/
│   │   ├── Providers/           (protocols, router, tiers, stream guards)
│   │   ├── Memory/              (protocols + in-memory defaults)
│   │   ├── Context/             (assembler, budget, tool cards, result digests, calibration)
│   │   ├── Agent/               (loop, middleware, tool pipeline, gate, ledger, audit,
│   │   │                         guardrails, turn limits, device conditions, built-ins)
│   │   ├── Session/             (Harness, Session, parts, blueprints, backgrounding)
│   │   ├── Observability/       (metrics, session recorder)
│   │   └── StateGraph/
│   │
│   ├── HalyardTesting/             ← Mocks, fixtures, SessionReplayer, the harness eval (Eval/)
│   │
│   ├── HalyardApple/               ← Apple-platform implementations (Apple-only)
│   │   ├── Providers/           (FoundationModelsProvider, PrivateCloudComputeProvider,
│   │   │                         session cache, transcript, tool-result wrapping)
│   │   ├── Memory/              (GRDB history, checkpointer, vectors, ledger, audit,
│   │   │                         grants; NLEmbedding embedders)
│   │   ├── Device/              (SystemDeviceConditions: thermal, Low Power, memory, network)
│   │   └── Approvals/           (approval cards as notifications)
│   │
│   ├── HalyardTools/               ← Cross-platform tool implementations
│   │   ├── HTTPTool.swift       (uses injected HTTPClient)
│   │   ├── CalculatorTool.swift
│   │   ├── JSONPathTool.swift
│   │   └── RegexTool.swift
│   │
│   ├── HalyardToolsJS/             ← JS plugin tools (`.aria-tool` sandbox)
│   │   ├── JSToolProvider.swift
│   │   ├── JSContextHost.swift
│   │   └── PluginManifest.swift
│   │
│   ├── HalyardVoice/               ← Speech.framework STT + AVSpeech TTS
│   ├── HalyardMLX/                 ← MLX models (trait: `MLX`): `MLXProvider` with prompt-prefix
│   │                              reuse, `AppleMLX` over Apple's MLXLanguageModel (iOS/macOS 27)
│   ├── HalyardVoiceKokoro/         ← Kokoro 82M TTS (trait: `VoiceKokoro`)
│   │
│   ├── WorkflowKit/             ← Recipes-you-write runtime
│   │   ├── Model/               (Codable Workflow + step kinds)
│   │   ├── Storage/             (GRDB store + migrator)
│   │   ├── Engine/              (compile → StateGraph; capability broker)
│   │   ├── Capabilities/        (Calendar, Reminders, Files, …)
│   │   └── Plugins/             (plugin step + manifest)
│   │
│   ├── AgentKit/                ← Goals-you-delegate runtime (Apple-only)
│   │   ├── Model/               (AgentDefinition, AgentRunRecord, AgentProposal)
│   │   ├── Storage/             (file-JSON AgentStore + AgentRunStore)
│   │   ├── Engine/              (AgentCompiler, ProposeTool, ApprovalSink, CapabilityCatalog)
│   │   ├── Runtime/             (AgentRuntime, AgentRunEvent, CheckpointMiddleware)
│   │   └── Catalog/             (AgentCatalog, AgentPersona)
│   │
│   └── HalyardCLI/                 ← Demo CLI: record + replay a run
│
└── Tests/
    ├── HalyardTests/               ← Run on Linux + Apple
    ├── HalyardAppleTests/          ← macOS only
    └── WorkflowKitTests/        ← Includes NotificationsCapabilityTests etc.
```

### Target dependencies

| Target | Depends on | Builds on |
|---|---|---|
| `Halyard` | (only stdlib + Foundation subset + swift-log) | Linux, macOS, iOS |
| `HalyardTesting` | `Halyard` | Linux, macOS, iOS |
| `HalyardApple` | `Halyard`, FoundationModels, GRDB | macOS 15+, iOS 18+, watchOS, tvOS, visionOS |
| `HalyardTools` | `Halyard` | Linux, macOS, iOS |
| `HalyardToolsJS` | `Halyard`, JavaScriptCore | Apple-only |
| `HalyardVoice` | `Halyard`, Speech, AVFoundation | Apple-only |
| `HalyardMLX` (trait) | `Halyard`, `HalyardApple` (Apple platforms), mlx-swift-lm ≥ 3.33 incl. `MLXFoundationModels` | Apple Silicon |
| `HalyardVoiceKokoro` (trait) | `Halyard`, kokoro-ios | Apple Silicon |
| `WorkflowKit` | `Halyard`, `HalyardApple` (GRDB), `HalyardTools` | Apple-only |
| `AgentKit` | `Halyard`, `HalyardApple`, `WorkflowKit` | Apple-only (iOS 26+) |
| `HalyardCLI` | `Halyard`, `HalyardTesting` | macOS, Linux |

**Typical iOS app**: depends on `Halyard` + `HalyardApple` + `HalyardTools`
+ `HalyardToolsJS` + `WorkflowKit`. Add `AgentKit` if shipping
agent-style features. Flip the `MLX` / `VoiceKokoro` traits on
for on-device 8B+ LLMs or Kokoro TTS.

**Portable / Linux**: depends on `Halyard` only. Provides own
platform implementations of `LLMProvider`, `ChatHistory`,
`VectorStore`, etc.

## Testing strategy

| Test target | Runs on | Tests what |
|---|---|---|
| `HalyardTests` | Linux CI + Apple CI | Layers 1–6 using `MockLLMProvider`, in-memory memory, fixture tools |
| `HalyardAppleTests` | Apple only | FoundationModels, Private Cloud Compute mapping, GRDB stores, device conditions |
| `HalyardMLXTests` | Apple Silicon, `MLX` trait | MLX engines, prefix-cache planning |
| Harness eval (`Tests/HalyardTests/Eval`) | Linux + Apple | Every harness hypothesis in [evals.md](evals.md), three arms each |
| Stress + device tier | Mac (`harness_stress`) | The eval at scale, and on the real on-device model |

Every Apple test also runs on the iOS simulator through the `package_tests_ios` lane.

The Linux build of `HalyardTests` is the **mechanical enforcement** of the platform boundary. If anyone introduces an Apple-only import into `Halyard`, the Linux CI breaks.

## Mobile adaptations

Avyra ships on iPhone, so the harness is shaped by the phone: a 4K on-device window, heat, Low Power Mode, memory pressure, backgrounding and kills, flaky networks, and nobody watching while a task runs. Each adaptation and the hypothesis that proves it is in [harness-internals.md](harness-internals.md#the-phone-is-the-design-constraint). In short:

- **Fit the window**: budgeted assembly, tool cards and a working set, result digests with a per-turn allowance, whole-turn trimming, a shared rolling summary, calibrated token counts.
- **Survive the model**: runaway and repeat guards, turn limits that always end in an answer, one smaller resend on overflow.
- **Respect the device**: conditions read once a turn; caps and deferral when hot or in Low Power Mode; refusal when critical, so the router can move the turn to Private Cloud Compute or a cloud model.
- **Survive the app lifecycle**: stop at a safe point when backgrounded, journal open tool calls, finish the turn on wake or relaunch.
- **Work unattended**: a gate with persistent grants, approval cards, and an inbox that parks calls until the user answers.

## Why this layout

- **One package, multiple modules.** Easier to version, easier for consumers to pin a single version. Modular consumption stays clean via library products.
- **`HalyardApple` is a single module, not multiple.** Splitting `HalyardAppleProviders`, `HalyardAppleMemory`, etc. is premature. If the module grows past ~50 files, revisit.
- **`HalyardTools` is cross-platform.** Tools that need Apple frameworks (Calendar, HealthKit) will live in `HalyardApple` under a `Tools/` subfolder. The split is platform, not feature.
- **`HalyardTesting` is a public target.** Consumers writing their own provider implementations should be able to test against Halyard's mocks. This is a first-class use case.

## What's not in this picture (yet)

- **`HalyardAndroid`**: when (if) Android support comes via Skip, KMP, or the Swift Android toolchain, it gets its own module. The protocol contracts in `Halyard` already accommodate this.
- **`HalyardServer`**: not planned. If a server use case emerges, a thin module could provide HTTP-based provider and tool implementations.
- **`HalyardUI`**: not planned. UI is the application's job. Halyard emits events; SwiftUI views render them.
