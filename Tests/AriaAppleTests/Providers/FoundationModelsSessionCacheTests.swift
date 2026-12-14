#if canImport(FoundationModels) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import FoundationModels
    import XCTest
    @testable import Aria
    @testable import AriaApple

    /// H2: a kept session is continued only by a request whose
    /// transcript says exactly what the kept one says.
    @available(iOS 26.0, macOS 26.0, *)
    final class FoundationModelsSessionCacheTests: XCTestCase {
        override func setUpWithError() throws {
            guard #available(iOS 26.0, macOS 26.0, *) else {
                throw XCTSkip("Requires iOS 26 / macOS 26 runtime")
            }
        }

        func testSameConversationGivesTheSameKey() {
            let first = Self.transcript([.system("Be brief."), .user("Hi"), .assistant("Hello!")])
            let again = Self.transcript([.system("Be brief."), .user("Hi"), .assistant("Hello!")])
            XCTAssertEqual(
                FoundationModelsSessionCache.entryKeys(first),
                FoundationModelsSessionCache.entryKeys(again)
            )
        }

        func testAnyChangeGivesAnotherKey() {
            let base = FoundationModelsSessionCache.entryKeys(
                Self.transcript([.system("Be brief."), .user("Hi"), .assistant("Hello!")])
            )
            let changes: [[Message]] = [
                [.system("Be brief.\n\nSummary: the user said hi."), .user("Hi"), .assistant("Hello!")],
                [.system("Be brief."), .user("Hi there"), .assistant("Hello!")],
                [.system("Be brief."), .user("Hi"), .assistant("Hello.")],
                [.system("Be brief."), .user("Hi")],
            ]
            for messages in changes {
                XCTAssertNotEqual(FoundationModelsSessionCache.entryKeys(Self.transcript(messages)), base)
            }
        }

        func testTakeReturnsOnlyAMatchingSessionAndOnlyOnce() {
            let cache = FoundationModelsSessionCache(capacity: 2)
            let transcript = Self.transcript([.system("Be brief."), .user("Hi"), .assistant("Hello!")])
            let session = LanguageModelSession(transcript: transcript)
            cache.keep(session, modelIdentifier: "m", requirements: 0)
            let key = FoundationModelsSessionCache.Key(
                entries: FoundationModelsSessionCache.entryKeys(transcript),
                modelIdentifier: "m",
                requirements: 0
            )
            let otherModel = FoundationModelsSessionCache.Key(
                entries: key.entries,
                modelIdentifier: "other",
                requirements: 0
            )

            XCTAssertNil(cache.take(otherModel))
            XCTAssertTrue(cache.take(key)?.session === session)
            XCTAssertNil(cache.take(key))
            XCTAssertEqual(cache.statistics, .init(continued: 1, built: 2))
        }

        func testOldestSessionIsDroppedPastCapacity() {
            let cache = FoundationModelsSessionCache(capacity: 1)
            let first = Self.transcript([.user("one"), .assistant("1")])
            let second = Self.transcript([.user("two"), .assistant("2")])
            cache.keep(LanguageModelSession(transcript: first), modelIdentifier: "m", requirements: 0)
            cache.keep(LanguageModelSession(transcript: second), modelIdentifier: "m", requirements: 0)

            XCTAssertNil(cache.take(Self.key(first)))
            XCTAssertNotNil(cache.take(Self.key(second)))
        }

        func testZeroCapacityKeepsNothing() {
            let cache = FoundationModelsSessionCache(capacity: 0)
            let transcript = Self.transcript([.user("one"), .assistant("1")])
            cache.keep(LanguageModelSession(transcript: transcript), modelIdentifier: "m", requirements: 0)
            XCTAssertNil(cache.take(Self.key(transcript)))
        }

        private static func transcript(_ messages: [Message]) -> Transcript {
            FoundationModelsProvider.buildTranscript(
                history: messages,
                defaultInstructions: nil,
                toolDefinitions: []
            )
        }

        private static func key(_ transcript: Transcript) -> FoundationModelsSessionCache.Key {
            FoundationModelsSessionCache.Key(
                entries: FoundationModelsSessionCache.entryKeys(transcript),
                modelIdentifier: "m",
                requirements: 0
            )
        }
    }

#endif
