#if canImport(FoundationModels)
    import Aria
    import Foundation
    import FoundationModels

    // MARK: - FoundationModelsSessionCache

    /// Keeps the model's sessions between requests, so a request that
    /// only adds to the last one continues its session instead of
    /// building a new one from the whole transcript (H2).
    ///
    /// `FoundationModelsProvider` used to build a `LanguageModelSession`
    /// from the full transcript for every request, so the model read the
    /// whole conversation again each turn. On the Mac (M1 Max, 12-turn
    /// chat, 4 interleaved runs a side) a kept session answered with a
    /// first token about 30% sooner after turn 1, 38% sooner by turns
    /// 10–12, and flat, where a rebuilt one climbed from about 1.4 s to
    /// 2.4 s. `prewarm()` made no measurable difference once the model
    /// was loaded.
    ///
    /// A session is kept after a request finishes cleanly, keyed by what
    /// its transcript says (instructions, tool definitions, prompts,
    /// replies, calls and results; ids and dates are left out), and is
    /// taken again only by a request whose transcript before its new
    /// prompt says exactly the same with the same tools and model. Any
    /// difference (a new summary, a moved memory block, a window that
    /// slid) builds a new session as before, so a kept session can never
    /// show the model something the request didn't hold.
    ///
    /// A session's tools were built for the request that made it; a
    /// request continuing it rebinds them to itself (its stream,
    /// pipeline, progress and allowance), and the key holds each tool's
    /// name, description and descriptor hash, so the tools are the ones
    /// the request selected.
    ///
    /// Each kept session holds the model's state for its conversation,
    /// so the cache holds few (`capacity`), drops the oldest first, and
    /// `removeAll()` lets an app free them when it goes to the
    /// background.
    @available(iOS 26.0, macOS 26.0, *)
    public final class FoundationModelsSessionCache: @unchecked Sendable {
        // MARK: Lifecycle

        /// - Parameter capacity: Sessions kept at once. Two lets a chat's
        ///   session survive one hidden call (a summary) in between.
        public init(capacity: Int = 2) {
            self.capacity = max(0, capacity)
        }

        // MARK: Public

        /// Requests that continued a kept session, and that built one.
        public struct Statistics: Sendable, Equatable {
            public let continued: Int
            public let built: Int
        }

        public let capacity: Int

        public var statistics: Statistics {
            self.lock.withLock { Statistics(continued: self.continued, built: self.built) }
        }

        /// Drop every kept session.
        public func removeAll() {
            self.lock.withLock { self.kept.removeAll() }
        }

        // MARK: Internal

        /// What a session's conversation says, and what it runs with.
        struct Key: Equatable {
            let entries: [String]
            let modelIdentifier: String
            let requirements: Int
            /// Each tool's name, effective description and descriptor
            /// hash (G6): a tool that changed builds a new session.
            var tools: [String] = []
        }

        /// A kept session and the binding its tools answer to.
        struct Kept {
            let session: LanguageModelSession
            let binding: FoundationModelsToolBinding?
        }

        /// The content of each entry, in order.
        static func entryKeys(_ transcript: Transcript) -> [String] {
            transcript.map(self.key(of:))
        }

        /// The kept session `key` names, taken out of the cache, or `nil`.
        func take(_ key: Key) -> Kept? {
            self.lock.withLock {
                guard let index = self.kept.firstIndex(where: { $0.key == key }) else {
                    self.built += 1
                    return nil
                }
                self.continued += 1
                return self.kept.remove(at: index).value
            }
        }

        /// Keep `session`, which a request finished on, under its
        /// transcript as it now stands.
        func keep(
            _ session: LanguageModelSession,
            binding: FoundationModelsToolBinding? = nil,
            modelIdentifier: String,
            requirements: Int,
            tools: [String] = []
        ) {
            guard self.capacity > 0 else {
                return
            }
            let key = Key(
                entries: Self.entryKeys(session.transcript),
                modelIdentifier: modelIdentifier,
                requirements: requirements,
                tools: tools
            )
            self.lock.withLock {
                self.kept.removeAll { $0.key == key }
                self.kept.append((key, Kept(session: session, binding: binding)))
                if self.kept.count > self.capacity {
                    self.kept.removeFirst(self.kept.count - self.capacity)
                }
            }
        }

        // MARK: Private

        private let lock = NSLock()
        private var kept: [(key: Key, value: Kept)] = []
        private var continued = 0
        private var built = 0

        private static func key(of entry: Transcript.Entry) -> String {
            switch entry {
            case let .instructions(instructions):
                let tools = instructions.toolDefinitions.map { "\($0.name):\($0.description)" }
                return "I|" + Self.text(instructions.segments) + "|" + tools.joined(separator: ",")
            case let .prompt(prompt):
                return "P|" + Self.text(prompt.segments)
            case let .response(response):
                return "R|" + Self.text(response.segments)
            case let .toolCalls(calls):
                return "C|" + calls.map { "\($0.toolName):\($0.arguments.jsonString)" }.joined(separator: ";")
            case let .toolOutput(output):
                return "O|\(output.toolName)|" + Self.text(output.segments)
            default:
                // A kind added in a later SDK: never matches, so the
                // request builds a new session.
                return "?|" + UUID().uuidString
            }
        }

        private static func text(_ segments: [Transcript.Segment]) -> String {
            segments.map { segment in
                switch segment {
                case let .text(text): text.content
                case let .structure(structure): structure.content.jsonString
                // Attachments (iOS 27) and later kinds: never match.
                default: UUID().uuidString
                }
            }.joined()
        }
    }

    // MARK: - FoundationModelsProvider + kept sessions

    @available(iOS 26.0, macOS 26.0, *)
    extension FoundationModelsProvider {
        /// Each offered tool as the key compares it: name, the
        /// description the session shows, and the selected definition's
        /// descriptor hash (G6).
        static func toolSignature(_ tools: [any FoundationModels.Tool], selection: [AnyTool]) -> [String] {
            let hashes = Dictionary(
                selection.map { ($0.name, $0.definition.descriptorHash) },
                uniquingKeysWith: { first, _ in first }
            )
            return tools.map { "\($0.name)|\($0.description)|\(hashes[$0.name] ?? "")" }
        }

        /// Keep the session a request finished on, when it may be kept.
        func keep(
            _ session: LanguageModelSession,
            in cache: FoundationModelsSessionCache?,
            tools: [any FoundationModels.Tool],
            selection: [AnyTool],
            requirements: FoundationModelsSessionRequirements,
            binding: FoundationModelsToolBinding
        ) {
            cache?.keep(
                session,
                binding: binding,
                modelIdentifier: self.capabilities.modelIdentifier,
                requirements: Int(requirements.rawValue),
                tools: Self.toolSignature(tools, selection: selection)
            )
        }

        /// The kept session this request continues, its tools rebound to
        /// this request, or a new session built with `tools` (H2).
        func session(
            continuingFrom cache: FoundationModelsSessionCache?,
            tools: [any FoundationModels.Tool],
            selection: [AnyTool],
            transcript: Transcript,
            requirements: FoundationModelsSessionRequirements,
            binding: FoundationModelsToolBinding
        ) throws -> LanguageModelSession {
            let kept = cache?.take(FoundationModelsSessionCache.Key(
                entries: FoundationModelsSessionCache.entryKeys(transcript),
                modelIdentifier: self.capabilities.modelIdentifier,
                requirements: Int(requirements.rawValue),
                tools: Self.toolSignature(tools, selection: selection)
            ))
            if let kept {
                kept.binding?.rebind(to: binding)
                return kept.session
            }
            return try self.sessionFactory.makeSession(
                tools: tools,
                transcript: transcript,
                requirements: requirements,
                modelIdentifier: self.capabilities.modelIdentifier,
                profileConfiguration: self.profileConfiguration
            )
        }
    }

#endif
