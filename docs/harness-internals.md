# Harness internals: one turn, end to end

This is how Halyard runs one chat turn on a phone, piece by piece, and why
each piece is there. [architecture.md](architecture.md) says where the
code lives; this says what happens when a user taps Send.

Every piece below exists because a measured failure showed it was
needed. The ids in brackets (R1, S12, G3, …) are the hypotheses in
[evals.md](evals.md) that found the problem and now hold it fixed. Read
that file for the numbers.

## The phone is the design constraint

The on-device model (FoundationModels) has a 4,096-token window shared
by instructions, tool definitions, history, tool results and the reply.
It runs on the phone's GPU, heats the phone, drains the battery, stops
when the app leaves the screen, and can be killed while away. Most of
the harness is the work of fitting a useful agent into that box:

| Phone limit | What the harness does | Ids |
|---|---|---|
| 4K window | Budgeted assembler, tool cards, working set, result digests and a per-turn result allowance, whole-turn trimming, rolling summary | S9, S12, S13c, S15, T1, R6 |
| The model loops or runs away | Runaway guard, repeat guard, turn limits with a wrap-up answer | S15b, S17, D1, R2b |
| Overflow is a normal event | One smaller resend per turn; a reply cut mid-stream ends cleanly | D3, D3b |
| Estimates are wrong | Token calibration from the model's own counts | A1, S15c |
| Heat, Low Power Mode, memory | Device conditions read once a turn; caps, deferral, refusal so the app can route away | D2 |
| Offline or too big for 4K | Router: on device, then Private Cloud Compute, then a cloud model | A2, A3, D5 |
| Backgrounding and kills | Safe-point stop, ledger of open calls, finish the turn on wake or relaunch | H3, G2 |
| No one watching | Gate parks calls in an inbox; the answer resumes the turn | G3, H7 |
| Small window for long tasks | `delegate` runs a sub-task in its own window and returns a digest | H6 |
| MLX prefill cost grows with the chat | Prompt-prefix KV reuse | H4 |

## The path of a turn

```
App ─► Harness ─► Session (one per thread, one turn at a time)
                    │  reads DeviceConditions once
                    │  ModelRouter picks a tier: device / PCC / cloud
                    ▼
               SessionBlueprint.standard ─► Agent (built for this turn)
                    │
     ┌──────────────┴───────── middleware, in order ─────────────────┐
     │ HistoryMiddleware (load, save by identity, restore open calls)│
     │ HistorySummarizationMiddleware (rolling summary, shared cache)│
     │ HistoryWindowMiddleware (whole turns, token + count caps)     │
     │ RAG recall · FactExtractionMiddleware (once, in afterRun)    │
     └──────────────┬───────────────────────────────────────────────┘
                    ▼
               ContextAssembler (budget, tool cards, working set,
                    │            result digests, calibrated counter)
                    ▼
               Provider stream under RunawayGuard + RepeatGuard
                    │  FoundationModels / Private Cloud Compute /
                    │  MLX (Apple engine or HalyardMLX + prefix cache) / cloud
                    ▼
               tool calls ─► ToolInvocationPipeline
                    │  guardrails ► count ► required args ► gate
                    │  (grants, approval card or inbox) ► ledger
                    │  ► timeout ► bound ► audit
                    ▼
               TurnLimits check ─► next step, or the wrap-up answer
```

### 1. Session and Harness (H1)

`Harness` hands out one `Session` per thread, so the chat screen, a
notification action and a background task all reach the same one. A
session holds the conversation's long-lived parts (`SessionParts`):
history, the summary cache, the tool-call ledger, grants, the approval
center or inbox, the audit log, token calibration, the router's
cooldown and the fact-extraction backlog. Before sessions, the app
built a fresh agent per send and forgot some of these, so for example
every turn summarized the whole conversation again (R6).

A session runs one turn at a time. A second send waits, so two quick
taps cannot interleave history. `state()` says what the conversation is
waiting on, and `resume()` writes back calls an earlier run left open.

### 2. Device conditions and routing (D2, A2, A3)

At the start of a turn the session reads `DeviceConditions` once:
thermal state, Low Power Mode, available memory, network and whether
the app is in front. `HalyardApple.SystemDeviceConditions` reads the real
values; tests use `FixedDeviceConditions`.

