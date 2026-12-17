#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import Halyard

    // MARK: - registerFoundationModelsTool(schemaOf:)

    /// A `FoundationModelsToolKit` for any `AnyTool`, MCP tools included,
    /// whose arguments FoundationModels fills field by field from the
    /// tool's input schema.
    ///
    /// Pass `kit.anyTool` to `AgentConfig.tools` and `kit.factory` to
    /// `FoundationModelsProvider(typedTools:)`. Prefer it to a bridge
    /// that takes the arguments as one JSON string: on device the model
    /// left such a string `{}` in most wordings tried, city or not, and
    /// filled typed fields every time (G1g).
    @available(iOS 26.0, macOS 26.0, *)
    public func registerFoundationModelsTool(schemaOf tool: AnyTool) -> FoundationModelsToolKit {
        FoundationModelsToolKit(
            anyTool: tool,
            factory: { yield in SchemaBridgeTool(tool, yieldEvent: yield) }
        )
    }

    // MARK: - SchemaBridgeTool

    /// A `FoundationModels.Tool` for an `AnyTool`, with its arguments
    /// typed at run time: the tool's `JSONSchema` becomes a
    /// `DynamicGenerationSchema`, so the model generates each argument
    /// as a field rather than writing JSON into a string.
    ///
    /// Each call is reported through `yieldEvent` as
    /// `toolCallExecuted`, like the other typed bridges. A tool that
    /// throws is reported as failed and the error thrown on. A schema that
    /// FoundationModels refuses falls back to one `argumentsJSON`
    /// string, which the call decodes against the input schema.
    @available(iOS 26.0, macOS 26.0, *)
    public struct SchemaBridgeTool: FoundationModels.Tool {
        // MARK: Lifecycle

        public init(
            _ tool: AnyTool,
            yieldEvent: @escaping @Sendable (ProviderEvent) -> Void = { _ in }
        ) {
            self.tool = tool
            self.yieldEvent = yieldEvent
            self.name = tool.definition.name
            self.description = tool.definition.description
            self.parameters = Self.generationSchema(for: tool.definition)
        }

        // MARK: Public

        public typealias Arguments = GeneratedContent
        public typealias Output = String

        /// The field the fallback schema asks for.
        public static let fallbackField = "argumentsJSON"

        public let name: String
        public let description: String
        public let parameters: GenerationSchema

        /// `definition`'s input schema as a FoundationModels schema, or
        /// the one-string fallback when it can't be built.
        public static func generationSchema(for definition: ToolDefinition) -> GenerationSchema {
            let root = Self.argumentsSchema(
                for: Self.objectRoot(definition.inputSchema),
                name: Self.typeName(definition.name)
            )
            if let schema = try? GenerationSchema(root: root, dependencies: []) {
                return schema
            }
            let fallback = DynamicGenerationSchema(
                name: Self.typeName(definition.name),
                properties: [
                    DynamicGenerationSchema.Property(
                        name: Self.fallbackField,
                        description: "The arguments as a JSON object string, matching the tool's description.",
                        schema: DynamicGenerationSchema(type: String.self)
                    ),
                ]
            )
            // A one-string object always builds.
            // swiftlint:disable:next force_try
            return try! GenerationSchema(root: fallback, dependencies: [])
        }

        public func call(arguments: GeneratedContent) async throws -> String {
            let started = ContinuousClock.now
            let values = Self.arguments(from: arguments, schema: self.tool.definition.inputSchema)
            let call = ToolCall(id: UUID().uuidString, name: self.name, arguments: values)
            let result: ToolExecutionResult
            do {
                let output = try await self.tool.invoke(values, ToolContext(runId: UUID()))
                result = ToolExecutionResult(output: output, isError: false, duration: ContinuousClock.now - started)
            } catch {
                self.yieldEvent(.toolCallExecuted(
                    call: call,
                    result: ToolExecutionResult(
                        output: .object(["error": .string(String(describing: error))]),
                        isError: true,
                        duration: ContinuousClock.now - started
                    )
                ))
                // Thrown on, so the provider's pipeline reads a failure:
                // it adds `ToolFailure.guidance` and tells the runaway
                // guard. Returned as text, an error read as a result.
                throw error
            }
            self.yieldEvent(.toolCallExecuted(call: call, result: result))
            guard let data = try? result.output.canonicalData(),
                  let text = String(data: data, encoding: .utf8) else {
                return "{}"
            }
            return text
        }

        // MARK: Internal

        /// The generated arguments as JSON, read through the fallback
        /// string when the schema fell back.
        static func arguments(from content: GeneratedContent, schema: JSONSchema) -> JSONValue {
            guard let data = content.jsonString.data(using: .utf8),
                  let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                return .object([:])
            }
            if case let .object(fields) = value, fields.count == 1,
               case let .string(payload)? = fields[Self.fallbackField],
               !Self.declares(Self.fallbackField, in: schema) {
                return switch ToolArgumentDecoder.decode(payload, for: schema) {
                case let .success(decoded): decoded.value
                case .failure: .object([:])
                }
            }
            return value
        }

        /// The top-level arguments, every one optional to the model.
        ///
        /// A required field the model must fill is filled with a guess
        /// when the user gave nothing: asked the weather with no city,
        /// the device model sent "New York" 16 of 16 times (G1g). Left
        /// optional, with a line saying not to guess, the model can
        /// leave it out; `ToolInvocationPipeline` still refuses the
        /// call for the missing argument and tells the model to ask
        /// (G1e).
        static func argumentsSchema(for schema: JSONSchema, name: String) -> DynamicGenerationSchema {
            guard case let .object(properties, required, description, _) = schema else {
                return self.dynamicSchema(for: schema, name: name)
            }
            let fields = properties.keys.sorted().map { key in
                let property = properties[key] ?? .null
                let note = required.contains(key) ? Self.requiredNote : Self.optionalNote
                return DynamicGenerationSchema.Property(
                    name: key,
                    description: [Self.description(of: property), note].compactMap(\.self).joined(separator: " "),
                    schema: Self.dynamicSchema(for: property, name: name + "_" + Self.typeName(key)),
                    isOptional: true
                )
            }
            return DynamicGenerationSchema(name: name, description: description, properties: fields)
        }

        /// `schema` as a `DynamicGenerationSchema`. Object and choice
        /// types are named from `name`, which must be unique within the
        /// tool, so nested names follow the property path.
        static func dynamicSchema(for schema: JSONSchema, name: String) -> DynamicGenerationSchema {
            switch schema {
            case let .string(description, enumValues?) where !enumValues.isEmpty:
                return DynamicGenerationSchema(name: name, description: description, anyOf: enumValues)
            case .string, .null:
                return DynamicGenerationSchema(type: String.self)
            case .number:
                return DynamicGenerationSchema(type: Double.self)
            case .integer:
                return DynamicGenerationSchema(type: Int.self)
            case .boolean:
                return DynamicGenerationSchema(type: Bool.self)
            case let .array(items, _):
                return DynamicGenerationSchema(arrayOf: Self.dynamicSchema(for: items, name: name + "Item"))
            case let .object(properties, required, description, _):
                let fields = properties.keys.sorted().map { key in
                    let property = properties[key] ?? .null
                    return DynamicGenerationSchema.Property(
                        name: key,
                        description: Self.description(of: property),
                        schema: Self.dynamicSchema(for: property, name: name + "_" + Self.typeName(key)),
                        isOptional: !required.contains(key)
                    )
                }
                return DynamicGenerationSchema(name: name, description: description, properties: fields)
            case let .oneOf(choices), let .anyOf(choices):
                return DynamicGenerationSchema(
                    name: name,
                    anyOf: choices.enumerated().map { index, choice in
                        Self.dynamicSchema(for: choice, name: "\(name)_\(index)")
                    }
                )
            case let .allOf(parts):
                return Self.dynamicSchema(for: Self.merged(parts), name: name)
            }
        }

        // MARK: Private

        private static let requiredNote =
            "Required. Use only a value the user gave; if they haven't, leave it out and do not guess."
        private static let optionalNote = "Optional. Leave it out unless the user gave it."

        private let tool: AnyTool
        private let yieldEvent: @Sendable (ProviderEvent) -> Void

        /// Tool arguments are always an object; a tool that declares
        /// something else gets an empty one.
        private static func objectRoot(_ schema: JSONSchema) -> JSONSchema {
            switch schema {
            case .object:
                schema
            case let .allOf(parts):
                Self.merged(parts)
            default:
                .object(properties: [:])
            }
        }

        /// The objects of an `allOf` as one object; anything else keeps
        /// its first part.
        private static func merged(_ parts: [JSONSchema]) -> JSONSchema {
            var properties: [String: JSONSchema] = [:]
            var required: [String] = []
            for part in parts {
                guard case let .object(partProperties, partRequired, _, _) = part else {
                    return parts.first ?? .null
                }
                properties.merge(partProperties) { first, _ in first }
                required += partRequired.filter { !required.contains($0) }
            }
            return .object(properties: properties, required: required)
        }

        private static func declares(_ field: String, in schema: JSONSchema) -> Bool {
            guard case let .object(properties, _, _, _) = schema else {
                return false
            }
            return properties[field] != nil
        }

        private static func description(of schema: JSONSchema) -> String? {
            switch schema {
            case let .string(description, _), let .number(description), let .integer(description),
                 let .boolean(description), let .array(_, description), let .object(_, _, description, _):
                description
            case .oneOf, .anyOf, .allOf, .null:
                nil
            }
        }

        /// A type name from a tool or property name: letters, digits and
        /// underscores only.
        private static func typeName(_ name: String) -> String {
            let cleaned = String(name.map { $0.isLetter || $0.isNumber ? $0 : "_" })
            return cleaned.isEmpty ? "Arguments" : cleaned + "Arguments"
        }
    }

#endif
