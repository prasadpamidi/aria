# Layer 5 — Agent

The agent is the orchestrator: it ties an `LLMProvider`, a set of `Tool`s, optional memory, and middleware into a tool-calling control loop.

`Agent` is itself a `Runnable<AgentInput, AgentEvent>`. That's the unification point — agents compose with everything else in Halyard.

## `AgentConfig`

```swift
public struct AgentConfig: Sendable {
    // Required
    public var provider: any LLMProvider
    public var tools: [AnyTool]

    // Behavior
    public var systemPrompt: String?
    public var generationOptions: GenerationOptions

    // Memory (all optional)
    public var history: (any ChatHistory)?
    public var checkpointer: (any Checkpointer)?
    public var memoryStore: (any MemoryStore)?
    public var historyPolicy: HistoryPolicy

    // Extension
    public var middleware: [any AgentMiddleware]

    // Limits
    public var maxSteps: Int                        // default 10
    public var maxToolExecutionsPerStep: Int        // default 8
    public var parallelToolCalls: Bool              // default true
    public var toolTimeout: Duration                // default .seconds(60)

    // Context
    public var contextAssembler: (any ContextAssembler)?
    public var contextBudget: ContextBudget?
    public var toolResultPolicy: ToolResultPolicy?  // nil: derived from the budget when an assembler is set

    public init(...)
}
```

## `AgentInput`

What you send to an agent.

```swift
public enum AgentInput: Sendable {
    case message(Message)
    case messages([Message])
    case resume(threadId: String, fromCheckpointId: String? = nil)
}
```

- `.message`: append this message to history (if configured) and run.
- `.messages`: append all of these and run.
- `.resume`: load state from checkpointer and continue.

## `AgentState`

The state the agent threads through the loop.

```swift
public struct AgentState: Codable, Sendable {
    public var threadId: String
    public var messages: [Message]
    public var stepCount: Int
    public var scratchpad: [String: JSONValue]
    public var pendingToolCalls: [ToolCall]
    public var lastFinishReason: FinishReason?
}
```

`scratchpad` is the per-run mutable bag for middleware to share data (e.g., RAG retrieved context).

## `AgentMiddleware`

Hooks into the loop without modifying the agent.

```swift
public protocol AgentMiddleware: Sendable {
    func beforeRun(_ state: AgentState) async throws -> AgentState
    func beforeStep(_ state: AgentState) async throws -> AgentState
    func afterStep(_ state: AgentState, events: [AgentEvent]) async throws -> AgentState
    func afterRun(_ state: AgentState, finalEvent: AgentEvent) async throws -> AgentState
}

extension AgentMiddleware {
    public func beforeRun(_ state: AgentState) async throws -> AgentState { state }
    public func beforeStep(_ state: AgentState) async throws -> AgentState { state }
    public func afterStep(_ state: AgentState, events: [AgentEvent]) async throws -> AgentState { state }
    public func afterRun(_ state: AgentState, finalEvent: AgentEvent) async throws -> AgentState { state }
}
```

Default no-op for each method; implementations override what they need.

### Built-in middleware (in `Halyard`)

Auto-installed by `Agent.init` when their dependencies are present:

- `LoggingMiddleware` — emits `swift-log` lines for each step.
- `CheckpointMiddleware` — writes a checkpoint after every step (if `checkpointer` is configured).
- `HistoryMiddleware` — loads persisted history on `beforeRun` and, after every step, saves the run's conversation to `ChatHistory`: the run's input, then each assistant and tool message the loop appended, once and in order. It tracks what is already stored by identity rather than by position, so the window, summarization and recall middleware can reshape `state.messages` freely; `.system` context they inject (summaries, recalled memories) is never saved.

User-composable (you add these to `AgentConfig.middleware` as needed):

