import Foundation

/// A numbered entry of the Comprehensive Rules: a section ("7"), a chapter ("702"),
/// a rule ("702.19") or a subrule ("702.19b").
struct Rule: Identifiable, Hashable, Sendable {
    var id: String { number }
    let number: String
    let parent: String
    let title: String
    let body: String
    let examples: String

    /// Text shown as the row headline, e.g. "702.19. Trample".
    var heading: String {
        title.isEmpty ? number : "\(number). \(title)"
    }

    var isSubrule: Bool { number.last?.isLetter == true }
}

struct GlossaryEntry: Identifiable, Hashable, Sendable {
    let id: Int64
    let term: String
    let definition: String
}

struct Card: Identifiable, Hashable, Sendable {
    let id: Int64
    let oracleID: String
    let name: String
    let manaCost: String
    let typeLine: String
    /// Current Oracle text for every face. Oracle text already includes all errata.
    let fullText: String
    let keywords: [String]
    let legalities: [String: String]
    let releasedAt: String
    let isFunny: Bool
    let isDigital: Bool
}

struct Ruling: Identifiable, Hashable, Sendable {
    let id: Int64
    let publishedAt: String
    let source: String
    let comment: String

    var sourceLabel: String { source == "wotc" ? "Wizards of the Coast" : source.capitalized }
}

struct DatabaseInfo: Sendable {
    let rulesEffective: String
    let rulesSource: String
    let cardsUpdated: String
    let rulingsUpdated: String
    let ruleCount: Int
    let cardCount: Int
    let rulingCount: Int
    /// True when the data came from an in-app update rather than the app bundle.
    let isDownloaded: Bool
}

extension String {
    /// Rule numbers named in text, e.g. "See rule 702.19b" or "rule 117".
    /// Dotted numbers count anywhere; bare three-digit numbers only after "rule"/"rules".
    var referencedRuleNumbers: [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ n: Substring) {
            if seen.insert(String(n)).inserted { out.append(String(n)) }
        }
        for m in self.matches(of: /\b([1-9]\d{2}\.\d+[a-z]?)\b/) { add(m.output.1) }
        for m in self.matches(of: /(?i)\brules?\s+([1-9]\d{2})\b(?!\.\d)/) { add(m.output.1) }
        return out
    }
}
