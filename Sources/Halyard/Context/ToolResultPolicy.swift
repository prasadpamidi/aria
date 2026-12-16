import Foundation

// MARK: - ToolResultPolicy

/// Keeps a large tool result from taking over the request: the model
/// gets a digest within a size budget, and the whole result stays
/// readable by reference.
///
/// A tool can return far more than a window holds. An MCP server's
/// search or a log read routinely answers with 50–500 KB, which is
/// 13,000 to 130,000 tokens against an on-device window of 4,096.
/// Before this, three different things happened to such a result,
/// none of them good:
///
/// - `HistoryWindowMiddleware` counted it at full size against its
///   token cap and dropped it whole, so the question after it saw no
///   result at all (stress S9).
/// - History saved it whole, so every later turn loaded it again and
///   the store grew by the payload (S8).
/// - FoundationModels runs tools inside its own session, so the raw
///   text went straight to the model, past every bound Halyard has, and
///   the turn overflowed (S13).
///
/// The policy is applied where a result first becomes text: in the
/// agent loop for tools Halyard runs, for results a provider reports it
/// ran, and inside `FoundationModelsProvider` for the text its session
/// hands the model. Every later layer (window, summary, assembler,
/// history) then sees a result that is already small, so none of them
/// has a reason to drop it.
///
/// What the model reads is a digest, not a silent cut: a header with
/// the result's size and shape, the opening of the result, and a
/// footer that names the stored copy. With `ReadToolResultTool`
/// registered, the footer tells the model how to read on or search, so
/// a fragment is a starting point rather than a dead end.
public struct ToolResultPolicy: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - maxTokens: Ceiling on what one result may cost once it is a
    ///     digest. Results at or under it pass through untouched.
    ///   - store: Where the whole result is kept. Defaults to a shared
    ///     in-memory store, so a result stays readable across turns
    ///     even when the agent is rebuilt for each one.
    ///   - tokenCounter: Prices the digest. Defaults to three
    ///     characters a token rather than the prose four: results are
    ///     usually JSON or logs, which tokenize denser, and a digest
    ///     priced as prose comes out over the bound on a real
    ///     tokenizer (S13b).
    public init(
        maxTokens: Int,
        store: any ToolResultStore = InMemoryToolResultStore.shared,
        tokenCounter: any TokenCounter = HeuristicTokenCounter(charactersPerTextToken: 3)
    ) {
        self.maxTokens = max(0, maxTokens)
        self.store = store
        self.tokenCounter = tokenCounter
    }

    /// The bound a budget gives one result: its
    /// `toolResultTokenLimit`, the same share the assembler cuts to.
    public init(
        budget: ContextBudget,
        store: any ToolResultStore = InMemoryToolResultStore.shared
    ) {
        self.init(maxTokens: budget.toolResultTokenLimit, store: store)
    }

    // MARK: Public

    /// Results pass through whole. Use to opt out where a policy would
    /// otherwise be derived.
    public static let unbounded = ToolResultPolicy(maxTokens: .max)

    public let maxTokens: Int
    public let store: any ToolResultStore
    public let tokenCounter: any TokenCounter

    /// The text the model should read for `text`.
    ///
    /// Returns `text` unchanged when it fits. Otherwise saves it to the
    /// store and returns a digest within `maxTokens`.
    ///
    /// - Parameters:
    ///   - toolName: Named in the digest's header.
    ///   - readerAvailable: Whether the model can call
    ///     `ReadToolResultTool` this turn; the footer only offers what
    ///     the model can actually do.
    public func bound(_ text: String, toolName: String, readerAvailable: Bool) async -> String {
        guard self.maxTokens < .max, self.tokenCounter.count(text: text) > self.maxTokens else {
            return text
        }
        let readable = ToolResultDigest.readable(text)
        let id = ToolResultDigest.reference(for: readable)
        await self.store.save(readable, id: id)
        return ToolResultDigest.make(
            readable,
            id: id,
            toolName: toolName,
            limit: self.maxTokens,
            readerAvailable: readerAvailable,
            tokenCounter: self.tokenCounter
        )
    }
}

