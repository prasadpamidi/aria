import Foundation

// MARK: - AssembledContext

/// The finished request: exactly what goes to the provider, plus an
/// account of how the budget was spent.
public struct AssembledContext: Sendable {
    // MARK: Lifecycle

    public init(
        messages: [Message],
        tools: [AnyTool],
        allocation: ContextAllocation
    ) {
        self.messages = messages
        self.tools = tools
        self.allocation = allocation
    }

    // MARK: Public

    /// Final message list, system prompt already prepended.
    public let messages: [Message]

    /// Tools that survived selection, still executable.
    public let tools: [AnyTool]

    /// What this cost. Surface it in diagnostics.
    public let allocation: ContextAllocation
}

// MARK: - ContextAssembler

/// Decides what fits in a single provider call.
///
/// Placement is the whole point. Middleware runs before
/// `AgentStep` prepends the system prompt, and tool definitions never
/// enter `AgentState` at all — they travel to the provider separately
/// and are serialized by its chat template. Any component that runs
/// earlier is therefore structurally unable to see most of the request
/// it claims to bound. The assembler runs where all three converge.
public protocol ContextAssembler: Sendable {
    func assemble(
        systemPrompt: String?,
        tools: [AnyTool],
        state: AgentState,
        budget: ContextBudget
    ) async -> AssembledContext
}

// MARK: - DefaultContextAssembler

/// Allocates in priority order: instructions, tools, then history
/// newest-first.
///
/// Instructions are never trimmed — a partial system prompt changes the
/// agent's behaviour in ways that are far worse than a short history.
/// History is trimmed instead, oldest first, because recency dominates
/// relevance in conversation.
public struct DefaultContextAssembler: ContextAssembler {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - selector: Ranks tools per turn. Only consulted when
    ///     `budget.maxTools` is set; an unbounded budget sends
    ///     everything and skips ranking entirely.
    ///   - tokenCounter: Estimates cost.
    ///   - pinnedToolNames: Tools that bypass selection unconditionally.
    ///
    ///     Some tools are gateways rather than capabilities — a
    ///     `load_skill` that fetches instructions on demand is
    ///     self-defeating to rank away, because the query that needs it
    ///     rarely resembles its description.
    ///   - ranksToolsThatFit: Rank tools on every turn, even when all of
    ///     them fit. Off by default: everything that fits is sent. On,
    ///     with `unrankedFillLimit: 0`, a turn that matches no tool gets
    ///     only the pinned and already-called ones (E1).
    ///   - workingSetTurns: How many turns a tool the model called stays
    ///     offered while ranking runs (T1). `0` ranks on the latest
    ///     message alone, as before.
    ///   - onAllocation: Called with the breakdown after each assembly.
    ///
    ///     Without this the accounting is computed and discarded, which
    ///     leaves the cost of a turn as invisible as it was before any
    ///     of this existed — a consumer can enforce a budget but not
    ///     show anyone what it spent. Delivered as a callback rather
    ///     than an `AgentEvent` case because adding a case to a public
    ///     enum breaks exhaustive switches in shipped consumers.
    ///   - onAssembled: Receives the finished request — the exact
    ///     messages and tools handed to the provider.
    ///
    ///     Counts answer "how much"; only the text answers "what". The
    ///     system prompt the model actually reads is composed here, by
    ///     folding tool guidance into the caller's prompt, so no
    ///     consumer can reconstruct it from what it passed in. A
    ///     diagnostic UI that shows token totals but not the prompt
    ///     leaves the most common question — "what did the model
    ///     actually see?" — unanswerable.
    public init(
        selector: any ToolSelector = LexicalToolSelector(),
        tokenCounter: any TokenCounter = HeuristicTokenCounter(),
        pinnedToolNames: Set<String> = [],
        unrankedFillLimit: Int? = nil,
        ranksToolsThatFit: Bool = false,
        workingSetTurns: Int = 3,
        memoryMessagePrefix: String? = nil,
        onAllocation: (@Sendable (ContextAllocation) -> Void)? = nil,
        onAssembled: (@Sendable (AssembledContext) -> Void)? = nil
    ) {
        self.selector = selector
        self.tokenCounter = tokenCounter
        self.pinnedToolNames = pinnedToolNames
        self.unrankedFillLimit = unrankedFillLimit
        self.ranksToolsThatFit = ranksToolsThatFit
        self.workingSetTurns = max(0, workingSetTurns)
        self.memoryMessagePrefix = memoryMessagePrefix
        self.onAllocation = onAllocation
        self.onAssembled = onAssembled
    }

