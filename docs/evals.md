# Harness evals

Aria's harness is a stack of layers (history, context assembly, memory,
recall, tool surfacing, the agent loop) that each rest on an assumption about
how they behave together over a long conversation. The harness eval turns each
assumption into a **hypothesis** that runs, measures, and reports a verdict,
so a change to any layer can be judged by evidence instead of by reading code.

Everything lives in `Sources/AriaTesting/Eval/` and runs on Linux with no
model, network or Apple framework: the model is `MockLLMProvider` replaying a
script, embeddings come from a deterministic bag-of-words embedder, and fact
extraction is a small pattern matcher.

## Pieces

| Type | Role |
| --- | --- |
| `ConversationScript` | A multi-turn chat: user turns, the tool calls the scripted model makes, and what each turn expects (facts proposed, memories recalled or not, tools offered). |
| `ConversationSystem` | The system under test: a history store, an optional memory store, and a factory that builds the `Agent` for each turn (the way Avyra rebuilds it per send). |
| `ConversationRunner` | Plays a script against a system and returns a `ConversationTrace`: per turn the answer, error, persisted history, stored memories, every request's token split (system, conversation, tool definitions, tool results), and what a `ConversationProbe` saw. |
| `ConversationProbe` | Counts what the layers did: memories recalled, context allocations, memory gate outcomes (accepted, duplicate, rejected), and auxiliary model calls (summarize, extract, normalize). |
| `Hypothesis` | An id from the roadmap, a layer, a one-sentence claim, the scripts it needs, and an `assess` function that turns traces into a `Verdict` (`holds`, `fails`, `inconclusive`) with measurements and evidence. |
| `HarnessArm` | A labelled configuration to compare. `ReferenceStack` builds arms from a `ReferenceStackConfiguration`; `.avyraDefaults` mirrors how Avyra wires middleware today, `.bare` is a control with only history. |
| `HarnessEval` | Runs every hypothesis on every arm (each script once per arm) and produces a `HarnessEvalReport` with a markdown table. |

Candidate fixes are switched on per arm through
`ReferenceStackConfiguration.candidates`, so a fix can be measured against
today's behaviour before it is moved into `Sources/Aria`. The current
candidates are in `CandidateMiddleware.swift`; a candidate is deleted once its
fix lands in Aria (R1's run-scoped history and F1's run-end extraction went
that way).

Scripts can seed memories before the first turn (`seedMemories`) so recall is
exercised even when extraction is broken, and a turn can end in a model error
(`modelFails`) to measure what survives a failed turn.

## Hypotheses today

`HarnessHypotheses.all`:

| Id | Layer | Claim |
| --- | --- | --- |
| R1 | history | Every message of a long chat is saved exactly once, in order. |
| R1b | history | Injected context (recalled memories, summaries) is never saved as conversation. |
| R1d | history | A turn that ends in an error still saves what the user said and every step that finished. |
| R2 | loop | A call to a tool that doesn't exist is reported to the model, not fatal to the turn. |
| R2b | loop | A model that keeps calling a made-up tool still answers the turn. |
| F1 | memory | Automatic fact extraction runs once per user turn. |
| F1b | memory | Facts the user states are proposed for memory on that turn. |
| F1c | memory | Each proposed fact carries the words of the turn that stated it, even after the window trims them. |
| F2 | memory | When a fact changes (a move), the new value replaces the old one. |
| F3 | recall | Turns unrelated to the user recall no personal memories. |
| F3b | recall | Turns about the user recall the relevant, current fact. |
| T1 | tools | A follow-up turn that doesn't name its tool is still offered it. |
| T2 | cost | Tokens spent on tools per request stay flat as the chat grows (last 3 turns ≤ 1.25× turns 2–4). |
| A1 | context | Every request the assembler builds fits its context budget. |
| M5 | cost | A turn makes at most one hidden model call (summary, extraction, validation). |
| R6 | cost | History summaries are extended and reused, not recomputed on most turns. |

Ids match the harness roadmap (R = reliability, F = facts/memory,
T = tools, M = mobile, A = assembly).

## Baseline (2026-12-13, after the R2 fix on top of main 2183980)

