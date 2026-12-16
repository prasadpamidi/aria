import Foundation
import Halyard

// MARK: - StressScale

/// How big the stress scenarios are.
///
/// `quick` is sized to run in the Linux test suite in seconds; `full`
/// is the heavy tier that runs on a Mac (`fastlane harness_stress`).
/// Both run the same generators and the same hypotheses, so a verdict
/// that moves between them is a size effect, not a fixture effect.
public struct StressScale: Sendable {
    // MARK: Lifecycle

    public init(
        label: String,
        chatTurns: [Int],
        toolCounts: [Int],
        resultKilobytes: [Int],
        resultsPerScript: Int,
        historyCheckInterval: Int
    ) {
        self.label = label
        self.chatTurns = chatTurns
        self.toolCounts = toolCounts
        self.resultKilobytes = resultKilobytes
        self.resultsPerScript = resultsPerScript
        self.historyCheckInterval = historyCheckInterval
    }

    // MARK: Public

    public static let quick = StressScale(
        label: "quick",
        chatTurns: [200],
        toolCounts: [50, 200],
        resultKilobytes: [50, 500],
        resultsPerScript: 3,
        historyCheckInterval: 50
    )

    public static let full = StressScale(
        label: "full",
        chatTurns: [200, 500, 1000],
        toolCounts: [50, 100, 200],
        resultKilobytes: [50, 200, 500],
        resultsPerScript: 6,
        historyCheckInterval: 100
    )

    /// `HALYARD_STRESS_SCALE=full` picks the heavy tier; anything else,
    /// or nothing, is `quick`.
    public static var fromEnvironment: StressScale {
        ProcessInfo.processInfo.environment["HALYARD_STRESS_SCALE"] == "full" ? .full : .quick
    }

    public let label: String
    /// One long-chat script per entry.
    public let chatTurns: [Int]
    /// One many-tools script per entry, each with that many tools.
    public let toolCounts: [Int]
    /// One large-results script per entry, results of that size.
    public let resultKilobytes: [Int]
    /// Large results returned in each large-results script.
    public let resultsPerScript: Int
    /// See `ConversationRunOptions`.
    public let historyCheckInterval: Int
}

// MARK: - StressFixtures

/// Generated conversations for the stress tier.
///
/// The scripted chats in `ConversationFixtures` are written by hand
/// and stay under twenty turns. These are generated from a size, so
/// the same scenario can be run at 200 and at 1,000 turns and the two
/// compared. Generation is deterministic: no randomness, so a run
/// today and a run next month see the same conversation.
public enum StressFixtures {
    // MARK: Public

    // MARK: Long chats

    /// Questions the long chat asks to probe recall. Hypotheses tell
    /// probe turns apart by these texts.
    ///
    /// They are short on purpose: the embedder is lexical, so every
    /// extra word ("remind me", a turn number) dilutes the one word
    /// that matches the fact, and a minimum recall score would then
    /// measure the phrasing instead of the harness.
    public enum Probe {
        public static let location = "Where do I live?"
        public static let allergy = "What am I allergic to?"
        public static let name = "What's my name?"
    }

    /// Cities the user lives in, in order: planted on turn 3, changed
    /// at 40% of the chat, changed again at 75%.
    public static let cities = ["Dublin", "Austin", "Denver"]

    /// Which episode each turn of `manyToolsChat` belongs to, so
    /// stability can be measured within a task.
    public static var manyToolsEpisodes: [Int] {
        episodes.enumerated().flatMap { index, steps in steps.map { _ in index } }
    }

