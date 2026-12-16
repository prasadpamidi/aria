import Foundation

// MARK: - ToolFailure

/// What the model is told when a tool call fails.
///
/// A bare error string reads to a small model as "that route didn't
/// work, try another one." Observed, in one turn: asked how much water
/// the user drank, the agent called the right tool, got
/// `Authentication required` back, and then called an unrelated skill,
/// a URL codec, and a calculator with the literal expression `2000` —
/// finally answering "You drank 2000ml of water today."
///
/// Every step of that is a reasonable-looking local decision. The tool
/// failed, so try something else; a number is needed, so compute one;
/// a result exists, so report it. What was missing is the one thing a
/// bare error never says: **that failing to answer is an acceptable
/// outcome, and inventing an answer is not.**
///
/// So the guidance travels with the failure rather than living in the
/// system prompt. It costs nothing on turns where nothing fails, it is
/// adjacent to the decision it governs — which matters on models that
/// weight nearby text far above distant instructions — and it cannot
/// drift out of sync with a tool policy written somewhere else.
public enum ToolFailure {
    /// Appended to a failed tool's result before the model reads it.
    ///
    /// Phrased as what to *do*, not what to avoid. "Don't hallucinate"
    /// names a behaviour the model does not believe it is performing;
    /// "tell the user the tool failed" names an action it can take.
    ///
    /// It also says what to do *next*. The first wording ended at "a
    /// failure reported honestly is a correct answer here", and the
    /// model read that as the whole answer: asked to plan a five-day
    /// London trip, the weather tool timed out and the reply was only
    /// "The weather data could not be retrieved", repeated word for
    /// word on "Yes" and "Help plan". The rest of the request needs
    /// no tool.
    public static let guidance = """
    This tool call FAILED and returned no usable data. Tell the user \
    plainly that it failed and what the error was. Do not substitute a \
    value you assembled yourself, and do not call other tools to \
    produce one — a number that did not come from the tool is wrong. \
    Then help with the rest of the request from what you know, without \
    the data this tool would have given.
    """

    /// How many offered tool names `unknownTool(named:offered:)` lists.
    /// Enough for a selector's working set; a whole MCP catalog would
    /// cost more tokens than the mistake does.
    public static let unknownToolListLimit = 20

    /// What the model reads after calling a tool that doesn't exist.
    ///
    /// Small models invent tool names: a server prefix dropped
    /// (`get_weather` for `simplemcp__get_weather`), a synonym
    /// (`weather_lookup`), a tool from their training data. Ending the
    /// run over it loses the turn, and a bare "not found" invites
    /// another guess. So the result names the tools that were offered
    /// on this step and says that answering without one is fine.
    ///
    /// Unlike `guidance`, this does not tell the model to stop calling
    /// tools: the call never reached a tool, so retrying with a real
    /// name is the right move when one fits.
    ///
    /// - Parameters:
    ///   - name: The name the model called.
    ///   - offered: Names of the tools sent with this step's request.
    ///     At most `unknownToolListLimit` are listed.
    public static func unknownTool(named name: String, offered: [String]) -> String {
        let error = "No tool named \"\(name)\". The call did nothing."
        guard !offered.isEmpty else {
            return "\(error) No tools are available here. Answer the user without a tool."
        }
        var listed = offered.prefix(Self.unknownToolListLimit).joined(separator: ", ")
        if offered.count > Self.unknownToolListLimit {
            listed += ", and \(offered.count - Self.unknownToolListLimit) more"
        }
        return "\(error) The tools you can call are: \(listed). "
            + "If one of them fits, call it by that exact name. "
            + "If none fits, answer the user without a tool."
    }

    /// What the model reads when its call left out arguments the tool
    /// requires (G1e): the tool did not run, and the user, not a guess,
    /// supplies the value.
    public static func missingArguments(_ names: [String], toolName: String) -> String {
        let list = names.map { "\"\($0)\"" }.joined(separator: ", ")
        return "\(toolName) needs \(list), and the call gave none, so it did not run. "
            + "Do not guess a value or answer as if it ran. Ask the user for \(list) in one short question."
    }

    /// Required top-level arguments `arguments` leaves out or leaves
    /// blank (an empty string or null), by `schema`'s `required` list.
    ///
    /// A bridge tool that takes its arguments as one JSON string (an
    /// `argumentsJSON` field the schema doesn't declare, as Avyra's MCP
    /// bridge does on device) is read through that string, so
    /// `{"argumentsJSON": "{\"city\":\"Dublin\"}"}` has its city.
    public static func missingArguments(in arguments: JSONValue, schema: JSONSchema) -> [String] {
        guard case let .object(properties, required, _, _) = schema, !required.isEmpty else {
            return []
        }
        var fields: [String: JSONValue] =
            if case let .object(fields) = arguments {
                fields
            } else {
                [:]
            }
        if fields.count == 1, let (name, value) = fields.first, properties[name] == nil,
           case let .string(payload) = value {
            fields =
                switch ToolArgumentDecoder.decode(payload, for: schema) {
                case let .success(decoded): decoded.arguments
                case .failure: [:]
                }
        }
        return required.filter { name in
            switch fields[name] {
            case nil, .null?:
                true
            case let .string(text)?:
                text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default:
                false
            }
        }
    }

    /// Render a result for the model, appending guidance on failure.
    public static func render(_ result: ToolExecutionResult) -> String {
        let body: String =
            if let data = try? result.output.canonicalData(),
            let string = String(data: data, encoding: .utf8) {
                string
            } else {
                result.isError ? "(tool error)" : "(tool output)"
            }
        guard result.isError else {
            return body
        }
        return "\(body)\n\n\(Self.guidance)"
    }
}
