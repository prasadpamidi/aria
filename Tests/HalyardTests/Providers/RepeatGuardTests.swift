import Halyard
import Foundation
import Testing

// MARK: - RepeatGuardTests

/// S17: a reply that only repeats an earlier answer to another question,
/// or echoes the question, is asked again before it shows.
@Suite("RepeatGuard")
struct RepeatGuardTests {
    // MARK: Internal

    @Test("a copy of an earlier answer to another question is asked again without that turn")
    func copyIsAskedAgain() async throws {
        let sent = SentLog()
        let messages: [Message] = [
            .system("Be brief."),
            .user("What's the weather in Lisbon?"),
            .assistant("Clear, 20°C, wind 10 km/h."),
            .user("Tell me about glaciers"),
            .assistant("Clear, 20°C, wind 10 km/h."),
            .user("Tell me about jazz"),
        ]
        let stream = RepeatGuard().stream(messages: messages) { request in
            sent.add(request)
            return Self.reply(sent.count == 1 ? "Clear, 20°C, wind 10 km/h." : "Jazz began in New Orleans.")
        }
        #expect(try await Self.text(stream) == "Jazz began in New Orleans.")
        #expect(sent.count == 2)
        let retry = sent.requests[1]
        #expect(!retry.contains { $0.role == .assistant })
        #expect(retry.map(\.role) == [.system, .system, .user])
        #expect(retry.last?.textContent == "Tell me about jazz")
    }

    @Test("an echo of the question is asked again")
    func echoIsAskedAgain() async throws {
        let sent = SentLog()
        let question = "Message 24: tell me something about medieval castles"
        let stream = RepeatGuard().stream(messages: [.user("Hi"), .assistant("Hello!"), .user(question)]) { request in
            sent.add(request)
            return Self.reply(sent.count == 1 ? question : "Castles had keeps and moats.")
        }
        #expect(try await Self.text(stream) == "Castles had keeps and moats.")
    }

    @Test("a second attempt that repeats too is shown, so the turn still answers")
    func secondRepeatShows() async throws {
        let messages: [Message] = [.user("Lisbon weather?"), .assistant("Clear, 20°C, wind 10 km/h."), .user("Tell me about jazz")]
        let stream = RepeatGuard().stream(messages: messages) { _ in Self.reply("Clear, 20°C, wind 10 km/h.") }
        #expect(try await Self.text(stream) == "Clear, 20°C, wind 10 km/h.")
    }

    @Test("a reply that differs is never held to the end or asked again")
    func differentReplyPasses() async throws {
        let sent = SentLog()
        let messages: [Message] = [.user("Lisbon weather?"), .assistant("Clear, 20°C, wind 10 km/h."), .user("Tell me about jazz")]
        let stream = RepeatGuard().stream(messages: messages) { request in
            sent.add(request)
            return Self.reply("Clear skies in jazz history? No: jazz began in New Orleans.")
        }
        #expect(try await Self.text(stream) == "Clear skies in jazz history? No: jazz began in New Orleans.")
        #expect(sent.count == 1)
    }

    @Test("repeats that are right answers are not candidates")
    func rightRepeatsAreLeftAlone() {
        // The same question asked again.
        let again: [Message] = [.user("Tell me about glaciers"), .assistant("Glaciers are rivers of ice."), .user("Tell me about glaciers")]
        #expect(!RepeatGuard.candidates(in: again).contains("glaciers are rivers of ice"))
        // A step after this turn's own tool result.
        let afterTool: [Message] = [
            .user("Lisbon weather?"), .assistant("Clear, 20°C, wind 10 km/h."),
            .user("Porto weather?"),
            Message(role: .assistant, content: [], toolCalls: [ToolCall(id: "1", name: "weather", arguments: .object([:]))]),
            Message(role: .tool, content: [.text("Clear, 20°C")], toolCallId: "1"),
        ]
        #expect(RepeatGuard.candidates(in: afterTool).isEmpty)
        // Short replies.
        let thanks: [Message] = [.user("Thanks!"), .assistant("Anytime."), .user("Thanks again!")]
        #expect(!RepeatGuard.candidates(in: thanks).contains("anytime"))
    }

    // MARK: Private

    private final class SentLog: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [[Message]] = []
        var count: Int { self.lock.withLock { self.sent.count } }
        var requests: [[Message]] { self.lock.withLock { self.sent } }
        func add(_ messages: [Message]) {
            self.lock.withLock { self.sent.append(messages) }
        }
    }

    private static func reply(_ text: String) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.messageStart(messageId: "m"))
            for (offset, word) in text.split(separator: " ").enumerated() {
                continuation.yield(.textDelta((offset == 0 ? "" : " ") + word))
            }
            continuation.yield(.messageStop(.endTurn))
            continuation.finish()
        }
    }

    private static func text(_ stream: AsyncThrowingStream<ProviderEvent, any Error>) async throws -> String {
        var text = ""
        for try await event in stream {
            if case let .textDelta(chunk) = event {
                text += chunk
            }
        }
        return text
    }
}
