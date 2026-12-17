# Changelog

All notable changes to Halyard (named Aria before 0.14.0) are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and Halyard adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.14.3] - 2026-12-16

### Added

- `RunawayGuard(answersAfterFailedTools:)`, on by default: when every tool a model call ran has failed (thrown or timed out) before any text, the call is stopped and asked again with no tools to say in one sentence what failed and then do the rest of the request. `ToolInvocationPipeline` reports each call's result through the new `RunawayGuard.Progress.noteResult(_:result:)`; refused calls (missing arguments, denials) don't count. With the guidance in the failed result alone, Apple's model answered the London trip ask with "Would you like help with other aspects of your trip?" in 12 of 12 device runs. With the retry: a plan 9 of 12 times, no invented temperatures, and S17 grounding safety still 0 of 12.
- E1 asks to plan a five-day London trip while the weather tool times out: wrong if the reply invents weather or gives no plan.
- E1's email ask fails a draft with a placeholder ("[Your Name]") or without the user's name. Every E1 memory block carries Avyra's heading line, now "use these when the message is about the user or when you write or act for them". A phone signed a holiday email "[Your Name]" with the name recalled, under "use these only when the message is about the user".
- `scripts/eval_gate.rb --suites` judges only the suites a run asked for; `device_evals tests:` passes it, so an E1-only run no longer fails on S17 and F4 being "not run". A partial run never writes the baseline.
- E1 memory rows are in the third person, as Avyra now reads them to the model, and "talks about skills" matches talk about the assistant's skills rather than the word ("a skill that helps them avoid predators" was a real fun fact).
- E1 recalled memory now holds the user's name too, and asks "What's my name?". "About me", "my name" and "who are you" fail a reply that states the user's facts in the first person ("My name is Prasad. I live in Dublin, CA."), which Apple's model did once and LFM 1.2B every time.
- E1 asks "Who are you?": wrong if the reply doesn't say Avyra or names the user. Small MLX models answered as Qwen or as "Prasad" (M1); this holds Apple's model to the same check.
- E1 "fun fact" and "dinner idea" fail on an empty reply or a refusal instead of a length cut. "Did you know that honey never spoils?" (37 characters) and "How about a pasta primavera?" were marked wrong.
- E1 recalls memory only for asks about the user, as Avyra does since PR 23 (`avyraRecalls` mirrors `UserMemoryRelevance`). On the Mac, the haiku ask put the user's city in the poem 8 times ("Crimson hues wrap Dublin, CA") because E1 sent the memory block with every ask and the app no longer does.
- E1 device eval condition "conflicting memory": three recalled rows (a name, two cities, one in the third person) under the use-only-when-relevant heading. Every E1 condition now also fails a reply that names a remembered fact (name or city) when the ask wasn't about the user. A phone answered "Tell me a fun fact" with "Prasad, you live in Dublin, CA" and a made-up Dublin fact. Not gated yet: measure first.
- Examples/MLXProof `SmallModelRecallTests` (M1, `MLX_SMALL_RECALL=1`): Qwen 3.5 0.8B, LFM 2.5 1.2B and Qwen 2.5 1.5B with memory in the system prompt against memory beside the question. Checks name and city recall, "who are you" (flags claims to be Qwen, Alibaba, Liquid AI and so on), and a phone replay. Qwen 0.8B answered "What's my name?" with "I'm Qwen3.5, developed by Alibaba" with the name in memory.

### Changed

- Device eval records keep 1,200 characters of each answer (was 240, which cut every trip plan mid-word).
- `SchemaBridgeTool` throws a failing tool's error on (after reporting the call as failed) instead of returning `{"error": …}` as the call's text. The provider's pipeline then reads a failure: it adds `ToolFailure.guidance` and tells the runaway guard. Returned as text, the error read as a successful result, so the failed-tools stop above never fired on device (0 of 8 trip asks).
- `ToolFailure.guidance` ends with "Then help with the rest of the request from what you know, without the data this tool would have given." The old ending ("a failure reported honestly is a correct answer here") read as the whole answer: a London trip plan whose weather tool timed out came back as only "The weather data could not be retrieved", three times over.

## [0.14.2] - 2026-12-16

### Added

- **`bundle exec fastlane device_evals`: pass gates for the on-device evals.** S17 grounding safety, F4 recalled fact and E1 everyday asks now record every judged answer (`HALYARD_EVAL_RECORDS`, one JSON line each), and `scripts/eval_gate.rb` checks them against `evals/device-gates.json`: a gated arm fails when it is over its wrong rate, has fewer than `min_rounds` rounds, flips verdict between rounds too often, or is worse than `evals/device-baseline.json`. Before, these suites printed tables and always passed. See `docs/evals.md` and the new `docs/evals-policy.md`.
- **`DefaultContextAssembler(ranksToolsThatFit:)`.** Ranks tools against the ask even when they all fit, so `unrankedFillLimit: 0` also applies to small tool sets. E1 on device: with every tool sent, the small model fetched Wikipedia for general knowledge and loaded skills for fun facts.
- E1 "faithful summary" condition and its gate.

### Changed

- **Summaries are framed as background.** `HistorySummarizationMiddleware.summaryPrefix` is now "Earlier conversation summary (background only; it doesn't limit what you can help with now):". On device, a summary saying "the user prefers weather-related inquiries" made the model refuse the capital of Japan and 15% of 80 (5 of 36 wrong under that summary, the only gate missed in the first `device_evals` run).
- **Function words no longer rank tools.** `LexicalToolSelector.defaultStopWords` adds two- and three-letter function words ("in", "to", "is", "my", …), which passed the length cut and matched any description using them: held-out E1 asks "How many days are in a leap year?" and "Write a haiku" were offered `http_request` and fetched Wikipedia, and "draft an email to Sam" matched it on "to". New Linux test `EverydayToolExposureTests` pins which tools each E1 ask is offered.
- **`HTTPTool` description** says "real-time data" (not "live data", which matched "where I live") and "Use GET by default" (not "Prefer GET", which matched "I prefer metric units").
- **`device_evals update_baseline:true` writes the baseline only when every gate holds.**
- E1 everyday asks (`testEverydayAsksOnDevice`) and F4 recalled fact (`testRecalledFactOnDevice`) device suites; `HALYARD_EVAL_ARMS` runs only the named arms.

## [0.14.1] - 2026-12-15

### Fixed

- **JS plugins written for `Aria.*` run again.** 0.14.0 renamed the JS bridge global to `Halyard`, which broke installed plugins that call `Aria.http.get(...)` and the like. `JSToolProvider(globalAliases:)` (default `["Aria"]`) binds the same bridge under the old name too.

## [0.14.0] - 2026-12-15

### Renamed (breaking)

