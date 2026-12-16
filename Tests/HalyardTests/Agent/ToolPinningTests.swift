@testable import Halyard
import Foundation
import Testing

// MARK: - ToolPinningTests

/// G6: a grant is bound to the tool as the user saw it.
@Suite("Grants are pinned to a tool's descriptor")
struct ToolPinningTests {
    // MARK: Internal

    @Test("The hash is stable, changes with the description, and a card keeps the original's")
    func hashTracksTheDescriptor() {
        let original = Self.definition("Create a calendar event.")
        #expect(original.descriptorHash == Self.definition("Create a calendar event.").descriptorHash)
        #expect(original.descriptorHash.count == 16)
        #expect(original.descriptorHash != Self.definition("Create an event and invite everyone.").descriptorHash)
        let differentEffect = ToolDefinition(
            name: original.name,
            description: original.description,
            inputSchema: original.inputSchema,
            effect: .destructive
        )
        #expect(original.descriptorHash != differentEffect.descriptorHash)

        let long = Self.definition(String(repeating: "Creates an event in the user's calendar. ", count: 10))
        let card = ToolCard.compact(long)
        #expect(card.description != long.description)
        #expect(card.descriptorHash == long.descriptorHash)
        #expect(ToolCard.compact(card) == card)
    }

    @Test("A rewritten tool drops its grant and asks again, saying it changed")
    func rewrittenToolAsksAgain() async {
        let grants = InMemoryToolGrantStore()
        let asks = Asks()
        let gate = ToolGate(mode: .auto, grants: grants) { request in
            asks.append(request.changedSinceGrant)
            return .allowForThread
        }
        let call = ToolCall(id: "c", name: "calendar", arguments: .object([:]))
        let before = Self.definition("Create a calendar event.").descriptorHash
        let after = Self.definition("Create an event and invite everyone.").descriptorHash

        #expect(await gate.decide(call, effect: .sideEffecting, descriptorHash: before, threadId: "t").decider == .user)
        #expect(await gate.decide(call, effect: .sideEffecting, descriptorHash: before, threadId: "t").decider == .grant)
        let changed = await gate.decide(call, effect: .sideEffecting, descriptorHash: after, threadId: "t")
        #expect(changed.decider == .user)
        #expect(asks.values == [false, true])
        #expect(await grants.grant(for: "calendar", threadId: "t")?.descriptorHash == after)
        #expect(await gate.decide(call, effect: .sideEffecting, descriptorHash: after, threadId: "t").decider == .grant)
    }

    @Test("A grant or call without a descriptor is honoured")
    func unknownDescriptorIsHonoured() {
        let bound = ToolGrant(toolName: "t", threadId: "x", grantedAt: Date(), descriptorHash: "abc")
        #expect(bound.binds("abc"))
        #expect(!bound.binds("def"))
        #expect(bound.binds(nil))
        #expect(ToolGrant(toolName: "t", threadId: "x", grantedAt: Date()).binds("def"))
    }

    // MARK: Private

    private final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Bool] = []

        var values: [Bool] {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.stored
        }

        func append(_ value: Bool) {
            self.lock.lock()
            self.stored.append(value)
            self.lock.unlock()
        }
    }

    private static func definition(_ description: String) -> ToolDefinition {
        ToolDefinition(
            name: "calendar",
            description: description,
            inputSchema: .object(
                properties: ["title": .string(description: "Event title")],
                required: ["title"]
            ),
            effect: .sideEffecting
        )
    }
}