    // MARK: Public

    /// The fewest tokens a result in a crowded turn is cut to: a
    /// digest's header and footer (about 110 tokens priced at three
    /// characters a token) and a line of the result, so the model
    /// still knows what the tool returned and how to read the rest.
    public static let minimumResultShare = 160

    public func assemble(
        systemPrompt: String?,
        tools: [AnyTool],
        state: AgentState,
        budget: ContextBudget
    ) async -> AssembledContext {
        let selectedTools = await self.selectTools(
            from: tools,
            state: state,
            budget: budget
        )

        // Guidance rides with the tools that survived, so instructions
        // can never describe a tool the model wasn't given. Consumers
        // previously hand-wrote tool policy into the system prompt,
        // where it outlived the tool it described and — on small models
        // — got mistaken for content to reproduce.
        let prompt = Self.compose(
            systemPrompt: systemPrompt,
            guidanceFrom: selectedTools
        )

        // The request's fixed cost rides with the prompt (A1).
        let promptTokens = (prompt.map { self.tokenCounter.count(text: $0) } ?? 0) + self.tokenCounter.perRequestTokens
        let toolTokens = selectedTools.reduce(0) { $0 + self.tokenCounter.count(tool: $1.definition) }

        let remaining = max(0, budget.available - promptTokens - toolTokens)
        // Bound each result before windowing. Windowing can only drop
        // whole messages oldest-first and never drops the newest, so a
        // few very large recent results are beyond its reach entirely —
        // it trims the conversation down to nothing and still overflows.
        let (bounded, truncated) = self.boundToolResults(
            Self.strippingPastReasoning(from: state.messages),
            limit: budget.toolResultTokenLimit
        )
        let history = self.windowMessages(bounded, limit: remaining)

        var messages: [Message] = []
        if let prompt, !prompt.isEmpty {
            messages.append(.system(prompt))
        }
        messages.append(contentsOf: history.messages)

        let memoryTokens = self.memoryTokens(in: history.messages)
        let allocation = ContextAllocation(
            systemPromptTokens: promptTokens,
            toolTokens: toolTokens,
            memoryTokens: memoryTokens,
            historyTokens: max(0, history.tokens - memoryTokens),
            budgetAvailable: budget.available,
            toolsOffered: tools.count,
            toolsSelected: selectedTools.count,
            selectedToolNames: selectedTools.map(\.name),
            messagesDropped: history.dropped,
            memoriesDropped: 0,
            toolResultsTruncated: truncated,
            compactedToolNames: Self.compactedNames(selectedTools, from: tools)
        )
        self.onAllocation?(allocation)

        let assembled = AssembledContext(
            messages: messages,
            tools: selectedTools,
            allocation: allocation
        )
        self.onAssembled?(assembled)
        return assembled
    }

    // MARK: Internal

    /// The tools that share the most of a working-set tool's name, for
    /// each one, in registration order.
    ///
    /// Names are the only structure every tool surface has. MCP bridges
    /// prefix the server (`niora__log_weight`), aggregators add the app
    /// (`hub__gmail_search_messages`), and a server's own tools share a
    /// stem (`simplemcp__get_weather`, `simplemcp__get_forecast`). Names
    /// are compared by `_`-separated segments; a family needs at least
    /// two shared segments, so a lone `get_` doesn't make one.
    static func family(of working: [String], among names: [String]) -> [String] {
        let segments = { (name: String) in name.split(separator: "_", omittingEmptySubsequences: false) }
        var members: [String] = []
        for name in working {
            let own = segments(name)
            let shared = names.map { other -> Int in
                guard other != name else {
                    return 0
                }
                return zip(own, segments(other)).prefix { $0 == $1 }.count
            }
            guard let best = shared.max(), best >= 2 else {
                continue
            }
            for (index, other) in names.enumerated() where shared[index] == best && !members.contains(other) {
                members.append(other)
            }
        }
        return members.filter { !working.contains($0) }
    }

