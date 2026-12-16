import Foundation

// MARK: - ReadToolResultTool

/// Reads a tool result that `ToolResultPolicy` digested: the next page
/// from an offset, or the lines that contain some text.
///
/// The digest shows the start of a large result. Most questions are
/// answered there; the rest need a later page or one record in the
/// middle, and without this tool the model's only move is to call the
/// original tool again and get the same digest back. Register it next
/// to tools that can return large results; digests only offer it when
/// it is registered.
///
/// On FoundationModels, register `FoundationModelsToolResultReader`
/// from `HalyardApple` instead, which wraps the same reads in a
/// `@Generable` input.
public struct ReadToolResultTool: Tool {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - store: The store the policy saves to. Must be the same one,
    ///     or every reference reads as missing.
    ///   - pageTokens: Ceiling on one page.
    public init(
        store: any ToolResultStore = InMemoryToolResultStore.shared,
        pageTokens: Int = 600,
        tokenCounter: any TokenCounter = HeuristicTokenCounter(charactersPerTextToken: 3)
    ) {
        self.store = store
        self.pageTokens = max(1, pageTokens)
        self.tokenCounter = tokenCounter
    }

    // MARK: Public

    public struct Input: Codable, Sendable {
        // MARK: Lifecycle

        public init(id: String, offset: Int? = nil, find: String? = nil) {
            self.id = id
            self.offset = offset
            self.find = find
        }

        // MARK: Public

        public let id: String
        public let offset: Int?
        public let find: String?
    }

    public struct Output: Codable, Sendable, Equatable {
        // MARK: Lifecycle

        public init(id: String, totalCharacters: Int, offset: Int, nextOffset: Int?, text: String) {
            self.id = id
            self.totalCharacters = totalCharacters
            self.offset = offset
            self.nextOffset = nextOffset
            self.text = text
        }

        // MARK: Public

        public let id: String
        public let totalCharacters: Int
        /// Where this page starts, in characters.
        public let offset: Int
        /// Where the next page starts; `nil` at the end.
        public let nextOffset: Int?
        public let text: String
    }

    public static let name = "read_tool_result"
    public static let description = """
    Read more of a tool result that was too large to show whole. Pass the id from \
    the result's footer, and either offset to continue from there or find to get \
    the lines that contain some text.
    """

    public static var inputSchema: JSONSchema {
        .object(
            properties: [
                "id": .string(description: "The saved result's id, such as result-1a2b3c."),
                "offset": .integer(description: "Character to start reading from."),
                "find": .string(description: "Return only lines containing this text (case-insensitive)."),
            ],
            required: ["id"]
        )
    }

    /// One read, shared with the FoundationModels reader.
    public static func read(
        _ input: Input,
        store: any ToolResultStore,
        pageTokens: Int,
        tokenCounter: any TokenCounter
    ) async throws -> Output {
        guard let text = await store.text(id: input.id) else {
            throw ToolResultReadError.notFound(input.id)
        }
        let characters = Array(text)
        if let find = input.find?.trimmingCharacters(in: .whitespacesAndNewlines), !find.isEmpty {
            return Self.search(characters, for: find, id: input.id, pageTokens: pageTokens, counter: tokenCounter)
        }
        let start = min(max(0, input.offset ?? 0), characters.count)
        let end = Self.pageEnd(characters, from: start, pageTokens: pageTokens, counter: tokenCounter)
        return Output(
            id: input.id,
            totalCharacters: characters.count,
            offset: start,
            nextOffset: end < characters.count ? end : nil,
            text: String(characters[start..<end])
        )
    }

    public func call(_ input: Input, context _: ToolContext) async throws -> Output {
        try await Self.read(input, store: self.store, pageTokens: self.pageTokens, tokenCounter: self.tokenCounter)
    }

    // MARK: Private

    /// Most matches to list from one search.
    private static let maxMatches = 50

    private let store: any ToolResultStore
    private let pageTokens: Int
    private let tokenCounter: any TokenCounter

    /// Furthest end from `start` that fits the page.
    private static func pageEnd(
        _ characters: [Character],
        from start: Int,
        pageTokens: Int,
        counter: any TokenCounter
    ) -> Int {
        var low = start
        var high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if counter.count(text: String(characters[start..<middle])) <= pageTokens {
                low = middle
            } else {
                high = middle - 1
            }
        }
        // Always move forward, even when one character prices over.
        return max(low, min(start + 1, characters.count))
    }

    /// Lines containing `find`, each prefixed with its character offset
    /// so the model can read around one.
    private static func search(
        _ characters: [Character],
        for find: String,
        id: String,
        pageTokens: Int,
        counter: any TokenCounter
    ) -> Output {
        var lines: [String] = []
        var spent = 0
        var lineStart = 0
        var truncated = false
        for index in 0...characters.count where index == characters.count || characters[index] == "\n" {
            defer { lineStart = index + 1 }
            guard lineStart < index else {
                continue
            }
            let line = String(characters[lineStart..<index])
            guard line.localizedCaseInsensitiveContains(find) else {
                continue
            }
            let entry = "@\(lineStart): " + String(line.prefix(400))
            let cost = counter.count(text: entry) + 1
            guard lines.count < Self.maxMatches, spent + cost <= pageTokens else {
                truncated = true
                break
            }
            lines.append(entry)
            spent += cost
        }
        var text = lines.isEmpty ? "No line contains \"\(find)\"." : lines.joined(separator: "\n")
        if truncated {
            text += "\n… more matches not shown; search for something narrower."
        }
        return Output(id: id, totalCharacters: characters.count, offset: 0, nextOffset: nil, text: text)
    }
}

// MARK: - ToolResultReadError

public enum ToolResultReadError: Error, Sendable, CustomStringConvertible {
    case notFound(String)

    // MARK: Public

    public var description: String {
        switch self {
        case let .notFound(id):
            "No saved result \"\(id)\". It may have been cleared; call the original tool again."
        }
    }
}