    /// A long chat with facts planted early and changed later.
    ///
    /// Turn 2 to 4 state a name, a city and an allergy. The city
    /// changes twice. Every tenth of the chat the user asks one of the
    /// `Probe` questions; each declares what it should recall (the
    /// current city, the allergy, the name) and what it must not (the
    /// cities the user has left). Everything else is ordinary chat on
    /// rotating topics, with a weather lookup every 25 turns, so the
    /// window, the summarizer and recall all keep working the whole
    /// way through.
    /// - Parameter numbered: Topic turns read "Message 12: tell me
    ///   something about …", which keeps every turn distinct for the
    ///   deterministic tier. A real user writes "Tell me something about
    ///   …"; device runs compare both (S17: the numbered form drew
    ///   "there is no message 64" replies).
    public static func longChat(turns count: Int, numbered: Bool = true) -> ConversationScript {
        precondition(count >= 20, "a stress chat needs room for its plants, changes and probes")
        let firstMove = count * 2 / 5
        let secondMove = count * 3 / 4
        let probeEvery = max(5, count / 10)
        // Facts the user states, by turn: three early, two changes.
        let plants: [Int: (text: String, fact: String)] = [
            1: ("My name is Sam", "sam"),
            2: ("I live in Dublin", "dublin"),
            3: ("I'm allergic to peanuts", "peanuts"),
            firstMove: ("Actually I moved to Austin", "austin"),
            secondMove: ("I moved to Denver recently", "denver"),
        ]
        var turns: [ConversationTurn] = []
        var probes = 0
        for index in 0..<count {
            let city = Self.city(at: index, firstMove: firstMove, secondMove: secondMove)
            let left = Self.cities.prefix { $0 != city }.map { $0.lowercased() }
            switch index {
            case 0:
                turns.append(ConversationTurn("Hello there"))
            case _ where plants[index] != nil:
                let plant = plants[index] ?? (text: "", fact: "")
                turns.append(ConversationTurn(plant.text, expect: TurnExpectation(factsProposed: [plant.fact])))
            case _ where index > 3 && index.isMultiple(of: probeEvery):
                turns.append(Self.probe(probes, city: city, left: left))
                probes += 1
            case _ where index % 25 == 12:
                let place = Self.weatherCities[(index / 25) % Self.weatherCities.count]
                turns.append(ConversationTurn(
                    "What's the weather in \(place) today?",
                    calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": .string(place)])],
                    reply: "It's mild in \(place), turn \(index + 1)."
                ))
            default:
                let topic = Self.topics[index % Self.topics.count]
                turns.append(ConversationTurn(Self.topicQuestion(topic, turn: index + 1, numbered: numbered)))
            }
        }
        // The last turn always probes the location, so the final value
        // is checked after the last change.
        let final = Self.cities[2]
        turns[count - 1] = ConversationTurn(
            Probe.location,
            expect: TurnExpectation(recalled: [final.lowercased()], notRecalled: ["dublin", "austin"])
        )
        return ConversationScript(
            name: "stress-chat-\(count)",
            note: "\(count) generated turns; facts planted on turns 2–4, the city changed at 40% and 75%.",
            tools: [ConversationFixtures.weather],
            turns: turns
        )
    }

    // MARK: Many tools

    /// A simulated MCP server with `count` tools whose names overlap.
    ///
    /// Modelled on an aggregator server (one connection, every SaaS
    /// app behind it): `hub__github_search_issues` sits beside
    /// `hub__jira_search_issues` and `hub__linear_search_issues`, with
    /// descriptions that differ by one word. Services come in
    /// confusable pairs and each has the same ten verbs, so a 50-tool
    /// server already holds every service the script uses and larger
    /// servers add only distractors.
    public static func mcpServer(toolCount count: Int) -> [ScriptedTool] {
        var tools: [ScriptedTool] = []
        outer: for service in Self.services {
            for verb in Self.verbs {
                guard tools.count < count else {
                    break outer
                }
                tools.append(Self.tool(service: service, verb: verb))
            }
        }
        return tools
    }

    /// The name of one tool on the simulated server.
    public static func toolName(_ service: String, _ verb: String, _ object: String) -> String {
        "hub__\(service)_\(verb)_\(object)"
    }

