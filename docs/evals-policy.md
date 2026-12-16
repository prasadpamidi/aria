# Eval policy

How Halyard decides that a change to the harness, a prompt or a default works. It applies to Halyard and to Avyra's chat prompt and tool setup, which the device suites copy.

## Every change brings its evidence

- **A bug fix adds the case that shows it.** A failure first seen on a phone becomes a case in a device suite (E1, F4, S17 or a new one) or a deterministic hypothesis, with the user's own data replaced. The case fails before the fix and passes after.
- **A prompt change is measured, not argued.** Changing Avyra's instructions, grounding line or skill wording means a `device_evals` run with the old and new wording as arms, interleaved, at least 3 rounds.
- **A new default (assembler share, tool ranking, memory floor) gets an arm** in the suite it affects, then becomes the gated arm only after it passes.

## The merge rule

No change to a prompt, to which tools the model is offered, or to memory merges without a green `caffeinate -i bundle exec fastlane verify` on the Mac, with the report (`docs/evals/history/…`) linked in the PR.

## Gates

- Gates live in `evals/device-gates.json` and name the arm that ships.
- A gate never passes on too little evidence: fewer rounds than `min_rounds` is "insufficient evidence", and an arm with no records is "not run". Both fail the run.
- A gate is tightened in any PR. It is loosened only in its own PR that explains why, with the run that justifies it.
- Device results vary from run to run. Judge from at least 3 interleaved rounds, and read the unstable-case count: a case that flips between rounds is not a pass.

## Baselines

- `evals/device-baseline.json` is the last accepted run. A run worse than it by more than `regression_tolerance` on a gated arm fails.
- Update it with `device_evals update_baseline:true` after a change is accepted, and commit it in the same PR as the change that moved it.
- Re-run the full suite and compare with the baseline whenever the on-device model changes (a new OS or Apple Intelligence update) or a new local model is added, before anything ships.

## Before a release

1. Linux: `core_tests`, `harness_evals` and `quality` are clean.
2. Mac: `verify` and `harness_stress` pass on the release commit.
3. The release notes link the `device_evals` report.
