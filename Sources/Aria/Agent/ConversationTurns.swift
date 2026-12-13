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
    /// newest turn alone still doesn't fit, the oldest units after its
    /// opening message.
    ///
    /// Never removes the newest turn's opening message or its last
    /// unit: the model needs the question and what it is answering
    /// now, even when they alone are over the limit.
    ///
    /// - Parameters:
    ///   - cost: Tokens one message costs.
    ///   - fits: Given how many non-system messages remain and what
    ///     every remaining message costs in total, systems included,
    ///     whether the list is short enough.
    /// - Returns: The kept messages, in their original order, and how
    ///   many were removed.
    static func trim(
        _ messages: [Message],
        cost: (Message) -> Int,
        fits: (_ nonSystemCount: Int, _ tokens: Int) -> Bool
    ) -> (messages: [Message], dropped: Int) {
        let costs = messages.map(cost)
        var tokens = costs.reduce(0, +)
        var count = messages.count(where: { $0.role != .system })
        guard !fits(count, tokens) else {
            return (messages, 0)
        }

        var removed: Set<Int> = []
        func remove(_ indices: [Int]) {
            for index in indices {
                removed.insert(index)
                tokens -= costs[index]
            }
            count -= indices.count
        }

        let turns = Self.turns(in: messages)
        for turn in turns.dropLast() where !fits(count, tokens) {
            remove(turn)
        }
        if !fits(count, tokens), let newest = turns.last {
            let units = Self.units(of: newest, in: messages)
            // Keep the opening message when it is the question; a turn
            // with no question (replies before the first user message)
            // has nothing to protect but its last unit.
            let first = messages[newest[0]].role == .user ? 1 : 0
            for unit in units.dropFirst(first).dropLast() where !fits(count, tokens) {
                remove(unit)
            }
        }

        let kept = messages.indices.filter { !removed.contains($0) }.map { messages[$0] }
        return (kept, removed.count)
    }
}