Arms: `control` is history only, `avyra-today` is `.avyraDefaults`,
`avyra+fixes` adds the remaining candidate (extraction metadata read from the
source message, F1c) and a RAG minimum score of 0.3.

| Id | Layer | Claim | control | avyra-today | avyra+fixes |
| --- | --- | --- | --- | --- | --- |
| R1 | history | Every message of a long chat is saved exactly once, in order. | holds | holds | holds |
| R1b | history | Injected context (recalled memories, summaries) is never saved as conversation. | inconclusive | holds | holds |
| R1d | history | A turn that ends in an error still saves what the user said and every step that finished. | fails | fails | fails |
| R2 | loop | A call to a tool that doesn't exist is reported to the model, not fatal to the turn. | holds | holds | holds |
| R2b | loop | A model that keeps calling a made-up tool still answers the turn. | fails | fails | fails |
| F1 | memory | Automatic fact extraction runs once per user turn. | fails | holds | holds |
| F1b | memory | Facts the user states are proposed for memory on that turn. | fails | holds | holds |
| F1c | memory | Each proposed fact carries the words of the turn that stated it, even after the window trims them. | fails | fails | holds |
| F2 | memory | When a fact changes (a move), the new value replaces the old one. | inconclusive | fails | fails |
| F3 | recall | Turns unrelated to the user recall no personal memories. | inconclusive | fails | holds |
| F3b | recall | Turns about the user recall the relevant, current fact. | inconclusive | fails | fails |
| T1 | tools | A follow-up turn that doesn't name its tool is still offered it. | holds | fails | fails |
| T2 | cost | Tokens spent on tools per request stay flat as the chat grows (last 3 turns ≤ 1.25× turns 2–4). | fails | holds | holds |
| A1 | context | Every request the assembler builds fits its context budget. | inconclusive | holds | holds |
| M5 | cost | A turn makes at most one hidden model call (summary, extraction, validation). | holds | fails | fails |
| R6 | cost | History summaries are extended and reused, not recomputed on most turns. | inconclusive | fails | fails |

Reading it: R2 is fixed in Aria. A call to a name no registered tool has no
longer throws `AgentError.toolNotFound`; it gets a failed tool result,
`ToolFailure.unknownTool(named:offered:)`, which names the made-up tool and
lists the tools offered on that step (at most 20), and the model answers on
the next step. The turn is saved whole, with the bad call paired with its
result. The open problems after it:

- **R2b** (new): a model that ignores that result and keeps calling the
  made-up name spends every step on it, hits `maxSteps` (10) and ends the
  turn with no answer and no error. Before the fix the first bad call ended
  the turn, so this could not be seen.
- **F1c**: on a long tool turn the window trims the user's words out of the
  list before the run ends, and Avyra's metadata closure reads the final
  state, so a fact is proposed with an empty `sourceText`. The fix is in
  Avyra: use the two-argument `extraMetadata` (state, source message).
- **F2**: the move is stored next to the old city (Dublin and Austin both
  kept).
- **F3**: Avyra recalls with no minimum score, so every off-topic turn gets
  the user's memories injected (0 of 6). A 0.3 minimum fixes it on this
  embedder.
- **F3b**: the "where I live" turn recalls Austin *and* the stale Dublin.
- **M5**: up to 3 hidden model calls in a turn (summarize, extract,
  normalize), mean 1.82 per turn.
- **R6**: every turn after the first summary summarizes again (16 of 16).

### What changed since the previous baseline (main 2183980, F1 fixed)

- **R2** all arms: fails → holds (1 → 0 turns ended by an error). R2 now
  also checks the model was *told*: the step after the bad call must read a
  result that names the made-up tool and a tool that was really offered. A
  fix that swallowed the call silently would fail.
- **R2b** is new: fails on every arm (1 of 1 turns left without an answer
  after 10 steps). It is a known issue.
- `StepMeasurement` now keeps `lastToolResult`, the newest tool result in
  the request, which R2 reads.
- Every other row is unchanged, with the same measurements.

## History persistence matrix

