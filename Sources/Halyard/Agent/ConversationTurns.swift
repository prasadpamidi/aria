import Foundation

// MARK: - ConversationTurns

/// The pieces history trimming may remove without breaking what is
/// left.
///
/// Trimming one message at a time can cut an assistant's tool call
/// but keep the result that answers it. A request then carries a
/// result for a call it has no record of, and some models refuse it
/// outright: FoundationModels fails with "Unable to tokenize prompt"
/// on a request that goes system → tool → user. It can also leave a
/// request opening with a reply rather than with what the user said.
///
/// So trimming works on whole pieces instead:
///
/// - A **turn** starts at a user message and runs to the next one: the
///   question, every call and result, and the answer. Messages before
///   the first user message form a turn of their own.
/// - A **unit** is the smallest piece of a turn that stands alone: an
///   assistant message with the results that answer its calls, or any
///   other message by itself.
///
/// System messages belong to no turn. They stay where they are and are
/// never removed here.
enum ConversationTurns {
    // MARK: Internal

    /// Indices of the non-system messages, grouped into turns, oldest
    /// first.
    static func turns(in messages: [Message]) -> [[Int]] {
        var turns: [[Int]] = []
        for (index, message) in messages.enumerated() where message.role != .system {
            if message.role == .user || turns.isEmpty {
                turns.append([index])
            } else {
                turns[turns.count - 1].append(index)
            }
        }
        return turns
    }

    /// The indices of one turn grouped into units, oldest first.
    static func units(of turn: [Int], in messages: [Message]) -> [[Int]] {
        var units: [[Int]] = []
        var open: Set<String> = []
        for index in turn {
            let message = messages[index]
            if message.role == .tool, let id = message.toolCallId, open.contains(id), !units.isEmpty {
                units[units.count - 1].append(index)
                continue
            }
            units.append([index])
            open = Set(message.toolCalls.map(\.id))
        }
        return units
    }

    /// Index in `messages` where the turn holding `position` starts.
    ///
    /// `position` counts non-system messages only, so a caller that has
    /// already set its systems aside can find the turn boundary at or
    /// before a cut it worked out by count.
    static func turnStart(atOrBefore position: Int, in nonSystem: [Message]) -> Int {
        guard position > 0, position < nonSystem.count else {
            return max(0, min(position, nonSystem.count))
        }
        return nonSystem[...position].lastIndex { $0.role == .user } ?? 0
    }

    /// Removes the oldest whole turns until `fits` holds, then, if the
    /// newest turn alone still doesn't fit, shortens the call-and-result
    /// units between its opening message and its last unit.
    ///
    /// Never removes the newest turn's opening message or its last
    /// unit: the model needs the question and what it is answering
    /// now, even when they alone are over the limit.
    ///
    /// Within the newest turn, while it is in progress (it ends in a
    /// question or a tool result, as it always does when a step is
    /// about to run), the message count no longer applies (S12c): it
    /// caps history, and the turn in progress is not history yet. Removing its units lost results the model fetched
    /// moments ago, so it answered without them or fetched them again.
    /// Only tokens shorten it now, in two passes, oldest units first:
    /// first each unit's results are replaced by a short note that
    /// keeps the call (and a digest's saved reference, so the reader
    /// can fetch it back); only if the notes still don't fit are whole
    /// units removed.
    ///
    /// - Parameters:
    ///   - cost: Tokens one message costs.
    ///   - fits: Given how many non-system messages remain and what
    ///     every remaining message costs in total, systems included,
    ///     whether the list is short enough. While the newest turn is in
    ///     progress, the count leaves out the units between its question
    ///     and its last unit.
    /// - Returns: The kept messages, in their original order, and how
    ///   many were removed (a result replaced by a note is not).
    static func trim(
        _ messages: [Message],
        cost: (Message) -> Int,
        fits: (_ nonSystemCount: Int, _ tokens: Int) -> Bool
    ) -> (messages: [Message], dropped: Int) {
        var costs = messages.map(cost)
        var tokens = costs.reduce(0, +)
        var count = messages.count(where: { $0.role != .system })
        let turns = Self.turns(in: messages)
        // The units between the newest turn's question and its last
        // unit: the turn's work in progress, which the count leaves out.
        let middle: [[Int]] = turns.last.map { newest in
            // Keep the opening message when it is the question; a turn
            // with no question (replies before the first user message)
            // has nothing to protect but its last unit.
            let first = messages[newest[0]].role == .user ? 1 : 0
            return Array(Self.units(of: newest, in: messages).dropFirst(first).dropLast())
        } ?? []
        // A turn that ends in a reply is history; one that ends in a
        // question or a result is still being worked on.
        let answered = turns.last.map { newest in
            let last = messages[newest[newest.count - 1]]
            return last.role == .assistant && last.toolCalls.isEmpty
        } ?? true
        var inProgress = answered ? 0 : middle.reduce(0) { $0 + $1.count }
        func fitting() -> Bool {
            fits(count - inProgress, tokens)
        }
        guard !fitting() else {
            return (messages, 0)
        }

        var current = messages
        var removed: Set<Int> = []
        func remove(_ indices: [Int]) {
            for index in indices {
                removed.insert(index)
                tokens -= costs[index]
            }
            count -= indices.count
        }

        for turn in turns.dropLast() where !fitting() {
            remove(turn)
        }
        for unit in middle where !fitting() {
            for index in unit where current[index].role == .tool {
                let callId = current[index].toolCallId
                let name = unit.lazy.flatMap { current[$0].toolCalls }.first { $0.id == callId }?.name
                let note = ToolResultDigest.leftOutNote(for: current[index], toolName: name)
                tokens += cost(note) - costs[index]
                costs[index] = cost(note)
                current[index] = note
            }
        }
        for unit in middle where !fitting() {
            remove(unit)
            inProgress -= unit.count
        }
        return Self.kept(current, removing: removed)
    }

    // MARK: Private

    private static func kept(_ messages: [Message], removing removed: Set<Int>) -> (messages: [Message], dropped: Int) {
        let kept = messages.indices.filter { !removed.contains($0) }.map { messages[$0] }
        return (kept, removed.count)
    }
}
