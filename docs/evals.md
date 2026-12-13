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
| R6b | history | Every earlier user message reaches the model, in a summary or verbatim. |

Ids match the harness roadmap (R = reliability, F = facts/memory,
T = tools, M = mobile, A = assembly).

## Baseline (2026-12-13, after the R6 fix on top of the R2 fix)

Arms: `control` is history only, `avyra-today` is `.avyraDefaults`,
`avyra+fixes` adds the remaining candidates (extraction metadata read from
the source message, F1c; one `HistorySummaryCache` shared across sends, R6)
and a RAG minimum score of 0.3.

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
| R6 | cost | History summaries are extended and reused, not recomputed on most turns. | inconclusive | fails | holds |
| R6b | history | Every earlier user message reaches the model, in a summary or verbatim. | holds | holds | holds |

Reading it: R6 is fixed in Aria. `HistorySummarizationMiddleware` keeps
each thread's summary in a `HistorySummaryCache` together with the messages
it covers. A later turn reuses it and sends the few messages since it
verbatim; once `triggerAfterTurns - keepRecentTurns + 1` of them pile up it
extends the summary from the previous summary plus only those messages. It
rebuilds from the whole slice only when the history no longer starts with
what the summary covered. A later step of the same run that already carries
the summary extends it in place instead of summarizing it into a second
one.

The cache only helps if it outlives the agent. Avyra builds new middleware
on every send, so **avyra-today still fails R6** (16 of 16) until Avyra
holds one `HistorySummaryCache` app-wide and passes it in; `avyra+fixes`
models that and holds (6 of 16). That is the Avyra follow-up, alongside
F1c's.

The open problems after it:

- **R1d**: a turn whose model errors before any step finishes loses the
  user's message.
- **R2b**: a model that keeps calling a made-up tool spends all 10 steps on
  it and ends the turn with no answer.
- **F1c**: Avyra's metadata closure reads the final state, so a fact from a
  long tool turn gets an empty `sourceText`.
- **F2 / F3b**: a move is stored beside the old city, and both are recalled.
- **F3**: Avyra recalls with no minimum score (0 of 6 off-topic turns
  clean).
- **T1**: follow-up turns that don't name their tool aren't offered it.
- **M5**: still up to 2 hidden model calls in a turn with the fixes (mean
  1.39), 3 on avyra-today (mean 1.82).

### What changed since the previous baseline (the R2 fix)

- **R6** avyra+fixes: fails → holds (16 → 6 of 16 turns summarize, 100% →
  37.5%). R6 now also requires every turn from the first summary on to send
  one, so a "fix" that stopped summarizing would fail. avyra-today is
  unchanged (fails, 16 of 16) for the reason above.
- **R6b** is new: holds on every arm (0 of 190 earlier user messages
  missing from a request). It guards the extension: a summary that dropped
  the messages it was extended with would fail. The eval's deterministic
  summarizer now carries a previous summary's coverage forward, like a real
  rolling summary.
- **M5** avyra+fixes: mean hidden calls per turn 1.82 → 1.39, max 3 → 2.
  Still fails; extraction plus validation remain.
- **R1b** avyra+fixes: summaries made 28 → 11, still holds.
- **T2** avyra+fixes: tool tokens on turns 2–4 1,339 → 1,137 (per turn
  `732 1339 1339 732 …`). An old notes result now stays verbatim until the
  summary is extended, then drops out; before, it was in every request.
  Never higher than before on any turn; still holds.
- `StepMeasurement` now keeps `requestText`, which R6 and R6b read.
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

Ideas the R1, F1, R2 and R6 fixes exposed that are not fixed yet. Each should become a probe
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
- **R6c** (not probed): the summary cache lives in memory, so after a
  relaunch the first turn over the trigger summarizes the whole thread
  again. Persisting the summary with the history (not as conversation)
  would carry it over; worth measuring on device, where relaunches are
  common.
- **R6d** (not probed): extension keeps a fixed message count verbatim, not
  a size. A few long tool results waiting for the next extension can cost
  more than the summary saves (T2 shows one notes result riding along for
  two turns). Extending on size as well as count would bound it.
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
turn is saved with the bad call paired with its result. R6 never had a
known-issue test; it gets a guard: agents rebuilt per turn with one shared
cache summarize at most every third turn and never over the whole history
again.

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