- `HistoryWindowMiddleware(maxTurns:maxTokens:tokenCounter:)` — caps the message slice the provider sees per step. System messages always survive; tool messages stay paired with their assistant call; the most recent user/assistant pair always survives even if both caps want to drop them. The message cap never cuts into the turn in progress (S12c); over the token cap that turn's oldest results become notes that keep the call and a digest's saved reference, and whole call-and-result pieces go only if the notes still don't fit. Default token counter is a 4-chars-per-token heuristic; inject a real tokenizer when you need exact accounting. Pair with `HistoryMiddleware` (loads from store) — this middleware shapes what's sent on the wire, never persistence.
- `HistorySummarizationMiddleware(triggerAfterTurns:keepRecentTurns:summarizer:)` — when the non-system message count exceeds `triggerAfterTurns`, compresses the older portion into a single `.system` summary message. The summarizer is a caller-supplied async closure that takes the older slice and returns the summary text (typically a cheap LLM call). Per-process result cache so re-running with the same slice doesn't re-summarize. Fail-open: a summarizer error leaves state untouched and the turn proceeds with the full transcript.
- `RAGMiddleware(memoryStore:namespace:topK:onRecall:)` — on `beforeStep`, embeds the latest user message, recalls top-K matches from the per-user `MemoryStore` namespace, and prepends them as a fresh `.system` message. The optional `onRecall` callback lets the UI show which memories were injected.
- `FactExtractionMiddleware(gate:extractor:extraMetadata:)` — notes the run's user message in `beforeRun` and, once the run has finished (`afterRun`), passes it to a caller-supplied extractor (typically a cheap LLM), proposing each returned fact to a `MemoryGate`. The gate validates, dedupes against existing memory, stamps `metadata["source"] = "auto_extracted"`, and writes. Runs once per turn however many steps it took, and reads the noted message even if a window has trimmed it from the list; `extraMetadata` receives that message for provenance. Errors are swallowed — the user has already seen the reply.

The typical chain on a chat surface that wants the full memory stack:

1. `HistoryMiddleware` — load persisted history
2. `HistorySummarizationMiddleware` — compress older portion
3. `HistoryWindowMiddleware` — hard cap (belt-and-braces)
4. `RAGMiddleware` — prepend recalled facts
5. `FactExtractionMiddleware` — mine the user turn after the run

Pair with `HistoryRetentionPolicy` (Layer 4) on app launch to bound the disk side.

### Built-in middleware (in `HalyardApple`)

- `OSLogMiddleware` — sugar over `LoggingMiddleware` using `OSLog`.
- `MetricKitMiddleware` — emits MetricKit signposts for each step.

## `Agent`

```swift
public actor Agent: Runnable {
    public typealias Input = AgentInput
    public typealias Output = AgentEvent

    public init(config: AgentConfig)

    public nonisolated func stream(
        _ input: AgentInput,
        options: RunOptions
    ) -> AsyncThrowingStream<AgentEvent, Error>
}
```

`Agent` is an actor so its internal state (in-flight runs, sequencing) is data-race-free. The `stream` function is `nonisolated` because it constructs an `AsyncThrowingStream` and dispatches work into a `Task`.

## The control loop

The heart of the agent. Pseudocode:

```
1. Set up: build initial AgentState from AgentInput
   - new run: load history (if configured), append input, run beforeRun middleware
   - resume: load state from checkpointer, continue

2. Yield .stepStart(0)

3. For step in 0..<maxSteps:
     a. Run beforeStep middleware
     b. Apply HistoryPolicy to select messages for the model
     c. Yield .assistantStart
     d. For try await event in provider.stream(messages, tools, options):
          - case textDelta(s): yield .textDelta(s); append to growing assistant message
          - case toolCallStart(c): start collecting; yield .toolCallRequested(c)
          - case toolCallDelta(id, d): merge into pending tool call
          - case toolCallEnd(id): finalize tool call
          - case messageStop(reason): break
     e. Append the final assistant message to state.messages
     f. If no tool calls: yield .finish(reason); run afterStep middleware; break
     g. Execute tools (parallel if config allows):
          for each toolCall:
            yield .toolExecutionStart(id)
            execute (with timeout, with cancellation)
            yield .toolExecutionEnd(id, result)
            append tool result message to state.messages
     h. Increment stepCount
     i. Run afterStep middleware
     j. Yield .stepEnd(step)

   If a step's request fails with a context overflow or an empty
   response before any text was shown, the step sends it once more,
   smaller (D3): provider-run tool calls kept, earlier results left out,
   this turn's results cut, and no tools once the turn has results.
   An overflow after text was shown ends the reply there instead,
   keeping the text and the calls the provider ran (D3b). Each logs a
   notice on `com.halyard.agent.recovery`.

   When the provider reports a step's input tokens and
   `AgentConfig.tokenCalibration` is set, the step records them against
   the assembler's estimate, so a `CalibratedTokenCounter` over the same
   calibration prices the next request in the model's tokens (A1).

   At the start of the turn, when `AgentConfig.deviceConditions` is set,
   the agent reads the device's conditions once and `DeviceAdaptation`
   shapes the turn's limits and context budget (D2); critical heat
   refuses the turn with `providerUnavailable` before `beforeRun`, so
   nothing is saved and the app can resend to a cloud model. Offline,
   tools whose definition says they need the network are not offered,
   and the system prompt names them and says why (D5).

   Before each step the turn's `TurnBudget` decides whether it must be the
   wrap-up (D1): the last of `maxSteps`, the last model call left
   (`TurnLimits.modelCalls`, hidden calls and reservations counted), the
   turn's output tokens spent, `wallClock` passed, or the same tool failed
   `repeatedFailures` times in a row. The wrap-up offers no tools, adds
   `TurnLimits.wrapUpNote` to the system message, caps the reply at
   `wrapUpTokens`, never runs or saves a tool call, and answers with
   `fallbackAnswer` if the model says nothing. It always ends the loop.

4. If the wrap-up was for maxSteps: yield .finish(.maxStepsReached), with an answer

5. Run afterRun middleware

6. Stream finishes
```

## Translating `ProviderEvent` → `AgentEvent`

Most events translate one-to-one, but some require buffering:

| ProviderEvent | AgentEvent |
|---|---|
| `messageStart` | `assistantStart` |
| `textDelta` | `textDelta` |
| `toolCallStart` | (collected; emitted as `toolCallRequested` after `toolCallEnd`) |
| `toolCallDelta` | (merged into pending) |
| `toolCallEnd` | `toolCallRequested(finalToolCall)` |
| `messageStop(reason)` | (used for control flow; emits `.finish` later if no tool calls) |
| `usage` | (recorded in state metadata; not emitted by default) |

Tool calls are the tricky case: the agent must wait for the full call (with arguments parsed) before it can execute. Streaming tool argument deltas to the user is uncommon and not exposed by default.

## Tool execution

```swift
private func executeTools(
    _ calls: [ToolCall],
    config: AgentConfig,
    context: ToolContext
) async throws -> [(ToolCall, ToolExecutionResult)] {
    if config.parallelToolCalls {
        return try await withThrowingTaskGroup(of: (ToolCall, ToolExecutionResult).self) { group in
            for call in calls {
                group.addTask { try await self.executeOne(call, config: config, context: context) }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
    } else {
        var results: [(ToolCall, ToolExecutionResult)] = []
        for call in calls {
            results.append(try await executeOne(call, config: config, context: context))
        }
        return results
    }
}
```

Each tool execution goes through `ToolInvocationPipeline`, the one path every tool call takes whether the agent loop runs it or a provider runs it inside its own session (G1). In order, it:

- Counts the call against the runaway guard's limit when one watches the attempt, and refuses it past the limit with `RunawayGuard.toolCallLimitMessage`.
- Runs it under `config.toolTimeout` (60 s by default). The tool runs in its own task: on timeout it is cancelled and left behind, so a tool that ignores cancellation (a blocking call, a server that never answers) cannot hold the turn.
- Turns errors and timeouts into a `ToolExecutionResult(isError: true, ...)` rendered with `ToolFailure.guidance`. The agent does not propagate the error up — failed tools become `tool` messages with error content, and the model can react.
- Bounds the text (below), and reports the call to `config.onToolInvocation`.

With `config.toolCallLedger` set (G2), the agent binds a `ToolCallScope` for the run and the pipeline journals each call to it: pending before anything else, started just before the call runs, finished with the text the model read; a call that cannot be recorded is not run. The agent closes a run's records once the step that made them is saved (after `afterStep`), and all of the thread's once a run finishes. Records still open when the next run starts belong to a run that was killed or cancelled mid-step: `HistoryMiddleware(history:toolCallLedger:)` writes them into the thread before loading it (a finished call with its result, a started one as "outcome unknown, do not call it again", a pending one as "not run"), and the pipeline answers a repeat of an interrupted call (same tool, same arguments) from its record instead of running it. A run cancelled while its tools ran ends without saving that step.