`ModelRouter` turns those, and the size of the conversation, into a
`ModelRoute`: on device when the request fits and nothing argues
against it; Private Cloud Compute when the phone is hot, in Low Power
Mode, or the request needs more than 4K; a cloud model next; on device
only when offline. A tier out of quota or rate limited cools down and
is passed over. A turn routed off device is built for that model's
window, with the history window and summary trigger scaled up.

On device, `DeviceAdaptation` changes the turn: serious heat or Low
Power Mode caps replies and model calls; serious heat defers fact
extraction to a later turn through the backlog; critical heat refuses
the turn before anything is saved, so the app can send it elsewhere.

### 3. Middleware: history, summary, window, memory

- **History (R1, R1d, G2).** Loads the thread, saves what the run added
  by identity (a per-run ledger), so middleware that rewrites messages
  can no longer lose history. The user's message is saved in
  `beforeRun`, so an errored turn keeps it. Open calls from a run that
  ended mid-call are restored before load.
- **Summary (R6).** Folds older turns into a rolling summary kept in
  the session's `HistorySummaryCache`, extended rather than rebuilt.
- **Window (S12, S12c).** Trims by whole turns and keeps each tool call
  with its result. An orphaned result was the cause of the on-device
  "Unable to tokenize prompt" errors. The window never cuts into the
  turn in progress, and notes what it dropped.
- **Facts and recall (F1, F3).** Fact extraction notes the user message
  before the run and extracts once after it; recall retrieves above a
  minimum score.

### 4. The context assembler (S9, S13c, S15, T1, A1)

`ContextAssembler` is the last thing before the provider and the only
place that sees the whole request: system prompt, tools, history and
results. It spends a `ContextBudget` with fixed shares:

- **Tools** (40%). Tools are rendered as compact `ToolCard`s; if they
  still don't fit, the lowest ranked are dropped. A **working set**
  (tools called in the last three turns, and their name family) keeps
  follow-up turns offered the tool they need.
- **Tool results** (25%). Large results become a digest with a saved
  reference that `read_tool_result` can page through. The share is
  split across all of a turn's results (water-filling with a floor);
  results past the floor become short notes that keep their reference.
- **Reply reserve.** Held back so the model has room to answer.

Counts come from a `CalibratedTokenCounter`: each request the model
reports usage for is a sample, and the fit `actual ≈ scale × estimate +
overhead` makes the next request's budget correct in the model's own
tokens. The heuristic alone was off by 0.69x to 2x.

### 5. Providers

| Provider | Where | Notes |
|---|---|---|
| `FoundationModelsProvider` | on device | Runs tools in its own session; every session tool is wrapped by the pipeline; keeps its model session warm across turns (H2); reply cap 768 tokens |
| `PrivateCloudComputeProvider` | Apple servers | Same session model and pipeline, larger window; quota and rate errors map to cooldown |
| `AppleMLX` (`MLXEngine.apple`) | on device, iOS/macOS 27 | Apple's `MLXLanguageModel` behind the FoundationModels provider: same transcript, tools and guards |
| `MLXProvider` (`MLXEngine.halyard`) | on device | Halyard's own MLX loop; reuses the prompt prefix's KV cache across turns (H4); fallback below 27 |
| Cloud providers | server | Through `TieredLLMProvider` and the router |

Every stream runs under two guards:

- **`RunawayGuard` (S15b).** On device about one turn in six used to
  generate tool arguments forever. The guard holds events until real
  progress, stops after tools on a stall, a ninth call or an overflow,
  and answers from the results with no tools offered.
- **`RepeatGuard` (S17).** A reply that only repeats an earlier answer
  to a different question, or echoes the user, is never shown; the
  request is sent again without the turns that taught the repeat.

When a request overflows or comes back empty, the step resends it once,
smaller: earlier turns' results left out, this turn's cut to a share
(D3). If part of the reply was already shown, the reply ends there
instead (D3b).

### 6. The tool invocation pipeline (G1–G7)

Every tool call takes one path, whether Halyard's loop runs it or the
provider's own session does:

1. **Guardrails, before the call (G7).** Rules, not model calls: block,
   force an ask, or let the gate decide. A result that read like
   instructions earlier in the run makes side-effecting calls ask.
2. **Count** against the runaway guard's per-attempt limit.
   **Required arguments (G1e).** A call that leaves out, nulls or blanks
   an argument the tool's schema requires does not run; the model reads
   that it should ask the user instead (the on-device model called a
   weather tool with no city and reported a made-up place).
   On device, give FoundationModels typed arguments
   (`SchemaBridgeTool`, G1g): a tool that takes its arguments as one
   JSON string is sent `{}` by the on-device model in most wordings.
3. **Gate (G3).** Modes always / auto / only / never; tools declare an
   effect (read-only, side-effecting, destructive; undeclared counts as
   destructive). Grants are kept across turns. An ask becomes an
   approval card in the chat or on the lock screen (G4), or, for an
   unattended session, a parked request in the `ApprovalInbox` (H7):
   the turn stops, and the stored answer is used when the turn runs
   again.
4. **Ledger (G2).** Written as pending, then started, then finished. A
   repeat of an interrupted call is answered from its record, not run
   twice.
5. **Timeout (G1).** Raced without waiting on a tool that ignores
   cancellation. Thrown errors and timeouts become failed results with
   guidance, so the turn goes on.
6. **Guardrails, after the result (G7).** Redact secrets and card
   numbers, frame tool output as untrusted.
7. **Bound** the text to the result share (step 4 above).
8. **Audit (G5).** One row per call with who allowed it, how it ended,
   the result size (not the result) and the tool descriptor hash (G6).

Unknown tool names become a failed result listing what was offered
(R2), never an error that ends the run.

### 7. Turn limits (D1)

`TurnLimits` bounds a turn's model calls (hidden ones included), output
tokens, wall clock and repeated failures of the same tool. Reaching a
limit never ends the turn empty: the next call is a wrap-up with no
tools and a note to answer from what it has, and a fixed fallback if
even that says nothing. `TurnLimits.device` is sized for the phone:
eight model calls and 768 tokens per reply.

### 8. Built-in tools (H5, H6)

- `ask_user` ends the turn with a question saved in history; the user's
  reply is the next turn.
- `update_plan` keeps a short checklist the model can show and update.
- `delegate` runs a sub-task in a child agent with its own window and
  the parent's gate, audit and guardrails, charged to the parent's turn
  limits, and returns a digest. On a 4K window this moved a ten-result
  task's peak request from 3,014 tokens to 210.

### 9. Backgrounding (H3)

`suspend(grace:toolWait:)` stops the running turn at its next safe
point: between tokens, never inside a tool call. MLX gets no grace (it
must leave the GPU now); FoundationModels may use the background task's
time. Finished steps are saved, the cut step's calls are in the ledger,
and the partial reply is saved as an interrupted reply the chat shows
and models never read. `wake()` writes the open calls back and finishes
the turn on the same stream; after a kill, `finishCutTurn()` does it on
relaunch.

### 10. MCP tools (D5)

MCP servers are held in a session pool across turns instead of a new
connection per call. A tool that declares `requiresNetwork` is left
out of offline turns, so the model isn't offered tools it can't reach.
Large MCP results go through the same digest path as any other tool.

## How it is verified

- **Eval suite** (`harness_evals`, Linux and Mac): every hypothesis
  above runs against three arms (control, Avyra today, Avyra with the
  fixes) with scripted models. A fix flips its hypothesis from fails to
  holds and moves nothing else.
- **Stress tier** (`harness_stress`, Mac): the same at scale, plus
  device tests on the real on-device model, run several times because
  single device runs mislead.
- **iOS lane** (`package_tests_ios`): every package test on the iOS
  simulator.
- **MLX proof** (`Examples/MLXProof`): both MLX engines on a real model.

## What is still open

The open hypotheses live in [evals.md](evals.md#open-hypotheses). The
largest remaining items: wiring the session, router, device conditions,
inbox and shared caches into Avyra once Halyard is released; testing
Private Cloud Compute with a signed, entitled app; and the per-reply
re-prefill on MLX (H4b).
