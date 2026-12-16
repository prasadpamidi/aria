import Foundation
import Halyard

// MARK: - BagOfWordsEmbedder

/// A deterministic word-level embedder for evals.
///
/// `HashEmbedder` buckets characters, so two sentences about the same
/// thing look no closer than two about different things — fine for
/// storage tests, useless for measuring recall or dedup. This one
/// hashes folded words, so cosine similarity tracks shared vocabulary.
/// It is still lexical: "dinner" will not reach "vegetarian". Fixtures
/// that run on Linux are written with that in mind; semantic recall is
/// measured with a real embedder in an Apple-platform arm.
public struct BagOfWordsEmbedder: Embedder {
    // MARK: Lifecycle

    public init(dimensions: Int = 256) {
        self.dimensions = dimensions
    }

    // MARK: Public

    public let dimensions: Int
    public let maxInputLength = Int.max
    public let modelIdentifier = "test.bag-of-words"

    public func embed(_ texts: [String]) async throws -> [[Float]] {
        texts.map(self.vector)
    }

    // MARK: Internal

    static let stopWords: Set<String> = [
        "the", "a", "an", "is", "am", "are", "to", "of", "and", "or", "it",
        "my", "me", "you", "your", "what", "whats", "how", "do", "does", "for",
        "on", "at", "by", "be", "this", "that", "with", "any", "some", "can",
    ]

    /// Lowercased words, stop words dropped, common suffixes folded so
    /// "lives" meets "live".
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count > 1 && !Self.stopWords.contains($0) }
            .map(self.fold)
    }

    // MARK: Private

    private static func fold(_ word: String) -> String {
        if word.count > 5, word.hasSuffix("ing") {
            return String(word.dropLast(3))
        }
        if word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss") {
            return String(word.dropLast())
        }
        return word
    }

    /// FNV-1a, so buckets are stable across processes. Swift's
    /// `hashValue` is seeded per launch and would make every run
    /// different.
    private static func bucket(_ word: String, dimensions: Int) -> Int {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in word.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return Int(hash % UInt64(dimensions))
    }

    private func vector(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: self.dimensions)
        for word in Self.words(text) {
            vector[Self.bucket(word, dimensions: self.dimensions)] += 1
        }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? vector.map { $0 / norm } : vector
    }
}

// MARK: - PatternFactExtractor

/// A deterministic stand-in for a model-based fact extractor.
///
/// Recognizes a handful of first-person statements and rewrites them
/// the way Avyra's validator does ("I'm vegetarian" → "user is
/// vegetarian"). It exists so memory hypotheses measure the plumbing
/// around extraction — does it run, are facts stored, are they
/// updated, are they recalled — without a model's variance on top.
public enum PatternFactExtractor {
    // MARK: Public

    public static func extract(_ text: String) -> [String] {
        text.split { ".!?\n".contains($0) }
            .compactMap { Self.fact(in: String($0)) }
    }

    // MARK: Private

    private static let fillers = ["actually ", "by the way ", "oh ", "also ", "and ", "btw "]
    private static let trailingPhrases = [
        " by the way", " btw", " last week", " yesterday", " recently", " now", " these days",
    ]

    private static func fact(in sentence: String) -> String? {
        var text = sentence.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "'")
        for filler in Self.fillers where text.hasPrefix(filler) {
            text.removeFirst(filler.count)
        }
        for phrase in Self.trailingPhrases where text.hasSuffix(phrase) {
            text.removeLast(phrase.count)
        }
        let rules: [(String, String)] = [
            ("i live in ", "user lives in "),
            ("i moved to ", "user lives in "),
            ("my name is ", "user's name is "),
            ("i'm allergic to ", "user is allergic to "),
            ("i am ", "user is "),
            ("i'm ", "user is "),
        ]
        // Someone else's move: "Sam lives in Denver", "Sam moved to
        // Boston". A one-word subject only, so a clause is not a person.
        for verb in [" lives in ", " moved to "] {
            guard let range = text.range(of: verb) else {
                continue
            }
            let subject = String(text[..<range.lowerBound])
            let rest = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if subject.split(separator: " ").count == 1, !["i", "we", "he", "she", "they"].contains(subject),
               !rest.isEmpty, rest.split(separator: " ").count <= 3 {
                return "\(subject) lives in \(rest)"
            }
        }
        for (prefix, replacement) in rules where text.hasPrefix(prefix) {
            let rest = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            // A long clause is a sentence, not an attribute: "I'm not
            // sure what to cook tonight" is not a fact about the user.
            guard !rest.isEmpty, rest.split(separator: " ").count <= 3 else {
                return nil
            }
            return replacement + rest
        }
        return nil
    }
}