With `config.toolGate` set (G3), the pipeline decides each call after the runaway guard counts it and before it starts. A grant from `ToolGrantStore` allows it; otherwise the gate's mode and the tool's `ToolDefinition.effect` decide: `.always` runs everything, `.auto` runs read-only calls and asks about the rest, `.only(names)` runs read-only calls and the named tools and denies the rest, `.never` runs read-only calls and denies the rest. An unknown effect counts as destructive. An ask goes to the app's `ToolApprover`, which can allow once, allow for the thread (a grant the app's store keeps across agents), or deny; with no approver, an ask is a denial. A denied call does not run: the model reads `ToolGate.deniedText` as a failed result and the turn goes on. The gate never calls a model. `ToolInvocation.decision` says who decided (rule, grant, user, unanswered).

To ask the user, pass a `ToolApprovalCenter`'s `approver` (G4). Each ask waits as a `PendingToolApproval` the app shows as a card or a lock-screen notification (`ToolApprovalNotifications` in HalyardApple) and answers with `answer(_:with:)`. An ask nobody answers within the center's `timeout` ends as `.noAnswer` and the call does not run; a cancelled run withdraws its ask; an answer to an ask that already ended does nothing. Grants persist with `GRDBToolGrantStore` and are listed for Settings by `grants(threadId:)`.

With `config.toolAudit` set (G5), every call the pipeline ends, whoever ran it, appends one `ToolAuditRecord`: the call and run ids the ledger uses, the tool, arguments and declared effect, the gate's decision (decider and reason; "no gate" when there is none), how it ended (`ToolCallOutcome`), when it started, how long it took and how long its result was. `SessionBundle.including(toolAudit:)` exports a thread's rows.

Grants are pinned (G6): each call carries its tool's `ToolDefinition.descriptorHash` (a card carries the original's), a grant stores the hash it was given for, and a grant whose tool has since changed is dropped and the user asked again, with `changedSinceGrant` set on the request.

With `config.guardrails` set (G7), each call passes `beforeToolCall` before the gate (a guardrail can let the gate decide, make it ask even past grants and rules, or block the call), each result passes `afterToolResult` before it is bounded or saved, and each request passes `beforeModel` after every middleware. `Guardrails.standard` redacts secrets and card numbers both ways, makes side effects ask once a result in the run reads like instructions, and adds one line to the system prompt saying tool output is data, not instructions. All rules: no model call.

`FoundationModelsProvider` wraps every tool it hands its session in the same pipeline, with its own `toolTimeout` and `onToolInvocation`, so a typed tool that hangs or throws on device ends as a failed result the model reads, not a stuck or failed turn. Later per-call work (a ledger written before the call, an approval gate) belongs in the pipeline, so it applies on both paths.
- Cancellation honored: if the agent's `RunOptions.cancellation` is cancelled, in-flight tools are cancelled too.
- Large results are digested before they join the conversation (`ToolResultPolicy`). A result over the policy's `maxTokens` becomes a header (tool, size, JSON shape or line count), the opening of the result, and a footer; the whole result is saved in a `ToolResultStore` under a content-derived reference (`result-<hash>`). With `ReadToolResultTool` (`read_tool_result`) registered, the footer tells the model how to read on by offset or search by text. Results a provider ran itself (`toolCallExecuted`) take the same path, and `FoundationModelsProvider` applies its own policy to every tool it hands its session, since the session feeds a tool's output straight back to the model. Both default to the budget's `toolResultTokenLimit` and the shared in-memory store, so the digest the model reads in-turn is the one history saves.
- A turn's results share one result allowance (S13c). `DefaultContextAssembler` fits the results between two user messages into `toolResultTokenLimit` together: each keeps what it costs up to an equal part, what smaller results leave goes to larger ones, and none is cut below `minimumResultShare` (160 tokens); when a turn fetched more results than that allows, the oldest become notes that name the tool and, for a digest, the saved reference to read it back. A digest is shrunk with its header and footer kept and its read-on offset moved to where the shorter opening stops; other results are cut with a visible marker. `FoundationModelsProvider` gives the tools of one model attempt a shared `ToolResultAllowance`: the first result may use the whole share, each later one what the earlier ones left, down to the same floor, so a turn that fetches several large results stays within about one share while the session is still running.
- Tool selection follows the task, not just the latest message. `DefaultContextAssembler` keeps a working set: tools the model called in the last `workingSetTurns` (default 3) turns, at most three, plus their family, meaning tools whose names share the most `_`-separated segments. A turn whose matches touch the task, or that matches nothing, is a follow-up: its two best matches, then the working set, then the family ranked on this message and the previous one. Other turns get the plain ranking, with the working set after it. `workingSetTurns: 0` turns this off.
- Tool definitions are priced as well as counted. `DefaultContextAssembler` keeps the selected tools within the budget's `toolTokenLimit`. It first swaps the lowest-ranked definitions for a `ToolCard` (the name, one sentence, one `Arguments:` line, and a schema without prose), and then drops the lowest-ranked tools, never a pinned one or one already called this turn. `ContextAllocation.compactedToolNames` lists the cards, and `FoundationModelsProvider` gives its session a card's description whenever it is shorter than the tool's own. The provider also caps each reply at `GenerationOptions.maxTokens`, 768 by default, the output the budget holds back.

