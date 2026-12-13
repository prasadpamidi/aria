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
fix lands in Aria (R1's run-scoped history went that way).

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
| F1 | memory | Automatic fact extraction runs once per user turn. |
| F1b | memory | Facts the user states are proposed for memory on that turn. |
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

## Baseline (2026-12-13, after the R1 fix on top of main dbbda4d)

Arms: `control` is history only, `avyra-today` is `.avyraDefaults`,
`avyra+fixes` adds the remaining candidate fix (run-end extraction, F1) and a
RAG minimum score of 0.3.

| Id | Layer | Claim | control | avyra-today | avyra+fixes |
| --- | --- | --- | --- | --- | --- |
| R1 | history | Every message of a long chat is saved exactly once, in order. | holds | holds | holds |
| R1b | history | Injected context (recalled memories, summaries) is never saved as conversation. | inconclusive | holds | holds |
| R1d | history | A turn that ends in an error still saves what the user said and every step that finished. | fails | fails | fails |
| R2 | loop | A call to a tool that doesn't exist is reported to the model, not fatal to the turn. | fails | fails | fails |
| F1 | memory | Automatic fact extraction runs once per user turn. | fails | fails | holds |
| F1b | memory | Facts the user states are proposed for memory on that turn. | fails | fails | holds |
| F2 | memory | When a fact changes (a move), the new value replaces the old one. | inconclusive | inconclusive | fails |
| F3 | recall | Turns unrelated to the user recall no personal memories. | inconclusive | inconclusive | holds |
| F3b | recall | Turns about the user recall the relevant, current fact. | inconclusive | inconclusive | fails |
| T1 | tools | A follow-up turn that doesn't name its tool is still offered it. | holds | fails | fails |
| T2 | cost | Tokens spent on tools per request stay flat as the chat grows (last 3 turns ≤ 1.25× turns 2–4). | fails | holds | holds |
| A1 | context | Every request the assembler builds fits its context budget. | inconclusive | holds | holds |
| M5 | cost | A turn makes at most one hidden model call (summary, extraction, validation). | holds | holds | fails |
| R6 | cost | History summaries are extended and reused, not recomputed on most turns. | inconclusive | fails | fails |

Reading it: R1 is fixed in Aria (`HistoryMiddleware` now saves by identity,
not by position), so history holds on every arm. F1 is the next confirmed bug,
and its candidate still closes it. T2 only "holds" for the Avyra arms because
the window drops tool results along with history. Fixing F1 surfaces the next
problems: the move is stored next to the old city (F2), so the stale city wins
recall (F3b), and turns make up to three hidden model calls (M5). R1d is new:
a turn whose model fails before its first step finishes loses the user's
message.

### What changed since the previous baseline (main 57832e0)

- **R1** avyra-today: fails → holds (76 messages lost → 0). The fix moved
  into Aria, so avyra+fixes holds without a candidate.
- **R1b** was sharpened. It used to hold on avyra-today only because broken
  extraction left memory empty, so nothing was ever recalled. It now runs a
  `recall-chat` script with seeded memories and also looks for injected text
  inside saved messages. Against the old `HistoryMiddleware` it fails (a
  recalled-memory block saved as conversation); with the fix it holds.
- **R1d** is new and fails on every arm: see open hypotheses below.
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

Ideas the R1 fix exposed that are not fixed yet. Each should become a probe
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
- **R1f** (not probed): a middleware that rewrites an earlier message in
  place (the roadmap's tool result digests would) must not make
  `HistoryMiddleware` save it again. History stops at the newest message it
  already knows, so rewrites behind that point are safe; a rewrite of the
  newest messages is not, and needs a probe before digests land.

## Known issues

`Tests/AriaTests/Eval/KnownIssueRegressionTests.swift` pins confirmed bugs as
Swift Testing `withKnownIssue` tests. They pass while the bug exists and fail
the moment it is fixed, which is the signal to delete the wrapper and keep the
test as a regression guard. Open today: R1d, F1, R2. The R1 tests are now
unwrapped guards.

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