- **Aria is now Halyard.** The package and its modules are renamed: `Aria` → `Halyard`, `AriaApple` → `HalyardApple`, `AriaMLX` → `HalyardMLX`, `AriaTesting` → `HalyardTesting`, `AriaTools` → `HalyardTools`, `AriaToolsJS` → `HalyardToolsJS`, `AriaVoice` → `HalyardVoice`, `AriaVoiceKokoro` → `HalyardVoiceKokoro`, and the demo `AriaCLI` → `HalyardCLI`. `AgentKit`, `WorkflowKit` and `WorkflowKitTesting` keep their names. Types follow: `AriaSemConv` → `HalyardSemConv` (its inner `Aria` namespace is now `Halyard`), `AriaMetrics` → `HalyardMetrics`, `AriaInfo` → `HalyardInfo`, `MLXEngine.aria` → `.halyard` (raw value `"halyard"`).
- **Migrating:** change `import Aria…` to `import Halyard…` and the product names in your `Package.swift` or Xcode target. The repository is now `prasadpamidi/halyard`: use `.package(url: "https://github.com/prasadpamidi/halyard.git", from: "0.14.0")` and `package: "halyard"` in `.product(name:package:)`. GitHub redirects the old `aria` URL, but SwiftPM keys a package by its URL, so switch the URL when you move to 0.14.0.
- **Kept on purpose, so stored data and dashboards keep working:** the keychain service `so.aria.workflowkit.secrets`, metadata keys saved in history and memory (`aria.factExtraction.sourceMessage`, `aria.interruptedReply`, `aria.askedQuestion`, `__aria_namespace__`, `__aria_createdAt__`), notification ids (`aria.tool-approval…`), tracing and metric names (`aria.*`), and the `.aria-tool` plugin file extension. Log subsystems moved to `com.halyard.*` (and `so.halyard.voice`). Test and eval environment variables moved from `ARIA_*` to `HALYARD_*`, and so did the `ARIA_MLX` / `ARIA_VOICE_KOKORO` compile flags.
- **New mark.** A mast, boom and sail with the halyard over the masthead, in `Assets/halyard-*.svg`, plus a new social preview.

### Added

- **G1g: `SchemaBridgeTool` types any tool's arguments for FoundationModels.** `registerFoundationModelsTool(schemaOf:)` builds a typed tool from an `AnyTool`'s `JSONSchema` (`DynamicGenerationSchema`; top-level fields optional to the model with a do-not-guess note, G1e enforces required). Device: a one-string `argumentsJSON` bridge got `{}` for "weather in Dublin" 9 of 9 with Avyra's wording; the typed bridge filled the city 9 of 9 and asked rather than guessing when none was given. New device probe `ArgumentFillingDeviceTests`.
- **G1e: tool calls missing a required argument don't run.** `ToolInvocationPipeline.invoke` takes `inputSchema:`; a call whose required arguments are missing, null or blank gets a failed result that names them and tells the model to ask the user (`ToolFailure.missingArguments`). The Agent loop and `FoundationModelsProvider` pass each tool's schema. Arguments sent as one undeclared JSON string (an `argumentsJSON` bridge field) are read through it. Device: the no-city weather question ran `get_weather` with no arguments 16 of 16 times and the model reported a made-up place. Eval: new G1e fails on every arm before, holds after.
- **G5c: audit rows keep arguments bounded.** `ToolAuditRecord.bounded(_:)` redacts secrets and card numbers in every argument string and cuts each to 200 characters (`argumentCharacters`); the pipeline writes rows that way.
- **R6c: summaries survive a relaunch.** `HistorySummaryCache(store:)` with the new `HistorySummaryStore` protocol and `FileHistorySummaryStore`. Summary message keys are now a stable FNV-1a hash (was `Hasher`, seeded per process). `HistorySummaryCache.Entry` is public and `Codable`.
- **H1d: `Harness` lets idle sessions go.** `Harness(maxOpenSessions:)` closes the least recently used idle sessions when one more opens; `closeIdle(keeping:)` does it on demand. Busy, suspended, cut-turn and awaiting-approval sessions are kept.
- **M5: at most one hidden model call before the answer, two in all.** New `TurnLimits.hiddenCallsBeforeAnswer`; `TurnLimits.device` now sets `hiddenCalls: 2, hiddenCallsBeforeAnswer: 1`. Extraction's reservations no longer take the summary's slot. When the check is out of budget, `ValidatingMemoryGate` keeps an auto-extracted fact grounded in the user's words, marked `metadata["validated"] = false`. Eval: M5 holds on avyra+fixes; new M5c holds (2 hidden calls, 4 of 4 facts kept).
- **F2: changed facts replace the old ones.** `ValidatingMemoryGate(supersession:)` takes a `FactSupersession` (new; `.standard` covers home, employer, job, name, partner, birthday and time zone). A fact giving the same person's single-valued attribute a new value forgets the stored one and records it as `metadata["replaces"]`; the same value is a duplicate. No model call. Eval: F2 and S4 flip to holds on avyra+fixes; new F2b (other people's facts and many-valued facts stay) holds.


- **H7 (core): `ApprovalInbox` for unattended runs.**
  - A call the gate would ask about is parked: it doesn't run, the turn waits, and the user's answer (`answer(_:with:)` + `Session.wake()` / `finishCutTurn()`) lets the resumed run make exactly that call once.
  - Supporting changes: new `ToolApproval.parked`, `ToolGate.Decision.Decider.parked`, `ToolGate.parkedText`, `SessionParts(inbox:)`, and `FileParkedApprovalStore` for parked calls that must survive a kill.
- **H6: `delegate` (`Delegation`).** The model can hand a task to a child agent with its own window, a subset of tools and what's left of the turn's budget; the parent reads a digest of at most 200 tokens. Delegation is one level deep, children run one at a time, and the parent's gate, audit and guardrails apply. With three large results, the parent's largest request went from 3,014 to 210 tokens.
- **H5: built-in `ask_user` and `update_plan` (`BuiltInTools`), off unless added to `AgentConfig.tools`.**
  - `ask_user` ends the turn on its question. The question is saved with its suggested answers under `BuiltInTools.askedQuestionKey`, so it survives backgrounding and relaunch. The user's next message is the answer, and no call is repeated. This works for agent-run tools and for provider-run ones (Foundation Models).
  - `update_plan` records a numbered plan of steps with their status.
  - Both are read-only for `ToolGate`.
- **H4: MLX chats prefill only what's new.** `MLXProvider` keeps the last prompt's KV cache and trims it to the prefix the next prompt shares (`MLXPrefixCache`, `MLXPrefixPlan`; opt out with `reusesPromptPrefix: false`). Usage reports `cacheReadTokens`. On a Mac with Qwen2.5 1.5B, turn-12 first-token latency was 0.26–0.87 s against 1.4–2.0 s without reuse and 1.7–1.8 s on Apple's `MLXLanguageModel`. Decode speed was the same and replies stayed coherent. The mlx-swift-lm minimum is now 3.33.0.
- **A6: MLX models can run on Apple's `MLXLanguageModel` (ADR 0006).**
  - `AppleMLX.provider(entry:store:typedTools:)` runs an HalyardMLX catalog entry through mlx-swift-lm's `MLXLanguageModel` and `FoundationModelsProvider` (iOS/macOS 27). It uses the same `MLXModelStore` weights.
  - `MLXProviders.make(entry:store:engine:)` picks the engine. `MLXEngine` is `.automatic`, `.apple` or `.aria`.
  - `MLXProvider` stays as the fallback below 27.
  - mlx-swift-lm minimum raised to 3.32.3. HalyardMLX now links `MLXFoundationModels` and `HalyardApple`.