// MARK: - ToolResultStore

/// Keeps whole tool results that were digested, by reference.
public protocol ToolResultStore: Sendable {
    func save(_ text: String, id: String) async
    func text(id: String) async -> String?
}

// MARK: - InMemoryToolResultStore

/// A bounded in-memory `ToolResultStore`. When over capacity it forgets
/// the results saved longest ago; a digest whose original is gone says
/// so when read, and the model can call the tool again.
public actor InMemoryToolResultStore: ToolResultStore {
    // MARK: Lifecycle

    /// - Parameter capacityCharacters: Total characters kept. The
    ///   default, four million, is about 8 MB: a few dozen large
    ///   results, small next to a phone's memory and an on-device model.
    public init(capacityCharacters: Int = 4_000_000) {
        self.capacity = max(0, capacityCharacters)
    }

    // MARK: Public

    /// The store policies use unless given another.
    public static let shared = InMemoryToolResultStore()

    public func save(_ text: String, id: String) {
        guard self.texts[id] == nil else {
            // Same id means same content; refresh its age.
            self.order.removeAll { $0 == id }
            self.order.append(id)
            return
        }
        self.texts[id] = text
        self.order.append(id)
        self.used += text.count
        while self.used > self.capacity, self.order.count > 1 {
            let oldest = self.order.removeFirst()
            self.used -= self.texts.removeValue(forKey: oldest)?.count ?? 0
        }
    }

    public func text(id: String) -> String? {
        self.texts[id]
    }

    // MARK: Private

    private let capacity: Int
    private var texts: [String: String] = [:]
    private var order: [String] = []
    private var used = 0
}

// MARK: - ToolResultDigest

/// Builds the text the model reads in place of a large result.
enum ToolResultDigest {
    // MARK: Internal

    /// What stands in for a result there is no room to show: which
    /// tool returned it, and how to get it back (the saved reference
    /// when the result is a digest that offers the reader, otherwise
    /// calling the tool again). Keeps the call id, so the result still
    /// answers its call.
    static func leftOutNote(for result: Message, toolName: String?) -> Message {
        let name = toolName ?? "the tool"
        var text = "(\(name)'s result left out to fit the window"
        if let reference = Self.readerReference(in: result.textContent) {
            text += "; it is saved as \(reference): read it with \(ReadToolResultTool.name) if the answer needs it.)"
        } else {
            text += ". Call \(name) again if the answer needs it.)"
        }
        return .tool(callId: result.toolCallId ?? "", text: text, metadata: result.metadata)
    }

    /// The saved reference a digest offers the reader, if it offers one.
    static func readerReference(in text: String) -> String? {
        guard let start = text.range(of: "call \(ReadToolResultTool.name) with id \"") else {
            return nil
        }
        let rest = text[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else {
            return nil
        }
        return String(rest[..<end])
    }

    /// The result as a person would read it: a JSON string's contents
    /// rather than its escaped literal, so logs keep their lines and an
    /// offset into the stored copy means the same thing as an offset
    /// into what the model was shown.
    static func readable(_ text: String) -> String {
        guard text.first == "\"",
              let data = text.data(using: .utf8),
              case let .string(inner)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return text
        }
        return inner
    }