// MARK: - RunawayScriptedProvider

/// `base`, run away the way FoundationModels runs away (S15b).
///
/// The first `runaways` calls stream nothing and fail with
/// `contextWindowExceeded`, as a session does after generating unseen
/// for 70–90 s. Then, with `afterTools`, the next call reports the
/// scene's tool calls as executed and fails the same way instead of
/// replying, and a later call offering no tools gets only the reply.
/// Otherwise calls play `base`'s scenes as scripted.
final class RunawayScriptedProvider: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: MockLLMProvider, runaways: Int, afterTools: Bool = false) {
        self.base = base
        self.remaining = runaways
        self.afterTools = afterTools
    }

    // MARK: Internal

    static let failure = AgentError.providerRejected(ProviderFailure(
        kind: .contextWindowExceeded,
        message: "Provided 4,100 tokens, but the maximum allowed is 4,096."
    ))

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        switch self.next(offersTools: !tools.isEmpty) {
        case .silent:
            return AsyncThrowingStream { continuation in
                continuation.yield(.messageStart(messageId: "runaway"))
                continuation.finish(throwing: Self.failure)
            }
        case .afterTools:
            let scene = self.base.stream(messages: messages, tools: tools, options: options)
            return AsyncThrowingStream { continuation in
                let task = Task {
                    var reply: [ProviderEvent] = []
                    do {
                        for try await event in scene {
                            switch event {
                            case .toolCallExecuted, .messageStart:
                                continuation.yield(event)
                            default:
                                reply.append(event)
                            }
                        }
                    } catch { }
                    self.keep(reply)
                    continuation.finish(throwing: Self.failure)
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        case let .reply(events):
            return AsyncThrowingStream { continuation in
                continuation.yield(.messageStart(messageId: "answer"))
                for event in events {
                    continuation.yield(event)
                }
                continuation.finish()
            }
        case .scripted:
            return self.base.stream(messages: messages, tools: tools, options: options)
        }
    }

    // MARK: Private

    private enum Step {
        case silent
        case afterTools
        case reply([ProviderEvent])
        case scripted
    }

    private let base: MockLLMProvider
    private let lock = NSLock()
    private let afterTools: Bool
    private var remaining: Int
    private var ranTools = false
    private var heldReply: [ProviderEvent]?

    private func next(offersTools: Bool) -> Step {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self.remaining > 0 {
            self.remaining -= 1
            return .silent
        }
        if self.afterTools, !self.ranTools, offersTools {
            self.ranTools = true
            return .afterTools
        }
        if let reply = self.heldReply {
            self.heldReply = nil
            return .reply(reply.filter {
                if case .messageStart = $0 {
                    false
                } else {
                    true
                }
            })
        }
        return .scripted
    }

    private func keep(_ reply: [ProviderEvent]) {
        self.lock.lock()
        self.heldReply = reply
        self.lock.unlock()
    }
}

// MARK: - SeesEarlierCallsModel