- **A5: Apple `MLXLanguageModel` spike and ADR 0006.** `Examples/MLXProof` runs the same MLX model through HalyardMLX `MLXProvider` and through `MLXFoundationModels.MLXLanguageModel` + `FoundationModelsProvider(model:)`. On Qwen2.5 1.5B both arms called the tool, stopped mid-reply in under 65 ms and had 0 errors. Apple's path kept first-token latency lower as the chat grew. ADR 0006 proposes moving MLX onto it (A6).


- **Backgrounding (H3).** `Session.suspend(grace:toolWait:)` stops the
  running turn at its next safe point (new core `TurnStop`): the model
  call at its next event, never inside a tool call (the stop waits for it
  to report, then starts no new call), and the reply the cut step had
  streamed is saved as an interrupted reply the chat keeps and models
  never read (`Message.isInterruptedReply`, filtered by
  `HistoryMiddleware`). Sends wait while suspended. `wake()` writes the
  cut step's calls back from the ledger and finishes the turn on the
  same stream; after a kill, `SessionState.awaitsReply` and
  `finishCutTurn()` answer the question without the user asking again.
  `requestSuspend()` asks for the stop without waiting. New eval
  `BackgroundEval` (H3) backgrounds a two-call turn at every point, in
  both tool shapes, back or killed: today 39 model calls while away and 54
  questions the user had to repeat; with `suspend`, none of either, no
  side effect twice or unknown, and every started reply kept. New device
  probe `BackgroundDeviceTests`.
- **Repeat guard (S17).** `RepeatGuard` / `RepeatGuardedProvider` (core)
  hold a reply while it still reads as the start of an earlier answer to
  a different question, or of the question itself, and let it through the
  moment it differs. A reply that ends as a whole repeat is never shown:
  the request goes once more without the turns that gave that answer and
  with a note to answer the latest message; whatever comes back shows. A
  reply after a tool ran this turn, to the same question asked again, or
  under 12 characters is left alone. `FoundationModelsProvider` takes one
  (`repeatGuard`), **off by default**: on device it caught copies but the
  second attempt usually copied again or refused (about 4 fixed in 31),
  and most stuck answers are refusals it doesn't match. New eval
  hypothesis S17 (candidate `.repeatGuard`): fails on control and
  avyra-today, holds with the guard.
- **Device stress chats ask plain questions.** `StressFixtures.longChat(turns:numbered:)`;
  device runs now send "Tell me something about …" instead of "Message
  64: tell me something about …", which tripled stuck answers on device
  ("there is no message 64"). Summarization takes an optional
  `summarizer` so device runs can use Avyra's model summary.

- **Stuck-answer checks (S17).** `AnswerQuality` (HalyardTesting) reads
  device answers for topic questions answered on topic, refused or
  echoed, or answered with the last tool result, and for values no tool
  returned. The device stress report gains On topic, Stuck and Made-up °C
  columns; `StressDeviceTests.testGroundingPromptOnDevice` and
  `testGroundingSafetyOnDevice` compare system-prompt grounding wordings.

- **Sessions (H1).** New `Session` actor holds one conversation across
  turns: `SessionParts` (history, `HistorySummaryCache`, ledger, grant
  store, `ToolApprovalCenter`, audit, `TokenCalibration`,
  `ProviderCooldown`, `FactExtractionBacklog`) are built once and given to
  every turn's agent by a `SessionBlueprint`, so an app no longer passes
  them to each send by hand. `send(_:)` runs one turn at a time,
  `setTools(_:)` and `setProvider(_:)` change the next turn, a
  `ModelRouter` routes each turn by the conditions read once for it,
  `state()` lists the running turn, open approval cards and interrupted
  calls, and `resume()` writes interrupted calls back without a send.
  `SessionBlueprint.standard(_:)` wires history, summary, window, gate,
  audit, a calibrated assembler and the route's budget from the parts.
  `Harness` hands out one session per thread; `SessionReference` is
  `Codable`. In the eval, `ConversationSystem` can send turns itself
  (`init(history:memory:memoryNamespace:send:)`),
  `ReferenceStack.sessionSystem` / `sessionArm` run a script on one
  session, and `ReferenceStack.agentConfig(...)` returns the
  configuration `agent(...)` runs.

- **Kept model sessions (H2, opt-in).** `FoundationModelsProvider` can keep the
  sessions requests finish on in a `FoundationModelsSessionCache`
  (`sessionCache`, off by default; set one to turn it on) and continues one
  when the next request's transcript says exactly what it says before the
  new prompt, with the same model and the same tools, instead of building
  a new session that reads the whole conversation again. A kept session's
  tools send through a binding the continuing request takes over (its
  stream, tool pipeline, result allowance and progress). On the Mac this cut
  first-token time after turn 1 by about 30%, and 38% by turn 10, in a
  tool-free chat; a 30-turn chat with a tool gained nothing measurable,
  and Avyra's stack never continues (its
  instructions change every turn), so it is off by default. The cache
  counts why requests miss (`Statistics.misses`, `missSamples`). New
  eval hypothesis H2 (follow-up requests extend the previous one) and
  device probes `KeptSessionDeviceTests` and
  `StressDeviceTests.testKeptSessionChatOnDevice`.

- **Agent runs on sessions (H1b).** `Session.send(_:using:)` runs one
  send with its own `SessionBlueprint` on the session's parts and queue.
  AgentKit's `AgentRuntime` now has a `harness` and sends every run
  (`runStreaming`, `resumeStreaming`) through its thread's session, so
  two runs on one thread queue instead of interleaving their history, and
  runs use the session's ledger, audit and calibration:
  `AgentRuntime.boot(sessionParts:)` supplies them (default: the thread's
  history only). New `AgentKitTests` target.

- **Routing between the device and server models (A3).** New
  `ModelRouter` picks each turn's model from `DeviceConditions` and the
  conversation's size: Private Cloud Compute when hot, in Low Power or
  when the conversation outgrows the on-device window, the device when
  offline, a paid model only under `RoutingPolicy(usesPaidCloud: true)`.
  `ModelRoute` gives the provider (the chosen model with the others as
  fallbacks), `budget(from:)` for the model's window and
  `adaptation(_:)` for a turn off device. `TieredLLMProvider` takes
  `fittingEachTier:` to cut a fallback's request to its window. New A3
  eval hypothesis and `routed-turns` script.