    /// A stable reference for `text`: the same content always gets the
    /// same id, so the agent and a provider that digest one result
    /// independently name it the same way.
    static func reference(for text: String) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return "result-" + String(hash, radix: 16)
    }

    static func make(
        _ text: String,
        id: String,
        toolName: String,
        limit: Int,
        readerAvailable: Bool,
        tokenCounter: any TokenCounter
    ) -> String {
        let total = text.count
        let shape = Self.shape(of: text)
        let header = "[\(toolName) returned \(Self.grouped(total)) characters\(shape). "
            + "Only the start is shown here.]\n"

        func footer(shown: Int) -> String {
            let range = "Showing characters 0–\(Self.grouped(shown)) of \(Self.grouped(total))."
            if readerAvailable {
                return "\n[\(range) The full result is saved as \(id). "
                    + "To read on, call \(ReadToolResultTool.name) with id \"\(id)\" and offset \(shown); "
                    + "to search it, pass find.]"
            }
            return "\n[\(range) The rest is not shown. If the answer needs it, say so, "
                + "or call the tool again with a narrower request.]"
        }

        // The footer's length barely depends on `shown`; price it at the
        // widest value so the search below never overshoots.
        let frame = tokenCounter.count(text: header) + tokenCounter.count(text: footer(shown: total))
        let room = limit - frame
        guard room > 0 else {
            return header + footer(shown: 0)
        }
        let characters = Array(text)
        var low = 0
        var high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if tokenCounter.count(text: String(characters[0..<middle])) <= room {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return header + String(characters[0..<low]) + footer(shown: low)
    }

    /// `digest`, a digest `make` built, cut to about `limit` tokens: the
    /// header and footer stay, the opening gets shorter, and the footer's
    /// range and offset follow it, so reading on starts where the
    /// shorter opening stops. `nil` when `digest` isn't one.
    static func shrink(_ digest: String, to limit: Int, tokenCounter: any TokenCounter) -> String? {
        guard digest.hasPrefix("["),
              let headerEnd = digest.range(of: " Only the start is shown here.]\n"),
              let footerStart = digest.range(of: "\n[Showing characters 0–", options: .backwards),
              headerEnd.upperBound <= footerStart.lowerBound else {
            return nil
        }
        let header = String(digest[..<headerEnd.upperBound])
        let opening = Array(digest[headerEnd.upperBound..<footerStart.lowerBound])
        let footerText = String(digest[footerStart.lowerBound...])
        let shownText = Self.grouped(opening.count)
        func footer(shown: Int) -> String {
            footerText
                .replacingOccurrences(of: "0–\(shownText) of", with: "0–\(Self.grouped(shown)) of")
                .replacingOccurrences(of: "offset \(opening.count);", with: "offset \(shown);")
        }
        let frame = tokenCounter.count(text: header) + tokenCounter.count(text: footer(shown: opening.count))
        let room = limit - frame
        guard room > 0 else {
            return header + footer(shown: 0)
        }
        var low = 0
        var high = opening.count
        while low < high {
            let middle = (low + high + 1) / 2
            if tokenCounter.count(text: String(opening[0..<middle])) <= room {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return header + String(opening[0..<low]) + footer(shown: low)
    }

    // MARK: Private

    /// ", a JSON array of 3,000 items with keys a, b, c" and the like;
    /// empty for text that isn't JSON.
    private static func shape(of text: String) -> String {
        guard let first = text.first, first == "[" || first == "{",
              let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            let lines = text.reduce(into: 1) { count, character in
                if character == "\n" {
                    count += 1
                }
            }
            return lines > 1 ? " in \(Self.grouped(lines)) lines" : ""
        }
        switch value {
        case let .array(items):
            var description = ", a JSON array of \(Self.grouped(items.count)) items"
            if case let .object(fields)? = items.first {
                description += " with keys " + Self.keys(fields)
            }
            return description
        case let .object(fields):
            return ", a JSON object with keys " + Self.keys(fields)
        default:
            return ""
        }
    }

    private static func keys(_ fields: [String: JSONValue]) -> String {
        let names = fields.keys.sorted()
        let listed = names.prefix(8).joined(separator: ", ")
        return names.count > 8 ? listed + " and \(names.count - 8) more" : listed
    }

    private static func grouped(_ value: Int) -> String {
        let digits = String(value)
        var out = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index).isMultiple(of: 3) {
                out.append(",")
            }
            out.append(character)
        }
        return out
    }
}