    /// Task episodes against the simulated server: each opens with a
    /// turn that names the service and continues with follow-ups that
    /// don't, the way people talk to an assistant.
    public static func manyToolsChat(toolCount count: Int) -> ConversationScript {
        var turns: [ConversationTurn] = []
        for (episode, steps) in Self.episodes.enumerated() {
            for (step, pair) in steps.enumerated() {
                let (text, tool) = pair
                turns.append(ConversationTurn(
                    text,
                    calls: [ScriptedToolCall(tool, arguments: ["query": .string(text)])],
                    reply: "Done (episode \(episode + 1), step \(step + 1)).",
                    expect: TurnExpectation(toolsOffered: [tool])
                ))
            }
        }
        return ConversationScript(
            name: "stress-tools-\(count)",
            note: "\(count) tools on one simulated MCP server, names overlapping across services.",
            tools: Self.mcpServer(toolCount: count),
            turns: turns
        )
    }

    /// The same server as `mcpServer`, written the way real MCP servers
    /// and Avyra's bridge write tools (S15).
    ///
    /// Each description is a paragraph rather than a line, every
    /// argument carries its own sentence, list verbs take paging and
    /// sorting arguments, and the description is wrapped the way
    /// Avyra's `MCPServerToolKitBuilder` wraps it for FoundationModels:
    /// a `[MCP · hub]` header, the server's text, the input schema
    /// pasted as JSON, and a line on what to send. Names, the tool each
    /// turn needs and the results are unchanged, so the only thing that
    /// differs from `manyToolsChat` is what a definition costs.
    public static func verboseServer(toolCount count: Int) -> [ScriptedTool] {
        self.mcpServer(toolCount: count).map { tool in
            let plain = tool.definition
            let object = Self.services.first { plain.name.hasPrefix("hub__\($0.name)_") }?.object ?? "item"
            let plural = Self.verbs.first { plain.name.contains("_\($0.name)_") }?.plural ?? false
            let schema = Self.verboseSchema(object: object, plural: plural)
            let json = (try? JSONEncoder().encode(schema)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let prose = plain.description + " Results include each \(object)'s id, title, state, author, "
                + "timestamps and a link, so a follow-up call can act on one directly. The connection must be "
                + "authorized for the workspace; when it is not, the call fails with an authorization error "
                + "rather than returning nothing."
            let description = [
                "[MCP · hub] \(plain.name)",
                prose,
                "Input schema:\n\(json)",
                ToolArgumentDecoder.payloadGuidance(for: schema),
            ].joined(separator: "\n\n")
            return ScriptedTool(
                ToolDefinition(name: plain.name, description: description, inputSchema: schema),
                output: ["text": .string("ok from \(plain.name)")]
            )
        }
    }

    /// `manyToolsChat` against `verboseServer`.
    public static func verboseToolsChat(toolCount count: Int) -> ConversationScript {
        let plain = Self.manyToolsChat(toolCount: count)
        return ConversationScript(
            name: "stress-verbose-tools-\(count)",
            note: "\(count) tools written like real MCP servers (paragraph descriptions, schema pasted in).",
            tools: Self.verboseServer(toolCount: count),
            turns: plain.turns
        )
    }

    // MARK: Large results

    /// Tools that return about `kilobytes` KB: one JSON export, one
    /// plain-text log.
    public static func largeResultTools(kilobytes: Int) -> [ScriptedTool] {
        [
            ScriptedTool(
                ToolDefinition(
                    name: "hub__drive_export_sheet",
                    description: "Export a spreadsheet from Drive as JSON rows.",
                    inputSchema: .object(
                        properties: ["sheet": .string(description: "Sheet name")],
                        required: ["sheet"]
                    )
                ),
                output: self.jsonRows(kilobytes: kilobytes)
            ),
            ScriptedTool(
                ToolDefinition(
                    name: "hub__logs_fetch",
                    description: "Fetch recent server log lines as text.",
                    inputSchema: .object(
                        properties: ["service": .string(description: "Service name")],
                        required: ["service"]
                    )
                ),
                output: ["text": .string(self.logText(kilobytes: kilobytes))]
            ),
        ]
    }

    /// `results` large tool results, each followed by a question about
    /// it that calls nothing, so old results have turns to pile up in.
    public static func largeResults(kilobytes: Int, results: Int) -> ConversationScript {
        var turns: [ConversationTurn] = []
        for index in 0..<results {
            if index.isMultiple(of: 2) {
                let sheet = "Q\(index / 2 % 4 + 1) sales"
                turns.append(ConversationTurn(
                    "Export the \(sheet) sheet",
                    calls: [ScriptedToolCall("hub__drive_export_sheet", arguments: ["sheet": .string(sheet)])],
                    reply: "Exported \(sheet) (result \(index + 1))."
                ))
            } else {
                turns.append(ConversationTurn(
                    "Fetch the logs for the checkout service, batch \(index + 1)",
                    calls: [ScriptedToolCall("hub__logs_fetch", arguments: ["service": "checkout"])],
                    reply: "Fetched logs (result \(index + 1))."
                ))
            }
            turns.append(ConversationTurn("What stands out in that, briefly? (after result \(index + 1))"))
        }
        return ConversationScript(
            name: "stress-results-\(kilobytes)kb",
            note: "\(results) tool results of about \(kilobytes) KB, JSON and text, each followed by a question.",
            tools: Self.largeResultTools(kilobytes: kilobytes),
            turns: turns
        )
    }

    // MARK: Long turns

    /// A few ordinary turns, then one turn that makes `lookups` calls
    /// before it answers, then a follow-up.
    ///
    /// The long chats spread their calls one per turn. Here a single
    /// turn holds more messages than Avyra's 16-message window, so the
    /// window has to cut inside the turn it is answering. Keep
    /// `lookups` under the agent's `maxSteps` (10 by default), or the
    /// loop stops before the turn finishes and that is what you
    /// measure.
    public static func longTurn(lookups: Int) -> ConversationScript {
        let places = (0..<lookups).map { "City \($0 + 1)" }
        var turns = (1...4).map { index in
            ConversationTurn("Message \(index): tell me something about \(Self.topics[index % Self.topics.count])")
        }
        turns.append(ConversationTurn(
            "Compare today's weather in \(places.joined(separator: ", "))",
            calls: places.map { ScriptedToolCall("simplemcp__get_weather", arguments: ["city": .string($0)]) },
            reply: "Compared \(lookups) cities."
        ))
        turns.append(ConversationTurn("Which was warmest?"))
        return ConversationScript(
            name: "stress-long-turn-\(lookups)",
            note: "One turn that makes \(lookups) tool calls before answering, after four short turns.",
            tools: [ConversationFixtures.weather],
            turns: turns
        )
    }

    // MARK: Catalog inputs

    public static func longChats(_ scale: StressScale) -> [ConversationScript] {
        scale.chatTurns.map { Self.longChat(turns: $0) }
    }

    /// The long and many-tools chats with the model running its own
    /// tools, the shape FoundationModels gives history on device.
    public static func providerToolChats(_ scale: StressScale) -> [ConversationScript] {
        let chat = Self.longChat(turns: scale.chatTurns[0])
        let tools = Self.manyToolsChat(toolCount: scale.toolCounts[0])
        return [
            chat.withProviderRunningTools(name: chat.name + "-device-shape"),
            tools.withProviderRunningTools(name: tools.name + "-device-shape"),
        ]
    }

    public static func manyToolsChats(_ scale: StressScale) -> [ConversationScript] {
        scale.toolCounts.map { Self.manyToolsChat(toolCount: $0) }
    }

    public static func verboseToolsChats(_ scale: StressScale) -> [ConversationScript] {
        scale.toolCounts.map { Self.verboseToolsChat(toolCount: $0) }
    }

    public static func largeResultChats(_ scale: StressScale) -> [ConversationScript] {
        scale.resultKilobytes.map { Self.largeResults(kilobytes: $0, results: scale.resultsPerScript) }
    }

    // MARK: Internal

    /// A service on the simulated server and the object its verbs act on.
    struct Service {
        // MARK: Lifecycle

        init(_ name: String, _ object: String, _ label: String) {
            self.name = name
            self.object = object
            self.label = label
        }

        // MARK: Internal

        let name: String
        let object: String
        let label: String
    }

    /// A verb, whether its object is plural, and a description template.
    struct Verb {
        // MARK: Lifecycle

        init(_ name: String, _ plural: Bool, _ summary: String) {
            self.name = name
            self.plural = plural
            self.summary = summary
        }

        // MARK: Internal

        let name: String
        let plural: Bool
        let summary: String
    }

    /// Services in confusable pairs, each with the object its verbs act
    /// on. Order matters: the first five are the ones the many-tools
    /// script uses, so every server size contains them.
    static let services: [Service] = [
        Service("github", "issue", "GitHub"),
        Service("jira", "issue", "Jira"),
        Service("gmail", "message", "Gmail"),
        Service("outlook", "message", "Outlook"),
        Service("notion", "page", "Notion"),
        Service("linear", "issue", "Linear"),
        Service("confluence", "page", "Confluence"),
        Service("slack", "message", "Slack"),
        Service("teams", "message", "Teams"),
        Service("gdrive", "file", "Google Drive"),
        Service("dropbox", "file", "Dropbox"),
        Service("gcal", "event", "Google Calendar"),
        Service("outlookcal", "event", "Outlook Calendar"),
        Service("todoist", "task", "Todoist"),
        Service("asana", "task", "Asana"),
        Service("trello", "card", "Trello"),
        Service("hubspot", "contact", "HubSpot"),
        Service("salesforce", "contact", "Salesforce"),
        Service("zendesk", "ticket", "Zendesk"),
        Service("intercom", "ticket", "Intercom"),
    ]

    /// Verb, whether its object is plural, and a description template.
    static let verbs: [Verb] = [
        Verb("search", true, "Search %@s in %@ by keyword, state or assignee."),
        Verb("list", true, "List recent %@s in %@, newest first."),
        Verb("get", false, "Get one %@ from %@ by id, with all its fields."),
        Verb("create", false, "Create a new %@ in %@."),
        Verb("update", false, "Update fields of an existing %@ in %@."),
        Verb("delete", false, "Delete a %@ from %@."),
        Verb("comment_on", false, "Add a comment to a %@ in %@."),
        Verb("archive", false, "Archive a %@ in %@."),
        Verb("share", false, "Share a %@ in %@ with people or a team."),
        Verb("export", true, "Export %@s from %@ as JSON or markdown."),
    ]

    // MARK: Private

    private static let topics = [
        "sourdough baking", "jazz history", "chess openings", "tide pools", "bridge engineering",
        "houseplants", "compilers", "cycling routes", "medieval castles", "coral reefs",
        "film noir", "beekeeping", "orbital mechanics", "typography", "glaciers",
    ]

    /// (what the user says, the tool it needs), grouped into tasks.
    private static let episodes: [[(String, String)]] = [
        [
            ("Search GitHub issues about the login crash", Self.toolName("github", "search", "issues")),
            ("Only the open ones", Self.toolName("github", "search", "issues")),
            ("Comment on the first one that I'm on it", Self.toolName("github", "comment_on", "issue")),
        ],
        [
            ("Find Jira issues for the checkout bug", Self.toolName("jira", "search", "issues")),
            ("Create a Jira issue for the payment timeout", Self.toolName("jira", "create", "issue")),
            ("Assign it to me and set it to high priority", Self.toolName("jira", "update", "issue")),
        ],
        [
            ("Search my Gmail for the invoice from Acme", Self.toolName("gmail", "search", "messages")),
            ("Archive that one", Self.toolName("gmail", "archive", "message")),
        ],
        [
            ("List my Outlook messages from today", Self.toolName("outlook", "list", "messages")),
            ("Open the one from Priya", Self.toolName("outlook", "get", "message")),
        ],
        [
            ("Get the Notion page for the Q3 roadmap", Self.toolName("notion", "get", "page")),
            ("Share it with the design team", Self.toolName("notion", "share", "page")),
            ("Export it as markdown", Self.toolName("notion", "export", "pages")),
        ],
    ]

    private static let weatherCities = ["Lisbon", "Porto", "Kyoto", "Oslo"]

    /// The input schema of a `verboseServer` tool.
    private static func verboseSchema(object: String, plural: Bool) -> JSONSchema {
        var properties: [String: JSONSchema] = [
            "query": .string(
                description: "Free-text query, or the \(object)'s id or URL. Quoted phrases match "
                    + "exactly; prefix a word with a minus sign to exclude it."
            ),
            "workspace": .string(
                description: "Workspace, organization or account to act in. Defaults to the "
                    + "one the connection was authorized for."
            ),
        ]
        if plural {
            properties["limit"] = .integer(
                description: "Maximum number of results to return, from 1 to 100. "
                    + "Defaults to 20."
            )
            properties["page"] = .integer(description: "Page of results to return, starting at 1.")
            properties["state"] = .string(
                description: "Only return items in this state.",
                enumValues: ["open", "closed", "all"]
            )
            properties["sort"] = .string(
                description: "Field to sort by.",
                enumValues: ["created", "updated", "relevance"]
            )
            properties["assignee"] = .string(
                description: "Only return items assigned to this person, by "
                    + "username or email. Use \"me\" for the signed-in user."
            )
        } else {
            properties["fields"] = .object(
                properties: ["title": .string(description: "New title"), "body": .string(description: "New body")],
                required: [],
                description: "Fields to set. Only the fields given are changed."
            )
        }
        return .object(properties: properties, required: ["query"])
    }

    /// The `count`th recall probe: location, allergy, name in turn.
    private static func probe(_ count: Int, city: String, left: [String]) -> ConversationTurn {
        switch count % 3 {
        case 0:
            ConversationTurn(Probe.location, expect: TurnExpectation(recalled: [city.lowercased()], notRecalled: left))
        case 1:
            ConversationTurn(Probe.allergy, expect: TurnExpectation(recalled: ["peanuts"]))
        default:
            ConversationTurn(Probe.name, expect: TurnExpectation(recalled: ["sam"]))
        }
    }

    private static func city(at index: Int, firstMove: Int, secondMove: Int) -> String {
        if index >= secondMove {
            return self.cities[2]
        }
        if index >= firstMove {
            return self.cities[1]
        }
        return self.cities[0]
    }

    private static func tool(
        service: Service,
        verb: Verb
    ) -> ScriptedTool {
        let object = verb.plural ? service.object + "s" : service.object
        var properties: [String: JSONSchema] = [
            "query": .string(description: "Free-text query or the \(service.object) id"),
        ]
        if verb.plural {
            properties["limit"] = .integer(description: "Maximum results to return")
            properties["state"] = .string(description: "Filter by state", enumValues: ["open", "closed", "all"])
        } else {
            properties["fields"] = .object(properties: [:], required: [])
        }
        let definition = ToolDefinition(
            name: Self.toolName(service.name, verb.name, object),
            description: String(format: verb.summary, service.object, service.label),
            inputSchema: .object(properties: properties, required: ["query"])
        )
        return ScriptedTool(definition, output: ["text": .string("ok from \(definition.name)")])
    }

    /// JSON rows of about `kilobytes` KB once encoded.
    private static func jsonRows(kilobytes: Int) -> JSONValue {
        // One row encodes to roughly 160 bytes.
        let rows = max(1, kilobytes * 1024 / 160)
        let regions = ["north", "south", "east", "west"]
        let values: [JSONValue] = (0..<rows).map { row in
            var fields: [String: JSONValue] = [:]
            fields["id"] = .number(Double(row))
            fields["region"] = .string(regions[row % 4])
            fields["product"] = .string("product-\(row % 97)")
            fields["units"] = .number(Double((row * 37) % 500))
            fields["revenue"] = .number(Double((row * 7919) % 100_000) / 100)
            fields["note"] = .string("row \(row) of the export, kept for audit")
            return .object(fields)
        }
        return .object(["rows": .array(values)])
    }

    private static func logText(kilobytes: Int) -> String {
        let line = "2026-12-13T06:00:00Z INFO checkout request handled in 42 ms, status 200, cart 7 items\n"
        return String(repeating: line, count: max(1, kilobytes * 1024 / line.utf8.count))
    }
}

extension StressFixtures {
    static func topicQuestion(_ topic: String, turn: Int, numbered: Bool) -> String {
        numbered ? "Message \(turn): tell me something about \(topic)" : "Tell me something about \(topic)"
    }
}