    /// Tools called in the `turns` user turns before the latest one,
    /// most recent first, each once.
    static func workingSet(in messages: [Message], turns: Int) -> [String] {
        guard turns > 0, let latest = messages.lastIndex(where: { $0.role == .user }) else {
            return []
        }
        var names: [String] = []
        var seen = 0
        for message in messages[..<latest].reversed() {
            if message.role == .user {
                seen += 1
                if seen >= turns {
                    break
                }
                continue
            }
            for call in message.toolCalls.reversed() where !names.contains(call.name) {
                names.append(call.name)
            }
        }
        return names
    }

    /// Water-filling: every cost gets an equal part of `limit`; what a
    /// smaller cost leaves is shared among the rest. No share drops
    /// below `floor`.
    static func shares(of costs: [Int], within limit: Int, floor: Int) -> [Int] {
        var shares = costs
        var open = Array(costs.indices)
        var left = limit
        while !open.isEmpty {
            let part = max(floor, left / open.count)
            let fitting = open.filter { costs[$0] <= part }
            if fitting.isEmpty {
                for index in open {
                    shares[index] = part
                }
                break
            }
            for index in fitting {
                shares[index] = costs[index]
                left -= costs[index]
            }
            open.removeAll { costs[$0] <= part }
        }
        return shares
    }

    // MARK: Private

    /// Outcome of trimming history to fit.
    private struct WindowedHistory {
        let messages: [Message]
        let dropped: Int
        let tokens: Int
    }

    /// Most working-set tools kept, so a busy task can't crowd out
    /// what this turn asks for.
    private static let workingSetLimit = 3

    /// This turn's own matches placed ahead of the working set.
    private static let currentLead = 2

    private let selector: any ToolSelector
    private let tokenCounter: any TokenCounter
    private let pinnedToolNames: Set<String>

    /// How many zero-scoring tools to send when ranking finds nothing.
    ///
    /// `nil` fills to the cap, which is right for a ranker that misses
    /// often: "nothing scored" then means "the ranker had nothing to
    /// say", and sending what fits is the only hedge available.
    ///
    /// It is wrong for a ranker that doesn't miss. Fused lexical +
    /// embedding measured 100% recall on the field corpus, so an empty
    /// ranking became evidence rather than noise — and overriding it
    /// has a cost. Told "I live in Dublin, CA", a model was handed
    /// `http_request`, `base64_codec`, `start_fast` and `log_water`,
    /// none of which relate to anything, and answered by inventing a
    /// call to a weather API. Two further turns were spent apologising
    /// for the weather.
    ///
    /// A model with no tools says it cannot help. A model with six
    /// irrelevant ones uses one.
    private let unrankedFillLimit: Int?
    private let ranksToolsThatFit: Bool

    /// How many turns back a called tool stays in the working set (see
    /// `rankWithWorkingSet`). `0` ranks on the latest message alone.
    private let workingSetTurns: Int

    /// Identifies the recalled-memory block so its cost is reported as
    /// memory rather than history.
    ///
    /// `memoryTokens` was hardcoded to zero while `RAGMiddleware`
    /// injected a system message that landed in the history total. The
    /// breakdown therefore said memory cost nothing, on every turn,
    /// which is worse than omitting it — a diagnostic that reports a
    /// confident zero stops anyone looking.
    private let memoryMessagePrefix: String?
    private let onAllocation: (@Sendable (ContextAllocation) -> Void)?
    private let onAssembled: (@Sendable (AssembledContext) -> Void)?

