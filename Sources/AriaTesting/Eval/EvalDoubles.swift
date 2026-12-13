import Aria
import Foundation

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

/// `base`, whose first `runaways` calls run away: nothing streamed,
/// then `contextWindowExceeded`, as a FoundationModels session fails
/// after generating unseen for 70–90 s (S15b). Later calls play
/// `base`'s scenes as scripted.
final class RunawayScriptedProvider: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: MockLLMProvider, runaways: Int) {
        self.base = base
        self.remaining = runaways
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
        guard self.takeRunaway() else {
            return self.base.stream(messages: messages, tools: tools, options: options)
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.messageStart(messageId: "runaway"))
            continuation.finish(throwing: Self.failure)
        }
    }

    // MARK: Private

    private let base: MockLLMProvider
    private let lock = NSLock()
    private var remaining: Int

    private func takeRunaway() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.remaining > 0 else {
            return false
        }
        self.remaining -= 1
        return true
    }
}
