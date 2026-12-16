# ADR 0006 — Run MLX models through Apple's MLXLanguageModel

**Status:** Accepted for A6, keeping `MLXProvider` as the fallback (the reversible default; Prasad can still choose to remove it)
**Date:** 2026-12-15

## Context

HalyardMLX runs MLX models with its own `MLXProvider`. It turns `mlx-swift-lm`
`Generation` events into `ProviderEvent`s and parses tool calls itself, with a
separate stream parser for each model family (Gemma 4, Llama 3, Qwen, LFM2).

Since 3.32, `mlx-swift-lm` ships `MLXFoundationModels`. Its
`MLXLanguageModel` is a `FoundationModels.LanguageModel`, so on the iOS and
macOS 27 SDK an MLX model can run through the same
`FoundationModelsProvider(model:)` path that Halyard already uses for the system
model and for any iOS 27 `LanguageModel` (since PR 48). That brings along:

- Apple's transcript handling.
- Typed tools, with the same `typedTools` factories and `ToolInvocationPipeline` wrapping.
- Guided generation.
- Per-token cancellation.
- A process-wide model cache, with `preload()`, `evict()` and `Executor.prewarm`.

The question is whether Halyard should move MLX onto that path, and whether
`MLXProvider` should stay.

## Evidence (spike, `Examples/MLXProof`)

The run was on Prasad's MacBook, Xcode 27.2, at aria 85a39a6, with
mlx-swift-lm 3.33.0 and `mlx-community/Qwen2.5-1.5B-Instruct-4bit`. It ran 3
rounds with the arms interleaved. Each round was a six-turn chat, one tool
call, and a stop mid-reply.

| | HalyardMLX `MLXProvider` | Apple `MLXLanguageModel` |
| --- | --- | --- |
| First token, turn 1 → 6 (ms) | 250–370 → 840–1,180 | 250–360 → 570–675 |
| Chat time per round (s) | 63.6–105.4 | 34.8–46.5 |
| Decode speed (chars/s) | 65–68 | 66–76 |
| Tool called | 3/3 | 3/3 |
| Stop latency (ms), events after stop | 56–63, 0 | 56, 0 |
| Errors | 0 | 0 |

The first HalyardMLX turn (5,187 ms) is the one-time model load, so it is left out.

What this shows:

- **Parity on what Halyard needs.** Both arms hold up on tool calls, stop
  (H3 suspend) and errors, and both decode at the same speed.
- **First token grows more slowly on Apple's path as the chat gets longer.**
  By turn 6 it is 0.6 s against 0.8–1.2 s. A likely cause is that Apple's
  executor reuses more of the prompt, but this was not measured.
- **Chat time is confounded.** Decode speed is the same, so HalyardMLX wrote
  roughly twice as much text. `FoundationModelsProvider` caps replies at 768
  tokens (`defaultMaximumResponseTokens`), while `MLXProvider` uses
  `GenerateParameters()` with no cap. Part of the 2× gap is therefore answer
  length, not the engine.
- **Peak memory** was 1,020 MB in every row. That is a process-wide peak with
  one shared model, so it does not compare the arms.

The spike also found that `mlx-swift-lm` 3.33 added `Generation.reasoning`,
`.rejectedToolCall` and `.steering`. HalyardMLX did not compile against it until
a `default:` arm was added. This is the cost of owning the token-level
mapping, and it will recur with every upstream release.

## A6 gate: same reply cap (004db85)

Rerun with both arms capped at 768 tokens (same Mac and model; 3 rounds, interleaved):

| | HalyardMLX `MLXProvider` | Apple `MLXLanguageModel` |
| --- | --- | --- |
| Reply chars per round (mean) | 4,300 | 4,225 |
| Chars/s (mean) | 72 | 76 |
| Chat time per round (mean, s) | 64.0 | 58.7 |
| First token, turn 1 → 6 (ms) | 243–379 → 787–1,040 | 247–263 → 666–914 |
| Tool called / stop ms / errors | 3/3, 55–56, 0 | 3/3, 50–63, 0 |

With the caps matched, A5's 2× chat-time gap and its first-token lead were
answer length. The two engines are level within round-to-round noise:
HalyardMLX's round 3 is the only slow row. Both slipped on facts about the same
amount, about two visible slips each.

So the case for moving is **not speed**. It is maintenance and reach:

- Apple's path takes the model's own tool-call protocol, reasoning channel
  and guided generation from upstream. HalyardMLX keeps four family parsers
  and a `Generation` mapping that breaks with each upstream release.
- MLX models gain the Foundation Models path's tooling: typed tools, the
  `ToolInvocationPipeline`, `RunawayGuard`, result digests and H2 prewarm.
- The model is evicted and prewarmed the same way as the system model.

The rerun also showed that `MLXProvider` ignored the request's
`GenerationOptions`. An agent's `maxTokens` never reached the model, so every
reply was uncapped. A6 fixes this.

## Decision

1. On the 27 SDK, run MLX models through `MLXLanguageModel` +
   `FoundationModelsProvider` (A6). HalyardMLX's per-family tool-call parsers,
   its transcript handling and its cancellation code are no longer needed on
   that path.
2. Keep `MLXModelStore` (download, catalog, `ModelContainer` loading). It
   feeds `MLXLanguageModel`'s `load:` closure, so the catalog and on-disk
   layout do not change.
3. Keep `MLXProvider` as the fallback below the 27 SDK. The package floor
   is iOS 18 / macOS 15, and `MLXFoundationModels` needs 27, so removing it
   would mean no MLX before 27. This is the reversible default, chosen while
   Prasad's answer is pending. Removing it later is a deletion PR.
4. `MLXProviders.make(entry:store:engine:)` chooses the engine. `.automatic`
   picks Apple's path on 27 when the model takes no tools or typed tools
   were given. Tools given only as `ToolDefinition`s never run on a
   Foundation Models path, so `.automatic` keeps those on `MLXProvider`.
5. `AppleMLX.capabilities(for:)` declares `.reasoning` for reasoning
   entries and `.vision` for vision entries, so Apple's executor doesn't
   throw `unsupportedCapability`.

## Consequences

- A6 has to close these before it switches anything:
  - **Matched reply caps:** re-run the spike with `MLXProvider` capped at 768
    tokens, so chat time compares engines and not answer lengths.
  - **Reasoning models:** `MLXLanguageModel` throws `unsupportedCapability`
    if `.reasoning` is left out for an always-reasoning model. The catalog
    must declare it.
  - **The `[TranscriptConverter] Skipping response entry with no text
    content` log on tool turns:** check that no history is lost (R1 / S12
    probes on the MLX arm).
  - **Per-model context window:** A1 `contextSize` must come from the MLX
    configuration and not the 4,096 FM default.
- H4 (MLX KV reuse) should first measure what `Executor.prewarm` and
  Apple's prompt reuse already give, before Halyard builds its own KV cache.
- `MLXProvider`'s `Generation` switch now ignores reasoning, rejected tool
  calls and steering, until A6 decides its future.

## Addendum (H4, 2026-12-15)

Apple's executor prefills the whole transcript on every turn. H4 added prompt reuse to `MLXProvider` instead. By turn 12, its first token was 2–6× faster than either Apple's path or `MLXProvider` without reuse (see docs/evals.md, "MLX prompt reuse (H4)").

`MLXEngine.automatic` still prefers Apple's path on 27 when typed tools are given. For long chats with no tools, `.halyard` is now the faster engine. Revisit `.automatic` if Apple's path gains reuse, or make reuse the deciding factor.