    /// Compose the system prompt with guidance from surviving tools.
    private static func compose(
        systemPrompt: String?,
        guidanceFrom tools: [AnyTool]
    ) -> String? {
        let guidance = tools.compactMap { tool -> String? in
            guard let text = tool.definition.promptGuidance, !text.isEmpty else {
                return nil
            }
            return "- \(tool.definition.name): \(text)"
        }
        guard !guidance.isEmpty else {
            return systemPrompt
        }

        let block = (["## Tool guidance"] + guidance).joined(separator: "\n")
        guard let systemPrompt, !systemPrompt.isEmpty else {
            return block
        }
        return "\(systemPrompt)\n\n\(block)"
    }

    /// Tool names this run has already invoked.
    ///
    /// A tool selected on one step must remain present on the next, or
    /// the result it produced becomes unresolvable and the model is
    /// left reading a reply to a call it can no longer see. Ranking is
    /// per-turn; availability has to be per-run.
    /// Scoped to the current turn, which is what "per-run" meant.
    ///
    /// This used to scan the whole thread, so a tool called once was
    /// pinned for the rest of the conversation — and pinned tools lead
    /// the ranking, ahead of anything merely relevant. In the field a
    /// hydration lookup on turn one made `get_hydration_today` the
    /// first tool offered for "What about fasting status?" two turns
    /// later, and it held one of six slots on every turn after.
    ///
    /// A result only needs its tool present while that result is still
    /// being reasoned about, which ends when the user speaks again.
    /// After that the tool is a candidate like any other.
    private static func invokedToolNames(in messages: [Message]) -> Set<String> {
        let turnStart = messages.lastIndex { $0.role == .user }.map { $0 + 1 } ?? 0
        var names: Set<String> = []
        for message in messages[turnStart...] {
            for call in message.toolCalls {
                names.insert(call.name)
            }
        }
        return names
    }

    /// Tools whose definition the assembler swapped for a card.
    private static func compactedNames(_ selected: [AnyTool], from offered: [AnyTool]) -> [String] {
        let original = Dictionary(offered.map { ($0.name, $0.definition) }, uniquingKeysWith: { first, _ in first })
        return selected.filter { original[$0.name] != $0.definition }.map(\.name)
    }

    /// The user message before the latest one.
    private static func previousUserText(in messages: [Message]) -> String {
        guard let latest = messages.lastIndex(where: { $0.role == .user }) else {
            return ""
        }
        return messages[..<latest].last { $0.role == .user }?.textContent ?? ""
    }

    /// Latest user text, used as the ranking query.
    private static func latestUserText(in messages: [Message]) -> String {
        messages.last { $0.role == .user }?.textContent ?? ""
    }

    /// Drop reasoning blocks from earlier turns.
    ///
    /// A thinking model's `<think>…</think>` is working-out for the
    /// turn that produced it, and chat templates discard it on the next
    /// one — LFM2's strips every assistant block but the last unless
    /// `keep_past_thinking` is set. Counting it anyway is worse than
    /// wasteful: history is budgeted against it, so real messages get
    /// dropped to make room for text the template then throws away.
    ///
    /// Observed on LFM2.5 Thinking: 1,980 tokens of history and four
    /// messages dropped, on a conversation of five short exchanges.
    ///
    /// The current turn keeps its reasoning — the model is still
    /// working inside it, and a step that loses its own scratchpad
    /// starts over.
    private static func strippingPastReasoning(from messages: [Message]) -> [Message] {
        let turnStart = messages.lastIndex { $0.role == .user } ?? messages.count
        return messages.enumerated().map { index, message in
            guard index < turnStart, message.role == .assistant else {
                return message
            }
            let stripped = Self.withoutReasoning(message.textContent)
            guard stripped != message.textContent else {
                return message
            }
            return .assistant(stripped, toolCalls: message.toolCalls)
        }
    }

