import Foundation

// MARK: - FactSupersession

/// Which single-valued attribute a stored fact sets, so that a newer
/// fact about the same person and attribute replaces the older one
/// (F2).
///
/// A fact store that only dedupes keeps both "user lives in Dublin" and
/// "user lives in Austin" after a move: the two read alike, but not
/// alike enough to count as one. Recall then hands the model both, and
/// on device the model answered from the old one, correcting the user
/// about their own move ("You live in Dublin, not Austin", S18).
///
/// Supersession is a rule over the normalized text, not a model call:
/// a fact is split into subject, attribute and value by the phrases an
/// attribute lists ("lives in", "moved to" → home). Two facts with the
/// same subject and attribute and different values conflict, and the
/// newer one wins. Facts whose attribute can hold several values
/// (allergies, likes) have no attribute here, so they never replace
/// each other. Another person's facts ("Sam lives in Denver") keep
/// their own subject, so they never replace the user's.
public struct FactSupersession: Sendable {
    // MARK: Lifecycle

    /// - Parameter attributes: The single-valued attributes, each with
    ///   the phrases that set it.
    public init(attributes: [Attribute]) {
        // Longest phrase first, so "is living in" is found before "in"
        // style overlaps and "works as" is not read as "works".
        self.phrases = attributes
            .flatMap { attribute in attribute.phrases.map { (phrase: $0.lowercased(), name: attribute.name) } }
            .sorted { $0.phrase.count > $1.phrase.count }
    }

    // MARK: Public

    /// A single-valued attribute and the phrases that set it.
    public struct Attribute: Sendable, Equatable {
        // MARK: Lifecycle

        public init(_ name: String, phrases: [String]) {
            self.name = name
            self.phrases = phrases
        }

        // MARK: Public

        public let name: String
        public let phrases: [String]
    }

    /// What a fact sets: whose attribute, which one, and to what.
    public struct Slot: Sendable, Hashable {
        // MARK: Lifecycle

        public init(subject: String, attribute: String, value: String) {
            self.subject = subject
            self.attribute = attribute
            self.value = value
        }

        // MARK: Public

        /// "user" for the user, whatever the fact called them.
        public let subject: String
        public let attribute: String
        public let value: String

        /// Same person and attribute, another value.
        public func conflicts(with other: Self) -> Bool {
            self.subject == other.subject && self.attribute == other.attribute && self.value != other.value
        }
    }

    /// Where someone lives, where and as what they work, their name,
    /// partner, birthday and time zone.
    public static let standard = Self(attributes: [
        Attribute("home", phrases: [
            "lives in", "live in", "is living in", "moved to", "has moved to", "relocated to",
            "is based in", "resides in", "home is in",
        ]),
        Attribute(
            "employer",
            phrases: ["works at", "works for", "work at", "work for", "is employed at", "is employed by"]
        ),
        Attribute("job", phrases: ["works as", "work as", "job is", "occupation is"]),
        Attribute("name", phrases: ["name is", "is called", "goes by"]),
        Attribute("partner", phrases: ["is married to", "partner is", "wife is", "husband is", "spouse is"]),
        Attribute("birthday", phrases: ["birthday is", "was born on"]),
        Attribute("timezone", phrases: ["time zone is", "timezone is"]),
    ])

    /// The slot `fact` sets, or `nil` when it sets no single-valued
    /// attribute this rule knows.
    public func slot(of fact: String) -> Slot? {
        let text = " " + Self.normalized(fact) + " "
        for entry in self.phrases {
            guard let range = text.range(of: " \(entry.phrase) ") else {
                continue
            }
            let subject = Self.subject(String(text[..<range.lowerBound]))
            let value = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let subject, !value.isEmpty else {
                continue
            }
            return Slot(subject: subject, attribute: entry.name, value: value)
        }
        return nil
    }

    // MARK: Private

    private let phrases: [(phrase: String, name: String)]

    /// Lowercased, curly apostrophes straightened, punctuation other
    /// than apostrophes made spaces, runs of spaces made one.
    private static func normalized(_ text: String) -> String {
        let straight = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let spaced = String(straight.map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " })
        return spaced.split(separator: " ").joined(separator: " ")
    }

    /// Whose attribute it is: "user" for the user however the fact
    /// names them, otherwise the name. A subject of more than three
    /// words is a clause, not a person, so the fact sets no slot.
    private static func subject(_ raw: String) -> String? {
        var words = raw.split(separator: " ").map(String.init)
        if words.first == "the" {
            words.removeFirst()
        }
        if let last = words.last, last.hasSuffix("'s") {
            words[words.count - 1] = String(last.dropLast(2))
        }
        let joined = words.joined(separator: " ")
        if ["", "i", "me", "my", "user", "the user", "you", "your", "i'm"].contains(joined) {
            // An empty subject reads as the user's own: extracted facts
            // such as "moved to Austin" leave the user unnamed.
            return "user"
        }
        guard words.count <= 3 else {
            return nil
        }
        return joined
    }
}
