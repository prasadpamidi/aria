import Foundation

// MARK: - ToolCard

/// A tool definition cut down to what a model needs to choose it and
/// call it: its name, one sentence on what it does, and its arguments
/// on one line.
///
/// Tool surfaces are written for people. An MCP server's description
/// runs to a paragraph, every argument carries its own prose, and
/// bridges that can't hand FoundationModels a real schema paste the
/// whole input schema into the description as JSON (Avyra's MCP
/// bridge does). Six such tools can fill a 4,096-token window before
/// the conversation starts. Most of that text helps a model little
/// once it knows what the tool is for and what to send.
///
/// A card keeps:
/// - the name, unchanged, so calls still resolve;
/// - the first sentence of the first prose paragraph, at most
///   `summaryLimit` characters (bracketed tags such as `[MCP · hub]`
///   and pasted schemas are skipped);
/// - one `Arguments:` line built from the input schema: each
///   property's name, type or allowed values, and whether it is
///   required;
/// - the input schema with descriptions removed and nested objects
///   flattened, so a provider that sends schemas sends a small one;
/// - the tool's `promptGuidance`, which is policy rather than
///   description.
///
/// The output schema is dropped. `ContextAssembler` turns tools into
/// cards only when the full definitions don't fit the tool share of
/// the budget, lowest-ranked first.
public enum ToolCard {
    // MARK: Public

    /// Longest summary kept, in characters.
    public static let summaryLimit = 140

    /// Most arguments listed by name; the rest are counted.
    public static let argumentLimit = 8

    /// `definition` as a card. A definition that is already a card
    /// comes back unchanged.
    public static func compact(_ definition: ToolDefinition) -> ToolDefinition {
        var lines = [Self.summary(of: definition.description)]
        if let arguments = Self.argumentLine(for: definition.inputSchema) {
            lines.append(arguments)
        }
        let description = lines.filter { !$0.isEmpty }.joined(separator: "\n")
        let card = ToolDefinition(
            name: definition.name,
            description: description,
            inputSchema: Self.compactSchema(definition.inputSchema, depth: 0),
            outputSchema: nil,
            promptGuidance: definition.promptGuidance,
            effect: definition.effect,
            pinnedHash: definition.descriptorHash,
            requiresNetwork: definition.requiresNetwork
        )
        // Compacting a card must not change it, or a provider that
        // compares descriptions would see a new tool every turn.
        return card.description.count < definition.description.count
            || card.inputSchema != definition.inputSchema
            || definition.outputSchema != nil
            ? card
            : definition
    }

    /// The first sentence of the first prose paragraph of `text`.
    public static func summary(of text: String) -> String {
        let paragraphs = text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let prose = paragraphs.first { !Self.isBoilerplate($0) } ?? paragraphs.first ?? ""
        // The summary is one line, whatever the paragraph's layout.
        let flattened = prose
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
        let sentence = Self.firstSentence(of: flattened)
        guard sentence.count > Self.summaryLimit else {
            return sentence
        }
        let cut = sentence.prefix(Self.summaryLimit)
        let wordEnd = cut.lastIndex(of: " ") ?? cut.endIndex
        return String(cut[cut.startIndex..<wordEnd]) + "…"
    }

    /// `Arguments: query (string, required); state (open|closed|all).`,
    /// or `nil` when the tool takes none.
    public static func argumentLine(for schema: JSONSchema) -> String? {
        guard case let .object(properties, required, _, _) = schema, !properties.isEmpty else {
            return nil
        }
        // Required first, then by name, so the line is stable.
        let names = properties.keys.sorted { lhs, rhs in
            let left = required.contains(lhs)
            let right = required.contains(rhs)
            return left == right ? lhs < rhs : left
        }
        var parts = names.prefix(Self.argumentLimit).map { name -> String in
            let type = properties[name].map(Self.typeName) ?? "any"
            return required.contains(name) ? "\(name) (\(type), required)" : "\(name) (\(type))"
        }
        if names.count > Self.argumentLimit {
            parts.append("+\(names.count - Self.argumentLimit) more")
        }
        return "Arguments: " + parts.joined(separator: "; ") + "."
    }

    // MARK: Internal

    /// A short type name: `string`, `open|closed|all`, `[string]`.
    static func typeName(_ schema: JSONSchema) -> String {
        switch schema {
        case let .string(_, values?) where !values.isEmpty && values.count <= 6:
            values.joined(separator: "|")
        case .string: "string"
        case .number: "number"
        case .integer: "integer"
        case .boolean: "boolean"
        case let .array(items, _): "[\(Self.typeName(items))]"
        case .object: "object"
        case let .oneOf(options), let .anyOf(options):
            options.map(Self.typeName).joined(separator: " or ")
        case .allOf: "object"
        case .null: "null"
        }
    }

    // MARK: Private

    /// Paragraphs a card skips: a bracketed tag line, a pasted
    /// schema, or a code block.
    private static func isBoilerplate(_ paragraph: String) -> Bool {
        let lowered = paragraph.lowercased()
        return paragraph.hasPrefix("[") && !paragraph.contains(". ")
            || paragraph.hasPrefix("{")
            || paragraph.hasPrefix("```")
            || lowered.hasPrefix("input schema")
    }

    private static func firstSentence(of text: String) -> String {
        var previous: Character?
        for index in text.indices {
            let character = text[index]
            // A full stop followed by a space ends a sentence; one
            // inside a token such as "v1.2" or "e.g." mostly doesn't.
            if let before = previous, ".!?".contains(before), character == " " {
                let end = text.index(before: index)
                let candidate = String(text[text.startIndex...end])
                if !candidate.hasSuffix("e.g.") && !candidate.hasSuffix("i.e.") {
                    return candidate
                }
            }
            previous = character
        }
        return text
    }

    /// Descriptions removed; objects below the top level flattened.
    private static func compactSchema(_ schema: JSONSchema, depth: Int) -> JSONSchema {
        switch schema {
        case let .string(_, values):
            return .string(enumValues: values)
        case .number:
            return .number()
        case .integer:
            return .integer()
        case .boolean:
            return .boolean()
        case let .array(items, _):
            return .array(items: Self.compactSchema(items, depth: depth + 1))
        case let .object(properties, required, _, additional):
            guard depth == 0 else {
                return .object(properties: [:], additionalProperties: true)
            }
            return .object(
                properties: properties.mapValues { Self.compactSchema($0, depth: depth + 1) },
                required: required,
                additionalProperties: additional
            )
        case let .oneOf(options):
            return .oneOf(options.map { Self.compactSchema($0, depth: depth + 1) })
        case let .anyOf(options):
            return .anyOf(options.map { Self.compactSchema($0, depth: depth + 1) })
        case let .allOf(options):
            return .allOf(options.map { Self.compactSchema($0, depth: depth + 1) })
        case .null:
            return .null
        }
    }
}