## Cancellation

The agent honors three cancellation paths:

1. The Swift `Task` running the stream is cancelled — `Task.isCancelled` checked at every yield point.
2. `RunOptions.cancellation.cancel()` — checked at the same yield points.
3. `RunOptions.deadline` exceeded — wrapped via `withTimeout`.

When cancelled:

- In-flight provider stream is cancelled.
- In-flight tool executions are cancelled.
- The stream emits `AgentEvent.error(.cancelled)` and finishes.
- The latest checkpoint is *not* updated (cancellation does not corrupt state).

## Capability adaptation

If `provider.capabilities.supportsToolUse == false`, the agent uses a fallback strategy:

- Inject a system prompt instructing the model to emit JSON tool calls in a specific schema.
- Parse the assistant's text output for tool calls.
- The user-facing API is identical.

If `provider.capabilities.supportsParallelToolCalls == false` and `config.parallelToolCalls == true`, the agent silently serializes (config asks for parallel; provider doesn't allow; serialize).

## Built-in tools: ask_user and update_plan (H5)

`BuiltInTools.askUser` and `BuiltInTools.updatePlan` are ordinary
`AnyTool`s that the loop understands. They are off unless the app adds them
to `AgentConfig.tools` (`BuiltInTools.all` adds both). A run without them
offers the same tools and pays the same tokens as before. Both declare
`effect: .readOnly`, so a `ToolGate` never asks about them.

- **`ask_user(question, options?)`**: once the call has run, the step ends
  the turn on the question. No model call follows.
  - The question is the turn's last assistant message. Its
    `BuiltInTools.askedQuestionKey` metadata holds the suggested answers.
  - The user's next message is the answer.
  - Because the question is saved like any reply, it survives
    backgrounding, a kill and a relaunch with nothing waiting in memory.
  - This applies to both shapes:
    - agent-run tools;
    - provider-run tools (Foundation Models runs the call itself and may
      go on writing; the turn still ends on the question).
  - A failed or denied call (no `"asked"` result) does not end the turn.
- **`update_plan(steps)`**: echoes the whole plan as numbered steps
  (`[ ]`, `[~]` and `[x]`). The latest plan is the last result of the tool
  in history. An app shows it from the tool events.

## Unattended approvals: `ApprovalInbox` (H7)

A run with nobody watching, such as a Brief, a scheduled agent or a
workflow in a background task, must never approve a call itself. Give its
gate `ApprovalInbox.approver`, or set `SessionParts(inbox:)`, which takes
the place of `approvals`.

- **Park.** A call the gate would ask about is saved in the inbox and
  doesn't run. The approver returns `.parked`, the gate's decider is
  `.parked`, and the model reads `ToolGate.parkedText`. Inside a
  `Session`, the turn also stops after the step and waits (`TurnStop`,
  H3).
- **Notify.** `updates()` streams the pending calls. The app posts a
  notification for each new one.
- **Answer.** `answer(id, with:)`, then `Session.wake()`, or
  `finishCutTurn()` after a relaunch. The resumed run calls the tool again,
  and the gate uses the stored answer once, for that exact thread, tool
  and arguments.
- **Keep.** `FileParkedApprovalStore` keeps parked calls across a kill.

## Subagents: `delegate` (H6)

`Delegation(provider:tools:)` vends a `delegate` tool (`delegation.tool`).
The model uses it to hand a self-contained task to a child agent. It is off
unless the app adds the tool.

- **Own window.** The child starts from the task alone, so its tool
  results never enter the parent's context. The parent reads a digest of
  at most `digestTokens` (200 by default), cut at a word.
- **Tool subset.** The call may narrow the child's tools by name. It can't
  add one, and `delegate` itself is never among them, so delegation is
  one level deep. A nested call fails.
- **Shared budget.** The child's `TurnLimits` are tightened to what the
  parent's turn has left, keeping one model call for the parent's answer.
  Its model calls and output tokens count against the parent's turn.
- **Same governance.** The parent's `ToolGate`, audit and guardrails decide
  the child's calls. The child keeps no ledger: after a crash, the whole
  delegated task runs again.
- **One at a time.** Children run in arrival order, even when the model
  asks for two at once. A phone has one GPU.

An agent is still a `Runnable`, so wrapping one in a custom `Tool` remains
possible. `delegate` adds the budget, depth, governance and digest rules a
phone needs.

## Concrete example

```swift
let agent = Agent(config: AgentConfig(
    provider: FoundationModelsProvider(model: .systemDefault),
    tools: [AnyTool(WeatherTool(httpClient: client)), AnyTool(CalendarTool())],
    systemPrompt: "You are a helpful assistant.",
    history: SwiftDataChatHistory(...),
    checkpointer: SwiftDataCheckpointer(...),
    middleware: [RAGMiddleware(memoryStore: memory, namespace: ["user", userId], topK: 5)]
))

for try await event in agent.stream(.message(.user("What's on my calendar tomorrow?")), options: .init()) {
    switch event {
    case .textDelta(let s):
        await ui.appendText(s)
    case .toolCallRequested(let call):
        await ui.showToolBadge(call.name)
    case .toolExecutionEnd(let id, let result):
        await ui.completeToolBadge(id, success: !result.isError)
    case .finish(let reason):
        await ui.markComplete(reason)
    case .error(let err):
        await ui.showError(err)
    default:
        break
    }
}
```

## Sessions (H1)

An `Agent` runs one turn. A chat is many, and what makes a chat hold up
over hundreds of turns lives between them: the rolling summary, the
journal of tool calls, "allow always" answers, the audit, what the model
really counts, which server is out of quota. Building an agent per send
meant the app had to hand each one the same instances; one it forgot was
rebuilt every turn without a sound (Avyra's summary cache, R6).

`Session` holds them. It lives in `Halyard` itself, not a target of its own:
it is built only from core types (agent, middleware, ledger, gate,
router), it imports nothing from Apple, and every app and runtime, the
on-device model, MLX and the cloud, should reach the same gate, ledger and
audit through it.

```swift
let parts = SessionParts(
    threadId: chat.id,
    history: store.history,
    toolCallLedger: store.toolCallLedger,
    grants: store.grants,
    approvals: approvalCenter,
    audit: store.audit,
    calibration: calibration
)
let session = Session(
    parts: parts,
    provider: onDevice,
    tools: tools,
    deviceConditions: conditionsReader,
    router: ModelRouter(onDevice: onDevice, privateCloud: pcc, cooldown: parts.cooldown),
    blueprint: .standard(StandardSessionOptions(
        systemPrompt: prompt,
        contextBudget: ContextBudget(total: 4096, reservedForOutput: 768),
        summarization: .init(triggerAfterTurns: 8, keepRecentTurns: 4, summarizer: summarize),
        windowMaxTurns: 16,
        gateMode: .auto
    ))
)
for try await event in session.send(.user(text)) { ... }
```

- **One turn at a time.** A send made while a turn runs waits for it, so
  two quick sends can't both load the history before either saves.
  Ending a send's stream cancels its turn, or its wait.
- **Each turn** reads the device's conditions once, routes by them and by
  the whole conversation's size when there is a router (A3), and hands the
  blueprint a `SessionTurn`: the parts, the tools set with
  `setTools(_:)`, the conditions, the route and its model. A blueprint
  must run the turn on `parts.threadId`; the session refuses one that
  doesn't.
- **`state()`** says what the conversation waits on: a running or queued
  turn, approval cards open on the thread (G4), calls an earlier run left
  open (G2), the last route and conditions. **`resume()`** writes those
  open calls back now, rather than at the next send, so a relaunched app
  shows what was running when it was killed.
- **A send can bring its own blueprint** (`send(_:using:)`) for a turn
  that needs things only it has, such as an agent run's record and
  approval mailbox, while still running on the thread's parts and queue.
  AgentKit's `AgentRuntime` sends every run this way through its
  `harness`, so an agent run on a chat's thread waits for the chat's turn
  and journals, audits and counts with the same ledger, audit and
  calibration (`boot(sessionParts:)`), whichever model the host routes it
  to.
- **Backgrounding (H3).** `suspend(grace:toolWait:)` stops the running
  turn at its next safe point (`TurnStop`): a model call at its next
  event, so no token is made while away; never inside a tool call, which
  is let finish (up to `toolWait`) so its result is kept; a call not yet
  started is not started. Steps that finished are saved, the cut step's
  calls are in the ledger, and the reply it had streamed is saved as an
  interrupted reply (`Message.isInterruptedReply`) that the chat shows and
  models never read. `grace` lets a turn finish first (zero for MLX, the
  background task's time for FoundationModels); `requestSuspend()` asks
  for the stop from a callback that can't wait. Sends made while
  suspended wait. `wake()` writes the cut step's calls back and finishes
  the turn on its own stream, without a new message; after a kill,
  `state().awaitsReply` is true and `finishCutTurn()` answers the
  thread's last question.
- **`Harness`** hands out one session per thread, so the chat screen, a
  notification action and a background task share one queue and one set
  of parts. `SessionReference` (`Codable`) finds it again.

`SessionBlueprint.standard(_:)` is the wiring most apps want: history with
the ledger, the summary over the session's cache, the history window, a
gate over the session's grants and approval cards, the audit, an assembler
counting with the session's calibration, and the route's budget and
adaptation. A turn routed to a larger model gets the window and summary
trigger scaled with the model's window. Anything else (recall, fact
extraction with `turn.parts.extractionBacklog`) goes in `middleware`.

## What this layer does NOT include

- Branching/multi-node graphs (Layer 6).
- Concrete provider, memory, or tool implementations.
- UI rendering.
- Tracing/observability platforms.

## Testing

End-to-end agent tests using `MockLLMProvider`:

```swift
let provider = MockLLMProvider(scripted: [
    [.assistantStart, .textDelta("Let me check."), .toolCallStart(...), .toolCallEnd(id: "t1"), .messageStop(.toolUse)],
    [.assistantStart, .textDelta("It's 72°F."), .messageStop(.endTurn)]
])
let agent = Agent(config: AgentConfig(
    provider: provider,
    tools: [AnyTool(MockWeatherTool())],
    history: InMemoryChatHistory()
))

var events: [AgentEvent] = []
for try await event in agent.stream(.message(.user("weather?")), options: .init()) {
    events.append(event)
}

XCTAssertTrue(events.contains { if case .toolCallRequested = $0 { return true } else { return false } })
XCTAssertTrue(events.contains { if case .finish = $0 { return true } else { return false } })
```

These tests run on Linux.

## Future considerations

- **Streaming tool arguments to the user.** Some UIs want to show tool args as they're generated. Add an opt-in `AgentEvent.toolCallArgumentsDelta(id:, delta:)`.
- **Cost tracking middleware.** Easy to write as a middleware that watches `usage` events; not core.
- **Step retries.** If the model fails mid-step, today the whole run errors. A middleware could retry the step. Defer until needed.
- **Speculative tool execution.** When the model emits a tool call, optimistically execute likely follow-up tools in parallel. Advanced; defer.