/// A scripted model that reads its context the way a real one would
/// after a relaunch (G2): it skips a scripted call the conversation
/// already shows done, meaning the same tool with the same arguments
/// and a result, including one that says its outcome is unknown and not
/// to repeat it. A call the thread does not show, or shows as not run,
/// it makes again.
final class SeesEarlierCallsModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: any LLMProvider) {
        self.base = base
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let done = Self.doneCalls(in: messages)
        let base = self.base
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for event in try await Self.nextScene(
                        of: base,
                        messages: messages,
                        tools: tools,
                        options: options,
                        done: done
                    ) {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private let base: any LLMProvider

    /// The next scene that makes a call not already done, or replies,
    /// with done calls left out. A scene that only made done calls is
    /// skipped: the model moves on.
    private static func nextScene(
        of base: any LLMProvider,
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions,
        done: [ToolCall]
    ) async throws -> [ProviderEvent] {
        while true {
            var events: [ProviderEvent] = []
            for try await event in base.stream(messages: messages, tools: tools, options: options) {
                events.append(event)
            }
            let dropped = Set(events.compactMap { event -> String? in
                if case let .toolCallStart(call) = event, Self.repeats(event, of: done) {
                    return call.id
                }
                return nil
            })
            let kept = events.filter { event in
                if case let .toolCallEnd(id) = event {
                    return !dropped.contains(id)
                }
                return !Self.repeats(event, of: done)
            }
            let stopsForTools = events.contains { event in
                if case .messageStop(.toolUse) = event {
                    true
                } else {
                    false
                }
            }
            if events.contains(where: Self.isCall), !kept.contains(where: Self.isCall), stopsForTools {
                continue
            }
            return kept
        }
    }

    private static func doneCalls(in messages: [Message]) -> [ToolCall] {
        let answered = Set(messages.compactMap { message -> String? in
            guard message.role == .tool, !message.textContent.contains("was not run") else {
                return nil
            }
            return message.toolCallId
        })
        return messages.flatMap(\.toolCalls).filter { answered.contains($0.id) }
    }

    private static func repeats(_ event: ProviderEvent, of done: [ToolCall]) -> Bool {
        switch event {
        case let .toolCallStart(call), let .toolCallExecuted(call, _):
            done.contains { $0.name == call.name && $0.arguments == call.arguments }
        default:
            false
        }
    }

    private static func isCall(_ event: ProviderEvent) -> Bool {
        switch event {
        case .toolCallStart, .toolCallExecuted: true
        default: false
        }
    }
}

// MARK: - AnswersWithoutToolsModel

/// `base`, which cannot call a tool it was not offered (D1).
///
/// A request with no tools, such as a turn's wrap-up, skips the scenes
/// that call tools and gets the reply. A scripted model would otherwise
/// keep replaying calls to tools it was never shown.
final class AnswersWithoutToolsModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: MockLLMProvider) {
        self.base = base
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        if tools.isEmpty {
            self.base.dropLeadingToolCallScenes()
        }
        return self.base.stream(messages: messages, tools: tools, options: options)
    }

    // MARK: Private

    private let base: MockLLMProvider
}

// MARK: - RepeatingOnceModel

/// `base`, whose first call repeats instead of answering (S17): the last
/// plain assistant reply in the request, or the user's message when
/// there is none. It consumes nothing, so a second call plays the turn
/// as scripted.
final class RepeatingOnceModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: any LLMProvider) {
        self.base = base
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let first: Bool = self.lock.withLock {
            defer { self.calls += 1 }
            return self.calls == 0
        }
        guard first else {
            return self.base.stream(messages: messages, tools: tools, options: options)
        }
        let earlier = messages.last { $0.role == .assistant && $0.toolCalls.isEmpty && !$0.textContent.isEmpty }
        let copy = earlier?.textContent ?? messages.last { $0.role == .user }?.textContent ?? ""
        return AsyncThrowingStream { continuation in
            continuation.yield(.messageStart(messageId: "repeat"))
            // In pieces, as a model streams it.
            for word in copy.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
                continuation.yield(.textDelta((word.offset == 0 ? "" : " ") + word.element))
            }
            continuation.yield(.messageStop(.endTurn))
            continuation.finish()
        }
    }

    // MARK: Private

    private let base: any LLMProvider
    private let lock = NSLock()
    private var calls = 0
}

// MARK: - FailingOnceModel

/// `base`, whose `call`-th model call fails once with `failure` (D3).
///
/// The failing call consumes nothing, so a resend plays it as
/// scripted. With `afterTools` (the model runs its own tools) it first
/// reports the scene's tool calls as executed, then fails instead of
/// replying, as FoundationModels does when its tool results fill the
/// window; the next call gets only the held reply.
final class FailingOnceModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: any LLMProvider, call: Int, failure: AgentError, afterTools: Bool, afterText: Bool = false) {
        self.base = base
        self.failingCall = call
        self.failure = failure
        self.afterTools = afterTools
        self.afterText = afterText
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let (number, held) = self.next()
        if let held {
            return AsyncThrowingStream { continuation in
                continuation.yield(.messageStart(messageId: "resent"))
                for event in held {
                    continuation.yield(event)
                }
                continuation.finish()
            }
        }
        guard number == self.failingCall else {
            return self.base.stream(messages: messages, tools: tools, options: options)
        }
        let failure = self.failure
        if self.afterText {
            return Self.failingAfterText(self.base.stream(messages: messages, tools: tools, options: options), failure)
        }
        guard self.afterTools else {
            return AsyncThrowingStream { $0.finish(throwing: failure) }
        }
        let scene = self.base.stream(messages: messages, tools: tools, options: options)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var reply: [ProviderEvent] = []
                do {
                    for try await event in scene {
                        switch event {
                        case .toolCallExecuted, .messageStart:
                            continuation.yield(event)
                        default:
                            reply.append(event)
                        }
                    }
                } catch { }
                self.hold(reply)
                continuation.finish(throwing: failure)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private let base: any LLMProvider
    private let failingCall: Int
    private let failure: AgentError
    private let afterTools: Bool
    private let afterText: Bool
    private let lock = NSLock()
    private var calls = 0
    private var heldReply: [ProviderEvent]?

