#if canImport(FoundationModels)

    import Halyard
    @testable import HalyardApple
    import Foundation
    import FoundationModels
    import XCTest

    /// G1g: `SchemaBridgeTool` types a tool's arguments from its schema.
    @available(iOS 26.0, macOS 26.0, *)
    final class SchemaBridgeToolTests: XCTestCase {
        func testRichSchemasBuildWithoutFallingBack() {
            let schema = JSONSchema.object(
                properties: [
                    "city": .string(description: "The city"),
                    "units": .string(enumValues: ["c", "f"]),
                    "days": .integer(),
                    "detailed": .boolean(),
                    "places": .array(items: .object(properties: ["name": .string()], required: ["name"])),
                    "where": .oneOf([.object(properties: ["lat": .number()]), .string()]),
                ],
                required: ["city"]
            )
            let built = SchemaBridgeTool.generationSchema(
                for: ToolDefinition(name: "hub__get-weather", description: "Weather.", inputSchema: schema)
            )
            let text = String(describing: built)
            XCTAssertFalse(text.contains(SchemaBridgeTool.fallbackField), text)
        }

        func testGeneratedFieldsBecomeTheArguments() throws {
            let content = try GeneratedContent(json: #"{"city":"Dublin","days":2}"#)
            let schema = JSONSchema.object(properties: ["city": .string(), "days": .integer()], required: ["city"])
            XCTAssertEqual(
                SchemaBridgeTool.arguments(from: content, schema: schema),
                .object(["city": .string("Dublin"), "days": .integer(2)])
            )
        }

        func testFallbackStringIsDecoded() throws {
            let content = try GeneratedContent(json: #"{"argumentsJSON":"{\"city\":\"Dublin\"}"}"#)
            let schema = JSONSchema.object(properties: ["city": .string()], required: ["city"])
            XCTAssertEqual(SchemaBridgeTool.arguments(from: content, schema: schema), .object(["city": .string("Dublin")]))
        }

        func testCallRunsTheToolAndReportsIt() async throws {
            let reported = Reported()
            let tool = AnyTool(
                definition: ToolDefinition(
                    name: "get_weather",
                    description: "Weather.",
                    inputSchema: .object(properties: ["city": .string()], required: ["city"])
                )
            ) { arguments, _ in
                .object(["echo": arguments])
            }
            let bridge = SchemaBridgeTool(tool) { reported.add($0) }
            let output = try await bridge.call(arguments: GeneratedContent(json: #"{"city":"Lisbon"}"#))
            XCTAssertTrue(output.contains("Lisbon"), output)
            XCTAssertEqual(reported.count, 1)
        }

        /// A failing tool's error is thrown on, so the pipeline sees a
        /// failure, and the call is still reported as failed.
        func testFailureIsThrownAndReported() async throws {
            let reported = Reported()
            let tool = AnyTool(
                definition: ToolDefinition(
                    name: "get_weather",
                    description: "Weather.",
                    inputSchema: .object(properties: ["city": .string()], required: ["city"])
                )
            ) { _, _ in
                throw AgentError.timeout(.seconds(1))
            }
            let bridge = SchemaBridgeTool(tool) { reported.add($0) }
            do {
                _ = try await bridge.call(arguments: GeneratedContent(json: #"{"city":"Lisbon"}"#))
                XCTFail("expected the tool's error")
            } catch {}
            XCTAssertEqual(reported.count, 1)
        }

        private final class Reported: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [ProviderEvent] = []

            var count: Int {
                self.lock.lock()
                defer { self.lock.unlock() }
                return self.events.count
            }

            func add(_ event: ProviderEvent) {
                self.lock.lock()
                self.events.append(event)
                self.lock.unlock()
            }
        }
    }

#endif
