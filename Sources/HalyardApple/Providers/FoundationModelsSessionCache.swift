#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import Halyard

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
            /// Why requests built a session, counted by reason: "nothing
            /// kept", "tools", "model", or the first entry that differs
            /// from the closest kept session, such as "entry 0
            /// (instructions)".
            public var misses: [String: Int] = [:]
            /// The first few misses, each with both sides of the first
            /// differing entry cut to 120 characters, to see what moved.
            public var missSamples: [String] = []
        }

        public let capacity: Int

        public var statistics: Statistics {
            self.lock.withLock {
                Statistics(
                    continued: self.continued,
                    built: self.built,
                    misses: self.misses,
                    missSamples: self.missSamples
                )
            }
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
                    self.noteMiss(key)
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
        private var misses: [String: Int] = [:]
        private var missSamples: [String] = []

        private static func sharedPrefix(_ lhs: [String], _ rhs: [String]) -> Int {
            var count = 0
            while count < min(lhs.count, rhs.count), lhs[count] == rhs[count] {
                count += 1
            }
            return count
        }

        /// Both strings from 40 characters before the first one that
        /// differs, 120 characters each.
        private static func difference(_ lhs: String, _ rhs: String) -> (String, String) {
            let lhsCharacters = Array(lhs)
            let rhsCharacters = Array(rhs)
            var index = 0
            while index < min(lhsCharacters.count, rhsCharacters.count), lhsCharacters[index] == rhsCharacters[index] {
                index += 1
            }
            let start = max(0, index - 40)
            let cut = { (characters: [Character]) in
                String(characters[min(start, characters.count)..<min(start + 120, characters.count)])
            }
            return ("@\(index) " + cut(lhsCharacters), "@\(index) " + cut(rhsCharacters))
        }

        private static func kind(_ entry: String) -> String {
            switch entry.prefix(2) {
            case "I|": "instructions"
            case "P|": "prompt"
            case "R|": "response"
            case "C|": "tool calls"
            case "O|": "tool output"
            default: "other"
            }
        }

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

        /// Count why `key` matched nothing: compared with the kept
        /// session that shares the longest run of entries with it.
        /// Called with the lock held.
        private func noteMiss(_ key: Key) {
            let keys = self.kept.map { entry in entry.key }
            guard let closest = keys.max(by: {
                Self.sharedPrefix($0.entries, key.entries) < Self.sharedPrefix($1.entries, key.entries)
            }) else {
                self.misses["nothing kept", default: 0] += 1
                return
            }
            let shared = Self.sharedPrefix(closest.entries, key.entries)
            let reason: String
            var sample: String?
            if closest.modelIdentifier != key.modelIdentifier || closest.requirements != key.requirements {
                reason = "model"
            } else if shared < min(closest.entries.count, key.entries.count) {
                let ours = key.entries[shared]
                reason = "entry \(shared) (\(Self.kind(ours)))"
                let (kept, request) = Self.difference(closest.entries[shared], ours)
                sample = "\(reason): kept «\(kept)» request «\(request)»"
            } else if closest.entries.count != key.entries.count {
                reason = closest.entries.count < key.entries.count
                    ? "request has more entries"
                    : "request has fewer entries"
                sample = "\(reason): kept \(closest.entries.count), request \(key.entries.count)"
            } else {
                reason = "tools"
                sample = "tools: kept \(closest.tools.map { $0.prefix(40) }) request \(key.tools.map { $0.prefix(40) })"
            }
            self.misses[reason, default: 0] += 1
            if let sample, self.missSamples.count < 6 {
                self.missSamples.append(sample)
            }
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
        /// this request, or a new session built with `tools` (H2), with
        /// the binding its tools send through. A continued session's
        /// tools read the binding they were built with, not this
        /// request's, so that is the one to keep it under: keeping it
        /// under `binding` sent the third request's tool events to the
        /// second request's finished stream.
        func session(
            continuingFrom cache: FoundationModelsSessionCache?,
            tools: [any FoundationModels.Tool],
            selection: [AnyTool],
            transcript: Transcript,
            requirements: FoundationModelsSessionRequirements,
            binding: FoundationModelsToolBinding
        ) throws -> (session: LanguageModelSession, binding: FoundationModelsToolBinding) {
            let kept = cache?.take(FoundationModelsSessionCache.Key(
                entries: FoundationModelsSessionCache.entryKeys(transcript),
                modelIdentifier: self.capabilities.modelIdentifier,
                requirements: Int(requirements.rawValue),
                tools: Self.toolSignature(tools, selection: selection)
            ))
            if let kept {
                guard let keptBinding = kept.binding else {
                    return (kept.session, binding)
                }
                keptBinding.rebind(to: binding)
                return (kept.session, keptBinding)
            }
            let session = try self.sessionFactory.makeSession(
                tools: tools,
                transcript: transcript,
                requirements: requirements,
                modelIdentifier: self.capabilities.modelIdentifier,
                profileConfiguration: self.profileConfiguration
            )
            return (session, binding)
        }
    }

#endif
