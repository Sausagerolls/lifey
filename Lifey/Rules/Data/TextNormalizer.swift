import Foundation

enum TextNormalizer {
    /// Lowercase, fold diacritics and curly quotes, and turn every character that
    /// is not a letter, digit or apostrophe into a space.
    static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        var out = ""
        out.reserveCapacity(folded.count)
        var lastWasSpace = true
        for ch in folded {
            if ch.isLetter || ch.isNumber || ch == "'" {
                out.append(ch)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        if out.hasSuffix(" ") { out.removeLast() }
        return out
    }

    /// Words of the original text with their normalized form, in order.
    static func words(_ s: String) -> [(original: String, normalized: String)] {
        s.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}" || $0 == "-") })
            .flatMap { token -> [(String, String)] in
                // Hyphenated words ("first-strike") are split, matching how names are normalized.
                token.split(separator: "-").map { (String($0), normalize(String($0))) }
            }
            .filter { !$0.1.isEmpty }
    }

    static let stopwords: Set<String> = [
        "a", "about", "above", "after", "again", "against", "all", "am", "an", "and", "any", "are", "as", "at",
        "be", "because", "been", "before", "being", "below", "between", "both", "but", "by", "can", "can't", "cannot",
        "could", "did", "do", "does", "doing", "don't", "down", "during", "each", "few", "for", "from", "further",
        "get", "gets", "got", "had", "has", "have", "having", "he", "her", "here", "hers", "him", "his", "how",
        "i", "i'm", "if", "in", "into", "is", "isn't", "it", "it's", "its", "itself", "just", "let", "me", "more",
        "most", "my", "myself", "no", "nor", "not", "now", "of", "off", "on", "once", "only", "or", "other",
        "our", "ours", "out", "over", "own", "same", "she", "should", "so", "some", "such", "than", "that",
        "the", "their", "theirs", "them", "then", "there", "these", "they", "this", "those", "through", "to",
        "too", "under", "until", "up", "very", "was", "we", "were", "what", "when", "where", "which", "while",
        "who", "whom", "why", "will", "with", "would", "you", "your", "yours", "yourself", "happens", "happen",
        "work", "works", "way", "still", "also", "really", "want", "know", "like", "say", "says", "thing",
        "mean", "means", "able", "okay", "ok", "yes", "use", "using", "used", "one", "two", "opponent",
        "opponent's", "opponents", "i've", "we're", "they're", "doesn't", "didn't", "won't", "wouldn't",
        "magic", "mtg", "rule", "rules", "card", "cards",
    ]

    /// English words that are also single-word card names. A one-word card name is
    /// only recognized when written capitalized and not on this list, or in [[brackets]].
    static let commonWordCardNames: Set<String> = [
        "fog", "shock", "opt", "island", "forest", "mountain", "plains", "swamp", "flash", "fear", "regenerate",
        "control", "fling", "mill", "lure", "panic", "recall", "reflection",
        "darkness", "silence", "time", "turn", "fire", "ice", "life", "death", "chaos", "order", "war", "peace",
        "deny", "dig", "explore", "fight", "flight", "giant", "growth", "hunt", "insight", "lava", "lightning",
        "might", "mind", "nature", "pressure", "rage",
        "release", "remove", "repeal", "rescue", "reset", "return", "revoke", "ritual",
        "sacrifice", "smite", "spell", "storm", "strength", "struggle", "sunder", "survive", "swords",
        "threaten", "thrash", "torment",
        "vigor", "worship", "wrath", "doom", "hex",
        "copy", "clone", "exile", "token", "first", "last", "first strike", "trample", "haste", "draw", "discard",
        "block", "attack", "blocker", "damage", "creature", "stack", "mana", "land", "lands", "target", "redirect",
        "intervene", "wish", "end", "begin", "start", "stop", "go", "stand", "deliver", "bind",
        "consume", "boil", "bounce", "burn", "cancel", "channel", "cleanse", "crush",
        "demolish", "destroy", "dismiss", "dispel", "divine", "divert", "dominate",
        "drain", "enrage", "flood", "force", "gather", "grip",
        "harvest", "hush", "lull", "oust", "overrun",
        "plague", "plunder", "purify", "rebirth",
        "renewal", "repulse", "riot", "sleep", "slaughter", "soothe", "spite",
        "squall", "stun", "tangle", "tap", "untap", "topple", "tremor", "tunnel",
        "unmake", "vapor", "victory", "void", "warp", "whirlwind", "winter",
        "commander", "persist", "undying", "proliferate", "scry", "surveil", "ward", "hexproof",
    ]
}

/// Lookup from normalized card name to card ids, for spotting names in free text.
struct CardNameIndex: Sendable {
    private let ids: [String: [Int64]]
    let maxWords: Int

    init(names: [(String, Int64)]) {
        var map: [String: [Int64]] = [:]
        var maxWords = 1
        for (name, id) in names {
            let n = TextNormalizer.normalize(name)
            guard !n.isEmpty else { continue }
            map[n, default: []].append(id)
            maxWords = max(maxWords, n.split(separator: " ").count)
        }
        self.ids = map
        self.maxWords = min(maxWords, 12)
    }

    func cardIDs(forNormalized name: String) -> [Int64]? { ids[name] }

    struct Match: Sendable {
        let name: String
        let cardIDs: [Int64]
    }

    /// Card names found in `text`, longest match first, left to right.
    func matches(in text: String) -> [Match] {
        var found: [Match] = []
        var seen = Set<String>()

        // 1. Explicit [[Card Name]] references.
        var remaining = text
        for m in text.matches(of: /\[\[([^\]]+)\]\]/) {
            let n = TextNormalizer.normalize(String(m.output.1))
            if let hit = ids[n], seen.insert(n).inserted { found.append(Match(name: n, cardIDs: hit)) }
            remaining = remaining.replacingOccurrences(of: String(m.output.0), with: " ")
        }

        // 2. Longest-first sliding window over the words of the question.
        let words = TextNormalizer.words(remaining)
        var used = Array(repeating: false, count: words.count)
        for length in stride(from: min(maxWords, words.count), through: 1, by: -1) {
            guard length <= words.count else { continue }
            for start in 0...(words.count - length) {
                if used[start..<(start + length)].contains(true) { continue }
                var candidate = words[start..<(start + length)].map(\.normalized).joined(separator: " ")
                var hit = ids[candidate]
                if hit == nil, candidate.hasSuffix("'s") {  // Possessive: "Lightning Bolt's damage"
                    candidate.removeLast(2)
                    hit = ids[candidate]
                }
                guard let hit else { continue }
                if length == 1 {
                    let original = words[start].original
                    let capitalized = original.first?.isUppercase == true
                    if !capitalized || TextNormalizer.commonWordCardNames.contains(candidate)
                        || TextNormalizer.stopwords.contains(candidate) || candidate.count < 4 {
                        continue
                    }
                }
                if length == 2 && TextNormalizer.commonWordCardNames.contains(candidate) { continue }
                for i in start..<(start + length) { used[i] = true }
                if seen.insert(candidate).inserted { found.append(Match(name: candidate, cardIDs: hit)) }
            }
        }
        return found
    }
}
