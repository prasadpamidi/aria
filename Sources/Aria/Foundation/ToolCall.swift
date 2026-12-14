import Foundation

// MARK: - ToolCall

/// A request from the model to invoke a tool.
///
/// Identified by `id`, which the agent loop uses to correlate the call
/// with its eventual `tool` message containing the result.
public struct ToolCall: Sendable, Equatable, Codable {
    // MARK: Lifecycle

    public init(id: String, name: String, arguments: JSONValue) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    // MARK: Public

    public let id: String
    public let name: String
    public let arguments: JSONValue
}

// MARK: - ToolDefinition

/// The serializable description of a tool sent to the model.
///
/// Tools advertise themselves to providers via `ToolDefinition` so the
/// model can decide when and how to invoke them.
public struct ToolDefinition: Sendable, Equatable, Codable {
    // MARK: Lifecycle

    public init(
        name: String,
        description: String,
        inputSchema: JSONSchema,
        outputSchema: JSONSchema? = nil,
        promptGuidance: String? = nil,
        effect: ToolEffect? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.promptGuidance = promptGuidance
        self.effect = effect
    }

    // MARK: Public

    public let name: String
    public let description: String
    public let inputSchema: JSONSchema
    public let outputSchema: JSONSchema?

    /// Usage policy for this tool, emitted into the system prompt by
    /// `ContextAssembler` — and only when the tool survived selection.
    ///
    /// Guidance belongs to the tool rather than to a hand-written
    /// prompt because the two drift apart otherwise. Policy written
    /// into an app's system prompt outlives the tool it describes: turn
    /// the tool off and the model is still instructed at length on when
    /// to call something it no longer has. Attaching guidance here
    /// makes that state unrepresentable, and stops unselected tools
    /// from spending tokens on instructions for capabilities the model
    /// was never given.
    ///
    /// Prefer short, positive, imperative phrasing. Dense negation
    /// ("ONLY", "do NOT", "never") is what small models follow worst,
    /// and long policy blocks are prone to being reproduced as output
    /// rather than obeyed.
    public let promptGuidance: String?

    /// What calling the tool does outside the chat, as its author or
    /// server declares it (MCP's `readOnlyHint` / `destructiveHint`).
    /// `nil` is unknown, which a `ToolGate` treats like `destructive`,
    /// as MCP's own defaults do.
    public let effect: ToolEffect?
}

// MARK: - ToolEffect

/// What a tool call changes outside the chat (G3).
public enum ToolEffect: String, Sendable, Codable {
    /// Reads only: a search, a lookup, the weather.
    case readOnly
    /// Changes something that can be changed back: a draft, an event.
    case sideEffecting
    /// Sends, deletes or overwrites: what can't be taken back.
    case destructive

    // MARK: Public

    /// The effect MCP's tool hints describe, read as MCP defines them: a
    /// tool is not read-only unless it says so, and one that is not
    /// read-only is destructive unless it says it isn't. Hints come from
    /// the server, so they set a default, not a guarantee.
    public static func fromHints(readOnly: Bool?, destructive: Bool?) -> ToolEffect {
        if readOnly == true {
            return .readOnly
        }
        return destructive == false ? .sideEffecting : .destructive
    }
}