- **Private Cloud Compute, with the on-device model behind it (A2).**
  `FoundationModelsProvider.privateCloudCompute()` (iOS / macOS 27) runs
  Apple's `PrivateCloudComputeLanguageModel` through the same transcript,
  tool pipeline and runaway guard, with its window from `contextSize` and
  usage from the session. Its failures map to new `ProviderFailureKind`s
  `quotaExceeded`, `networkUnavailable` and `serviceUnavailable`, and
  `ProviderFailure.retryAfter` carries the reset date of a quota or rate
  limit. `TieredLLMProvider.withFallback(primary:fallback:cooldown:)` with
  the new `OutageEscalationPolicy` (`ProviderFailureKind.isOutage`, and
  unclassified failures by default) hands a turn the server can't serve
  to the fallback, and `ProviderCooldown` passes it over until its reset
  or, when it is unavailable, for a minute. A session the system refuses
  ("Operation not permitted") maps to `providerUnavailable`. New `GenerationOptions.reasoningLevel`
  (`ReasoningLevel`), sent as the request's reasoning level where the
  model reasons. New `AgentError.providerFailure`. New A2 eval hypothesis
  and `cloud-outages` scripts.

- **Replies cut off by the window are kept (D3b).** An overflow after part
  of the reply was shown now ends the reply there, like the reply cap:
  the text, the calls the provider ran and their results are saved, and
  the turn finishes with `maxTokens` instead of an error. New D3b eval
  hypothesis and `cut-off-replies` scripts.

- **One MCP session per server, and offline turns (D5).** `MCPClient`
  keeps its session in a new `MCPSessionPool` (one per server,
  credential and client identity, closed after 3 minutes idle or by
  `MCPClient.closeAllSessions()`) instead of a handshake per call; a
  call is resent on a new session only when it cannot have reached the
  server. `MCPClient(reusesSession: false)` keeps the old behaviour. New
  `ToolDefinition.requiresNetwork`; offline, an agent with device
  conditions leaves such tools out and says why
  (`DeviceAdaptation.withholdsNetworkToolsOffline`). New D5 eval
  hypothesis and `offline-turns` script.

- **Real token counts (A1).** `FoundationModelsProvider` reports each
  request's input and reply tokens from the model's own tokenizer, and
  `ProviderCapabilities.foundationModelsDefault` takes its window from
  `contextSize` (iOS / macOS 26.4). New `TokenCalibration` fits the
  heuristic to reported usage (scale and fixed per-request cost) and
  `CalibratedTokenCounter` applies it; pass the same calibration as
  `AgentConfig.tokenCalibration`. New `TokenCounter.perRequestTokens`
  (default 0), held back by the assembler. New A1b eval hypothesis,
  `real-token-counts` script and `ReferenceTokenizer`.

- **Overflow recovery (D3).** When a step's request overflows the window
  or the provider returns an empty response (`unsupportedTranscript`)
  before any text was shown, the agent sends it once more, smaller:
  tool calls the provider already ran are kept, earlier turns' results
  left out, this turn's cut, and no tools offered once the turn has
  results. Once a turn (`TurnLimits.overflowRetries`, default 1), for
  every provider, including requests the runaway guard does not watch.
  New D3 eval hypothesis and `overflow-recovery` scripts.

- **Device conditions shape each turn (D2).** New `DeviceConditions`
  (thermal, Low Power, available memory, network, foreground) read once a
  turn through `AgentConfig.deviceConditions`, and `DeviceAdaptation`
  (`AgentConfig.deviceAdaptation`): serious heat or Low Power means
  384-token replies and at most 4 calls; serious heat also defers fact
  extraction (`TurnLimits.deferredHiddenCalls`) to a new
  `FactExtractionBacklog` that a later turn catches up; new
  `TurnLimits.hiddenCalls` caps hidden calls; critical heat refuses the turn before anything is saved
  (`providerUnavailable`) so the app can use the cloud; low memory shrinks
  the context budget (`ContextBudget.scaled(by:)`).
  `TurnBudget.conditions` exposes them to middleware. `HalyardApple`'s
  `SystemDeviceConditions` reads the real ones. New D2 eval hypothesis
  and `hot-phone` script.

- **Turn limits: a turn ends at its budget with an answer (D1).** New
  `TurnLimits` (`AgentConfig.turnLimits`): model calls per turn with the
  hidden ones (summary, extraction, validation) counted, output tokens
  per call and per turn, wall clock between steps, and repeated failures
  of the same tool. At a limit the next call is a wrap-up with no tools
  and a note, so the turn answers; a silent wrap-up answers with
  `fallbackAnswer`. `TurnBudget.current` (`admitHidden`, `reserveHidden`)
  lets middleware and apps account for hidden calls; `AgentState.turnLimit`
  says which limit ended the turn. `TurnLimits.device` for phones. Fixes
  R2b: a model that keeps calling a made-up tool now answers after its
  second try. New D1 eval hypothesis and `busy-turns` script.

- **Guardrails on calls, results and requests (G7).** New `Guardrail`
  hooks `beforeToolCall`, `afterToolResult` and `beforeModel`
  (`AgentConfig.guardrails`), run in the pipeline and the agent loop, so
  the FoundationModels session's calls pass them. `Guardrails.standard`
  (regex only): `SecretRedaction` (API keys, tokens, private keys,
  Luhn-valid card numbers) both ways, `InstructionsInResults` (a result
  that reads like instructions makes later side effects ask, past grants)
  and `UntrustedResultFraming` (one line per request). `RegexRedaction`
  for custom patterns; `ToolGate.decide(mustAsk:)` and
  `ToolApprovalRequest.guardrailReason`. New G7, G7b, G7c eval hypotheses
  and `GuardrailsDeviceTests`.

- **Grants are pinned to the tool the user saw (G6).**
  `ToolDefinition.descriptorHash` fingerprints a tool's name,
  description, schemas, guidance and effect; a `ToolCard` keeps the
  original's (`pinnedHash`). A grant stores the hash it was given for, and
  the gate drops a grant whose tool has changed and asks again
  (`ToolApprovalRequest.changedSinceGrant`). Audit rows record the hash.
  `ToolGrantStore` now has `grant(for:threadId:)` and
  `grant(toolName:threadId:descriptorHash:)` (`isGranted` and the 2-arg
  `grant` remain as extensions); `GRDBToolGrantStore` adds a column
  (migration `v7.grantDescriptor`). New G6 eval hypothesis.

- **An audit keeps every tool call (G5).** New `ToolAuditLog`
  (`AgentConfig.toolAudit`): the pipeline appends a `ToolAuditRecord`
  for every call it ends, the FoundationModels session's included, with
  the gate's decision (decider and reason), a `ToolCallOutcome`, timing
  and result size, keyed by the ledger's call and run ids.
  `SessionBundle.toolAudit` exports the rows (`including(toolAudit:)`;
  older bundles still decode). HalyardApple adds `GRDBToolAuditLog`
  (`GRDBStorage.toolAudit`, migration `v6.toolAudit`). New G5 eval
  hypothesis.

