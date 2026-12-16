import Foundation

// MARK: - RepeatGuard

/// Catches a reply that only repeats: an earlier answer given to a
/// different question, or the user's own message echoed back (S17).
///
/// On device the system model falls into loops a long chat never leaves
/// by itself. One reply copies an earlier one ("Clear, 20°C, wind 10
/// km/h." to "tell me about glaciers"), the copy is saved, and every
/// later request shows the model more of it, so it keeps copying until a
/// tool result changes the context. A 200-turn Mac run had three such
/// bouts, 54 of 177 topic answers, and swallowed the user's "I moved to
/// Austin", which every later location answer then missed.
///
/// The guard holds a reply's text while it still reads as the start of
/// one of those candidates, and lets it through the moment it differs,
/// so an ordinary reply shows a token or two later at most. A reply that
/// ends as a whole repeat is never shown: the request is sent once more
/// without the turns that gave that answer before, and with a note to
/// answer the latest message. Whatever that second attempt says shows,
/// so a turn is never lost to the guard. A reply that runs a tool, or
/// answers the same question asked again, is not a repeat.
public struct RepeatGuard: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - minimumLength: Shorter repeats ("OK.", "Thanks!") are left
    ///     alone, counted in normalized characters.
    ///   - note: Sent as a system message just before the user's latest
    ///     message on the second attempt.
    ///   - onRepeat: Told the repeat each time one is caught.
    public init(
        minimumLength: Int = 12,
        note: String = Self.defaultNote,
        onRepeat: (@Sendable (String) -> Void)? = nil
    ) {
        self.minimumLength = minimumLength
        self.note = note
        self.onRepeat = onRepeat
    }

    // MARK: Public

    public static let defaultNote =
        "Answer the user's latest message itself. Don't repeat an earlier reply or the question."

    public let minimumLength: Int
    public let note: String
    public let onRepeat: (@Sendable (String) -> Void)?

    /// What a reply is compared by: lowercased, curly quotes made
    /// straight, runs of whitespace made one space, and the closing
    /// punctuation and whitespace trimmed.
    public static func normalized(_ text: String) -> String {
        let words = text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " .!?…"))
    }

    /// The answers a reply to the latest user message must not merely
    /// repeat: each earlier assistant reply (with no tool calls) given to
    /// a different question, and the question itself. None once this
    /// turn has run a tool.
    public static func candidates(in messages: [Message], minimumLength: Int = 12) -> Set<String> {
        guard let lastUser = messages.lastIndex(where: { $0.role == .user }) else {
            return []
        }
        // A step after this turn's own tool results answers from them:
        // the same weather twice is two lookups, not a loop.
        guard !messages[lastUser...].contains(where: { $0.role == .tool || !$0.toolCalls.isEmpty }) else {
            return []
        }
        let question = Self.normalized(messages[lastUser].textContent)
        var candidates: Set<String> = []
        if question.count >= minimumLength {
            candidates.insert(question)
        }
        var asked: String?
        for message in messages[..<lastUser] {
            switch message.role {
            case .user:
                asked = Self.normalized(message.textContent)
            case .assistant where message.toolCalls.isEmpty:
                let answer = Self.normalized(message.textContent)
                if answer.count >= minimumLength, asked != question {
                    candidates.insert(answer)
                }
            default:
                break
            }
        }
        return candidates
    }

    /// `attempt` under the guard: called with `messages`, and once more
    /// with `retryMessages(_:dropping:)` if its reply only repeats.
    public func stream(
        messages: [Message],
        attempt: @escaping @Sendable ([Message]) -> AsyncThrowingStream<ProviderEvent, any Error>
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let candidates = Self.candidates(in: messages, minimumLength: self.minimumLength)
        guard !candidates.isEmpty else {
            return attempt(messages)
        }
        let settings = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                await settings.drive(
                    messages: messages,
                    candidates: candidates,
                    attempt: attempt,
                    continuation: continuation
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `messages` for the second attempt: every earlier turn whose reply
    /// was `repeated` left out whole (its question with it, so the
    /// conversation still alternates), and `note` just before the latest
    /// user message.
    public func retryMessages(_ messages: [Message], dropping repeated: String) -> [Message] {
        guard let lastUser = messages.lastIndex(where: { $0.role == .user }) else {
            return messages
        }
        var kept: [Message] = []
        var pendingQuestion: Message?
        for message in messages[..<lastUser] {
            switch message.role {
            case .user:
                if let pendingQuestion {
                    kept.append(pendingQuestion)
                }
                pendingQuestion = message
            case .assistant where message.toolCalls.isEmpty && Self.normalized(message.textContent) == repeated:
                pendingQuestion = nil
            default:
                if let question = pendingQuestion {
                    kept.append(question)
                    pendingQuestion = nil
                }
                kept.append(message)
            }
        }
        if let pendingQuestion {
            kept.append(pendingQuestion)
        }
        return kept + [.system(self.note)] + messages[lastUser...]
    }

    // MARK: Private

    private func drive(
        messages: [Message],
        candidates: Set<String>,
        attempt: @Sendable ([Message]) -> AsyncThrowingStream<ProviderEvent, any Error>,
        continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
    ) async {
        var held: [ProviderEvent] = []
        var text = ""
        var watching = true
        do {
            for try await event in attempt(messages) {
                guard watching else {
                    continuation.yield(event)
                    continue
                }
                switch event {
                case let .textDelta(chunk):
                    text += chunk
                    held.append(event)
                    let sofar = Self.normalized(text)
                    if !candidates.contains(where: { $0.hasPrefix(sofar) }) {
                        watching = false
                    }
                case .toolCallStart, .toolCallExecuted:
                    held.append(event)
                    watching = false
                default:
                    held.append(event)
                }
                if !watching {
                    held.forEach { continuation.yield($0) }
                    held.removeAll()
                }
            }
        } catch {
            held.forEach { continuation.yield($0) }
            continuation.finish(throwing: error)
            return
        }
        let reply = Self.normalized(text)
        guard watching, reply.count >= self.minimumLength, candidates.contains(reply) else {
            held.forEach { continuation.yield($0) }
            continuation.finish()
            return
        }
        guard !Task.isCancelled else {
            continuation.finish(throwing: AgentError.cancelled)
            return
        }
        self.onRepeat?(reply)
        do {
            for try await event in attempt(self.retryMessages(messages, dropping: reply)) {
                continuation.yield(event)
            }
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
}

// MARK: - RepeatGuardedProvider

/// `base` with a `RepeatGuard` in front (S17).
public struct RepeatGuardedProvider: LLMProvider {
    // MARK: Lifecycle

    public init(_ base: any LLMProvider, guard repeatGuard: RepeatGuard = RepeatGuard()) {
        self.base = base
        self.repeatGuard = repeatGuard
    }

    // MARK: Public

    public var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    public func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let base = self.base
        return self.repeatGuard.stream(messages: messages) { sent in
            base.stream(messages: sent, tools: tools, options: options)
        }
    }

    public func stream(
        messages: [Message],
        executableTools: [AnyTool],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let base = self.base
        return self.repeatGuard.stream(messages: messages) { sent in
            base.stream(messages: sent, executableTools: executableTools, options: options)
        }
    }

    // MARK: Private

    private let base: any LLMProvider
    private let repeatGuard: RepeatGuard
}
