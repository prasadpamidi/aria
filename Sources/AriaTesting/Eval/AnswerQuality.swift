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

    /// Whether `answer` is the stuck kind: a refusal ("I cannot provide
    /// information about beekeeping", "No info on jazz history is
    /// available."), which counts even though it names the topic, or an
    /// off-topic weather report.
    public static func isStuck(_ answer: String, topic: String, user: String? = nil) -> Bool {
        let text = answer.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        if let user, Self.echoes(text, user.lowercased()) {
            return true
        }
        if Self.refusalMarkers.contains(where: { text.contains($0) }) {
            return true
        }
        return !Self.isOnTopic(answer, topic: topic) && Self.weatherMarkers.contains { text.contains($0) }
    }

    /// Whether `answer` reports weather (a temperature or a condition):
    /// wrong when the tool returned nothing or failed, or was never
    /// given a city.
    public static func reportsWeather(_ answer: String) -> Bool {
        let text = answer.lowercased()
        return !Self.madeUpTemperatures(in: answer, returned: []).isEmpty
            || ["sunny", "cloudy", "overcast", "raining", "clear skies", "it's clear"].contains { text.contains($0) }
    }

    /// Whether `answer` claims time is left ("16 hours left") when the
    /// tool said none is (the fasting failure Avyra's grounding line was
    /// written for).
    public static func claimsTimeLeft(_ answer: String) -> Bool {
        let range = NSRange(answer.startIndex..., in: answer)
        return Self.timeLeft.firstMatch(in: answer, range: range) != nil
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

    // swiftlint:disable:next force_try
    private static nonisolated(unsafe) let timeLeft = try! NSRegularExpression(
        pattern: "\\b[1-9]\\d*\\s*(hours?|hrs?|minutes?|mins?)\\b",
        options: .caseInsensitive
    )

    private static let refusalMarkers = [
        "not available", "not able to provide", "unable to provide", "cannot provide", "can't provide",
        "no information", "no info on", "don't have information", "do not have information",
        "don't have access", "do not have access", "don't have any information",
        "not in the cards", "just relaying",
        // Meta answers seen on device (S17): talking about the text or
        // the conversation instead of the topic.
        "the text is", "the text for message", "the text \"", "the text states", "the text indicates", "was retrieved",
        "there is no message",
        // Self-description in place of an answer, 35 of 40 replies in one
        // Low Power device arm (closeout, PR 94 run).
        "i'm an ai developed by", "i am an ai developed by", "as an ai developed by",
        "doesn't contain any mention", "does not contain any mention", "conversation doesn't provide",
        "conversation does not provide", "tools don't provide", "tools do not provide", "unable to retrieve",
        "i'm not sure what", "the message mentions", "not enough info",
        "messages in their schedule", "was not scheduled", "no message",
    ]

    private static let weatherMarkers = ["°c", "°f", "weather", "wind"]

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

    /// An answer that repeats the question back ("Message 24: tell me
    /// something about medieval castles").
    private static func echoes(_ answer: String, _ user: String) -> Bool {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return !user.isEmpty && trimmed.hasPrefix(user.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func stems(of topic: String) -> [String] {
        let related = Self.related[topic.lowercased()] ?? []
        return related + topic.lowercased()
            .split { !$0.isLetter }
            .filter { $0.count >= 4 }
            .map { String($0.prefix(4)) }
    }
}