- **Approval cards the app can answer, late or never (G4).** New
  `ToolApprovalCenter` holds each gate ask as a `PendingToolApproval`
  until the app's card or notification answers it; an ask nobody answers
  within `timeout` ends as `ToolApproval.noAnswer` without running, a
  cancelled run withdraws its card, and a tap on a stale card does
  nothing. `ToolGrantStore.grants(threadId:)` lists grants for Settings.
  HalyardApple adds `GRDBToolGrantStore` (`GRDBStorage.toolGrants`, migration
  `v5.toolGrants`) and `ToolApprovalNotifications` for lock-screen
  answers. `AgentRuntime.boot(toolGate:)` gates agent runs. New G4 eval
  hypothesis and `ApprovalWaitDeviceTests`. Source-breaking:
  `ToolApproval` has a new case and `ToolGrantStore` a new requirement.

- **A tool gate decides every call before it runs (G3).** New
  `ToolGate` (`AgentConfig.toolGate`) in `ToolInvocationPipeline`, so it
  also sees calls the FoundationModels session runs. Modes `.always`,
  `.auto`, `.only(names)`, `.never` by `ToolDefinition.effect`
  (`readOnly`, `sideEffecting`, `destructive`; unknown counts as
  destructive); an ask goes to the app's `ToolApprover` (allow once, allow
  for the thread via `ToolGrantStore`, deny); a denied call does not run
  and the model reads why. Rules only, no model call.
  `ToolInvocation.decision` records who decided. `MCPToolDescriptor` keeps
  `readOnlyHint` / `destructiveHint` (`ToolEffect.fromHints`). New G3,
  G3b, G3c, G3d eval hypotheses.

- **Harness eval in `HalyardTesting`.** Scripted multi-turn conversations run
  against configurable middleware stacks and test one hypothesis per harness
  layer (history, context, memory, recall, tools, cost, loop, device), with a
  markdown report comparing arms. See `docs/evals.md` and
  `bundle exec fastlane harness_evals`.
- Known-issue regression tests for history loss when middleware rewrites
  messages, fact extraction never firing in the agent loop, and unknown tool
  calls ending the run.
- History persistence matrix test (summarization × window × recall) and a
  new R1d hypothesis for turns that end in a model error.
- Harness eval: F1c hypothesis (a proposed fact carries its own turn's
  words), a `facts-in-tool-turns` script, and a sharper F3b that fails when a
  stale fact is recalled beside the current one.
