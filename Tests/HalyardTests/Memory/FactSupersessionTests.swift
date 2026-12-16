@testable import Halyard
import HalyardTesting
import XCTest

// MARK: - FactSupersessionTests

/// A fact that gives the same person's single-valued attribute a new
/// value replaces the old one (F2); nothing else is touched (F2b).
final class FactSupersessionTests: XCTestCase {
    // MARK: - The rule

    func testUserFactsShareOneSubjectHoweverPhrased() {
        let rule = FactSupersession.standard
        let stated = rule.slot(of: "user lives in Dublin, CA")
        let moved = rule.slot(of: "I moved to Austin")
        XCTAssertEqual(stated, .init(subject: "user", attribute: "home", value: "dublin ca"))
        XCTAssertEqual(moved, .init(subject: "user", attribute: "home", value: "austin"))
        XCTAssertTrue(try XCTUnwrap(moved).conflicts(with: try XCTUnwrap(stated)))
        XCTAssertEqual(rule.slot(of: "User's name is Prasad")?.subject, "user")
        XCTAssertEqual(rule.slot(of: "My name is Prasad")?.attribute, "name")
    }

    func testOtherPeopleKeepTheirOwnSubject() {
        let rule = FactSupersession.standard
        let sam = rule.slot(of: "Sam lives in Denver")
        XCTAssertEqual(sam?.subject, "sam")
        XCTAssertFalse(try XCTUnwrap(sam).conflicts(with: try XCTUnwrap(rule.slot(of: "user lives in Austin"))))
    }

    func testManyValuedAndClauseFactsSetNoSlot() {
        let rule = FactSupersession.standard
        XCTAssertNil(rule.slot(of: "user is allergic to peanuts"))
        XCTAssertNil(rule.slot(of: "user likes coffee"))
        XCTAssertNil(rule.slot(of: "the restaurant my sister really likes is in Paris lives in memory"))
    }

    func testLongerPhraseWins() {
        let rule = FactSupersession.standard
        XCTAssertEqual(rule.slot(of: "user works as a nurse")?.attribute, "job")
        XCTAssertEqual(rule.slot(of: "user works at Mercy Hospital")?.attribute, "employer")
    }

    // MARK: - The gate

    func testMoveReplacesOldAddressAndKeepsItInMetadata() async throws {
        let (gate, store) = Self.gate()
        _ = try await gate.propose(fact: "user lives in Dublin, CA", source: .autoExtracted, metadata: [:])
        let decision = try await gate.propose(fact: "user lives in Austin", source: .autoExtracted, metadata: [:])
        guard case .accepted = decision else {
            return XCTFail("the move must be stored, got \(decision)")
        }
        let items = try await store.list(namespace: ["t"], limit: 10)
        XCTAssertEqual(items.map(\.content), ["user lives in Austin"])
        XCTAssertEqual(items.first?.metadata["replaces"], .string("user lives in Dublin, CA"))
    }

    func testSameValueIsDuplicateEvenWithDedupOff() async throws {
        let (gate, store) = Self.gate()
        _ = try await gate.propose(fact: "user lives in Austin", source: .autoExtracted, metadata: [:])
        let decision = try await gate.propose(fact: "I live in Austin", source: .autoExtracted, metadata: [:])
        guard case .duplicate = decision else {
            return XCTFail("the same address twice is one fact, got \(decision)")
        }
        let count = try await store.list(namespace: ["t"], limit: 10).count
        XCTAssertEqual(count, 1)
    }

    func testFriendsMoveAndSecondAllergyTouchNothingElse() async throws {
        let (gate, store) = Self.gate()
        for fact in [
            "user lives in Austin", "sam lives in Denver", "user is allergic to peanuts",
            "user is allergic to shellfish", "sam lives in Boston",
        ] {
            _ = try await gate.propose(fact: fact, source: .autoExtracted, metadata: [:])
        }
        let contents = try await Set(store.list(namespace: ["t"], limit: 10).map(\.content))
        XCTAssertEqual(contents, [
            "user lives in Austin", "user is allergic to peanuts", "user is allergic to shellfish", "sam lives in Boston",
        ])
    }

    func testWithoutSupersessionBothAddressesStay() async throws {
        let (gate, store) = Self.gate(supersession: nil)
        _ = try await gate.propose(fact: "user lives in Dublin, CA", source: .autoExtracted, metadata: [:])
        _ = try await gate.propose(fact: "user lives in Austin", source: .autoExtracted, metadata: [:])
        let count = try await store.list(namespace: ["t"], limit: 10).count
        XCTAssertEqual(count, 2)
    }

    // MARK: - Out of budget (M5)

    func testGroundedExtractedFactIsKeptUncheckedWhenTheCheckIsOutOfBudget() async throws {
        let (gate, store) = Self.gate()
        let budget = TurnBudget(limits: TurnLimits(hiddenCalls: 0), maxSteps: 4)
        let decision = try await TurnBudget.$current.withValue(budget) {
            try await gate.propose(
                fact: "user is vegetarian",
                source: .autoExtracted,
                metadata: ["sourceText": .string("I'm vegetarian, by the way")]
            )
        }
        guard case .accepted = decision else {
            return XCTFail("a grounded extracted fact keeps its turn, got \(decision)")
        }
        let items = try await store.list(namespace: ["t"], limit: 10)
        XCTAssertEqual(items.first?.metadata["validated"], .bool(false))
    }

    func testToolProposedFactIsStillRefusedWhenTheCheckIsOutOfBudget() async throws {
        let (gate, _) = Self.gate()
        let budget = TurnBudget(limits: TurnLimits(hiddenCalls: 0), maxSteps: 4)
        let decision = try await TurnBudget.$current.withValue(budget) {
            try await gate.propose(
                fact: "user is vegetarian",
                source: .toolCall,
                metadata: ["sourceText": .string("I'm vegetarian, by the way")]
            )
        }
        XCTAssertEqual(decision, .rejected(reason: ValidatingMemoryGate.outOfBudgetReason))
    }

    // MARK: Private

    private static func gate(
        supersession: FactSupersession? = .standard
    ) -> (ValidatingMemoryGate, DefaultMemoryStore) {
        let embedder = HashEmbedder(dimensions: 64)
        let store = DefaultMemoryStore(embedder: embedder, store: InMemoryVectorStore(dimensions: embedder.dimensions))
        let gate = ValidatingMemoryGate(
            store: store,
            namespace: ["t"],
            dedupThreshold: nil,
            normalize: { fact, _ in fact },
            supersession: supersession
        )
        return (gate, store)
    }
}
