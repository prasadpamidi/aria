# AGENTS.md — Guidance for AI Agents Working on Halyard

This document is the primary guide for AI coding assistants (Claude, Copilot, Cursor, Codex, etc.) contributing to the Halyard codebase. It describes the project, the architecture, the conventions, and the rules that contributors — human or otherwise — must follow.

> **Independence statement (read this first).** Halyard is an independent design and implementation. Do not copy, paste, or transliterate code or documentation from LangChain.js, LangGraph.js, Python LangChain, LlamaIndex, or any other agent/LLM framework. See [NOTICE.md](NOTICE.md) for the full statement. If you are unsure whether something would constitute copying, ask before producing it.

## What Halyard is

Halyard is a Swift library for building agent-driven applications that run on-device on Apple platforms. It provides a tool-calling agent runtime, a clean abstraction over local LLMs (FoundationModels, MLX, Core ML), memory primitives, and an optional graph orchestration layer.

The core (`Halyard` target) is platform-agnostic and builds on Linux. Apple-specific implementations live in `HalyardApple`.

For the full design, read `docs/` in this order:

1. `docs/overview.md`
2. `docs/principles.md`
3. `docs/architecture.md`
4. `docs/platform-boundary.md`
5. `docs/layers/01-foundation.md` through `docs/layers/06-stategraph.md`
6. `docs/decisions/` for ADRs

## Project layout

```
aria/
├── docs/                       Architecture & design documentation
├── Sources/
│   ├── Halyard/                   Layer 1–6, platform-agnostic (Linux-buildable)
│   ├── HalyardTesting/            Mocks, fixtures, test helpers
│   ├── HalyardApple/              Apple-specific implementations
│   └── HalyardTools/              Cross-platform tool implementations
├── Tests/
│   ├── HalyardTests/              Run on Linux + Apple
│   └── HalyardAppleTests/         Run on Apple only
├── Apps/
│   ├── HalyardCLI/                CLI demo (executable target)
│   └── AvyraApp/               Avyra — the SwiftUI iOS app built on Halyard
├── Package.swift
├── README.md
├── LICENSE
├── NOTICE.md                   Clean-room IP statement
├── CONTRIBUTING.md
├── AGENTS.md                   (this file)
└── CLAUDE.md                   Claude Code-specific notes
```

## Build and test commands

**Always use Fastlane.** Every build, test, and quality check has a
lane. Both local development and CI run the same `bundle exec fastlane
<lane>` commands — so anything that passes locally also passes in
CI, and vice versa. Do not invoke `swift build`, `swift test`, or
`xcodebuild` directly; use the lane instead.

```bash
# Package — Swift Package (core + HalyardApple + HalyardTesting + HalyardTools)
bundle exec fastlane package_build       # build all targets
bundle exec fastlane package_tests       # run all tests
bundle exec fastlane package_tests_ios   # all tests on an iOS simulator (Mac only; device:'iPhone 17 Pro', only:'HalyardTests')
bundle exec fastlane core_tests          # core tests only (Linux-safe)
bundle exec fastlane harness_evals       # harness eval report, quick stress tier + known-issue tests (Linux-safe)
bundle exec fastlane harness_stress      # heavy stress tier + on-device model runs (Mac only)
bundle exec fastlane cli_demo            # run the CLI demo

# App — Avyra (iOS, depends on Halyard)
bundle exec fastlane app_local_build                                  # build for generic iOS Simulator
bundle exec fastlane app_local_build device:'iPhone 17 Pro' clean:true # named device, clean build
bundle exec fastlane app_tests                                        # run Avyra tests on Simulator (named device required)

# Code quality
bundle exec fastlane format              # SwiftFormat (in place)
bundle exec fastlane format lint:true    # SwiftFormat check only (no writes)
bundle exec fastlane lint                # SwiftLint
bundle exec fastlane lint fix:true       # SwiftLint --fix
bundle exec fastlane quality             # format --lint + lint
bundle exec fastlane quality fix:true    # auto-fix both

# CI shortcuts (used by `.github/workflows/ci.yml`)
bundle exec fastlane ci_quality          # quality lane, CI-friendly
bundle exec fastlane ci_build_test       # package_tests + app_local_build + app_tests
```

If `fastlane` is on your PATH (via rbenv or system gems), the
`bundle exec` prefix is optional; `fastlane <lane>` works directly.
CI uses `bundle exec` for reproducibility — match that style in
commit messages and PRs so commands paste cleanly into both
contexts.

### When to use raw `swift` / `xcodebuild`

There are exactly two legitimate cases:

1. **Editing the Fastfile itself** — testing whether a new lane wraps
   the right underlying invocation.