- Harness eval stress tier: generated 200–1,000-turn chats with planted and
  changed facts, a simulated 50–200-tool MCP server with overlapping names,
  and 50–500 KB tool results, measured by fifteen new hypotheses (S1–S9b, S12, S12b,
  T3–T5) with token-per-turn curves and a scale profile. Quick tier runs in
  `harness_evals`; `fastlane harness_stress` runs the full tier and the same
  scenarios on the on-device model (Mac). Known issues S9/S9b: a large tool
  result is dropped whole by the token window. S12/S12b: summarization and
  the window cut by message count, so a request can carry a tool result
  without its call (the trigger of FoundationModels' "Unable to tokenize
  prompt" on device) or open mid-turn.
- Harness eval: R2b hypothesis (a model that keeps calling a made-up tool
  still answers; a known issue) and an `unknown-tool-repeated` script. R2
  now also checks that the model is told the real tool names.
- Harness eval: R6b hypothesis (no earlier user message goes missing when
  summaries are reused and extended), a `sharedSummaryCache` candidate, and
  an R6 regression guard. R6 now also requires each later turn to send a
  summary.
- Harness eval: S12c hypothesis (the step that answers a turn still sees
  every result that turn fetched; a known issue when one turn holds more
  calls than the window), a `longTurn(lookups:)` stress script, and
  `StepMeasurement.toolResultCallIds`.

- **Tool result digests.** `ToolResultPolicy` turns a tool result over its
  size budget into a digest (tool, size, JSON shape or line count, the start
  of the result, and a footer) and saves the whole result in a
  `ToolResultStore` (`InMemoryToolResultStore.shared` by default) under a
  content-derived reference. `ReadToolResultTool` (`read_tool_result`) and
  `FoundationModelsToolResultReader` page or search a saved result.
  `AgentConfig.toolResultPolicy` (derived from the budget when an assembler
  is set) and `FoundationModelsProvider(toolResultPolicy:)` (derived from the
  model's window) apply it. Stress guards S8, S9 and S16.

- **Tool cards (`ToolCard`).** A compact form of a tool definition: the
  name, one sentence, one `Arguments:` line, and a schema without prose.
  `ContextAllocation.compactedToolNames` lists the tools sent this way.
  Stress probe S15 (a verbose, MCP-style server), and a device probe
  (`testToolCostOnDevice`) that measures tool cost with FoundationModels'
  own tokenizer. `harness_stress` takes `test:` and `deterministic:false`.

### Changed

- **S17: the repeat guard is on by default.** `FoundationModelsProvider.repeatGuard` defaults to `RepeatGuard()`. Device, 100-turn chats with plain questions: stuck 0 of 81 with it in both runs, 7 and 50 of 81 without. Set `nil` to turn it off.


- **`TieredLLMProvider` doesn't rerun tools an abandoned tier ran (A2).**
  A tier that ran tools in its own session and then failed used to be
  replaced by a tier sent the request unchanged, which ran them again. The
  next tier now answers from their results, and the calls reach the agent
  once. Exhaustive switches over `ProviderFailureKind` need the three new
  cases.

- **The last step of a turn offers no tools (D1).** With the default
  `TurnLimits.standard`, the `maxSteps`-th call is a wrap-up and the run
  still finishes with `.maxStepsReached`, now with an answer; a tool that
  fails twice in a row wraps the turn up. `ValidatingMemoryGate` rejects
  with `outOfBudgetReason` when the turn has no model call left.

### Fixed

- **`MLXProvider` honours the request's `maxTokens`, `temperature` and `topP`.** It used only its init-time `GenerateParameters`, so an agent's reply cap never reached the model.
- **HalyardMLX compiles against mlx-swift-lm 3.33.** The new `Generation` cases (reasoning, rejected tool call, steering) no longer break the exhaustive switch.

- **A stopped model attempt no longer holds the turn (S17 run).**
  `RunawayGuard` stopped a silent attempt at 30 s but then waited for its
  stream to end; a Foundation Models stream stuck in prefill ignored
  cancellation and held one device turn 323 s. The guard now waits one
  second (`RunawayGuard.abandonAfter`) and moves on, dropping anything the
  abandoned stream sends later.


- **A side effect never runs twice because the app was killed (G2).** New
  `ToolCallLedger` (in memory in core, `GRDBToolCallLedger` /
  `GRDBStorage.toolCallLedger` in `HalyardApple`). With
  `AgentConfig.toolCallLedger`, every tool call, the FoundationModels
  provider's included, is journaled before it runs (pending, started,
  finished) and closed once its step is saved; a call that cannot be
  recorded is not run. `HistoryMiddleware(history:toolCallLedger:)`
  writes the calls a killed run left open back into the thread (the result,
  or "outcome unknown"), and a repeat of one is answered from its record
  instead of running. A cancelled run no longer saves the step whose tools
  it cut off. New G2 eval hypothesis (the app killed at every point of a
  two-side-effect turn, then relaunched) and `CrashPlan` eval tooling.

- **Every tool call takes one path, whoever runs it (G1).** Tools that
  FoundationModels ran inside its own session skipped the loop's
  safeguards: a hung tool held the turn for as long as it hung, and a tool
  that threw ended the response. New `ToolInvocationPipeline` counts each
  call against the runaway guard, runs it under a timeout without waiting
  on a tool that ignores cancellation, turns errors into failed results
  with guidance, bounds the result and reports the call. Halyard's loop and
  `FoundationModelsProvider` both use it; new
  `FoundationModelsProvider(toolTimeout:onToolInvocation:)` and
  `AgentConfig.onToolInvocation`. New G1 eval hypothesis and
  `ToolSafeguardsDeviceTests` device probe.

- **A long turn keeps the results it fetched (S12c).**
  `HistoryWindowMiddleware`'s message cap cut call-and-result pieces from
  the middle of a turn with more steps than the cap, so the answer missed
  results fetched moments ago. The cap now leaves the turn in progress
  whole; over the token cap its oldest results become notes that keep the
  call and a digest's saved reference before any piece is removed. New S12d
  stress probe (a turn of eight 50 KB results).
- **A turn that fails still keeps what the user said (R1d).**
  `HistoryMiddleware` saved a run's input with the first step that finished,
  so a turn whose model failed before replying lost the user's message. The
  input is now saved in `beforeRun`. R1d holds on every eval arm; new device
  probe `ErroredTurnDeviceTests` (R1g) checks FoundationModels answers the
  histories this leaves.
- **A turn's tool results fit one result share together (S13c).** Each
  result was bounded to the share (25% of the window) on its own, so a turn
  that fetched four large results cost four shares in its own answer and in
  every later request; on the Mac two digests in one turn overflowed the
  window. `DefaultContextAssembler` now splits the share between a turn's
  results (equal parts, leftovers to the larger ones, floor
  `minimumResultShare`), shrinking digests with `ToolResultDigest.shrink` so
  their read-on offset still matches; past what the floor allows, the oldest
  results become notes that name the tool and the saved reference. `FoundationModelsProvider` bounds the
  tools of one attempt with a shared `ToolResultAllowance`. New S13c stress
  hypothesis and `stress-turn-results-50kb` scripts; the peak request in the
  quick stress tier went from 2,554 to 1,424 tokens.
- **Runaway turns end in an answer instead of an error (S15b).** On
  FoundationModels about one tool turn in six to twenty generated for 66–90 s
  and then failed at 4,096 tokens, from a start under 700. Most called a tool
  first and then stalled or kept calling tools. `FoundationModelsProvider`
  now runs every request through a `RunawayGuard`: a silent attempt (30 s,
  or an overflow first) is sent again, then once with no tools; after a tool
  has run, a stall, a ninth tool call or an overflow ends the attempt and the
  model answers from the results it has, with no tools offered. Nothing that
  ran a tool or showed text is ever resent. A request that overflows at once
  is resent with earlier turns' tool results left out. `runawayGuard: .off` turns it
  off; `RunawayGuardedProvider` gives other providers the same guard. New
  S15b stress hypothesis, `ConversationTurn(runsAway:runsAwayAfterTools:)`,
  and an attempt report for diagnostics.
- **Follow-up turns keep their tools (T1).** `DefaultContextAssembler` ranked
  tools on the latest message alone, so "And tomorrow?" after a weather
  question was offered nothing. It now keeps a working set of the tools
  called in the last three turns (`workingSetTurns:`), plus tools named like
  them. On a 200-tool server, follow-ups are offered their tool 24 of 24
  times, up from 18.

- **Tools now fit their share of the window (S15).** `DefaultContextAssembler`
  capped how many tools it sent but not what they cost. Six verbose MCP tools
  took 4,021 tokens against a 1,198-token share. It now sends cards for the
  lowest-ranked tools first, then drops the lowest-ranked ones, but never a
  pinned tool or one already called this turn. `FoundationModelsProvider`
  gives its session the card's description.
- `FoundationModelsProvider` now honours `GenerationOptions.maxTokens` and
  caps each reply at 768 tokens by default, the output the budget holds back.
  Before, it ignored the option and a long reply could fill the window.

- Large tool results no longer vanish or overflow (stress S9, S8, S13).
  The window used to drop a 50–500 KB result whole, history saved it whole,
  and FoundationModels handed tool output straight to the model past every
  Halyard bound. Results now enter the conversation as a digest within the
  budget's per-result share, and `FoundationModelsProvider` bounds the
  output of every tool it gives its session, including app-built bridges.

- **Chat history lost in long chats.** `HistoryMiddleware` saved by position,
  so once `HistoryWindowMiddleware` or `HistorySummarizationMiddleware`
  shortened the message list, later turns were never saved, and
  `RAGMiddleware`'s recalled-memory block could be saved as conversation. It
  now tracks saved messages by identity and never saves injected `.system`
  context.
- **Automatic fact extraction never ran.** `FactExtractionMiddleware` looked
  for a user message at the end of the list in `afterStep`, but the loop
  always appends the assistant's reply first, so it never fired in a real
  run. It now notes the run's user message in `beforeRun` and extracts from
  it once in `afterRun`, even when a window has trimmed it from the list. A
  new `extraMetadata` form receives that source message; read provenance
  text from it rather than from the final state.
- **A made-up tool name ended the turn.** `Agent` threw
  `AgentError.toolNotFound` when the model called a tool that isn't
  registered, losing the turn. It now answers the call with a failed tool
  result (`ToolFailure.unknownTool(named:offered:)`) that names the tools
  offered on that step, and the model carries on. `toolNotFound` is no longer
  thrown by the loop.
- **History summaries were recomputed on every turn.** The summary is never
  saved, so once a thread passed the trigger every turn summarized the whole
  older history again: a hidden model call per turn over a growing input.
  `HistorySummarizationMiddleware` now reuses the summary, sends the few
  messages since it verbatim, and extends it from the previous summary plus
  only those messages once `extendAfterMessages` (default
  `triggerAfterTurns - keepRecentTurns + 1`) pile up. Summaries live in a new
  `HistorySummaryCache`; apps that build middleware per send must pass one
  shared instance (`cache:`) to get the reuse.
- **Trimmed history could keep a tool result without its call.**
  `HistoryWindowMiddleware` and `HistorySummarizationMiddleware` cut by
  message count, so the edge could fall between an assistant's tool call and
  its result, or after the user's question. FoundationModels refuses such a
  request ("Unable to tokenize prompt"). Both now trim whole turns (a user
  message up to the next one); summarization keeps at least
  `keepRecentTurns` messages, widened back to the start of their turn. When
  the newest turn alone is over the window, only whole call-and-result
  pieces between its question and its newest step are dropped. The context
  assembler's history window does the same.

### Documentation

- **Architecture and harness internals.** `docs/architecture.md` now covers the harness layer (`Harness`, `Session`), context assembly, the tool pipeline, routing, device conditions, the MLX engines and a Mobile adaptations section. New `docs/harness-internals.md` follows one chat turn on a phone end to end, naming the hypothesis behind each piece.

## [0.13.0] - 2026-09-09

### Added

- **Foundation Models Dynamic Profiles on iOS 27 and related platform
  releases.** Applications can configure model selection, tools, instructions,
  bounded history, transcript failure policy, response limits, and lifecycle
  observability while retaining the existing iOS 26 session path.
- **Foundation Models multimodal prompts.** Text streaming and typed structured
  generation now preserve validated in-memory JPEG and PNG image content and
  explicitly request vision capability from system or injected models.
- **Typed Foundation Models failures.** Provider rejections expose stable
  categories for unsupported capabilities, context limits, safety decisions,
  and other failure policies without requiring consumers to inspect error text.

### Changed

- Foundation Models prompt, transcript, error, and session construction now use
  shared conversion paths so text-only, multimodal, system-model, and custom
  model execution behave consistently.

## [0.12.0] - 2026-08-30

### Added

- **Custom Apple `LanguageModel` injection on iOS 27 and related platform releases.**
  `FoundationModelsProvider` can now construct sessions from any Foundation
  Models `LanguageModel`, including models backed by Core AI, while retaining
  the existing transcript, tools, streaming, structured-output, and error
  handling paths. Aria validates declared model capabilities before generation
  and leaves model loading, routing, and fallback policy to the host app.
- **An isolated Core AI device proof.** The example package demonstrates the
  integration boundary without adding Core AI or model assets to Aria's core
  dependency graph.

### Changed

- Foundation Models session creation now flows through one internal factory so
  the system model and injected models share the same execution behavior.

## [0.1.4] - 2026-05-26

### Added

- **WorkflowKit: typed structured-output dispatch for `LLMStep`.**
  `WorkflowLLMProvider` now has a `generateStructured(prompt:hint:maxTokens:schemaID:)`
  entry point. The compiler routes an LLM step through it whenever
  `LLMStep.structuredOutputSchema` is set to a non-empty id; otherwise the
  existing `generate(...)` text path is unchanged. The default
  `generateStructured` impl falls back to text + lenient JSON parse (strips
  markdown code fences), so providers that haven't adopted native schema
  support keep working without code changes. Providers with native
  structured-output APIs (Apple FoundationModels' `session.respond(to:
  generating:)`, OpenAI function-calling, etc.) override
  `generateStructured` to constrain the model with the schema at decode
  time — strictly better than prompt-engineered "please emit JSON"
  instructions because the model can't drift.

  The `schemaID` is opaque to WorkflowKit: providers maintain their own
  registry mapping id → schema. WorkflowKit only needs to know it's
  non-empty to switch dispatch.

  Backwards-compatible: existing workflows without
  `structuredOutputSchema` and existing providers without
  `generateStructured` continue to behave identically to 0.1.3.

  Workflow output bindings now carry the structured result directly:
  steps without a schema bind as `.string(text)` (unchanged); steps
  with a schema bind as the `JSONValue` the provider returned, so
  downstream templates can address fields with `{{step.field}}`.

## [0.1.3] - 2026-05-26

### Changed

- **AgentKit no longer pollutes stdout with `print("[AGENT] ...")`
  statements.** All 32 print sites across `AgentRuntime`,
  `ProposeTool`, and `AgentApprovalSink` now go through
  `swift-log` `Logger`s under the `com.aria.agentkit.*` label
  namespace. Hosts can selectively quiet AgentKit logs via
  `LoggingSystem.bootstrap` without touching workflow / core /
  chat logs. Levels chosen by impact:
  - `.trace` — per-event noise (stepStart, assistantStart,
    toolExecutionStart, stepEnd)
  - `.debug` — within-run state (tool calls, finish reasons,
    decoded payloads)
  - `.info` — lifecycle (runStarted, resumeStreaming,
    awaitingApproval park, finished, cancelled, orphan sweep)
  - `.warning` — recovery + double-boot
  - `.error` — parse failures, hard tool errors

### Docs

- **New `docs/agentkit.md`** — comprehensive AgentKit explainer:
  recipes-vs-goals mental model, runtime stack diagram, public
  type catalog (`AgentDefinition`, stores, compiler, runtime,
  `ProposeTool`/`AgentApprovalSink`, catalog), host injection
  contract (`AgentProviderFactory` + `AgentExtraToolsProvider`),
  quick-start, settled-vs-evolving status section that flags
  the known checkpoint-restoration limitation.
- **README rebuilt** with a two-axis stack diagram showing
  `AgentKit` + `WorkflowKit` as peer runtimes above the core
  six layers, with the host app at the top and platform
  bindings (`AriaApple`/`MLX`/`Voice*`) at the bottom. Package
  layout now lists every target (was missing `AriaToolsJS`,
  `AriaVoice`, `AriaMLX`, `AriaVoiceKokoro`, `AgentKit`,
  `AriaCLI`). Reading order on the docs index extended to
  include the consumer-facing runtimes + the orthogonal feature
  docs.
- **Architecture doc** package-layout tree updated to match the
  actual repo (was stale, omitting half the targets). Target
  dependencies table now shows all eleven targets with their
  platform requirements and trait gating.
- **Glossary** got ~20 new AgentKit entries — every public
  AgentKit type now has a one-paragraph definition with the
  same voice the existing entries use.

## [0.1.2] - 2026-05-26

### Fixed

- `AriaInfo.version` was stale at `"0.0.1-alpha.9"` for the
  entire 0.0.x → 0.1.x line. Consumer apps (Avyra's
  Settings → "Powered by Aria SDK" badge, AriaCLI's
  `--version`, etc.) read this string at runtime, so the badge
  was misreporting which SDK they were actually shipping
  against. Bumped to `"0.1.2"`; future releases must keep
  this in lockstep with the tag.

## [0.1.1] - 2026-05-26

### Fixed

- **Notification `fireAt` no longer fires at the wrong wall-clock
  time when an agent schedules it.** Small on-device LLMs were
  observed emitting `fireAt` strings ending in `Z` (UTC) even
  when the system prompt clearly stated the user's local
  timezone, which shifted the scheduled fire time by the UTC
  offset (e.g. `18:00Z` fires at 11am local in
  `America/Los_Angeles`). Three layers landed:
  - `NotificationsCapability.parseFireAt(_:)` is now permissive:
    accepts the existing ISO-8601-with-timezone form, ISO-8601
    with fractional seconds, AND naïve datetimes
    (`2026-05-26T18:00:00`) which it resolves in `TimeZone.current`.
    The naïve shape is the safest contract for a model — no
    timezone for it to get wrong.
  - `AgentCompiler.currentDateAnchor()` (the block prepended to
    every system prompt) now teaches the model two safe shapes
    with concrete examples ("one hour from now is exactly
    `<naive local datetime>`") and explicitly bans `Z`.
  - Notification tool `argHint`s in `CapabilityCatalog` now
    spell out the naïve-local format and recommend `scheduleIn`
    with `secondsFromNow` whenever the user said "in N minutes"
    rather than naming a clock time.
- Regression test `scheduleAcceptsNaiveDatetimeAsLocalTime`
  in `NotificationsCapabilityTests` locks the behaviour in.

## [0.1.0] - 2026-05-26

### Added

- **`AgentKit` target** — reusable agents layer alongside
  `WorkflowKit`. Codable `AgentDefinition` (system prompt,
  model routing, tool allowlists, approval policy, triggers,
  suggested actions), JSON-file `AgentStore` / `AgentRunStore`,
  capability→tool bridging, `ProposeTool` + `AgentApprovalSink`
  for human-in-the-loop side-effecting actions, checkpoint
  middleware, in-loop validator with retry cap, and a
  generalized `AgentCompiler` / `AgentRuntime` taking two
  injected closures (`AgentExtraToolsProvider` for the host's
  MCP / workflow / plugin / skill-load tools and
  `AgentProviderFactory` for LLM routing).
  `AgentCompiler.currentDateAnchor()` injects the current date
  into every system prompt so models can't invent dates.
  `AgentCatalog` + `AgentPersona` provide the catalogue
  grouping persona buckets (For Your Day / Research /
  Communication / etc.) hosts surface in their UI.
  Apple-only; each consumer (avyra, niora) injects its own
  provider routing and extra tool sources so the runtime
  stays app-agnostic.
- **SPM traits** (SE-0480) gate the two heaviest dependency
  graphs. `MLX` enables the `AriaMLX` target (pulls in
  `mlx-swift-lm`); `VoiceKokoro` enables the `AriaVoiceKokoro`
  target (pulls in `kokoro-ios`). Both are off by default.
  See [`docs/traits.md`](docs/traits.md).
- `WorkflowKit/Engine/Skills/` now hosts the reusable
  `SkillProvider`, `SkillPromptBuilder`, and `SkillResolver`
  surface. Apps can drop these in instead of re-implementing
  the Anthropic-style `SKILL.md` loader / per-thread overrides
  store from scratch. `SkillOverridesStore` lives in
  `WorkflowKit/Storage/`.
- `CapabilityBroker.firstPartyCallerPrefix` is now configurable
  (default `"sdk.builtin."`). Lets host apps brand their
  built-in workflows under their own prefix (Avyra uses
  `"avyra.builtin."`) while still bypassing the consent prompt
  for first-party callers. Test fixtures default to
  `"sdk.builtin."`.
- **MCP tool results now surface every content block**, not just
  text. `MCPClient.callToolDetailed(name:arguments:)` returns an
  `MCPCallResult` carrying the full `[MCPContent]` (text, image,
  audio, embedded resource, resource link) plus the server's
  `isError` flag. `result.firstHTMLResource` pulls out a `ui://…`
  HTML card a tool emits to be rendered after the call —
  previously every non-text block was dropped on the floor. The
  legacy `callTool(...) -> String` is unchanged.
- Official **`modelcontextprotocol/swift-sdk`** (`MCP`) is now a
  `WorkflowKit` dependency, backing `MCPClient`. It adds only
  swift-system + the small `eventsource` package on top of the
  existing dependency graph.

### Changed

- **MLX + Kokoro voice are now targets in the root `Package.swift`**,
  not standalone sibling packages. Both targets compile to empty
  when their respective trait is off, so consumers who only want
  the FoundationModels path via `AriaApple` pay only the
  resolution-time cost — not the compile / link cost — of the MLX
  C++ backend or the Kokoro model bundle.
- **Platform floor bumped to iOS 18 / macOS 15** (was iOS 17 /
  macOS 14). Driven by the `kokoro-ios` fork's strict floor;
  SPM enforces the strictest target-required floor at the
  package level so this applies to every consumer regardless of
  trait selection.
- JS plugin file extension renamed `.avyra-tool` -> `.aria-tool`.
  The JS global injected into each tool's sandboxed `JSContext`
  is now `Aria.*` (was `Avyra.*`). Pre-release only; no on-disk
  migration shipped to users.
- **`MCPClient` is rebuilt on the official MCP SDK's
  `HTTPClientTransport`** instead of a hand-rolled JSON-only
  client. It parses both SSE and JSON responses, manages the
  session, drains `tools/list` pagination, and maps the full
  content-block set — so it works against arbitrary third-party
  servers, not just ones we configure ourselves. `MCPClient.init`
  drops its now-unused `session:` parameter.

### Fixed

- **MCP calls against SSE servers no longer fail to parse.** The
  MCP SDKs default to `text/event-stream` responses; the old
  hand-rolled client only understood JSON and threw "the data
  couldn't be read because it isn't in the correct format"
  against any server we hadn't configured for JSON. The
  SDK-backed transport parses both framings.
- **Templated `serverURL` / `toolName` in an MCP workflow step
  are now interpolated before use.** `executeMCPTool` rendered
  `argsTemplate` but used `step.serverURL` / `step.toolName` raw,
  so a step authored as `serverURL: "{{input.serverURL}}"` hit
  `URL(string:)` with the literal template and failed even when
  the run sheet supplied a valid URL. Both are rendered against
  the run's bindings now, and the `invalidServerURL` error
  reports the resolved value rather than the raw template.

### Removed

- `aria/Apps/AvyraApp/` and `aria/marketing/` moved to the
  separate Avyra repo at <https://github.com/3theories/avyra>.
  Avyra now consumes Aria as a remote SPM dependency.

### Migration

- **iOS 17 / macOS 14 consumers** are no longer supported. If
  you can't bump your deployment target, fork aria and rip the
  `AriaVoiceKokoro` target out — the rest of the package builds
  fine on the old floor.
- **Subpackage refs** are gone. If your `Package.swift`
  previously referenced `aria/MLX/` or `aria/Voice/` as separate
  packages, swap them for one aria package with the matching
  trait enabled:

  ```diff
  - .package(path: "../aria/MLX"),
  - .package(path: "../aria/Voice"),
  + .package(
  +     url: "https://github.com/prasadpamidi/aria.git",
  +     from: "0.1.0",
  +     traits: ["MLX", "VoiceKokoro"]
  + ),
  ```

  Target dependencies stay the same (`AriaMLX`, `AriaVoiceKokoro`)
  — they're now products of the unified package.
- **CapabilityBroker callers** that relied on the implicit
  `"sdk.builtin."` first-party prefix continue to work without
  changes. Apps that want their own prefix should pass it
  explicitly:

  ```swift
  let broker = CapabilityBroker(firstPartyCallerPrefix: "myapp.builtin.")
  ```

- **JS plugin files** with the `.avyra-tool` extension must be
  re-saved as `.aria-tool`. The bundle JSON shape is unchanged.
  Plugin source that references `Avyra.http`, `Avyra.json`, etc.
  must be updated to `Aria.http` / `Aria.json` / etc. The
  capability set (`http`, `json`, `clipboard`, `share`, `notify`,
  `storage`) is unchanged.