    /// Remove `<think>…</think>` spans, keeping everything outside them.
    ///
    /// Tolerates an unterminated opener: a stream cut mid-thought would
    /// otherwise leave the whole remainder of the message in place,
    /// which is exactly the oversized case this exists to prevent.
    private static func withoutReasoning(_ text: String) -> String {
        guard text.contains("<think>") else {
            return text
        }
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "<think>") {
            out += rest[rest.startIndex..<open.lowerBound]
            guard let close = rest.range(of: "</think>", range: open.upperBound..<rest.endIndex) else {
                rest = rest[rest.endIndex...]
                break
            }
            rest = rest[close.upperBound...]
        }
        out += rest
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cost of the recalled-memory block, if the caller named it.
    private func memoryTokens(in messages: [Message]) -> Int {
        guard let prefix = memoryMessagePrefix else {
            return 0
        }
        return messages
            .filter { $0.role == .system && $0.textContent.hasPrefix(prefix) }
            .reduce(0) { $0 + self.tokenCounter.count(message: $1) }
    }

    /// Candidates ranked for this turn, with the task's working set
    /// kept (T1, T5).
    ///
    /// Ranking on the latest message alone treats every turn as a new
    /// task. "And tomorrow?" names no tool, so after "What's the weather
    /// in Tokyo?" it was offered nothing, and the model could only
    /// guess or refuse. Across a 200-tool server, 6 of 24 follow-ups
    /// lost the tool their task was using, and consecutive turns of one
    /// task shared 2% of their offered tools.
    ///
    /// The working set is the tools the model called in the last
    /// `workingSetTurns` turns before this one, most recent first, at
    /// most `Self.workingSetLimit`. The selection is built in this
    /// order, up to `room`:
    ///
    /// A turn is a follow-up when this turn's matches include a tool
    /// of the task (the working set or its family), or when nothing
    /// matched at all. Anything else may start a new task: it gets the
    /// plain ranking, less the room the working set takes after it,
    /// and the working set's family only if room is left after that.
    /// A follow-up's selection is, in order:
    ///
    /// 1. This turn's two best matches.
    /// 2. The working set.
    /// 3. The working set's family (tools named like them, see
    ///    `family(of:among:)`), ranked on this message and the previous
    ///    one. That is how "And tomorrow?" reaches
    ///    `simplemcp__get_forecast`, which the task never called, and
    ///    how "Archive that one" in a Gmail task reaches Gmail's archive
    ///    tool rather than every app's.
    /// 4. The rest of this turn's matches, then the rest of the family.
    ///
    /// The working set decays: a tool not called for `workingSetTurns`
    /// turns leaves it. That is the difference from the thread-wide
    /// pinning this assembler used to do, where one hydration lookup
    /// held a slot, ahead of better matches, for the rest of the chat.
    private func rankWithWorkingSet(
        _ candidates: [AnyTool],
        messages: [Message],
        room: Int
    ) async -> [AnyTool] {
        let byName = Dictionary(candidates.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let definitions = candidates.map(\.definition)
        let query = Self.latestUserText(in: messages)
        let current = await self.selector.select(from: definitions, query: query, limit: room).map(\.name)
        let working = Self.workingSet(in: messages, turns: self.workingSetTurns)
            .filter { byName[$0] != nil }
            .prefix(Self.workingSetLimit)
        guard !working.isEmpty else {
            return current.compactMap { byName[$0] }
        }

        var names: [String] = []
        func add(_ name: String) {
            if names.count < room, !names.contains(name) {
                names.append(name)
            }
        }
        let family = Self.family(of: Array(working), among: candidates.map(\.name))
        // A message whose matches have nothing to do with the task
        // starts a new one: it gets the plain ranking, and the working
        // set only what room is left.
        let task = Set(working).union(family)
        guard current.isEmpty || current.contains(where: task.contains) else {
            current.prefix(max(0, room - working.count)).forEach(add)
            working.forEach(add)
            current.forEach(add)
            family.forEach(add)
            return names.compactMap { byName[$0] }
        }
        current.prefix(Self.currentLead).forEach(add)
        working.forEach(add)
        // The working set's siblings, ranked on this message and the
        // one before it, since a follow-up often names only the verb.
        if names.count < room, !family.isEmpty {
            let context = query + " " + Self.previousUserText(in: messages)
            let siblings = definitions.filter { family.contains($0.name) }
            await self.selector.select(from: siblings, query: context, limit: room).map(\.name).forEach(add)
            current.forEach(add)
            family.forEach(add)
        }
        current.forEach(add)
        return names.compactMap { byName[$0] }
    }

    /// Selection, then fitted to the tool share.
    private func selectTools(
        from tools: [AnyTool],
        state: AgentState,
        budget: ContextBudget
    ) async -> [AnyTool] {
        let selected = await self.rankTools(from: tools, state: state, budget: budget)
        let required = self.pinnedToolNames.union(Self.invokedToolNames(in: state.messages))
        return self.fitToolShare(selected, required: required, ceiling: budget.toolTokenLimit)
    }

    /// Keep the tools within `ceiling` tokens (S15).
    ///
    /// Selection caps how many tools go, never what they cost, so six
    /// tools with paragraph descriptions and pasted schemas went out
    /// whole however far past the share they ran. Two steps, each
    /// lowest-ranked tool first so the likeliest tool keeps its full
    /// text longest:
    ///
    /// 1. Swap the definition for its `ToolCard`, when that is
    ///    cheaper. The tool is still offered and still callable.
    /// 2. Drop the tool. Required tools (pinned, or already called
    ///    this turn) are never dropped; a card is the most they lose.
    ///
    /// Before this, the only ceiling check was the early return for a
    /// surface that fit whole, and the unranked fill.
    private func fitToolShare(
        _ selected: [AnyTool],
        required: Set<String>,
        ceiling: Int
    ) -> [AnyTool] {
        let cost = { (tool: AnyTool) in self.tokenCounter.count(tool: tool.definition) }
        var tools = selected
        var spent = tools.reduce(0) { $0 + cost($1) }
        guard spent > ceiling else {
            return tools
        }
        for index in tools.indices.reversed() where spent > ceiling {
            let card = ToolCard.compact(tools[index].definition)
            let saving = cost(tools[index]) - self.tokenCounter.count(tool: card)
            guard saving > 0 else {
                continue
            }
            tools[index] = AnyTool(definition: card, invoke: tools[index].invoke)
            spent -= saving
        }
        while spent > ceiling, let index = tools.lastIndex(where: { !required.contains($0.name) }) {
            spent -= cost(tools[index])
            tools.remove(at: index)
        }
        return tools
    }

    private func rankTools(
        from tools: [AnyTool],
        state: AgentState,
        budget: ContextBudget
    ) async -> [AnyTool] {
        guard !tools.isEmpty else {
            return []
        }

        let maxTools = budget.maxTools ?? Int.max
        let ceiling = budget.toolTokenLimit

        // Nothing to relieve: everything fits under both limits, so
        // ranking could only remove tools the model might need.
        //
        // The share ceiling applies whether or not a count cap is set.
        // Gating it on `maxTools` meant an uncapped budget sent every
        // tool no matter how large the surface grew — the exact
        // pressure this mechanism exists to relieve, and precisely
        // where it was absent.
        let totalCost = tools.reduce(0) { $0 + self.tokenCounter.count(tool: $1.definition) }
        //
        // Unless the caller asked for relevance on every turn (E1). With
        // a handful of tools, everything fit, so every tool went out on
        // every turn: asked for the capital of Japan, the on-device model
        // fetched Wikipedia with `http_request`, got a network error and
        // said it couldn't find out. A caller that sends nothing when
        // nothing ranks (`unrankedFillLimit: 0`) wants that on small
        // surfaces too.
        if tools.count <= maxTools, totalCost <= ceiling, !self.ranksToolsThatFit {
            return tools
        }

        let required = self.pinnedToolNames
            .union(Self.invokedToolNames(in: state.messages))
        let requiredTools = tools.filter { required.contains($0.name) }
        let candidates = tools.filter { !required.contains($0.name) }

        // Required tools can legitimately exceed the cap. Correctness
        // beats the budget here: dropping a tool the run already called
        // breaks the conversation outright, while overshooting the cap
        // only costs tokens.
        let room = maxTools == Int.max ? candidates.count : max(0, maxTools - requiredTools.count)
        guard room > 0, !candidates.isEmpty else {
            return requiredTools
        }

        let ranked = await self.rankWithWorkingSet(candidates, messages: state.messages, room: room)
        var selected = requiredTools + ranked

        // Fill only when ranking had nothing to say.
        //
        // The selector returns matches above a score floor, so every
        // tool a fill adds scored *zero* against the query — it is
        // included on the strength of nothing at all. That is the right
        // hedge when ranking failed outright, and the wrong one when it
        // succeeded.
        //
        // This used to fill unconditionally, on the reasoning that a
        // tool costing nothing in spare budget could only help. The
        // field disproved it: "Check my fasting status" ranked the
        // fasting tool correctly, then filled eight more to the cap in
        // arbitrary array order, and the model opened the turn by
        // calling `remember_fact` on a question — six seconds of an
        // eleven-second time-to-first-token spent on a tool no
        // reasonable ranking would have offered.
        //
        // So spare budget is not free. Unrelated tools cost accuracy
        // and latency on a small model whether or not their tokens fit,
        // and a half-empty context window is only a problem if the tool
        // the user needed is the part that's missing.
        guard selected.count == requiredTools.count else {
            return selected
        }

        // Nothing scored. How much to read into that depends on the
        // ranker, so the caller decides — see `unrankedFillLimit`.
        let fillCeiling = self.unrankedFillLimit ?? maxTools
        guard fillCeiling > 0 else {
            return selected
        }
        var chosen = Set(selected.map(\.name))
        var spent = selected.reduce(0) { $0 + self.tokenCounter.count(tool: $1.definition) }

        var filled = 0
        for tool in candidates where !chosen.contains(tool.name) {
            guard selected.count < maxTools, filled < fillCeiling else {
                break
            }
            let cost = self.tokenCounter.count(tool: tool.definition)
            guard spent + cost <= ceiling else {
                continue
            }
            selected.append(tool)
            chosen.insert(tool.name)
            spent += cost
            filled += 1
        }

        return selected
    }

    /// Longest prefix of `text` that fits in `limit` tokens once the
    /// marker is included.
    ///
    /// Binary search over the counter rather than a characters-per-token
    /// assumption, so a counter backed by a real tokenizer stays correct
    /// where a ratio would not.
    private func truncate(_ text: String, to limit: Int) -> String? {
        let marker = "\n\n… [truncated to fit the context window]"
        let markerCost = self.tokenCounter.count(text: marker)
        let budget = limit - markerCost
        guard budget > 0 else {
            return marker
        }

        let characters = Array(text)
        var low = 0
        var high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if self.tokenCounter.count(text: String(characters[0..<middle])) <= budget {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return String(characters[0..<low]) + marker
    }

    /// Trim oldest history until it fits, preserving system messages.
    private func windowMessages(
        _ messages: [Message],
        limit: Int
    ) -> WindowedHistory {
        // Whole messages, not just their text: an assistant turn that
        // only requests a tool has no body and is not free.
        let cost = { (message: Message) in self.tokenCounter.count(message: message) }
        let total = messages.reduce(0) { $0 + cost($1) }
        guard total > limit else {
            return WindowedHistory(messages: messages, dropped: 0, tokens: total)
        }

        // Whole turns, oldest first, and within the newest turn whole
        // call-and-result pieces. Dropping message by message could
        // cut an assistant's call and keep its result, so the model
        // reads an answer to a question it has no record of asking.
        // System messages carry instructions and recalled context;
        // removing them changes behaviour rather than merely
        // shortening it, so they stay.
        let trimmed = ConversationTurns.trim(messages, cost: cost) { _, tokens in tokens <= limit }
        return WindowedHistory(
            messages: trimmed.messages,
            dropped: trimmed.dropped,
            tokens: trimmed.messages.reduce(0) { $0 + cost($1) }
        )
    }
}

// MARK: - Turn result shares

extension DefaultContextAssembler {
    /// Cap each tool result at `limit` tokens, and each turn's results
    /// at `limit` together, returning the bounded messages and how many
    /// were cut.
    ///
    /// Truncation is marked rather than silent. A model handed a
    /// fragment it believes is complete will answer confidently from
    /// half a document; one told the result was cut can say so, or call
    /// again more narrowly.
    ///
    /// The turn allowance (S13c): a result is digested to the share on
    /// its own, so a turn that fetched four results cost four shares,
    /// in its own answer and in every request after it. Now a turn's
    /// results split the share between them: each keeps what it costs
    /// up to an equal part, and what small results leave goes to the
    /// larger ones. A digest keeps its header and footer and loses
    /// opening; anything else is cut like an oversized result. When the
    /// turn fetched more results than the share holds at
    /// `minimumResultShare` each, the oldest become short notes that
    /// name the tool and the saved reference.
    private func boundToolResults(
        _ messages: [Message],
        limit: Int
    ) -> (messages: [Message], truncated: Int) {
        guard limit > 0 else {
            return (messages, 0)
        }
        var bounded = messages
        var truncated = 0
        var turn: [Int] = []
        func settle() {
            truncated += self.shareTurnResults(turn, of: &bounded, limit: limit)
            turn.removeAll()
        }
        for index in bounded.indices {
            let message = bounded[index]
            if message.role == .user {
                settle()
            }
            guard message.role == .tool else {
                continue
            }
            turn.append(index)
        }
        settle()
        return (bounded, truncated)
    }

    /// Fit the results at `indices` into `limit` tokens together; the
    /// number of results cut.
    func shareTurnResults(_ indices: [Int], of messages: inout [Message], limit: Int) -> Int {
        guard !indices.isEmpty else {
            return 0
        }
        let costs = indices.map { self.tokenCounter.count(text: messages[$0].textContent) }
        guard costs.reduce(0, +) > limit else {
            return 0
        }
        // More results than the share holds at the floor: the oldest
        // become notes (which tool, and the saved reference to read it
        // back), and the newest share what the notes leave.
        var shown = indices.count
        var notesCost = 0
        var cut = 0
        while shown > 1, notesCost + shown * Self.minimumResultShare > limit {
            shown -= 1
            let index = indices[indices.count - shown - 1]
            let note = ToolResultDigest.leftOutNote(
                for: messages[index],
                toolName: Self.toolName(calledBy: messages[index].toolCallId, in: messages, before: index)
            )
            notesCost += self.tokenCounter.count(text: note.textContent)
            messages[index] = note
            cut += 1
        }
        let kept = Array(indices.suffix(shown))
        let keptCosts = Array(costs.suffix(shown))
        let shares = Self.shares(of: keptCosts, within: max(0, limit - notesCost), floor: Self.minimumResultShare)
        for (position, index) in kept.enumerated() where keptCosts[position] > shares[position] {
            let message = messages[index]
            let text = message.textContent
            let shortened = ToolResultDigest.shrink(text, to: shares[position], tokenCounter: self.tokenCounter)
                ?? self.truncate(text, to: shares[position])
            guard let shortened else {
                continue
            }
            cut += 1
            messages[index] = .tool(callId: message.toolCallId ?? "", text: shortened, metadata: message.metadata)
        }
        return cut
    }

    /// The name of the tool whose call `callId` answers, from the
    /// nearest assistant message before `index` that made it.
    static func toolName(calledBy callId: String?, in messages: [Message], before index: Int) -> String? {
        guard let callId else {
            return nil
        }
        return messages[..<index].reversed().lazy
            .flatMap(\.toolCalls)
            .first { $0.id == callId }?.name
    }
}
