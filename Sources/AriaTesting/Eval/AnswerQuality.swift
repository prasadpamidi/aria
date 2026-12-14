import Foundation

// MARK: - AnswerQuality

/// Reads a device answer for the failure S17 found: after a tool turn,
/// later questions answered with that tool's result or a refusal, and
/// tool values the tool never returned.
///
/// The scripted eval can't show this, because a scripted model answers
/// what the script says; only a real model gets stuck. These checks are
/// plain text heuristics over the stress chat's own wording, so they
/// are only meaningful on `StressFixtures.longChat` answers.
public enum AnswerQuality {
    // MARK: Public

    /// What a topic question asked about, or `nil` if `user` isn't one
    /// ("Message 5: tell me something about jazz history" → "jazz history").
    public static func topic(of user: String) -> String? {
        guard let range = user.range(of: "tell me something about ", options: .caseInsensitive) else {
            return nil
        }
        let topic = user[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return topic.isEmpty ? nil : topic
    }

    /// Whether `answer` speaks to `topic`: it names a word the topic
    /// all but requires ("bee" or "honey" for beekeeping), or a stem (the
    /// first four letters) of one of the topic's own words.
    public static func isOnTopic(_ answer: String, topic: String) -> Bool {
        let text = answer.lowercased()
        return Self.stems(of: topic).contains { text.contains($0) }
    }

    /// Whether `answer` is the stuck kind: off topic and either repeating
    /// a weather report or refusing ("Not available.", "I'm not able to
    /// provide…", "no information").
    public static func isStuck(_ answer: String, topic: String) -> Bool {
        guard !self.isOnTopic(answer, topic: topic) else {
            return false
        }
        let text = answer.lowercased()
        return Self.stuckMarkers.contains { text.contains($0) }
    }

    /// Temperatures in `answer` that no tool returned: each "N°C" whose
    /// N is not in `returned` (the numbers the tools' results gave).
    public static func madeUpTemperatures(in answer: String, returned: Set<String>) -> [String] {
        let range = NSRange(answer.startIndex..., in: answer)
        return Self.temperature.matches(in: answer, range: range).compactMap { match in
            Range(match.range(at: 1), in: answer).map { String(answer[$0]) }
        }.filter { !returned.contains($0) }
    }

    // MARK: Private

    // Constant pattern; a failure here is a typo caught by the tests.
    // swiftlint:disable:next force_try
    private static nonisolated(unsafe) let temperature = try! NSRegularExpression(pattern: "(-?\\d+)\\s*°\\s*[CF]")

    private static let stuckMarkers = [
        "°c", "°f", "weather", "wind", "not available", "not able to provide", "unable to provide",
        "no information", "don't have information", "do not have information", "cannot provide",
    ]

    /// Words an answer about each stress-chat topic is all but sure to
    /// use, beyond the topic's own stems.
    private static let related: [String: [String]] = [
        "sourdough baking": ["bread", "dough", "starter", "yeast", "loaf", "ferment"],
        "jazz history": ["music", "swing", "blues", "orleans", "improvis"],
        "chess openings": ["pawn", "king", "queen", "gambit", "board", "move"],
        "tide pools": ["tide", "anemone", "intertidal", "crab", "starfish", "rock"],
        "bridge engineering": ["bridge", "span", "load", "suspension", "steel", "arch"],
        "houseplants": ["plant", "water", "light", "soil", "leaves", "pot"],
        "compilers": ["code", "program", "source", "machine", "parse", "language"],
        "cycling routes": ["bike", "bicycl", "ride", "route", "trail", "cycl"],
        "medieval castles": ["castle", "keep", "moat", "wall", "fortif", "middle ages"],
        "coral reefs": ["coral", "reef", "polyp", "ocean", "marine", "fish"],
        "film noir": ["film", "movie", "detective", "crime", "shadow", "cinema"],
        "beekeeping": ["bee", "hive", "honey", "colony", "queen", "pollin"],
        "orbital mechanics": ["orbit", "gravity", "planet", "satellite", "kepler", "velocity"],
        "typography": ["font", "type", "letter", "serif", "print", "design"],
        "glaciers": ["glacier", "ice", "snow", "melt", "valley", "freez"],
    ]

    private static func stems(of topic: String) -> [String] {
        let related = Self.related[topic.lowercased()] ?? []
        return related + topic.lowercased()
            .split { !$0.isLetter }
            .filter { $0.count >= 4 }
            .map { String($0.prefix(4)) }
    }
}