`Tests/AriaTests/Eval/HistoryPersistenceMatrixTests.swift` runs R1 across all
18 combinations of summarization (off, 8/4, 2/0), window (off, 16, 1) and
recall (off, on with seeded memories) over three scripts, and requires saved
history to equal the conversation exactly. The tight settings trim the turn's
own input out of the prompt before the first step. Against the old
`HistoryMiddleware`, 17 of the 18 cells fail; only the cell with nothing
reshaping the list passed.

## Open hypotheses

Ideas the R1, F1 and R2 fixes exposed that are not fixed yet. Each should become a probe
before it becomes a fix.

- **R1d** (probed, fails): the turn's input is saved by the first
  `afterStep`. If the model errors before any step finishes (an on-device
  model killed for memory, a dropped connection), the user's message is lost.
  A fix would save the input in `beforeRun`; the open question is whether
  providers accept the two user messages in a row that the next turn would
  then send.
- **R1e** (not probed): two sends on the same thread at once. The per-run
  ledger is keyed by thread, so the second run's `beforeRun` replaces the
  first's. Avyra serializes sends today, so this needs a script that overlaps
  two turns.
- **F1d** (not probed): a turn that ends in an error never reaches
  `afterRun`, so a fact stated in it is never extracted, even though R1d's
  fix would save the message itself. Extracting in `beforeRun` instead would
  cover it, at the cost of extracting before the model has answered.
- **F1e** (not probed): extraction reads only the newest user message of a
  run. An `AgentInput.messages` batch with several user messages (a restored
  draft, a queued burst) extracts from the last one only.
- **M5b** (not probed): validation is one model call per proposed fact, so
  a message with several facts multiplies M5. Batching proposals through the
  gate would cap it at one.
- **R2c** (not probed): many made-up names are near misses of a real one:
  a server prefix dropped (`get_weather` for `simplemcp__get_weather`) or a
  different separator. The loop could run the one tool such a name can only
  mean instead of spending a step on the error. It needs a script of real
  model mistakes first, since a wrong guess runs the wrong tool.
- **R2d** (not probed): the unknown-tool result lists the tools offered on
  that step. With a tool selector, the tool the model wanted may be
  registered but not offered; the result then says it doesn't exist. Ties to
  T1.
- **R1f** (not probed): a middleware that rewrites an earlier message in
  place (the roadmap's tool result digests would) must not make
  `HistoryMiddleware` save it again. History stops at the newest message it
  already knows, so rewrites behind that point are safe; a rewrite of the
  newest messages is not, and needs a probe before digests land.

## Known issues

`Tests/AriaTests/Eval/KnownIssueRegressionTests.swift` pins confirmed bugs as
Swift Testing `withKnownIssue` tests. They pass while the bug exists and fail
the moment it is fixed, which is the signal to delete the wrapper and keep the
test as a regression guard. Open today: R1d, R2b. The R1, F1 and R2 tests
are now unwrapped guards; F1 adds two: a multi-step tool turn extracts
exactly once, and extraction reads the turn's message after a window trims
it. R2's guard also checks the model read the real tool's name and that the
turn is saved with the bad call paired with its result.

## Running

```bash
bundle exec fastlane harness_evals                       # prints the report
ARIA_EVAL_REPORT=/tmp/report.md bundle exec fastlane harness_evals  # also writes it
```

`core_tests` runs the same tests as part of the Linux suite.

## Adding a hypothesis

1. Write or reuse a `ConversationScript` in `ConversationFixtures.swift`; put
   what the turn should do into `TurnExpectation` when it can be stated that
   way.
2. Add a `Hypothesis` to `HarnessHypotheses` with the roadmap id, the layer,
   the claim, and an `assess` that returns `inconclusive` when the arm cannot
   exercise the claim (for example no memory store).
3. To compare a fix, add a `CandidateFix` and an arm that turns it on.
4. When a fix lands in `Sources/Aria`, delete its candidate, unwrap its
   known-issue test, re-run the eval, and replace the baseline table here with
   a note on what moved.

## Limits

- The embedder is lexical, so recall results say whether the *plumbing*
  recalls the right items, not how a real embedding model ranks them.
- Token counts use `HeuristicTokenCounter`, good for growth and share, not for
  exact model limits.
- Device hypotheses (thermal, memory pressure, backgrounding, real latency)
  need an on-device runner. M5 (hidden model calls per turn) is the one
  device cost that can be measured from call counts alone.