2. **A workflow Fastlane doesn't cover yet** — for example, building
   the `MLX/` sub-package, which has its own `Package.swift` and no
   lane wrapper. The CI workflow's macOS job does `cd MLX && swift
   build && swift test` for this reason.

Outside those, prefer the lane. If you find yourself wanting a raw
invocation a second time, add a Fastlane lane.

### Open the Xcode project

```bash
open Apps/AvyraApp/Avyra.xcodeproj
```

This is the one direct command outside the Fastlane path — Xcode is
the editor, not a build runner.

### Local tooling setup (one-time)

```bash
brew bundle                  # installs swiftformat, swiftlint
bundle install               # installs fastlane (or use system fastlane)
./scripts/install-hooks.sh   # enables the pre-commit hook
```

The pre-commit hook runs `swiftformat --lint` and `swiftlint --strict` against staged Swift files and blocks the commit if either fails. Bypass with `git commit --no-verify` only when intentional.

## The platform boundary (CRITICAL)

The `Halyard` target compiles, links, and tests on Linux. This is the single most important architectural rule.

**Banned in `Halyard`:**
- `import UIKit`, `import AppKit`, `import SwiftUI`, `import WatchKit`
- `import FoundationModels`, `import CoreML`, `import NaturalLanguage`
- `import Combine` (use `AsyncSequence`)
- `import OSLog`, `os_log` (use `swift-log`)
- `import EventKit`, `import HealthKit`, `import Contacts`, `import CoreLocation`
- `import AVFoundation`, `import Photos`
- `import MLX`, `import MLXNN`
- `@Generable` and other FoundationModels macros
- `URLSession` directly (use `HTTPClient` protocol)
- `NSRegularExpression` (use Swift `Regex`)
- `DispatchQueue` (use Swift Concurrency)

**Allowed in `Halyard`:**
- Swift Standard Library
- Swift Concurrency (`Task`, `actor`, `AsyncSequence`, `AsyncStream`, `AsyncThrowingStream`, `Sendable`)
- `Codable`, `Data`, `URL`, `Date`, `UUID`, `ContinuousClock`, `Duration`
- `Logger` from `swift-log`
- `swift-collections`
- Swift `Regex`

If you find yourself wanting an Apple-only API in `Halyard`, the answer is one of:
1. Define a protocol in `Halyard` and put the implementation in `HalyardApple`.
2. Move the type to `HalyardApple` entirely.
3. Reconsider whether the feature belongs in core.

See `docs/platform-boundary.md` for the full rule set.

## Architectural principles

Summarized from `docs/principles.md`:

1. **Layers, strictly.** A layer depends only on layers below it. No upward references.
2. **Protocols first, defaults included.** Every infrastructure concern is a protocol with at least one in-memory implementation in core.
3. **Platform-agnostic core.** Linux-buildable. See above.
4. **Streaming is the default.** `AsyncThrowingStream` is the universal output. `invoke` is a convenience over `stream`.
5. **Typed everything.** Errors, events, configs are enums or structs. No `[String: Any]` except as user-supplied metadata.
6. **Composition via Runnable.** Anything that maps Input → Output conforms to `Runnable<Input, Output>`.
7. **Middleware over inheritance.** Cross-cutting concerns are decorators or middleware hooks.
8. **`Sendable` everywhere.** Strict concurrency catches bugs and portability issues.
9. **Errors are values, not exceptions.** Throw for unrecoverable failures; emit events for expected outcomes.
10. **No global state, no singletons.** Inject dependencies.
11. **Small foundation, additive everything else.** Optional layers stay optional.
12. **Observability is hooks, not platform.** Halyard does not build a tracing platform.

## Code style

- Swift 5.10+ syntax; Swift 6 concurrency mode where supported.
- 4-space indentation. No tabs.
- `public` for API; default to `internal` otherwise.
- Type names: `UpperCamelCase`. Properties, methods, parameters: `lowerCamelCase`.
- One type per file when the type is non-trivial (>~30 lines). Small related types may share a file.
- `MARK: -` comments to organize file sections.
- Documentation comments (`///`) on all public APIs.
- No emoji in code, comments, or commit messages.
- No trailing whitespace.

## Concurrency

- Mutable shared state lives in `actor`s.
- All public types are `Sendable` unless they are explicitly mutable (rare).
- Use `AsyncStream` and `AsyncThrowingStream` for streaming; never custom callback APIs.
- `@MainActor` is for UI code (which lives in consumers, not Halyard). Do not mark library code `@MainActor`.

## Testing

- Tests for `Halyard` and `HalyardTests` must run on Linux. If a test requires an Apple framework, it belongs in `HalyardAppleTests`.
- Use `MockLLMProvider` (in `HalyardTesting`) for agent tests.
- Use `HashEmbedder` (in `HalyardTesting`) for embedder tests.
- Tests should be deterministic. No real network calls, no real model inference, no time-dependent assertions without explicit clocks.

## Commits and PRs

- Commit messages: imperative mood, present tense. "Add Runnable.pipe" not "Added" or "Adds".
- One logical change per commit. Squashing OK for small fix-ups.
- PR descriptions reference relevant docs (e.g., "implements Layer 2 per `docs/layers/02-runnable.md`").
- Keep PRs focused. A 200-line PR gets reviewed; a 2000-line PR gets rubber-stamped.

## What to do when ambiguity strikes

1. Check `docs/principles.md` and `docs/decisions/`.
2. Check the relevant layer doc in `docs/layers/`.
3. Look for a similar pattern already in the codebase.
4. If still ambiguous, leave a comment with `TODO(architecture):` and ask in the PR.

Do not invent new abstractions speculatively. Add abstractions when the second concrete use case appears.

## What to never do

- Copy code from another framework. (See independence statement above.)
- Add Apple imports to `Halyard`.
- Introduce singletons, globals, or service locators.
- Add `[String: Any]` to public APIs except as user-supplied metadata.
- Add features for hypothetical future requirements.
- Skip writing tests for new public APIs.
- Reformat unrelated code in a feature PR.
- Use `try!` or `as!` outside of test code.
- Use `print(...)` for logging (use `Logger`).

## When using AI assistance

If you are an AI coding assistant working on this repo:

- Read this file and `docs/principles.md` before making changes.
- Do not introduce dependencies without explicit human approval.
- When uncertain about whether an API or pattern would constitute "lifting IP" from another framework, refuse and ask. Do not produce code based on memorized snippets from third-party frameworks.
- When citing an inspiration in code comments, cite a paper or a textbook concept (e.g., "// ReAct pattern, Yao et al. 2022"), not a specific framework's source file.
- Prefer adding to `docs/` when the change touches architecture; the docs are the source of truth.
