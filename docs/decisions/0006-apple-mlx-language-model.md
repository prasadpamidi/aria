# ADR 0006 — Run MLX models through Apple's MLXLanguageModel

**Status:** Proposed (A5 spike; the AriaMLX fallback question is open)
**Date:** 2026-12-15

## Context

AriaMLX runs MLX models with its own `MLXProvider`. It turns `mlx-swift-lm`
`Generation` events into `ProviderEvent`s and parses tool calls itself, with a
separate stream parser for each model family (Gemma 4, Llama 3, Qwen, LFM2).

Since 3.32, `mlx-swift-lm` ships `MLXFoundationModels`. Its
`MLXLanguageModel` is a `FoundationModels.LanguageModel`, so on the iOS and
macOS 27 SDK an MLX model can run through the same
`FoundationModelsProvider(model:)` path that Aria already uses for the system
model and for any iOS 27 `LanguageModel` (since PR 48). That brings along:

- Apple's transcript handling.
- Typed tools, with the same `typedTools` factories and `ToolInvocationPipeline` wrapping.
- Guided generation.
- Per-token cancellation.
- A process-wide model cache, with `preload()`, `evict()` and `Executor.prewarm`.

The question is whether Aria should move MLX onto that path, and whether
`MLXProvider` should stay.

## Evidence (spike, `Examples/MLXProof`)

The run was on Prasad's MacBook, Xcode 27.2, at aria 85a39a6, with
mlx-swift-lm 3.33.0 and `mlx-community/Qwen2.5-1.5B-Instruct-4bit`. It ran 3
rounds with the arms interleaved. Each round was a six-turn chat, one tool
call, and a stop mid-reply.

| | AriaMLX `MLXProvider` | Apple `MLXLanguageModel` |
| --- | --- | --- |
| First token, turn 1 → 6 (ms) | 250–370 → 840–1,180 | 250–360 → 570–675 |
| Chat time per round (s) | 63.6–105.4 | 34.8–46.5 |
| Decode speed (chars/s) | 65–68 | 66–76 |
| Tool called | 3/3 | 3/3 |
| Stop latency (ms), events after stop | 56–63, 0 | 56, 0 |
| Errors | 0 | 0 |

The first AriaMLX turn (5,187 ms) is the one-time model load, so it is left out.

What this shows:

- **Parity on what Aria needs.** Both arms hold up on tool calls, stop
  (H3 suspend) and errors, and both decode at the same speed.
- **First token grows more slowly on Apple's path as the chat gets longer.**
  By turn 6 it is 0.6 s against 0.8–1.2 s. A likely cause is that Apple's
  executor reuses more of the prompt, but this was not measured.
- **Chat time is confounded.** Decode speed is the same, so AriaMLX wrote
  roughly twice as much text. `FoundationModelsProvider` caps replies at 768
  tokens (`defaultMaximumResponseTokens`), while `MLXProvider` uses
  `GenerateParameters()` with no cap. Part of the 2× gap is therefore answer
  length, not the engine.
- **Peak memory** was 1,020 MB in every row. That is a process-wide peak with
  one shared model, so it does not compare the arms.

The spike also found that `mlx-swift-lm` 3.33 added `Generation.reasoning`,
`.rejectedToolCall` and `.steering`. AriaMLX did not compile against it until
a `default:` arm was added. This is the cost of owning the token-level
mapping, and it will recur with every upstream release.

## Decision (proposed)

1. On the 27 SDK, run MLX models through `MLXLanguageModel` +
   `FoundationModelsProvider` (A6). AriaMLX's per-family tool-call parsers,
   its transcript handling and its cancellation code are no longer needed on
   that path.
2. Keep `MLXModelStore` (download, catalog, `ModelContainer` loading). It
   feeds `MLXLanguageModel`'s `load:` closure, so the catalog and on-disk
   layout do not change.
3. **Open for Prasad:** remove `MLXProvider` outright, or keep it as the
   fallback below the 27 SDK. The package floor is iOS 18 / macOS 15, and
   `MLXFoundationModels` needs 27. Removing it means no MLX before 27.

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
  Apple's prompt reuse already give, before Aria builds its own KV cache.
- `MLXProvider`'s `Generation` switch now ignores reasoning, rejected tool
  calls and steering, until A6 decides its future.
