# MLXLanguageModel beside HalyardMLX (A5)

This opt-in package runs Apple's `MLXLanguageModel` (mlx-swift-lm's
`MLXFoundationModels`, which adapts MLX to `FoundationModels.LanguageModel`)
and HalyardMLX's `MLXProvider` on the same weights, through the same Halyard
`Session`, and prints one table per run. It is the spike behind the A5 decision
record. Like `Examples/CoreAIProof`, it lives outside Halyard's root package graph.

## Requirements

- Xcode 27 (the macOS/iOS 27 SDK) on Apple silicon.
- Network for the first run, which downloads the model through HalyardMLX.

## Run

```bash
cd Examples/MLXProof
TEST_RUNNER_MLX_HALYARD_PROOF=1 xcodebuild test -scheme MLXProof-Package \
  -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation
```

Optional: `MLX_HALYARD_PROOF_MODEL` (a Hugging Face id from HalyardMLX's catalog,
default `mlx-community/Qwen2.5-1.5B-Instruct-4bit`), `MLX_HALYARD_PROOF_ROUNDS`
(default 3), and `MLX_HALYARD_PROOF_REPORT` (a path the Markdown is appended to). xcodebuild passes only `TEST_RUNNER_`-prefixed variables to the test process (it strips the prefix), so set each one as `TEST_RUNNER_MLX_HALYARD_PROOF_...`.

## What it measures, per arm and round

- **Chat**: six turns on one session; first-token ms and reply chars/s per
  turn, and the peak resident memory.
- **Tool**: a turn that has to call a note tool; whether it called it.
- **Stop**: a long reply cut by `Session.suspend()` after its first text (H3);
  how long the stop took and whether anything arrived after it.

The arms run interleaved (halyard, apple, apple, halyard, ...) so drift over the run
does not favour either.