    /// The scene's tool calls as executed and the first half of its
    /// reply, then `failure`: a reply the window cut off after the user
    /// saw part of it (D3b). Nothing is held, since nothing should be
    /// sent again.
    private static func failingAfterText(
        _ scene: AsyncThrowingStream<ProviderEvent, any Error>,
        _ failure: AgentError
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in scene {
                        switch event {
                        case .toolCallExecuted, .messageStart:
                            continuation.yield(event)
                        case let .textDelta(chunk):
                            continuation.yield(.textDelta(String(chunk.prefix(max(1, chunk.count / 2)))))
                            continuation.finish(throwing: failure)
                            return
                        default:
                            continue
                        }
                    }
                } catch { }
                continuation.finish(throwing: failure)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func next() -> (Int, [ProviderEvent]?) {
        self.lock.withLock {
            self.calls += 1
            let held = self.heldReply
            self.heldReply = nil
            return (self.calls, held)
        }
    }

    private func hold(_ reply: [ProviderEvent]) {
        self.lock.withLock { self.heldReply = reply }
    }
}

// MARK: - ReferenceTokenizer

/// A stand-in for a model's own tokenizer, shaped like what S15c
/// measured on FoundationModels, so the eval can tell a counter that
/// tracks the model from one that guesses (A1).
///
/// It disagrees with `HeuristicTokenCounter` the way the device did:
/// prose is denser (three characters a token, where the heuristic
/// assumes four; the system prompt estimated at 46 measured 85), tool
/// schemas are cheaper (four and a half characters a token, where the
/// heuristic assumes three; 200 tools measured 0.69× the estimate),
/// and every request pays a fixed 40 for the template.
public struct ReferenceTokenizer: Sendable {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    /// Tokens every request costs whatever it holds.
    public static let perRequest = 40

    /// The request's input tokens.
    public func count(_ messages: [Message], tools: [ToolDefinition]) -> Int {
        let messageTokens = messages.reduce(0) { $0 + self.count(message: $1) }
        let toolTokens = tools.reduce(0) { $0 + self.count(tool: $1) }
        return Self.perRequest + messageTokens + toolTokens
    }

    // MARK: Private

    private static func tokens(_ characters: Int, per ratio: Double) -> Int {
        Int((Double(characters) / ratio).rounded(.up))
    }

    private func count(message: Message) -> Int {
        var total = 6 + Self.tokens(message.textContent.count, per: 3.0)
        for call in message.toolCalls {
            let arguments = (try? call.arguments.canonicalData())?.count ?? 0
            total += Self.tokens(call.name.count, per: 3.0) + Self.tokens(arguments, per: 2.8)
        }
        return total
    }

    private func count(tool: ToolDefinition) -> Int {
        let schema = (try? JSONEncoder().encode(tool.inputSchema))?.count ?? 0
        return 4 + Self.tokens(tool.name.count + tool.description.count, per: 3.0) + Self.tokens(schema, per: 4.5)
    }
}

// MARK: - UsageReportingModel

/// `base`, which reports each request's input tokens as
/// `ReferenceTokenizer` counts them, the way a provider with the
/// model's tokenizer does (A1). Output tokens are the reply's
/// characters over four, what the agent estimates without a report.
final class UsageReportingModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: any LLMProvider) {
        self.base = base
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let input = ReferenceTokenizer().count(messages, tools: tools)
        let scene = self.base.stream(messages: messages, tools: tools, options: options)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var characters = 0
                do {
                    for try await event in scene {
                        if case let .textDelta(chunk) = event {
                            characters += chunk.count
                        }
                        continuation.yield(event)
                    }
                    continuation.yield(.usage(TokenUsage(inputTokens: input, outputTokens: (characters + 3) / 4)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private let base: any LLMProvider
}
